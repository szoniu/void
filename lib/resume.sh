#!/usr/bin/env bash
# resume.sh — Find an interrupted installation on the disks and tie its saved
# configuration to the device names of THIS boot (void#44, void#48)
source "${LIB_DIR}/protection.sh"

# RESUME_FOUND_PARTITION — device holding the root of the interrupted installation
RESUME_FOUND_PARTITION=""
# RESUME_FOUND_FSTYPE — its filesystem
RESUME_FOUND_FSTYPE=""
# RESUME_HAS_CONFIG — was the config file there next to the checkpoints?
RESUME_HAS_CONFIG=0
# RESUME_FSTAB — /etc/fstab of that installation (empty before the fstab phase)
RESUME_FSTAB=""
# RESUME_LOCKED — encrypted partitions that could not be looked into
RESUME_LOCKED=""

# --- Looking at the disks (read-only) ---

# _mount_installed_root — Mount the root of an installed system read-only
#
# btrfs: subvol=@ FIRST. Mounting the top level always succeeds, so trying it
# first never got to @, and an installation living there was invisible (void#36).
_mount_installed_root() {
    local part="$1" fstype="$2" mp="$3"
    if [[ "${fstype}" == "btrfs" ]] && mount -o ro,subvol=@ "${part}" "${mp}" 2>/dev/null; then
        return 0
    fi
    mount -o ro "${part}" "${mp}" 2>/dev/null
}

# with_installed_root — Run a function with the root directory of a partition
# Usage: with_installed_root /dev/sdX2 btrfs function [args...]
# The function gets the directory as its last argument. An existing mount is
# used if there is one; a live medium may have mounted the top level of a btrfs,
# so @ is looked for there too. Returns 1 when the partition cannot be mounted.
with_installed_root() {
    local part="$1" fstype="$2"
    shift 2

    local mp rc=0
    mp=$(findmnt -rn -o TARGET -S "${part}" 2>/dev/null | head -1) || true
    if [[ -n "${mp}" ]]; then
        if [[ -d "${mp}/@" && ! -d "${mp}/tmp" ]]; then mp="${mp}/@"; fi
        "$@" "${mp}" || rc=$?
        return "${rc}"
    fi

    mp=$(mktemp -d "${TMPDIR:-/tmp}/void-resume.XXXXXX") || return 1
    if ! _mount_installed_root "${part}" "${fstype}" "${mp}"; then
        rmdir "${mp}" 2>/dev/null || true
        return 1
    fi
    "$@" "${mp}" || rc=$?
    umount "${mp}" 2>/dev/null || umount -l "${mp}" 2>/dev/null || true
    rmdir "${mp}" 2>/dev/null || true
    return "${rc}"
}

# _is_resumable — does this root directory hold an UNFINISHED installation?
#
# Checkpoints alone are not enough. Every system this installer has finished
# still carries them: they sit in /tmp on the disk, hidden under the tmpfs that
# is mounted there at boot. Taking such a disk for an interrupted installation
# would re-run the phases over somebody's daily system.
_is_resumable() {
    local root="$1" dir="$1${CHECKPOINT_DIR_SUFFIX}" f
    # Only what root has written: /tmp of another system on this machine is open to
    # all of its users, and what is read here steers the install.
    [[ -d "${dir}" && ! -L "${dir}" && -O "${dir}" ]] || return 1
    local conf="${root}${CONFIG_ON_TARGET}"
    if [[ -e "${conf}" || -L "${conf}" ]]; then
        [[ -f "${conf}" && ! -L "${conf}" && -O "${conf}" ]] || return 1
    fi
    if [[ -e "${dir}/chroot" || -e "${dir}/finalize" ]]; then return 1; fi
    # `preflight` alone means the run stopped before it touched any disk — such
    # checkpoints lie in /tmp of the system the installer was started from.
    for f in "${dir}"/*; do
        if [[ -f "${f}" && "${f##*/}" != "preflight" ]]; then return 0; fi
    done
    return 1
}

# _copy_resume_data — Bring checkpoints, the config and fstab off the disk
_copy_resume_data() {
    local root="$1"
    _is_resumable "${root}" || return 1

    # A stale working set must not mix with the one from the disk
    rm -rf "${CHECKPOINT_DIR}"
    mkdir -p "${CHECKPOINT_DIR}"
    cp -a "${root}${CHECKPOINT_DIR_SUFFIX}/." "${CHECKPOINT_DIR}/" || return 1

    RESUME_FSTAB=$(cat "${root}/etc/fstab" 2>/dev/null) || RESUME_FSTAB=""
    RESUME_HAS_CONFIG=0
    if [[ -f "${root}${CONFIG_ON_TARGET}" ]]; then
        # It carries password hashes. A new file, never one that is already there:
        # that could belong to somebody else, or be a link to another place.
        rm -f "${CONFIG_FILE}"
        ( umask 077; cp "${root}${CONFIG_ON_TARGET}" "${CONFIG_FILE}" ) || return 1
        RESUME_HAS_CONFIG=1
    fi
    return 0
}

