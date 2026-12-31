#!/usr/bin/env bash
# tests/test_resume.sh — finding an interrupted installation and naming its disks
#
# Commands are stubbed (lsblk, mount, findmnt, blkid, cryptsetup), not installer
# functions. The installer used to have a separate branch for tests that skipped
# mounting, so a fault in the mounting itself was invisible to them (void#36).
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log"
export DRY_RUN=0
export NON_INTERACTIVE=0
export CHECKPOINT_DIR="${T}/checkpoints"
export CONFIG_FILE="${T}/void-installer.conf"
export MOUNTPOINT="${T}/mnt"
export TMPDIR="${T}"
: > "${LOG_FILE}"

for _m in constants logging utils resume dialog config hardware disk; do source "${LIB_DIR}/${_m}.sh"; done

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

# --- Stubs ------------------------------------------------------------------

# One line per device: path type fstype uuid parent. The contents of a filesystem
# are in ${T}/dev/<name>/ — its top level, so a btrfs @ is ${T}/dev/<name>/@.
TAB="${T}/devices"
DEV="${T}/dev"
OPENED="${T}/opened"        # containers unlocked so far: "partition name"
_table() {
    cat "${TAB}"
    # An open container shows up as a device of its own
    local part name
    while read -r part name; do
        awk -v p="${part}" -v n="/dev/mapper/${name}" '$1 == p { print n, "crypt", "ext4", "in-" $4, p }' "${TAB}"
    done < "${OPENED}"
}
lsblk() {
    local dev="${*: -1}"
    case "$*" in
        "-lnpo PATH,FSTYPE")   _table | awk '{ print $1, ($3 == "-" ? "" : $3) }' ;;
        "-lnpo PATH,FSTYPE "*) _table | awk -v d="${dev}" '$1 == d || $5 == d { print $1, $3 }' ;;
        "-lnpo PATH,TYPE")     [[ -z "${NO_LIST:-}" ]] || return 1; _table | awk '{ print $1, $2 }' ;;
        "-lnpo PATH,TYPE,FSTYPE "*) _table | awk -v d="${dev}" '$1 == d || $5 == d { print $1, $2, ($3 == "-" ? "" : $3) }' ;;
        "-nrpo TYPE "*)        _table | awk -v d="${dev}" '$1 == d || $5 == d { print $2 }' ;;
        "-nsrpo NAME,TYPE "*)
            while [[ -n "${dev}" && "${dev}" != "-" ]]; do
                _table | awk -v d="${dev}" '$1 == d { print $1, $2; exit }'
                dev=$(_table | awk -v d="${dev}" '$1 == d { print $5; exit }')
            done ;;
        *) echo "unexpected: lsblk $*" >&2; return 1 ;;
    esac
}
blkid() {
    case "$*" in
        "-s UUID -o value "*) _table | awk -v d="${*: -1}" '$1 == d && $4 != "-" { print $4 }' ;;
        "-U "*)               _table | awk -v u="$2" '$4 == u { print $1; exit }' ;;
    esac
}
MOUNTED=""                  # "device=directory root-of-it" lines: what is mounted already
findmnt() {
    [[ -n "${MOUNTED}" && "${*: -1}" == "${MOUNTED%%=*}" ]] || return 1
    if [[ "$*" == *FSROOT* ]]; then echo "${MOUNTED#*=}"; else awk '{ print $1 }' <<< "${MOUNTED#*=}"; fi
}
mount() {
    local opts="$2" dev="$3" src
    [[ "${opts}" == ro || "${opts}" == ro,* ]] || { echo "WRITABLE: $*" >> "${T}/mount.log"; return 1; }
    src="${DEV}/${dev##*/}"
    if [[ "${dev}" == /dev/mapper/* ]]; then src="${DEV}/$(awk -v n="${dev##*/}" '$2 == n { print $1 }' "${OPENED}" | sed 's|.*/||')"; fi
    [[ "${opts}" == *subvol=@* ]] && src+="/@"
    [[ "${opts}" != *subvolid=5* || -d "${DEV}/${dev##*/}" ]] || return 32
    [[ -d "${src}" ]] || return 32
    cp -a "${src}/." "$4/"
}
blockdev() { if [[ "$1" == --getro ]]; then echo 0; fi; }
umount() { [[ "$1" == "${T}"* ]] && find "$1" -mindepth 1 -delete; }
udevadm() { :; }
# Passphrase of every container: the name of its partition
cryptsetup() {
    local part
    case "$1" in
        status) part=$(awk -v n="$2" '$2 == n { print $1 }' "${OPENED}")
                [[ -n "${part}" ]] || return 4
                printf '%s\n' "/dev/mapper/$2 is active." "  type:    LUKS1" "  device:  ${part}" ;;
        luksClose|close) sed -i "/ $2\$/d" "${OPENED}" ;;
    esac
}
# The real one runs cryptsetup in a child shell and checks for a device node
luks_open_for_resume() {
    [[ "${_LUKS_PASSPHRASE}" == "${LUKS_PARTITION##*/}" ]] || return 1
    echo "${LUKS_PARTITION} ${LUKS_NAME}" >> "${OPENED}"
}
luks_close() { cryptsetup luksClose "${1:-${LUKS_NAME}}"; }
# Answers to the passphrase question, one per line; "cancel" is Cancel
dialog_passwordbox() {
    echo "asked" >> "${T}/asked"
    local a; a=$(head -1 "${T}/answers"); sed -i 1d "${T}/answers"
    [[ -n "${a}" && "${a}" != cancel ]] || return 1
    echo "${a}"
}

NAME=void-test-root         # not cryptroot: the machine running this may have one
_reset() {
    rm -rf "${DEV}" "${CHECKPOINT_DIR}" "${CONFIG_FILE}" "${T}/asked"
    : > "${TAB}"; : > "${OPENED}"; : > "${T}/answers"
    MOUNTED="" _LUKS_PASSPHRASE="" LUKS_NAME="${NAME}" DRY_RUN=0; unset ROOT_UUID
}
# _disk <disk> <partition:fstype:uuid>...
_disk() {
    local d="/dev/$1" p; shift
    echo "${d} disk - - -" >> "${TAB}"
    for p in "$@"; do echo "/dev/${p%%:*} part $(cut -d: -f2 <<< "${p}") $(cut -d: -f3 <<< "${p}") ${d}" >> "${TAB}"; done
}
# _install <partition> <root inside: "" or /@> <with config 0/1> [checkpoints]
_install() {
    local root="${DEV}/$1$2" c
    mkdir -p "${root}/etc" "${root}${CHECKPOINT_DIR_SUFFIX}"
    for c in ${4:-preflight disks rootfs_extract}; do touch "${root}${CHECKPOINT_DIR_SUFFIX}/${c}"; done
    if [[ "$3" == 1 ]]; then
        printf "TARGET_DISK='/dev/sda'\nHOSTNAME='from-disk'\n" > "${root}${CONFIG_ON_TARGET}"
        chmod 644 "${root}${CONFIG_ON_TARGET}"
    fi
}
# Code and the partition found
_resume() { local rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?; echo "${rc} ${RESUME_FOUND_PARTITION}"; }
_cps() { command ls "${CHECKPOINT_DIR}" 2>/dev/null | paste -sd, -; }

