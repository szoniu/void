#!/usr/bin/env bash
# tests/test_checkpoint.sh — Test checkpoint mechanism (set/reached/validate/migrate)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/void-test-checkpoint.log"
export DRY_RUN=1
export NON_INTERACTIVE=1

# Use temp dirs for testing (avoid touching real system)
TEST_TMPDIR="$(mktemp -d)"
export CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
export CHECKPOINT_DIR_SUFFIX="/tmp/void-installer-checkpoints"
export MOUNTPOINT="${TEST_TMPDIR}/mnt"
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"
        (( FAIL++ )) || true
    fi
}

echo "=== Test: an EFI partition that cannot be written ==="
# _esp_sync <what sync says about the ESP, nothing = fine> — is it said, and noted for the end?
_esp_sync() {
    (
        w=$(mktemp -d); MOUNTPOINT="${w}/mnt" CHECKPOINT_DIR="${w}/cp" SKIPPED_LOG="${w}/skipped"; mkdir -p "${MOUNTPOINT}/boot/efi"
        said="$1"; sync() { if [[ "${*: -1}" == "${MOUNTPOINT}/boot/efi" && -n "${said}" ]]; then echo "${said}" >&2; return 1; fi; }
        stop=""; out=$(checkpoint_set bootloader 2>&1) || stop="STOP "
        echo "${stop}$(grep -c 'could not be written' <<< "${out}" || true) $(grep -c . "${SKIPPED_LOG}" 2>/dev/null || true) $(command ls "${CHECKPOINT_DIR}")"; rm -rf "${w}"
    )
}
# Going on ended with a system that does not start and with `finalize`, after which --resume refuses
assert_eq "an error of the device: the run stops there, and --resume repeats the phase" "STOP 1  " "$(_esp_sync "sync: error syncing '/boot/efi': Input/output error")"
assert_eq "…as musl says it" "STOP 1  " "$(_esp_sync "sync: syncfs: I/O error")"
assert_eq "a sync that knows no -f is no error" "0  bootloader" "$(_esp_sync "sync: unrecognized option: f")"
assert_eq "nothing wrong: nothing said" "0  bootloader" "$(_esp_sync "")"

echo "=== Test: checkpoint_set / checkpoint_reached ==="

checkpoint_set "test_phase"
assert_eq "Checkpoint file created" "true" "$([[ -f "${CHECKPOINT_DIR}/test_phase" ]] && echo true || echo false)"
assert_eq "checkpoint_reached returns true" "true" "$(checkpoint_reached "test_phase" && echo true || echo false)"
assert_eq "Non-existent checkpoint returns false" "false" "$(checkpoint_reached "nonexistent" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_clear ==="

checkpoint_clear
assert_eq "Checkpoint dir removed" "false" "$([[ -d "${CHECKPOINT_DIR}" ]] && echo true || echo false)"
assert_eq "checkpoint_reached false after clear" "false" "$(checkpoint_reached "test_phase" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_validate — preflight always re-runs ==="

checkpoint_set "preflight"
assert_eq "preflight validates false (always re-run)" "false" "$(checkpoint_validate "preflight" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_validate — ROOTFS until the first update is done ==="

# Interrupted in the middle, the update leaves files that are there by name only,
# xbps-install and bash among them (void#51): start again from the ROOTFS.
_valid() { local n; for n in rootfs_download rootfs_verify rootfs_extract xbps_preconfig; do checkpoint_validate "$n" && echo -n "$n "; done; true; }
mkdir -p "${MOUNTPOINT}/usr/bin" "${MOUNTPOINT}/etc/xbps.d"
echo x > "${MOUNTPOINT}/usr/bin/xbps-install"
assert_eq "update not finished: unpack and configure again" "" "$(_valid)"
touch "${MOUNTPOINT}/void-x86_64-ROOTFS-20250202.tar.xz.part"
assert_eq "…half a download is no ROOTFS" "" "$(_valid)"
touch "${MOUNTPOINT}/void-x86_64-ROOTFS-20250202.tar.xz"
assert_eq "…the ROOTFS is still on the disk: no new download" "rootfs_download rootfs_verify " "$(_valid)"
rm "${MOUNTPOINT}"/void-*
checkpoint_set "xbps_update"
assert_eq "update finished: nothing of it again, though the ROOTFS is gone" \
    "rootfs_download rootfs_verify rootfs_extract xbps_preconfig " "$(_valid)"
rm "${CHECKPOINT_DIR}/xbps_update"; checkpoint_set "users"
assert_eq "…a later step proves it as well" "rootfs_download rootfs_verify rootfs_extract xbps_preconfig " "$(_valid)"
checkpoint_clear

echo ""
echo "=== Test: checkpoint_validate — unknown checkpoints trusted ==="