# _try_partition — Take the resume data from one device, if it has any
_try_partition() {
    local part="$1" fstype="$2"
    # Never the system this installer is running from
    if findmnt -rn -o TARGET -S "${part}" 2>/dev/null | grep -x '/' >/dev/null; then return 1; fi
    with_installed_root "${part}" "${fstype}" _copy_resume_data || return 1
    RESUME_FOUND_PARTITION="${part}"
    RESUME_FOUND_FSTYPE="${fstype}"
}

# _scan_filesystems — Look at every filesystem the kernel can see right now
# $1 — limit to this device (and what is on it)
_scan_filesystems() {
    local part fstype
    while IFS=' ' read -r part fstype; do
        case "${fstype}" in
            ext4|ext3|xfs|btrfs) ;;
            *) continue ;;
        esac
        if _try_partition "${part}" "${fstype}"; then return 0; fi
    done < <(lsblk -lnpo PATH,FSTYPE "$@" 2>/dev/null || true)
    return 1
}

# _closed_luks_partitions — LUKS containers nobody has opened yet
_closed_luks_partitions() {
    local part fstype
    while IFS=' ' read -r part fstype; do
        [[ "${fstype}" == "crypto_LUKS" ]] || continue
        if lsblk -nrpo TYPE "${part}" 2>/dev/null | grep -x 'crypt' >/dev/null; then continue; fi
        echo "${part}"
    done < <(lsblk -lnpo PATH,FSTYPE 2>/dev/null || true)
}

# _scan_encrypted — Unlock closed containers one by one and look inside
#
# A closed container is all a reboot leaves of an encrypted installation, and
# without this --resume said "nothing found" and offered a new one. The answer
# "not here" is given only for containers that were really opened; the others
# end up in RESUME_LOCKED.
_scan_encrypted() {
    local part name="${LUKS_NAME:-cryptroot}"
    local -a parts=()
    readarray -t parts < <(_closed_luks_partitions)

    for part in "${parts[@]}"; do
        [[ -n "${part}" ]] || continue
        if ! _unlock_with_retries "${part}"; then
            RESUME_LOCKED+="${RESUME_LOCKED:+ }${part}"
            continue
        fi
        if _scan_filesystems "${part}"; then return 0; fi
        luks_close
        _LUKS_PASSPHRASE=""
    done
    return 1
}

# _unlock_with_retries — Three tries at the passphrase, Cancel skips the partition
_unlock_with_retries() {
    local part="$1" try pass
    [[ "${NON_INTERACTIVE:-0}" != "1" ]] || return 1
    for try in 1 2 3; do
        pass=$(dialog_passwordbox "Encrypted Partition" \
            "${part} is encrypted. If the interrupted installation is on it,\nenter its passphrase (try ${try} of 3).\n\nCancel = leave it alone.") || return 1
        _LUKS_PASSPHRASE="${pass}"
        if LUKS_ENABLED=yes LUKS_PARTITION="${part}" luks_open_for_resume; then
            # lsblk learns the filesystem inside from udev
            udevadm settle --timeout=5 >/dev/null 2>&1 || true
            return 0
        fi
        _LUKS_PASSPHRASE=""
    done
    return 1
}

# try_resume_from_disk — Scan all partitions for resume data (checkpoints + config)
# Returns: 0 = config + checkpoints found, 1 = only checkpoints, 2 = nothing found,
#          3 = nothing found, but some encrypted partitions stayed locked
try_resume_from_disk() {
    RESUME_FOUND_PARTITION=""
    RESUME_FOUND_FSTYPE=""
    RESUME_HAS_CONFIG=0
    RESUME_FSTAB=""
    RESUME_LOCKED=""

    einfo "Scanning partitions for previous installation data..."

    _scan_filesystems || _scan_encrypted || true
    export RESUME_FOUND_PARTITION RESUME_FOUND_FSTYPE RESUME_HAS_CONFIG

    if [[ -z "${RESUME_FOUND_PARTITION}" ]]; then
        ewarn "No previous installation data found on any partition"
        if [[ -n "${RESUME_LOCKED}" ]]; then return 3; fi
        return 2
    fi
    if [[ ${RESUME_HAS_CONFIG} -eq 0 ]]; then
        ewarn "Resume: checkpoints recovered from ${RESUME_FOUND_PARTITION}, but no config there"
        return 1
    fi
    einfo "Resume: config and checkpoints recovered from ${RESUME_FOUND_PARTITION}"
    return 0
}