# ---------------------------------------------------------------------------
echo "=== Scan: ext4, xfs, btrfs ==="
_reset; _disk sda sda1:vfat:E1 sda2:ext4:R1; _install sda2 "" 1
rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
assert_eq "config and checkpoints: code 0" "0 /dev/sda2" "${rc} ${RESUME_FOUND_PARTITION}"
assert_eq "checkpoints are copied" "disks,preflight,rootfs_extract" "$(_cps)"
assert_eq "the config is only for its owner" "rw-------" "$(command ls -l "${CONFIG_FILE}" | cut -c2-10)"
# Installers before void#36 kept what the chroot had finished one level too deep
mkdir -p "${DEV}/sda2${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"; touch "${DEV}/sda2${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/users"
_resume >/dev/null
assert_eq "…also those an older installer left in the wrong place" "disks,preflight,rootfs_extract,users" "$(_cps)"
echo new > "${DEV}/sda2${CHECKPOINT_DIR_SUFFIX}/users"; echo old > "${DEV}/sda2${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/users"
_resume >/dev/null
assert_eq "…which never replace a newer one" "new" "$(cat "${CHECKPOINT_DIR}/users")"
echo "somebody's" > "${T}/elsewhere"; rm -f "${CONFIG_FILE}"; ln -s "${T}/elsewhere" "${CONFIG_FILE}"
_resume >/dev/null
assert_eq "a link waiting under its name is replaced, not followed" "somebody's" "$(cat "${T}/elsewhere")"
config_load "${CONFIG_FILE}" 2>/dev/null
assert_eq "…and it loads" "from-disk" "${HOSTNAME}"

_reset; _disk sdb sdb1:xfs:R1; _install sdb1 "" 0
assert_eq "only checkpoints: code 1" "1 /dev/sdb1" "$(_resume)"
_reset; _disk sda sda1:ext4:R1; mkdir -p "${DEV}/sda1/etc"
assert_eq "nothing: code 2" "2 " "$(_resume)"
_reset; _disk sda sda1:swap:R1; _install sda1 "" 1
assert_eq "unsupported filesystem is skipped" "2 " "$(_resume)"
# A filesystem that cannot be mounted may be the very one that is looked for
_reset; _disk sda sda1:ext4:R1 sda2:btrfs:R2; mkdir -p "${DEV}/sda1/etc"
rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
assert_eq "a partition that cannot be mounted: code 3, not 'nothing found'" "3" "${rc}"
assert_contains "…naming it" "could not be mounted: /dev/sda2." "${RESUME_PROBLEM}"
_reset; _disk sda sda1:ext4:R1 sda2:ext4:R2; _install sda2 "" 1
assert_eq "…and known about when another one is taken" "0 /dev/sda2 /dev/sda1" "$(try_resume_from_disk >/dev/null 2>&1; echo "$? ${RESUME_FOUND_PARTITION} ${RESUME_UNREADABLE:-}")"
_reset; _disk sda sda1:ext4:R1 sda2:ext4:R2; mkdir -p "${DEV}/sda1"; _install sda2 "" 1
assert_eq "goes on when the first partition has nothing" "0 /dev/sda2" "$(_resume)"
# Without its journal xfs can be in the middle of a change: the directory with the
# checkpoints is there and cannot be opened. "Nothing found" would be a lie (void#57).
# _half <answer> [NON_INTERACTIVE] — what is said, the result, and whether it was replayed
_half() {
    (
        _reset; _disk sda sda1:xfs:R1; _install sda1 "" 1; rm -f "${T}/replayed"; : > "${T}/said"; NON_INTERACTIVE="${2:-0}" DRY_RUN=0 ANSWER="$1"
        eval "$(declare -f mount | sed '1s/mount/_mount/')"; mount() { if [[ "$*" == "-o ro /dev/sda1 "* ]]; then touch "${T}/replayed"; fi; _mount "$@"; }
        eval "$(declare -f _is_resumable | sed '1s/_is_resumable/_resumable/')"; _is_resumable() { [[ -e "${T}/replayed" ]] && _resumable "$@"; }
        _is_half_written() { [[ ! -e "${T}/replayed" ]]; }
        dialog_yesno() { echo "ask:$1:${3:-}" >> "${T}/said"; [[ "${ANSWER}" == yes ]]; }
        rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
        echo "$(paste -sd'|' "${T}/said") => ${rc} ${RESUME_FOUND_PARTITION:-none} $([[ -e "${T}/replayed" ]] && echo replayed || echo untouched)$(grep -o 'could not be mounted: /dev/sda1' <<< "${RESUME_PROBLEM}" | sed 's/.*/, named/')"
    )
}
assert_eq "it cannot be read, and the user knows it is ours: replayed, then found" "ask:Not Shut Down Properly:defaultno => 0 /dev/sda1 replayed" "$(_half yes)"
assert_eq "…or that it is another system: left alone, and named" "ask:Not Shut Down Properly:defaultno => 3 none untouched, named" "$(_half no)"
assert_eq "…nobody there to ask: the same" " => 3 none untouched, named" "$(_half yes 1)"
assert_eq "…asked about by the name the user knows, not by the one of the open container" "/dev/sda9 (xfs) was not shut down properly, so not everything on it can be seen." \
    "$(DRY_RUN=0 NON_INTERACTIVE=0; dialog_yesno() { printf '%b\n' "$2" | head -1 >&2; return 1; }; _replay_journal /dev/mapper/x xfs /dev/sda9 2>&1 || true)"
