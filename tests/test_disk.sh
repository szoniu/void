#!/usr/bin/env bash
# tests/test_disk.sh — Test disk operations in dry-run mode
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/void-test-disk.log"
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

assert_true() {
    local desc="$1"; shift
    if "$@"; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc}"
        (( FAIL++ )) || true
    fi
}

assert_false() {
    local desc="$1"; shift
    if "$@"; then
        echo "  FAIL: ${desc}"
        (( FAIL++ )) || true
    else
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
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

echo "=== Test: Disk Plan Generation (auto, ext4) ==="

TARGET_DISK="/dev/sda"
FILESYSTEM="ext4"
SWAP_TYPE="zram"
PARTITION_SCHEME="auto"

disk_plan_auto

assert_eq "Plan has actions" "true" "$([[ ${#DISK_ACTIONS[@]} -gt 0 ]] && echo true || echo false)"
assert_eq "ESP partition set" "/dev/sda1" "${ESP_PARTITION}"
assert_eq "Root partition set" "/dev/sda2" "${ROOT_PARTITION}"

# sfdisk: 1 sfdisk + 2 mkfs = 3 actions (no swap)
assert_eq "Action count (auto, ext4, no swap)" "3" "${#DISK_ACTIONS[@]}"

# Verify plan contains expected operations
plan_text=""
for action in "${DISK_ACTIONS[@]}"; do
    plan_text+="${action%%|||*} "
done
assert_contains "Plan has GPT" "GPT" "${plan_text}"
assert_contains "Plan has ESP" "ESP" "${plan_text}"
assert_contains "Plan has ext4" "ext4" "${plan_text}"

# Verify sfdisk stdin script
assert_contains "sfdisk script has EFI GUID" "${GPT_TYPE_EFI}" "${DISK_STDIN[0]}"
assert_contains "sfdisk script has Linux GUID" "${GPT_TYPE_LINUX}" "${DISK_STDIN[0]}"
assert_contains "sfdisk script has label: gpt" "label: gpt" "${DISK_STDIN[0]}"

echo ""
echo "=== Test: Disk Plan Generation (auto, btrfs, swap partition) ==="

disk_plan_reset
FILESYSTEM="btrfs"
SWAP_TYPE="partition"
SWAP_SIZE_MIB="4096"

disk_plan_auto

assert_eq "ESP partition" "/dev/sda1" "${ESP_PARTITION}"
assert_eq "Swap partition set" "/dev/sda2" "${SWAP_PARTITION:-}"
assert_eq "Root partition" "/dev/sda3" "${ROOT_PARTITION}"

# sfdisk: 1 sfdisk + 3 mkfs = 4 actions (with swap)
assert_eq "Action count (auto, btrfs, swap)" "4" "${#DISK_ACTIONS[@]}"

# Verify sfdisk stdin includes swap GUID
assert_contains "sfdisk script has Swap GUID" "${GPT_TYPE_SWAP}" "${DISK_STDIN[0]}"

echo ""
echo "=== Test: NVMe partition naming ==="

disk_plan_reset
TARGET_DISK="/dev/nvme0n1"
FILESYSTEM="ext4"
SWAP_TYPE="none"

disk_plan_auto

assert_eq "NVMe ESP" "/dev/nvme0n1p1" "${ESP_PARTITION}"
assert_eq "NVMe root" "/dev/nvme0n1p2" "${ROOT_PARTITION}"

echo ""
echo "=== Test: DISK_STDIN parallel array ==="

# Verify DISK_STDIN has same length as DISK_ACTIONS
assert_eq "DISK_STDIN length matches DISK_ACTIONS" "${#DISK_ACTIONS[@]}" "${#DISK_STDIN[@]}"

# First entry (sfdisk) has stdin, rest (mkfs) don't
assert_eq "sfdisk entry has stdin" "true" "$([[ -n "${DISK_STDIN[0]}" ]] && echo true || echo false)"
assert_eq "mkfs entry has no stdin" "true" "$([[ -z "${DISK_STDIN[1]}" ]] && echo true || echo false)"

echo ""
echo "=== Test: Dry-run execution ==="

# Should succeed without actually doing anything
disk_execute_plan
assert_eq "Dry-run succeeds" "0" "$?"

# Cleanup
rm -f "${LOG_FILE}"

echo ""
echo "=== wait_for_block_device: wait for udev instead of guessing (Forgejo #19) ==="

# A path that will never become a block device must fail — and fail within the
# timeout, not hang. The point of the helper is that the caller can abort.
start=$(date +%s)
rc=0
wait_for_block_device "/nonexistent/void-test-device" 2 || rc=$?
elapsed=$(( $(date +%s) - start ))
assert_eq "missing device reports failure" "1" "${rc}"
# Both bounds matter: too long is a hang, too short means the loop is not
# actually waiting — which is how the first version of this helper was broken
# (udevadm settle returned instantly and the timeout became decorative).
assert_true "actually waits for the timeout (took ${elapsed}s, expected >= 2)" \
    test "${elapsed}" -ge 2
assert_true "does not overshoot the timeout (took ${elapsed}s, budget 2s + slack)" \
    test "${elapsed}" -le 8

# An empty argument is a no-op, not a two-second stall: the caller passes
# optional partitions (SWAP, LUKS) that may simply not be part of the plan.
rc=0
wait_for_block_device "" || rc=$?
assert_eq "empty device is a no-op" "0" "${rc}"

# Positive case against a real node, when the machine running the tests has one.
real_dev=$(lsblk -dpno NAME 2>/dev/null | head -1 || true)
if [[ -n "${real_dev}" && -b "${real_dev}" ]]; then
    rc=0
    wait_for_block_device "${real_dev}" 2 || rc=$?
    assert_eq "existing device returns immediately (${real_dev})" "0" "${rc}"
else
    echo "  SKIP: no block device available to test the positive path"
fi

# Which partitions are actually waited for — asserted on BEHAVIOUR, not with a
# grep over `declare -f`. Review demonstrated the grep version passed after the
# loop was narrowed to the ESP alone, i.e. against the exact regression it
# guards: mkfs.ext4 or cryptsetup luksFormat hitting a node udev has not created.
_real_functions="$(declare -f wait_for_block_device die)"
_waited=()
wait_for_block_device() { _waited+=("$1"); [[ "$1" != "${_MISSING_DEV:-}" ]]; }
die() { echo "DIED: $*"; return 1; }

ESP_PARTITION=/dev/sda1
BOOT_PARTITION=/dev/sda2
ROOT_PARTITION=/dev/sda3
SWAP_PARTITION=/dev/sda4
LUKS_PARTITION=/dev/sda5
PARTITION_SCHEME=auto
_MISSING_DEV=""
_wait_for_planned_partitions >/dev/null 2>&1
assert_eq "waits for EVERY planned partition, not just the ESP" \
    "/dev/sda1 /dev/sda2 /dev/sda3 /dev/sda4 /dev/sda5" "${_waited[*]}"

# An optional partition that is not part of the plan must not be waited on.
_waited=(); SWAP_PARTITION=""; LUKS_PARTITION=""
_wait_for_planned_partitions >/dev/null 2>&1
assert_eq "skips partitions the plan does not include" \
    "/dev/sda1 /dev/sda2 /dev/sda3" "${_waited[*]}"

# A node that never appears must abort — formatting a path that does not exist
# is worse than a failed install.
_waited=(); SWAP_PARTITION=/dev/sda4; LUKS_PARTITION=/dev/sda5
_MISSING_DEV=/dev/sda3
out=$(_wait_for_planned_partitions 2>&1) || true
assert_contains "missing node aborts via die" "DIED:" "${out}"

# Dual-boot is no exception: the new partition has been identified by the time
# this runs, so a missing one is never "just a different number".
PARTITION_SCHEME=dual-boot
out=$(_wait_for_planned_partitions 2>&1) || true
assert_contains "a missing root partition is fatal in dual-boot too" "DIED:" "${out}"

# ...but a missing ESP is still fatal, even in dual-boot.
_MISSING_DEV=/dev/sda1
out=$(_wait_for_planned_partitions 2>&1) || true
assert_contains "dual-boot exception does NOT extend to the ESP" "DIED:" "${out}"

# LUKS on auto: the paths come from the real planner, not hand-set values —
# the hand-set ones above (ROOT=/dev/sda3 next to LUKS=/dev/sda5) are a layout
# the planner never produces. With LUKS it points ROOT_PARTITION at the
# device-mapper node, which cryptsetup opens several actions AFTER the wait
# that follows sfdisk; waiting for it there aborted every encrypted install
# (real NUC, 30.10.2026). The raw partition behind it must still be waited on.
TARGET_DISK=/dev/nvme0n1 FILESYSTEM=btrfs SWAP_TYPE=zram LUKS_ENABLED=yes PARTITION_SCHEME=auto
ESP_PARTITION="" BOOT_PARTITION="" ROOT_PARTITION="" SWAP_PARTITION="" LUKS_PARTITION=""
DISK_ACTIONS=()
disk_plan_auto >/dev/null 2>&1
assert_eq "LUKS plan: root is the device-mapper node" "/dev/mapper/cryptroot" "${ROOT_PARTITION}"
assert_eq "LUKS plan: the container sits on the second partition" "/dev/nvme0n1p2" "${LUKS_PARTITION}"
_MISSING_DEV=/dev/mapper/cryptroot
out=$(_wait_for_planned_partitions 2>&1) || true
assert_true "LUKS plan: the not-yet-open container does not abort the wait" \
    test -z "$(grep -o 'DIED:' <<< "${out}" || true)"
_waited=()
_wait_for_planned_partitions >/dev/null 2>&1 || true
assert_eq "LUKS plan: waits for ESP and the raw LUKS partition only" \
    "/dev/nvme0n1p1 /dev/nvme0n1p2" "${_waited[*]}"
LUKS_ENABLED=no DISK_ACTIONS=()

eval "${_real_functions}"   # not unset -f: that would leave no die at all
_MISSING_DEV=""

# The wait has to happen INSIDE the action loop, right after sfdisk — not once
# the whole plan has run. mkfs.vfat / cryptsetup luksFormat are entries in that
# same DISK_ACTIONS list, so a check that runs after the loop arrives after the
# formatting it exists to protect (this is what the original fix got wrong, and
# what the `sleep 2` before it got wrong too).
exec_fn=$(declare -f disk_execute_plan)
sfdisk_gate=$(grep -n 'sfdisk\*' <<< "${exec_fn}" | head -1 | cut -d: -f1 || true)
first_wait=$(grep -n '_wait_for_planned_partitions' <<< "${exec_fn}" | head -1 | cut -d: -f1 || true)
wait_count=$(grep -c '_wait_for_planned_partitions' <<< "${exec_fn}" || true)
assert_true "there is a wait gated on the partition-table write" \
    test -n "${sfdisk_gate}"
assert_true "that gate comes BEFORE the first wait (i.e. inside the action loop)" \
    test "${sfdisk_gate}" -lt "${first_wait}"
assert_eq "and a second pass after the loop, for dual-boot renumbering" "2" "${wait_count}"


echo ""
echo "=== Letting go of the disk before it is partitioned (void#46, void#47) ==="

# A disk after a failed encrypted attempt: root mounted from the mapping, a swap
# file switched on in the chroot, two containers. sdaa is another disk. sda5 holds
# somebody else's system with an open container of its own.
REL="$(mktemp -d)"
printf '%s\n' '/dev/sda1 /mnt/v/boot/efi vfat rw 0 0' '/dev/mapper/cryptroot /mnt/v btrfs rw 0 0' \
    '/dev/mapper/cryptroot /mnt/v/home btrfs rw 0 0' '/dev/sda3 /run/media/My\040disk ext4 rw 0 0' \
    '/dev/mapper/theirs /srv ext4 rw 0 0' '/dev/sdaa1 /mnt/other ext4 rw 0 0' > "${REL}/mounts"
printf '%s\n' 'Filename Type' '/mnt/v/var/swapfile file 1 0 -2' '/dev/sda4 partition 1 0 -3' \
    '/dev/sdaa2 partition 1 0 -4' '/other/swapfile file 1 0 -5' > "${REL}/swaps"
# _release <left over after closing> [VAR=value...] — ok or stop; commands go to a trace
_release() {
    (
        LEFT="$1"; shift
        DRY_RUN=0 PROC_MOUNTS="${REL}/mounts" PROC_SWAPS="${REL}/swaps" TARGET_DISK=/dev/sda
        PARTITION_SCHEME=auto SHRINK_PARTITION="" LUKS_PARTITION="" ROOT_PARTITION="" BUSY="" SWAPOFF=0
        for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
        rm -f "${REL}"/closed.* "${REL}/trace"; : > "${REL}/trace"
        _tree() {
            case "$1" in
                /dev/sda)  echo '/dev/sda disk'; for n in 1 2 3 4 5; do _tree "/dev/sda${n}"; done ;;
                /dev/sda2) echo '/dev/sda2 part'; [[ -e "${REL}/closed.cryptroot" ]] || echo '/dev/mapper/cryptroot crypt'; [[ -z "${LEFT}" ]] || echo "${LEFT}" ;;
                /dev/sda5) echo '/dev/sda5 part'; [[ -e "${REL}/closed.theirs" ]] || echo '/dev/mapper/theirs crypt' ;;
                /dev/sda*) echo "$1 part" ;;
                *) return 32 ;;
            esac
        }
        lsblk() { local d; for d in "${@:3}"; do _tree "${d}" || return 32; done; }
        findmnt() { case "$*" in */mnt/v/*) echo '/dev/mapper/cryptroot[/@]' ;; *gone*) return 1 ;; *) echo /dev/sdb1 ;; esac; }
        umount() { echo "umount:${*: -1}" >> "${REL}/trace"; }
        swapoff() { echo "swapoff:$1" >> "${REL}/trace"; return "${SWAPOFF}"; }
        cryptsetup() { echo "$1:$2" >> "${REL}/trace"; touch "${REL}/closed.$2"; }
        udevadm() { :; }; sleep() { :; }
        blockdev() { if [[ -n "${BUSY:-}" ]]; then echo "blockdev: ioctl error on BLKRRPART: Device or resource busy" >&2; return 1; fi; }
        cleanup_target_disk
    ) >/dev/null 2>"${REL}/err" && echo ok || echo stop
}
_trace() { paste -sd' ' "${REL}/trace"; }
assert_eq "whole disk: released" "ok" "$(_release '')"
assert_eq "swap first, then mounts from the deepest, containers last; other disks left alone" \
    "swapoff:/mnt/v/var/swapfile swapoff:/dev/sda4 umount:/srv umount:/run/media/My disk umount:/mnt/v/home umount:/mnt/v/boot/efi umount:/mnt/v close:theirs close:cryptroot" \
    "$(_trace)"
assert_eq "an active volume group: stop while nothing is written" "stop" "$(_release '/dev/mapper/vg-root lvm')"
assert_contains "…naming what holds the disk" "/dev/mapper/vg-root (lvm)" "$(cat "${REL}/err")"
assert_eq "…before anything is unmounted" "" "$(_trace)"
assert_eq "a program still uses a partition behind the lazy unmount: stop" "stop" "$(_release '' BUSY=1)"
assert_contains "…with a reason" "still using a partition" "$(cat "${REL}/err")"
assert_eq "…which in dual-boot is somebody else's business" "ok" "$(_release '' BUSY=1 PARTITION_SCHEME=dual-boot ROOT_PARTITION=/dev/sda2)"
assert_eq "swap that cannot be turned off: stop" "stop" "$(_release '' SWAPOFF=1)"
assert_eq "the disk cannot be examined: stop" "stop" "$(_release '' TARGET_DISK=/dev/sdq)"

# Dual-boot shares the disk with other systems. The installer may even have been
# started from one of them.
assert_eq "dual-boot, new partition: nothing to release" "ok " "$(_release '' PARTITION_SCHEME=dual-boot) $(_trace)"
# findmnt says nothing about a deleted or oddly named swap file, and an empty
# pattern matches an empty list
echo '/gone\040file file 1 0 -9' >> "${REL}/swaps"
assert_eq "…not even a swap file nobody can place" "ok " \
    "$(NOWHERE=1 _release '' PARTITION_SCHEME=dual-boot) $(_trace)"
assert_eq "dual-boot on an existing partition: only that one" \
    "ok swapoff:/mnt/v/var/swapfile umount:/mnt/v/home umount:/mnt/v close:cryptroot" \
    "$(_release '' PARTITION_SCHEME=dual-boot ROOT_PARTITION=/dev/sda2) $(_trace)"
assert_eq "…the same when it is to be encrypted" \
    "ok swapoff:/mnt/v/var/swapfile umount:/mnt/v/home umount:/mnt/v close:cryptroot" \
    "$(_release '' PARTITION_SCHEME=dual-boot ROOT_PARTITION=/dev/mapper/cryptroot LUKS_PARTITION=/dev/sda2) $(_trace)"
assert_eq "dual-boot with shrinking: the partition being shrunk" "ok umount:/run/media/My disk" \
    "$(_release '' PARTITION_SCHEME=dual-boot SHRINK_PARTITION=/dev/sda3) $(_trace)"
echo '/dev/sda3 / ext4 rw 0 0' >> "${REL}/mounts"
assert_eq "the running system is on the disk: stop" "stop" "$(_release '')"
assert_contains "…with a reason" "running from" "$(cat "${REL}/err")"
# `/` sorts last: /home and swap used to be taken from the running system first
assert_eq "…before it loses anything" "" "$(_trace)"
assert_eq "the same when its partition is chosen in dual-boot" "stop " \
    "$(_release '' PARTITION_SCHEME=dual-boot ROOT_PARTITION=/dev/sda3) $(_trace)"
rm -rf "${REL}"

echo ""
echo "=== A mapping of our name on another disk (void#46) ==="
# _busy <what is under it> — /dev/mapper/control exists wherever device-mapper does
_busy() {
    (
        DRY_RUN=0 LUKS_ENABLED="${2:-yes}" LUKS_NAME=control PARTITION_SCHEME=auto TARGET_DISK=/dev/sda _LUKS_PASSPHRASE=x
        DISK_ACTIONS=()
        eval "cryptsetup() { echo '  device:  $1'; }"
        release_mountpoint() { :; }; cleanup_target_disk() { :; }; _reread_partition_table() { :; }; _wait_for_planned_partitions() { :; }
        try() { echo "RAN: $1"; }
        disk_execute_plan
    ) 2>&1 || echo "STOPPED"
}
if [[ -e /dev/mapper/control ]]; then
    out=$(_busy /dev/sdz2)
    assert_contains "stops" "STOPPED" "${out}"
    assert_contains "…naming the disk under it" "/dev/sdz2" "${out}"
    assert_eq "…before the first write" "0" "$(grep -c 'RAN:' <<< "${out}" || true)"
    assert_eq "without encryption the name does not matter" "0" "$(grep -c STOPPED <<< "$(_busy /dev/sdz2 no)" || true)"
else
    echo "  SKIP: no device-mapper on this machine"
fi

echo ""
echo "=== The root of another attempt is still mounted (void#48) ==="
# _with_mounted <what is mounted> <function>
_with_mounted() {
    (
        DRY_RUN=0 MOUNTPOINT=/nonexistent-target ROOT_PARTITION=/dev/new2 ESP_PARTITION=/dev/new1 FILESYSTEM=ext4 SWAP_TYPE=zram
        LUKS_ENABLED=no FOUND="$1"
        mkdir() { :; }; mountpoint() { [[ -n "${FOUND}" ]]; }; findmnt() { if [[ "$*" == *PROPAGATION* ]]; then echo "${SHARED:-private}"; return; fi; [[ -n "${FOUND}" ]] && echo "${FOUND}"; }
        try() { echo "RAN: ${*:2}"; }; cryptsetup() { return 4; }
        unmount_filesystems() { echo "RAN: unmount"; FOUND="${STAYS:-}"; }
        "$2"
    ) 2>/dev/null || echo "STOPPED"
}
assert_eq "it is not taken for the new root" "STOPPED" "$(_with_mounted '/dev/old2[/@]' mount_filesystems)"
assert_eq "our own is fine" "" "$(_with_mounted '/dev/new2[/@]' mount_filesystems)"
assert_eq "…and kept out of other namespaces, with what is below it" "--make-rprivate /nonexistent-target" \
    "$(mount() { echo "$*" >&3; }; { _with_mounted '/dev/new2[/@]' mount_filesystems; } 3>&1 | head -1)"
# Cut off with the ESP mounted, services of the live medium would keep a copy of that for ever:
# measured with two namespaces
assert_eq "…and so is an ESP that was there" "umount /nonexistent-target/boot/efi" \
    "$(mount() { echo "$*" >&3; }; umount() { echo "umount $*" >&3; }; { SHARED=shared _with_mounted '/dev/new2[/@]' mount_filesystems; } 3>&1 | head -1)"
assert_eq "before partitioning it is unmounted" "RAN: unmount" "$(_with_mounted /dev/old2 release_mountpoint)"
assert_eq "…or the installation stops" "RAN: unmount STOPPED" "$(STAYS=/dev/old2 _with_mounted /dev/old2 release_mountpoint | paste -sd' ' -)"
assert_eq "nothing mounted: nothing to do" "" "$(_with_mounted '' release_mountpoint)"

echo ""
echo "=== The kernel has to know the new table ==="
SYS="$(mktemp -d)"
# _sees <"start size" of sda2 in sysfs> <sector size> [type of sda2]
_sees() {
    (
        SYSFS_BLOCK="${SYS}" TARGET_DISK=/dev/sda F=$(( $2 / 512 )) SEC="$2" TYPE="${3:-83}"
        rm -rf "${SYS:?}"/*; command mkdir -p "${SYS}/sda1" "${SYS}/sda2"
        echo 2048 > "${SYS}/sda1/start"; echo 1048576 > "${SYS}/sda1/size"
        if [[ -n "$1" ]]; then echo "${1% *}" > "${SYS}/sda2/start"; echo "${1#* }" > "${SYS}/sda2/size"; fi
        sfdisk() {
            printf 'label: dos\nunit: sectors\nsector-size: %s\n\n' "${SEC}"
            printf '/dev/sda%s : start= %8s, size= %8s, type=%s\n' 1 $(( 2048 / F )) $(( 1048576 / F )) c 2 $(( 1050624 / F )) $(( 8192 / F )) "${TYPE}"
        }
        _kernel_sees_table && echo current || echo old
    )
}
assert_eq "new boundaries" "current" "$(_sees '1050624 8192' 512)"
assert_eq "disk with 4096-byte sectors" "current" "$(_sees '1050624 8192' 4096)"
assert_eq "a node of the same name, but the old boundaries" "old" "$(_sees '1050624 999' 512)"
assert_eq "the partition is not there yet" "old" "$(_sees '' 512)"
# The kernel shows an extended partition as two sectors, whatever its size
assert_eq "extended partition on an MBR disk" "current" "$(_sees '1050624 2' 512 5)"
rm -rf "${SYS}"

echo ""
echo "=== Unmounting at the end ==="
out=$(
    DRY_RUN=0 SWAP_TYPE=file LUKS_ENABLED=yes MOUNTPOINT=/nonexistent-target
    swap_is_active() { [[ "$1" == /nonexistent-target/var/swapfile ]]; }
    findmnt() { echo '/dev/mapper/other[/@]'; }
    cryptsetup() { [[ "$1" == status ]] && echo '  device: /dev/sdz2'; }
    swapoff() { echo "swapoff $1"; }; luks_close() { echo "close $1"; }
    unmount_filesystems 2>/dev/null | paste -sd'|' -
)
assert_eq "the swap file goes off first, then the container that was mounted is closed" \
    "swapoff /nonexistent-target/var/swapfile|close other" "${out}"
assert_eq "…also the one in its own btrfs subvolume" "swapoff /nonexistent-target/var/swap/swapfile" "$(
    DRY_RUN=0 SWAP_TYPE=file LUKS_ENABLED=no MOUNTPOINT=/nonexistent-target
    swap_is_active() { [[ "$1" == /nonexistent-target/var/swap/swapfile ]]; }; findmnt() { :; }
    swapoff() { echo "swapoff $1"; }; unmount_filesystems 2>/dev/null | grep swapoff)"
# _closed <what our name is on> — a plain root was mounted, the config says LUKS on /dev/sdz2
_closed() {
    (
        DRY_RUN=0 SWAP_TYPE=zram LUKS_ENABLED=yes LUKS_NAME=ours LUKS_PARTITION=/dev/sdz2 MOUNTPOINT=/nonexistent-target
        swap_is_active() { return 1; }; findmnt() { echo /dev/sdq2; }
        eval "cryptsetup() { [[ \"\$1\" == status ]] && echo '  device: $1'; }"
        luks_close() { echo "close ${1:-by name}"; }
        unmount_filesystems 2>/dev/null
    )
}
assert_eq "our own container is closed" "close by name" "$(_closed /dev/sdz2)"
assert_eq "one of the same name on another disk is not" "" "$(_closed /dev/other3)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
