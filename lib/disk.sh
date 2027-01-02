#!/usr/bin/env bash
# disk.sh — Two-phase disk operations (plan -> execute), UUID persistence
# Uses sfdisk (util-linux) for atomic GPT partitioning
source "${LIB_DIR}/protection.sh"

# Action queue for two-phase disk operations
declare -ga DISK_ACTIONS=()
declare -ga DISK_STDIN=()
# Parallel to DISK_STDIN: 1 marks a payload that must never be logged or
# placed on a command line (LUKS passphrase).
declare -ga DISK_SECRET=()
# Set for an action that must not be skipped when it fails: the next one would cut off data
declare -ga DISK_CRITICAL=()

# --- Phase 1: Planning ---

# Dual-boot root created in free space: 1 = its device is still to be found
# after sfdisk, and the partitions that were on the disk right before.
_DUALBOOT_RESOLVE_ROOT=0
_DUALBOOT_PARTS_BEFORE=""

# disk_plan_reset — Clear the action queue
disk_plan_reset() {
    DISK_ACTIONS=()
    DISK_STDIN=()
    DISK_SECRET=()
    DISK_CRITICAL=()
    _DUALBOOT_RESOLVE_ROOT=0
    _DUALBOOT_PARTS_BEFORE=""
}

# disk_plan_add — Add an action to the queue (no stdin)
# Usage: disk_plan_add "description" command [args...]
disk_plan_add() {
    local desc="$1"
    shift
    local cmd
    cmd=$(printf '%q ' "$@")
    DISK_ACTIONS+=("${desc}|||${cmd}")
    DISK_STDIN+=("")
    DISK_SECRET+=("0")
}

# disk_plan_add_stdin — Add an action with stdin data
# Usage: disk_plan_add_stdin "description" "stdin_data" command [args...]
disk_plan_add_stdin() {
    local desc="$1" stdin="$2"
    shift 2
    local cmd
    cmd=$(printf '%q ' "$@")
    DISK_ACTIONS+=("${desc}|||${cmd}")
    DISK_STDIN+=("${stdin}")
    DISK_SECRET+=("0")
}

# disk_plan_add_secret_stdin — Same, but the stdin payload is a secret.
# Two things change for secrets: disk_plan_show masks the payload instead of
# writing it to the log, and disk_execute_plan passes it through the
# environment rather than interpolating it into a `bash -c` string (which
# would expose a LUKS passphrase in `ps`).
disk_plan_add_secret_stdin() {
    local desc="$1" stdin="$2"
    shift 2
    local cmd
    cmd=$(printf '%q ' "$@")
    DISK_ACTIONS+=("${desc}|||${cmd}")
    DISK_STDIN+=("${stdin}")
    DISK_SECRET+=("1")
}

# disk_plan_show — Display planned actions
disk_plan_show() {
    local i
    einfo "Planned disk operations:"
    for (( i = 0; i < ${#DISK_ACTIONS[@]}; i++ )); do
        local desc="${DISK_ACTIONS[$i]%%|||*}"
        einfo "  $((i + 1)). ${desc}"
        if [[ -n "${DISK_STDIN[$i]:-}" ]]; then
            if [[ "${DISK_SECRET[$i]:-0}" == "1" ]]; then
                elog "    stdin: (secret withheld)"
            else
                elog "    stdin script: ${DISK_STDIN[$i]}"
            fi
        fi
    done
}

# disk_plan_auto — Generate auto-partitioning plan using sfdisk
disk_plan_auto() {
    local disk="${TARGET_DISK}"
    local fs="${FILESYSTEM:-ext4}"
    local swap_type="${SWAP_TYPE:-zram}"
    local swap_size="${SWAP_SIZE_MIB:-${SWAP_DEFAULT_SIZE_MIB}}"

    disk_plan_reset

    # Leftovers from manual mode or an earlier config are not in this plan
    SWAP_PARTITION=""
    LUKS_PARTITION=""

    # Build sfdisk script — single atomic operation for all partitions
    local sfdisk_script="label: gpt"$'\n'
    sfdisk_script+="start=1MiB, size=${ESP_SIZE_MIB}MiB, type=${GPT_TYPE_EFI}, name=ESP"$'\n'

    if [[ "${swap_type}" == "partition" ]]; then
        sfdisk_script+="size=${swap_size}MiB, type=${GPT_TYPE_SWAP}, name=swap"$'\n'
    fi

    # Root partition — no size= means remaining space
    sfdisk_script+="type=${GPT_TYPE_LINUX}, name=linux"$'\n'

    disk_plan_add_stdin "Create GPT partition table and partitions on ${disk}" \
        "${sfdisk_script}" \
        sfdisk --force --no-reread "${disk}"

    # Determine partition device names
    local part_prefix="${disk}"
    # Handle NVMe and other numbered device names
    if [[ "${disk}" =~ [0-9]$ ]]; then
        part_prefix="${disk}p"
    fi

    local part_num=1
    ESP_PARTITION="${part_prefix}${part_num}"
    disk_plan_add "Format ESP as FAT32" \
        mkfs.vfat -F 32 -n EFI "${ESP_PARTITION}"
    (( part_num++ ))

    if [[ "${swap_type}" == "partition" ]]; then
        SWAP_PARTITION="${part_prefix}${part_num}"
        disk_plan_add "Format swap partition" \
            mkswap -L swap "${SWAP_PARTITION}"
        (( part_num++ ))
    fi

    ROOT_PARTITION="${part_prefix}${part_num}"

    # LUKS: the partition itself becomes the container, and everything after
    # this point (mkfs, mount, fstab) works on /dev/mapper/<name> instead.
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        LUKS_PARTITION="${ROOT_PARTITION}"
        _plan_luks_setup "${LUKS_PARTITION}"
        ROOT_PARTITION="/dev/mapper/${LUKS_NAME:-cryptroot}"
        export LUKS_PARTITION
    fi

    case "${fs}" in
        ext4)
            disk_plan_add "Format root as ext4" \
                mkfs.ext4 -L void "${ROOT_PARTITION}"
            ;;
        btrfs)
            disk_plan_add "Format root as btrfs" \
                mkfs.btrfs -f -L void "${ROOT_PARTITION}"
            ;;
        xfs)
            disk_plan_add "Format root as XFS" \
                mkfs.xfs -f -L void "${ROOT_PARTITION}"
            ;;
    esac

    export ESP_PARTITION ROOT_PARTITION SWAP_PARTITION

    einfo "Auto-partition plan generated for ${disk}"
}

# --- LUKS helpers ---