# Seen without its journal the partition is whole, and there is nothing of ours on it. Is that true?
# _dirty <answer> [checkpoints seen as well] — the second partition of the disk is dirty
_dirty() {
    ( _reset; _disk sda sda1:ext4:R1 sda2:ext4:R2; _install sda1 "" 1; mv "${DEV}/sda1" "${T}/in-journal"; mkdir -p "${DEV}/sda1" "${DEV}/sda2"; [[ -z "${SEEN:-}" ]] || mkdir -p "${DEV}/sda1${CHECKPOINT_DIR_SUFFIX}"; [[ -z "${OTHER:-}" ]] || _install sda2 "" 1
      : > "${T}/said"; NON_INTERACTIVE="${2:-0}" DRY_RUN=0 ANSWER="$1"
      journal_knows_more() { [[ "$1" == /dev/sda1 && ! -d "${DEV}/sda1/done" ]]; }
      _replay_journal() { [[ "${NON_INTERACTIVE}" != 1 ]] || return 1; echo "ask:$1" >> "${T}/said"; [[ "${ANSWER}" == yes ]] || return 1; rm -rf "${DEV}/sda1"; mv "${T}/in-journal" "${DEV}/sda1"; mkdir -p "${DEV}/sda1/done"; }
      rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
      echo "$(paste -sd'|' "${T}/said") => ${rc} ${RESUME_FOUND_PARTITION:-none}$(grep -o 'cannot be seen without changing them: /dev/sda1' <<< "${RESUME_PROBLEM}" | sed 's/.*/, named/')"; rm -rf "${T}/in-journal" )
}
assert_eq "nothing seen on a partition that was not shut down properly: asked before that is the answer" "ask:/dev/sda1 => 0 /dev/sda1" "$(_dirty yes)"
assert_eq "…it is of another system: left alone, and named instead of \"nothing found\"" "ask:/dev/sda1 => 3 none, named" "$(_dirty no)"
assert_eq "…nobody to ask: the same" " => 3 none, named" "$(_dirty yes 1)"
assert_eq "…a finished installation of ours is there: no question" " => 2 none" "$(SEEN=1 _dirty yes)"
assert_eq "…ours was found on another partition: no question" " => 0 /dev/sda2" "$(OTHER=1 _dirty yes)"
# A dry run writes nothing at all, and a mount with the journal writes
_dry() { ( _reset; _disk sda sda1:ext4:R1; _install sda1 "" 1; : > "${T}/mounts"; DRY_RUN="$1"
           eval "$(declare -f mount | sed '1s/mount/_mount/')"; mount() { echo "$*" | cut -d' ' -f1-3 >> "${T}/mounts"; _mount "$@"; }
           rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?; echo "${rc} ${RESUME_FOUND_PARTITION:-none} $(grep '^-o ro /dev/sda1' "${T}/mounts" >/dev/null && echo replayed || echo untouched)" ); }
assert_eq "our own interrupted installation is read with its journal" "0 /dev/sda1 replayed" "$(_dry 0)"
assert_eq "…but not in a dry run" "0 /dev/sda1 untouched" "$(_dry 1)"
assert_eq "the disks cannot be listed: that is not \"nothing found\"" "3 The disks could not be listed" "$(_reset; NO_LIST=1; rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?; echo "${rc} ${RESUME_PROBLEM:0:29}")"
_written() { rm -rf "${T}/w"; mkdir -p "${T}/w$1"; eval "${2:-}"; if _is_half_written "${T}/w"; then echo half; else echo whole; fi; chmod -R u+rwx "${T}/w"; }
assert_eq "no such directory is an answer" "whole whole" "$(_written /etc) $(_written /tmp)"
if [[ $(id -u) -ne 0 ]]; then
    assert_eq "one that cannot be opened is none" "half half" "$(_written "${CHECKPOINT_DIR_SUFFIX}" 'chmod 0 "${T}/w${CHECKPOINT_DIR_SUFFIX}"') $(_written /tmp 'chmod 0 "${T}/w/tmp"')"
fi

# Mounting the top level of a btrfs always works, so it used to hide @ (void#36)
_reset; _disk nvme0n1 nvme0n1p2:btrfs:R1; _install nvme0n1p2 /@ 1
assert_eq "btrfs: installation inside @" "0 /dev/nvme0n1p2" "$(_resume)"
_reset; _disk nvme0n1 nvme0n1p2:btrfs:R1; _install nvme0n1p2 "" 1
assert_eq "btrfs without subvolumes" "0 /dev/nvme0n1p2" "$(_resume)"
_reset; _disk sda sda2:btrfs:R1; _install sda2 /@ 1; MOUNTED="/dev/sda2=${DEV}/sda2 /"
assert_eq "btrfs top level already mounted by the live medium" "0 /dev/sda2" "$(_resume)"
_reset; _disk sda sda2:btrfs:R1; _install sda2 /@ 1; mkdir -p "${DEV}/sda2/@home"
MOUNTED="/dev/sda2=${DEV}/sda2/@home /@home"
assert_eq "only @home is mounted: @ is looked for all the same" "0 /dev/sda2" "$(_resume)"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1; mv "${DEV}/sda2" "${DEV}/My disk"
MOUNTED="/dev/sda2=${DEV}/My\\x20disk /"
assert_eq "a space in the mount point" "0 /dev/sda2" "$(_resume)"

echo "=== Scan: what is not an interrupted installation ==="
# /tmp of a finished system is a tmpfs, so its checkpoints stay on the disk for
# good. "Resuming" one would run the phases over somebody's daily system.
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 0 "preflight disks rootfs_extract xbps_preconfig chroot"
_disk sdb sdb2:ext4:R2; _install sdb2 "" 1
assert_eq "a finished Void on the first disk is passed over" "0 /dev/sdb2" "$(_resume)"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 0 "disks finalize"
assert_eq "…also with only the inner end marker" "2 " "$(_resume)"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1 "preflight"
assert_eq "stopped before the disks phase: nothing to resume there" "2 " "$(_resume)"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1; MOUNTED="/dev/sda2=${DEV}/sda2 /"$'\n/ /'
assert_eq "never the system the installer runs from" "2 " "$(_resume)"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1
mv "${DEV}/sda2${CHECKPOINT_DIR_SUFFIX}" "${DEV}/sda2/planted"
ln -s ../planted "${DEV}/sda2${CHECKPOINT_DIR_SUFFIX}"
assert_eq "a link in place of the directory is not followed" "2 " "$(_resume)"

_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1
mv "${DEV}/sda2${CONFIG_ON_TARGET}" "${DEV}/sda2/planted"; ln -s ../planted "${DEV}/sda2${CONFIG_ON_TARGET}"
assert_eq "nor a link in place of the config" "2 " "$(_resume)"
# Files of another user: only root can make them here, so the owner test is stubbed out
_foreign() { ( eval "$(declare -f _is_resumable | sed 's/-O "${conf}"/-n ""/')"; _resume ); }
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1
assert_eq "nor a config that is not root's" "2 " "$(_foreign)"

