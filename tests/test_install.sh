#!/usr/bin/env bash
# tests/test_install.sh — install.sh itself, and what may not leak or be planted
# (the smaller faults collected in void#47)
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _VOID_INSTALLER=1
export SCRIPT_DIR
export LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CONFIG_FILE="${T}/config.conf"
export CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt" DRY_RUN=0 NON_INTERACTIVE=1 TMPDIR="${T}"
: > "${LOG_FILE}"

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

# _installer <commands> — install.sh with its functions, but without main: the last
# line of the script is replaced, so everything above it is the real thing.
_installer() {
    { sed '$d' "${SCRIPT_DIR}/install.sh"; echo "$1"; } > "${T}/install-under-test.sh"
    # SCRIPT_DIR is computed from the location of the script
    sed -i "s|^SCRIPT_DIR=.*|SCRIPT_DIR='${SCRIPT_DIR}'|" "${T}/install-under-test.sh"
    shift
    bash "${T}/install-under-test.sh" "$@" 2>&1 < /dev/null
}
assert_eq "the last line of install.sh is the call this test replaces" 'main "$@"' "$(tail -1 "${SCRIPT_DIR}/install.sh")"

echo "=== A second run does not take the chroot apart ==="
# It used to look only at the mount point, whoever had made it
mkdir -p "${T}/bin"
printf '#!/bin/sh\nexit 0\n' > "${T}/bin/mountpoint"          # everything is mounted
printf '#!/bin/sh\necho "umount $*" >> "%s/umounts"\n' "${T}" > "${T}/bin/umount"
chmod +x "${T}/bin/"*
PATH="${T}/bin:${PATH}" bash "${SCRIPT_DIR}/install.sh" --help > "${T}/help" 2>&1 < /dev/null
assert_contains "--help prints the help" "Usage:" "$(cat "${T}/help")"
assert_eq "…and does not touch the mounts of a running installation" "0" "$(grep -c 'Cleaning up mount points' "${T}/help" || true)"
out=$(_installer 'chroot_teardown() { echo TEARDOWN; }; _CHROOT_MOUNTED=1; exit 0')
assert_contains "its own mounts it does clean up" "TEARDOWN" "${out}"

echo "=== The reason for stopping is on the screen ==="
out=$(_installer 'exec 4>&2; exec 2>>"${LOG_FILE}"; die "the reason"' || true)
assert_contains "also when stderr goes to the log" "the reason" "${out}"

echo "=== --non-interactive reaches the chroot ==="
_inner='chroot_exec() { echo "ARGS: $*"; }; run_chroot_phase'
assert_contains "passed on" "__chroot_phase --config /tmp/void-installer/config.conf --non-interactive" "$(_installer "${_inner}" --non-interactive)"
assert_eq "not invented" "0" "$(grep -c -- '--non-interactive' <<< "$(_installer "${_inner}")" || true)"

echo "=== --resume does not overwrite the user's file ==="
echo "mine" > "${T}/mine.conf"
rc=0; out=$(bash "${SCRIPT_DIR}/install.sh" --resume --config "${T}/mine.conf" 2>&1 < /dev/null) || rc=$?
assert_eq "--resume with --config is refused" "1 mine" "${rc} $(cat "${T}/mine.conf")"
assert_contains "…with a reason" "cannot be combined with --config" "${out}"

echo "=== The recovered config is tied to this boot or thrown away ==="
_adopt='RESUME_FOUND_PARTITION=/dev/sdb2 ROOT_PARTITION=/dev/sda2 ESP_PARTITION=/dev/sda1 TARGET_DISK=/dev/sda
lsblk() { :; }; cryptsetup() { return 4; }; mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/disks"; config_save "${CONFIG_FILE}"
'
_installer "${_adopt} _adopt_found_installation" >/dev/null
assert_eq "it fits: saved with the names of today" "ESP_PARTITION='/dev/sdb1' ROOT_PARTITION='/dev/sdb2'" \
    "$(grep -E '^(ROOT|ESP)_PARTITION=' "${CONFIG_FILE}" | paste -sd' ' -)"
