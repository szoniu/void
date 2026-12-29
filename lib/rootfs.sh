#!/usr/bin/env bash
# rootfs.sh — Download, verify and extract Void Linux ROOTFS
source "${LIB_DIR}/protection.sh"

# ROOTFS_FILE — Path to downloaded ROOTFS tarball (set by rootfs_download)
ROOTFS_FILE=""

# _find_rootfs_file — Find existing ROOTFS tarball on mountpoint (for resume)
_find_rootfs_file() {
    if [[ -n "${ROOTFS_FILE:-}" && -f "${ROOTFS_FILE}" ]]; then
        return 0
    fi
    local f
    for f in "${MOUNTPOINT}"/void-x86_64-ROOTFS-*.tar.xz; do
        if [[ -f "${f}" ]]; then
            ROOTFS_FILE="${f}"
            export ROOTFS_FILE
            einfo "Found ROOTFS tarball: ${f}"
            return 0
        fi
    done
    return 1
}

# rootfs_get_url — Get the latest ROOTFS download URL
# Void publishes ROOTFS at a fixed URL pattern, we need to find the actual filename
rootfs_get_url() {
    local mirror; mirror=$(void_mirror)
    local base_url="${mirror}/live/current"

    einfo "Fetching ROOTFS file list from ${base_url}..."

    # Download the sha256sum.txt to find the actual ROOTFS filename
    local sha256_file
    sha256_file=$(mktemp "${TMPDIR:-/tmp}/void-sha256.XXXXXX")

    if ! curl -fsSL -o "${sha256_file}" "${base_url}/sha256sum.txt" 2>>"${LOG_FILE}"; then
        rm -f "${sha256_file}"
        die "Failed to fetch sha256sum.txt from ${base_url}"
    fi

    # Extract the ROOTFS filename (glibc x86_64, not musl)
    # Format: SHA256 (void-x86_64-ROOTFS-20250202.tar.xz) = <hash>
    local rootfs_name
    rootfs_name=$(sed -n 's/^SHA256 (\(void-x86_64-ROOTFS-[0-9]\{8\}\.tar\.xz\)) = [a-f0-9]\{64\}$/\1/p' "${sha256_file}" | head -1) || true
    rm -f "${sha256_file}"

    if [[ -z "${rootfs_name}" ]]; then
        die "Could not find ROOTFS filename in sha256sum.txt"
    fi

    ROOTFS_URL="${base_url}/${rootfs_name}"
    ROOTFS_EXPECTED_NAME="${rootfs_name}"
    export ROOTFS_URL ROOTFS_EXPECTED_NAME

    einfo "ROOTFS: ${rootfs_name}"
    einfo "URL: ${ROOTFS_URL}"
}

# rootfs_download — Download the ROOTFS tarball
rootfs_download() {
    einfo "Downloading ROOTFS tarball..."

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would download ROOTFS"
        return 0
    fi

    # Check if already downloaded (resume case)
    if _find_rootfs_file; then
        einfo "ROOTFS already downloaded: ${ROOTFS_FILE}"
        return 0
    fi

    rootfs_get_url

    ROOTFS_FILE="${MOUNTPOINT}/${ROOTFS_EXPECTED_NAME}"
    export ROOTFS_FILE

    einfo "Downloading ROOTFS to ${ROOTFS_FILE}..."
    # Under its own name only when it is whole and on the disk: a file that is there
    # is not downloaded again, and half of one failed the checksum on every --resume.
    try "Downloading Void ROOTFS" curl -fSL -o "${ROOTFS_FILE}.part" "${ROOTFS_URL}"
    sync -f "${ROOTFS_FILE}.part" 2>/dev/null || sync
    mv -f "${ROOTFS_FILE}.part" "${ROOTFS_FILE}"

    einfo "ROOTFS downloaded: ${ROOTFS_FILE}"
}