# --resume run from an installed Linux used to leave its copies in /tmp there, and
# with the same partition number they passed for an installation on THAT disk
_reset; _disk sda sda1:vfat:EHOST sda2:ext4:HOST; _install sda2 "" 1
printf "ROOT_UUID='R2'\n" >> "${DEV}/sda2${CONFIG_ON_TARGET}"
_disk sdb sdb1:vfat:E1 sdb2:ext4:R2; _install sdb2 "" 1; printf "ROOT_UUID='R2'\n" >> "${DEV}/sdb2${CONFIG_ON_TARGET}"
assert_eq "a config that belongs to another filesystem is passed over" "0 /dev/sdb2" "$(_resume)"
# config_save writes '…', but config_load takes "…" as well
_reset; _disk sda sda1:vfat:E1 sda2:ext4:R1; _install sda2 "" 1
printf 'ROOT_PARTITION="/dev/sda2"\nESP_PARTITION="/dev/sda1"\nROOT_UUID="R2"\n' >> "${DEV}/sda2${CONFIG_ON_TARGET}"
assert_eq "…or stopped at later, when it is not in our own spelling" "stop" "$(
    try_resume_from_disk >/dev/null 2>&1 || { echo stop; exit 0; }
    config_load "${CONFIG_FILE}" >/dev/null 2>&1; rebase_on_found_partition >/dev/null 2>&1 && echo "goes on" || echo stop)"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1; printf "TARGET_DI" > "${DEV}/sda2${CONFIG_ON_TARGET}"
assert_eq "half a config (a crash while it was written) is no config" "1 /dev/sda2" "$(_resume)"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1
printf "TARGET_DISK='/dev/sda'\nHOSTNAME='cut of" > "${DEV}/sda2${CONFIG_ON_TARGET}"
assert_eq "…also when it is cut off further on" "1 /dev/sda2 no" "$(_resume) $([[ -e "${CONFIG_FILE}" ]] && echo yes || echo no)"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1; echo "LOCALE=\$(touch ${T}/ran)" >> "${DEV}/sda2${CONFIG_ON_TARGET}"
assert_eq "one line config_load would refuse: damaged as well, not the end of --resume" "1 /dev/sda2 no no" "$(_resume) $([[ -e "${CONFIG_FILE}" ]] && echo yes || echo no) $([[ -e "${T}/ran" ]] && echo ran || echo no)"

# It is read as root before anybody has said that this is the right disk (void#40)
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 1; printf 'LOCALE=$(touch %s)\nKEYMAP="`touch %s`"\n' "${T}/ran" "${T}/ran" >> "${DEV}/sda2${CONFIG_ON_TARGET}"
_resume >/dev/null; config_load "${CONFIG_FILE}" >/dev/null 2>&1 || true
assert_eq "a command in it does not run" "no" "$([[ -e "${T}/ran" ]] && echo yes || echo no)"

echo "=== Two interrupted installations ==="
# Choosing another disk in the wizard of --resume leaves the first one on purpose
_two_found() { _reset; _disk sda sda2:ext4:R1; _install sda2 "" 1; _disk sdb sdb2:ext4:R2; _install sdb2 "" 1; }
_two_found; dialog_menu() { printf '%s\n' "$@" > "${T}/menu"; echo /dev/sdb2; }
assert_eq "asks which, and takes that one" "0 /dev/sdb2" "$(_resume)"
assert_contains "…naming the disk and the host" "/dev/sda: from-disk, last step: " "$(cat "${T}/menu")"
_two_found; dialog_menu() { return 1; }
assert_eq "Cancel: code 3" "3 " "$(_resume)"
# The config changed hands between the scan and the copy
_two_found; dialog_menu() { rm "${DEV}/sdb2${CONFIG_ON_TARGET}"; ln -s /etc/hostname "${DEV}/sdb2${CONFIG_ON_TARGET}"; echo /dev/sdb2; }
assert_eq "what the scan has seen is checked again before it is copied" "3 " "$(_resume)"
_reset; _disk sda sda2:crypto_LUKS:L1; _install sda2 "" 1; echo sda2 > "${T}/answers"
( _copy_resume_data() { return 1; }; _resume ) > "${T}/out"
assert_eq "data that cannot be read: the container opened for the scan is closed" "3  0" "$(cat "${T}/out") $(wc -l < "${OPENED}")"
_two_found; dialog_menu() { echo "asked" > "${T}/menu"; echo /dev/sdb2; }; rm -f "${T}/menu"
assert_eq "unattended: code 3 instead of a guess" "3  " "$(NON_INTERACTIVE=1 _resume) $(cat "${T}/menu" 2>/dev/null || true)"
unset -f dialog_menu

echo "=== Scan changes nothing ==="
assert_eq "no writable mount" "no" "$([[ -e "${T}/mount.log" ]] && echo yes || echo no)"
assert_eq "no directory left behind" "" "$(find "${T}" -maxdepth 1 -name 'void-resume.*')"
_reset; _disk sda sda2:ext4:R1; _install sda2 "" 0
mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/finalize"
_resume >/dev/null
assert_eq "old checkpoints from /tmp do not mix with those from the disk" "disks,preflight,rootfs_extract" "$(_cps)"

echo "=== Encrypted installation after a reboot ==="
_reset; _disk sda sda2:crypto_LUKS:L1; _install sda2 "" 1; echo sda2 > "${T}/answers"
assert_eq "unlocked and found" "0 /dev/mapper/${NAME}" "$(_resume)"
_reset; _disk sda sda2:crypto_LUKS:L1; _install sda2 "" 1; printf '%s\n' wrong bad sda2 > "${T}/answers"
assert_eq "third try is good" "0 /dev/mapper/${NAME}" "$(_resume)"
_reset; _disk sda sda2:crypto_LUKS:L1; _install sda2 "" 1; printf '%s\n' a b c > "${T}/answers"
rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
assert_eq "wrong passphrase: code 3, not 'nothing found'" "3" "${rc}"
assert_contains "…naming the partition" "not unlocked: /dev/sda2" "${RESUME_PROBLEM}"
assert_eq "…after three questions" "3" "$(grep -c asked "${T}/asked")"
_reset; _disk sda sda2:crypto_LUKS:L1; _install sda2 "" 1; echo cancel > "${T}/answers"
assert_eq "Cancel: code 3 as well" "3 " "$(_resume)"
_reset; _disk sda sda2:crypto_LUKS:L1; mkdir -p "${DEV}/sda2/etc"; _disk sdb sdb2:crypto_LUKS:L2; _install sdb2 "" 1
printf '%s\n' sda2 sdb2 > "${T}/answers"
assert_eq "two encrypted disks: the first one has nothing, the second is taken" "0 /dev/mapper/${NAME}" "$(_resume)"
assert_eq "…and the first container is closed again" "/dev/sdb2 ${NAME}" "$(cat "${OPENED}")"
_reset; _disk sda sda2:crypto_LUKS:L1; mkdir -p "${DEV}/sda2/etc"; echo sda2 > "${T}/answers"
assert_eq "unlocked, but empty: really nothing" "2 " "$(_resume)"
_reset; _disk sda sda2:crypto_LUKS:L1; echo sda2 > "${T}/answers"
rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
assert_eq "unlocked, but what is inside cannot be mounted: the partition is named, not the closed container" "3 1" \
    "${rc} $(grep -c 'could not be mounted: /dev/sda2[.]' <<< "${RESUME_PROBLEM}")"