# luks_prompt_passphrase — Ask for the passphrase twice and verify.
# Sets _LUKS_PASSPHRASE (a plain global, deliberately NOT in CONFIG_VARS:
# config_save would write it to disk, and a passphrase in a file defeats the
# point of encrypting the disk). A resumed run therefore asks again.
luks_prompt_passphrase() {
    local pass1 pass2

    while true; do
        pass1=$(dialog_passwordbox "LUKS Passphrase" \
            "Enter the passphrase for the encrypted root partition.\n\n\
You will type this at every boot. There is NO recovery if\n\
you forget it — the data is gone.") || return 1

        if [[ ${#pass1} -lt 8 ]]; then
            dialog_msgbox "Passphrase Too Short" \
                "Use at least 8 characters." || true
            continue
        fi

        pass2=$(dialog_passwordbox "Confirm Passphrase" \
            "Enter the same passphrase again:") || return 1

        if [[ "${pass1}" == "${pass2}" ]]; then
            break
        fi

        dialog_msgbox "Passphrases Differ" "The two entries did not match." || true
    done

    _LUKS_PASSPHRASE="${pass1}"
    return 0
}

# _plan_luks_setup — Queue LUKS container creation + open.
#
# Two details that are easy to get wrong:
#   - GRUB's LUKS2 support is limited (PBKDF2 only, not the default Argon2i),
#     so the container is created as LUKS1. GRUB must read the container
#     itself because /boot lives on the encrypted root.
#   - The passphrase is fed through stdin (`--key-file -`), never as an
#     argument, and the plan entry is marked secret so it stays out of the log.
#
# Always a NEW container. mkfs follows in the same plan, so whatever the partition
# holds is lost either way — but a header left by a previous encrypted system at
# the same place used to be opened with the new passphrase instead, which failed
# after the partition table had already been rewritten (void#45). Going on with an
# existing installation is not decided here: --resume never gets to a disk plan.
_plan_luks_setup() {
    local part="$1"
    local name="${LUKS_NAME:-cryptroot}"
    local passphrase="${_LUKS_PASSPHRASE:-}"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        disk_plan_add "Set up LUKS encryption on ${part}" \
            bash -c "echo '[DRY-RUN] Would set up LUKS on ${part}'"
        return 0
    fi

    if [[ -z "${passphrase}" ]]; then
        # Reached when installing from a saved config (`--install`): the
        # config never carries the passphrase, so ask for it now.
        luks_prompt_passphrase || die "LUKS enabled but no passphrase given"
        passphrase="${_LUKS_PASSPHRASE}"
    fi

    disk_plan_add_secret_stdin "Set up LUKS encryption on ${part}" \
        "${passphrase}" \
        cryptsetup luksFormat --batch-mode --type luks1 --key-file - "${part}"

    # The mapping created here is the one mkfs and the whole install run
    # against. Opening it without --allow-discards would leave discard off for
    # the entire installation even though the installed system will have it on
    # (crypttab + cmdline, lib/luks.sh) — mkfs would then skip its initial
    # discard, which is exactly the moment where it is worth the most.
    local -a open_args=(luksOpen --key-file -)
    if [[ "${LUKS_ALLOW_DISCARDS:-no}" == "yes" ]]; then
        open_args+=(--allow-discards)
    fi

    # No "already open" shortcut: a mapping of this name that is open now belongs
    # to another disk, and mkfs comes next (void#46). Paths and the name go in as
    # positional arguments, never pasted into the script text.
    disk_plan_add_secret_stdin "Open LUKS container as /dev/mapper/${name}" \
        "${passphrase}" \
        bash -c 'cryptsetup "${@:3}" "$1" "$2"' \
        -- "${part}" "${name}" "${open_args[@]}"

    # Second key slot holding a random keyfile, so the installed system asks
    # for the passphrase once (GRUB) instead of twice (GRUB + initramfs).
    disk_plan_add_secret_stdin "Add initramfs keyfile to the LUKS container" \
        "${passphrase}" \
        bash -c 'umask 077 && rm -f "$2" && dd if=/dev/urandom of="$2" bs=512 count=8 status=none && chmod 000 "$2" && cryptsetup luksAddKey --key-file - "$1" "$2" || { rm -f "$2"; exit 1; }' \
        -- "${part}" "${LUKS_KEYFILE_STAGE:-/tmp/void-installer-luks.key}"
}

# luks_open_for_resume — Open the LUKS container outside the planning path.
# Used by --resume and by the early mount in tui/progress.sh, where the disk
# plan never runs but the filesystem still has to be reachable.
luks_open_for_resume() {
    local part="${LUKS_PARTITION:-}"
    local name="${LUKS_NAME:-cryptroot}"

    [[ "${LUKS_ENABLED:-no}" == "yes" ]] || return 0
    [[ -b "${part}" ]] || return 1
    if [[ -b "/dev/mapper/${name}" ]]; then
        # An open mapping of the same name can belong to another disk (void#46)
        same_device "$(luks_backing_device "${name}")" "${part}" && return 0
        eerror "/dev/mapper/${name} is open, but not on ${part}. Close it first (cryptsetup close ${name})"
        return 1
    fi

    local passphrase="${_LUKS_PASSPHRASE:-}"
    if [[ -z "${passphrase}" ]]; then
        # A resumed run has no passphrase in memory — the config deliberately
        # never stores it. Ask again rather than failing silently.
        passphrase=$(dialog_passwordbox "LUKS Passphrase" \
            "Enter the passphrase for the encrypted partition\n${part}:") || return 1
    fi

    # Full `if`, not `[[ … ]] && …`: under set -e a false test would make the
    # whole and-list return 1 and take the installer down with it.
    local -a open_args=(luksOpen --key-file -)
    if [[ "${LUKS_ALLOW_DISCARDS:-no}" == "yes" ]]; then
        open_args+=(--allow-discards)
    fi

    _VOID_SECRET_STDIN="${passphrase}" \
        bash -c 'printf "%s" "${_VOID_SECRET_STDIN}" | cryptsetup "${@:3}" "$1" "$2"' \
        -- "${part}" "${name}" "${open_args[@]}" || return 1

    einfo "Opened LUKS container ${part} as /dev/mapper/${name}"
    return 0
}

# luks_close — Close the container (used when unmounting the target).
# $1 — mapping name, default: the one this installation uses
luks_close() {
    local name="${1:-${LUKS_NAME:-cryptroot}}"
    [[ -b "/dev/mapper/${name}" ]] || return 0
    cryptsetup luksClose "${name}" 2>/dev/null \
        || ewarn "Could not close LUKS container ${name}"
}

# --- Shrink helpers ---

# disk_get_free_space_mib — Size of the largest single free area, in MiB
# Returns 0 if there is none or on error.
#
# Not the total: sfdisk --append uses one area, so two 8 GiB holes are no place
# for a 10 GiB system.
disk_get_free_space_mib() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_FREE_SPACE_MIB:-0}"
        return 0
    fi
    local area; area=$(_largest_free_area "$1")
    echo "${area##* }"
}

# _largest_free_area — "<first MiB> <size in MiB>" of the largest area on disk $1 that a
# new partition can take, counted between whole MiB
_largest_free_area() {
    local sector_size room lo=0 hi=0
    sector_size=$(blockdev --getss "$1" 2>/dev/null) || sector_size=""
    [[ "${sector_size}" =~ ^[1-9][0-9]*$ ]] || sector_size=512
    room=$(_mbr_room "$1")
    case "${room}" in
        any)  ;;
        none) echo "0 0"; return 0 ;;
        *)    read -r lo hi <<< "${room}" ;;
    esac
    { sfdisk --list-free "$1" 2>/dev/null || true; } | awk -v per_mib="$(( 1048576 / sector_size ))" -v lo="${lo}" -v hi="${hi}" '
        NF >= 3 && $1 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ {
            if (hi > 0 && ($1 + 0 < lo || $1 + $3 > hi)) next
            first = int(($1 + per_mib - 1) / per_mib); mib = int(($1 + $3) / per_mib) - first
            if (mib > size) { start = first; size = mib }
        }
        END { printf "%d %d\n", start, size }'
}

# _mbr_room — Where disk $1 can take one more partition: "any", "none", or
# "<first sector> <end>" of the extended partition
#
# An MBR has four slots. With all of them taken the largest free area can be out of
# reach, and only the inside of an extended partition is left.
_mbr_room() {
    { sfdisk --dump "$1" 2>/dev/null || true; } | awk -v disk="$1" '
        $1 == "label:" { mbr = ($2 == "dos") }
        index($1, disk) == 1 {
            number = substr($1, length(disk) + 1); sub(/^p/, "", number)
            if (number + 0 > 4) next
            taken++; line = $0; gsub(/= +/, "=", line); gsub(/,/, "", line); n = split(line, field, " ")
            for (i = 1; i <= n; i++) {
                if (field[i] ~ /^start=/) start = substr(field[i], 7)
                if (field[i] ~ /^size=/) size = substr(field[i], 6)
                if (field[i] ~ /^type=0?(5|f|F|85)$/) inside = sprintf("%s %.0f", start, start + size)
            }
        }
        END { print (!mbr || taken < 4) ? "any" : (inside != "" ? inside : "none") }'
}

# disk_get_partition_size_mib — Get partition size in MiB
disk_get_partition_size_mib() {
    local part="$1"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_PART_SIZE_MIB:-0}"
        return 0
    fi

    local bytes
    bytes=$(lsblk -bno SIZE "${part}" 2>/dev/null | head -1) || bytes=0
    echo $(( bytes / 1024 / 1024 ))
}

# disk_get_partition_used_mib — Get used space on partition in MiB
# Supports ntfs, ext4, btrfs. Returns 0 on error or unsupported.
disk_get_partition_used_mib() {
    local part="$1" fstype="$2"

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        echo "${_DRY_RUN_PART_USED_MIB:-0}"
        return 0
    fi

    case "${fstype}" in
        ntfs)
            local info
            info=$(ntfsresize --info --force --no-action "${part}" 2>/dev/null) || { echo 0; return 0; }
            local bytes
            bytes=$(echo "${info}" | sed -n 's/.*resize at \([0-9]*\) bytes.*/\1/p' | head -1) || true
            if [[ -n "${bytes}" ]]; then
                echo $(( bytes / 1024 / 1024 ))
            else
                echo 0
            fi
            ;;
        ext4)
            local dump
            dump=$(dumpe2fs -h "${part}" 2>/dev/null) || { echo 0; return 0; }
            local block_count free_blocks block_size
            block_count=$(echo "${dump}" | sed -n 's/^Block count:[[:space:]]*//p' | head -1) || true
            free_blocks=$(echo "${dump}" | sed -n 's/^Free blocks:[[:space:]]*//p' | head -1) || true
            block_size=$(echo "${dump}" | sed -n 's/^Block size:[[:space:]]*//p' | head -1) || true
            if [[ -n "${block_count}" && -n "${free_blocks}" && -n "${block_size}" ]]; then
                echo $(( (block_count - free_blocks) * block_size / 1024 / 1024 ))
            else
                echo 0
            fi
            ;;
        btrfs)
            local tmpdir
            tmpdir=$(mktemp -d) || { echo 0; return 0; }
            if mount_untouched "${part}" btrfs "${tmpdir}"; then
                local used_bytes
                used_bytes=$(btrfs filesystem usage -b "${tmpdir}" 2>/dev/null \
                    | sed -n 's/^[[:space:]]*Used:[[:space:]]*//p' | head -1) || true
                release_untouched "${tmpdir}" || true
                rmdir "${tmpdir}" 2>/dev/null || true
                if [[ -n "${used_bytes}" ]]; then
                    echo $(( used_bytes / 1024 / 1024 ))
                else
                    echo 0
                fi
            else
                rmdir "${tmpdir}" 2>/dev/null || true
                echo 0
            fi
            ;;
        *)
            echo 0
            ;;
    esac
}

