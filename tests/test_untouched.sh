#!/usr/bin/env bash
# tests/test_untouched.sh — looking at somebody else's partitions writes nothing (void#56)
#
# "mount -o ro" replays the journal, so it writes. The commands are stubbed: mount notes
# whether the device was protected and which options it got. What the kernel makes of
# them is tried on real filesystems in a machine: tests/e2e/guest.sh look.
set -Eeuo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _VOID_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/log" CHECKPOINT_DIR="${T}/cp" CONFIG_FILE="${T}/conf" MOUNTPOINT="${T}/mnt" TMPDIR="${T}"
export DRY_RUN=0 NON_INTERACTIVE=1
: > "${LOG_FILE}"
for _m in constants logging utils resume dialog config hardware disk bootloader; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

# --- Stubs: one device, its contents in ${T}/plain (seen without the journal) and
# ${T}/journal (seen after it has been replayed) ------------------------------
LOCKED=0 IN_USE="" BLOCKDEV_FAILS="" MOUNT_FAILS=""
blockdev() {
    [[ -z "${BLOCKDEV_FAILS}" ]] || return 1
    case "$1" in --getro) echo "${LOCKED}" ;; --setro) echo 1 > "${T}/locked" ;; --setrw) echo 0 > "${T}/locked" ;; esac
}
findmnt() { if [[ "$*" == *"-S "* && -n "${IN_USE}" ]]; then echo "${IN_USE}"; else return 1; fi; }
mount() {
    local where="${*: -1}" how=replayed
    if [[ "$(cat "${T}/locked")" == 1 || "${LOCKED}" == 1 ]]; then how=protected; fi
    echo "${how} ${*:1:$#-1}" >> "${T}/mounts"
    if [[ -n "${MOUNT_FAILS}" ]]; then return 32; fi
    if [[ "${how}" == protected ]]; then cp -a "${T}/plain/." "${where}/"; else cp -a "${T}/journal/." "${where}/"; fi
}
umount() { local d="${*: -1}"; if [[ "${d}" == "${T}"* || "${d}" == /tmp/os-detect-* || "${d}" == /tmp/esp-check-* ]]; then find "${d}" -mindepth 1 -delete; fi; }
_fresh() {
    rm -rf "${T}/plain" "${T}/journal" "${T}/mounts"; mkdir -p "${T}/plain" "${T}/journal"; : > "${T}/mounts"
    echo 0 > "${T}/locked"; LOCKED=0 IN_USE="" BLOCKDEV_FAILS="" MOUNT_FAILS=""
}
_mounts() { paste -sd'|' - < "${T}/mounts"; }
_look() { local rc=0; mkdir -p "${T}/look"; mount_untouched "$@" || rc=$?; umount "${T}/look"; return "${rc}"; }

echo "=== mount_untouched: the journal stays as it is, the device cannot be written to ==="
for _case in "ext4 noload" "ext3 noload" "xfs norecovery" "btrfs rescue=nologreplay"; do
    _fresh; _look /dev/x1 "${_case% *}" "${T}/look"
    assert_eq "${_case% *}" "protected -o ro,${_case#* } /dev/x1" "$(_mounts)"
    assert_eq "…and the device is given back" 0 "$(cat "${T}/locked")"
done
_fresh; _look /dev/x1 btrfs "${T}/look" subvol=@
assert_eq "a subvolume" "protected -o ro,rescue=nologreplay,subvol=@ /dev/x1" "$(_mounts)"
_fresh; _look /dev/x1 ntfs "${T}/look"
assert_eq "a filesystem without such an option is at least protected" "protected -o ro /dev/x1" "$(_mounts)"
_fresh; MOUNT_FAILS=1; rc=0; _look /dev/x1 ext4 "${T}/look" || rc=$?
assert_eq "a mount that fails says so" 32 "${rc}"
assert_eq "…and gives the device back, too" 0 "$(cat "${T}/locked")"
_fresh; BLOCKDEV_FAILS=1; rc=0; _look /dev/x1 ext4 "${T}/look" || rc=$?
assert_eq "no protection, no mount" "1 " "${rc} $(_mounts)"
_fresh; LOCKED=1; echo untouched > "${T}/locked"; _look /dev/x1 ext4 "${T}/look"
assert_eq "a device that was read-only before stays so" untouched "$(cat "${T}/locked")"
_fresh; IN_USE=/home; _look /dev/x1 btrfs "${T}/look" subvol=@
assert_eq "in use by the live system: its writes are not stopped" "replayed -o ro,subvol=@ /dev/x1" "$(_mounts)"

