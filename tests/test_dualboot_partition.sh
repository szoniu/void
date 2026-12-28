#!/usr/bin/env bash
# tests/test_dualboot_partition.sh — dual-boot formats only the partition it created
#
# Runs the real disk_execute_plan and the real sfdisk, but on an image FILE.
# Everything else that writes is a stub that only records its arguments, so no
# block device is ever touched.
set -euo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export TUI_DIR="${SCRIPT_DIR}/tui"
export LOG_FILE="${TEST_TMPDIR}/test.log"
export DRY_RUN=1
export NON_INTERACTIVE=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/resume.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/disk.sh"
source "${TUI_DIR}/disk_select.sh"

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

SFDISK="$(PATH="${PATH}:/usr/sbin:/sbin" command -v sfdisk || true)"
if [[ -z "${SFDISK}" ]]; then
    echo "  FAIL: sfdisk (util-linux) is required by this test"
    exit 1
fi

# --- Stubs ------------------------------------------------------------------

# Destructive commands run as `bash -c "<cmd>"`, so they have to be shadowed
# through PATH — shell functions would not reach them.
STUBS="${TEST_TMPDIR}/bin"
DONE="${TEST_TMPDIR}/done"
mkdir -p "${STUBS}"
for _cmd in mkfs.ext4 mkfs.btrfs mkfs.xfs mkfs.vfat mkswap cryptsetup partprobe udevadm e2fsck resize2fs; do
    printf '#!/bin/sh\necho "%s $*" >> "%s"\n' "${_cmd}" "${DONE}" > "${STUBS}/${_cmd}"
done
printf '#!/bin/sh\necho 512\n' > "${STUBS}/blockdev"   # sector size
# sfdisk is real unless a scenario asks for a failure
cat > "${STUBS}/sfdisk" <<STUB
#!/usr/bin/env bash
case "\${SFDISK_MODE:-real} \$*" in
    "unreadable "*--dump*) exit 1 ;;
    "nothing "*--append*)  cat >/dev/null; exit 0 ;;
    "two "*--append*)      printf 'size=12GiB\nsize=12GiB\n' | "${SFDISK}" -q --append --force --no-reread "\${!#}"; exit ;;
esac
exec "${SFDISK}" "\$@"
STUB
chmod +x "${STUBS}"/*
export PATH="${STUBS}:${PATH}"

# The kernel learns the new table from partprobe — unless a scenario says that
# something keeps the disk busy.
export SYSFS_BLOCK="${TEST_TMPDIR}/sys"
cat > "${STUBS}/partprobe" <<STUB
#!/usr/bin/env bash
[[ -z "\${KERNEL_BUSY:-}" ]] || exit 1
rm -rf "${SYSFS_BLOCK}"
echo "\$(basename "\$0")" >> "${TEST_TMPDIR}/reread"
"${SFDISK}" --dump "\${!#}" | sed -n 's|^\([^ ]*\) *: *start= *\([0-9]*\), *size= *\([0-9]*\).*|\1 \2 \3|p' | \
while read -r part start size; do
    mkdir -p "${SYSFS_BLOCK}/\${part##*/}"
    echo "\${start}" > "${SYSFS_BLOCK}/\${part##*/}/start"
    echo "\${size}" > "${SYSFS_BLOCK}/\${part##*/}/size"
