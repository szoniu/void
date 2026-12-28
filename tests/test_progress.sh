#!/usr/bin/env bash
# tests/test_progress.sh — when the disk may be partitioned, and when never
#
# The real screen_progress. Only the steps that touch a disk are stubbed; each
# leaves a trace, so the assertions are about what would have happened, in order.
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _VOID_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=0
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config hardware disk luks swap chroot hooks preset; do
    source "${LIB_DIR}/${_m}.sh"
done
source "${TUI_DIR}/progress.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}
assert_contains() {
    if [[ "$3" == *"$2"* ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — '$2' not in: ${3:0:300}"; (( FAIL++ )) || true
    fi
}

# The code checks [[ -b ]], so it takes a real device node. Nothing opens it:
# mounting and partitioning are stubbed.
R=$(lsblk -dnpo NAME 2>/dev/null | head -1) || true
if [[ ! -b "${R:-}" ]]; then
    echo "  FAIL: this test needs a machine with a block device"; exit 1
fi

# _go <mode> <checkpoints> <root in the config> <what mounting gives: root|other|nothing> <answer to "Resume?"> [VAR=value...]
_go() {
    (
        MODE="$1" ROOT_PARTITION="$3" ESP_PARTITION=/dev/x1 TARGET_DISK=/dev/x PARTITION_SCHEME=auto
        local gives="$4" answer="$5" c v
        RESUME_FOUND_PARTITION=""; if [[ "${MODE}" == resume ]]; then RESUME_FOUND_PARTITION="$3"; fi
        LUKS_ENABLED=no
        rm -rf "${T}/cp" "${MOUNTPOINT}"; mkdir -p "${T}/cp" "${MOUNTPOINT}"
        for c in $2; do touch "${T}/cp/${c}"; done
        : > "${T}/trace"
        shift 5; for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
        _t() { echo "$1" >> "${T}/trace"; }

        validate_config_gate() { :; }
        disk_execute_plan() { _t FORMAT; gives=root; ROOT_PARTITION="${R}"; }
        mount_filesystems() { _t mount; }
        _mounted_root_device() {
            grep -q mount "${T}/trace" || return 0
            case "${gives}" in root) echo "${ROOT_PARTITION}" ;; other) echo /dev/other2 ;; esac
        }
        mountpoint() { [[ -n "$(_mounted_root_device)" ]]; }
        get_uuid() { echo "uuid-of-$1"; }
        luks_prompt_passphrase() { _t ask; _LUKS_PASSPHRASE=x; }
        preflight_checks() { :; }
        rootfs_download() { _t rootfs; }; rootfs_verify() { :; }; rootfs_extract() { :; }
        xbps_configure_mirror() { :; }; xbps_configure_nonfree() { :; }
        copy_dns_info() { :; }; copy_installer_to_chroot() { :; }; chroot_setup() { :; }
        _run_chroot_with_live_output() { _t chroot; }
        dialog_infobox() { :; }; dialog_msgbox() { :; }
        dialog_yesno() { [[ "${answer}" == yes ]]; }
        screen_progress
    ) >/dev/null 2>"${T}/err" || echo "STOP" >> "${T}/trace"
    paste -sd' ' "${T}/trace"
}

echo "=== New installation ==="
assert_eq "partitions once, then the rest" "FORMAT mount rootfs chroot" "$(_go full "" "" root yes)"

echo "=== --resume never partitions (void#44) ==="
# The first mount is for looking at the checkpoints, the second is the disks phase
assert_eq "the disks checkpoint is there" "mount mount rootfs chroot" "$(_go resume disks "${R}" root yes)"
assert_eq "it is missing, the installation is not" "mount mount rootfs chroot" "$(_go resume users "${R}" root yes)"
assert_eq "no checkpoint that would prove anything: still only mounts" "mount mount rootfs chroot" "$(_go resume preflight "${R}" root yes)"
assert_eq "the partition cannot be mounted: stop" "mount STOP" "$(_go resume "disks users" "${R}" nothing yes)"
assert_contains "…with a reason" "cannot be mounted" "$(cat "${T}/err")"
# Dropping them would run every phase again over a finished system
assert_eq "…and the checkpoints stay" "disks users" "$(command ls "${T}/cp" | paste -sd' ' -)"
assert_eq "something else is mounted there: stop" "mount STOP" "$(_go resume disks "${R}" other yes)"
assert_eq "no such partition: stop" "STOP" "$(_go resume disks /dev/none2 root yes)"
assert_eq "unattended: the same" "mount STOP" "$(_go resume disks "${R}" nothing yes NON_INTERACTIVE=1)"
assert_eq "answer No: stop, a new installation goes through the wizard" "mount STOP" "$(_go resume disks "${R}" root no)"
assert_contains "…with a reason" "Nothing was changed" "$(cat "${T}/err")"

