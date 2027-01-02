#!/usr/bin/env bash
# tui/disk_select.sh — Disk selection + partition scheme
source "${LIB_DIR}/protection.sh"

# _opaque_contents <fstype> [partition] — What to say about a partition nobody can look into
# Empty for everything else.
_opaque_contents() {
    if [[ " ${UNREADABLE_PARTITIONS:-} " == *" ${2:-none} "* && -z "${DETECTED_OSES[${2:-none}]:-}" ]]; then
        echo "$1 that was not shut down properly, possibly a whole system"; return 0
    fi
    case "$1" in
        crypto_LUKS) echo "encrypted data, possibly a whole system" ;;
        LVM2_member) echo "LVM, possibly a whole system" ;;
    esac
}

# _systems_on_disk — What erasing disk $1 destroys, one "device: name" per line
#
# By the disk under each device, not by the beginning of its name: an open
# container is /dev/mapper/<name>, and /dev/sda is also how /dev/sdaa starts.
_systems_on_disk() {
    local part fstype
    # Guard: DETECTED_OSES may be undeclared (config loaded from a preset, resume
    # path) and ${!arr[@]} is fatal under set -u.
    if declare -p DETECTED_OSES >/dev/null 2>&1; then
        for part in "${!DETECTED_OSES[@]}"; do
            if same_device "$(whole_disk_of "${part}")" "$1"; then echo "${part}: ${DETECTED_OSES[${part}]}"; fi
        done
    fi
    while read -r part fstype; do
        if [[ -n "$(_opaque_contents "${fstype}" "${part}")" ]]; then echo "${part}: $(_opaque_contents "${fstype}" "${part}")"; fi
    done < <(lsblk -lnpo PATH,FSTYPE "$1" 2>/dev/null || true)
}

# _partition_row <line of lsblk -P> — Sets pname, psize, pfstype and plabel of the caller
#
# Read as columns, a partition with a label and no filesystem anybody knows had the label
# for its type: one called "ntfs" was offered for shrinking.
_partition_row() {
    pname=$(_lsblk_field NAME "$1"); psize=$(_lsblk_field SIZE "$1")
    pfstype=$(_lsblk_field FSTYPE "$1"); plabel=$(_lsblk_field LABEL "$1")
}