# --- Device names of this boot ---

# _fstab_uuid — UUID of the first fstab line whose field $1 equals $2
_fstab_uuid() {
    awk -v n="$1" -v v="$2" '$1 ~ /^UUID=/ && $n == v { sub(/^UUID=/, "", $1); print $1; exit }' \
        <<< "${RESUME_FSTAB}"
}

# _devices_with_uuid — every device carrying this filesystem UUID
_devices_with_uuid() {
    local dev type
    while read -r dev type; do
        case "${type}" in rom|loop) continue ;; esac
        if [[ "$(get_uuid "${dev}" || true)" == "$1" ]]; then echo "${dev}"; fi
    done < <(lsblk -lnpo PATH,TYPE 2>/dev/null || true)
}

# _rebase_partition — Give config variable $1 the name its partition has now
# Usage: _rebase_partition VAR "old disk" "new disk" "UUID or empty"
#
# On the disk the installation is on, the partition number is the identity. A
# partition on ANOTHER disk (dual-boot with the ESP on the first drive) has none:
# its old name may belong to a different disk by now, so only its UUID can tell.
_rebase_partition() {
    local var="$1" old_disk="$2" new_disk="$3" uuid="$4"
    local cur="${!var:-}" new
    [[ -n "${cur}" ]] || return 0

    if [[ "$(_partition_to_disk "${cur}")" == "${old_disk}" ]]; then
        new=$(_partition_path "${new_disk}" "${cur##*[!0-9]}")
        if [[ -n "${uuid}" && "$(get_uuid "${new}" || true)" != "${uuid}" ]]; then
            eerror "${var}: ${new} is not the partition the installation used (its UUID is not ${uuid})"
            return 1
        fi
    elif [[ -z "${uuid}" ]]; then
        eerror "${var}: '${cur}' was on another disk than the installation, and nothing says which one it is now"
        return 1
    else
        new=$(_devices_with_uuid "${uuid}")
        if [[ -z "${new}" || "${new}" == *$'\n'* ]]; then
            eerror "${var}: expected one partition with UUID ${uuid}, found: ${new:-none}"
            return 1
        fi
    fi

    if [[ "${new}" != "${cur}" ]]; then ewarn "${var}: ${cur} is ${new} now"; fi
    printf -v "${var}" '%s' "${new}"
    # shellcheck disable=SC2163  # exports the variable NAMED by ${var}
    export "${var}"
}