echo "=== An encrypted disk next to an installation that is not encrypted ==="
# The visible one used to be taken without a word. It can be an old attempt, and the
# one the user means is behind a passphrase nobody has asked for.
_both() { _reset; rm -f "${T}/menu"; _disk sda sda2:crypto_LUKS:L1; _install sda2 "" 1; _disk sdb sdb2:ext4:R1; _install sdb2 "" 1; }
_both; dialog_menu() { printf '%s\n' "$@" > "${T}/menu"; echo "$2"; }
assert_eq "the visible one comes first and needs no passphrase" "0 /dev/sdb2 no" \
    "$(_resume) $([[ -e "${T}/asked" ]] && echo yes || echo no)"
assert_contains "…and the menu says what else there is" "look into the encrypted /dev/sda2" "$(cat "${T}/menu" 2>/dev/null)"
_both; dialog_menu() { echo encrypted; }; echo sda2 > "${T}/answers"
assert_eq "the encrypted one can be chosen" "0 /dev/mapper/${NAME}" "$(_resume)"
_both; echo cancel > "${T}/answers"
rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
assert_eq "…and when it stays locked, the other one is not taken instead" "3 " "${rc} ${RESUME_FOUND_PARTITION}"
assert_eq "…nor is it said that there is none" "0" "$(grep -c 'No interrupted installation on the unencrypted' <<< "${RESUME_PROBLEM}" || true)"
_both; rm -rf "${DEV:?}/sda2"; mkdir -p "${DEV}/sda2/etc"; echo sda2 > "${T}/answers"
rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
assert_eq "nothing inside: code 3 with a reason, and it is closed again" "3 1 0" \
    "${rc} $(grep -c 'inside /dev/sda2' <<< "${RESUME_PROBLEM}") $(wc -l < "${OPENED}")"
_both; dialog_menu() { echo asked > "${T}/menu"; }
assert_eq "unattended: the visible one, without a question" "0 /dev/sdb2 no" "$(NON_INTERACTIVE=1 _resume) $([[ -e "${T}/menu" ]] && echo yes || echo no)"
_both; assert_eq "a dry run opens nothing, so it does not offer to" "0 /dev/sdb2 no" "$(DRY_RUN=1 _resume) $([[ -e "${T}/menu" ]] && echo yes || echo no)"
unset -f dialog_menu

# ---------------------------------------------------------------------------
# A right passphrase cannot work while the name belongs to another disk
_reset; _disk sda sda2:crypto_LUKS:L1; _install sda2 "" 1; echo sda2 > "${T}/answers"
if [[ -e /dev/mapper/control ]]; then
    LUKS_NAME=control; rc=0; try_resume_from_disk >/dev/null 2>&1 || rc=$?
    assert_eq "the name is taken: code 3 without asking for a passphrase" "3 no" "${rc} $([[ -e "${T}/asked" ]] && echo yes || echo no)"
    assert_contains "…with the reason and the way out" "LUKS_NAME=" "${RESUME_PROBLEM}"
fi
_reset; _disk sda sda2:crypto_LUKS:L1; _install sda2 "" 1; echo sda2 > "${T}/answers"
rc=0; DRY_RUN=1 try_resume_from_disk >/dev/null 2>&1 || rc=$?
assert_eq "a dry run opens nothing" "3 0" "${rc} $(wc -l < "${OPENED}")"

echo "=== Device names after a reboot (void#44) ==="
# The config was written when the disk was /dev/sda. _rebase <devices function>
# <found> [VAR=value...] prints the result and the names used from now on.
_rebase() {
    (
        _reset; "$1"
        RESUME_FOUND_PARTITION="$2"; shift 2
        TARGET_DISK=/dev/sda ESP_PARTITION=/dev/sda1 SWAP_PARTITION="" ROOT_PARTITION=/dev/sda2
        LUKS_PARTITION="" LUKS_ENABLED=no SWAP_TYPE=zram ESP_UUID="" SWAP_UUID="" RESUME_FSTAB=""
        SHRINK_PARTITION=/dev/sda9
        for _v in "$@"; do printf -v "${_v%%=*}" '%s' "${_v#*=}"; done
        if rebase_on_found_partition 2>"${T}/err"; then
            echo "ok ${TARGET_DISK} esp=${ESP_PARTITION} root=${ROOT_PARTITION} luks=${LUKS_PARTITION} swap=${SWAP_PARTITION}${SHRINK_PARTITION:+ shrink}"
        else
            echo "stop"
        fi
    )
}
_same()    { _disk sda sda1:vfat:E1 sda2:ext4:R1; }
_moved()   { _disk sda sda1:vfat:XX sda2:ext4:XY; _disk sdb sdb1:vfat:E1 sdb2:ext4:R1; }
_nvme()    { _disk nvme1n1 nvme1n1p1:vfat:E1 nvme1n1p2:ext4:R1; }
_crypt()   { _disk sda sda1:vfat:XX; _disk sdc sdc1:vfat:E1 sdc2:crypto_LUKS:L1; echo "/dev/sdc2 ${NAME}" > "${OPENED}"; }
_swapped() { _disk sda sda1:vfat:XX; _disk sdb sdb1:vfat:E1 sdb2:ext4:R1 sdb3:swap:S1; }

assert_eq "nothing moved" "ok /dev/sda esp=/dev/sda1 root=/dev/sda2 luks= swap=" "$(_rebase _same /dev/sda2)"
assert_eq "the disk is sdb now: every name follows the partition that was found" \
    "ok /dev/sdb esp=/dev/sdb1 root=/dev/sdb2 luks= swap=" "$(_rebase _moved /dev/sdb2)"
assert_eq "NVMe" "ok /dev/nvme1n1 esp=/dev/nvme1n1p1 root=/dev/nvme1n1p2 luks= swap=" \
    "$(_rebase _nvme /dev/nvme1n1p2 TARGET_DISK=/dev/nvme0n1 ESP_PARTITION=/dev/nvme0n1p1 ROOT_PARTITION=/dev/nvme0n1p2)"
assert_eq "encrypted root: the disk is taken from under the mapping" \
    "ok /dev/sdc esp=/dev/sdc1 root=/dev/mapper/${NAME} luks=/dev/sdc2 swap=" \
    "$(_rebase _crypt /dev/mapper/${NAME} ROOT_PARTITION=/dev/mapper/${NAME} LUKS_PARTITION=/dev/sda2 LUKS_ENABLED=yes)"
assert_eq "swap partition moves along" "ok /dev/sdb esp=/dev/sdb1 root=/dev/sdb2 luks= swap=/dev/sdb3" \
    "$(_rebase _swapped /dev/sdb2 SWAP_TYPE=partition SWAP_PARTITION=/dev/sda3)"

