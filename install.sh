#!/usr/bin/env bash
# install.sh — Main entry point for the Void Linux TUI Installer
#
# Usage:
#   ./install.sh              — Run full installation (TUI wizard + install)
#   ./install.sh --configure  — Run only the TUI wizard (generate config)
#   ./install.sh --install    — Run only the installation (using existing config)
#   ./install.sh --dry-run    — Run wizard + simulate installation
#   ./install.sh __chroot_phase — (Internal) Run chroot phase
#
set -Eeuo pipefail
shopt -s inherit_errexit

_err_handler() {
    local rc=$1 line=$2 src=$3 func=$4
    # Restore stderr if redirected to log (fd 4 trick from screen_progress)
    if { true >&4; } 2>/dev/null; then exec 2>&4; fi
    echo "[ERR] ${src}:${line} (${func}) exit=${rc}" >&2
    echo "[ERR] ${src}:${line} (${func}) exit=${rc}" >> "${LOG_FILE:-/tmp/void-installer.log}"
}
trap '_err_handler $? ${LINENO} "${BASH_SOURCE[0]:-?}" "${FUNCNAME[0]:-main}"' ERR

# Mark as the Void installer (used by protection.sh)
export _VOID_INSTALLER=1

# Determine script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib"
export TUI_DIR="${SCRIPT_DIR}/tui"
export DATA_DIR="${SCRIPT_DIR}/data"

# --- Source library modules ---
source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/hardware.sh"
source "${LIB_DIR}/disk.sh"
source "${LIB_DIR}/network.sh"
source "${LIB_DIR}/rootfs.sh"
source "${LIB_DIR}/xbps.sh"
source "${LIB_DIR}/kernel.sh"
source "${LIB_DIR}/bootloader.sh"
source "${LIB_DIR}/secureboot.sh"
source "${LIB_DIR}/system.sh"
source "${LIB_DIR}/desktop.sh"
source "${LIB_DIR}/swap.sh"
source "${LIB_DIR}/umpc.sh"
source "${LIB_DIR}/apple.sh"
source "${LIB_DIR}/luks.sh"
source "${LIB_DIR}/snapper.sh"
source "${LIB_DIR}/chroot.sh"
source "${LIB_DIR}/hooks.sh"
source "${LIB_DIR}/preset.sh"

# --- Source TUI screens ---
source "${TUI_DIR}/welcome.sh"
source "${TUI_DIR}/preset_load.sh"
source "${TUI_DIR}/hw_detect.sh"
source "${TUI_DIR}/wifi_config.sh"
source "${TUI_DIR}/disk_select.sh"
source "${TUI_DIR}/filesystem_select.sh"
source "${TUI_DIR}/swap_config.sh"
source "${TUI_DIR}/network_config.sh"
source "${TUI_DIR}/locale_config.sh"
source "${TUI_DIR}/kernel_select.sh"
source "${TUI_DIR}/secureboot_config.sh"
source "${TUI_DIR}/gpu_config.sh"
source "${TUI_DIR}/desktop_select.sh"
source "${TUI_DIR}/desktop_config.sh"
source "${TUI_DIR}/user_config.sh"
source "${TUI_DIR}/extra_packages.sh"
source "${TUI_DIR}/preset_save.sh"
source "${TUI_DIR}/summary.sh"
source "${TUI_DIR}/progress.sh"

# --- Source data files ---
source "${DATA_DIR}/gpu_database.sh"
source "${DATA_DIR}/mirrors.sh"

# --- One instance at a time ---
# Two installers share the log, the config, the checkpoints and the mount point (gentoo#28)
_LOCK_HELD=0
if [[ ${EUID} -eq 0 ]]; then
    : "${LOCK_FILE:=/run/void-installer.pid}"
else
    : "${LOCK_FILE:=${TMPDIR:-/tmp}/void-installer-${UID}.pid}"
fi
# Until main knows that there is no other one, the log may be that of the other one
_LOG_FILE="${LOG_FILE}"
LOG_FILE=/dev/null