# disk_can_shrink_fstype — Check if filesystem type can be shrunk
# Returns 0 (true) for ntfs/ext4/btrfs, 1 (false) otherwise
disk_can_shrink_fstype() {
    local fstype="$1"
    case "${fstype}" in
        ntfs|ext4|btrfs) return 0 ;;
        *) return 1 ;;
    esac
}

# _partition_number <device> <disk> — Its number in the partition table of this disk; 1 when it
# is none of its partitions. An open container (vg-root2) and a RAID (/dev/md2) end in a digit
# too, and lie on the disk as well.
_partition_number() {
    local part disk
    part=$(readlink -f "$1" 2>/dev/null) || return 1
    disk=$(readlink -f "$2" 2>/dev/null) || return 1
    if [[ "${disk}" =~ [0-9]$ ]]; then disk+="p"; fi
    [[ "${part}" == "${disk}"* && "${part#"${disk}"}" =~ ^[1-9][0-9]*$ ]] || return 1
    echo "${part#"${disk}"}"
}

# disk_plan_shrink — Add shrink actions to DISK_ACTIONS[]
# Requires: SHRINK_PARTITION, SHRINK_PARTITION_FSTYPE, SHRINK_NEW_SIZE_MIB
# 1 when it must not be done, the reason in _SHRINK_REFUSED: during the phases an eerror goes
# to the log only, and the run ended with "exited with code 1" and nothing else.
disk_plan_shrink() {
    local part="${SHRINK_PARTITION}"
    local fstype="${SHRINK_PARTITION_FSTYPE:-}"
    local new_size="${SHRINK_NEW_SIZE_MIB}"
    local disk="${TARGET_DISK}"
    local i first=${#DISK_ACTIONS[@]}

    # Anything else would resize the wrong entry of the table: that of the number its name ends in
    local part_num
    if ! part_num=$(_partition_number "${part}" "${disk}"); then
        _SHRINK_REFUSED="it is not a partition of ${disk}"
        return 1
    fi

    # Hard safety gate #1: never resize an encrypted volume. BitLocker can look
    # like plain ntfs to lsblk, so the fstype check below would let it through and
    # ntfsresize would operate on ciphertext. Same reasoning as the used-space
    # gate under it: this path is reachable from a hand-edited preset or an
    # inferred --resume config, without the wizard ever running.
    local _blp
    for _blp in ${BITLOCKER_PARTITIONS:-}; do
        if [[ "${part}" == "${_blp}" ]]; then
            _SHRINK_REFUSED="it is a BitLocker-encrypted volume, which no Linux tool can resize. Shrink it from Windows instead"
            return 1
        fi
    done

    # Hard safety gate #2, independent of the TUI shrink wizard: never shrink a
    # partition below the space it is actually using (+1 GiB margin). The
    # wizard normally enforces this, but disk_plan_shrink can also be reached
    # from a hand-edited preset or an inferred --resume config where the value
    # is untrusted — shrinking below used data destroys the filesystem.
    local used_mib margin=1024
    used_mib=$(disk_get_partition_used_mib "${part}" "${fstype}")
    if [[ "${used_mib}" =~ ^[0-9]+$ && "${used_mib}" -gt 0 ]] && \
       [[ "${new_size}" -lt $(( used_mib + margin )) ]]; then
        _SHRINK_REFUSED="the requested ${new_size} MiB is below the used space ${used_mib} MiB + ${margin} MiB safety margin"
        return 1
    fi

    einfo "Planning shrink: ${part} (${fstype}) -> ${new_size} MiB"

    # The size is read back after every resize. The next action cuts the entry in the table, so
    # a filesystem that is still bigger, whatever the program has said, would lose its end.
    # shellcheck disable=SC2016  # expanded by the bash that runs the action
    local read_back='[ -n "${size}" ] && [ "${size}" -gt 0 ] || { echo "cannot read back the size of ${part}" >&2; exit 1; }
size=$(( (size + 1048575) / 1048576 ))
[ "${size}" -le "${new}" ] || { echo "${part} still has ${size} MiB, not ${new} MiB" >&2; exit 1; }'

    case "${fstype}" in
        ntfs)
            # In bytes: M is a million here. 1 MiB less than the partition, which has a copy of the
            # boot sector behind the filesystem.
            local ntfs_size=$(( (new_size - 1) * 1048576 ))
            # Dry-run first: ntfsresize --no-action validates the target size
            # against the actual NTFS layout and fails harmlessly if it would
            # truncate data, before the destructive resize runs.
            disk_plan_add "Validate NTFS shrink on ${part} (dry-run)" \
                ntfsresize --no-action --force --size "${ntfs_size}" "${part}"
            # shellcheck disable=SC2016
            disk_plan_add "Shrink NTFS filesystem on ${part}" \
                bash -c 'set -eu; part="$1" new=$(( $2 - 1 ))
ntfsresize --force --size "$3" "${part}"
size=$(LC_ALL=C ntfsresize --info --force --no-action "${part}" 2>/dev/null | sed -n "s/.*urrent volume size: *\([0-9]*\) bytes.*/\1/p" | head -1)
'"${read_back}" _ "${part}" "${new_size}" "${ntfs_size}"
            ;;
        ext4)
            # 1 means "errors corrected", as after a power cut in the middle of this, and 2
            # that besides a reboot is advised, which is for a mounted one
            # shellcheck disable=SC2016
            disk_plan_add "Check ext4 filesystem on ${part}" \
                bash -c 'rc=0; e2fsck -f -y "$1" || rc=$?; [ "${rc}" -le 2 ]' _ "${part}"
            # shellcheck disable=SC2016
            disk_plan_add "Shrink ext4 filesystem on ${part}" \
                bash -c 'set -eu; part="$1" new="$2"
resize2fs "${part}" "${new}M"
count=$(LC_ALL=C dumpe2fs -h "${part}" 2>/dev/null | sed -n "s/^Block count: *\([0-9]*\).*/\1/p" | head -1)
block=$(LC_ALL=C dumpe2fs -h "${part}" 2>/dev/null | sed -n "s/^Block size: *\([0-9]*\).*/\1/p" | head -1)
size=$(( ${count:-0} * ${block:-0} ))
'"${read_back}" _ "${part}" "${new_size}"
            ;;
        btrfs)
            # A size alone is for the first device of a btrfs, and on two disks that can be the
            # other one: its end would be freed and the end of this partition cut off.
            # shellcheck disable=SC2016
            disk_plan_add "Shrink btrfs filesystem on ${part}" \
                bash -c 'set -eu; part=$(readlink -f "$1") new="$2"
tmp=$(mktemp -d /tmp/void-shrink-XXXXXX)
mount "${part}" "${tmp}" || { rmdir "${tmp}"; exit 1; }
device() { LC_ALL=C btrfs filesystem show --raw "${tmp}" 2>/dev/null | sed -n "s|^[[:space:]]*devid[[:space:]]*\([0-9]*\)[[:space:]]*size[[:space:]]*\([0-9]*\).*path ${part}\$|\\$1|p" | head -1; }
id=$(device 1); rc=1; size=""
if [ -n "${id}" ]; then
    rc=0; btrfs filesystem resize "${id}:${new}M" "${tmp}" || rc=$?
    size=$(device 2)
else
    echo "btrfs does not say which of its devices ${part} is" >&2