assert_eq "another partition number: the config does not fit" "stop" "$(_rebase _moved /dev/sdb1)"
assert_contains "…and it says so" "the installation is on '/dev/sdb1'" "$(cat "${T}/err")"
assert_eq "no root in the config" "stop" "$(_rebase _same /dev/sda2 ROOT_PARTITION=)"
assert_eq "config says encrypted, the partition is not" "stop" \
    "$(_rebase _same /dev/sda2 LUKS_ENABLED=yes LUKS_PARTITION=/dev/sda2 ROOT_PARTITION=/dev/mapper/${NAME})"
_shut() { _crypt; : > "${OPENED}"; }
assert_eq "the container is closed: a reason, not a silent exit" "stop" \
    "$(_rebase _shut /dev/mapper/${NAME} ROOT_PARTITION=/dev/mapper/${NAME} LUKS_PARTITION=/dev/sda2 LUKS_ENABLED=yes)"
_lvm() { _disk sda sda1:vfat:E1; echo "/dev/mapper/vg-root lvm ext4 R1 /dev/sda" >> "${TAB}"; }
assert_eq "manual scheme on LVM: the name does not depend on the disk order" \
    "ok /dev/sda esp=/dev/sda1 root=/dev/mapper/vg-root luks= swap=" \
    "$(_rebase _lvm /dev/mapper/vg-root ROOT_PARTITION=/dev/mapper/vg-root ESP_UUID=E1)"

# Same device under another name. ROOT_UUID says whose config it is, so neither
# the name nor the number matters.
_md() { _disk sda sda1:vfat:E1; echo "/dev/md127 raid1 ext4 R1 /dev/sda" >> "${TAB}"; }
assert_eq "an array renumbered at assembly, recognised by its UUID" \
    "ok /dev/sda esp=/dev/sda1 root=/dev/md127 luks= swap=" \
    "$(_rebase _md /dev/md127 ROOT_PARTITION=/dev/md0 ESP_UUID=E1 ROOT_UUID=R1)"
_own() { _crypt; }
assert_eq "own container of the manual scheme, opened by hand under another name" \
    "ok /dev/sdc esp=/dev/sdc1 root=/dev/mapper/${NAME} luks= swap=" \
    "$(_rebase _own "/dev/mapper/${NAME}" ROOT_PARTITION=/dev/mapper/myroot ESP_UUID=E1 ROOT_UUID=in-L1)"
ln -sf /dev/null "${T}/by-label"
assert_eq "a link in the config is the device it leads to" "ok" \
    "$(_same_slot "${T}/by-label" /dev/null && echo ok || echo stop)"
assert_eq "the right number does not excuse a UUID that is not this one" "stop" "$(_rebase _moved /dev/sdb2 ROOT_UUID=R9)"
assert_eq "a UUID that is not this one does not excuse a wrong number" "stop" "$(_rebase _moved /dev/sdb1 ROOT_UUID=R1)"

echo "=== Dual-boot: the ESP is on another disk ==="
# Was: ESP on sda, root on sdb. Now a USB stick took sda and both have moved.
_two()   { _disk sda sda1:vfat:USB; _disk sdb sdb1:vfat:E1 sdb2:ntfs:W1; _disk sdc sdc5:ext4:R1; }
_clone() { _two; _disk sdd sdd1:vfat:E1; }
_gone()  { _disk sda sda1:vfat:USB; _disk sdc sdc5:ext4:R1; }
_dual=(TARGET_DISK=/dev/sdb ROOT_PARTITION=/dev/sdb5 ESP_PARTITION=/dev/sda1)
_ok="ok /dev/sdc esp=/dev/sdb1 root=/dev/sdc5 luks= swap="
assert_eq "UUID from fstab finds it" "${_ok}" \
    "$(_rebase _two /dev/sdc5 "${_dual[@]}" RESUME_FSTAB=$'# x\nUUID=R1 / ext4 noatime 0 1\nUUID=E1   /boot/efi     vfat noatime 0 2')"
assert_eq "UUID from the config does, before fstab is written" "${_ok}" "$(_rebase _two /dev/sdc5 "${_dual[@]}" ESP_UUID=E1)"
assert_eq "no UUID anywhere: stop, although /dev/sda1 exists and is an ESP" "stop" "$(_rebase _two /dev/sdc5 "${_dual[@]}")"
assert_contains "…with a reason" "was on another disk" "$(cat "${T}/err")"
assert_eq "even when the root kept its name" "stop" \
    "$(_rebase _two /dev/sdc5 TARGET_DISK=/dev/sdc ROOT_PARTITION=/dev/sdc5 ESP_PARTITION=/dev/sda1)"
assert_eq "config and fstab name different ESPs: stop" "stop" \
    "$(_rebase _two /dev/sdc5 "${_dual[@]}" ESP_UUID=E9 RESUME_FSTAB='UUID=E1 /boot/efi vfat x 0 2')"
assert_eq "that disk is not connected: stop" "stop" "$(_rebase _gone /dev/sdc5 "${_dual[@]}" ESP_UUID=E1)"
assert_eq "two partitions with that UUID (a cloned disk): stop" "stop" "$(_rebase _clone /dev/sdc5 "${_dual[@]}" ESP_UUID=E1)"
assert_eq "same disk, but another ESP under that number: stop" "stop" "$(_rebase _moved /dev/sdb2 ESP_UUID=E9)"
assert_eq "swap on another disk without a UUID: stop, the swap phase could format it" "stop" \
    "$(_rebase _two /dev/sdc5 "${_dual[@]}" ESP_UUID=E1 SWAP_TYPE=partition SWAP_PARTITION=/dev/sda2)"

echo "=== Wizard opened by --resume (void#48) ==="
# _abandon <what is mounted> — resume_abandon with the real release_mountpoint
_abandon() {
    (
        _reset; _crypt; mkdir -p "${CHECKPOINT_DIR}"; touch "${CHECKPOINT_DIR}/disks"
        RESUME_FOUND_PARTITION="/dev/mapper/${NAME}" TARGET_DISK=/dev/sda MODE=resume
        _PLAIN_CHECKPOINT_DIR="${T}/plain" _PLAIN_CONFIG_FILE="${T}/plain.conf"; mkdir -p "${T}/plain"; touch "${T}/plain/stale"
        unmount_filesystems() { echo unmount >> "${T}/trace"; }
        mountpoint() { ! grep -q unmount "${T}/trace"; }
        : > "${T}/trace"
        resume_abandon >/dev/null 2>&1
        echo "$(cat "${T}/trace") mode=${MODE} found=${RESUME_FOUND_PARTITION} open=$(wc -l < "${OPENED}") checkpoints=$(_cps) config=${CONFIG_FILE##*/}"
    )
}
assert_eq "another disk: old root unmounted, container closed, a new installation in the usual places" \
    "unmount mode=full found= open=0 checkpoints= config=plain.conf" "$(_abandon)"