rc=0; out=$(_installer "${_adopt} RESUME_FOUND_PARTITION=/dev/sdb7; _adopt_found_installation; echo WENT ON") || rc=$?
assert_eq "it does not: stop" "1 0" "${rc} $(grep -c 'WENT ON' <<< "${out}" || true)"
# With names of another boot, a later --install would format whatever has them now
assert_eq "…and neither the config nor the checkpoints stay in /tmp" "" "$(command ls -d "${CONFIG_FILE}" "${CHECKPOINT_DIR}" 2>/dev/null || true)"

_main() {   # <code of the scan> — what main does with it
    _installer "init_dialog() { :; }; try_resume_from_disk() { RESUME_LOCKED=/dev/sda2; return $1; }
        dialog_msgbox() { :; }; run_wizard() { echo WIZARD; TARGET_DISK=/dev/sdc; }; release_mountpoint() { :; }
        screen_progress() { echo \"PROGRESS \${MODE}\"; }; run_post_install() { :; }; main" --resume || true
}
out=$(_main 3)
assert_contains "locked containers: stop and name them" "were not unlocked: /dev/sda2" "${out}"
assert_eq "…no wizard" "0" "$(grep -c 'WIZARD' <<< "${out}" || true)"
assert_contains "nothing found: the wizard starts a new installation" "PROGRESS full" "$(_main 2)"

echo "=== A dry run leaves a real installation alone ==="
mkdir -p "${CHECKPOINT_DIR}" "${T}/hooks"; touch "${CHECKPOINT_DIR}/disks"; echo "real" > "${CONFIG_FILE}"
printf '#!/bin/sh\ntouch "%s/hook-ran"\n' "${T}" > "${T}/hooks/before_disks.sh"; chmod +x "${T}/hooks/before_disks.sh"
out=$(HOOKS_DIR="${T}/hooks" _installer 'run_configuration_wizard() { config_save "${CONFIG_FILE}"; }
    screen_progress() { checkpoint_clear; checkpoint_set preflight; maybe_exec before_disks; echo "MP ${MOUNTPOINT}"; }
    run_post_install() { :; }; main' --dry-run)
assert_eq "checkpoints and config are as they were" "disks real" "$(command ls "${CHECKPOINT_DIR}") $(cat "${CONFIG_FILE}")"
assert_eq "user hooks do not run" "no" "$([[ -e "${T}/hook-ran" ]] && echo yes || echo no)"
assert_contains "…but are mentioned" "Would run hook: before_disks" "${out}"
assert_eq "it works in a directory of its own" "0" "$(grep -c "MP ${MOUNTPOINT}\$" <<< "${out}" || true)"
assert_eq "…and removes it" "" "$(find "${T}" -maxdepth 1 -name 'void-dry-run.*')"
HOOKS_DIR="${T}/hooks" _installer 'maybe_exec before_disks' >/dev/null
assert_eq "a real run does run the hook" "yes" "$([[ -e "${T}/hook-ran" ]] && echo yes || echo no)"

echo "=== Steps skipped before the chroot ==="
rm -rf "${MOUNTPOINT}"; mkdir -p "${MOUNTPOINT}/var/log"
printf 'date\tFormat ESP\tcmd: x\n' > "${SKIPPED_LOG}"; printf 'date\tInstalling GRUB\tcmd: y\n' > "${MOUNTPOINT}/var/log/void-installer-skipped.log"
out=$(PATH="${T}/bin:${PATH}" _installer 'unmount_filesystems() { :; }; _install_gum_to_target() { :; }
    dialog_msgbox() { echo "$1: $2"; }; dialog_yesno() { return 1; }; run_post_install')
assert_contains "both records are in the last message" '  - Format ESP\n  - Installing GRUB' "${out}"
assert_eq "…and on the installed system" "2" "$(grep -c . "${MOUNTPOINT}/var/log/void-installer-skipped.log")"
rm -f "${SKIPPED_LOG}"

# ---------------------------------------------------------------------------
for _m in constants logging utils resume dialog config hardware disk hooks preset; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/user_config.sh"
source "${TUI_DIR}/wifi_config.sh"
source "${TUI_DIR}/preset_save.sh"
source "${TUI_DIR}/summary.sh"

echo "=== Bundled gum: a fresh private directory ==="
( command() { [[ "$*" == "-v gum" ]] && return 1; builtin command "$@"; }
  _try_gum_backend && { echo "${GUM_CMD}"; command ls -ld "${_GUM_DIR}" | cut -c1-10; }
  remove_bundled_gum; [[ ! -e "${GUM_CMD}" ]] && echo removed ) > "${T}/gum" 2>/dev/null || true
assert_contains "unpacked under a random name" "${T}/void-installer-gum." "$(sed -n 1p "${T}/gum")"
assert_eq "only its owner gets in" "drwx------" "$(sed -n 2p "${T}/gum")"
assert_eq "gone at the end" "removed" "$(sed -n 3p "${T}/gum")"

echo "=== Somebody else's text does not drive the terminal ==="
_ctrl() { printf '%s' "$1" | LC_ALL=C grep -c "$(printf '[\001-\010\013-\037\177]')" || true; }
gum() { printf '%s\n' "${@: -1}"; }
# A disk label as lsblk writes it, a real ESC byte, and CSI encoded in UTF-8
out=$(_gum_style_box "T" "Will be erased:\n\n  x\x1b[2Jy $(printf 'a\\e[2J b\033[2J c\302\2332J') Łódź")
assert_eq "no control characters" "0" "$(_ctrl "${out}")"
assert_eq "no CSI in UTF-8 either" "0" "$(printf '%s' "${out}" | LC_ALL=C grep -c "$(printf '\302\233')" || true)"
assert_contains "the label is shown as text" 'x\x1b[2Jy' "${out}"
assert_contains "\\n still breaks the line" $'erased:\n\n  x' "${out}"
assert_contains "Polish letters stay" "Łódź" "${out}"
unset -f gum

echo "=== The LUKS key goes only where it belongs ==="
source "${LIB_DIR}/chroot.sh"
# _key_copied <LUKS_ENABLED> <partition the staged key opens> — installing on /dev/new2
_key_copied() {
    (
        MOUNTPOINT="${T}/keytarget"; rm -rf "${MOUNTPOINT}"; mkdir -p "${MOUNTPOINT}${T}"
        LUKS_ENABLED="$1" LUKS_PARTITION=/dev/new2 FITS="$2"
        LUKS_KEYFILE_STAGE="${T}/key"; echo secret > "${LUKS_KEYFILE_STAGE}"
        cryptsetup() { [[ "$1 $2" == "open --test-passphrase" && "${*: -1}" == "${FITS}" ]]; }
        copy_installer_to_chroot >/dev/null 2>&1
        if [[ -e "${MOUNTPOINT}${LUKS_KEYFILE_STAGE}" ]]; then echo copied; else echo no; fi
    )
}
assert_eq "encrypted installation, its own key" "copied" "$(_key_copied yes /dev/new2)"
assert_eq "key left by an attempt on another disk" "no" "$(_key_copied yes /dev/old2)"
assert_eq "installation without encryption" "no" "$(_key_copied no /dev/old2)"

echo "=== The network name does not choose the file ==="
( NM_PROFILE_DIR="${T}/nm"; nmcli() { :; }; ensure_dns() { :; }; has_network() { return 0; }
  _wifi_connect_nm "../../escaped" "abc" 0 ) >/dev/null 2>&1
assert_eq "profile stays in its directory" "void-installer.nmconnection" "$(command ls "${T}/nm")"
assert_contains "…and carries the name inside" "ssid=../../escaped" "$(cat "${T}/nm/void-installer.nmconnection")"
assert_eq "nothing outside" "" "$(find "${T}" -name 'escaped*')"

echo "=== Password hashes stay out of the environment ==="
out=$( unset ROOT_PASSWORD_HASH USER_PASSWORD_HASH
    dialog_passwordbox() { echo "same password"; }; dialog_inputbox() { echo "jan"; }; dialog_msgbox() { :; }
    screen_user_config >/dev/null 2>&1; echo "set=${ROOT_PASSWORD_HASH:0:3}${USER_PASSWORD_HASH:0:3}"
    env | grep -c PASSWORD_HASH || true )
assert_eq "set, but not exported" 'set=$6$$6$ 0' "$(paste -sd' ' - <<< "${out}")"

echo "=== A preset that was not written is not announced as saved ==="
_save_preset() {
    ( dialog_yesno() { return 0; }; dialog_inputbox() { echo "$TARGET"; }; dialog_msgbox() { echo "$1"; }
      TARGET="$1"; rc=0; screen_preset_save || rc=$?; echo "code ${rc}" ) 2>/dev/null | paste -sd' ' -
}
: > "${T}/a-file"
assert_eq "cannot be written" "Preset Not Saved code 0" "$(_save_preset "${T}/a-file/preset.conf")"
assert_eq "written" "Preset Saved code 0" "$(_save_preset "${T}/preset.conf")"

echo "=== Summary when an installation is being continued (void#48) ==="
# _summary <found partition> — the questions asked, then the filesystem it ends with
_summary() {
    (
        RESUME_FOUND_PARTITION="$1" RESUME_FOUND_FSTYPE=xfs ROOT_PARTITION=/dev/sdb2 TARGET_DISK=/dev/sdb
        PARTITION_SCHEME=auto FILESYSTEM=ext4 LUKS_ENABLED=no; declare -A DETECTED_OSES=()
        validate_config() { :; }; dialog_gauge() { cat >/dev/null; }; sleep() { :; }
        dialog_msgbox() { echo "$1" >> "${T}/said"; }; dialog_yesno() { echo "ask: $1" >> "${T}/said"; }
        dialog_inputbox() { echo "type: $1" >> "${T}/said"; echo YES; }
        : > "${T}/said"; screen_summary >/dev/null 2>&1; echo "$(paste -sd'|' "${T}/said") ${FILESYSTEM}"
    )
}
assert_eq "no talk of erasing, and the filesystem that is on the disk" "Installation Summary|ask: Resume Installation xfs" "$(_summary /dev/sdb2)"
assert_eq "a new installation is confirmed as before" "Installation Summary|WARNING|type: Confirm Installation ext4" "$(_summary "")"

echo "=== The target has to be a disk one can erase ==="
# _problem <type> <ro> <mount point> [scheme]
_problem() {
    ( TYPE="$1" RO="$2" MP="$3"
      lsblk() { case "$*" in "-dnro TYPE"*) echo "${TYPE}" ;; "-dnro RO"*) echo "${RO}" ;; "-nro MOUNTPOINT"*) printf '\n%s\n' "${MP}" ;; esac; }
      disk_problem /dev/x "${4:-auto}" )
}
assert_eq "a disk" "" "$(_problem disk 0 "")"
assert_eq "a partition" "is not a whole disk" "$(_problem part 0 "")"
assert_eq "a write-protected one" "is read-only" "$(_problem disk 1 "")"
assert_eq "the live medium" "holds the running live system" "$(_problem disk 0 /run/initramfs/live)"
assert_eq "the running system" "holds the running live system" "$(_problem disk 0 /)"
assert_eq "…which dual-boot leaves alone" "" "$(_problem disk 0 / dual-boot)"
assert_eq "/home of another disk is no obstacle" "" "$(_problem disk 0 /home)"
assert_eq "no such device" "cannot be examined" "$(disk_problem /dev/none-such)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
