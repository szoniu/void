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

echo "=== Ctrl+C while a partition of somebody else is looked at (void#56) ==="
# In a subshell, as most looks are. The partition must not stay read-only.
_look='findmnt() { return 1; }; blockdev() { echo "$*" >> "${OUT}"; [[ "$1" != --getro ]] || echo 0; }; umount() { echo "umount $1" >> "${OUT}"; }
mount() { kill -INT $$; sleep 1; }; mkdir "${OUT}.dir"; x=$(mount_untouched /dev/x1 ext4 "${OUT}.dir"); echo NOT-STOPPED'
rm -rf "${T}/look" "${T}/look.dir"; export OUT="${T}/look"
out=$(TMPDIR="${T}" _installer "${_look}" || true)
assert_eq "cleanup unmounts it and gives it back" "--getro /dev/x1|--setro /dev/x1|umount ${T}/look.dir|--setrw /dev/x1" "$(paste -sd'|' - < "${T}/look")"
assert_eq "…and leaves nothing behind" "" "$(find "${T}" -maxdepth 1 \( -name 'void-untouched*' -o -name look.dir \); grep -o NOT-STOPPED <<< "${out}" || true)"

echo "=== The reason for stopping is on the screen ==="
out=$(_installer 'exec 4>&2; exec 2>>"${LOG_FILE}"; die "the reason"' || true)
assert_contains "also when stderr goes to the log" "the reason" "${out}"

echo "=== --non-interactive reaches the chroot ==="
_inner='chroot_exec() { echo "ARGS: $*"; }; run_chroot_phase'
assert_contains "passed on" "__chroot_phase --config /tmp/void-installer/config.conf --non-interactive" "$(_installer "${_inner}" --non-interactive)"
assert_eq "not invented" "0" "$(grep -c -- '--non-interactive' <<< "$(_installer "${_inner}")" || true)"