# take_lock — Stop here when another installer is at work
take_lock() {
    local other="" file fd=""
    local -a words=()
    if { : >> "${LOCK_FILE}"; } 2>/dev/null; then
        # Of two started in the same moment, the second has to read the number of the first
        exec {fd}>>"${LOCK_FILE}"
        flock "${fd}" 2>/dev/null || true
        read -r other < "${LOCK_FILE}" || true
    else
        echo "Cannot write ${LOCK_FILE}: a second installer would not be noticed." >&2
    fi
    # A number left by one that was killed stops nobody
    if [[ "${other}" =~ ^[0-9]+$ && "${other}" != "$$" ]]; then
        mapfile -d '' -t words 2>/dev/null < "/proc/${other}/cmdline" || true
    fi
    if [[ "${words[*]}" == *install.sh* ]]; then
        echo "The installer is already running (process ${other}). Nothing was changed. Go back to its window, or end it there with Ctrl-C." >&2
        exit 1
    fi
    # kill -9 ends only the outer process: what it had started in the chroot works on
    for file in /proc/[0-9]*/cmdline; do
        words=()
        mapfile -d '' -t words 2>/dev/null < "${file}" || true
        if [[ "${words[*]}" == *"${CHROOT_INSTALLER_DIR}/install.sh __chroot_phase"* ]]; then
            file="${file#/proc/}"
            echo "The last installer was killed, but it is still at work in the chroot (process ${file%/cmdline}). Nothing was changed. Wait until that ends, or restart the computer, and run --resume." >&2
            exit 1
        fi
    done
    if [[ -n "${fd}" ]]; then
        echo "$$" > "${LOCK_FILE}"
        _LOCK_HELD=1
        exec {fd}>&-
    fi
}

release_lock() {
    # Emptied, not removed: somebody may be waiting for this very file
    if [[ ${_LOCK_HELD} -eq 1 ]]; then : > "${LOCK_FILE}" || true; _LOCK_HELD=0; fi
}

# --- Cleanup trap ---
cleanup() {
    local rc=$?

    restore_terminal
    remove_bundled_gum

    # Restore stderr if it was redirected to log file (fd 4 saved by screen_progress)
    if { true >&4; } 2>/dev/null; then
        exec 2>&4
        exec 4>&-
    fi

    # Only mounts this process has made. Looking at the mount point alone, a second
    # `./install.sh --help` took /proc and /dev away from a running installation.
    if [[ "${_CHROOT_MOUNTED:-0}" == "1" ]]; then
        ewarn "Cleaning up mount points..."
        chroot_teardown || true
    fi
    release_all_untouched || true
    if [[ -n "${_DRY_DIR:-}" ]]; then rm -rf "${_DRY_DIR}"; fi
    if [[ -n "${_RESUME_DIR:-}" ]]; then rm -rf "${_RESUME_DIR}"; fi
    release_lock
    if [[ ${rc} -ne 0 ]]; then
        eerror "Installer exited with code ${rc}"
        if [[ "${LOG_FILE}" != /dev/null ]]; then eerror "Log file: ${LOG_FILE}"; fi
    fi
    return ${rc}
}
trap cleanup EXIT
trap 'trap - EXIT; cleanup; exit 130' INT
trap 'trap - EXIT; cleanup; exit 143' TERM

# A dry run keeps everything it would write here
_DRY_DIR=""
# …and --resume what it has copied off the disk. Under the usual names in /tmp such
# a copy outlived a refused resume, and the next run took it for its own progress.
_RESUME_DIR=""
# Partitions that are read-only while they are looked at: cleanup gives them back
UNTOUCHED_LIST=$(mktemp "${TMPDIR:-/tmp}/void-untouched.XXXXXX") || UNTOUCHED_LIST=""

# --- Parse arguments ---
MODE="full"
CONFIG_GIVEN=0
DRY_RUN=0
FORCE=0
NON_INTERACTIVE=0
export DRY_RUN FORCE NON_INTERACTIVE