fi
umount "${tmp}"; rmdir "${tmp}"
[ "${rc}" -eq 0 ] || exit "${rc}"
'"${read_back}" _ "${part}" "${new_size}"
            ;;
        *)
            # Its entry in the table would be cut, and what is in it would not be smaller
            _SHRINK_REFUSED="the filesystem to shrink has to be ntfs, ext4 or btrfs, not '${fstype}'"
            return 1
            ;;
    esac

    # Resize partition table entry
    disk_plan_add_stdin "Resize partition table entry ${part_num} on ${disk}" \
        ",${new_size}MiB"$'\n' \
        sfdisk --force --no-reread -N "${part_num}" "${disk}"
    for (( i = first; i < ${#DISK_ACTIONS[@]}; i++ )); do DISK_CRITICAL[i]=1; done

    # Re-reading the table is not planned here: disk_execute_plan does it after
    # every sfdisk and checks the result.
}

# _disk_plan_dualboot_root — queue LUKS (if enabled) and mkfs for ROOT_PARTITION
_disk_plan_dualboot_root() {
    # LUKS goes between partitioning and mkfs: the filesystem is created inside
    # the container, not on the bare partition.
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        # A config saved by an earlier attempt names the mapping, not the partition
        if [[ "${ROOT_PARTITION}" != /dev/mapper/* ]]; then LUKS_PARTITION="${ROOT_PARTITION}"; fi
        _plan_luks_setup "${LUKS_PARTITION}"
        ROOT_PARTITION="/dev/mapper/${LUKS_NAME:-cryptroot}"
        export LUKS_PARTITION
    fi

    case "${FILESYSTEM:-ext4}" in
        ext4)  disk_plan_add "Format root as ext4"  mkfs.ext4 -L void "${ROOT_PARTITION}" ;;
        btrfs) disk_plan_add "Format root as btrfs" mkfs.btrfs -f -L void "${ROOT_PARTITION}" ;;
        xfs)   disk_plan_add "Format root as XFS"   mkfs.xfs -f -L void "${ROOT_PARTITION}" ;;
    esac
    export ROOT_PARTITION
}

# _require_room_for_root <largest free area in MiB> <what has happened so far>
# The size asked for has to fit. Taking less without a word would be a surprise, taking
# all of it is what the size was given to prevent.
_require_room_for_root() {
    if [[ -n "${ROOT_SIZE_MIB:-}" ]] && (( ROOT_SIZE_MIB > $1 )); then
        die "The partition for Void is to have ${ROOT_SIZE_MIB} MiB, and there is room for $1 MiB on ${TARGET_DISK} — $2"
    fi
}

# disk_plan_dualboot — Generate dual-boot partitioning plan
disk_plan_dualboot() {
    local disk="${TARGET_DISK}"

    disk_plan_reset

    # Checked before anything is planned: mkfs comes after the table has changed
    case "${FILESYSTEM:-ext4}" in
        ext4|btrfs|xfs) ;;
        *) die "Unsupported FILESYSTEM '${FILESYSTEM}' — nothing has been changed on ${disk}" ;;
    esac

    # The partition number goes to sfdisk together with TARGET_DISK. From another
    # disk (a hand-written config) it would resize whatever has that number here.
    local part
    for part in "${SHRINK_PARTITION:-}" "${LUKS_PARTITION:-}" "${ROOT_PARTITION:-}"; do
        [[ -n "${part}" && "${part}" != /dev/mapper/* ]] || continue
        same_device "$(whole_disk_of "${part}")" "${disk}" || \
            die "${part} is not on ${disk} — nothing has been changed"
    done
    if [[ "${ROOT_PARTITION:-}" == /dev/mapper/* && -z "${LUKS_PARTITION:-}" ]]; then
        die "The configuration does not say which partition ${ROOT_PARTITION} is on — nothing has been changed"
    fi

    # The partition added by an earlier run with the same config file is used again.
    # The space for it has been made already, so there is nothing to shrink.
    if [[ -z "${ROOT_PARTITION:-}" && -n "${CREATED_ROOT:-}" && "${DRY_RUN:-0}" != "1" ]]; then
        part=$(_find_created_root)
        if [[ -n "${part}" ]]; then
            _require_unfinished "${part}"
            einfo "Using ${part} again, created by an earlier attempt that did not finish"
            ROOT_PARTITION="${part}" SHRINK_PARTITION=""
        fi
    fi

    # Before anything is shrunk for a partition that cannot be created
    if [[ -z "${ROOT_PARTITION:-}" && "${DRY_RUN:-0}" != "1" ]]; then
        local room; room=$(_mbr_room "${disk}")
        if [[ "${room}" == "none" ]]; then
            die "${disk} has an MBR partition table with all four places taken — nothing has been changed. Delete a partition or use an existing one"
        elif [[ "${room}" != "any" && "${SHRINK_PARTITION:-}" =~ [^0-9][1-4]$ ]]; then
            die "All four places in the MBR partition table of ${disk} are taken, so the space from ${SHRINK_PARTITION} could not be used — nothing has been changed"
        fi
    fi

    # A size that does not fit is found out before anything is shrunk or created. What
    # shrinking gives is counted by itself, not added to the free area: that one can lie
    # elsewhere, and then somebody else's partition would be smaller for nothing. A MiB
    # less, for aligning the start.
    if [[ -z "${ROOT_PARTITION:-}" && -n "${ROOT_SIZE_MIB:-}" && "${DRY_RUN:-0}" != "1" ]]; then
        local area room_mib size_mib
        area=$(_largest_free_area "${disk}"); room_mib="${area##* }"
        if [[ -n "${SHRINK_PARTITION:-}" ]]; then
            size_mib=$(disk_get_partition_size_mib "${SHRINK_PARTITION}")
            size_mib=$(( size_mib - SHRINK_NEW_SIZE_MIB - 1 ))
            if (( size_mib > room_mib )); then room_mib=${size_mib}; fi
        fi
        _require_room_for_root "${room_mib}" "nothing has been changed"
    fi

    # Shrink existing partition first if requested
    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        disk_plan_shrink || die "Refusing to shrink ${SHRINK_PARTITION}: ${_SHRINK_REFUSED}. Nothing has been changed"
    fi

    # ESP is reused, never formatted
    einfo "Reusing existing ESP: ${ESP_PARTITION}"

    if [[ -z "${ROOT_PARTITION:-}" ]]; then
        # The NUMBER of the new partition cannot be known yet and must not be
        # guessed: sfdisk --append takes the first free one. With partitions 1,
        # 2, 4 it creates 3, while "how many there are + 1" and "the last one on
        # the list" both say 4 — somebody else's data. So nothing that formats is
        # planned here; disk_execute_plan finds the partition once it exists.

        # Ask for the passphrase now, not in the middle of partitioning
        if [[ "${LUKS_ENABLED:-no}" == "yes" && "${DRY_RUN:-0}" != "1" && -z "${_LUKS_PASSPHRASE:-}" ]]; then
            luks_prompt_passphrase || die "LUKS enabled but no passphrase given"
        fi
        # Without a size sfdisk takes the whole free area (void#30)
        disk_plan_add_stdin "Create root partition in free space${ROOT_SIZE_MIB:+ (${ROOT_SIZE_MIB} MiB)}" \
            "${ROOT_SIZE_MIB:+size=${ROOT_SIZE_MIB}MiB, }type=${GPT_TYPE_LINUX}, name=linux"$'\n' \
            sfdisk --append --force --no-reread "${disk}"
        _DUALBOOT_RESOLVE_ROOT=1
        einfo "The new partition will be formatted as ${FILESYSTEM:-ext4} once sfdisk has created it"
    else
        _disk_plan_dualboot_root
    fi

    einfo "Dual-boot plan generated"
}

# --- Phase 2: Execution ---

# _devices_to_release — What the plan is about to change, and all built on it
# One "device type" per line, children before parents.
#
# auto rewrites the whole disk. dual-boot shares it with other systems, and those
# may have their own LUKS or LVM open right now (the installer can be started from
# one of them), so there only the partitions being changed count.
_devices_to_release() {
    local -a roots=("${TARGET_DISK}")
    if [[ "${PARTITION_SCHEME:-auto}" == "dual-boot" ]]; then
        roots=()
        local part
        # With LUKS the plan has already pointed ROOT_PARTITION at the mapper
        for part in "${SHRINK_PARTITION:-}" "${LUKS_PARTITION:-}" "${ROOT_PARTITION:-}"; do
            if [[ -n "${part}" && "${part}" != /dev/mapper/* ]]; then roots+=("${part}"); fi
        done
        [[ ${#roots[@]} -gt 0 ]] || return 0
    fi

    local listing
    listing=$(lsblk -nrpo NAME,TYPE "${roots[@]}" 2>/dev/null) || return 1
    [[ -n "${listing}" ]] || return 1
    awk '{ line[NR] = $0 } END { for (i = NR; i > 0; i--) print line[i] }' <<< "${listing}"
}

# cleanup_target_disk — Let go of what is about to be partitioned and formatted
#
# Leftovers of an earlier attempt, or what the live medium mounted by itself. The
# mounts to look for are not only those of /dev/sdX1: with LUKS the root is
# mounted from /dev/mapper/<name>, and leaving it there kept the container open
# and made every second attempt fail. Anything still in use afterwards stops the
# installation while nothing has been written.
cleanup_target_disk() {
    local disk="${TARGET_DISK}"

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would cleanup ${disk}"
        return 0
    fi

    einfo "Cleaning up ${disk} (unmounting partitions, deactivating swap)..."

    local listing devices mounts dev kind mnt source
    listing=$(_devices_to_release) \
        || die "Cannot examine ${disk} — refusing to change it"
    # Dual-boot into free space: nothing to let go of
    [[ -n "${listing}" ]] || return 0
    devices=$(awk '{ print $1 }' <<< "${listing}")
    mounts=$(mounts_of "${devices}" | sort -r)

    # Every reason to refuse comes before the first swapoff and umount. `/` sorts
    # last, so found on the way it was reported after /home had been taken away
    # from the running system.
    if grep -x '/' <<< "${mounts}" >/dev/null; then
        die "${disk} holds the system this installer is running from — nothing was changed"
    fi
    _refuse_holders "${listing}" crypt

    # Swap: these partitions, and swap files on their filesystems
    while read -r dev kind; do
        printf -v dev '%b' "${dev}"    # a space is written as \040
        source="${dev}"
        if [[ "${kind}" == "file" ]]; then
            source=$(findmnt -nro SOURCE -T "${dev}" 2>/dev/null) || source=""
        fi
        source="${source%%\[*}"
        [[ -n "${source}" ]] || continue
        grep -xF -- "${source}" <<< "${devices}" >/dev/null || continue
        swapoff "${dev}" 2>/dev/null || die "Cannot turn off swap on ${dev} — nothing was written"
        einfo "Deactivated swap: ${dev}"
    done < <(awk 'NR > 1 { print $1, $2 }' "${PROC_SWAPS:-/proc/swaps}" 2>/dev/null)

    # Mounts, nested ones first
    while IFS= read -r mnt; do
        [[ -z "${mnt}" ]] && continue
        printf -v mnt '%b' "${mnt}"
        if umount "${mnt}" 2>/dev/null || umount -l "${mnt}" 2>/dev/null; then einfo "Unmounted: ${mnt}"; fi
    done <<< "${mounts}"

    # Open LUKS containers, under whatever name
    while read -r dev kind; do
        [[ "${kind}" == "crypt" ]] || continue
        ewarn "Closing LUKS container ${dev}"
        cryptsetup close "${dev##*/}" 2>/dev/null || true
    done <<< "${listing}"

    listing=$(_devices_to_release) \
        || die "Cannot examine ${disk} — refusing to change it"
    _refuse_holders "${listing}"
    if [[ "${PARTITION_SCHEME:-auto}" != "dual-boot" ]]; then _refuse_busy_disk "${disk}"; fi

    einfo "Cleanup of ${disk} complete"
}

# _refuse_holders — Stop when something is stacked on the partitions
# $1 — "device type" lines, $2 — a type that is fine (it is going to be closed)
#
# It would keep the old partitions busy: the kernel would refuse the new table and
# formatting would hit the old boundaries.
_refuse_holders() {
    local holders
    holders=$(awk -v ok="${2:-}" 'NF && $2 != "disk" && $2 != "part" && $2 != ok { print $1 " (" $2 ")" }' <<< "$1" | \
        sort -u | paste -sd' ' -)
    [[ -n "${holders}" ]] || return 0
    die "${TARGET_DISK} is still in use by: ${holders}. Release it (LVM: vgchange -an, RAID: mdadm --stop) and start again. Nothing was written."
}

# _refuse_busy_disk — Stop when a partition is in use behind a lazy unmount
#
# A shell or a copy running on it survives `umount -l`, and then the kernel would
# not take the new table. Asking it to re-read the OLD one is a harmless way to
# find out while nothing has been written.
_refuse_busy_disk() {
    local disk="$1" try out=""
    for try in 1 2 3 4 5; do
        udevadm settle --timeout=5 >/dev/null 2>&1 || true
        out=$(LC_ALL=C blockdev --rereadpt "${disk}" 2>&1) && return 0
        # Anything but "busy" is not an answer to this question
        [[ "${out,,}" == *busy* ]] || return 0
        einfo "${disk} is still busy (try ${try})"
        sleep 1
    done
    die "A program is still using a partition of ${disk}. Close it (lsof, fuser -vm) and start again. Nothing was written."
}

# release_mountpoint — Unmount whatever an earlier attempt left at MOUNTPOINT
#
# It can come from another disk than the one chosen now. mount_filesystems takes
# a mounted root as done, so the new system would be written to the old one
# (void#48).
release_mountpoint() {
    if [[ "${DRY_RUN:-0}" == "1" ]] || ! mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then return 0; fi
    ewarn "Unmounting $(_mounted_root_device), left at ${MOUNTPOINT} by an earlier attempt"
    unmount_filesystems
    if mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
        die "${MOUNTPOINT} cannot be unmounted — nothing was changed"
    fi
}

# _mounted_root_device — what is mounted at MOUNTPOINT (without the [/@] of btrfs)
_mounted_root_device() {
    local source
    source=$(findmnt -nro SOURCE "${MOUNTPOINT}" 2>/dev/null | tail -1) || source=""
    printf '%s' "${source%%\[*}"
}

# wait_for_block_device — wait until a device node actually exists
#
# udev creates nodes asynchronously after partprobe, so "the partition table is
# written" and "the device node is usable" are two different moments. Returns 0
# as soon as the node is there, non-zero if it never shows up within `timeout`
# seconds (default 10) — so the caller can abort instead of formatting a path
# that does not exist.
#
# udevadm is not on every live medium; the [[ -b ]] loop works without it, which
# is why the settle call is tolerant and doubles as the delay when present.
wait_for_block_device() {
    local dev="$1"
    local timeout="${2:-10}"
    local waited=0

    [[ -z "${dev}" ]] && return 0

    while (( waited < timeout )); do
        [[ -b "${dev}" ]] && return 0
        # settle first (it returns as soon as the queue drains), re-check, and
        # only then spend a second. Using settle AS the delay looked tidier but
        # made the timeout meaningless: with an empty udev queue it returns
        # instantly, so the whole loop burned through in microseconds and the
        # helper degenerated into the very race it exists to remove.
        udevadm settle --timeout=1 >/dev/null 2>&1 || true
        [[ -b "${dev}" ]] && return 0
        sleep 1
        (( waited++ )) || true
    done

    [[ -b "${dev}" ]]
}

# _kernel_sees_table — Do the kernel's partitions match the table on the disk?
# SYSFS_BLOCK is overridable for tests.
_kernel_sees_table() {
    local sys="${SYSFS_BLOCK:-/sys/class/block}" dump part start size k_start k_size line
    local factor=1 seen=0 re='^(/[^ ]+) *: *start= *([0-9]+), *size= *([0-9]+)'
    dump=$(sfdisk --dump "$(readlink -f "${TARGET_DISK}")" 2>/dev/null) || return 1    # the kernel knows no links

    while IFS= read -r line; do
        # sysfs counts in 512-byte units, sfdisk in sectors of the disk
        if [[ "${line}" =~ ^sector-size:\ *([0-9]+) ]]; then factor=$(( BASH_REMATCH[1] / 512 )); fi
        [[ "${line}" =~ ${re} ]] || continue
        part="${BASH_REMATCH[1]##*/}" start="${BASH_REMATCH[2]}" size="${BASH_REMATCH[3]}"
        seen=1
        read -r k_start 2>/dev/null < "${sys}/${part}/start" || return 1
        read -r k_size 2>/dev/null < "${sys}/${part}/size" || return 1
        # MBR extended partition: the kernel shows only its first sectors. Nothing in it can be shrunk.
        if [[ "${line}" =~ type=\ *0?(5|f|F|85)(,|$) ]]; then
            [[ "/dev/${part}" != "$(readlink -f "${SHRINK_PARTITION:-/}")" ]] || return 1
            k_size=$(( size * factor ))
        fi
        [[ "${k_start}" -eq $(( start * factor )) && "${k_size}" -eq $(( size * factor )) ]] || return 1
    done <<< "${dump}"
    [[ ${seen} -eq 1 ]]
}

# _reread_partition_table — make the kernel pick up a freshly written table
#
# A node called /dev/sda2 proves nothing: it may be the OLD second partition.
# The error of partprobe used to be ignored, and mkfs would then have run on the
# old boundaries.
_reread_partition_table() {
    local try
    for try in 1 2 3 4 5; do
        # Re-reading as a whole is refused while any partition is in use, which in
        # dual-boot can be a mounted ESP. partx updates them one by one.
        partprobe "${TARGET_DISK}" 2>/dev/null || \
            blockdev --rereadpt "${TARGET_DISK}" 2>/dev/null || \
            partx --update "${TARGET_DISK}" 2>/dev/null || true
        udevadm settle --timeout=5 >/dev/null 2>&1 || true
        if _kernel_sees_table; then return 0; fi
        einfo "The kernel does not see the new partition table yet (try ${try})"
        sleep 1
    done
    die "The new partition table is written, but the kernel still uses the old one. Formatting now would hit the wrong places. Reboot the live medium and start again."
}

# _disk_list_partitions — partitions in the table on disk $1, one node per line
#
# Read from the disk itself, not from the kernel (lsblk): udev re-reads the table
# whenever sfdisk closes the disk, and for a moment the kernel has no partitions
# at all. A list taken then would make somebody else's partition look new.
_disk_list_partitions() {
    sfdisk --dump "$1" 2>/dev/null | awk -v disk="$1" 'index($1, disk) == 1 { print $1 }'
}

# _partition_identity — What partition $2 of disk $1 is, whatever it is called today
# Label, place and (GPT) UUID from the table. A number or a name can belong to another
# partition by the next run.
_partition_identity() {
    sfdisk --dump "$1" 2>/dev/null | awk -v part="$2" '
        $1 == "label-id:" { id = $2 }
        $1 == part { out = id; gsub(/= +/, "="); gsub(/,/, "")
                     for (i = 2; i <= NF; i++) if ($i ~ /^(start|size|uuid)=/) out = out " " $i
                     print out }'
}

# _find_created_root — The partition CREATED_ROOT speaks of, if it is still there
_find_created_root() {
    local part
    while IFS= read -r part; do
        if [[ "$(_partition_identity "${TARGET_DISK}" "${part}")" == "${CREATED_ROOT}" ]]; then echo "${part}"; return 0; fi
    done < <(_disk_list_partitions "${TARGET_DISK}")
}

# _require_unfinished — Stop unless partition $1 holds nothing but our own attempt
#
# The config file outlives it: --resume may have finished that installation since, or
# somebody has put data there. It would be formatted without the question the wizard
# asks, so anything that is not clearly ours to erase ends the run.
_require_unfinished() {
    local part="$1" content problem=""
    content=$(_device_content "${part}")
    case "${content}" in
        blank) return 0 ;;     # it stopped before mkfs
        ext4|btrfs|xfs)
            with_installed_root "${part}" "${content}" _is_resumable "$(get_uuid "${part}" || true)" || \
                _has_no_files "${part}" "${content}" || \
                same_device "${part}" "${_DECLINED_ROOT:-}" || \
                problem="holds a finished system or other files" ;;
        *)  problem="holds ${content}, and the installer cannot tell what is inside" ;;
    esac
    [[ -n "${problem}" ]] || return 0
    die "${part} was created by an earlier run with this configuration, but it ${problem}. Nothing was changed. To finish an interrupted installation, run ./install.sh --resume. To install over it, name it in the config (ROOT_PARTITION='${part}') or delete it: sfdisk --delete ${TARGET_DISK} ${part##*[!0-9]}"
}