done
STUB
# partx does the same, for the case when partprobe refuses because the ESP is mounted
sed 's|^\[\[ -z.*|[[ -z "\${KERNEL_BUSY:-}" ]] \|\| exit 1|' "${STUBS}/partprobe" > "${STUBS}/partx"
sed -i 's|^\[\[ -z.*|[[ -z "\${KERNEL_BUSY:-}\${ESP_MOUNTED:-}" ]] \|\| exit 1|' "${STUBS}/partprobe"
printf '#!/bin/sh\n[ "$1" = --getss ] && { echo 512; exit 0; }\n[ -z "${KERNEL_BUSY:-}${ESP_MOUNTED:-}" ] || { echo "blockdev: ioctl error on BLKRRPART: Device or resource busy" >&2; exit 1; }\n' > "${STUBS}/blockdev"
chmod +x "${STUBS}"/*
cleanup_target_disk() { :; }
wait_for_block_device() { return 0; }
sleep() { :; }
disk_get_partition_used_mib() { echo 1000; }
# A stale signature left in the freed space; must not decide anything
blkid() { [[ -n "${STALE_SIGNATURE:-}" ]] && echo "${STALE_SIGNATURE}"; return 0; }
# The kernel's view. udev re-reads the table on its own, and for a moment some
# partitions are missing: the first list here lacks the last one.
lsblk() {
    if [[ "$1" == -nsrpo ]]; then echo "${WHOLE_DISK:-${TARGET_DISK}} disk"; return 0; fi
    local table
    table="$("${SFDISK}" --dump "${TARGET_DISK}" \
        | awk -v i="${TARGET_DISK}" 'index($1, i) == 1 { print $1, "part" }')"
    if [[ -e "${TEST_TMPDIR}/kernel-ready" ]]; then
        printf '%s\n' "${table}"
    else
        : > "${TEST_TMPDIR}/kernel-ready"
        sed '$d' <<< "${table}"
    fi
}

# _disk <layout> — a 60 GiB image:
#   hole    partitions 1, 2, 4, free space where 3 used to be
#   tight   the same, but the free space is only 1 GiB
#   holes   free areas of 8 and 6 GiB
#   dense   partitions 1, 2, free space after them
#   full    partitions 1, 3, no free space (3 is to be shrunk)
_disk() {
    TARGET_DISK="${TEST_TMPDIR}/dysk"
    rm -f "${TARGET_DISK}" "${TEST_TMPDIR}/kernel-ready"; truncate -s 60G "${TARGET_DISK}"
    local layout='label: gpt\nstart=1MiB, size=512MiB, name=ESP\n' gone=""
    case "$1" in
        hole)  layout+='size=20GiB\nsize=15GiB, name=deleted\nsize=10GiB, name=someone-else\n'; gone=3 ;;
        tight) layout+='size=20GiB\nsize=1GiB, name=deleted\nname=someone-else\n'; gone=3 ;;
        holes) layout+='start=8705MiB, size=10GiB\nstart=25089MiB\n' ;;
        dense) layout+='size=20GiB\n' ;;
        full)  layout+='size=100MiB, name=deleted\nname=someone-else\n'; gone=2 ;;
    esac
    printf '%b' "${layout}" | "${SFDISK}" -q "${TARGET_DISK}"
    if [[ -n "${gone}" ]]; then "${SFDISK}" -q --delete "${TARGET_DISK}" "${gone}"; fi
}

# _run <layout> — real plan and real execution in a subshell. Prints what was
# formatted (paths relative to the image), then the final ROOT_PARTITION.
_run() {
    : > "${DONE}"
    (
        _disk "$1"
        unset ROOT_PARTITION LUKS_PARTITION SWAP_PARTITION BOOT_PARTITION SHRINK_PARTITION
        PARTITION_SCHEME=dual-boot ESP_PARTITION="${TARGET_DISK}1" ESP_REUSE=yes
        FILESYSTEM="${FS:-ext4}" SWAP_TYPE=none DISK_ACTIONS=() DISK_STDIN=() DRY_RUN=0
        if [[ "$1" == full ]]; then
            SHRINK_PARTITION="${TARGET_DISK}3" SHRINK_PARTITION_FSTYPE=ext4 SHRINK_NEW_SIZE_MIB=30000
        fi
        LUKS_ENABLED=no; if [[ -n "${LUKS:-}" ]]; then LUKS_ENABLED=yes; fi
        _LUKS_PASSPHRASE=test-passphrase LUKS_KEYFILE_STAGE="${TEST_TMPDIR}/key"
        rm -f "${LUKS_KEYFILE_STAGE}"
        # Not cryptroot: the machine running this test may have one
        LUKS_NAME=test-container
        disk_execute_plan > "${TEST_TMPDIR}/out" 2>&1
        echo "ROOT=${ROOT_PARTITION:-} LUKS=${LUKS_PARTITION:-}" >> "${DONE}"
    ) || echo "ABORTED" >> "${DONE}"
    sed "s|${TEST_TMPDIR}/||g" "${DONE}" | awk '
        /^mkfs/                 { print $1, $NF }
        /^cryptsetup/           { for (i = 3; i <= NF; i++) if ($i ~ /^dysk/) print $2, $i }
        /^ROOT=/ || /^ABORTED/  { print }' | paste -sd'|' -
}
# _refused <text> — did the last run say why, and is the table as it was?
_refused() {
    if grep -qF "$1" "${TEST_TMPDIR}/out"; then echo -n "said why"; else tail -3 "${TEST_TMPDIR}/out"; fi
    echo ", partitions: $("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | grep -c "^${TEST_TMPDIR}/dysk")"
}

# ---------------------------------------------------------------------------
echo "=== Dual-boot: a hole in the partition numbering ==="

# sfdisk --append reuses the first free NUMBER. With partitions 1, 2, 4 the new
# one is 3; "number of partitions + 1" and "last line of the dump" are both 4,
# which is somebody else's data.
assert_eq "partitions 1,2,4: only the new partition 3 is formatted" \
    "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(_run hole)"
assert_eq "same with btrfs" \
    "mkfs.btrfs dysk3|ROOT=dysk3 LUKS=" "$(FS=btrfs _run hole)"
assert_eq "partitions 1,2: the new partition is 3" \
    "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(_run dense)"
assert_eq "partition 3 shrunk first: the new partition is 2" \
    "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "$(_run full)"
assert_eq "and 3 has the requested size" "$(( 30000 * 2048 ))" \
    "$("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's|.*/dysk3 :.*size= *\([0-9]*\).*|\1|p')"