assert_eq "Unknown checkpoint trusted" "true" "$(checkpoint_validate "some_unknown_phase" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_migrate_to_target ==="

# Reset checkpoint dir to /tmp style
CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
mkdir -p "${CHECKPOINT_DIR}"
checkpoint_set "disks"
checkpoint_set "rootfs_extract"

local_target="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"

# Migrate
checkpoint_migrate_to_target

assert_eq "CHECKPOINT_DIR updated" "${local_target}" "${CHECKPOINT_DIR}"
assert_eq "disks checkpoint migrated" "true" "$([[ -f "${local_target}/disks" ]] && echo true || echo false)"
assert_eq "rootfs_extract checkpoint migrated" "true" "$([[ -f "${local_target}/rootfs_extract" ]] && echo true || echo false)"
assert_eq "Old dir removed" "false" "$([[ -d "${TEST_TMPDIR}/checkpoints" ]] && echo true || echo false)"

# Left behind, they came back with every --resume, also after they were found invalid
CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"; mkdir -p "${CHECKPOINT_DIR}" "${MOUNTPOINT}${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"
touch "${MOUNTPOINT}${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/kernel"
checkpoint_migrate_to_target
assert_eq "Those of an older installer in the wrong place are gone" "false" "$([[ -e "${MOUNTPOINT}${MOUNTPOINT%/*}" ]] && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_migrate idempotency ==="

# Second call should be a no-op (already on target)
checkpoint_migrate_to_target
assert_eq "Idempotent migrate succeeds" "true" "$(checkpoint_reached "disks" && echo true || echo false)"

echo ""
echo "=== Test: the checkpoints are put in their place, where --resume sees them without the journal ==="
fsfreeze() { echo "$1 ${2/#${MOUNTPOINT}/TARGET}" >> "${TEST_TMPDIR}/freeze"; [[ "$1" != -f || -z "${NO_FREEZE:-}" ]]; }
sync() { echo "sync" >> "${TEST_TMPDIR}/freeze"; }
mountpoint() { [[ "${NOT_MOUNTED:-}" != 1 ]]; }
# The filesystem that is mounted counts, not the one in the config
_settle() { : > "${TEST_TMPDIR}/freeze"; ( DRY_RUN=0; FILESYSTEM=ext4; eval "findmnt() { echo $1; }"; eval "${2:-}"; checkpoint_settle ) >/dev/null 2>&1; paste -sd'|' - < "${TEST_TMPDIR}/freeze"; }
assert_eq "xfs" "sync|-f TARGET|-u TARGET" "$(_settle xfs)"
assert_eq "ext4" "sync" "$(_settle ext4)"
assert_eq "btrfs" "sync" "$(_settle btrfs)"
assert_eq "what was not frozen is not thawed" "sync|-f TARGET" "$(_settle xfs NO_FREEZE=1)"
# fsfreeze takes any directory: it would stop the disk of the running system
assert_eq "a dry run freezes nothing" "" "$(_settle xfs DRY_RUN=1)"
assert_eq "nor does a target that is not mounted" "sync" "$(_settle xfs NOT_MOUNTED=1)"
assert_eq "in the chroot the target is /" "sync|-f /|-u /" "$(_settle xfs '_IN_CHROOT=1 CHECKPOINT_DIR="${CHECKPOINT_DIR_SUFFIX}"')"
assert_eq "a live system without findmnt: what the config says" "sync|-f TARGET|-u TARGET" "$(_settle "" 'FILESYSTEM=xfs; findmnt() { return 127; }')"
unset -f fsfreeze sync mountpoint

# Cleanup
rm -rf "${TEST_TMPDIR}"
rm -f "${LOG_FILE}"

echo ""
echo "=== Test: data goes to the disk before the checkpoint ==="
# A checkpoint that survives a power cut without its data makes --resume skip a
# phase whose files are empty
out=$( {
    CHECKPOINT_DIR="$(mktemp -d)"; mkdir -p "${MOUNTPOINT}/boot/efi"
    sync() { echo "sync $* $([[ -e "${CHECKPOINT_DIR}/rootfs_extract" ]] && echo after || echo before)" >&3; }
    checkpoint_set rootfs_extract 2>/dev/null
    rm -rf "${CHECKPOINT_DIR}"
} 3>&1 )
assert_eq "every sync comes before the checkpoint" "" "$(grep -v ' before$' <<< "${out}" || true)"
assert_eq "…the first one of the filesystem it is on, not of the whole machine" "sync -f 0" "$(sed -n 1p <<< "${out}" | cut -d' ' -f1,2) $(sed -n 1p <<< "${out}" | grep -c 'boot/efi' || true)"
assert_eq "…and the ESP is flushed as well" "1" "$(grep -c "${MOUNTPOINT}/boot/efi before" <<< "${out}" || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