usage() {
    cat <<'EOF'
Void Linux TUI Installer

Usage:
  install.sh [OPTIONS] [COMMAND]

Commands:
  (default)       Run full installation (wizard + install)
  --configure     Run only the TUI configuration wizard
  --install       Run only the installation phase (requires config)
  --resume        Resume interrupted installation (scan disks for checkpoints)
  __chroot_phase  Internal: execute chroot phase

Options:
  --config FILE   Use specified config file
  --dry-run       Simulate installation without destructive operations
  --force         Continue past failed prerequisite checks
  --non-interactive  Abort on any error (no recovery menu)
  --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --configure)
            MODE="configure"
            shift
            ;;
        --install)
            MODE="install"
            shift
            ;;
        --resume)
            MODE="resume"
            shift
            ;;
        __chroot_phase)
            MODE="chroot"
            shift
            ;;
        --config)
            if [[ $# -lt 2 ]]; then
                die "--config requires a file argument"
            fi
            CONFIG_FILE="$2"
            CONFIG_GIVEN=1
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        --non-interactive)
            NON_INTERACTIVE=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            eerror "Unknown argument: $1"
            usage
            exit 1
            ;;
    esac
done

if [[ "${MODE}" == "resume" && ${CONFIG_GIVEN} -eq 1 ]]; then
    # It would overwrite that file with the config it finds on the disk
    die "--resume reads the configuration from the disk; it cannot be combined with --config"
fi

# --- Main functions ---

# run_configuration_wizard — Launch all TUI screens
run_configuration_wizard() {
    # Without one every window answers itself: the wizard went round for ever
    has_terminal || die "The wizard needs a terminal. Over ssh: ssh -t. To install from a file: ./install.sh --install --config FILE"
    init_dialog
    if [[ "${MODE}" == "resume" ]]; then resume_remember; fi

    register_wizard_screens \
        screen_welcome \
        screen_preset_load \
        screen_hw_detect \
        screen_wifi_config \
        screen_disk_select \
        screen_filesystem_select \
        screen_swap_config \
        screen_network_config \
        screen_locale_config \
        screen_kernel_select \
        screen_secureboot_config \
        screen_gpu_config \
        screen_desktop_select \
        screen_desktop_config \
        screen_user_config \
        screen_extra_packages \
        screen_preset_save \
        screen_summary

    run_wizard

    # --resume may have opened this wizard to fill in what it could not read. It
    # goes on with the installation it found only when that partition was kept;
    # any other choice is a new installation.
    if [[ "${MODE}" == "resume" ]] && ! resuming_in_wizard; then
        resume_abandon
    fi

    config_save "${CONFIG_FILE}"
    einfo "Configuration complete. Saved to ${CONFIG_FILE}"
}

# run_chroot_phase — Execute inside chroot (re-invoked by install.sh __chroot_phase)
run_chroot_phase() {
    if [[ "${_IN_CHROOT:-0}" == "1" ]]; then
        _do_chroot_phases
    else
        # Re-invoke ourselves inside chroot. The option has to go along as an
        # argument: the new process resets the variable before it parses its
        # command line, and an unattended run would stop at a question.
        local -a args=(__chroot_phase --config "${CHROOT_INSTALLER_DIR}/$(basename "${CONFIG_FILE}")")
        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then args+=(--non-interactive); fi
        chroot_exec "${CHROOT_INSTALLER_DIR}/install.sh" "${args[@]}"
    fi
}

# _do_chroot_phases — Actual chroot work
_do_chroot_phases() {
    export _IN_CHROOT=1
    einfo "=== Chroot installation phases ==="

    # Phase 5: XBPS update + base-system
    if ! checkpoint_reached "xbps_update"; then
        einfo "--- Phase: XBPS update ---"
        maybe_exec 'before_xbps_update'
        xbps_update
        maybe_exec 'after_xbps_update'
        checkpoint_set "xbps_update"
    else
        einfo "Skipping xbps update (checkpoint reached)"
        xbps_repair_interrupted
    fi
    rootfs_remove_tarball

    # Phase 6: System config
    if ! checkpoint_reached "system_config"; then
        einfo "--- Phase: System configuration ---"
        maybe_exec 'before_system_config'
        system_set_timezone
        system_set_locale
        system_set_hostname
        system_set_keymap
        maybe_exec 'after_system_config'
        checkpoint_set "system_config"
    else
        einfo "Skipping system config (checkpoint reached)"
    fi

    # Phase 6b: Users — deliberately BEFORE kernel/desktop.
    # These are the longest and most failure-prone phases; when one of them
    # failed the users phase never ran, leaving root with the ROOTFS's locked
    # '*' password and no user account: an unloginnable system (no user for
    # SDDM/GDM, SSH root blocked). This locked out a real GPD Pocket 4 in the
    # Gentoo installer. Creating accounts first also means /etc/skel configs
    # written later by the desktop phase can be copied into a real home.
    if ! checkpoint_reached "users"; then
        einfo "--- Phase: Users ---"
        maybe_exec 'before_users'
        system_create_users
        maybe_exec 'after_users'
        checkpoint_set "users"
    else
        einfo "Skipping users (checkpoint reached)"
    fi

    # Phase 7: Kernel
    if ! checkpoint_reached "kernel"; then
        einfo "--- Phase: Kernel ---"
        maybe_exec 'before_kernel'
        kernel_install
        maybe_exec 'after_kernel'
        checkpoint_set "kernel" "${KERNEL_TYPE:-mainline}"
    else
        einfo "Skipping kernel (checkpoint reached)"
    fi

    # Phase 8: Filesystem tools + fstab
    if ! checkpoint_reached "fstab"; then
        einfo "--- Phase: Filesystem tools and fstab ---"
        maybe_exec 'before_fstab'
        install_filesystem_tools
        generate_fstab
        # crypttab + dracut + keyfile: after the kernel (dracut needs modules),
        # before the bootloader (GRUB config reads the LUKS UUID).
        luks_configure_system
        # LAST in this phase, deliberately: it is the only step here that hits the
        # network (xbps-install cronie), and an abort between generate_fstab and
        # luks_configure_system would leave the target without /etc/fstab or
        # /etc/crypttab — i.e. unbootable — for the sake of a maintenance job.
        setup_periodic_trim
        maybe_exec 'after_fstab'
        checkpoint_set "fstab"
    else
        einfo "Skipping fstab (checkpoint reached)"
    fi

    # Phase 9: Networking
    if ! checkpoint_reached "networking"; then
        einfo "--- Phase: Networking ---"
        maybe_exec 'before_networking'
        install_network_manager
        maybe_exec 'after_networking'
        checkpoint_set "networking"
    else
        einfo "Skipping networking (checkpoint reached)"
        # Wi-Fi set up only for this --resume has to get into the system all the same
        [[ "${DRY_RUN:-0}" == "1" ]] || _install_staged_wifi_profile
    fi

    # Phase 10: Bootloader
    if ! checkpoint_reached "bootloader"; then
        einfo "--- Phase: Bootloader ---"
        maybe_exec 'before_bootloader'
        bootloader_install
        maybe_exec 'after_bootloader'
        checkpoint_set "bootloader"
    else
        einfo "Skipping bootloader (checkpoint reached)"
    fi

    # Phase 10a: Btrfs snapshots — after the bootloader, because grub-btrfs
    # generates GRUB menu entries and needs GRUB already installed.
    if ! checkpoint_reached "snapshots"; then
        einfo "--- Phase: Snapshots ---"
        maybe_exec 'before_snapshots'
        snapper_setup
        maybe_exec 'after_snapshots'
        checkpoint_set "snapshots"
    else
        einfo "Skipping snapshots (checkpoint reached)"
    fi

    # Phase 10b: Secure Boot
    if ! checkpoint_reached "secureboot"; then
        einfo "--- Phase: Secure Boot ---"
        maybe_exec 'before_secureboot'
        secureboot_setup
        maybe_exec 'after_secureboot'
        checkpoint_set "secureboot"
    else
        einfo "Skipping secureboot (checkpoint reached)"
    fi

    # Phase 11: Swap
    if ! checkpoint_reached "swap_setup"; then
        einfo "--- Phase: Swap ---"
        maybe_exec 'before_swap'
        swap_setup
        maybe_exec 'after_swap'
        checkpoint_set "swap_setup"
    else
        einfo "Skipping swap setup (checkpoint reached)"
    fi

    # Phase 12: Desktop
    if ! checkpoint_reached "desktop"; then
        einfo "--- Phase: Desktop ---"
        maybe_exec 'before_desktop'
        desktop_install
        maybe_exec 'after_desktop'
        checkpoint_set "desktop"
    else
        einfo "Skipping desktop (checkpoint reached)"
    fi

    # Phase 14: Extras
    if ! checkpoint_reached "extras"; then
        einfo "--- Phase: Extra packages ---"
        maybe_exec 'before_extras'
        xbps_install_base
        install_extra_packages
        install_power_management
        configure_flatpak
        # After extras: a package chosen there can still pull in Xorg,
        # so the Wayland-only claim is verified, not assumed.
        verify_wayland_only
        install_hyprland_ecosystem
        install_niri_ecosystem
        install_mango_ecosystem
        install_gaming
        install_fingerprint_tools
        install_thunderbolt_tools
        install_sensor_tools
        install_wwan_tools
        install_asusctl_tools
        install_surface_tools
        maybe_exec 'after_extras'
        checkpoint_set "extras"
    else
        einfo "Skipping extras (checkpoint reached)"
    fi

    # Phase 15: UMPC quirks (panel rotation cmdline already set in bootloader;
    # this phase installs runtime services like ALC287 unmute, SDDM greeter
    # rotation, and the POST-INSTALL note for gpd-fan-daemon). Skipped silently
    # when no UMPC is detected, so cost is zero for normal hardware.
    if ! checkpoint_reached "umpc_quirks"; then
        einfo "--- Phase: UMPC quirks ---"
        maybe_exec 'before_umpc_quirks'
        umpc_apply_quirks
        maybe_exec 'after_umpc_quirks'
        checkpoint_set "umpc_quirks"
    else
        einfo "Skipping UMPC quirks (checkpoint reached)"
    fi

    # Phase 15b: Apple quirks (Broadcom bluetooth firmware, Wi-Fi profile
    # carry-over, post-install notes). The module/dracut config is written
    # earlier, inside kernel_install, because it has to precede the initramfs.
    if ! checkpoint_reached "apple_quirks"; then
        einfo "--- Phase: Apple quirks ---"
        maybe_exec 'before_apple_quirks'
        apple_apply_quirks
        maybe_exec 'after_apple_quirks'
        checkpoint_set "apple_quirks"
    else
        einfo "Skipping Apple quirks (checkpoint reached)"
    fi

    # Phase 16: Finalize
    if ! checkpoint_reached "finalize"; then
        einfo "--- Phase: Finalization ---"
        maybe_exec 'before_finalize'
        system_finalize
        maybe_exec 'after_finalize'
        checkpoint_set "finalize"
        # Only now: `finalize` says that this system is finished. The config carries
        # password hashes, the checkpoints stay and are hidden by the tmpfs on /tmp.
        rm -f "${CONFIG_ON_TARGET}" "${CONFIG_ON_TARGET}".??????     # cut off while saving
        # The copy of the installer this runs from has them in its config as well, and under
        # the tmpfs on /tmp nobody would ever see that it is still there
        # (it has no .git: that would be a repository somebody works in)
        if [[ "${SCRIPT_DIR}" == "${CHROOT_INSTALLER_DIR:?}" && ! -e "${CHROOT_INSTALLER_DIR}/.git" ]]; then
            rm -rf "${CHROOT_INSTALLER_DIR}"
        fi
    else
        einfo "Skipping finalization (checkpoint reached)"
    fi

    einfo "=== All chroot phases complete ==="
}

# run_post_install — Final steps after chroot
run_post_install() {
    einfo "=== Post-installation ==="

    # Copy bundled gum binary to target system (not in Void repos, needed for dotfiles wizard)
    _install_gum_to_target

    # Steps the user chose to skip after a failure. Two records: the outer process
    # (disks, ROOTFS) and the chroot each keep their own. Both end up in one file
    # on the installed system.
    local skipped_report="" target_log="${MOUNTPOINT}/var/log"
    local target_skipped="${target_log}/void-installer-skipped.log"
    if [[ "${DRY_RUN:-0}" != "1" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null; then
        mkdir -p "${target_log}" 2>/dev/null || true
        if [[ -s "${SKIPPED_LOG}" ]]; then cat "${SKIPPED_LOG}" >> "${target_skipped}" || true; fi
        # The outer process logs to tmpfs — keep a copy on the installed system.
        # Separate file so it cannot clobber the chroot log.
        cp "${LOG_FILE}" "${target_log}/void-installer-outer.log" 2>/dev/null || true
    fi
    skipped_report=$(cat "${SKIPPED_LOG}" "${target_skipped}" 2>/dev/null | cut -f2 | sort -u | sed 's/^/  - /') || true
    if [[ -n "${skipped_report}" ]]; then
        ewarn "Skipped steps recorded in /var/log/void-installer-skipped.log"
    fi

    # Unmount everything
    unmount_filesystems

    show_installation_result "${skipped_report}"
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0

    if [[ "${NON_INTERACTIVE:-0}" != "1" ]] && has_terminal && dialog_yesno "Reboot" "Would you like to reboot now?"; then
        einfo "Rebooting..."
        reboot
    else
        einfo "You can reboot manually when ready."
        einfo "Log file: ${LOG_FILE}"
    fi
}

# preflight_checks — Verify system readiness
preflight_checks() {
    einfo "Running preflight checks..."

    if [[ "${DRY_RUN}" != "1" ]]; then
        is_root || die "Must run as root"
        is_efi || die "UEFI boot mode required"
        ! is_efi_32bit || die "This machine has 32-bit UEFI firmware. The installed system would never start. Nothing was changed."
        ensure_dns
        has_network || die "Network connectivity required"
    fi

    # A wrong clock makes every HTTPS download fail (TLS cert validity window) —
    # so after the best-effort sync we sanity-check the year and warn loudly if it
    # is still implausible instead of letting curl fail cryptically later.
    if [[ "${DRY_RUN}" != "1" ]]; then
        sync_clock

        local _year
        _year=$(date -u +%Y 2>/dev/null || echo 0)
        if [[ "${_year}" -lt 2024 ]]; then
            ewarn "System clock looks wrong (year=${_year}). HTTPS downloads"
            ewarn "(ROOTFS, mirrors, shim) may fail TLS validation. Set the"
            ewarn "clock manually: date -u MMDDhhmmYYYY"
        fi
    fi

    # Ensure required tools are available (Void base ISO is very minimal).
    # After the clock sync: xbps downloads over HTTPS.
    if [[ "${DRY_RUN}" != "1" ]]; then
        ensure_live_tools
    fi

    einfo "Preflight checks passed"
}

# offer_network — Wi-Fi for --install and --resume, which skip the wizard (void#56)
#
# After a power cut the live medium has forgotten the network, and a laptop may have no
# other. Going back from the screen means another try, three at the most; preflight says
# what is wrong if there is still none.
offer_network() {
    local _
    if [[ "${NON_INTERACTIVE}" == "1" || "${DRY_RUN}" == "1" ]]; then return 0; fi
    { true >/dev/tty; } 2>/dev/null || return 0    # nobody to ask
    # A cable with no working name server is a network, too
    ensure_dns || true
    for _ in 1 2 3; do
        if screen_wifi_config; then return 0; fi
        # Without a card there is nothing to try again
        [[ -n "$(_wifi_list_interfaces)" ]] || return 0
    done
}

# _adopt_found_installation — Tie the recovered config to what was found, or stop
_adopt_found_installation() {
    if ! rebase_on_found_partition; then
        die "The recovered configuration does not match the disks, so it is not safe to continue. Nothing was changed. Connect the disks the installation was started with and run --resume again, or run ./install.sh to install from scratch."
    fi
    refresh_detected_oses || ewarn "Could not look for other operating systems again"
    config_save "${CONFIG_FILE}"
}

# --- Entry point ---
main() {
    # A dry run may go on next to a real installation: it has files of its own. Only
    # --configure writes the usual config in either case.
    if [[ "${MODE}" != "chroot" ]] && [[ "${DRY_RUN}" != "1" || "${MODE}" == "configure" ]]; then take_lock; fi
    LOG_FILE="${_LOG_FILE}"

    # The chroot phase must log somewhere that survives a reboot: /tmp is
    # tmpfs, so after a crash + reboot + --resume there was NO log left —
    # precisely when it is needed most. /var/log is on the target filesystem.
    if [[ "${MODE}" == "chroot" && "${DRY_RUN:-0}" != "1" ]]; then
        LOG_FILE="/var/log/void-installer.log"
        LOG_APPEND=1
        SKIPPED_LOG="/var/log/void-installer-skipped.log"
        # The variable arrives with the host's path in it. Used in here, it put the
        # checkpoints where the outer process does not see them (void#36).
        CHECKPOINT_DIR="${CHECKPOINT_DIR_SUFFIX}"
        export CHECKPOINT_DIR
    fi

    # A dry run must not touch the checkpoints, the config, the log or the mount point
    # of a real installation, not even of one that was interrupted.
    if [[ "${DRY_RUN}" == "1" && "${MODE}" != "chroot" ]]; then
        _DRY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/void-dry-run.XXXXXX")
        MOUNTPOINT="${_DRY_DIR}/target"
        CHECKPOINT_DIR="${_DRY_DIR}/checkpoints"
        SKIPPED_LOG="${_DRY_DIR}/skipped.log"
        # Stays, there may be something to read in it
        if [[ "${LOG_FILE}" != /dev/null ]]; then LOG_FILE="${LOG_FILE%.log}-dry-run.log"; fi
        # --install reads its config, --configure is run to get one
        if [[ "${MODE}" == "full" || "${MODE}" == "resume" ]]; then CONFIG_FILE="${_DRY_DIR}/config"; fi
    elif [[ "${MODE}" == "resume" ]]; then
        _RESUME_DIR=$(mktemp -d "${TMPDIR:-/tmp}/void-resume-data.XXXXXX")
        _PLAIN_CHECKPOINT_DIR="${CHECKPOINT_DIR}" _PLAIN_CONFIG_FILE="${CONFIG_FILE}"
        CHECKPOINT_DIR="${_RESUME_DIR}/checkpoints"
        CONFIG_FILE="${_RESUME_DIR}/void-installer.conf"
        export CHECKPOINT_DIR
    fi

    init_logging

    einfo "========================================="
    einfo "${INSTALLER_NAME} v${INSTALLER_VERSION}"
    einfo "========================================="
    einfo "Mode: ${MODE}"
    [[ "${DRY_RUN}" == "1" ]] && ewarn "DRY-RUN mode enabled"

    case "${MODE}" in
        full)
            run_configuration_wizard
            screen_progress
            run_post_install
            ;;
        configure)
            run_configuration_wizard
            ;;
        install)
            if [[ ${CONFIG_GIVEN} -eq 0 ]]; then require_own_config; fi
            config_load "${CONFIG_FILE}"
            deserialize_detected_oses
            init_dialog
            say_dropped_options "${CONFIG_FILE}"
            offer_network
            screen_progress
            run_post_install
            ;;
        resume)
            # Every mount fails without it, and the answer would be "nothing found".
            # A dry run has to look at the disks as well.
            is_root || die "--resume has to look at the disks: run it as root"
            local resume_rc=0
            # First, because an encrypted disk needs its passphrase
            init_dialog
            try_resume_from_disk || resume_rc=$?
            local not_looked_into=""
            if [[ -n "${RESUME_UNREADABLE}" ]]; then not_looked_into="\n\nNot looked into, cannot be mounted: ${RESUME_UNREADABLE}"; fi

            case ${resume_rc} in
                0)
                    # Config + checkpoints recovered
                    config_load "${CONFIG_FILE}"
                    say_dropped_options "The configuration of the interrupted installation"
                    _adopt_found_installation

                    # Show recovered checkpoints
                    local completed_list=""
                    local cp_name
                    for cp_name in "${CHECKPOINTS[@]}"; do
                        if checkpoint_reached "${cp_name}"; then
                            completed_list+="  - ${cp_name}\n"
                        fi
                    done
                    dialog_msgbox "Resume: Data Recovered" \
                        "Found previous installation on ${RESUME_FOUND_PARTITION}.\n\nDisk: ${TARGET_DISK}\nEFI:  ${ESP_PARTITION:-?}\nHost: ${HOSTNAME:-?}${not_looked_into}\n\nRecovered config and checkpoints:\n\n${completed_list}\nResuming installation..." || true

                    offer_network
                    screen_progress
                    run_post_install
                    ;;
                1)
                    # Only checkpoints, no config — try inference from partition
                    local infer_rc=0
                    infer_config_from_partition "${RESUME_FOUND_PARTITION}" "${RESUME_FOUND_FSTYPE}" || infer_rc=$?

                    if [[ ${infer_rc} -eq 0 ]]; then
                        # Sufficient config inferred — save and proceed
                        _adopt_found_installation
                        resume_adopt_swap
                        SWAP_TYPE="${SWAP_TYPE:-zram}"   # not known: what the wizard offers first
                        export SWAP_TYPE
                        config_save "${CONFIG_FILE}"

                        local inferred_summary=""
                        inferred_summary+="Partition: ${ROOT_PARTITION:-?}\n"
                        inferred_summary+="Disk: ${TARGET_DISK:-?}\n"
                        inferred_summary+="Filesystem: ${FILESYSTEM:-?}\n"
                        inferred_summary+="ESP: ${ESP_PARTITION:-?}\n"
                        inferred_summary+="Swap: ${SWAP_TYPE}\n"
                        [[ -n "${HOSTNAME:-}" ]] && inferred_summary+="Hostname: ${HOSTNAME}\n"
                        [[ -n "${TIMEZONE:-}" ]] && inferred_summary+="Timezone: ${TIMEZONE}\n"
                        [[ -n "${LOCALE:-}" ]] && inferred_summary+="Locale: ${LOCALE}\n"
                        [[ -n "${KERNEL_TYPE:-}" ]] && inferred_summary+="Kernel: ${KERNEL_TYPE}\n"
                        [[ -n "${GPU_VENDOR:-}" ]] && inferred_summary+="GPU: ${GPU_VENDOR}\n"

                        local completed_list=""
                        local cp_name
                        for cp_name in "${CHECKPOINTS[@]}"; do
                            if checkpoint_reached "${cp_name}"; then
                                completed_list+="  - ${cp_name}\n"
                            fi
                        done

                        dialog_msgbox "Resume: Config Inferred" \
                            "Found checkpoints on ${RESUME_FOUND_PARTITION} (no config file).${not_looked_into}\n\nInferred configuration:\n${inferred_summary}\nCompleted phases:\n${completed_list}\nResuming installation..." || true

                        offer_network
                        screen_progress
                        run_post_install
                    else
                        # Partial inference — pre-filled wizard, and with nobody to fill
                        # in the rest it has no place
                        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
                            die "Found an interrupted installation on ${RESUME_FOUND_PARTITION}, but not all of its settings, and --non-interactive leaves nobody to ask. Nothing was changed. Run ./install.sh --resume without it."
                        fi
                        dialog_msgbox "Resume: Partial Recovery" \
                            "Found checkpoints on ${RESUME_FOUND_PARTITION} but could not fully infer configuration.\n\nSome fields have been pre-filled from the installed system.\nPlease complete the wizard. Completed phases will be skipped automatically.${not_looked_into}" || true

                        run_configuration_wizard
                        screen_progress
                        run_post_install
                    fi
                    ;;
                2)
                    # Not a reason to offer a new installation: --resume never gets
                    # to partitioning, whatever it finds
                    die "No interrupted installation was found on any connected disk. ${RESUME_CHANGED:-Nothing was changed.} To install, run ./install.sh"
                    ;;
                3)
                    die "${RESUME_PROBLEM} ${RESUME_CHANGED:-Nothing was changed.} To install from scratch, run ./install.sh"
                    ;;
            esac
            ;;
        chroot)
            # Running inside chroot
            export _IN_CHROOT=1
            config_load "${CONFIG_FILE}"
            deserialize_detected_oses
            _do_chroot_phases
            ;;
        *)
            die "Unknown mode: ${MODE}"
            ;;
    esac

    einfo "Done."
}

main "$@"