# ---------------------------------------------------------------------------
echo "=== Dual-boot with LUKS: the container goes on the new partition ==="

_luks_ok="luksFormat dysk3|luksOpen dysk3|luksAddKey dysk3|mkfs.ext4 /dev/mapper/test-container|ROOT=/dev/mapper/test-container LUKS=dysk3"
assert_eq "partitions 1,2,4: container on 3, mkfs inside it" "${_luks_ok}" "$(LUKS=1 _run hole)"
# The freed space can still hold the header of a deleted container. A partition
# created a moment ago has nothing worth opening.
assert_eq "an old LUKS header in the free space does not skip luksFormat" "${_luks_ok}" \
    "$(LUKS=1 STALE_SIGNATURE=crypto_LUKS _run hole)"

# ---------------------------------------------------------------------------
echo "=== Dual-boot: refuse before formatting when the result is unclear ==="

# The kernel stub first hides partition 4 and then shows it. Taken from the
# kernel instead of the disk, that would look like the newly created one.
assert_eq "sfdisk created nothing: abort, nothing formatted" "ABORTED" "$(SFDISK_MODE=nothing _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "found 0")"
assert_eq "two new partitions: abort, nothing formatted" "ABORTED" "$(SFDISK_MODE=two _run dense)"
assert_eq "... with a reason" "said why, partitions: 4" "$(_refused "found 2")"
assert_eq "free space below the minimum: abort before changing the table" "ABORTED" "$(_run tight)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "no partition has been created")"
assert_eq "two free areas do not add up: the larger one counts" "8192" \
    "$(_disk holes; DRY_RUN=0 disk_get_free_space_mib "${TARGET_DISK}")"
assert_eq "unreadable table: abort before changing it" "ABORTED" "$(SFDISK_MODE=unreadable _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "refusing to change it")"
assert_eq "unknown filesystem: abort before changing the table" "ABORTED" "$(FS=reiserfs _run hole)"
assert_eq "... with a reason" "said why, partitions: 3" "$(_refused "Unsupported FILESYSTEM")"