echo "=== Checkpoints of the chroot (void#36) ==="
# Inside, the directory of the host's path led to /mnt/void/mnt/void/tmp/...
out=$(CHECKPOINT_DIR=/mnt/void/tmp/void-installer-checkpoints _installer 'init_logging() { :; }; elog() { :; }; einfo() { :; }; config_load() { :; }
    deserialize_detected_oses() { :; }; _do_chroot_phases() { echo "DIR ${CHECKPOINT_DIR}"; }; main' __chroot_phase)
assert_contains "are where the outer process looks for them" "DIR /tmp/void-installer-checkpoints" "${out}"
# system_finalize used to clear them first: a crash before the last one was written
# left a finished system without any, and the next run offered to format it
source_finalize=$(sed -n '/^system_finalize()/,/^}/p' "${LIB_DIR}/system.sh")
assert_eq "finishing does not clear them" "0" "$(grep -c 'checkpoint_clear\|void-installer.conf' <<< "${source_finalize}" || true)"
: > "${T}/target.conf"
out=$(CONFIG_ON_TARGET="${T}/target.conf" _installer 'checkpoint_reached() { [[ "$1" != finalize ]]; }; maybe_exec() { :; }; xbps_repair_interrupted() { :; }
    rootfs_remove_tarball() { :; }; system_finalize() { :; }; checkpoint_set() { [[ -e "${CONFIG_ON_TARGET}" ]] && echo "SET $1 with config"; }; _do_chroot_phases')
assert_contains "the config with its password hashes goes after the last checkpoint" "SET finalize with config" "${out}"
assert_eq "…but it does go" "no" "$([[ -e "${T}/target.conf" ]] && echo yes || echo no)"
# The chroot runs from a copy of the installer, and its config is in there: a second set of
# password hashes, and whatever presets the copied directory had
# _copy <directory the installer runs from> — what is left of the copy after the last phase
_copy() {
    mkdir -p "${T}/copy/presets" "${T}/repo"; touch "${T}/copy/my.conf" "${T}/copy/presets/old.conf" "${T}/repo/my.conf"
    CHROOT_INSTALLER_DIR="${T}/copy" CONFIG_ON_TARGET="${T}/target.conf" _installer 'checkpoint_reached() { [[ "$1" != finalize ]]; }; maybe_exec() { :; }; xbps_repair_interrupted() { :; }
        rootfs_remove_tarball() { :; }; system_finalize() { :; }; checkpoint_set() { [[ -e "${CHROOT_INSTALLER_DIR}/my.conf" ]] && echo "SET with copy"; }; SCRIPT_DIR="'"$1"'"; _do_chroot_phases' | grep -o 'SET with copy' || true
    if [[ -e "${T}/copy" ]]; then echo "copy left"; fi
    if [[ ! -e "${T}/repo/my.conf" ]]; then echo "repository deleted"; fi
}
assert_eq "so does the copy it runs from" "SET with copy" "$(_copy "${T}/copy" | paste -sd' ' -)"
mkdir -p "${T}/copy/.git"
assert_eq "a repository somebody works in is not that copy" "SET with copy copy left" "$(_copy "${T}/copy" | paste -sd' ' -)"
rm -rf "${T}/copy"; touch "${T}/target.conf.a1B2c3" "${T}/target.config"; _copy "${T}/copy" >/dev/null
assert_eq "a config cut off while it was being saved goes as well, nothing else does" "target.config" "$(cd "${T}" && compgen -G 'target.conf*' | paste -sd' ' -)"
assert_eq "run from anywhere else, it deletes nothing" "SET with copy copy left" "$(_copy "${T}/repo" | paste -sd' ' -)"
# _inner <reached checkpoints> — the real chroot phases up to the kernel
_inner() {
    _installer "xbps_update() { echo UPDATE; }; xbps_repair_interrupted() { echo REPAIR; }; rootfs_remove_tarball() { echo TARBALL; }
        checkpoint_reached() { [[ \" $1 \" == *\" \$1 \"* ]]; }; checkpoint_set() { :; }; maybe_exec() { :; }
        kernel_install() { exit 0; }; for f in system_set_timezone system_set_locale system_set_hostname system_set_keymap system_create_users; do eval \"\$f() { :; }\"; done
        _do_chroot_phases" | grep -E '^(UPDATE|REPAIR|TARBALL)$' | paste -sd' ' -
}
assert_eq "first time: update, then the ROOTFS is not needed any more" "UPDATE TARBALL" "$(_inner "")"
assert_eq "entered again: packages are checked before going on" "REPAIR TARBALL" "$(_inner "xbps_update users")"

echo "=== --resume does not overwrite the user's file ==="
echo "mine" > "${T}/mine.conf"
rc=0; out=$(bash "${SCRIPT_DIR}/install.sh" --resume --config "${T}/mine.conf" 2>&1 < /dev/null) || rc=$?
assert_eq "--resume with --config is refused" "1 mine" "${rc} $(cat "${T}/mine.conf")"
assert_contains "…with a reason" "cannot be combined with --config" "${out}"

echo "=== What main does with the result of the scan ==="
# _main <code of the scan> <found partition> [more stubs] — the real main in resume
# mode. The disk was /dev/sda when the config was written and it is /dev/sdb now.
_main() {
    _installer "is_root() { ${ROOT:-true}; }; init_dialog() { :; }
        detect_esp() { ESP_PARTITIONS=(/dev/sdb1); }
        detect_installed_oses() { declare -gA DETECTED_OSES=(${OSES:-}); serialize_detected_oses; }
        try_resume_from_disk() {
            RESUME_PROBLEM='Locked: /dev/sda2.' RESUME_FOUND_PARTITION=$2 RESUME_FOUND_FSTYPE=ext4
            mkdir -p \"\${CHECKPOINT_DIR}\"; touch \"\${CHECKPOINT_DIR}/disks\"; echo \"DATA IN \${CHECKPOINT_DIR}\"
            printf '%s\\n' TARGET_DISK=/dev/sda ROOT_PARTITION=/dev/sda2 ESP_PARTITION=/dev/sda1 SWAP_TYPE=zram > \"\${CONFIG_FILE}\"; return $1; }
        infer_config_from_partition() { [[ -z \"\${INFER_FAILS:-}\" ]] || return 1; ROOT_PARTITION=/dev/sda2 ESP_PARTITION=/dev/sda1 TARGET_DISK=/dev/sda SWAP_TYPE=zram; }
        lsblk() { [[ \"\$1\" != -nsrpo ]] || echo \"\$(_partition_to_disk \"\${*: -1}\") disk\"; }; cryptsetup() { return 4; }
        dialog_msgbox() { return 1; }; has_terminal() { :; }; run_wizard() { echo WIZARD; TARGET_DISK=\${WIZARD_DISK:-/dev/sdc}; ROOT_PARTITION=\${WIZARD_ROOT:-}; }; release_mountpoint() { :; }
        screen_progress() { echo \"SCHEME \${PARTITION_SCHEME:-} reuse=\${ESP_REUSE:-} windows=\${WINDOWS_DETECTED:-0} swap=\${SWAP_TYPE:-}\"; echo \"PROGRESS \${MODE} root=\${ROOT_PARTITION:-} esp=\${ESP_PARTITION:-} disk=\${TARGET_DISK} \$(command ls \"\${CHECKPOINT_DIR}\" 2>/dev/null) config=\$(grep -c ESP_PARTITION=./dev/sdb1 \"\${CONFIG_FILE}\")\"; }
        run_post_install() { :; }; ${3:-} main" --resume || echo "CODE $?"
}
_progress() { grep -o 'PROGRESS.*' <<< "$1" || true; }
# dialog_msgbox answers Esc all along: on a window that only informs it is no error
out=$(_main 0 /dev/sdb2)
assert_eq "config found: goes on with the names of today" "PROGRESS resume root=/dev/sdb2 esp=/dev/sdb1 disk=/dev/sdb disks config=1" "$(_progress "${out}")"
out=$(_main 1 /dev/sdb2)
assert_eq "config worked out: the same" "PROGRESS resume root=/dev/sdb2 esp=/dev/sdb1 disk=/dev/sdb disks config=1" "$(_progress "${out}")"
out=$(_main 0 /dev/sdb7)
assert_contains "config of another partition: stop" "CODE 1" "${out}"
assert_eq "…without going on" "" "$(_progress "${out}")"
assert_contains "…with a reason" "does not match the disks" "${out}"
out=$(INFER_FAILS=1 WIZARD_DISK=/dev/sdb WIZARD_ROOT=/dev/sdb2 _main 1 /dev/sdb2)
assert_contains "wizard, that partition kept: still a resume" "PROGRESS resume root=/dev/sdb2" "${out}"
out=$(INFER_FAILS=1 _main 1 /dev/sdb2 "NON_INTERACTIVE=1;")
assert_contains "wizard with nobody to fill it in: stop, with a reason" "nobody to ask. Nothing was changed" "${out}"
assert_eq "…without opening it" "0" "$(grep -c 'WIZARD\|PROGRESS' <<< "${out}" || true)"
out=$(INFER_FAILS=1 _main 1 /dev/sdb2)
assert_eq "wizard, another disk: a new installation without the old checkpoints" "PROGRESS full root= esp= disk=/dev/sdc" \
    "$(_progress "${out}" | sed 's/esp=[^ ]*/esp=/; s/  *config=.*//')"
# The one that could not be looked into can be the right one, so it is said where the
# user is about to say yes
_shows='RESUME_UNREADABLE=/dev/sda7; dialog_msgbox() { echo "BOX $2"; };'
assert_contains "a partition that cannot be mounted is named before going on" "cannot be mounted: /dev/sda7" "$(_main 0 /dev/sdb2 "${_shows}" | grep BOX)"
assert_contains "…also when the config is worked out" "cannot be mounted: /dev/sda7" "$(_main 1 /dev/sdb2 "${_shows}" | grep BOX)"
assert_contains "…or filled in with the wizard" "cannot be mounted: /dev/sda7" "$(INFER_FAILS=1 _main 1 /dev/sdb2 "${_shows}" | grep BOX)"
# Without root every mount fails, and the answer was "nothing found"
out=$(ROOT=false _main 2 "")
assert_contains "not root: said before anything is looked for" "as root" "${out}"
assert_eq "…instead of looking" "0" "$(grep -c 'DATA IN\|was found' <<< "${out}" || true)"
# The config is lost and Windows is on the same disk, next to the root. The auto scheme
# would have erased it, so this is a dual-boot; without that GRUB does not look for it.
_scheme() { grep -o 'SCHEME.*' <<< "$1" || true; }
_infers='infer_config_from_partition() { ROOT_PARTITION=/dev/sdb2 ESP_PARTITION=/dev/sdb1 TARGET_DISK=/dev/sdb; RESUME_HAS_CONFIG=0; _infer_partition_scheme; };'
out=$(OSES="[/dev/sdb3]=Windows [/dev/sdb2]=Void" _main 1 /dev/sdb2 "${_infers}")
assert_eq "worked out next to another system on the same disk: dual-boot" "SCHEME dual-boot reuse=yes windows=1 swap=zram" "$(_scheme "${out}")"
out=$(OSES="[/dev/sdb2]=Void" _main 1 /dev/sdb2 "${_infers}")
assert_eq "…the half-installed Void is not another system" "SCHEME auto reuse= windows=0 swap=zram" "$(_scheme "${out}")"
out=$(OSES="[/dev/sdc3]=Windows" _main 1 /dev/sdb2 "${_infers}")
assert_eq "…and one on another disk says nothing about this one" "SCHEME auto reuse= windows=1 swap=zram" "$(_scheme "${out}")"
out=$(_main 2 "")
assert_contains "nothing found: stop" "No interrupted installation was found" "${out}"
assert_eq "…and no wizard: --resume does not lead to partitioning" "0" "$(grep -c 'WIZARD' <<< "${out}" || true)"
out=$(_main 3 "")
assert_contains "no answer: stop with the reason" "Locked: /dev/sda2. Nothing was changed" "${out}"
assert_eq "…no wizard either" "0" "$(grep -c 'WIZARD' <<< "${out}" || true)"

echo "=== What --resume copied off the disk does not outlive it ==="
# Left under the usual names, the next run took it for its own progress
rm -rf "${CHECKPOINT_DIR}" "${CONFIG_FILE}"
out=$(_main 0 /dev/sdb7)
assert_eq "not in the usual places" "" "$(command ls -d "${CHECKPOINT_DIR}" "${CONFIG_FILE}" 2>/dev/null || true)"
dir=$(sed -n 's/^DATA IN //p' <<< "${out}")
assert_contains "in a directory of its own" "${T}/void-resume-data." "${dir}"
assert_eq "…gone at the end" "no" "$([[ -e "${dir%/*}" ]] && echo yes || echo no)"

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
  before="${PATH}"
  _try_gum_backend && { dir="${GUM_CMD%/*}"; echo "${GUM_CMD}"; command ls -ld "${_GUM_DIR}" | cut -c1-10; }
  [[ "${PATH}" == "${before}" ]] && echo "same PATH" || echo "another PATH"
  gum --version | cut -c1-12
  remove_bundled_gum; [[ ! -e "${dir}" ]] && echo removed
  # Its name is free now, here and in the chroot, and anybody could read it in /tmp
  mkdir "${dir}"; printf '#!/bin/sh\necho planted\n' > "${dir}/mountpoint"; chmod +x "${dir}/mountpoint"; cp "${dir}/mountpoint" "${dir}/gum"
  mountpoint -q / || true; gum --version || true ) > "${T}/gum" 2>/dev/null || true
assert_contains "unpacked under a random name" "${T}/void-installer-gum." "$(sed -n 1p "${T}/gum")"
assert_eq "only its owner gets in" "drwx------" "$(sed -n 2p "${T}/gum")"
assert_eq "PATH stays as it was" "same PATH" "$(sed -n 3p "${T}/gum")"
assert_eq "…and gum can be called" "gum version " "$(sed -n 4p "${T}/gum")"
assert_eq "gone at the end" "removed" "$(sed -n 5p "${T}/gum")"
assert_eq "a directory made under the freed name is not used" "0" "$(sed '1,5d' "${T}/gum" | grep -c planted || true)"

echo "=== Somebody else's text does not drive the terminal ==="
_ctrl() { printf '%s' "$1" | LC_ALL=C grep -c "$(printf '[\001-\010\013-\037\177]')" || true; }
gum() { printf '%s\n' "${@: -1}"; }
# A disk label as lsblk writes it, a real ESC byte, and CSI encoded in UTF-8
out=$(_gum_style_box "T" "Will be erased:\n\n  x\x1b[2Jy $(printf 'a\\e[2J b\033[2J c\302\2332J') Łódź")
assert_eq "no control characters" "0" "$(_ctrl "${out}")"
assert_eq "no CSI in UTF-8 either" "0" "$(printf '%s' "${out}" | LC_ALL=C grep -c "$(printf '\302\233')" || true)"
# Taken out, its neighbours make a new one: 302 [302 200] 233
assert_eq "nor does one come together from what is left" "0" "$(_gum_style_box "T" $'x\302\302\200\233y' | LC_ALL=C grep -c $'\302[\200-\237]' || true)"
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
assert_contains "…and carries the name inside" "ssid=$(printf '%s' "../../escaped" | od -An -v -tu1 | tr -s ' \n' ';' | sed 's/^;//')" "$(cat "${T}/nm/void-installer.nmconnection")"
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
# A full config loaded as a preset names the partitions of the machine it is from
out=$( unset SWAP_PARTITION ESP_PARTITION; TARGET_DISK=/dev/known; printf "SWAP_PARTITION='/dev/sdb3'\nTARGET_DISK='/dev/sdb'\nTIMEZONE='UTC'\n" > "${T}/full.conf"
    preset_import "${T}/full.conf" 2>/dev/null; echo "${SWAP_PARTITION-unset} ${TARGET_DISK} ${TIMEZONE}" )
assert_eq "partitions from the file are not taken over" "unset /dev/known UTC" "${out}"

echo "=== Summary when an installation is being continued (void#48) ==="
DIALOG_CMD=gum    # its countdown is a dialog_gauge; the other one needs a terminal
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
assert_eq "dual-boot: a system inside the container being formatted is not 'preserved'" "0 1" "$(
    declare -A DETECTED_OSES=([/dev/mapper/theirs]=Debian [/dev/sdb9]=Fedora)
    RESUME_FOUND_PARTITION="" ROOT_PARTITION=/dev/sdb3 ESP_PARTITION=/dev/sdb1 TARGET_DISK=/dev/sdb PARTITION_SCHEME=dual-boot FILESYSTEM=ext4 LUKS_ENABLED=no
    lsblk() { case "${*: -1}" in /dev/mapper/theirs) printf '%s\n' /dev/mapper/theirs /dev/sdb3 /dev/sdb ;; *) printf '%s\n' "${*: -1}" /dev/sdb ;; esac; }
    validate_config() { :; }; dialog_gauge() { cat >/dev/null; }; sleep() { :; }; dialog_inputbox() { echo YES; }
    dialog_msgbox() { [[ "$1" != WARNING ]] || echo "$2" >&3; }
    said=$( { screen_summary >/dev/null 2>&1; } 3>&1 )
    echo "$(grep -c Debian <<< "${said}" || true) $(grep -c Fedora <<< "${said}" || true)" )"
assert_eq "a new installation is confirmed as before" "Installation Summary|WARNING|type: Confirm Installation ext4" "$(_summary "")"

echo "=== Wi-Fi without the wizard (void#56) ==="
# _offer <non-interactive> <works at try number> — how often the screen was shown. On a
# terminal of its own: without one there is nobody to ask.
_offer_here() { eval "$(sed -n '/^offer_network() {/,/^}/p' "${SCRIPT_DIR}/install.sh")"; NON_INTERACTIVE="$1" DRY_RUN="${DRY:-0}"; n=0
                eval "screen_wifi_config() { n=\$(( n + 1 )); [[ \${n} -ge $2 ]]; }"; _wifi_list_interfaces() { echo "${CARD-wlan0}"; }; ensure_dns() { DNS="dns "; return 1; }
                offer_network && echo "${DNS:-}${n}"; }
_offer() { ( export -f _offer_here; export SCRIPT_DIR DRY="${DRY:-0}"; [[ -z "${CARD+x}" ]] || export CARD
             script -qec "bash -c '_offer_here $1 $2 > ${T}/offer'" /dev/null >/dev/null 2>&1 < /dev/null ); cat "${T}/offer"; }
assert_eq "works at once, with a name server first" "dns 1" "$(_offer 0 1)"
assert_eq "a wrong passphrase: once more" "dns 2" "$(_offer 0 2)"
assert_eq "three times at the most, then preflight decides" "dns 3" "$(_offer 0 9)"
assert_eq "no Wi-Fi card: said once, not three times" "dns 1" "$(CARD='' _offer 0 9)"
assert_eq "nobody there: not asked" "0" "$(_offer 1 1)"
assert_eq "nor in a dry run" "0" "$(DRY=1 _offer 0 1)"
assert_eq "nor without a terminal" "0" "$(setsid -w bash -c "$(declare -f _offer_here); SCRIPT_DIR='${SCRIPT_DIR}'; _offer_here 0 1" < /dev/null 2>/dev/null)"
assert_eq "Wi-Fi set up for --resume gets into the system also when the networking phase was done" "install skipped" \
    "$(sed -n '/checkpoint_reached "networking"/,/^    fi/p' "${SCRIPT_DIR}/install.sh" | sed -n 's/.*install_network_manager.*/install/p; s/.*|| _install_staged_wifi_profile$/skipped/p' | paste -sd' ' -)"
# Every way to the phases that does not lead through the wizard
assert_eq "--install and both ways of --resume ask before the phases" "3 3" "$(sed -n '/^main() {/,/^}/p' "${SCRIPT_DIR}/install.sh" | \
    awk '$1 == "offer_network" { o++; last = NR } $1 == "screen_progress" && last == NR - 1 { p++ } END { print o, p }')"

echo "=== The target has to be a disk one can erase ==="
# _problem <type> <ro> <mount point> [scheme]
_problem() {
    ( TYPE="$1" RO="$2"; export PROC_MOUNTS="${T}/mounts"
      # A btrfs with subvolumes: several mounts of one device, `/` among them or not
      printf '%s\n' "/dev/x2 /srv ext4 rw 0 0" "/dev/x2 $3 btrfs rw 0 0" "/dev/y1 / ext4 rw 0 0" > "${PROC_MOUNTS}"
      lsblk() { case "$*" in "-dnro TYPE"*) echo "${TYPE}" ;; "-dnro RO"*) echo "${RO}" ;; "-nrpo NAME"*) printf '%s\n' /dev/x /dev/x1 /dev/x2 ;; esac; }
      disk_problem /dev/x "${4:-auto}" )
}
assert_eq "a disk" "" "$(_problem disk 0 "")"
assert_eq "a partition" "is not a whole disk" "$(_problem part 0 "")"
assert_eq "a write-protected one" "is read-only" "$(_problem disk 1 "")"
assert_eq "the live medium" "holds the running live system" "$(_problem disk 0 /run/initramfs/live)"
assert_eq "the running system" "holds the running live system" "$(_problem disk 0 /)"
ln -sf /dev/null "${T}/by-uuid"
assert_eq "a mount made by another name of the device" "/mnt/a b" "$( export PROC_MOUNTS="${T}/mounts2"
    printf '%s\n' "${T}/by-uuid /mnt/a\\040b ext4 rw 0 0" "/dev/zero /other ext4 rw 0 0" "tmpfs /tmp tmpfs rw 0 0" > "${PROC_MOUNTS}"
    printf '%b' "$(mounts_of $'/dev/null\n/dev/x')" )"
assert_eq "…which dual-boot leaves alone" "" "$(_problem disk 0 / dual-boot)"
assert_eq "/home of another disk is no obstacle" "" "$(_problem disk 0 /home)"
assert_eq "no such device" "cannot be examined" "$(disk_problem /dev/none-such)"

echo "=== The clock ==="
# _clock <what the program does> [the only program there is] — preflight in --non-interactive, where try ends the installation
_clock() {
    local tool="${2:-ntpdate}" bin="${T}/clock-bin"
    rm -rf "${bin}"; mkdir -p "${bin}"; : > "${T}/clock"
    printf '#!/bin/sh\necho "%s:$(printf " [%%s]" "$@")" >> "%s"\n%s\n' "${tool}" "${T}/clock" "$1" > "${bin}/${tool}"; chmod +x "${bin}/${tool}"
    _installer "is_root() { :; }; is_efi() { :; }; ensure_dns() { :; }; has_network() { :; }; ensure_live_tools() { echo TOOLS; }; pgrep() { return 1; }
        command() { [[ \"\$1\" == -v && \" ntpdate sntp chronyc chronyd ntpd \" == *\" \$2 \"* ]] || { builtin command \"\$@\"; return; }; [[ \"\${2/chronyc/chronyd}\" == '${tool}' ]]; }
        chronyc() { return 1; }; PATH='${bin}':\"\${PATH}\"; CLOCK_TIMEOUT=1; preflight_checks" > "${T}/clock-said" 2>&1 || true
    echo "$(cat "${T}/clock") $(grep -oi 'TOOLS\|could not be set\|clock synced\|clock set' "${T}/clock-said" | paste -sd' ' - || true)"
}
assert_eq "set before anything is downloaded, not from port 123, which many networks block" "ntpdate: [-u] [pool.ntp.org] Clock set TOOLS" "$(_clock true)"
assert_eq "it cannot be set: said, but no reason to stop" "ntpdate: [-u] [pool.ntp.org] could not be set TOOLS" "$(_clock false)"
assert_eq "…nor with ntpd" "ntpd: [-gq] could not be set TOOLS" "$(_clock false ntpd)"
assert_eq "chrony waits for its server for ever: not here, and it does not say that the clock is set" \
    "chronyd: [-q] [pool pool.ntp.org iburst] could not be set TOOLS" "$(_clock "exec sleep 5" chronyd)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