# _get_partition_info_for_dialog — Build rich partition list with OS info
# Args: disk esp_partition
# Populates: part_items[] (tag, description pairs) and DANGEROUS_PARTITIONS[]
_get_partition_info_for_dialog() {
    local disk="$1" esp_partition="${2:-}"
    part_items=()
    declare -gA DANGEROUS_PARTITIONS=()

    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        local pname psize pfstype plabel
        _partition_row "${line}"
        # An open container or a logical volume is not a partition: no /dev/<name>, no number
        [[ -n "${pname}" && "$(_lsblk_field PATH "${line}")" != /dev/mapper/* ]] || continue
        local pdev="/dev/${pname}"

        # Skip the disk device itself and ESP
        [[ "${pdev}" == "${disk}" ]] && continue
        [[ "${pdev}" == "${esp_partition}" ]] && continue

        # Build description with filesystem and label info
        local desc="${psize}"
        [[ -n "${pfstype}" ]] && desc+=" ${pfstype}"
        [[ -n "${plabel}" ]] && desc+=" \"${plabel}\""

        # Add detected OS info
        if [[ -n "${DETECTED_OSES[${pdev}]:-}" ]]; then
            desc+=" [${DETECTED_OSES[${pdev}]}]"
            DANGEROUS_PARTITIONS["${pdev}"]="${DETECTED_OSES[${pdev}]}"
        elif [[ -n "$(_opaque_contents "${pfstype}" "${pdev}")" ]]; then
            # Nobody can see what is inside, and it is always formatted (void#45)
            DANGEROUS_PARTITIONS["${pdev}"]="$(_opaque_contents "${pfstype}" "${pdev}")"
            desc+=" [${DANGEROUS_PARTITIONS[${pdev}]}]"
        fi

        part_items+=("${pdev}" "${desc}")
    done < <(lsblk -Pno NAME,PATH,SIZE,FSTYPE,LABEL "${disk}" 2>/dev/null | tail -n +2)
}

# _shrink_wizard — Interactive wizard for shrinking a partition to make room for Void
# Sets: SHRINK_PARTITION, SHRINK_PARTITION_FSTYPE, SHRINK_NEW_SIZE_MIB
# Returns: TUI_NEXT on success, TUI_BACK on cancel
_shrink_wizard() {
    local disk="$1" esp_partition="${2:-}"

    # Step 1: Warning about backup
    dialog_msgbox "No Free Space" \
        "There is not enough free space on ${disk} to create a Void partition.\n\n\
To proceed, an existing partition must be shrunk.\n\n\
!!! IMPORTANT: BACK UP YOUR DATA FIRST !!!\n\n\
Shrinking a partition carries a risk of data loss.\n\
Make sure you have a full backup before continuing." || true

    # Step 2: Build list of shrinkable partitions
    local -a shrink_items=()
    local -a shrink_parts=()
    local -a shrink_fstypes=()
    local no_tool=""; _NO_SHRINK_TOOL=""

    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        local pname psize pfstype plabel
        _partition_row "${line}"
        [[ -n "${pname}" ]] || continue
        local pdev="/dev/${pname}"

        # Skip what is not a partition (the disk, an open container, a RAID), ESP, and unshrinkable filesystems
        _partition_number "${pdev}" "${disk}" >/dev/null || continue
        [[ "${pdev}" == "${esp_partition}" ]] && continue
        [[ -z "${pfstype}" ]] && continue

        # A BitLocker volume can report itself as plain `ntfs` — that is exactly
        # why detect_bitlocker() checks the volume signature and not just the
        # fstype string. Without this the partition passes disk_can_shrink_fstype,
        # lands on the shrink list and ntfsresize gets pointed at ciphertext.
        # The fstype does not know; detect_bitlocker() already worked it out.
        local _blp _skip_bl=0
        for _blp in ${BITLOCKER_PARTITIONS:-}; do
            [[ "${pdev}" == "${_blp}" ]] && _skip_bl=1 && break
        done
        [[ ${_skip_bl} -eq 1 ]] && continue

        disk_can_shrink_fstype "${pfstype}" || continue

        # The live medium has no ntfsresize, and Windows is what usually is to be shrunk
        if ! get_shrink_tool "${pfstype}"; then
            no_tool+="\n  ${pdev} (${psize} ${pfstype}): $(shrink_tool "${pfstype}" | cut -d' ' -f2)"
            continue
        fi

        local desc="${psize} ${pfstype}"
        [[ -n "${plabel}" ]] && desc+=" \"${plabel}\""
        if [[ -n "${DETECTED_OSES[${pdev}]:-}" ]]; then
            desc+=" [${DETECTED_OSES[${pdev}]}]"
        fi

        # First item pre-selected, rest off
        local on_off="off"
        [[ ${#shrink_items[@]} -eq 0 ]] && on_off="on"
        shrink_items+=("${pdev}" "${desc}" "${on_off}")
        shrink_parts+=("${pdev}")
        shrink_fstypes+=("${pfstype}")
    done < <(lsblk -Pno NAME,SIZE,FSTYPE,LABEL "${disk}" 2>/dev/null | tail -n +2)

    if [[ -n "${no_tool}" ]]; then
        dialog_msgbox "Left Out" \
            "These partitions could be shrunk, but a package for it is missing and could not be installed (see ${LOG_FILE}). Is there a network?\n${no_tool}" || true
        # "No shrinkable partitions" right after that would be the opposite
        if [[ ${#shrink_items[@]} -eq 0 ]]; then return "${TUI_BACK}"; fi
    fi

    if [[ ${#shrink_items[@]} -eq 0 ]]; then
        # APFS/HFS+ deserve their own message: no Linux tool can resize an
        # APFS container, so "unsupported filesystem" would send the user
        # looking for a package that does not exist.
        local has_macos_fs=0
        local has_bitlocker_fs=0
        local mline mfstype
        while IFS= read -r mline; do
            mfstype=$(awk '{print $3}' <<< "${mline}")
            if declare -F apple_fstype_is_macos >/dev/null && \
               [[ -n "${mfstype}" ]] && apple_fstype_is_macos "${mfstype}"; then
                has_macos_fs=1
                break
            fi
            if declare -F bitlocker_fstype_is_encrypted >/dev/null && \
               [[ -n "${mfstype}" ]] && bitlocker_fstype_is_encrypted "${mfstype}"; then
                has_bitlocker_fs=1
            fi
        done < <(lsblk -lno NAME,SIZE,FSTYPE "${disk}" 2>/dev/null | tail -n +2)

        # FSTYPE alone misses the case the signature fallback exists for: with an
        # old libblkid the encrypted partition reports NO fstype, so the loop
        # above cannot see it and the user would get the generic "unsupported
        # filesystem" — in exactly the scenario the extra detection path was
        # written to cover. detect_bitlocker() already worked this out, so use
        # its result and treat fstype as the secondary signal.
        local blp
        for blp in ${BITLOCKER_PARTITIONS:-}; do
            [[ "${blp}" == "${disk}"* ]] && has_bitlocker_fs=1 && break
        done

        # BitLocker gets its own message for the same reason APFS does: the
        # generic "unsupported filesystem" sends the user hunting for a tool that
        # does not exist. ntfsresize cannot touch an encrypted volume — the fix
        # is on the Windows side, and it is a suspend/decrypt, not a package.
        if [[ ${has_macos_fs} -eq 0 && ${has_bitlocker_fs} -eq 1 ]]; then
            dialog_msgbox "Cannot Shrink a BitLocker Partition" \
                "${disk} holds a BitLocker-ENCRYPTED Windows partition and\n\
there is not enough free space for Void.\n\n\
No Linux tool can resize an encrypted volume — ntfsresize\n\
sees ciphertext, not a filesystem.\n\n\
Do this instead, in Windows:\n\
  1. Boot Windows\n\
  2. Disk Management -> shrink the volume there\n\
     (BitLocker stays on; Windows resizes it itself)\n\
  3. Leave at least 30 GiB of FREE space (do not create\n\
     a partition there — the installer will)\n\n\
Suspending or decrypting BitLocker also works, but shrinking\n\
from Windows is enough and keeps the disk encrypted.\n\n\
IMPORTANT: back up your recovery key before repartitioning."
            return "${TUI_BACK}"
        fi

        if [[ ${has_macos_fs} -eq 1 ]]; then
            dialog_msgbox "Cannot Shrink macOS Partition" \
                "${disk} holds an APFS/HFS+ (macOS) partition and there is not\n\
enough free space for Void.\n\n\
APFS CANNOT be resized from Linux — no tool exists.\n\n\
Do this instead:\n\
  1. Reboot into macOS\n\
  2. Disk Utility -> select the container -> Partition\n\
     (or: diskutil apfs resizeContainer diskXsY <newsize>)\n\
  3. Leave at least 30 GiB of FREE space (do not create\n\
     a partition there — the installer will)\n\
  4. Boot this installer again\n\n\
Back up with Time Machine first."
        else
            dialog_msgbox "Cannot Shrink" \
                "No shrinkable partitions found on ${disk}.\n\n\
Supported filesystems: NTFS, ext4, btrfs.\n\
XFS cannot be shrunk.\n\n\
Please use manual partitioning instead."
        fi
        return "${TUI_BACK}"
    fi

    # Step 3: Select partition to shrink
    local selected_part
    selected_part=$(dialog_radiolist "Select Partition to Shrink" "${shrink_items[@]}") \
        || return "${TUI_BACK}"

    # Find fstype for selected partition
    local selected_fstype=""
    local i
    for (( i = 0; i < ${#shrink_parts[@]}; i++ )); do
        if [[ "${shrink_parts[$i]}" == "${selected_part}" ]]; then
            selected_fstype="${shrink_fstypes[$i]}"
            break
        fi
    done

    # Step 4: OS warning
    local os_name="${DETECTED_OSES[${selected_part}]:-$(_opaque_contents "${selected_fstype}" "${selected_part}")}"
    if [[ -n "${os_name}" ]]; then
        dialog_yesno "WARNING: OS Detected" \
            "The partition ${selected_part} contains:\n\n\
  ${os_name}\n\n\
Shrinking this partition will resize the filesystem.\n\
Data should be preserved, but there is always a risk.\n\n\
Are you sure you want to shrink this partition?" "defaultno" \
            || return "${TUI_BACK}"
    fi

    # NTFS-specific: warn about hibernation/fast startup
    if [[ "${selected_fstype}" == "ntfs" ]]; then
        dialog_msgbox "NTFS Warning" \
            "Before shrinking an NTFS partition:\n\n\
1. Disable Windows Fast Startup\n\
   (Settings > Power > Fast Startup > OFF)\n\
2. Disable hibernation (powercfg /h off)\n\
3. Perform a clean shutdown (not hibernate)\n\
4. Run chkdsk on Windows first\n\n\
Failure to do so may cause data loss." || true
    fi

    # Step 5: Get sizes
    local total_mib used_mib
    total_mib=$(disk_get_partition_size_mib "${selected_part}")
    used_mib=$(disk_get_partition_used_mib "${selected_part}" "${selected_fstype}")

    # Safety margin: 1 GiB above used
    local safety_margin=1024
    local min_part_size=$(( used_mib + safety_margin ))

    if [[ ${total_mib} -le ${min_part_size} ]]; then
        dialog_msgbox "Cannot Shrink" \
            "Partition ${selected_part} cannot be shrunk further.\n\n\
Total: ${total_mib} MiB\n\
Used:  ${used_mib} MiB\n\
Minimum (used + 1 GiB safety): ${min_part_size} MiB\n\n\
There is not enough room to free space for Void."
        return "${TUI_BACK}"
    fi

    local max_void_mib=$(( total_mib - min_part_size ))

    # Default: half available or 20 GiB, whichever is smaller
    local default_void=20480
    if [[ $(( max_void_mib / 2 )) -lt ${default_void} ]]; then
        default_void=$(( max_void_mib / 2 ))
    fi
    # Clamp to minimum
    if [[ ${default_void} -lt ${VOID_MIN_SIZE_MIB} ]]; then
        default_void=${VOID_MIN_SIZE_MIB}
    fi

    # Step 6: Ask for Void size
    local void_size_mib
    while true; do
        void_size_mib=$(dialog_inputbox "Space for Void (MiB)" \
            "How much space to free for Void?\n\n\
Partition: ${selected_part} (${selected_fstype})\n\
Total:     ${total_mib} MiB\n\
Used:      ${used_mib} MiB\n\
Maximum:   ${max_void_mib} MiB\n\
Minimum:   ${VOID_MIN_SIZE_MIB} MiB (10 GiB)\n\n\
Enter size in MiB:" \
            "${default_void}") || return "${TUI_BACK}"

        # Validate input is a number
        if [[ ! "${void_size_mib}" =~ ^[0-9]+$ ]]; then
            dialog_msgbox "Invalid Input" "Please enter a number (MiB)." || true
            continue
        fi

        if [[ ${void_size_mib} -lt ${VOID_MIN_SIZE_MIB} ]]; then
            dialog_msgbox "Too Small" \
                "Minimum size for Void is ${VOID_MIN_SIZE_MIB} MiB (10 GiB)." || true
            continue
        fi

        if [[ ${void_size_mib} -gt ${max_void_mib} ]]; then
            dialog_msgbox "Too Large" \
                "Maximum available space is ${max_void_mib} MiB.\n\
(Total ${total_mib} - Used ${used_mib} - 1 GiB safety margin)" || true
            continue
        fi

        break
    done

    local new_part_size=$(( total_mib - void_size_mib ))

    # Step 7: Confirmation
    dialog_yesno "Confirm Shrink" \
        "Shrink plan:\n\n\
  Partition:    ${selected_part} (${selected_fstype})\n\
  Current size: ${total_mib} MiB\n\
  New size:     ${new_part_size} MiB\n\
  Freed space:  ${void_size_mib} MiB (for Void)\n\n\
Proceed with shrink?" "defaultno" \
        || return "${TUI_BACK}"

    # Export results
    SHRINK_PARTITION="${selected_part}"
    SHRINK_PARTITION_FSTYPE="${selected_fstype}"
    SHRINK_NEW_SIZE_MIB="${new_part_size}"
    export SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB

    return "${TUI_NEXT}"
}

# _keep_resumed_disk — Go on with the installation --resume has found on disk $1
#
# Its partitions exist and nothing is going to be formatted, so there is no scheme
# to choose and nothing to confirm with ERASE. Only the ESP may be unknown: it is
# read from fstab, which an early crash leaves unwritten.
_keep_resumed_disk() {
    local disk="$1" esp
    # As they were read from the installation, whatever was picked in between or
    # came with a preset
    resume_recall ESP_PARTITION ESP_REUSE SWAP_PARTITION LUKS_PARTITION PARTITION_SCHEME
    ROOT_PARTITION="${RESUME_FOUND_PARTITION}"
    unset ROOT_SIZE_MIB SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB

    if [[ -z "${ESP_PARTITION:-}" ]]; then
        # fstab names an ESP that is not here: another one is no replacement, the
        # installed system would go on looking for the first
        local wanted
        wanted=$(_fstab_uuid 2 /boot/efi)
        if [[ -n "${wanted}" ]]; then
            dialog_msgbox "ESP Not Connected" \
                "The installation on ${disk} uses an EFI System Partition with\nUUID ${wanted}, which is not on any connected disk.\n\nConnect that disk and run ./install.sh --resume again." || true
            return 1
        fi
        local -a here=() items=()
        for esp in "${ESP_PARTITIONS[@]}"; do
            items+=("${esp}" "EFI System Partition")
            if same_device "$(whole_disk_of "${esp}")" "${disk}"; then here+=("${esp}"); fi
        done
        if [[ ${#here[@]} -eq 1 ]]; then
            ESP_PARTITION="${here[0]}"
        elif [[ ${#items[@]} -gt 0 ]]; then
            ESP_PARTITION=$(dialog_menu "Which ESP Does This Installation Use?" "${items[@]}") || return 1
        else
            dialog_msgbox "No ESP Found" \
                "The installation on ${disk} cannot be continued: there is no\nEFI System Partition. To start again, run ./install.sh" || true
            return 1
        fi
    fi
    if ! same_device "$(whole_disk_of "${ESP_PARTITION}")" "${disk}"; then
        PARTITION_SCHEME="dual-boot"
        ESP_REUSE="yes"
    fi
    PARTITION_SCHEME="${PARTITION_SCHEME:-auto}"
    export ROOT_PARTITION PARTITION_SCHEME ESP_PARTITION
    scheme_from_neighbours

    # Known from fstab: a preset must not turn it into something else. Not known, but
    # this disk was divided by the auto scheme: a swap partition on it was asked for.
    if [[ -n "${_RESUME_REMEMBERED[SWAP_TYPE]:-}" ]]; then
        resume_recall SWAP_TYPE SWAP_SIZE_MIB
    else
        resume_adopt_swap
    fi

    dialog_msgbox "Resuming" \
        "The interrupted installation on ${disk} will be continued.\n\n\
Root: ${ROOT_PARTITION}\nEFI:  ${ESP_PARTITION}\n\n\
No partition will be created or formatted. Answers about the\n\
filesystem and encryption are taken from the disk." || true
    einfo "Resuming on ${disk}: root ${ROOT_PARTITION}, ESP ${ESP_PARTITION}"
    return 0
}

# _root_size_prompt [size chosen before] — How much of the free space Void takes (void#30)
#
# The whole area is what Enter gives, as it always was. Whoever has left space for
# something else (macOS cannot be shrunk from here, so it is done beforehand) says less.
# Sets ROOT_SIZE_MIB, unset for the whole area. Not asked when there is hardly more than
# the minimum.
_root_size_prompt() {
    local free_mib answer default
    unset ROOT_SIZE_MIB
    free_mib=$(disk_get_free_space_mib "${TARGET_DISK}")
    if (( free_mib < VOID_MIN_SIZE_MIB + 1024 )); then return 0; fi

    default="${free_mib}"
    if [[ "${1:-}" =~ ^[1-9][0-9]{0,9}$ ]] && (( $1 >= VOID_MIN_SIZE_MIB && $1 < free_mib )); then default="$1"; fi
    while true; do
        answer=$(dialog_inputbox "Size of the Void Partition (MiB)" \
            "The largest free area on ${TARGET_DISK} has ${free_mib} MiB ($(( free_mib / 1024 )) GiB).\n\n\
How much of it should Void take? The rest stays free.\n\n\
Maximum:   ${free_mib} MiB (all of it)\n\
Minimum:   ${VOID_MIN_SIZE_MIB} MiB ($(( VOID_MIN_SIZE_MIB / 1024 )) GiB)\n\n\
Enter size in MiB:" \
            "${default}") || return 1

        if [[ ! "${answer}" =~ ^[1-9][0-9]{0,9}$ ]]; then
            dialog_msgbox "Invalid Input" "Please enter a number (MiB)." || true
        elif (( answer < VOID_MIN_SIZE_MIB )); then
            dialog_msgbox "Too Small" "Minimum size for Void is ${VOID_MIN_SIZE_MIB} MiB." || true
        elif (( answer > free_mib )); then
            dialog_msgbox "Too Large" "The largest free area has ${free_mib} MiB." || true
        else
            break
        fi
    done
    _ROOT_SIZE_DISK="${TARGET_DISK}"
    if (( answer < free_mib )); then
        ROOT_SIZE_MIB="${answer}"
        export ROOT_SIZE_MIB
    fi
}

screen_disk_select() {
    # Build disk list for dialog
    local -a disk_items=()
    local entry
    for entry in "${AVAILABLE_DISKS[@]}"; do
        local name size model tran
        IFS='|' read -r name size model tran <<< "${entry}"
        disk_items+=("/dev/${name}" "${size} ${model} (${tran})")
    done

    if [[ ${#disk_items[@]} -eq 0 ]]; then
        dialog_msgbox "No Disks" "No suitable disks found. Cannot continue."
        return "${TUI_ABORT}"
    fi

    # Select target disk
    local selected_disk
    selected_disk=$(dialog_menu "Select Target Disk" "${disk_items[@]}") \
        || return "${TUI_BACK}"

    TARGET_DISK="${selected_disk}"
    export TARGET_DISK

    # Opened by --resume: the disk decides between going on and starting anew
    local found_disk
    found_disk=$(resume_disk)
    if [[ -n "${found_disk}" ]]; then
        if same_device "${TARGET_DISK}" "${found_disk}"; then
            _keep_resumed_disk "${found_disk}" || return "${TUI_BACK}"
            return "${TUI_NEXT}"
        fi
        dialog_yesno "Different Disk" \
            "The interrupted installation is on ${found_disk}.\n\n\
Choosing ${TARGET_DISK} starts a NEW installation there.\n\
The one on ${found_disk} will be left as it is.\n\n\
Install on ${TARGET_DISK}?" \
            || return "${TUI_BACK}"
        # Read from the other disk; nothing of it applies here, least of all the
        # passphrase it was unlocked with
        unset ROOT_UUID ESP_UUID SWAP_UUID
        _LUKS_PASSPHRASE=""
    fi

    # Partition scheme — offer dual-boot if Windows, Linux OR macOS detected
    local scheme
    if [[ "${WINDOWS_DETECTED:-0}" == "1" || "${LINUX_DETECTED:-0}" == "1" || \
          "${MACOS_DETECTED:-0}" == "1" ]]; then
        local dualboot_desc="Dual-boot (reuse existing ESP)"
        [[ "${WINDOWS_DETECTED:-0}" == "1" ]] && dualboot_desc="Dual-boot with Windows (reuse existing ESP)"
        [[ "${LINUX_DETECTED:-0}" == "1" && "${WINDOWS_DETECTED:-0}" == "1" ]] && \
            dualboot_desc="Dual-boot with Windows + Linux (reuse existing ESP)"
        [[ "${LINUX_DETECTED:-0}" == "1" && "${WINDOWS_DETECTED:-0}" != "1" ]] && \
            dualboot_desc="Dual-boot with Linux (reuse existing ESP)"
        [[ "${MACOS_DETECTED:-0}" == "1" && "${WINDOWS_DETECTED:-0}" != "1" && \
           "${LINUX_DETECTED:-0}" != "1" ]] && \
            dualboot_desc="Dual-boot with macOS (reuse Apple ESP)"

        scheme=$(dialog_menu "Partition Scheme" \
            "dual-boot"  "${dualboot_desc}" \
            "auto"       "Auto-partition entire disk (DESTROYS ALL DATA)" \
            "manual"     "Manual partitioning (advanced)") \
            || return "${TUI_BACK}"
    else
        scheme=$(dialog_menu "Partition Scheme" \
            "auto"   "Auto-partition entire disk (DESTROYS ALL DATA)" \
            "manual" "Manual partitioning (advanced)") \
            || return "${TUI_BACK}"
    fi

    # Decided before anything else: the auto scheme has its own question about
    # erasing the disk, and falling back to it later went past that question.
    if [[ "${scheme}" == "dual-boot" && -z "${WINDOWS_ESP:-}" && -z "${ESP_PARTITIONS[*]:-}" ]]; then
        dialog_msgbox "No ESP Found" \
            "No existing ESP found. Falling back to auto-partition." || true
        scheme="auto"
    fi

    PARTITION_SCHEME="${scheme}"
    export PARTITION_SCHEME

    # Every scheme asks for these again or plans them itself, so an answer from
    # an earlier pass must not survive: a partition the user refused to ERASE
    # would be formatted after choosing "new", and an old shrink would run on
    # whatever has that number on the disk selected now. unset, not "":
    # config_save writes empty values too.
    # The size chosen for another disk says nothing about this one
    local size_before=""
    if [[ "${_ROOT_SIZE_DISK:-}" == "${TARGET_DISK}" ]]; then size_before="${ROOT_SIZE_MIB:-}"; fi
    unset ROOT_PARTITION ROOT_SIZE_MIB SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB \
        LUKS_PARTITION SWAP_PARTITION ESP_PARTITION CREATED_ROOT

    case "${scheme}" in
        dual-boot)
            # Reuse existing ESP
            if [[ -n "${WINDOWS_ESP:-}" ]] && \
               ! same_device "$(whole_disk_of "${WINDOWS_ESP}")" "${found_disk}"; then
                ESP_PARTITION="${WINDOWS_ESP}"
            else
                # Let user pick ESP. One on the disk of an interrupted installation
                # is never taken silently: our boot loader directory on it would
                # replace the one that installation has.
                local -a esp_items=()
                local esp esp_desc
                for esp in "${ESP_PARTITIONS[@]}"; do
                    esp_desc="EFI System Partition on $(whole_disk_of "${esp}")"
                    if same_device "$(whole_disk_of "${esp}")" "${found_disk}"; then
                        esp_desc+=" - EFI/Void of the INTERRUPTED installation will be replaced"
                    fi
                    esp_items+=("${esp}" "${esp_desc}")
                done
                ESP_PARTITION=$(dialog_menu "Select ESP" "${esp_items[@]}") \
                    || return "${TUI_BACK}"
            fi
            ESP_REUSE="yes"
            export ESP_PARTITION ESP_REUSE

            # For dual-boot, select the partition for root
            local -a part_items=()
            _get_partition_info_for_dialog "${TARGET_DISK}" "${ESP_PARTITION}"

            if [[ ${#part_items[@]} -gt 0 ]]; then
                local use_existing
                use_existing=$(dialog_menu "Root Partition" \
                    "new"      "Create new partition in free space" \
                    "existing" "Use existing partition") \
                    || return "${TUI_BACK}"

                if [[ "${use_existing}" == "existing" ]]; then
                    ROOT_PARTITION=$(dialog_menu "Select Root Partition" "${part_items[@]}") \
                        || return "${TUI_BACK}"

                    # Warn if selected partition has a detected OS
                    if [[ -n "${DANGEROUS_PARTITIONS[${ROOT_PARTITION}]:-}" ]]; then
                        local os_name="${DANGEROUS_PARTITIONS[${ROOT_PARTITION}]}"

                        dialog_msgbox "WARNING: Existing OS Detected" \
                            "!!! DANGER !!!\n\n\
The partition you selected contains:\n\n\
  ${ROOT_PARTITION}: ${os_name}\n\n\
Formatting this partition will PERMANENTLY DESTROY\n\
this operating system and ALL its data.\n\n\
Type ERASE in the next dialog to confirm."

                        local erase_confirm
                        erase_confirm=$(dialog_inputbox "Confirm Destruction" \
                            "Type ERASE to confirm destruction of ${os_name} on ${ROOT_PARTITION}:" \
                            "") || return "${TUI_BACK}"

                        if [[ "${erase_confirm}" != "ERASE" ]]; then
                            dialog_msgbox "Cancelled" \
                                "Partition selection cancelled. You typed: '${erase_confirm}'"
                            return "${TUI_BACK}"
                        fi
                    fi

                    export ROOT_PARTITION
                else
                    # "Create new" — check free space, launch shrink wizard if needed
                    local free_mib
                    free_mib=$(disk_get_free_space_mib "${TARGET_DISK}")
                    if [[ ${free_mib} -lt ${VOID_MIN_SIZE_MIB} ]]; then
                        _shrink_wizard "${TARGET_DISK}" "${ESP_PARTITION}" \
                            || return "${TUI_BACK}"
                    fi
                fi
            fi
            # The shrink wizard has asked how much to free, and that is what it gets
            if [[ -z "${ROOT_PARTITION:-}" && -z "${SHRINK_PARTITION:-}" ]]; then
                _root_size_prompt "${size_before}" || return "${TUI_BACK}"
            fi
            ;;
        auto)
            ESP_REUSE="no"
            export ESP_REUSE

            # List operating systems living on THIS disk. A plain yes/no is
            # too weak a gate when a whole macOS/Windows install is about to
            # be erased, so those cases escalate to typing ERASE.
            local os_list
            os_list=$(_systems_on_disk "${TARGET_DISK}" | sed 's/^/  /; s/$/\\n/' | tr -d '\n')

            if [[ -n "${os_list}" ]]; then
                dialog_msgbox "WARNING: Existing Operating Systems" \
                    "!!! DANGER !!!\n\n\
Auto-partitioning ${TARGET_DISK} will PERMANENTLY DESTROY:\n\n\
${os_list}\n\
Everything on this disk will be lost, including any\n\
recovery partition.\n\n\
Type ERASE in the next dialog to confirm."

                local auto_erase
                auto_erase=$(dialog_inputbox "Confirm Destruction" \
                    "Type ERASE to wipe ${TARGET_DISK} and every OS on it:" \
                    "") || return "${TUI_BACK}"

                if [[ "${auto_erase}" != "ERASE" ]]; then
                    dialog_msgbox "Cancelled" \
                        "Auto-partitioning cancelled. You typed: '${auto_erase}'"
                    return "${TUI_BACK}"
                fi
            else
                dialog_yesno "WARNING: Data Destruction" \
                    "Auto-partitioning will DESTROY ALL DATA on:\n\n  ${TARGET_DISK}\n\nAre you sure?" "defaultno" \
                    || return "${TUI_BACK}"
            fi
            ;;
        manual)
            dialog_msgbox "Manual Partitioning" \
                "You will be dropped to a shell for manual partitioning.\n\n\
Required partitions:\n\
  1. ESP (EFI System Partition) — at least 512 MiB, vfat\n\
  2. Root partition — your choice of filesystem\n\
  3. (Optional) Swap partition\n\n\
After partitioning, type 'exit' to return.\n\
You will then be asked to specify partition paths."

            PS1="(void-partition) \w \$ " bash --norc --noprofile || true

            ESP_PARTITION=$(dialog_inputbox "ESP Partition" \
                "Enter the path to the ESP partition:" \
                "$(_partition_path "${TARGET_DISK}" 1)") || return "${TUI_BACK}"
            ROOT_PARTITION=$(dialog_inputbox "Root Partition" \
                "Enter the path to the root partition:" \
                "$(_partition_path "${TARGET_DISK}" 2)") || return "${TUI_BACK}"

            # The answer is the exit code. gum and dialog both draw on stdout, so
            # "yes" caught together with the window never equalled "yes" (void#37).
            local answer=0 swap_part problem
            dialog_yesno "Swap Partition" "Did you create a swap partition?" || answer=$?
            [[ ${answer} -le 1 ]] || return "${TUI_BACK}"
            while [[ ${answer} -eq 0 ]]; do
                swap_part=$(dialog_inputbox "Swap Partition" \
                    "Enter the path to the swap partition:" \
                    "$(_partition_path "${TARGET_DISK}" 3)") || return "${TUI_BACK}"
                # A blank one is formatted later, one with something on it never
                problem=$(swap_problem "${swap_part}")
                if [[ -z "${problem}" ]]; then
                    SWAP_PARTITION="${swap_part}"
                    export SWAP_PARTITION
                    break
                fi
                dialog_msgbox "Not a Swap Partition" \
                    "${swap_part} ${problem}.\n\nThe installer formats only a blank one. If this one is meant for swap, run mkswap on it in another console and enter it again, or enter another partition." || true
            done

            # /dev/vg0/root and /dev/disk/by-id/... are links; --resume compares
            # with the names lsblk shows
            local var name
            for var in ESP_PARTITION ROOT_PARTITION SWAP_PARTITION; do
                [[ -b "${!var:-}" ]] || continue
                name=$(lsblk -dnpo PATH "${!var}" 2>/dev/null) || name=""
                if [[ -n "${name}" ]]; then printf -v "${var}" '%s' "${name}"; fi
            done

            answer=0
            dialog_yesno "ESP Reuse" \
                "Is this an existing ESP with other bootloaders? (e.g., Windows)" || answer=$?
            case ${answer} in
                0) ESP_REUSE="yes" ;;
                1) ESP_REUSE="no" ;;
                *) return "${TUI_BACK}" ;;
            esac

            export ESP_PARTITION ROOT_PARTITION ESP_REUSE
            ;;
    esac

    einfo "Disk: ${TARGET_DISK}, Scheme: ${PARTITION_SCHEME}"
    return "${TUI_NEXT}"
}