# _device_content — What is on device $1: "blank", a filesystem type, or "something …"
# blkid -p looks at the device itself, not into a cache, and tells "nothing there" (2)
# from "cannot say" (8). A partition table has no TYPE, but it is not nothing.
_device_content() {
    local rc=0 type
    if ! dd if="$1" of=/dev/null bs=4096 count=1 status=none 2>/dev/null; then echo "something that cannot be read"; return 0; fi
    blkid -p "$1" >/dev/null 2>&1 || rc=$?
    case ${rc} in
        0) type=$(blkid -p -s TYPE -o value "$1" 2>/dev/null) || type=""
           echo "${type:-something that is not a filesystem}" ;;
        2) echo "blank" ;;
        *) echo "something unclear" ;;
    esac
}

# _has_no_files — Is there nothing but directories on partition $1 ($2 = filesystem)?
# That is what a run leaves that stopped right after mkfs. btrfs from its top level:
# @ says nothing about the other subvolumes, and each of them looks like another
# filesystem, so no -xdev. A search that fails has not proven anything.
#
# Two looks: the first writes nothing, and with a file in sight it was the last one.
# The journal can know of files that are not in their place yet, so "nothing" counts
# only after it has been replayed.
_has_no_files() {
    local mp found="" rc=0 subvol="" look
    if [[ "$2" == "btrfs" ]]; then subvol="subvolid=5"; fi
    mp=$(mktemp -d "${TMPDIR:-/tmp}/void-look.XXXXXX") || return 1
    for look in untouched replayed; do
        if [[ "${look}" == "untouched" ]]; then
            mount_untouched "$1" "$2" "${mp}" "${subvol}" || rc=1
        else
            mount -o "ro${subvol:+,${subvol}}" "$1" "${mp}" 2>/dev/null || rc=1
        fi
        if [[ ${rc} -ne 0 ]]; then break; fi
        found=$(find "${mp}" ! -type d -print -quit 2>/dev/null) || rc=1
        # Still open somewhere, the second look would show what the first one did
        release_untouched "${mp}" || rc=1
        if [[ ${rc} -ne 0 || -n "${found}" ]]; then break; fi
    done
    rmdir "${mp}" 2>/dev/null || true
    [[ ${rc} -eq 0 && -z "${found}" ]]
}

