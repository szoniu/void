#!/usr/bin/env bash
# tests/test_shrink.sh — Test partition shrink planning, helpers and safety gate
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/void-test-shrink.log"
export DRY_RUN=1
export NON_INTERACTIVE=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/disk.sh"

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

assert_contains() {
    local desc="$1" needle="$2" haystack="$3"
    if [[ "${haystack}" == *"${needle}"* ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — '${needle}' not found in '${haystack}'"
        (( FAIL++ )) || true
    fi
}

assert_not_contains() {
    local desc="$1" needle="$2" haystack="$3"
    if [[ "${haystack}" != *"${needle}"* ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — '${needle}' unexpectedly found in '${haystack}'"
        (( FAIL++ )) || true
    fi
}

# Helper: collect all action descriptions
_get_plan_text() {
    local text=""
    local action
    for action in "${DISK_ACTIONS[@]}"; do
        text+="${action%%|||*} | "
    done
    echo "${text}"
}

echo "=== Test: VOID_MIN_SIZE_MIB constant ==="

assert_eq "VOID_MIN_SIZE_MIB is 10240" "10240" "${VOID_MIN_SIZE_MIB}"

echo ""
echo "=== Test: disk_can_shrink_fstype ==="

disk_can_shrink_fstype "ntfs" && rc=0 || rc=$?
assert_eq "ntfs can shrink" "0" "${rc}"

disk_can_shrink_fstype "ext4" && rc=0 || rc=$?
assert_eq "ext4 can shrink" "0" "${rc}"

disk_can_shrink_fstype "btrfs" && rc=0 || rc=$?
assert_eq "btrfs can shrink" "0" "${rc}"

disk_can_shrink_fstype "xfs" && rc=0 || rc=$?
assert_eq "xfs cannot shrink" "1" "${rc}"

disk_can_shrink_fstype "swap" && rc=0 || rc=$?
assert_eq "swap cannot shrink" "1" "${rc}"

disk_can_shrink_fstype "vfat" && rc=0 || rc=$?
assert_eq "vfat cannot shrink" "1" "${rc}"

echo ""
echo "=== Test: disk_get_free_space_mib (DRY_RUN) ==="

_DRY_RUN_FREE_SPACE_MIB=500
result=$(disk_get_free_space_mib "/dev/sda")
assert_eq "Free space returns dry-run value" "500" "${result}"

_DRY_RUN_FREE_SPACE_MIB=0
result=$(disk_get_free_space_mib "/dev/sda")
assert_eq "Free space returns 0 when none" "0" "${result}"

echo ""
echo "=== Test: disk_get_partition_size_mib (DRY_RUN) ==="

_DRY_RUN_PART_SIZE_MIB=102400
result=$(disk_get_partition_size_mib "/dev/sda2")
assert_eq "Partition size returns dry-run value" "102400" "${result}"

echo ""
echo "=== Test: disk_get_partition_used_mib (DRY_RUN) ==="

_DRY_RUN_PART_USED_MIB=51200
result=$(disk_get_partition_used_mib "/dev/sda2" "ntfs")
assert_eq "Partition used returns dry-run value" "51200" "${result}"

# Reset so the shrink safety gate is not triggered by subsequent plan tests
_DRY_RUN_PART_USED_MIB=0

echo ""
echo "=== Test: disk_plan_shrink (NTFS) ==="

disk_plan_reset
TARGET_DISK="/dev/sda"
SHRINK_PARTITION="/dev/sda2"
SHRINK_PARTITION_FSTYPE="ntfs"
SHRINK_NEW_SIZE_MIB=80000

disk_plan_shrink

plan_text=$(_get_plan_text)
assert_contains "NTFS plan has dry-run validation" "Validate NTFS shrink" "${plan_text}"
assert_contains "NTFS plan has NTFS shrink" "Shrink NTFS filesystem" "${plan_text}"
assert_contains "NTFS plan has partition table resize" "partition table" "${plan_text}"
assert_eq "NTFS plan action count" "3" "${#DISK_ACTIONS[@]}"

echo ""
echo "=== Test: disk_plan_shrink (ext4) ==="

disk_plan_reset
SHRINK_PARTITION="/dev/sda2"
SHRINK_PARTITION_FSTYPE="ext4"
SHRINK_NEW_SIZE_MIB=60000

disk_plan_shrink

plan_text=$(_get_plan_text)
assert_contains "ext4 plan has e2fsck" "Check ext4" "${plan_text}"
assert_contains "ext4 plan has resize2fs" "Shrink ext4" "${plan_text}"
assert_contains "ext4 plan has partition table resize" "partition table" "${plan_text}"
assert_eq "ext4 plan action count" "3" "${#DISK_ACTIONS[@]}"

echo ""
echo "=== Test: disk_plan_shrink (btrfs) ==="

disk_plan_reset
SHRINK_PARTITION="/dev/sda3"
SHRINK_PARTITION_FSTYPE="btrfs"
SHRINK_NEW_SIZE_MIB=50000

disk_plan_shrink

plan_text=$(_get_plan_text)
assert_contains "btrfs plan has btrfs shrink" "Shrink btrfs filesystem" "${plan_text}"
assert_contains "btrfs plan has partition table resize" "partition table" "${plan_text}"
assert_eq "btrfs plan action count" "2" "${#DISK_ACTIONS[@]}"

echo ""
echo "=== Test: disk_plan_shrink safety gate (new size below used) ==="

disk_plan_reset
_DRY_RUN_PART_USED_MIB=90000
SHRINK_PARTITION="/dev/sda2"
SHRINK_PARTITION_FSTYPE="ntfs"
SHRINK_NEW_SIZE_MIB=80000

rc=0
disk_plan_shrink || rc=$?
assert_eq "Shrink below used space is refused (rc=1)" "1" "${rc}"
assert_eq "No actions queued when refused" "0" "${#DISK_ACTIONS[@]}"
_DRY_RUN_PART_USED_MIB=0

echo ""
echo "=== Test: disk_plan_dualboot with SHRINK_PARTITION ==="

disk_plan_reset
TARGET_DISK="/dev/sda"
FILESYSTEM="ext4"
PARTITION_SCHEME="dual-boot"
ESP_PARTITION="/dev/sda1"
SHRINK_PARTITION="/dev/sda2"
SHRINK_PARTITION_FSTYPE="ntfs"
SHRINK_NEW_SIZE_MIB=80000
unset ROOT_PARTITION 2>/dev/null || true

disk_plan_dualboot

plan_text=$(_get_plan_text)
assert_contains "Dualboot+shrink has NTFS shrink" "Shrink NTFS filesystem" "${plan_text}"
assert_not_contains "Dualboot+shrink plans no mkfs before the partition is known" "Format root" "${plan_text}"
assert_contains "Dualboot+shrink has sfdisk append" "free space" "${plan_text}"

echo ""
echo "=== Test: disk_plan_dualboot without shrink ==="

disk_plan_reset
unset SHRINK_PARTITION 2>/dev/null || true
unset ROOT_PARTITION 2>/dev/null || true

disk_plan_dualboot

plan_text=$(_get_plan_text)
assert_not_contains "No-shrink dualboot has no NTFS shrink" "Shrink NTFS filesystem" "${plan_text}"
assert_not_contains "No-shrink dualboot plans no mkfs before the partition is known" "Format root" "${plan_text}"

echo ""
echo "=== Test: CONFIG_VARS includes shrink variables ==="

found_shrink_part=0
found_shrink_fstype=0
found_shrink_size=0
for v in "${CONFIG_VARS[@]}"; do
    case "${v}" in
        SHRINK_PARTITION) found_shrink_part=1 ;;
        SHRINK_PARTITION_FSTYPE) found_shrink_fstype=1 ;;
        SHRINK_NEW_SIZE_MIB) found_shrink_size=1 ;;
    esac
done
assert_eq "CONFIG_VARS has SHRINK_PARTITION" "1" "${found_shrink_part}"
assert_eq "CONFIG_VARS has SHRINK_PARTITION_FSTYPE" "1" "${found_shrink_fstype}"
assert_eq "CONFIG_VARS has SHRINK_NEW_SIZE_MIB" "1" "${found_shrink_size}"

echo ""
echo "=== Test: Config round-trip with shrink vars ==="

SHRINK_PARTITION="/dev/sda2"
SHRINK_PARTITION_FSTYPE="ntfs"
SHRINK_NEW_SIZE_MIB="80000"
TARGET_DISK="/dev/sda"
FILESYSTEM="ext4"
HOSTNAME="testbox"
TIMEZONE="UTC"
LOCALE="en_US.UTF-8"
KERNEL_TYPE="mainline"
GPU_VENDOR="intel"
USERNAME="user"
ROOT_PASSWORD_HASH='$6$test'
USER_PASSWORD_HASH='$6$test'

tmpfile=$(mktemp)
config_save "${tmpfile}"

# Clear and reload
unset SHRINK_PARTITION SHRINK_PARTITION_FSTYPE SHRINK_NEW_SIZE_MIB
config_load "${tmpfile}"

assert_eq "Round-trip SHRINK_PARTITION" "/dev/sda2" "${SHRINK_PARTITION:-}"
assert_eq "Round-trip SHRINK_PARTITION_FSTYPE" "ntfs" "${SHRINK_PARTITION_FSTYPE:-}"
assert_eq "Round-trip SHRINK_NEW_SIZE_MIB" "80000" "${SHRINK_NEW_SIZE_MIB:-}"

rm -f "${tmpfile}"

echo ""
echo "=== Test: validate_config with shrink vars ==="

# Valid shrink config
PARTITION_SCHEME="dual-boot"
ESP_PARTITION="/dev/sda1"
SWAP_TYPE="zram"
DESKTOP_TYPE="kde"
SHRINK_PARTITION="/dev/sda2"
SHRINK_PARTITION_FSTYPE="ntfs"
SHRINK_NEW_SIZE_MIB="80000"

errors=$(validate_config) && rc=0 || rc=$?
assert_eq "Valid shrink config passes" "0" "${rc}"

# Invalid fstype
SHRINK_PARTITION_FSTYPE="xfs"
errors=$(validate_config) && rc=0 || rc=$?
assert_eq "Invalid shrink fstype fails" "1" "${rc}"
assert_contains "Error mentions fstype" "SHRINK_PARTITION_FSTYPE" "${errors}"

# Missing size
SHRINK_PARTITION_FSTYPE="ntfs"
SHRINK_NEW_SIZE_MIB=""
errors=$(validate_config) && rc=0 || rc=$?
assert_eq "Missing shrink size fails" "1" "${rc}"

# Cleanup
rm -f "${LOG_FILE}"

echo ""
echo "=== A label is not a filesystem ==="
# vda3 has no filesystem anybody knows and the label "ntfs", vda4 a label with spaces.
# lsblk answers as the real one does: in columns, where an empty one disappears, or as
# pairs with -P.
LABEL_OUT=$(mktemp)
(
    source "${SCRIPT_DIR}/lib/hardware.sh"; source "${SCRIPT_DIR}/lib/xbps.sh"; source "${SCRIPT_DIR}/tui/disk_select.sh"
    lsblk() {
        if [[ "$1" == -*P* ]]; then
            printf '%s\n' 'NAME="vda" SIZE="40G" FSTYPE="" LABEL=""' 'NAME="vda2" SIZE="8G" FSTYPE="ext4" LABEL="obcy"' \
                'NAME="vda3" SIZE="9G" FSTYPE="" LABEL="ntfs"' 'NAME="vda4" SIZE="2G" FSTYPE="btrfs" LABEL="my old data"' 'NAME="vda5" SIZE="1G" FSTYPE="" LABEL=""' 'garbled FSTYPE="ntfs"'
        else
            printf '%s\n' 'vda  40G' 'vda2  8G ext4  obcy' 'vda3  9G       ntfs' 'vda4  2G btrfs my old data' 'vda5  1G'
        fi
    }
    declare -gA DETECTED_OSES=(); _opaque_contents() { :; }
    ntfsresize() { :; }; resize2fs() { :; }; btrfs() { :; }; dialog_msgbox() { :; }
    dialog_radiolist() { shift; printf '%s|' "$@" > "${T_SHRINK}"; return 1; }
    T_SHRINK=$(mktemp); _shrink_wizard /dev/vda /dev/vda1 >/dev/null 2>&1 || true
    echo "shrink: $(cat "${T_SHRINK}")"; rm -f "${T_SHRINK}"
    _get_partition_info_for_dialog /dev/vda /dev/vda1; printf 'list: '; printf '%s|' "${part_items[@]}"; echo
) > "${LABEL_OUT}" 2>/dev/null || true
assert_eq "only what has a filesystem that can be shrunk is offered" \
    'shrink: /dev/vda2|8G ext4 "obcy"|on|/dev/vda4|2G btrfs "my old data"|off|' "$(grep '^shrink:' "${LABEL_OUT}" || true)"
assert_eq "the list to install on names the label as a label" \
    'list: /dev/vda2|8G ext4 "obcy"|/dev/vda3|9G "ntfs"|/dev/vda4|2G btrfs "my old data"|/dev/vda5|1G|' "$(grep '^list:' "${LABEL_OUT}" || true)"
rm -f "${LABEL_OUT}"

echo "=== The live medium has no ntfsresize ==="
# The partition of Windows was left out of the list without a word, which said "NTFS is supported"
# _without <can xbps install it: 0 or 1> — the list, what xbps was asked for, and what was said
_without() { (
    source "${SCRIPT_DIR}/lib/hardware.sh"; source "${SCRIPT_DIR}/lib/xbps.sh"; source "${SCRIPT_DIR}/tui/disk_select.sh"; declare -gA DETECTED_OSES=(); DRY_RUN=0 BITLOCKER_PARTITIONS=""
    D=$(mktemp -d); : > "${D}/said"; : > "${D}/asked"; : > "${D}/list"
    lsblk() { printf '%s\n' 'NAME="vda" SIZE="40G" FSTYPE="" LABEL=""' 'NAME="vda2" SIZE="30G" FSTYPE="ntfs" LABEL="Windows"' "${MORE:-NAME=\"vda3\" SIZE=\"1G\" FSTYPE=\"\" LABEL=\"\"}"; }
    _partition_number() { echo 2; }
    command() { if [[ "$1" == -v && "$2" == ntfsresize ]]; then [[ -e "${D}/there" ]]; else builtin command "$@"; fi; }
    xbps-install() { echo "$*" >> "${D}/asked"; [[ "$1" != -Sy || "${CAN}" != 0 ]] || : > "${D}/there"; return "${CAN}"; }
    resize2fs() { :; }; dialog_infobox() { :; }; dialog_msgbox() { printf '%s\n' "$2" >> "${D}/said"; }; dialog_radiolist() { shift; printf '%s|' "$@" > "${D}/list"; return 1; }
    CAN="$1"; _shrink_wizard /dev/vda /dev/vda1 >/dev/null 2>&1 || true
    echo "[$(cat "${D}/list")] [$(paste -sd, "${D}/asked")] $(grep -c 'vda2.*ntfs-3g' "${D}/said" || true) $(grep -c 'No shrinkable' "${D}/said" || true)"; rm -rf "${D:?}" ) 2>/dev/null; }
assert_eq "it is installed, and Windows is on the list" '[/dev/vda2|30G ntfs "Windows"|on|] [-Syu xbps,-Sy ntfs-3g] 0 0' "$(_without 0)"
assert_eq "it cannot be (no network): said, with the name of the package" "[] [-Syu xbps] 1 0" "$(_without 1)"
assert_eq "three partitions of Windows: tried once" "[] [-Syu xbps] 1 0" "$(MORE=$'NAME="vda3" SIZE="1G" FSTYPE="ntfs" LABEL=""\nNAME="vda4" SIZE="1G" FSTYPE="ntfs" LABEL=""' _without 1)"
assert_eq "…also when there is something else to choose from" '[/dev/vda3|9G ext4|on|] [-Syu xbps] 1 0' "$(MORE='NAME="vda3" SIZE="9G" FSTYPE="ext4" LABEL=""' _without 1)"

echo "=== An open container is not a partition (void#47) ==="
# lsblk lists it below the partition it is in, by its name alone. /dev/<name> is not there, so
# choosing it failed after the wizard. Under its real name it would be worse: the number of the
# partition to shrink is taken from the end of the name, and vg-root2 is not partition 2.
_lists() { (
    source "${SCRIPT_DIR}/lib/hardware.sh"; source "${SCRIPT_DIR}/lib/xbps.sh"; source "${SCRIPT_DIR}/tui/disk_select.sh"; declare -gA DETECTED_OSES=(); _opaque_contents() { :; }
    lsblk() {
        local path=""; if [[ "$*" == *PATH* ]]; then path=yes; fi
        _row() { printf 'NAME="%s" SIZE="%s" FSTYPE="%s" LABEL="%s"%s\n' "$2" "$3" "$4" "$5" "${path:+ PATH=\"$1\"}"; }
        _row /dev/vda vda 40G "" ""; _row /dev/vda1 vda1 1G vfat ""; _row /dev/vda2 vda2 20G crypto_LUKS ""; _row /dev/mapper/vg-root2 vg-root2 20G ext4 dane; _row /dev/vda3 vda3 9G ext4 ""; _row /dev/md0 md0 9G ext4 ""
    }
    resize2fs() { :; }; dialog_msgbox() { :; }; OUT=$(mktemp); dialog_radiolist() { shift; printf '%s|' "$@" > "${OUT}"; return 1; }
    _shrink_wizard /dev/vda /dev/vda1 >/dev/null 2>&1 || true; echo "shrink: $(cat "${OUT}")"; rm -f "${OUT}"
    _get_partition_info_for_dialog /dev/vda /dev/vda1; echo "list: $(printf '%s|' "${part_items[@]}")" ) 2>/dev/null; }
assert_eq "not offered for shrinking, nor is a RAID; the partition next to them is" "shrink: /dev/vda3|9G ext4|on|" "$(_lists | grep '^shrink:' || true)"
assert_eq "nor to install on; a RAID, which is /dev/md0, is" "list: /dev/vda2|20G crypto_LUKS|/dev/vda3|9G ext4|/dev/md0|9G ext4|" "$(_lists | grep '^list:' || true)"
# _shrink_number <partition> <disk> — What of the table would be changed, or "refused" and how much is planned
_shrink_number() {
    source "${SCRIPT_DIR}/lib/disk.sh" 2>/dev/null; DISK_ACTIONS=() DISK_STDIN=(); disk_get_partition_used_mib() { echo 100; }
    SHRINK_PARTITION="$1" TARGET_DISK="$2" SHRINK_PARTITION_FSTYPE=ext4 SHRINK_NEW_SIZE_MIB=20000
    if disk_plan_shrink >/dev/null 2>&1; then printf '%s\n' "${DISK_ACTIONS[@]}" | sed -n 's/.*sfdisk .*-N \([0-9]*\) .*/entry \1/p'; else echo "refused ${#DISK_ACTIONS[@]}"; fi
}
for _part in /dev/mapper/vg-root2 /dev/dm-2 /dev/md2 /dev/md/2 /dev/vdb2 /dev/vda /dev/vda0; do
    assert_eq "${_part} written into the config by hand: refused, nothing planned" "refused 0" "$(_shrink_number "${_part}" /dev/vda)"
done
assert_eq "a partition of the disk: its own number" "entry 3" "$(_shrink_number /dev/vda3 /dev/vda)"
assert_eq "the same where the disk ends in a digit" "entry 12" "$(_shrink_number /dev/nvme0n1p12 /dev/nvme0n1)"
assert_eq "there another disk is not a partition" "refused 0" "$(_shrink_number /dev/nvme0n12 /dev/nvme0n1)"
assert_eq "nor the array of a RAID on a partitioned array" "refused 0" "$(_shrink_number /dev/md1262 /dev/md126)"
LINKS=$(mktemp -d); ln -s /dev/vda "${LINKS}/disk"; ln -s /dev/vda3 "${LINKS}/disk-part3"; ln -s /dev/md3 "${LINKS}/array-part3"
assert_eq "named by a link (/dev/disk/by-id): what it leads to counts" "entry 3" "$(_shrink_number "${LINKS}/disk-part3" "${LINKS}/disk")"
assert_eq "also when that is no partition" "refused 0" "$(_shrink_number "${LINKS}/array-part3" "${LINKS}/disk")"
rm -f "${LINKS}/disk" "${LINKS}/disk-part3" "${LINKS}/array-part3"; rmdir "${LINKS}"

echo "=== Why it is refused is said on the screen, not only in the log ==="
# During the phases stderr is the log file and the screen is fd 4 (tui/progress.sh)
_refused_on_screen() { (
    source "${SCRIPT_DIR}/lib/disk.sh"; SCREEN=$(mktemp) LOG=$(mktemp)
    whole_disk_of() { echo /dev/vda; }; _mbr_room() { echo any; }; disk_get_partition_used_mib() { echo 9000; }
    TARGET_DISK=/dev/vda ESP_PARTITION=/dev/vda1 FILESYSTEM=ext4 ROOT_PARTITION="" LUKS_PARTITION="" CREATED_ROOT="" ROOT_SIZE_MIB="" LUKS_ENABLED=no DRY_RUN=0
    SHRINK_PARTITION="$1" SHRINK_PARTITION_FSTYPE="$2" SHRINK_NEW_SIZE_MIB="$3" BITLOCKER_PARTITIONS="${4:-}"
    set +e; ( set -e; exec 4>"${SCREEN}" 2>"${LOG}" >/dev/null; disk_plan_dualboot; echo "went on" >&4 ); rc=$?   # "|| rc=" would switch set -e off
    echo "${rc} $(cat "${SCREEN}")"; rm -f "${SCREEN}" "${LOG}" ) 2>/dev/null; }
for _case in "/dev/vda2||20000||filesystem" "/dev/vda2|xfs|20000||filesystem" "/dev/md2|ext4|20000||is not a partition of /dev/vda" "/dev/vda2|ext4|9500||used space 9000 MiB" "/dev/vda2|ntfs|20000|/dev/vda2|BitLocker"; do
    IFS='|' read -r _p _f _s _b _why <<< "${_case}"
    _said=$(_refused_on_screen "${_p}" "${_f}" "${_s}" "${_b}")
    assert_eq "${_p} (${_why}): stops and says why" "1 yes yes" \
        "${_said%% *} $([[ "${_said}" == *"${_why}"* ]] && echo yes || echo no) $([[ "${_said}" == *"othing has been changed"* ]] && echo yes || echo no)"
done

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