# A partition node proves nothing: it may be the one from the OLD table
assert_eq "the kernel keeps the old table: abort, nothing formatted" "ABORTED" "$(KERNEL_BUSY=1 _run hole)"
assert_eq "... with a reason" "said why, partitions: 4" "$(_refused "still uses the old one")"

# The shared ESP is usually mounted, and then the table cannot be re-read as a whole
assert_eq "a mounted ESP does not stop it: partx adds the partition" \
    "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(ESP_MOUNTED=1 _run hole)"
assert_eq "... nor shrinking, which writes the table twice" \
    "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "$(ESP_MOUNTED=1 _run full)"
# The number of the partition goes to sfdisk together with TARGET_DISK
assert_eq "partition to shrink on another disk: abort" "ABORTED" "$(WHOLE_DISK=/dev/other _run full)"
assert_eq "... before anything is changed" "said why, partitions: 2" "$(_refused "is not on")"

# ---------------------------------------------------------------------------
echo "=== Dual-boot: the plan never names a guessed partition ==="

_plan() {
    (
        _disk hole
        unset ROOT_PARTITION SHRINK_PARTITION
        PARTITION_SCHEME=dual-boot ESP_PARTITION="${TARGET_DISK}1" FILESYSTEM=ext4
        disk_plan_dualboot >/dev/null 2>&1
        echo "actions=${#DISK_ACTIONS[@]} root=[${ROOT_PARTITION:-}]"
    )
}
assert_eq "only sfdisk is planned, the partition is still unknown" "actions=1 root=[]" "$(_plan)"

# ---------------------------------------------------------------------------
echo "=== Wizard: an earlier choice does not survive a second pass ==="

# Answers are read in order from the arguments. The first pass picks an existing
# partition with an OS on it and does NOT confirm with ERASE; the second pass
# asks for a new partition. The refused partition must not be formatted.
_wizard() {
    (
        ANSWERS="${TEST_TMPDIR}/answers"
        printf '%s\n' "$@" > "${ANSWERS}"
        _next() { head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
        dialog_menu() { _next; }
        dialog_inputbox() { _next; }
        dialog_msgbox() { :; }
        dialog_yesno() { return 0; }
        _get_partition_info_for_dialog() {
            part_items=(/dev/dysk2 "windows"); declare -gA DANGEROUS_PARTITIONS=([/dev/dysk2]=Windows)
        }
        disk_get_free_space_mib() { echo "${FREE:-999999}"; }
        _shrink_wizard() { return 1; }
        AVAILABLE_DISKS=("dysk|60G|test|sata") ESP_PARTITIONS=(/dev/dysk1)
        WINDOWS_DETECTED=1 WINDOWS_ESP=/dev/dysk1
        # Left over from an earlier pass over another disk
        LUKS_PARTITION=/dev/other8 SWAP_PARTITION=/dev/other9
        SHRINK_PARTITION=/dev/other7 SHRINK_PARTITION_FSTYPE=ntfs SHRINK_NEW_SIZE_MIB=100
        _LUKS_PASSPHRASE="${UNLOCKED_WITH:-}"
        # The disk under a partition
        lsblk() { if [[ "$1" == -nsrpo ]]; then echo "$(_partition_to_disk "${*: -1}") disk"; fi; }
        resume_remember
        SWAP_PARTITION=/dev/preset9 PARTITION_SCHEME=manual    # what a preset may bring in
        screen_disk_select >/dev/null 2>&1 || true
        rc=0; screen_disk_select >/dev/null 2>&1 || rc=$?
        left=""
        for var in ROOT_PARTITION LUKS_PARTITION SWAP_PARTITION SHRINK_PARTITION SHRINK_PARTITION_FSTYPE \
                   SHRINK_NEW_SIZE_MIB; do
            left+="${!var:+ ${var}=${!var}}"
        done
        echo "rc=${rc}${left}${_LUKS_PASSPHRASE:+ passphrase}"
    )
}
assert_eq "ERASE refused, then 'new': nothing left over" "rc=0" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 no /dev/dysk dual-boot new)"
assert_eq "an existing partition confirmed with ERASE is kept" "rc=0 ROOT_PARTITION=/dev/dysk2" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 no /dev/dysk dual-boot existing /dev/dysk2 ERASE)"
assert_eq "dual-boot, then the whole disk: nothing left over" "rc=0" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 ERASE /dev/dysk auto ERASE)"