# swap_problem — Why device $1 must not become swap; no output when it may
swap_problem() {
    local dev="$1" kind var content
    kind=$(lsblk -dnro TYPE "${dev}" 2>/dev/null) || kind=""
    case "${kind}" in
        ""|disk|rom|loop) echo "is not a partition"; return 0 ;;
    esac
    for var in ROOT_PARTITION ESP_PARTITION LUKS_PARTITION BOOT_PARTITION; do
        if same_device "${dev}" "${!var:-}"; then echo "is already the ${var%_PARTITION} partition"; return 0; fi
    done
    content=$(_device_content "${dev}")
    case "${content}" in
        blank|swap) ;;
        *) echo "holds ${content}, not swap" ;;
    esac
}

# _remember_created_root — Write CREATED_ROOT into the config file of this run
# One line at the end: the file may be somebody's own, with comments.
_remember_created_root() {
    local rest
    CREATED_ROOT=$(_partition_identity "${TARGET_DISK}" "${ROOT_PARTITION}")
    export CREATED_ROOT
    if [[ -z "${CREATED_ROOT}" ]]; then
        ewarn "Could not describe the new partition: another --install will add one more"
        return 0
    fi
    [[ -f "${CONFIG_FILE}" ]] || return 0
    # Written into the file, not put in its place: it may be a link. $( ) and printf
    # give the last line an end when it had none.
    rest=$(grep -v '^CREATED_ROOT=' "${CONFIG_FILE}") || rest=""
    if [[ -z "${rest}" ]] || ! printf '%s\nCREATED_ROOT=%s\n' "${rest}" "${CREATED_ROOT@Q}" > "${CONFIG_FILE}"; then
        ewarn "Could not note the new partition in ${CONFIG_FILE}: another --install will add one more"
    fi
}

