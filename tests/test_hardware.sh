#!/usr/bin/env bash
# tests/test_hardware.sh — Test GPU database with mock data (no CPU march for Void)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/void-test-hardware.log"
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${DATA_DIR}/gpu_database.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"
        (( FAIL++ )) || true
    fi
}

echo "=== Test: NVIDIA GPU Generation Detection ==="

assert_eq "Turing device" "turing" "$(nvidia_generation "1e82")"
assert_eq "Ampere device" "ampere" "$(nvidia_generation "2204")"
assert_eq "Ada device" "ada" "$(nvidia_generation "2704")"
assert_eq "Blackwell device" "blackwell" "$(nvidia_generation "2904")"
assert_eq "Pre-Turing device" "pre-turing" "$(nvidia_generation "1b80")"

echo ""
echo "=== Test: NVIDIA Open Kernel Support ==="

nvidia_supports_open_kernel "2704" && result="yes" || result="no"
assert_eq "Ada supports open kernel" "yes" "${result}"

nvidia_supports_open_kernel "1b80" && result="yes" || result="no"
assert_eq "Pascal doesn't support open kernel" "no" "${result}"

nvidia_prefers_open_kernel "2704" && result="yes" || result="no"
assert_eq "Ada prefers open kernel" "yes" "${result}"

nvidia_prefers_open_kernel "1e82" && result="yes" || result="no"
assert_eq "Turing doesn't prefer open kernel" "no" "${result}"

echo ""
echo "=== Test: GPU Recommendation (Void packages — 2-field output) ==="

# NVIDIA → "nvidia|use_open"
rec=$(get_gpu_recommendation "10de" "2704")
assert_eq "NVIDIA recommendation" "nvidia|yes" "${rec}"

# AMD → "mesa-dri|no"
rec=$(get_gpu_recommendation "1002" "7340")
assert_eq "AMD recommendation" "mesa-dri|no" "${rec}"

# Intel → "mesa-dri|no"
rec=$(get_gpu_recommendation "8086" "9a49")
assert_eq "Intel recommendation" "mesa-dri|no" "${rec}"

echo ""
echo "=== Test: disk model with spaces (void#39) ==="
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/hardware.sh"
# What the real lsblk -dPno prints; without -P the columns cannot be told apart
lsblk() {
    [[ "$1" == *P* ]] || { echo "nvme0n1 931.5G Samsung SSD 990 PRO 1TB nvme"; return; }
    cat <<'OUT'
NAME="loop0" SIZE="836.9M" MODEL="" TRAN=""
NAME="sr0" SIZE="1G" MODEL="QEMU DVD-ROM" TRAN="sata"
NAME="zram0" SIZE="23.4G" MODEL="" TRAN=""
NAME="nvme0n1" SIZE="931.5G" MODEL="Samsung SSD 990 PRO 1TB" TRAN="nvme"
NAME="sda" SIZE="14.9G" MODEL="" TRAN="usb"
NAME="vda" SIZE="40G" MODEL="" TRAN=""
NAME="sdb" SIZE="1T" MODEL="WDC|WD10" TRAN="sata"
OUT
}
detect_disks 2>/dev/null
assert_eq "the whole model, the transport where it belongs" "nvme0n1|931.5G|Samsung SSD 990 PRO 1TB|nvme" "${AVAILABLE_DISKS[0]:-}"
assert_eq "no model does not move the transport" "sda|14.9G|unknown|usb" "${AVAILABLE_DISKS[1]:-}"
assert_eq "a virtual disk: neither" "vda|40G|unknown|unknown" "${AVAILABLE_DISKS[2]:-}"
assert_eq "a bar in the model does not break the list" "sdb|1T|WDC WD10|sata" "${AVAILABLE_DISKS[3]:-}"
assert_eq "no loop, zram or optical drive" "4" "${#AVAILABLE_DISKS[@]}"
assert_eq "what the menu shows" "/dev/nvme0n1 931.5G Samsung SSD 990 PRO 1TB (nvme)" "$(get_disk_list_for_dialog | head -2 | tr '\n' ' ' | sed 's/ $//')"
lsblk() { return 1; }
detect_disks 2>/dev/null
assert_eq "lsblk fails: an empty list, no error" "0" "${#AVAILABLE_DISKS[@]}"
unset -f lsblk

echo ""
echo "=== Test: 32-bit UEFI firmware (void#39) ==="
EFI_T=$(mktemp -d)
# _efi <fw_platform_size, "-" for no such file> — what the two checks say
_efi() {
    (
        export EFI_SYSFS="${EFI_T}/efi"; rm -rf "${EFI_SYSFS}"; mkdir "${EFI_SYSFS}"
        if [[ "$1" != "-" ]]; then echo "$1" > "${EFI_SYSFS}/fw_platform_size"; fi
        echo "$(is_efi && echo efi || echo bios) $(is_efi_32bit && echo 32 || echo no)"
    )
}
assert_eq "64-bit" "efi no" "$(_efi 64)"
assert_eq "32-bit" "efi 32" "$(_efi 32)"
assert_eq "an old kernel that does not say" "efi no" "$(_efi -)"
assert_eq "no UEFI at all" "bios no" "$(EFI_SYSFS="${EFI_T}/none"; is_efi && echo efi || echo bios) $(EFI_SYSFS="${EFI_T}/none"; is_efi_32bit && echo 32 || echo no)"

# Both ways in stop before anything is changed: the wizard, also with --force, and --install
source "${SCRIPT_DIR}/tui/welcome.sh"
_efi 32 > /dev/null; mkdir -p "${EFI_T}/efi"; echo 32 > "${EFI_T}/efi/fw_platform_size"
_welcome() {
    (
        export EFI_SYSFS="${EFI_T}/efi" FORCE=1 DIALOG_CMD=stub
        dialog_msgbox() { echo "$1" >> "${EFI_T}/windows"; }; dialog_yesno() { return 0; }
        is_supported_arch() { return 0; }; is_root() { return 0; }; has_network() { return 0; }
        : > "${EFI_T}/windows"; rc=0; screen_welcome || rc=$?
        echo "${rc} $(tail -1 "${EFI_T}/windows")"
    )
}
assert_eq "the wizard stops, also with --force" "${TUI_ABORT} Unsupported firmware" "$(_welcome)"
echo 64 > "${EFI_T}/efi/fw_platform_size"
assert_eq "64-bit firmware: the wizard goes on" "${TUI_NEXT}" "$(_welcome | cut -d' ' -f1)"
_preflight() {
    (
        eval "$(sed -n '/^preflight_checks()/,/^}/p' "${SCRIPT_DIR}/install.sh")"
        export EFI_SYSFS="${EFI_T}/efi" DRY_RUN=0
        is_root() { return 0; }; ensure_dns() { echo "went on"; exit 0; }; die() { echo "$*"; exit 1; }
        preflight_checks 2>/dev/null || true
    )
}
assert_eq "--install goes on with 64-bit firmware" "went on" "$(_preflight || true)"
echo 32 > "${EFI_T}/efi/fw_platform_size"
assert_eq "…and stops with 32-bit" "yes" "$([[ "$(_preflight || true)" == *"32-bit UEFI firmware"* ]] && echo yes || echo no)"
rm -rf "${EFI_T}"

# Cleanup
rm -f "${LOG_FILE}"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