# An existing container used to be opened, so a wrong passphrase saved it by luck.
# Now it is formatted like anything else — after typing ERASE.
_dangerous() {
    (
        lsblk() { printf '%s\n' "dysk 60G" "dysk1 1G vfat" "dysk2 20G crypto_LUKS" "dysk3 20G ext4 dane"; }
        declare -A DETECTED_OSES=(); declare -a part_items=()
        _get_partition_info_for_dialog /dev/dysk /dev/dysk1
        echo "${!DANGEROUS_PARTITIONS[*]}"
    )
}
assert_eq "an encrypted partition takes typing ERASE" "/dev/dysk2" "$(_dangerous)"

# ---------------------------------------------------------------------------
echo "=== Wizard opened by --resume (void#48) ==="

# The disk is the only question: its partitions are there already. Each pass reads
# one answer, so a scheme question would take "/dev/dysk" for a scheme.
_kept="rc=0 ROOT_PARTITION=/dev/dysk5 LUKS_PARTITION=/dev/other8 SWAP_PARTITION=/dev/other9"
assert_eq "the disk it was found on: goes on with that partition, asks for no scheme" "${_kept}" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 _wizard /dev/dysk /dev/dysk)"
assert_eq "... and does not ask to shrink anything" "${_kept}" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 FREE=0 _wizard /dev/dysk /dev/dysk)"
assert_eq "another disk: nothing of the old installation is left" "rc=0" \
    "$(RESUME_FOUND_PARTITION=/dev/stary5 _wizard /dev/dysk dual-boot new /dev/dysk dual-boot new)"
assert_eq "... nor the passphrase it was unlocked with" "rc=0" \
    "$(RESUME_FOUND_PARTITION=/dev/stary5 UNLOCKED_WITH=old _wizard /dev/dysk dual-boot new /dev/dysk dual-boot new)"
assert_eq "another disk by mistake, then the right one: still resumes" "${_kept}" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 _wizard /dev/inny auto /dev/dysk)"

