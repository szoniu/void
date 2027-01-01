#!/usr/bin/env bash
# tui/progress.sh — Installation progress screen (all within dialog UI)
source "${LIB_DIR}/protection.sh"

# Phase definitions: "phase_name|description"
readonly -a INSTALL_PHASES=(
    "preflight|Preflight checks"
    "disks|Disk operations"
    "rootfs_download|Downloading ROOTFS"
    "rootfs_verify|Verifying ROOTFS"
    "rootfs_extract|Extracting ROOTFS"
    "xbps_preconfig|XBPS pre-configuration"
    "chroot|Chroot phases"
)

# 1 = the disk holds an installation being continued: mount it, never partition it
_KEEP_DISK=0
# Root of an installation the user has just refused to go on with
_DECLINED_ROOT=""

# _save_config_to_target — Persist config file to target disk for --resume recovery
_save_config_to_target() {
    if [[ -n "${MOUNTPOINT:-}" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
        # Device names change between boots, UUIDs do not
        ROOT_UUID=$(get_uuid "${ROOT_PARTITION:-}") || ROOT_UUID=""
        ESP_UUID=$(get_uuid "${ESP_PARTITION:-}") || ESP_UUID=""
        SWAP_UUID=""
        if [[ "${SWAP_TYPE:-}" == "partition" ]]; then
            SWAP_UUID=$(get_uuid "${SWAP_PARTITION:-}") || SWAP_UUID=""
        fi
        export ROOT_UUID ESP_UUID SWAP_UUID
        config_save "${MOUNTPOINT}${CONFIG_ON_TARGET}"
    fi
}

# _past_disks_phase — did the run these checkpoints come from get to the disk?
# Any later checkpoint proves it, also when `disks` itself is missing.
_past_disks_phase() {
    local cp_name
    for cp_name in "${CHECKPOINTS[@]}"; do
        if [[ "${cp_name}" != "preflight" ]] && checkpoint_reached "${cp_name}"; then return 0; fi
    done
    return 1
}

# _require_kept_disk — Stop unless the installation being continued is mounted
#
# Not being able to look at it is a reason to stop, never to format it. Going on
# would also validate the checkpoints against an empty directory and drop them,
# and then every phase would run again over a finished system.
_require_kept_disk() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    if same_device "$(_mounted_root_device)" "${ROOT_PARTITION:-}"; then return 0; fi
    die "The interrupted installation on '${ROOT_PARTITION:-?}' cannot be mounted. Nothing was changed. To install from scratch, run ./install.sh"
}

# _adopt_mounted_progress — Is the root left mounted at MOUNTPOINT of THIS run?
#
# An earlier attempt in the same session leaves it there with its checkpoints.
# They count only for the partition (or, before partitioning, the disk) chosen
# now. What belongs to another disk is not asked about and not touched: the disks
# phase unmounts it, and --resume can still find it (void#48).
_adopt_mounted_progress() {
    local mounted dir="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"
    mounted=$(_mounted_root_device)
    [[ -n "${mounted}" ]] && compgen -G "${dir}/*" >/dev/null || return 1
    if [[ -n "${ROOT_PARTITION:-}" ]]; then
        is_on_partition "${mounted}" "${ROOT_PARTITION}" || return 1
    else
        same_device "$(whole_disk_of "${mounted}")" "${TARGET_DISK:-}" || return 1
    fi
    # A finished system mounted there is not progress: every phase counted as done and
    # the run ended with "successfully installed" after doing nothing. In the wizard its
    # disk was chosen and ERASE typed. --install asks nothing, and a connection lost at
    # the very end is enough to leave a finished system mounted: it must not be erased.
    local place
    for place in "${dir}" "${MOUNTPOINT}${dir}"; do     # the second: see checkpoint_adopt_nested
        [[ -e "${place}/chroot" || -e "${place}/finalize" ]] || continue
        if [[ "${MODE:-}" == "install" ]]; then
            die "${MOUNTPOINT} holds a finished system (${mounted}), and this configuration would install over it. Nothing was changed. The system is ready: unmount it (umount -R ${MOUNTPOINT}) and reboot. To install over it all the same, unmount it and run --install again."
        fi
        return 1
    done
    checkpoint_adopt_nested "${MOUNTPOINT}" "${dir}" || return 1
    # Checkpoints from before the disks phase are no progress either
    local plain="${CHECKPOINT_DIR}"
    CHECKPOINT_DIR="${dir}"
    if ! _past_disks_phase; then CHECKPOINT_DIR="${plain}"; return 1; fi
    export CHECKPOINT_DIR
}

# _has_checkpoints — has this installer been at work in the root directory $1?
_has_checkpoints() {
    compgen -G "$1${CHECKPOINT_DIR_SUFFIX}/*" >/dev/null
}

# _refuse_used_root — The manual scheme does not install over an installation of ours
#
# It formats nothing, so the checkpoints that are on the partition would count as
# those of this run: all phases skipped, or the rest of an old installation finished
# with new settings.
_refuse_used_root() {
    [[ "${PARTITION_SCHEME:-auto}" == "manual" && -n "${ROOT_PARTITION:-}" && "${DRY_RUN:-0}" != "1" ]] || return 0
    # The filesystem it has now, whatever the config or the cache of blkid calls it.
    # Without one there is nothing to look at, and mounting it says so.
    local fstype rc=0
    fstype=$(_device_content "${ROOT_PARTITION}")
    [[ "${fstype}" != "blank" ]] || return 0
    with_installed_root "${ROOT_PARTITION}" "${fstype}" _has_checkpoints || rc=$?
    if [[ ${rc} -eq 32 ]]; then
        die "${ROOT_PARTITION} (${fstype}) cannot be looked into, so it is not clear whether an installation is on it. Nothing was changed. Format the partition, or mount it once by hand."
    fi
    if [[ ${rc} -ne 0 ]] && journal_knows_more "${ROOT_PARTITION}" "${fstype}"; then
        die "${ROOT_PARTITION} (${fstype}) was not shut down properly, so it is not clear what is on it. Nothing was changed. Format the partition, or mount it once by hand."
    fi
    [[ ${rc} -eq 0 ]] || return 0
    die "${ROOT_PARTITION} holds an installation made by this installer, finished or interrupted, and manual partitioning does not format it. Nothing was changed. To go on with an interrupted one, run ./install.sh --resume. To install over it, format the partition first."
}

# _detect_and_handle_resume — Check for previous progress and ask user
# Returns 0 if resuming, 1 if starting fresh
_detect_and_handle_resume() {
    if [[ "${MODE:-}" != "resume" ]]; then
        # Checkpoints in /tmp are from a run that did not get to the disk, so there
        # is nothing to resume: later ones move to the disk being installed.
        rm -rf "${CHECKPOINT_DIR}"
        _adopt_mounted_progress || return 1
    fi

    # List completed checkpoints for display
    local completed_list=""
    local cp_name
    for cp_name in "${CHECKPOINTS[@]}"; do
        if checkpoint_reached "${cp_name}"; then
            completed_list+="  - ${cp_name}\n"
        fi
    done

    local no_means="Choose 'No' to start fresh (all progress will be lost)."
    [[ "${MODE:-}" == "resume" ]] && no_means="Choose 'No' to stop. Nothing will be changed."

    # Non-interactive: default to resume
    local reply=0
    [[ "${NON_INTERACTIVE:-0}" == "1" ]] || dialog_yesno "Resume Installation" \
        "Previous installation progress detected:\n\n${completed_list}\nResume from where it left off?\n\n${no_means}" || reply=$?
    # Esc is not "start fresh", that would format the disk
    if [[ ${reply} -gt 1 ]]; then die "Nothing was changed. To go on with it, run ./install.sh --resume"; fi
    if [[ ${reply} -eq 0 ]]; then
        if [[ "${MODE:-}" != "resume" ]]; then
            # The config of this run knows the partitions only when they were given
            # by hand; --resume reads them from the disk.
            if ! same_device "$(_mounted_root_device)" "${ROOT_PARTITION:-}"; then
                die "To continue it, run ./install.sh --resume - it reads what it needs from the disk. Nothing was changed."
            fi
            _KEEP_DISK=1
        fi
        _validate_and_clean_checkpoints
        return 0
    fi

    # A new installation goes through the wizard, where the disk is chosen and
    # its erasure confirmed. --resume never formats anything.
    if [[ "${MODE:-}" == "resume" ]]; then
        die "Nothing was changed. To install from scratch, run ./install.sh"
    fi
    # Without its checkpoints that installation looks like a finished system, and the
    # dual-boot plan would refuse to use its partition again
    _DECLINED_ROOT=$(_mounted_root_device)
    checkpoint_clear
    return 1
}

# _validate_and_clean_checkpoints — Validate each checkpoint, remove invalid ones
#
# Also from the disk: --resume works on a copy, and dropped only there, a checkpoint
# came back with the next checkpoint_migrate_to_target (void#36).
_validate_and_clean_checkpoints() {
    local cp_name
    if checkpoint_reached "rootfs_extract" && ! xbps_update_done && [[ "${DRY_RUN:-0}" != "1" ]]; then
        rootfs_forget_update "${CHECKPOINT_DIR}/rootfs_extract"
    fi
    for cp_name in "${CHECKPOINTS[@]}"; do
        if checkpoint_reached "${cp_name}" && ! checkpoint_validate "${cp_name}"; then
            ewarn "Checkpoint '${cp_name}' failed validation — will re-run"
            rm -f "${CHECKPOINT_DIR}/${cp_name}" "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/${cp_name}"
        fi
    done
}

# screen_progress — Run installation with dialog_infobox status display
screen_progress() {
    local total=${#INSTALL_PHASES[@]}
    local i=0

    # Pre-flight gate. FIRST statement on purpose: everything below this line
    # can touch the disk (LUKS unlock, early mount, then the phases), and the
    # entry points that reach screen_progress directly — `--install` and the
    # inferred `--resume` — never pass the summary screen, so this is their
    # only validation (Forgejo #27).
    validate_config_gate

    # --resume only ever continues; the wizard turns it into a new installation
    # when another disk is chosen (resume_abandon).
    _KEEP_DISK=0
    if [[ "${MODE:-}" == "resume" ]]; then _KEEP_DISK=1; fi

    if [[ "${_KEEP_DISK}" == "1" && "${DRY_RUN:-0}" != "1" ]]; then
        # An encrypted root has to be unlocked first: ROOT_PARTITION is
        # /dev/mapper/<name>, which does not exist until the container is open.
        # Failing here (a mistyped passphrase) must STOP: going on, the disks
        # phase would format the installation that was to be resumed (void#44).
        if [[ "${LUKS_ENABLED:-no}" == "yes" ]] && ! luks_open_for_resume; then
            die "Could not unlock ${LUKS_PARTITION:-the encrypted partition}. Nothing was changed - run it again."
        fi

        # Mount early so checkpoint validation can inspect the target
        if [[ -b "${ROOT_PARTITION:-}" ]]; then
            mount_filesystems || ewarn "Early mount of ${ROOT_PARTITION} failed"
        fi
        _require_kept_disk
    fi

    # Check for previous progress and handle resume
    if ! _detect_and_handle_resume; then
        _refuse_used_root
        einfo "Starting fresh installation"
        # Steps skipped in an earlier attempt say nothing about this one
        rm -f "${SKIPPED_LOG}"
    else
        einfo "Resuming installation from previous progress"
    fi

    # Ask now, while the terminal is still ours: below, stderr goes to the log, and
    # whiptail draws on stderr. The config never carries the passphrase.
    if [[ "${LUKS_ENABLED:-no}" == "yes" && "${_KEEP_DISK}" == "0" && "${DRY_RUN:-0}" != "1" && \
          -z "${_LUKS_PASSPHRASE:-}" ]]; then
        luks_prompt_passphrase || die "Encryption is on, but no passphrase was given. Nothing was changed."
    fi

    # Redirect stderr to log file so log messages don't bleed through dialog
    exec 4>&2
    exec 2>>"${LOG_FILE}"

    maybe_exec 'before_install'

    for entry in "${INSTALL_PHASES[@]}"; do
        local phase_name phase_desc
        IFS='|' read -r phase_name phase_desc <<< "${entry}"
        (( i++ )) || true

        if checkpoint_reached "${phase_name}"; then
            einfo "Phase ${phase_name} already completed (checkpoint)"

            # Re-mount filesystems if disks phase is skipped (needed after reboot)
            if [[ "${phase_name}" == "disks" ]]; then
                # Restore stderr temporarily for mount operations
                exec 2>&4
                mount_filesystems
                checkpoint_migrate_to_target
                _save_config_to_target
                exec 2>>"${LOG_FILE}"
            fi

            # Re-setup chroot if skipped (pseudo-FS mounts needed for later phases)
            if [[ "${phase_name}" == "xbps_preconfig" ]]; then
                chroot_setup
            fi

            continue
        fi

        if [[ "${phase_name}" == "chroot" ]]; then
            # Chroot phase — show live log output instead of static infobox
            _run_chroot_with_live_output
        else
            # Short phases — show status in dialog infobox
            _show_phase_status "${i}" "${total}" "${phase_desc}"
            _execute_phase "${phase_name}" "${phase_desc}"
        fi
    done

    # Restore stderr
    exec 2>&4

    # The new system is still mounted
    maybe_exec 'after_install'
    exec 4>&-

    return "${TUI_NEXT}"
}

# show_installation_result — Last message of a run: complete, incomplete, simulated
# $1 — list of skipped steps, empty when there were none
#
# Never fails: Esc on this window used to end the script with an error, before
# the disks were unmounted.
show_installation_result() {
    local skipped="$1" title="Installation Complete" msg=""

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        dialog_msgbox "Dry Run Finished" \
            "Nothing was installed and no disk was changed.\n\nWhat would have been done: ${LOG_FILE}" || true
        return 0
    fi

    if [[ -n "${skipped}" ]]; then
        title="Installation Incomplete"
        msg+="SOME STEPS WERE SKIPPED after a failure (you chose 'continue').\n\n"
        msg+="The system may be INCOMPLETE — finish these manually\n"
        msg+="(full list in /var/log/void-installer-skipped.log):\n\n"
        msg+="${skipped//$'\n'/\\n}\n"
    else
        msg+="Void Linux has been successfully installed!\n\n"
        msg+="You can now reboot into your new system.\n"
        msg+="Remember to remove the installation media.\n"
    fi

    if [[ "${ENABLE_SECUREBOOT:-no}" == "yes" ]]; then
        msg+="\n--- SECURE BOOT ---\n"
        if is_secureboot_active 2>/dev/null; then
            msg+="At first reboot, MokManager will appear.\n"
        else
            msg+="After installation, enable Secure Boot in BIOS/UEFI.\n"
            msg+="Then reboot — MokManager will appear.\n"
        fi
        msg+="Select 'Enroll MOK' -> verify key -> password: void\n"
    fi

    msg+="\nLog file: ${LOG_FILE}"
    dialog_msgbox "${title}" "${msg}" || true
}

# _run_chroot_with_live_output — Run chroot phase with visible log output
_run_chroot_with_live_output() {
    # Restore stderr so user sees live output
    exec 2>&4

    clear 2>/dev/null || true
    echo -e "\033[1;36m══════════════════════════════════════════════════════════════════\033[0m"
    echo -e "\033[1;37m  Void Linux TUI Installer - Installing system                    \033[0m"
    echo -e "\033[1;36m══════════════════════════════════════════════════════════════════\033[0m"
    echo -e "\033[0;33m  Live output below. This may take a while.                       \033[0m"
    echo -e "\033[0;33m  Full log: ${LOG_FILE}                    \033[0m"
    echo -e "\033[1;36m══════════════════════════════════════════════════════════════════\033[0m"
    echo ""

    einfo "=== Phase: Chroot installation ==="

    # On --resume the xbps_preconfig phase (which mounts the ESP and copies the
    # installer into the target) may already be checkpointed and thus skipped.
    # Re-entering chroot with a stale installer copy or an unmounted ESP would
    # run old code / fail the bootloader install. Make both idempotent here so
    # the chroot phase is always entered with a fresh copy and a mounted ESP —
    # mirrors Gentoo's _execute_chroot_phase.
    if [[ -n "${ESP_PARTITION:-}" && "${DRY_RUN:-0}" != "1" ]]; then
        local esp_mount="${MOUNTPOINT}/boot/efi"
        mkdir -p "${esp_mount}"
        if ! mountpoint -q "${esp_mount}" 2>/dev/null; then
            ewarn "ESP not mounted — re-mounting ${ESP_PARTITION} at ${esp_mount}"
            try "Re-mounting ESP" mount "${ESP_PARTITION}" "${esp_mount}"
        fi
    fi
    copy_installer_to_chroot
    copy_dns_info

    export LIVE_OUTPUT=1

    chroot_setup
    run_chroot_phase
    # Symmetrical to copy_dns_info above, and outside the `finalize` checkpoint on
    # purpose — a resumed install re-copies resolv.conf, so removing it from a
    # checkpointed phase left it behind. Also runs after the after_finalize hook.
    drop_dns_info
    chroot_teardown

    unset LIVE_OUTPUT

    checkpoint_set "chroot"

    echo ""
    echo -e "\033[1;32m══════════════════════════════════════════════════════════════════\033[0m"
    echo -e "\033[1;32m  Chroot installation complete!                                   \033[0m"
    echo -e "\033[1;32m══════════════════════════════════════════════════════════════════\033[0m"
    sleep 2

    # Re-redirect stderr for any remaining phases
    exec 2>>"${LOG_FILE}"
}

# _show_phase_status — Display current phase in dialog_infobox
_show_phase_status() {
    local current="$1" total="$2" desc="$3"

    # Build a simple text progress indicator
    local bar=""
    local j
    for (( j = 1; j <= total; j++ )); do
        if (( j < current )); then
            bar+="[done] "
        elif (( j == current )); then
            bar+="[>>>>] "
        else
            bar+="[    ] "
        fi
    done

    dialog_infobox "Installing Void Linux  [${current}/${total}]" \
        "${bar}\n\n${desc}...\n\nPlease wait. See ${LOG_FILE} for details."
}

# _execute_phase — Execute a single installation phase
_execute_phase() {
    local phase_name="$1"
    local phase_desc="$2"

    einfo "=== Phase: ${phase_desc} ==="

    # Nothing is partitioned on a disk that is kept, and what a hook does to get one ready
    # for that would be done to the installation on it
    if [[ "${phase_name}" != "disks" || "${_KEEP_DISK}" != "1" ]]; then maybe_exec "before_${phase_name}"; fi

    case "${phase_name}" in
        preflight)
            preflight_checks
            ;;
        disks)
            # A missing 'disks' checkpoint does NOT mean an empty disk
            if [[ "${_KEEP_DISK}" == "1" ]]; then
                ewarn "Resuming: keeping the partitions of ${TARGET_DISK:-?}, only mounting them"
            else
                disk_execute_plan
            fi
            mount_filesystems
            checkpoint_migrate_to_target
            _save_config_to_target
            ;;
        rootfs_download|rootfs_verify|rootfs_extract)
            # A system past its first update is never unpacked over
            if xbps_update_done; then
                einfo "The system is already installed and updated: ${phase_desc} is not needed"
            else
                "${phase_name}"
            fi
            ;;
        xbps_preconfig)
            xbps_configure_mirror
            xbps_configure_nonfree
            copy_dns_info
            copy_installer_to_chroot
            ;;
    esac

    maybe_exec "after_${phase_name}"

    checkpoint_set "${phase_name}"
}