_keeps() { ( RESUME_FOUND_PARTITION="$1" ROOT_PARTITION="$2"; resuming_in_wizard && echo resumes || echo new ); }
assert_eq "found partition kept" "resumes" "$(_keeps /dev/sda2 /dev/sda2)"
assert_eq "another root chosen" "new" "$(_keeps /dev/sda2 "")"
assert_eq "nothing was found" "new" "$(_keeps "" "")"
# _layout <found partition> <its filesystem> [VAR=value known from the installation...]
# The screens have said: btrfs with subvolumes, snapshots, encryption with TRIM.
_layout() {
    (
        _reset; _crypt; mkdir -p "${DEV}/sdb2/@" "${DEV}/sdb2/@home" "${DEV}/sdb3/usr"
        RESUME_FOUND_PARTITION="$1" RESUME_FOUND_FSTYPE="$2"; shift 2
        unset BTRFS_SUBVOLUMES LUKS_ALLOW_DISCARDS ENABLE_SNAPPER; for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
        resume_remember
        FILESYSTEM=btrfs BTRFS_SUBVOLUMES="${ANSWER-${BTRFS_DEFAULT_SUBVOLUMES}}" ENABLE_SNAPPER=yes LUKS_ENABLED=yes LUKS_PARTITION="" LUKS_ALLOW_DISCARDS=yes
        resume_keep_layout
        echo "${FILESYSTEM} [${BTRFS_SUBVOLUMES-none}] snapper=${ENABLE_SNAPPER} luks=${LUKS_ENABLED}:${LUKS_PARTITION} trim=${LUKS_ALLOW_DISCARDS}"
    )
}
assert_eq "plain xfs: everything that does not apply is off" "xfs [none] snapper=no luks=no: trim=no" "$(_layout /dev/sdb1 xfs)"
assert_eq "encrypted: the partition comes from the mapping" "xfs [none] snapper=no luks=yes:/dev/sdc2 trim=yes" "$(_layout "/dev/mapper/${NAME}" xfs)"
# Mounted without @home, the user's files would go into @ and vanish at boot
assert_eq "btrfs, layout lost: the subvolumes that are there" "btrfs [@:/:@home:/home] snapper=no luks=no: trim=no" "$(_layout /dev/sdb2 btrfs)"
assert_eq "…also when the screen said 'no subvolumes'" "btrfs [@:/:@home:/home] snapper=no luks=no: trim=no" "$(ANSWER="" _layout /dev/sdb2 btrfs)"
rc=0; ( mount() { return 32; }; _layout /dev/sdb2 btrfs ) > "${T}/out" 2>/dev/null || rc=$?
assert_eq "btrfs that cannot be read: stop, not 'no subvolumes'" "1 " "${rc} $(cat "${T}/out")"
assert_eq "TRIM and snapshots decided in the first run stay" "btrfs [@:/:@snapshots:/.snapshots] snapper=no luks=yes:/dev/sdc2 trim=no" \
    "$(_layout "/dev/mapper/${NAME}" btrfs "BTRFS_SUBVOLUMES=@:/:@snapshots:/.snapshots" LUKS_ALLOW_DISCARDS=no ENABLE_SNAPPER=no)"
assert_eq "btrfs without subvolumes: none are created next to it" "btrfs [] snapper=no luks=no: trim=no" "$(_layout /dev/sdb3 btrfs)"
assert_eq "layout known from fstab: kept" "btrfs [@:/:@snapshots:/.snapshots] snapper=yes luks=no: trim=no" \
    "$(_layout /dev/sdb2 btrfs "BTRFS_SUBVOLUMES=@:/:@snapshots:/.snapshots")"

# A subvolume is told by its inode number; here by a file in it
_is_btrfs_subvolume() { [[ -e "$1/.subvolume" ]]; }
# _own <answer of the filesystem screen> <answers to "where is it mounted?"...> — on the
# disk: @, @home, the user's own @opt and a plain directory. "cancel" is Cancel.
_own() {
    (
        _reset; _moved; mkdir -p "${DEV}/sdb2/@" "${DEV}/sdb2/@home" "${DEV}/sdb2/${OWN:-@opt}" "${DEV}/sdb2/plain"; touch "${DEV}/sdb2/${OWN:-@opt}/.subvolume"
        RESUME_FOUND_PARTITION=/dev/sdb2 RESUME_FOUND_FSTYPE=btrfs; unset BTRFS_SUBVOLUMES; resume_remember; BTRFS_SUBVOLUMES="$1"; shift
        : > "${T}/said"; printf '%s\n' "$@" > "${T}/answers"
        # Like the real one it draws on stdout
        dialog_msgbox() { if [[ -n "${WINDOW:-}" ]]; then echo "box:$1" >> "${T}/said"; echo "+--- $1 ---+"; fi; }
        dialog_inputbox() { echo "$1" >> "${T}/said"; local a; a=$(head -1 "${T}/answers"); sed -i 1d "${T}/answers"; [[ "${a}" != cancel ]] || return 1; echo "${a}"; }
        rc=0; resume_keep_layout >/dev/null 2>&1 || rc=$?; echo "${rc} ${BTRFS_SUBVOLUMES}"
    )
}
assert_eq "a subvolume of the user's own is not dropped in silence: where is it mounted?" "0 @:/:@home:/home:@opt:/opt" "$(_own "@:/:@home:/home" /opt)"
assert_eq "…it is named, a plain directory is not" "Subvolume @opt" "$(cat "${T}/said")"
assert_eq "…also with a hidden name, or one with a space" "Subvolume .x Subvolume my data" \
    "$(OWN=.x _own "" "" >/dev/null; cat "${T}/said" | paste -sd' ') $(OWN="my data" _own "" "" >/dev/null; cat "${T}/said")"