echo "=== Looking for other systems ==="
declare -gA DETECTED_OSES=()
_fresh; mkdir -p "${T}/plain/etc"; echo 'PRETTY_NAME="Debian of Jan"' > "${T}/plain/etc/os-release"
_detect_linux_on_partition /dev/x1 ext4 ""
assert_eq "found" "Debian of Jan" "${DETECTED_OSES[/dev/x1]:-}"
assert_eq "…without writing to it" "protected -o ro,noload /dev/x1" "$(_mounts)"
_fresh; _detect_linux_on_partition /dev/x2 btrfs "@"
assert_eq "btrfs, in @" "protected -o ro,rescue=nologreplay,subvol=@ /dev/x2" "$(_mounts)"
_fresh; mkdir -p "${T}/plain/Windows/System32"; _detect_ntfs_on_partition /dev/x3
assert_eq "Windows, which may be hibernated" "protected -o ro /dev/x3 Windows (system)" "$(_mounts) ${DETECTED_OSES[/dev/x3]:-}"
lsblk() { echo "/dev/x4 c12a7328-f81f-11d2-ba4b-00a0c93ec93b"; }
_fresh; detect_esp >/dev/null 2>&1
assert_eq "the EFI partition: FAT and nothing else" "replayed -t vfat -o ro /dev/x4" "$(_mounts)"
unset -f lsblk

echo "=== The size of a btrfs that could be shrunk ==="
btrfs() { echo "Used: $(( 300 * 1024 * 1024 ))"; }
_fresh
assert_eq "asked without writing" 300 "$(disk_get_partition_used_mib /dev/x1 btrfs 2>/dev/null)"
assert_eq "…to it" "protected -o ro,rescue=nologreplay /dev/x1" "$(_mounts)"

echo "=== Systems mounted for os-prober ==="
declare -gA DETECTED_OSES=([/dev/x1]="Debian of Jan") ; _OSPROBER_MOUNTS=()
mkdir() { if [[ "$*" == *"/mnt/osprober-"* ]]; then return 0; fi; command mkdir "$@"; }
rmdir() { if [[ "$*" == *"/mnt/osprober-"* ]]; then return 0; fi; command rmdir "$@"; }
blkid() { echo xfs; }
_fresh; MOUNT_FAILS=1; _mount_other_oses_for_osprober >/dev/null 2>&1
assert_eq "by the filesystem they have" "protected -o ro,norecovery /dev/x1" "$(_mounts)"
unset -f mkdir rmdir blkid

echo "=== Is there an installation of ours? ==="
# with_installed_root gives the directory as the last argument
_seen() { command ls -A "$1${CHECKPOINT_DIR_SUFFIX}" 2>/dev/null | paste -sd' ' - || true; }
_cp() { command mkdir -p "$1${CHECKPOINT_DIR_SUFFIX}"; local f; for f in "${@:2}"; do : > "$1${CHECKPOINT_DIR_SUFFIX}/${f}"; done; }
_fresh; assert_eq "somebody else's system" "" "$(with_installed_root /dev/x1 ext4 _seen)"
assert_eq "…is mounted once, untouched" "protected -o ro,noload /dev/x1" "$(_mounts)"
_fresh; _cp "${T}/plain" disks; _cp "${T}/journal" disks rootfs
assert_eq "an interrupted one: with what only the journal knows" "disks rootfs" "$(with_installed_root /dev/x1 ext4 _seen)"
assert_eq "…after an untouched look" "protected -o ro,noload /dev/x1|replayed -o ro /dev/x1" "$(_mounts)"
_fresh; _cp "${T}/plain" disks; with_installed_root /dev/x1 btrfs _seen >/dev/null
assert_eq "…on btrfs both times in @" "protected -o ro,rescue=nologreplay,subvol=@ /dev/x1|replayed -o ro,subvol=@ /dev/x1" "$(_mounts)"
for _done in finalize chroot; do
    _fresh; _cp "${T}/plain" disks "${_done}"; with_installed_root /dev/x1 ext4 _seen >/dev/null
    assert_eq "a finished one (${_done}) may be hibernated: untouched" "protected -o ro,noload /dev/x1" "$(_mounts)"
done

echo "=== May a partition we have made be formatted? ==="
_empty() { if _has_no_files "$1" "$2"; then echo empty; else echo "not empty"; fi; }
_fresh; command mkdir "${T}/plain/lost+found" "${T}/journal/lost+found"
assert_eq "nothing but directories, also after the journal" "empty" "$(_empty /dev/x1 ext4)"
assert_eq "…which is replayed only then" "protected -o ro,noload /dev/x1|replayed -o ro /dev/x1" "$(_mounts)"
_fresh; : > "${T}/journal/photo"
assert_eq "a file only the journal knows of" "not empty" "$(_empty /dev/x1 ext4)"
_fresh; : > "${T}/plain/photo"
assert_eq "a file in its place" "not empty" "$(_empty /dev/x1 xfs)"
assert_eq "…and nothing is written to that filesystem" "protected -o ro,norecovery /dev/x1" "$(_mounts)"
_fresh; MOUNT_FAILS=1
assert_eq "what cannot be mounted is not empty" "not empty" "$(_empty /dev/x1 ext4)"

echo ""; echo "Passed: ${PASS}"; echo "Failed: ${FAIL}"; [[ ${FAIL} -eq 0 ]]