# _screen <answers...> — one pass; prints the questions, then the result
_screen() {
    (
        ANSWERS="${TEST_TMPDIR}/answers"; printf '%s\n' "$@" > "${ANSWERS}"; : > "${TEST_TMPDIR}/said"
        _next() { head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
        dialog_menu() { echo "menu:$1" >> "${TEST_TMPDIR}/said"; [[ "$1" != *ESP* ]] || printf '%s\n' "${@:2}" > "${TEST_TMPDIR}/esps"; _next; }
        dialog_inputbox() { echo "type:$1" >> "${TEST_TMPDIR}/said"; _next; }
        dialog_msgbox() { echo "box:$1" >> "${TEST_TMPDIR}/said"; }
        dialog_yesno() { echo "ask:$1" >> "${TEST_TMPDIR}/said"; }
        lsblk() {
            case "$*" in
                -nsrpo*) case "${*: -1}" in /dev/mapper/*) echo "/dev/dysk disk" ;; *) echo "$(_partition_to_disk "${*: -1}") disk" ;; esac ;;
                "-lnpo PATH,FSTYPE "*) printf '%b' "${FSTYPES:-}" ;;
            esac
        }
        AVAILABLE_DISKS=("dysk|60G|test|sata") LINUX_DETECTED=1 RESUME_FSTAB="${FSTAB:-}"
        declare -gA DETECTED_OSES=(); if [[ -n "${OS_ON:-}" ]]; then DETECTED_OSES["${OS_ON}"]="Void Linux"; fi
        read -ra ESP_PARTITIONS <<< "${ESPS:-}"; unset ESP_PARTITION PARTITION_SCHEME ESP_REUSE
        disk_get_free_space_mib() { echo 999999; }
        resume_remember
        rc=0; screen_disk_select >/dev/null 2>&1 || rc=$?
        echo "$(paste -sd'|' "${TEST_TMPDIR}/said") => rc=${rc} ${PARTITION_SCHEME:-} esp=${ESP_PARTITION:-} root=${ROOT_PARTITION:-}"
    )
}
echo "=== Erasing a whole disk: ERASE for what cannot be looked into ==="
_erase="menu:Select Target Disk|menu:Partition Scheme|box:WARNING: Existing Operating Systems|type:Confirm Destruction => rc=0 auto esp= root="
assert_eq "a closed container" "${_erase}" "$(FSTYPES='/dev/dysk1 vfat\n/dev/dysk2 crypto_LUKS\n' _screen /dev/dysk auto ERASE)"
assert_eq "a system in an open one" "${_erase}" "$(OS_ON=/dev/mapper/cryptroot _screen /dev/dysk auto ERASE)"
assert_eq "LVM" "${_erase}" "$(FSTYPES='/dev/dysk2 LVM2_member\n' _screen /dev/dysk auto ERASE)"
_plain="menu:Select Target Disk|menu:Partition Scheme|ask:WARNING: Data Destruction => rc=0 auto esp= root="
assert_eq "a system on another disk is not an obstacle" "${_plain}" "$(OS_ON=/dev/dyska2 _screen /dev/dysk auto)"
assert_eq "dual-boot without any ESP: auto, with the question of auto" \
    "menu:Select Target Disk|menu:Partition Scheme|box:No ESP Found|box:WARNING: Existing Operating Systems|type:Confirm Destruction => rc=0 auto esp= root=" \
    "$(OS_ON=/dev/dysk2 _screen /dev/dysk dual-boot ERASE)"

echo "=== The ESP of an installation being continued, and of one being left ==="
assert_eq "the only ESP of the disk is taken when nothing says which" \
    "menu:Select Target Disk|box:Resuming => rc=0 auto esp=/dev/dysk1 root=/dev/dysk5" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 ESPS="/dev/dysk1 /dev/inny1" _screen /dev/dysk)"
assert_eq "fstab names one that is not connected: not replaced by another" \
    "menu:Select Target Disk|box:ESP Not Connected => rc=1  esp= root=/dev/dysk5" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 ESPS=/dev/dysk1 FSTAB='UUID=GONE /boot/efi vfat x 0 2' _screen /dev/dysk)"
assert_eq "an ESP on another disk means dual-boot" \
    "menu:Select Target Disk|menu:Which ESP Does This Installation Use? => rc=0 dual-boot esp=/dev/inny1 root=/dev/dysk5" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 ESPS=/dev/inny1 _screen /dev/dysk /dev/inny1 | sed 's/|box:Resuming//')"
# The old disk was promised to stay as it is, so its ESP is never taken silently
out=$(RESUME_FOUND_PARTITION=/dev/stary5 WINDOWS_ESP=/dev/stary1 ESPS="/dev/stary1 /dev/dysk1" _screen /dev/dysk dual-boot /dev/dysk1 new)
assert_eq "another disk chosen, Windows ESP on the old one: asks which" "1" "$(grep -c 'menu:Select ESP' <<< "${out}" || true)"
assert_eq "... and says what would happen" "1" "$(grep -c 'INTERRUPTED installation will be replaced' "${TEST_TMPDIR}/esps" || true)"
assert_eq "Windows ESP elsewhere is still taken without a question" "0" \
    "$(grep -c 'menu:Select ESP' <<< "$(WINDOWS_ESP=/dev/dysk1 ESPS=/dev/dysk1 _screen /dev/dysk dual-boot new)" || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
