#!/usr/bin/env bash
# tests/test_efi_entry.sh — the firmware has to be told about THIS partition
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _VOID_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" DRY_RUN=0
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/bootloader.sh"; source "${LIB_DIR}/secureboot.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

mkdir -p "${T}/sys/class/block/vdz1"; echo 1 > "${T}/sys/class/block/vdz1/partition"
# _run <function> <what efibootmgr lists> — prints the efibootmgr call that changes anything, or what is said
_run() {
    ( export SYSFS="${T}/sys"; ESP_PARTITION=/dev/vdz1 ENTRIES="$2"
      blkid() { [[ -n "${NO_UUID:-}" ]] || echo "${UUID:-new-uuid}"; }
      whole_disk_of() { echo /dev/vdz; }
      efibootmgr() { if [[ "$*" == "-v" || $# -eq 0 ]]; then printf '%s\n' "${ENTRIES}"; else echo "efibootmgr $*" >&3; fi; }
      try() { shift; "$@"; }
      ewarn() { echo "WARN $*" >&3; }; einfo() { [[ "$*" != *present* ]] || echo "INFO $*" >&3; }; elog() { :; }
      "$1" ) 3>&1 >/dev/null 2>&1
}
OLD='Boot0002* Void	HD(1,GPT,old-uuid,0x800,0x100000)/\EFI\Void\grubx64.efi'
NEW='Boot0002* Void	HD(1,GPT,NEW-UUID,0x800,0x100000)/\EFI\Void\grubx64.efi'
OTHER='Boot0003* debian	HD(1,GPT,new-uuid,0x800,0x100000)/\EFI\debian\shimx64.efi'
ADD='efibootmgr -q -c -d /dev/vdz -p 1 -L Void -l \EFI\Void\grubx64.efi'

echo "=== The entry of the firmware ==="
# GRUB 2.16 looks at the path of the loader only. After an earlier installation on the same
# computer it said "already registered", and the finished system did not start.
assert_eq "left by an earlier installation: one more is added, none deleted" "${ADD}" "$(_run _ensure_efi_entry "${OLD}")"
assert_eq "it is there: nothing to do" "" "$(_run _ensure_efi_entry "${OLD}"$'\n'"${NEW}")"
assert_eq "…switched off: the firmware does not try it" "${ADD}" "$(_run _ensure_efi_entry "${NEW/\* / }")"
assert_eq "…not in the order: the same" "${ADD}" "$(_run _ensure_efi_entry $'BootOrder: 0003,0000\n'"${NEW}")"
assert_eq "…in the order" "" "$(_run _ensure_efi_entry $'BootOrder: 0003,0002\n'"${NEW}")"
# An ESP on a disk with an MBR: blkid and efibootmgr write it each in its own way
MBR='Boot0002* Void	HD(1,MBR,0x1a2b3c4d,0x800,0x100000)/\EFI\Void\grubx64.efi'
assert_eq "on a disk with an MBR it is found as well, not added every time" "" "$(UUID=1a2b3c4d-01 _run _ensure_efi_entry "${MBR}")"
assert_eq "…the one of another partition is not it" "${ADD}" "$(UUID=1a2b3c4d-02 _run _ensure_efi_entry "${MBR}")"
assert_eq "another system on the same ESP is not ours" "${ADD}" "$(_run _ensure_efi_entry "${OTHER}")"
assert_eq "it cannot be checked: a warning, no guessing" "WARN Cannot check" "$(NO_UUID=1 _run _ensure_efi_entry "${OLD}" | cut -c1-17)"

assert_eq "asked right after grub-install" "1" "$(sed -n '/^bootloader_install()/,/^}/p' "${LIB_DIR}/bootloader.sh" | grep -A1 -- '--bootloader-id="${grub_id}" --recheck$' | grep -c '^        _ensure_efi_entry$')"
echo "=== The entry for Secure Boot ==="
# _setup_shim itself, with a shim that is there already. Its download, the signing and
# mktemp are the only things replaced.
_shim() {
    (
        ESP_DIR="${T}/esp"; mkdir -p "${T}/shim-src" "${ESP_DIR}/EFI/Void"
        _run _shim_steps "$1"
    )
}
eval "_shim_steps() { $(sed -n '/^_setup_shim()/,/^}/p' "${LIB_DIR}/secureboot.sh" | sed -n '/The entry of the firmware for shim/,/^    rm -rf/p' | sed '$d'); }"
SB_ADD='efibootmgr -q -c -d /dev/vdz -p 1 -L Void (Secure Boot) -l \EFI\Void\shimx64.efi'
SB_OTHER='Boot0004* Void (Secure Boot)	HD(1,GPT,old-uuid,0x800,0x100000)/\EFI\Void\shimx64.efi'
SB_OURS='Boot0005* Void (Secure Boot)	HD(1,GPT,new-uuid,0x800,0x100000)/\EFI\Void\shimx64.efi'
assert_eq "a Void on another disk keeps its entry, ours is added" "${SB_ADD}" "$(_shim "${NEW}"$'\n'"${SB_OTHER}")"
assert_eq "ours is there: nothing to do" "" "$(_shim "${SB_OTHER}"$'\n'"${SB_OURS}")"
assert_eq "…but behind GRUB, which the firmware refuses: moved to the front, the rest as it was" "efibootmgr -q -o 0005,0002,0003,0004" \
    "$(_shim $'BootOrder: 0002,0003,0005,0004\n'"${NEW}"$'\n'"${SB_OTHER}"$'\n'"${SB_OURS}")"
assert_eq "…at the end of the order too" "efibootmgr -q -o 0005,0002" "$(_shim $'BootOrder: 0002,0005\n'"${NEW}"$'\n'"${SB_OURS}")"
assert_eq "…first already: left alone" "" "$(_shim $'BootOrder: 0005,0002\n'"${NEW}"$'\n'"${SB_OURS}")"
assert_eq "it cannot be checked: added all the same, without it nothing starts" "${SB_ADD}" "$(NO_UUID=1 _shim "${SB_OURS}")"
assert_eq "the entry of GRUB alone is not enough" "${SB_ADD}" "$(_shim "${NEW}")"
assert_eq "no entry is ever deleted" "0" "$(grep -cE -- 'efibootmgr.*(--delete-bootnum| -B)' "${LIB_DIR}/secureboot.sh" "${LIB_DIR}/bootloader.sh" | awk -F: '{ n += $2 } END { print n }')"

echo "=== The check at the end ==="
assert_eq "an entry of another partition is no entry" "WARN No Void EFI boot entry" "$(_run _verify_efi_entries "${OLD}" | cut -c1-27)"
assert_eq "the right one is" "INFO Void EFI boot entry present" "$(_run _verify_efi_entries "${NEW}")"
assert_eq "it cannot be told: no false alarm" "WARN Cannot check" "$(NO_UUID=1 _run _verify_efi_entries "${NEW}" | cut -c1-17)"
assert_eq "…also when it is the loader of Secure Boot" "INFO Void EFI boot entry present" "$(_run _verify_efi_entries "${NEW/grubx64/shimx64}")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