assert_eq "it can belong to another system: no answer leaves it alone" "0 @:/:@home:/home" "$(_own "@:/:@home:/home" "")"
assert_eq "not a path, or a place that is taken: asked again" "0 @:/:@home:/home:@opt:/srv 3" "$(_own "" "opt" "/home" "/srv") $(grep -c . "${T}/said")"
assert_eq "written another way it is still the same place: asked again" "0 @:/:@home:/home:@opt:/srv 3" "$(_own "" "/home/" "//home" "/srv/") $(grep -c . "${T}/said")"
assert_eq "out of the new system, or where the boot loader and the kernel have theirs: asked again" "0 @:/:@home:/home:@opt:/srv 7" "$(_own "" "/../srv" "/a/../../b" "/boot" "/boot/efi" "/efi/" "/dev" "/srv") $(grep -c . "${T}/said")"
# The answer came back through stdout, and so did the window that refused the one before
assert_eq "what the window says is not a part of the answer" "0 @:/:@home:/home:@opt:/srv" "$(WINDOW=1 _own "" "opt" "/srv")"
assert_eq "a name the layout cannot hold is not asked about, and said" "0 @:/:@home:/home box:Subvolume Left Alone" "$(OWN="a:b" WINDOW=1 _own "" "/srv") $(grep box "${T}/said")"
assert_eq "Cancel goes back, and what is known stays" "1 @:/:@home:/home" "$(_own "@:/:@home:/home" cancel)"
assert_eq "named on the screen, it is mounted where the user wants it" "0 @:/:@home:/home:@opt:/opt" "$(_own "@:/:@opt:/opt")"
assert_eq "a mount point typed in wins over the default one" "0 @:/:@home:/data:@opt:/opt" "$(_own "@:/:@home:/data:@opt:/opt")"
assert_eq "one without a mount point does not shift the others" "0 @:/:@home:/home:@opt:/opt" "$(_own "@:/:@opt")"
# Mounted the other way round, /home would cover it
assert_eq "what is inside another one is mounted after it" "0 @:/:@home:/home:@opt:/home/opt" "$(_own "@:/:@opt:/home/opt")"
assert_eq "back means back: the summary is not shown" "1 " \
    "$( source "${SCRIPT_DIR}/tui/summary.sh"; resuming_in_wizard() { return 0; }; resume_keep_layout() { return 1; }; validate_config() { echo shown >&2; }
        rc=0; out=$(screen_summary 2>&1) || rc=$?; echo "${rc} ${out}" )"

# _swap <partitions of the disk...> — "swap partition" chosen in the wizard
_swap() {
    (
        _reset; _disk sda "$@"; RESUME_FOUND_PARTITION=/dev/sda2 RESUME_FOUND_FSTYPE=ext4 SWAP_TYPE=partition SWAP_PARTITION="" SWAP_SIZE_MIB=4096; unset BTRFS_SUBVOLUMES
        PARTITION_SCHEME="${SCHEME:-auto}"; dialog_msgbox() { :; }; dialog_yesno() { [[ "${3:-}" == defaultno && "${SHARE:-}" == yes ]]; }
        resume_keep_layout >/dev/null 2>&1; echo "${SWAP_TYPE}:${SWAP_PARTITION}${SWAP_SIZE_MIB:+ ${SWAP_SIZE_MIB}}"
    )
}
assert_eq "swap partition: the one that is there" "partition:/dev/sda3 4096" "$(_swap sda2:ext4:R1 sda3:swap:S1)"
assert_eq "another partition on the disk that is not ours: asked, whatever the scheme is called" "none:" "$(_swap sda1:crypto_LUKS:L1 sda2:ext4:R1 sda3:swap:S1)"
assert_eq "none there: no swap, and not a promise of one" "none:" "$(_swap sda2:ext4:R1)"
assert_eq "two: nobody can tell which" "none:" "$(_swap sda2:ext4:R1 sda3:swap:S1 sda4:swap:S2)"
assert_eq "next to another system it can be theirs: not without asking" "none:" "$(SCHEME=dual-boot _swap sda2:ext4:R1 sda3:swap:S1)"
assert_eq "…and used when the user says so" "partition:/dev/sda3 4096" "$(SCHEME=dual-boot SHARE=yes _swap sda2:ext4:R1 sda3:swap:S1)"
assert_eq "Esc is no answer: back to the screen before, nothing decided" "1 partition: 4096" "$( _reset; _disk sda sda2:ext4:R1 sda3:swap:S1 sda4:ntfs:W1; RESUME_FOUND_PARTITION=/dev/sda2 RESUME_FOUND_FSTYPE=ext4 SWAP_TYPE=partition SWAP_PARTITION="" SWAP_SIZE_MIB=4096 PARTITION_SCHEME=auto
    dialog_yesno() { return 128; }; rc=0; resume_keep_layout >/dev/null 2>&1 || rc=$?; echo "${rc} ${SWAP_TYPE}:${SWAP_PARTITION} ${SWAP_SIZE_MIB}" )"
# The installer knows no ext3, and the driver of ext4 mounts it
_reset; _disk sda sda2:ext3:R1; _install sda2 "" 0
assert_eq "ext3 goes under a name validate_config accepts" "ext4" "$(try_resume_from_disk >/dev/null 2>&1 || true; echo "${RESUME_FOUND_FSTYPE}")"

echo "=== Encrypted, interrupted between fstab and crypttab ==="
_inferred() {
    (
        _reset; _crypt; mkdir -p "${DEV}/sdc2/etc" "${DEV}/sdc2/tmp"
        printf 'UUID=in-L1 / ext4 x 0 1\nUUID=E1 /boot/efi vfat x 0 2\n' > "${DEV}/sdc2/etc/fstab"
        unset LUKS_ENABLED LUKS_PARTITION PARTITION_SCHEME ESP_PARTITION
        infer_config_from_partition "/dev/mapper/${NAME}" ext4 >/dev/null 2>&1
        echo "$? luks=${LUKS_ENABLED:-} on ${LUKS_PARTITION:-} disk=${TARGET_DISK} ${PARTITION_SCHEME}"
    )
}
assert_eq "still encrypted, and still one disk" "0 luks=yes on /dev/sdc2 disk=/dev/sdc auto" "$(_inferred)"

echo "=== One device or two ==="
assert_eq "two paths that lead nowhere are not one device" "no" "$(same_device /no/such/a /no/other/b && echo yes || echo no)"
assert_eq "…nor is a source that is not a path (NFS, ZFS)" "no" "$(same_device "server:/export" /no/such/a && echo yes || echo no)"
assert_eq "one device under two names" "yes" "$(ln -sfn /dev/null "${T}/link"; same_device "${T}/link" /dev/null && echo yes || echo no)"

echo "=== Partition names ==="
for p in "/dev/sda2 /dev/sda" "/dev/sdp1 /dev/sdp" "/dev/nvme0n1p3 /dev/nvme0n1" "/dev/nvme0n1 /dev/nvme0n1" \
         "/dev/mmcblk0p1 /dev/mmcblk0" "/dev/mmcblk0 /dev/mmcblk0" "/dev/loop0p2 /dev/loop0" "/dev/nbd1p2 /dev/nbd1" \
         "/dev/pmem0p1 /dev/pmem0" "/dev/vda1 /dev/vda" "/dev/md127p1 /dev/md127" "/dev/mapper/${NAME} /dev/mapper/${NAME}"; do
    assert_eq "${p% *}" "${p#* }" "$(_partition_to_disk "${p% *}")"
done
assert_eq "path: sda" "/dev/sda3" "$(_partition_path /dev/sda 3)"
assert_eq "path: nvme" "/dev/nvme0n1p3" "$(_partition_path /dev/nvme0n1 3)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