echo "=== --resume and LUKS ==="
_luks=(LUKS_ENABLED=yes LUKS_PARTITION="${R}")
luks_open_for_resume() { [[ "${CAN_OPEN}" == 1 ]]; }
assert_eq "container opened: goes on, no new passphrase" "mount mount rootfs chroot" \
    "$(CAN_OPEN=1; _go resume disks "${R}" root yes "${_luks[@]}")"
assert_eq "container not opened: stop before anything is mounted" "STOP" \
    "$(CAN_OPEN=0; _go resume disks "${R}" root yes "${_luks[@]}")"
assert_contains "…with a reason" "Could not unlock" "$(cat "${T}/err")"
assert_eq "…and the checkpoints stay" "disks" "$(command ls "${T}/cp")"
assert_eq "new installation: the passphrase is asked for before the screen goes to the log" \
    "ask FORMAT mount rootfs chroot" "$(CAN_OPEN=0; _go install "" "" root yes "${_luks[@]}")"

echo "=== --install repeated after a failure ==="
assert_eq "stopped before partitioning: partitions" "FORMAT mount rootfs chroot" "$(_go install preflight "" root yes)"
assert_eq "resume, the config knows the root: only mounts" "mount mount rootfs chroot" "$(_go install disks "${R}" root yes)"
assert_eq "resume, the config does not know it: stop, not FORMAT" "STOP" "$(_go install "disks rootfs_extract" "" root yes)"
assert_contains "…and points to --resume" "install.sh --resume" "$(cat "${T}/err")"
assert_eq "start fresh: partitions" "mount FORMAT mount rootfs chroot" "$(_go install disks "${R}" root no)"

echo "=== What --resume will find on the disk ==="
_saved() {
    ( MOUNTPOINT="${T}/target"; mkdir -p "${MOUNTPOINT}/tmp"; CONFIG_FILE="${T}/my own.conf"
      ESP_PARTITION=/dev/sda1 SWAP_PARTITION=/dev/sda3 SWAP_TYPE="$1" ESP_UUID=old SWAP_UUID=old
      mountpoint() { return 0; }; get_uuid() { echo "uuid-of-$1"; }
      _save_config_to_target ) 2>/dev/null
    grep -E "^(ESP|SWAP)_UUID=" "${T}/target${CONFIG_ON_TARGET}" | paste -sd' ' -
}
assert_eq "UUIDs of the ESP and swap, under the name --resume looks for" \
    "ESP_UUID='uuid-of-/dev/sda1' SWAP_UUID='uuid-of-/dev/sda3'" "$(_saved partition)"
assert_eq "no swap partition: no UUID left from before" "ESP_UUID='uuid-of-/dev/sda1' SWAP_UUID=''" "$(_saved zram)"

echo "=== The last message ==="
_last() { ( dialog_msgbox() { echo "$1: $2"; return 1; }; ENABLE_SECUREBOOT=no DRY_RUN="${2:-0}"; show_installation_result "$1"; echo "code $?" ); }
assert_contains "complete" "successfully installed" "$(_last "")"
assert_contains "Esc on it does not fail the run" "code 0" "$(_last "")"
out=$(_last $'  - Installing GRUB\n  - Users')
assert_contains "skipped steps: incomplete" "Installation Incomplete" "${out}"
assert_contains "…with the list on separate lines" '  - Installing GRUB\n  - Users' "${out}"
assert_eq "…and no word of success" "0" "$(grep -c "successfully" <<< "${out}" || true)"
assert_contains "dry run" "no disk was changed" "$(_last "" 1)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