# rootfs_verify — Verify ROOTFS integrity using SHA256
rootfs_verify() {
    einfo "Verifying ROOTFS integrity..."

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would verify ROOTFS"
        return 0
    fi

    if [[ -z "${ROOTFS_FILE}" ]]; then
        _find_rootfs_file || die "No ROOTFS file found to verify"
    fi

    local mirror; mirror=$(void_mirror)
    local sha256_url="${mirror}/live/current/sha256sum.txt"
    local sha256_file
    sha256_file=$(mktemp "${TMPDIR:-/tmp}/void-sha256-verify.XXXXXX")

    einfo "Downloading SHA256 checksums..."
    try "Downloading SHA256 checksums" curl -fsSL -o "${sha256_file}" "${sha256_url}"

    local rootfs_basename
    rootfs_basename=$(basename "${ROOTFS_FILE}")

    # Extract expected hash for our file
    # Format: SHA256 (filename) = <hash>
    local expected_hash
    expected_hash=$(sed -n "s/^SHA256 (${rootfs_basename}) = \([a-f0-9]\{64\}\)$/\1/p" "${sha256_file}") || true
    rm -f "${sha256_file}"

    if [[ -z "${expected_hash}" ]]; then
        die "Could not find SHA256 hash for ${rootfs_basename} in sha256sum.txt"
    fi

    einfo "Checking SHA256 checksum..."
    local actual_hash
    actual_hash=$(sha256sum "${ROOTFS_FILE}" | cut -d' ' -f1) || true

    if [[ "${actual_hash}" != "${expected_hash}" ]]; then
        eerror "SHA256 mismatch!"
        eerror "Expected: ${expected_hash}"
        eerror "Got:      ${actual_hash}"
        rm -f "${ROOTFS_FILE}"
        die "ROOTFS verification failed. The file has been removed, so the next run downloads it again"
    fi

    einfo "SHA256 verification passed"
}

# rootfs_forget_update — Remove what an interrupted update of the packages has written
# $1 — the checkpoint set when the ROOTFS had been unpacked
#
# The ROOTFS brings back its own files, but not everything can stay until then: xbps
# takes a file in /etc for the user's own and leaves it, also when it is empty and the
# package is only about to be installed. By the time of the inode (ctime), because
# files from packages carry the dates they were built with. Homes, logs and whatever
# else is on the partition are not touched.
rootfs_forget_update() {
    local unpacked="$1" dir
    ewarn "The update of the packages was interrupted: starting again from the ROOTFS"
    for dir in etc usr boot var/db/xbps var/cache/xbps; do
        [[ -d "${MOUNTPOINT}/${dir}" ]] || continue
        find "${MOUNTPOINT}/${dir}" -xdev ! -type d -cnewer "${unpacked}" -delete || \
            ewarn "Not everything in /${dir} could be removed"
    done
    sync -f "${MOUNTPOINT}" 2>/dev/null || sync
}

# rootfs_remove_tarball — Called in the chroot once the update is finished: until then
# --resume may have to unpack it again
rootfs_remove_tarball() {
    rm -f /void-x86_64-ROOTFS-*.tar.xz
}

# rootfs_extract — Extract ROOTFS tarball to mountpoint
rootfs_extract() {
    einfo "Extracting ROOTFS tarball..."

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would extract ROOTFS to ${MOUNTPOINT}"
        return 0
    fi

    if [[ -z "${ROOTFS_FILE}" ]]; then
        _find_rootfs_file || die "No ROOTFS file found to extract"
    fi

    # An attempt that was killed leaves /dev and /proc of the live system in there
    chroot_teardown

    # Also over what is there. An xbps-install in place says only that the unpacking
    # had got to it, not that it was finished.
    einfo "Extracting ROOTFS to ${MOUNTPOINT}..."
    try "Extracting Void ROOTFS" tar xpf "${ROOTFS_FILE}" -C "${MOUNTPOINT}"

    einfo "ROOTFS extracted successfully"
}