# _disk_resolve_appended_root — find the partition `sfdisk --append` created
#
# Compares the disk with the list taken right before the append and demands
# exactly one new partition. A wrong answer here means mkfs on somebody else's
# data, so anything else aborts before the first formatting command.
_disk_resolve_appended_root() {
    local after part
    local -a created=()

    after="$(_disk_list_partitions "${TARGET_DISK}")" \
        || die "Cannot read the partition table of ${TARGET_DISK} — refusing to format anything"
    while IFS= read -r part; do
        [[ -z "${part}" ]] && continue
        [[ $'\n'"${_DUALBOOT_PARTS_BEFORE}"$'\n' == *$'\n'"${part}"$'\n'* ]] || created+=("${part}")
    done <<< "${after}"

    if [[ ${#created[@]} -ne 1 ]]; then
        eerror "Expected exactly one new partition on ${TARGET_DISK}, found ${#created[@]}"
        eerror "  before: ${_DUALBOOT_PARTS_BEFORE//$'\n'/ }"
        eerror "  after:  ${after//$'\n'/ }"
        die "Cannot tell which partition was just created on ${TARGET_DISK} — refusing to format anything"
    fi

    ROOT_PARTITION="${created[0]}"
    export ROOT_PARTITION
    # At once: waiting for the kernel, below and in the caller, can end the run
    _remember_created_root
}

# _wait_for_appended_root — The new partition is in the table; wait for its node
_wait_for_appended_root() {
    # Let udev finish with the new table, or the node can vanish again under mkfs
    udevadm settle --timeout=10 >/dev/null 2>&1 || true
    wait_for_block_device "${ROOT_PARTITION}" \
        || die "New partition ${ROOT_PARTITION} did not appear — refusing to format anything"

    einfo "New root partition: ${ROOT_PARTITION}"
}

# _wait_for_planned_partitions — block until every partition in the plan exists
#
# Split out of disk_execute_plan so it can be tested for real: the caller runs
# only under DRY_RUN=0, where exercising it in place would mean letting sfdisk
# and mkfs loose on a device. Review found the original assertions were greps
# over `declare -f`, which passed even after the loop was narrowed to the ESP
# alone — i.e. exactly the regression this code exists to prevent.
_wait_for_planned_partitions() {
    local _part
    for _part in "${ESP_PARTITION:-}" "${BOOT_PARTITION:-}" "${ROOT_PARTITION:-}" \
                 "${SWAP_PARTITION:-}" "${LUKS_PARTITION:-}"; do
        [[ -z "${_part}" ]] && continue
        # With LUKS, ROOT_PARTITION is /dev/mapper/<name>: cryptsetup creates it
        # later in this same plan, so right after sfdisk it cannot exist yet and
        # waiting for it killed every encrypted install. The partition behind
        # the container is LUKS_PARTITION, which is waited for like any other.
        [[ "${_part}" == /dev/mapper/* ]] && continue
        wait_for_block_device "${_part}" && continue
        die "Partition ${_part} did not appear after partprobe — the kernel has not picked up the new partition table. The next step would operate on a device that does not exist."
    done
}

# _sfdisk_ahead — does the plan write the partition table again from action $1 on?
_sfdisk_ahead() {
    local j
    for (( j = $1; j < ${#DISK_ACTIONS[@]}; j++ )); do
        if [[ "${DISK_ACTIONS[j]#*|||}" == *sfdisk* ]]; then return 0; fi
    done
    return 1
}

# _refuse_busy_mapping — Stop when the container name is taken by another disk
#
# Called after the cleanup, so a mapping that is still there is not ours. The plan
# ends with mkfs on /dev/mapper/<name> (void#46).
_refuse_busy_mapping() {
    local node="/dev/mapper/${LUKS_NAME:-cryptroot}"
    [[ "${LUKS_ENABLED:-no}" == "yes" && "${DRY_RUN:-0}" != "1" && -e "${node}" ]] || return 0
    die "${node} is in use by another disk ($(luks_backing_device "${node##*/}")). Close it (cryptsetup close ${node##*/}), or start the installer with another name (LUKS_NAME=voidroot ./install.sh). Nothing was changed."
}

# disk_execute_plan — Execute all planned disk operations
disk_execute_plan() {
    # In the manual scheme the user may have mounted the root already; if it is
    # the wrong one, mount_filesystems says so.
    if [[ "${PARTITION_SCHEME:-auto}" != "manual" ]]; then
        release_mountpoint
        # A config may name the disk by a link (/dev/disk/by-id/...). Partition
        # names and the kernel's view of the table need the real device.
        TARGET_DISK=$(readlink -f "${TARGET_DISK}")
        export TARGET_DISK
    fi

    if [[ ${#DISK_ACTIONS[@]} -eq 0 ]]; then
        # Generate plan based on scheme
        case "${PARTITION_SCHEME:-auto}" in
            auto)      disk_plan_auto ;;
            dual-boot) disk_plan_dualboot ;;
            manual)
                einfo "Manual partitioning — no automated plan"
                # Only a blank one is formatted; anything else ends the run here,
                # while nothing has been changed
                if [[ "${DRY_RUN:-0}" != "1" && "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]] && \
                   ! swap_is_active "${SWAP_PARTITION}"; then
                    local problem; problem=$(swap_problem "${SWAP_PARTITION}")
                    [[ -z "${problem}" ]] || die "SWAP_PARTITION='${SWAP_PARTITION}' ${problem}. Nothing was changed"
                    if [[ "$(_device_content "${SWAP_PARTITION}")" == "blank" ]]; then
                        try "Formatting swap partition" mkswap "${SWAP_PARTITION}"
                    fi
                fi
                return 0
                ;;
        esac
    fi

    # The filesystem is found under the name the kernel has for it, the entry to cut by its number
    # in the table on the disk. After a change made while the disk was in use these can be two places.
    # Before anything is unmounted.
    if [[ "${DRY_RUN:-0}" != "1" && "${PARTITION_SCHEME:-auto}" == "dual-boot" && -n "${SHRINK_PARTITION:-}" ]] && ! _kernel_sees_table; then
        die "The kernel still uses an older partition table of ${TARGET_DISK} than the one on the disk, so ${SHRINK_PARTITION} may be another place. Nothing has been changed. Reboot the live medium and start again."
    fi

    # Clean up any leftover mounts from previous installation attempts
    cleanup_target_disk
    _refuse_busy_mapping

    disk_plan_show

    local i
    for (( i = 0; i < ${#DISK_ACTIONS[@]}; i++ )); do
        local entry="${DISK_ACTIONS[$i]}"
        local desc="${entry%%|||*}"
        local cmd="${entry#*|||}"
        local stdin_data="${DISK_STDIN[$i]:-}"

        einfo "[$((i + 1))/${#DISK_ACTIONS[@]}] ${desc}"

        # What is on the disk right before the append
        if [[ "${DRY_RUN}" != "1" && "${_DUALBOOT_RESOLVE_ROOT}" == "1" && "${cmd}" == *"sfdisk --append"* ]]; then
            _DUALBOOT_PARTS_BEFORE="$(_disk_list_partitions "${TARGET_DISK}")" \
                || die "Cannot read the partition table of ${TARGET_DISK} — refusing to change it"
            # 1 MiB of slack: aligning the start can cost that much of the space
            # the shrink wizard has just freed.
            local start_mib free_mib
            read -r start_mib free_mib <<< "$(_largest_free_area "${TARGET_DISK}")"
            if (( free_mib + 1 < VOID_MIN_SIZE_MIB )); then
                die "The largest free area on ${TARGET_DISK} has ${free_mib} MiB, Void needs ${VOID_MIN_SIZE_MIB} MiB — no partition has been created"
            fi
            _require_room_for_root "${free_mib}" "no partition has been created"
            # All of it is what sfdisk takes without a size. Inside an extended partition
            # the last MiB can be missing, and then the exact number would be refused.
            local size_field="${ROOT_SIZE_MIB:+size=${ROOT_SIZE_MIB}MiB, }"
            if [[ -n "${size_field}" ]] && (( ROOT_SIZE_MIB == free_mib )); then
                stdin_data="${stdin_data/"${size_field}"/}"; size_field=""
            fi
            # On an MBR disk --append takes the first free area, however small, and
            # turns the GPT type into 0, which means "empty" (void#49)
            stdin_data="start=${start_mib}MiB, ${stdin_data}"
            if sfdisk --dump "${TARGET_DISK}" 2>/dev/null | grep '^label: dos' >/dev/null; then
                stdin_data="start=${start_mib}MiB, ${size_field}type=83"$'\n'
            fi
        fi

        local critical="${DISK_CRITICAL[$i]:-0}"
        if [[ -n "${stdin_data}" ]]; then
            if [[ "${DISK_SECRET[$i]:-0}" == "1" ]]; then
                # Secret payload (LUKS passphrase): goes through the
                # environment, never the command line — `ps` shows argv to
                # every user, /proc/PID/environ only to root.
                _VOID_SECRET_STDIN="${stdin_data}" \
                    TRY_NO_CONTINUE="${critical}" try "${desc}" bash -c 'printf "%s" "${_VOID_SECRET_STDIN}" | '"${cmd}"
            else
                TRY_NO_CONTINUE="${critical}" try "${desc}" bash -c "printf '%s' $(printf '%q' "${stdin_data}") | ${cmd}"
            fi
        else
            TRY_NO_CONTINUE="${critical}" try "${desc}" bash -c "${cmd}"
        fi

        # The race is HERE, not after the loop. sfdisk writes the table and the
        # very next action (mkfs.vfat on the ESP, cryptsetup luksFormat) opens a
        # node udev may not have created yet — both are entries in this same
        # DISK_ACTIONS list. Waiting once the whole plan has run, which is what
        # the old `sleep 2` did and what the first version of this fix kept
        # doing, arrives after the formatting it was meant to protect.
        if [[ "${DRY_RUN}" != "1" && "${cmd}" == *sfdisk* ]]; then
            if [[ "${_DUALBOOT_RESOLVE_ROOT}" == "1" && "${cmd}" == *"sfdisk --append"* ]]; then
                _disk_resolve_appended_root
            fi
            _reread_partition_table
            # Only after the LAST table write: when a partition is shrunk
            # first, the one appended next does not exist yet.
            if ! _sfdisk_ahead "$(( i + 1 ))"; then
                # The new root partition exists now: find it and queue what
                # formats it — this same loop runs those actions next.
                if [[ "${_DUALBOOT_RESOLVE_ROOT}" == "1" ]]; then
                    _wait_for_appended_root
                    _DUALBOOT_RESOLVE_ROOT=0
                    _disk_plan_dualboot_root
                fi
                _wait_for_planned_partitions
            fi
        fi
    done

    # Second pass, after every action: a plan that never touched sfdisk still has
    # to see its nodes.
    if [[ "${DRY_RUN}" != "1" ]]; then
        _wait_for_planned_partitions
    fi

    # After auto partitioning, any OS found by the pre-install hardware scan is
    # gone — every partition was wiped and reformatted. Clear DETECTED_OSES so
    # _verify_grub_config does not emit false-positive "missing OS" warnings
    # about systems the user deliberately erased.
    if [[ "${PARTITION_SCHEME:-auto}" == "auto" && "${DRY_RUN:-0}" != "1" ]]; then
        if [[ -n "${DETECTED_OSES_SERIALIZED:-}" || "${WINDOWS_DETECTED:-0}" != "0" || "${LINUX_DETECTED:-0}" != "0" ]]; then
            einfo "Clearing pre-wipe OS detection (auto scheme erases all)"
            declare -gA DETECTED_OSES=()
            WINDOWS_DETECTED=0
            LINUX_DETECTED=0
            DETECTED_OSES_SERIALIZED=""
            # BitLocker state describes partitions that no longer exist after the
            # wipe; leaving it set would keep the encrypted-Windows warning in the
            # summary and in the saved config for a disk that is now empty.
            BITLOCKER_DETECTED=0
            BITLOCKER_PARTITIONS=""
            export WINDOWS_DETECTED LINUX_DETECTED DETECTED_OSES_SERIALIZED
            export BITLOCKER_DETECTED BITLOCKER_PARTITIONS
        fi
    fi

    # mount asks udev what is on a partition (util-linux 2.42), and right after mkfs udev does not know
    if [[ "${DRY_RUN:-0}" != "1" ]]; then udevadm settle --timeout=10 >/dev/null 2>&1 || true; fi

    einfo "All disk operations completed"
}

# --- Mount/unmount ---

# _keep_mounts_here — What is mounted below the target stays out of other namespaces
#
# systemd shares all mounts, and every service with a namespace of its own (udev,
# NetworkManager and some twenty more) gets a copy. The copies of /dev and /sys were
# never taken down there, and the LUKS container stayed open after the installation
# (void#56, seen with the installer of Slackware on a live medium of Fedora 45). Before
# anything is mounted below.
# $1 — "r" when something can be mounted below it already
_keep_mounts_here() {
    # Others have a copy of an ESP that is there already. Cut off now, they would keep it for ever.
    # Taken down first it goes from there too, and mount_filesystems mounts it again.
    if [[ "${1:-}" == "r" && "$(findmnt -n -o PROPAGATION "${MOUNTPOINT}" 2>/dev/null || true)" == *shared* ]]; then
        umount "${MOUNTPOINT}/boot/efi" 2>/dev/null || true
    fi
    mount "--make-${1:-}private" "${MOUNTPOINT}" 2>/dev/null || ewarn "Other programs of the live medium can keep the disk busy"
}

# mount_filesystems — Mount root, ESP, and btrfs subvolumes
mount_filesystems() {
    einfo "Mounting filesystems..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would mount filesystems"
        return 0
    fi

    mkdir -p "${MOUNTPOINT}"

    # Everything below takes a mounted root as done, so it has to be OUR root
    if mountpoint -q "${MOUNTPOINT}" 2>/dev/null && \
       ! same_device "$(_mounted_root_device)" "${ROOT_PARTITION}"; then
        die "${MOUNTPOINT} holds '$(_mounted_root_device)', not ${ROOT_PARTITION:-the root partition}. Unmount it and start again."
    fi

    # Never chosen (unset) means the default, the same as in config_load; only
    # an explicitly empty layout means no subvolumes.
    if [[ "${FILESYSTEM:-}" == "btrfs" ]]; then
        BTRFS_SUBVOLUMES="${BTRFS_SUBVOLUMES-${BTRFS_DEFAULT_SUBVOLUMES}}"
        # Root still mounted from an earlier run: the wizard's config file may
        # say "no subvolumes" although that run found and mounted @.
        if [[ -z "${BTRFS_SUBVOLUMES}" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null && \
           findmnt -no OPTIONS "${MOUNTPOINT}" 2>/dev/null | grep -E 'subvol=/@(,|$)' >/dev/null; then
            BTRFS_SUBVOLUMES="@:/"
        fi
        # In the order they are mounted in, here and by fstab: /home written after
        # /home/docs would lie on top of it
        BTRFS_SUBVOLUMES=$(_btrfs_parents_first "${BTRFS_SUBVOLUMES}")
        export BTRFS_SUBVOLUMES
    fi

    # Mounted before the installer started, by hand or by a run that died: whatever is
    # there already is shared as well
    if mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then _keep_mounts_here r; fi

    local fs="${FILESYSTEM:-ext4}"

    if [[ "${fs}" == "btrfs" ]]; then
        # Subvolume CREATION only makes sense on a fresh filesystem, so it stays
        # gated on root not being mounted yet. Subvolume MOUNTING must happen
        # unconditionally — see the loop further down.
        if ! mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
            # Mount btrfs top level to create subvolumes
            try "Mounting btrfs root" mount "${ROOT_PARTITION}" "${MOUNTPOINT}"

            if [[ -n "${BTRFS_SUBVOLUMES:-}" ]]; then
                local IFS=':'
                local -a parts
                read -ra parts <<< "${BTRFS_SUBVOLUMES}"
                local idx
                for (( idx = 0; idx < ${#parts[@]}; idx += 2 )); do
                    local subvol="${parts[$idx]}"
                    if ! btrfs subvolume list "${MOUNTPOINT}" 2>/dev/null | grep -q " ${subvol}$"; then
                        try "Creating btrfs subvolume ${subvol}" \
                            btrfs subvolume create "${MOUNTPOINT}/${subvol}"
                    fi
                done
            fi

            # An explicitly empty layout means "create nothing", not "there is
            # no @": in manual mode the user may have made one. Record it, so
            # fstab, GRUB and the Secure Boot stub all describe the same root.
            if [[ -z "${BTRFS_SUBVOLUMES:-}" ]] && \
               btrfs subvolume list "${MOUNTPOINT}" 2>/dev/null | grep ' @$' >/dev/null; then
                BTRFS_SUBVOLUMES="@:/"
                export BTRFS_SUBVOLUMES
                einfo "Found an existing @ subvolume — using it as root"
            fi

            # Unmount the top level and remount the actual root. Without
            # subvolumes that is the top level itself — asking for subvol=@
            # there failed right after mkfs (void#35).
            umount "${MOUNTPOINT}"

            local root_opts="compress=zstd,noatime"
            [[ -n "${BTRFS_SUBVOLUMES:-}" ]] && root_opts="subvol=@,${root_opts}"
            try "Mounting btrfs root (${root_opts})" \
                mount -o "${root_opts}" "${ROOT_PARTITION}" "${MOUNTPOINT}"
            _keep_mounts_here
        fi

        # Mount the non-@ subvolumes ALWAYS — including the --resume path where
        # root came up already mounted. Skipping this let a resumed `users`
        # phase run with @home unmounted: `useradd -m` wrote the home directory
        # into @ instead, and at boot fstab mounted an empty @home over it, so
        # logins failed (SDDM/GDM bounced, SSH could not chdir to home).
        # Caught on a real HP ProBook 450 G8 resume in the Gentoo installer.
        if [[ -n "${BTRFS_SUBVOLUMES:-}" ]]; then
            local IFS=':'
            local -a parts
            read -ra parts <<< "${BTRFS_SUBVOLUMES}"
            local idx
            for (( idx = 0; idx < ${#parts[@]}; idx += 2 )); do
                local subvol="${parts[$idx]}"
                local mpoint="${parts[$((idx + 1))]}"
                [[ "${subvol}" == "@" ]] && continue
                mkdir -p "${MOUNTPOINT}${mpoint}"
                if ! mountpoint -q "${MOUNTPOINT}${mpoint}" 2>/dev/null; then
                    try "Mounting subvolume ${subvol} at ${mpoint}" \
                        mount -o "subvol=${subvol},compress=zstd,noatime" \
                        "${ROOT_PARTITION}" "${MOUNTPOINT}${mpoint}"
                fi
            done
        fi
    else
        # Simple mount for ext4/xfs — no-op when already mounted (resume)
        if ! mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
            try "Mounting root filesystem" mount "${ROOT_PARTITION}" "${MOUNTPOINT}"
            _keep_mounts_here
        fi
    fi

    # Mount ESP (idempotent — the resume path may already have it)
    local esp_mount="${MOUNTPOINT}/boot/efi"
    mkdir -p "${esp_mount}"
    if ! mountpoint -q "${esp_mount}" 2>/dev/null; then
        try "Mounting ESP" mount "${ESP_PARTITION}" "${esp_mount}"
    fi

    # Activate swap if partition
    if [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]]; then
        if swap_is_active "${SWAP_PARTITION}"; then
            einfo "Swap ${SWAP_PARTITION} is already active"
        else
            try "Activating swap" swapon "${SWAP_PARTITION}"
        fi
    fi

    einfo "Filesystems mounted at ${MOUNTPOINT}"
}

# unmount_filesystems — Unmount everything in reverse order
unmount_filesystems() {
    einfo "Unmounting filesystems..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would unmount filesystems"
        return 0
    fi

    # Deactivate swap
    if [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]]; then
        swapoff "${SWAP_PARTITION}" 2>/dev/null || true
    fi

    # A swap file is switched on inside the chroot. While it is active the root
    # stays busy behind a lazy unmount and the LUKS container cannot be closed.
    local swap_file
    for swap_file in /var/swapfile /var/swap/swapfile; do
        if swap_is_active "${MOUNTPOINT}${swap_file}"; then
            swapoff "${MOUNTPOINT}${swap_file}" 2>/dev/null || ewarn "Could not turn off the swap file"
        fi
    done

    # The container actually mounted there, whatever the config says now
    local mapping
    mapping=$(_mounted_root_device)
    if [[ "${mapping}" == /dev/mapper/* && -n "$(luks_backing_device "${mapping##*/}")" ]]; then
        mapping="${mapping##*/}"
    else
        mapping=""
    fi

    # Unmount in reverse order — find all mounts under MOUNTPOINT
    local -a mounts
    readarray -t mounts < <(awk -v mp="${MOUNTPOINT}" '$2 == mp || $2 ~ "^"mp"/" {print $2}' /proc/mounts 2>/dev/null | sort -r)

    local mnt
    for mnt in "${mounts[@]}"; do
        umount -l "${mnt}" 2>/dev/null || true
    done

    # Close the LUKS container last — it can only go once nothing is mounted
    # on top of it.
    if [[ -n "${mapping}" ]]; then
        luks_close "${mapping}"
    elif [[ "${LUKS_ENABLED:-no}" == "yes" ]] && \
         same_device "$(luks_backing_device "${LUKS_NAME:-cryptroot}")" "${LUKS_PARTITION:-}"; then
        # By name alone it could be a container of another disk
        luks_close
    fi

    einfo "Filesystems unmounted"
}

# get_uuid — Get UUID of a partition
get_uuid() {
    local partition="$1"
    blkid -s UUID -o value "${partition}" 2>/dev/null
}

# get_partuuid — Get PARTUUID of a partition
get_partuuid() {
    local partition="$1"
    blkid -s PARTUUID -o value "${partition}" 2>/dev/null
}