# _same_slot — can $1 (name in the config) and $2 (found now) be one partition?
# Yes when the names are equal, or when only the disk part differs. Names under
# /dev/mapper (LVM in the manual scheme) do not depend on the order of disks, so
# there a different name is a different device.
_same_slot() {
    [[ -n "$2" ]] || return 1
    [[ "$1" == "$2" ]] && return 0
    [[ "$2" != /dev/mapper/* && -n "${2##*[!0-9]}" && "${1##*[!0-9]}" == "${2##*[!0-9]}" ]]
}

# rebase_on_found_partition — Make the recovered config describe THIS boot
#
# The config names devices as they were when the installation started. After a
# reboot with another disk or a USB stick plugged in, /dev/sda can be a different
# disk — and every later step would work on it (void#44). The partition the data
# was found on is the only reliable anchor: all names are recomputed from it.
# Returns 1 when the config and the disks do not add up.
rebase_on_found_partition() {
    local found="${RESUME_FOUND_PARTITION:-}" old="${ROOT_PARTITION:-}"
    [[ -n "${found}" ]] || return 1
    local raw="${found}"

    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        LUKS_NAME="${found#/dev/mapper/}"
        if [[ "${found}" != /dev/mapper/* ]] || ! is_dm_name "${LUKS_NAME}"; then
            eerror "The config says the root is encrypted, but ${found} is not"
            return 1
        fi
        raw=$(luks_backing_device "${LUKS_NAME}")
        old="${LUKS_PARTITION:-}"
    fi

    if ! _same_slot "${old}" "${raw}"; then
        eerror "The config says the root is '${old:-unset}', but the installation is on '${raw:-unknown}'"
        return 1
    fi

    local old_disk new_disk esp_uuid swap_uuid
    old_disk=$(_partition_to_disk "${old}")
    new_disk=$(_partition_to_disk "${raw}")
    # fstab first; before the fstab phase only the config has them
    esp_uuid=$(_fstab_uuid 2 /boot/efi)
    swap_uuid=$(_fstab_uuid 3 swap)

    _rebase_partition ESP_PARTITION "${old_disk}" "${new_disk}" "${esp_uuid:-${ESP_UUID:-}}" || return 1
    if [[ "${SWAP_TYPE:-}" == "partition" ]]; then
        _rebase_partition SWAP_PARTITION "${old_disk}" "${new_disk}" "${swap_uuid:-${SWAP_UUID:-}}" || return 1
    else
        SWAP_PARTITION=""
    fi

    if [[ "${old_disk}" != "${new_disk}" ]]; then
        ewarn "The disk is ${new_disk} now (it was ${old_disk} when the installation started)"
    fi
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then LUKS_PARTITION="${raw}"; fi
    ROOT_PARTITION="${found}"
    TARGET_DISK=$(whole_disk_of "${raw}")
    # Shrinking was part of the disks phase, which is behind us
    unset SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB
    export LUKS_NAME LUKS_PARTITION ROOT_PARTITION SWAP_PARTITION TARGET_DISK
}

# refresh_detected_oses — Look for the other systems again
#
# The recovered list names partitions of the first boot. Only when there was
# one: after the auto scheme it is empty on purpose.
refresh_detected_oses() {
    if [[ -n "${DETECTED_OSES_SERIALIZED:-}" ]]; then
        WINDOWS_DETECTED=0
        MACOS_DETECTED=0
        detect_esp
        detect_installed_oses
        # The half-installed Void is not "another system"
        unset "DETECTED_OSES[${RESUME_FOUND_PARTITION}]"
        serialize_detected_oses
        LINUX_DETECTED=0
    fi
    deserialize_detected_oses
}

# --- The wizard opened by --resume (void#48) ---

# resume_disk — the disk the interrupted installation is on (empty: not resuming)
resume_disk() {
    [[ -n "${RESUME_FOUND_PARTITION:-}" ]] || return 0
    whole_disk_of "${RESUME_FOUND_PARTITION}"
}

# resuming_in_wizard — is the installation being continued, not replaced?
resuming_in_wizard() {
    [[ -n "${RESUME_FOUND_PARTITION:-}" && "${ROOT_PARTITION:-}" == "${RESUME_FOUND_PARTITION}" ]]
}

# resume_keep_layout — What is on the disk decides, not what the wizard asked
# The filesystem screens know nothing about an existing installation.
resume_keep_layout() {
    FILESYSTEM="${RESUME_FOUND_FSTYPE}"
    LUKS_ENABLED="no"
    LUKS_PARTITION=""
    if [[ "${RESUME_FOUND_PARTITION}" == /dev/mapper/* ]]; then
        LUKS_PARTITION=$(luks_backing_device "${RESUME_FOUND_PARTITION#/dev/mapper/}")
        if [[ -n "${LUKS_PARTITION}" ]]; then
            LUKS_ENABLED="yes"
            LUKS_NAME="${RESUME_FOUND_PARTITION#/dev/mapper/}"
        fi
    fi
    export FILESYSTEM LUKS_ENABLED LUKS_PARTITION LUKS_NAME
}

# resume_abandon — Another disk was chosen: from here on a new installation
#
# The interrupted one stays exactly as it is, checkpoints included, so --resume
# can still pick it up. Only this machine's copy goes, and the old root is let go
# of — left mounted, it would be taken for the new one.
resume_abandon() {
    if [[ -n "${RESUME_FOUND_PARTITION:-}" ]]; then
        einfo "New installation on ${TARGET_DISK:-?}; the one on ${RESUME_FOUND_PARTITION} is left as it is"
    fi
    local mapping=""
    if [[ "${RESUME_FOUND_PARTITION:-}" == /dev/mapper/* ]]; then
        mapping="${RESUME_FOUND_PARTITION#/dev/mapper/}"
        [[ -n "$(luks_backing_device "${mapping}")" ]] || mapping=""
    fi
    release_mountpoint
    if [[ -n "${mapping}" ]]; then luks_close "${mapping}"; fi

    rm -rf "${CHECKPOINT_DIR}"
    MODE="full"
    RESUME_FOUND_PARTITION=""
    RESUME_FOUND_FSTYPE=""
    export RESUME_FOUND_PARTITION RESUME_FOUND_FSTYPE
}
