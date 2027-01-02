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
source "${LIB_DIR}/hardware.sh"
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
printf '[ -z "$RESIZE_FAILS" ] || exit 1\n' >> "${STUBS}/resize2fs"
printf 'case "$ADDKEY_FAILS $*" in "1 luksAddKey"*) exit 1 ;; esac\n' >> "${STUBS}/cryptsetup"
printf 'exit "${E2FSCK_SAYS:-0}"\n' >> "${STUBS}/e2fsck"
printf '[ -z "$MKFS_FAILS" ] || exit 1\n' >> "${STUBS}/mkfs.ext4"
# Smaller after resize2fs, unless a scenario says that it did less than it was asked for
printf '#!/bin/sh\necho "Block count:              ${EXT4_BLOCKS:-7680000}"\necho "Block size:               4096"\n' > "${STUBS}/dumpe2fs"
cat > "${STUBS}/ntfsresize" <<STUB
#!/bin/sh
echo "ntfsresize \$*" >> "${DONE}"
case "\$*" in *--info*) echo "Current volume size: \${NTFS_BYTES:-30000000000} bytes (30000 MB)" ;; esac
STUB
chmod +x "${STUBS}/ntfsresize"
# A btrfs on two disks, this partition being the second device of it
cat > "${STUBS}/btrfs" <<STUB
#!/bin/sh
case "\$*" in
    "filesystem show"*) printf 'Label: none  uuid: 1\n\tTotal devices 2 FS bytes used 1\n\tdevid    1 size 99999997952 used 1 path /dev/elsewhere1\n\tdevid    2 size %s used 1 path %s\n' "\${BTRFS_BYTES:-31457280000}" "${TEST_TMPDIR}/dysk3" ;;
    "filesystem resize"*) echo "btrfs \$3" >> "${DONE}" ;;
esac
STUB
printf '#!/bin/sh\nexit 0\n' | tee "${STUBS}/mount" > "${STUBS}/umount"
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
printf '#!/bin/sh\n[ "$1" = --getss ] && { echo 512; exit 0; }\ncase "$1" in --getro) echo 0; exit 0 ;; --setro|--setrw) exit 0 ;; esac\n[ -z "${KERNEL_BUSY:-}${ESP_MOUNTED:-}" ] || { echo "blockdev: ioctl error on BLKRRPART: Device or resource busy" >&2; exit 1; }\n' > "${STUBS}/blockdev"
chmod +x "${STUBS}"/*
cleanup_target_disk() { : > "${TEST_TMPDIR}/let-go"; }
wait_for_block_device() { return 0; }
sleep() { :; }
disk_get_partition_used_mib() { echo 1000; }
# A stale signature left in the freed space; must not decide anything
blkid() { [[ -n "${STALE_SIGNATURE:-}" ]] && echo "${STALE_SIGNATURE}"; return 0; }
# The kernel's view. udev re-reads the table on its own, and for a moment some
# partitions are missing: the first list here lacks the last one.
lsblk() {
    if [[ "$1" == -nsrpo ]]; then echo "${WHOLE_DISK:-${TARGET_DISK}} disk"; return 0; fi
    if [[ "$1 $2" == "-bno SIZE" ]]; then
        "${SFDISK}" --dump "${TARGET_DISK}" | sed -n "s|^$3 *: start= *[0-9]*, size= *\([0-9]*\).*|\1|p" | awk '{ print $1 * 512 }'; return 0
    fi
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
#   mbr3    MBR, three primary partitions and an extended one with 24 GiB free inside;
#           more is free after it, but there is no place in the table
#   mbr4    MBR, four primary partitions
#   mbr     an MBR disk with free areas of 1, 2 and 38 GiB, in that order
_disk() {
    _layout "$1"
    KERNEL_BUSY="" ESP_MOUNTED="" partx --update "${TARGET_DISK}"     # the kernel knows this table
}
_layout() {
    TARGET_DISK="${TEST_TMPDIR}/dysk"
    rm -f "${TARGET_DISK}" "${TEST_TMPDIR}/kernel-ready"; truncate -s 60G "${TARGET_DISK}"
    if [[ "$1" == mbr ]]; then
        printf 'label: dos\nstart=1MiB, size=512MiB\nstart=1537MiB, size=10GiB\nstart=13825MiB, size=8GiB\n' | "${SFDISK}" -q "${TARGET_DISK}"
        return 0
    fi
    if [[ "$1" == mbr3 ]]; then
        printf 'label: dos\nstart=1MiB, size=512MiB\nsize=512MiB\nsize=512MiB\nsize=25001MiB, type=5\nsize=1GiB\n' | "${SFDISK}" -q "${TARGET_DISK}"
        return 0
    fi
    if [[ "$1" == mbr4 ]]; then
        printf 'label: dos\nstart=1MiB, size=512MiB\nsize=512MiB\nsize=512MiB\nsize=25GiB\n' | "${SFDISK}" -q "${TARGET_DISK}"
        return 0
    fi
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
    : > "${DONE}"; rm -f "${TEST_TMPDIR}/let-go"
    (
        _disk "$1"
        if [[ -n "${KERNEL_STALE:-}" ]]; then echo 4096 > "${SYSFS_BLOCK}/dysk3/start"; fi
        unset ROOT_PARTITION LUKS_PARTITION SWAP_PARTITION BOOT_PARTITION SHRINK_PARTITION ROOT_SIZE_MIB
        if [[ -n "${SIZE:-}" ]]; then ROOT_SIZE_MIB="${SIZE}"; fi
        PARTITION_SCHEME=dual-boot ESP_PARTITION="${TARGET_DISK}1" ESP_REUSE=yes
        FILESYSTEM="${FS:-ext4}" SWAP_TYPE=none DISK_ACTIONS=() DISK_STDIN=() DRY_RUN=0
        if [[ "$1" == full ]]; then
            SHRINK_PARTITION="${TARGET_DISK}3" SHRINK_PARTITION_FSTYPE="${SHRINK_FS:-ext4}" SHRINK_NEW_SIZE_MIB=30000
        fi
        if [[ -n "${SHRINK:-}" ]]; then
            SHRINK_PARTITION="${TARGET_DISK}${SHRINK}" SHRINK_PARTITION_FSTYPE=ext4 SHRINK_NEW_SIZE_MIB=5000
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

# On an MBR disk sfdisk takes the first area that is free, not the largest, and it
# does not know the GPT type: the partition got type 0, "empty".
assert_eq "MBR: the largest free area, whichever comes first" "mkfs.ext4 dysk4|ROOT=dysk4 LUKS=" "$(_run mbr)"
assert_eq "... all of it, as a Linux partition" "start=22017MiB size=39423MiB type=83" \
    "$("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's|.*/dysk4 : start= *\([0-9]*\), size= *\([0-9]*\), type=\(.*\)|\1 \2 \3|p' | awk '{ printf "start=%dMiB size=%dMiB type=%s", $1/2048, $2/2048, $3 }')"

assert_eq "MBR with four places taken: inside the extended partition" "mkfs.ext4 dysk6|ROOT=dysk6 LUKS=" "$(_run mbr3)"
assert_eq "... up to its very end, whatever the number of the last sector looks like" "3145729 54349824" \
    "$(_disk mbr3 >/dev/null; _mbr_room "${TARGET_DISK}" | awk '{ print $1 - 2047, $2 }')"
assert_eq "MBR with four places taken and no extended one: stop" "ABORTED" "$(_run mbr4)"
assert_eq "... before anything is changed" "said why, partitions: 4" "$(_refused "all four places taken")"
assert_eq "... also before shrinking for a partition with no place" "ABORTED" "$(SHRINK=4 _run mbr3)"
assert_eq "... with a reason" "said why, partitions: 5" "$(_refused "could not be used")"

# 1 GiB + 100 sectors free from sector 100: what is left after aligning the start
assert_eq "free space is counted from the aligned start" "1 1023" \
    "$(sfdisk() { printf '%s\n' "Start End Sectors Size" "100 2097251 2097152 1G"; }; _largest_free_area /dev/x)"

# ---------------------------------------------------------------------------
echo "=== Dual-boot: how much of the free space (void#30) ==="

# _table — the partitions of the disk: number, start and size in MiB
_table() { "${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's|.*/dysk\([0-9]*\) : start= *\([0-9]*\), size= *\([0-9]*\).*|\1 \2 \3|p' | awk '{ printf "%s:%d+%d ", $1, $2/2048, $3/2048 }'; }
_disk hole; before="$(_table)"
assert_eq "no size: the whole free area, as before" "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(_run hole)"
assert_eq "... 15 GiB of it" "${before% *} 3:20993+15360 " "$(_table | awk '{ print $1, $2, $4, $3 " " }')"
assert_eq "12 GiB asked for" "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(SIZE=12288 _run hole)"
assert_eq "... 12 GiB taken, the other partitions as they were" "${before% *} 3:20993+12288 " "$(_table | awk '{ print $1, $2, $4, $3 " " }')"
assert_eq "all of it asked for by its size" "mkfs.ext4 dysk3|ROOT=dysk3 LUKS=" "$(SIZE=15360 _run hole)"
assert_eq "... gives all of it" "15360" "$(_table | sed 's/.*3:[0-9]*+\([0-9]*\).*/\1/')"
_area=$(_disk mbr3 >/dev/null; _largest_free_area "${TARGET_DISK}")
assert_eq "all of the room inside an extended partition" "mkfs.ext4 dysk6|ROOT=dysk6 LUKS=" "$(SIZE=${_area##* } _run mbr3)"
assert_eq "a part of it" "mkfs.ext4 dysk6|ROOT=dysk6 LUKS=" "$(SIZE=12288 _run mbr3)"
assert_eq "... of that size" "12288" "$(_table | sed 's/.*6:[0-9]*+\([0-9]*\).*/\1/')"
assert_eq "the same on an MBR disk" "mkfs.ext4 dysk4|ROOT=dysk4 LUKS=" "$(SIZE=20480 _run mbr)"
assert_eq "... the size and the type" "20480 83" \
    "$("${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's|.*/dysk4 : start= *[0-9]*, size= *\([0-9]*\), type=\(.*\)|\1 \2|p' | awk '{ print $1/2048, $2 }')"
assert_eq "with LUKS the container has that size" "luksFormat dysk3" "$(SIZE=12288 LUKS=1 _run hole | cut -d'|' -f1)"
assert_eq "... really" "12288" "$(_table | sed 's/.*3:[0-9]*+\([0-9]*\).*/\1/')"
assert_eq "more than there is: abort" "ABORTED" "$(SIZE=15361 _run hole)"
assert_eq "... before anything is changed" "said why, partitions: 3" "$(_refused "nothing has been changed")"
# Shrinking is somebody else's partition: what can never fit stops before that
assert_eq "more than shrinking can give: abort" "ABORTED" "$(SIZE=50000 _run full)"
assert_eq "... before anything is shrunk" "said why, partitions: 2" "$(_refused "nothing has been changed")"
assert_eq "... the partition has its size" "60826" "$(_table | sed 's/.*3:[0-9]*+\([0-9]*\).*/\1/')"
assert_eq "...and what it gives does not add up with a free area elsewhere" "ABORTED said why, partitions: 3" \
    "$(SHRINK=2 SIZE=25000 _run hole) $(_refused "nothing has been changed")"
assert_eq "what shrinking gives is enough" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "$(SIZE=20480 _run full)"
assert_eq "... 20 GiB of it" "20480" "$(_table | sed 's/.*2:[0-9]*+\([0-9]*\).*/\1/')"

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
echo "=== Dual-boot: --install again after a failure (void#49) ==="

# _again <layout> <what is on the partition created by the first run> [change in between]
# Two runs with one config file; prints what the second one formatted, then how many
# partitions there are.
_again() {
    (
        : > "${DONE}"
        _disk "$1"
        local on="$2" change="${3:-true}" run
        MOUNTPOINT="${TEST_TMPDIR}/target"
        CONFIG_FILE="${TEST_TMPDIR}/again.conf"
        printf '%s\n' "# my own file" "TARGET_DISK='${TARGET_DISK}'" "PARTITION_SCHEME='dual-boot'" "FILESYSTEM='ext4'" \
            "SWAP_TYPE='none'" "ESP_PARTITION='${TARGET_DISK}1'" "LUKS_ENABLED='${LUKS_ENABLED:-no}'" > "${CONFIG_FILE}"
        # Saved by an editor that does not end the last line
        printf '%s' "USER_FULLNAME='Jan'" >> "${CONFIG_FILE}"; [[ "$1" != full ]] || echo >> "${CONFIG_FILE}"
        ln -sf "${CONFIG_FILE}" "${TEST_TMPDIR}/link.conf"; CONFIG_FILE="${TEST_TMPDIR}/link.conf"
        if [[ "$1" == full ]]; then
            printf '%s\n' "SHRINK_PARTITION='${TARGET_DISK}3'" "SHRINK_PARTITION_FSTYPE='ext4'" "SHRINK_NEW_SIZE_MIB='30000'" >> "${CONFIG_FILE}"
        fi
        LUKS_NAME=test-container _LUKS_PASSPHRASE=x LUKS_KEYFILE_STAGE="${TEST_TMPDIR}/key" DRY_RUN=0
        dd() { [[ "${on}" != unread ]]; }
        blkid() {
            [[ "$*" != *"-s UUID"* ]] || { echo R1; return 0; }
            case "${on}" in
                blank|unread) return 2 ;;
                unclear) return 8 ;;
                table)  return 0 ;;
                luks)   echo crypto_LUKS ;;
                btrfs*) echo btrfs ;;
                *)      echo ext4 ;;
            esac
        }
        # What is there when it gets mounted
        findmnt() { return 1; }
        mount() {
            local root="${*: -1}"
            [[ "${on}" != unreadable ]] || return 32
            mkdir -p "${root}/lost+found" "${root}/boot/efi"
            case "${on}" in
                unfinished) mkdir -p "${root}${CHECKPOINT_DIR_SUFFIX}"; touch "${root}${CHECKPOINT_DIR_SUFFIX}/disks" ;;
                finished)   mkdir -p "${root}${CHECKPOINT_DIR_SUFFIX}"; touch "${root}${CHECKPOINT_DIR_SUFFIX}/"{disks,chroot} ;;
                files)      echo data > "${root}/photo" ;;
                # @ has nothing in it, another subvolume has
                btrfs-data) [[ "$*" == *subvol=@* ]] || { mkdir -p "${root}/@home"; echo data > "${root}/@home/photo"; } ;;
            esac
        }
        umount() { find "${*: -1}" -mindepth 1 -delete; }
        find() { command find "$@"; [[ "${on}" != ioerror || "$*" == *-delete* ]]; }
        for run in 1 2; do
            (
                unset ROOT_PARTITION LUKS_PARTITION SHRINK_PARTITION CREATED_ROOT; DISK_ACTIONS=() DISK_STDIN=()
                _DECLINED_ROOT="${DECLINED:+${TARGET_DISK}${DECLINED}}"
                if [[ -n "${FIRST_BUSY:-}" && ${run} -eq 1 ]]; then export KERNEL_BUSY=1; fi
                config_load "${CONFIG_FILE}" >/dev/null 2>&1
                disk_execute_plan > "${TEST_TMPDIR}/out" 2>&1
                echo "ROOT=${ROOT_PARTITION:-} LUKS=${LUKS_PARTITION:-}" >> "${DONE}"
            ) || echo ABORTED >> "${DONE}"
            [[ ${run} -eq 2 ]] || { : > "${DONE}"; eval "${change}"; }
        done
        cp "${CONFIG_FILE}" "${TEST_TMPDIR}/again.after"
        [[ -L "${CONFIG_FILE}" ]] || echo "LINK REPLACED"
        ( unset USER_FULLNAME; config_load "${CONFIG_FILE}" >/dev/null 2>&1; [[ "${USER_FULLNAME:-}" == Jan || "$1" == full ]] || echo "LAST LINE LOST" )
        sed "s|${TEST_TMPDIR}/||g" "${DONE}" | awk '/^(mkfs|resize2fs|e2fsck)/ { print $1, ($1 == "resize2fs") ? $2 : $NF } /^ROOT=/ || /^ABORTED/ { print }' | paste -sd'|' -
        echo "partitions: $("${SFDISK}" --dump "${TARGET_DISK}" | grep -c "^${TARGET_DISK}")"
    ) | paste -sd'|' -
}
_ours="mkfs.ext4 dysk3|ROOT=dysk3 LUKS=|partitions: 4"
assert_eq "an unfinished installation of ours: its partition is used again" "${_ours}" "$(_again hole unfinished)"
assert_eq "the file of the user is kept, with one line more" "1 1" \
    "$(grep -c '^# my own file' "${TEST_TMPDIR}/again.after") $(grep -c '^CREATED_ROOT=' "${TEST_TMPDIR}/again.after")"
assert_eq "it failed before mkfs: the same" "${_ours}" "$(_again hole blank)"
assert_eq "it failed right after mkfs: the same" "${_ours}" "$(_again hole empty)"
assert_eq "btrfs with empty subvolumes: the same" "${_ours}" "$(_again hole btrfs)"
assert_eq "nothing is shrunk a second time" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=|partitions: 3" "$(_again full unfinished)"
# Everything else stops before anything is changed
for _what in finished files btrfs-data unreadable ioerror unread unclear table luks; do
    assert_eq "${_what}: stop, nothing formatted, nothing created" "ABORTED|partitions: 4" "$(_again hole "${_what}")"
    assert_eq "... and says what to do" "1" "$(grep -c "sfdisk --delete ${TEST_TMPDIR}/dysk 3" "${TEST_TMPDIR}/out" || true)"
done
assert_eq "files, but its own user has just said not to resume it: used again" "${_ours}" "$(DECLINED=3 _again hole files)"
assert_eq "the kernel kept the old table: noted all the same, used the next time" "${_ours}" \
    "$(FIRST_BUSY=1 _again hole blank)"
assert_eq "a partition that cannot be described is not noted as nothing" "HOSTNAME='x' CREATED_ROOT='old'" "$(
    CONFIG_FILE="${TEST_TMPDIR}/note.conf"; printf '%s\n' "HOSTNAME='x'" "CREATED_ROOT='old'" > "${CONFIG_FILE}"; _partition_identity() { :; }
    TARGET_DISK=/dev/x ROOT_PARTITION=/dev/x3 _remember_created_root >/dev/null 2>&1; paste -sd' ' "${CONFIG_FILE}")"
assert_eq "the partition was deleted by hand: a new one, as the first time" "${_ours}" \
    "$(_again hole finished '"${SFDISK}" -q --delete "${TARGET_DISK}" 3')"
# Same number, another partition: never the one from the config
assert_eq "another partition under that number: it is not touched" "mkfs.ext4 dysk5|ROOT=dysk5 LUKS=|partitions: 5" \
    "$(_again hole unfinished '"${SFDISK}" -q --delete "${TARGET_DISK}" 3; printf "size=1GiB\n" | "${SFDISK}" -q --append --force --no-reread "${TARGET_DISK}" >/dev/null')"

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
        # Out of answers is Esc, not an empty answer given for ever
        _next() { [[ -s "${ANSWERS}" ]] || return 1; head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
        dialog_menu() { _next; }
        dialog_inputbox() { echo "$1=$3" >> "${ANSWERS}.asked"; _next; }
        : > "${ANSWERS}.asked"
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
                   SHRINK_NEW_SIZE_MIB ROOT_SIZE_MIB; do
            left+="${!var:+ ${var}=${!var}}"
        done
        echo "rc=${rc}${left}${_LUKS_PASSPHRASE:+ passphrase}"
    )
}
assert_eq "ERASE refused, then 'new': nothing left over" "rc=0" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 no /dev/dysk dual-boot new 999999)"
assert_eq "an existing partition confirmed with ERASE is kept" "rc=0 ROOT_PARTITION=/dev/dysk2" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 no /dev/dysk dual-boot existing /dev/dysk2 ERASE)"
assert_eq "dual-boot, then the whole disk: nothing left over" "rc=0" \
    "$(_wizard /dev/dysk dual-boot existing /dev/dysk2 ERASE /dev/dysk auto ERASE)"

# How much of the free space (void#30). Two passes, as above; the answers of the second count.
_twice() { _wizard /dev/dysk dual-boot new 999999 /dev/dysk dual-boot new "$@"; }
_offered() { sed -n 's/^Size of the Void Partition (MiB)=//p' "${TEST_TMPDIR}/answers.asked" | paste -sd' ' -; }
assert_eq "a smaller size is kept" "rc=0 ROOT_SIZE_MIB=20480" "$(_twice 20480)"
assert_eq "... the whole area is what is offered" "999999 999999" "$(_offered)"
assert_eq "the whole area: no size, sfdisk takes what there is" "rc=0" "$(_twice 999999)"
assert_eq "nonsense, too little, too much: asked again" "rc=0 ROOT_SIZE_MIB=20480" "$(_twice abc 0x10 10239 1000000 20480)"
assert_eq "a size chosen before is offered again" "rc=0 ROOT_SIZE_MIB=30720" "$(_wizard /dev/dysk dual-boot new 20480 /dev/dysk dual-boot new 30720)"
assert_eq "... that one" "999999 20480" "$(_offered)"
assert_eq "... not for another disk" "rc=0 ROOT_SIZE_MIB=30720" "$(_wizard /dev/inny dual-boot new 20480 /dev/dysk dual-boot new 30720)"
assert_eq "... there the whole area is offered" "999999 999999" "$(_offered)"
assert_eq "... and does not survive another scheme" "rc=0" "$(_wizard /dev/dysk dual-boot new 20480 /dev/dysk auto ERASE)"
assert_eq "hardly more than the minimum: no question" "rc=0" "$(FREE=11000 _wizard /dev/dysk dual-boot new /dev/dysk dual-boot new)"
assert_eq "an existing partition: no question" "rc=0 ROOT_PARTITION=/dev/dysk2" "$(_twice_existing() { _wizard /dev/dysk dual-boot new 999999 /dev/dysk dual-boot existing /dev/dysk2 ERASE; }; _twice_existing)"

# An existing container used to be opened, so a wrong passphrase saved it by luck.
# Now it is formatted like anything else — after typing ERASE.
_dangerous() {
    (
        lsblk() { printf 'NAME="%s" SIZE="%s" FSTYPE="%s" LABEL="%s"\n' dysk 60G "" "" dysk1 1G vfat "" dysk2 20G crypto_LUKS "" dysk3 20G ext4 dane; }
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
    "$(RESUME_FOUND_PARTITION=/dev/stary5 _wizard /dev/dysk dual-boot new 999999 /dev/dysk dual-boot new 999999)"
assert_eq "... nor the passphrase it was unlocked with" "rc=0" \
    "$(RESUME_FOUND_PARTITION=/dev/stary5 UNLOCKED_WITH=old _wizard /dev/dysk dual-boot new 999999 /dev/dysk dual-boot new 999999)"
assert_eq "another disk by mistake, then the right one: still resumes" "${_kept}" \
    "$(RESUME_FOUND_PARTITION=/dev/dysk5 _wizard /dev/inny auto /dev/dysk)"

# _kept_as <other systems> <swap partitions on the disk> [VAR=value known from the installation...]
_kept_as() {
    (
        eval "declare -A DETECTED_OSES=($1)"; swaps="$2"; shift 2
        unset SWAP_TYPE SWAP_PARTITION PARTITION_SCHEME ESP_REUSE LUKS_PARTITION
        for v in "$@"; do printf -v "${v%%=*}" '%s' "${v#*=}"; done
        RESUME_FOUND_PARTITION=/dev/dysk5 ESP_PARTITION=/dev/dysk1 TARGET_DISK=/dev/dysk
        dialog_msgbox() { :; }
        lsblk() { case "$*" in "-nsrpo NAME,TYPE "*) echo "$(_partition_to_disk "${*: -1}") disk" ;; "-lnpo PATH,FSTYPE "*) for p in ${swaps}; do echo "${p} swap"; done ;;
            "-lnpo PATH,TYPE,FSTYPE "*) printf '%s\n' "/dev/dysk disk" "/dev/dysk1 part vfat" "/dev/dysk5 part ext4" ${FOREIGN:+"/dev/dysk4 part ${FOREIGN}"}; for p in ${swaps}; do echo "${p} part swap"; done ;; esac; }
        resume_remember; if [[ -n "${PRESET_SWAP:-}" ]]; then SWAP_TYPE="${PRESET_SWAP}"; fi
        _keep_resumed_disk /dev/dysk >/dev/null 2>&1
        echo "${PARTITION_SCHEME} reuse=${ESP_REUSE:-} swap=${SWAP_TYPE:-}:${SWAP_PARTITION:-}"
    )
}
assert_eq "Windows on the same disk: dual-boot, or GRUB would not look for it" "dual-boot reuse=yes swap=:" "$(_kept_as "[/dev/dysk3]=Windows" "")"
assert_eq "... only the half-installed Void there: it is not another system" "auto reuse= swap=:" "$(_kept_as "[/dev/dysk5]=Void" "")"
assert_eq "... another system on another disk: this one was erased as a whole" "auto reuse= swap=:" "$(_kept_as "[/dev/inny3]=Windows" "")"
# Before the fstab phase nothing says what was chosen, but the auto scheme makes a
# swap partition only when asked to. The screen that comes next offers what is set here.
assert_eq "a swap partition the auto scheme has made is offered, not 'none'" "auto reuse= swap=partition:/dev/dysk2" "$(_kept_as "" /dev/dysk2)"
assert_eq "... next to an encrypted partition too: nobody can say what is on it" "auto reuse= swap=:" "$(FOREIGN=crypto_LUKS _kept_as "" /dev/dysk2)"
assert_eq "... next to another system it can be theirs" "dual-boot reuse=yes swap=:" "$(_kept_as "[/dev/dysk3]=Linux" /dev/dysk2)"
assert_eq "what the installation says about swap wins over a preset" "auto reuse= swap=partition:/dev/dysk2" \
    "$(PRESET_SWAP=zram _kept_as "" "" SWAP_TYPE=partition SWAP_PARTITION=/dev/dysk2)"
assert_eq "... also when only the partition is known" "auto reuse= swap=:/dev/dysk9" "$(_kept_as "" /dev/dysk2 SWAP_PARTITION=/dev/dysk9)"
assert_eq "... and when it says nothing, the preset does" "auto reuse= swap=file:" "$(PRESET_SWAP="file" _kept_as "" "")"

echo "=== Manual partitioning (void#37) ==="
# _manual <disk> <code of the swap question> <code of the ESP question> <answers...>
_manual() {
    (
        local disk="$1" swap_rc="$2" esp_rc="$3"; shift 3
        ANSWERS="${TEST_TMPDIR}/answers"; printf '%s\n' "/dev/${disk}" manual "$@" "" "" "" > "${ANSWERS}"; : > "${TEST_TMPDIR}/offered"
        # Out of answers = Cancel, or a question asked over and over would never end
        _next() { [[ -s "${ANSWERS}" ]] || { echo CANCEL; return 0; }; head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
        dialog_menu() { _next; }
        # Enter = what was offered
        dialog_inputbox() { local a; a=$(_next); echo "$3" >> "${TEST_TMPDIR}/offered"; [[ "${a}" != CANCEL ]] || return 1; echo "${a:-$3}"; }
        dialog_msgbox() { echo "box:$1" >> "${TEST_TMPDIR}/offered"; }
        # gum and dialog both draw on stdout
        dialog_yesno() { echo "╭── $1 ──╮"; case "$1" in Swap*) return "${swap_rc}" ;; *) return "${esp_rc}" ;; esac; }
        bash() { :; }; dd() { :; }
        lsblk() { case "$*" in "-dnro TYPE "*gone) return 32 ;; "-dnro TYPE /dev/sdb") echo disk ;; "-dnro TYPE "*) echo part ;; esac; }
        blkid() { case "${*: -1}" in *data) echo ext4 ;; *blank|/dev/sdb) return 2 ;; *table) return 0 ;; *[0-9]) echo swap ;; esac; }
        AVAILABLE_DISKS=("${disk}|60G|test|nvme"); WINDOWS_DETECTED=0 LINUX_DETECTED=0 MACOS_DETECTED=0 RESUME_FOUND_PARTITION=""
        unset ESP_REUSE SWAP_PARTITION
        rc=0; screen_disk_select >/dev/null 2>&1 || rc=$?
        echo "rc=${rc} esp=${ESP_PARTITION:-} root=${ROOT_PARTITION:-} swap=${SWAP_PARTITION:-} reuse=${ESP_REUSE:-}"
    )
}
assert_eq "NVMe: the offered names exist, both answers count" \
    "rc=0 esp=/dev/nvme0n1p1 root=/dev/nvme0n1p2 swap=/dev/nvme0n1p3 reuse=yes" "$(_manual nvme0n1 0 0)"
assert_eq "SATA: names without p, two times No" "rc=0 esp=/dev/sda1 root=/dev/sda2 swap= reuse=no" "$(_manual sda 1 1)"
assert_eq "Esc on the swap question goes back" "rc=1" "$(_manual sda 128 1 | cut -d' ' -f1)"
assert_eq "Esc on the ESP question goes back" "rc=1" "$(_manual sda 1 255 | cut -d' ' -f1)"
# The answer counts for the first time, so a wrong one must not cost anybody data
assert_eq "a partition with data is not taken for swap: asks again" \
    "rc=0 esp=/dev/sda1 root=/dev/sda2 swap=/dev/sda3 reuse=no" "$(_manual sda 0 1 "" "" /dev/data "")"
assert_eq "... and says why" "1" "$(grep -c 'box:Not a Swap Partition' "${TEST_TMPDIR}/offered" || true)"
assert_eq "a blank one is taken" "swap=/dev/blank" "$(_manual sda 0 1 "" "" /dev/blank | cut -d' ' -f4)"
assert_eq "no such partition: asks again" "swap=/dev/sda3" "$(_manual sda 0 1 "" "" /dev/gone "" | cut -d' ' -f4)"
assert_eq "a disk with a partition table: asks again" "swap=/dev/sda3" "$(_manual sda 0 1 "" "" /dev/table "" | cut -d' ' -f4)"
assert_eq "a whole disk, though it is blank: asks again" "swap=/dev/sda3" "$(_manual sda 0 1 "" "" /dev/sdb "" | cut -d' ' -f4)"
assert_eq "the root itself is not swap: asks again" "swap=/dev/sda3" "$(_manual sda 0 1 "" "" /dev/sda2 "" | cut -d' ' -f4)"
assert_eq "refused, then Cancel: nothing of it is left" "rc=1 swap=" \
    "$(_manual sda 0 1 "" "" /dev/data CANCEL | awk '{ print $1, $4 }')"

# _screen <answers...> — one pass; prints the questions, then the result
_screen() {
    (
        ANSWERS="${TEST_TMPDIR}/answers"; printf '%s\n' "$@" > "${ANSWERS}"; : > "${TEST_TMPDIR}/said"
        # Out of answers is Esc, not an empty answer given for ever
        _next() { [[ -s "${ANSWERS}" ]] || return 1; head -1 "${ANSWERS}"; sed -i 1d "${ANSWERS}"; }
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
assert_eq "a filesystem that was not shut down properly" "${_erase}" "$(FSTYPES='/dev/dysk1 vfat\n/dev/dysk2 ext4\n' UNREADABLE_PARTITIONS=" /dev/dysk2" _screen /dev/dysk auto ERASE)"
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
echo "=== Shrinking that did not work is not skipped ==="
# The entry in the table is cut after the filesystem. Cut alone, it ends in the middle of
# somebody else's data, so "continue" is not offered and typed all the same it is no answer.
_sizes() { "${SFDISK}" --dump "${TEST_TMPDIR}/dysk" | sed -n 's/.*size= *\([0-9]*\),.*/\1/p' | paste -sd' ' -; }
_failing() {
    MENU="${TEST_TMPDIR}/menu"; : > "${MENU}"
    dialog_menu() { shift; printf '%s ' "$@" >> "${MENU}"; echo >> "${MENU}"; if [[ $(wc -l < "${MENU}") -lt 2 ]]; then echo continue; else echo abort; fi; }
    DIALOG_CMD=true NON_INTERACTIVE=0 RESIZE_FAILS=1; export RESIZE_FAILS
    _run full
}
_disk full; _before=$(_sizes)
_out=$( _failing )
assert_eq "nothing is formatted, the run ends" "ABORTED" "${_out}"
assert_eq "the table is as it was" "${_before}" "$(_sizes)"
assert_eq "the menu has no such choice, and asks again" "2 0" "$(wc -l < "${TEST_TMPDIR}/menu") $(grep -c 'continue' "${TEST_TMPDIR}/menu" || true)"
# The key in the initramfs saves one question for the passphrase, nothing counts on it
_no_key() {
    MENU="${TEST_TMPDIR}/menu"; : > "${MENU}"
    dialog_menu() { shift; printf '%s ' "$@" >> "${MENU}"; echo >> "${MENU}"; if [[ $(wc -l < "${MENU}") -lt 2 ]]; then echo continue; else echo abort; fi; }
    DIALOG_CMD=true NON_INTERACTIVE=0 LUKS=1; export ADDKEY_FAILS=1
    _run dense
}
assert_eq "a step nothing counts on can be skipped" "yes 1 1" \
    "$([[ "$(_no_key)" == *"ROOT=/dev/mapper/test-container LUKS=dysk3" ]] && echo yes || echo no) $(wc -l < "${TEST_TMPDIR}/menu") $(grep -c continue "${TEST_TMPDIR}/menu" || true)"
# The program works on what the kernel calls dysk3, sfdisk on entry 3 of the table. Changed by
# hand while the disk was busy, these are two places.
assert_eq "the kernel has an older table: stops" "ABORTED" "$(export KERNEL_STALE=1; _run full)"
assert_eq "nothing was run" "0" "$(grep -cE '^(resize2fs|e2fsck)' "${DONE}" || true)"
assert_eq "the table is as it was, and it says why" "${_before} 1" "$(_sizes) $(grep -c "older partition table.*Nothing has been changed" "${TEST_TMPDIR}/out" || true)"
assert_eq "…before anything on it has been unmounted" "no" "$([[ -e "${TEST_TMPDIR}/let-go" ]] && echo yes || echo no)"
# _extended <start of partition 2 in the kernel> <partition to shrink> — an MS-DOS table, 2 is the extended one
_extended() { (
    SYSFS_BLOCK="${TEST_TMPDIR}/ext"; rm -rf "${SYSFS_BLOCK}"; mkdir -p "${SYSFS_BLOCK}"/zz{1,2,5}
    echo 2048 > "${SYSFS_BLOCK}/zz1/start"; echo 1000 > "${SYSFS_BLOCK}/zz1/size"; echo "$1" > "${SYSFS_BLOCK}/zz2/start"; echo 2 > "${SYSFS_BLOCK}/zz2/size"
    echo 6144 > "${SYSFS_BLOCK}/zz5/start"; echo 2000 > "${SYSFS_BLOCK}/zz5/size"
    sfdisk() { printf '/dev/%s\n' 'zz1 : start= 2048, size= 1000, type=83' 'zz2 : start= 4096, size= 9000, type=5' 'zz5 : start= 6144, size= 2000, type=83'; }
    TARGET_DISK=/dev/zz SHRINK_PARTITION="/dev/$2"; if _kernel_sees_table; then echo same; else echo other; fi ); }
assert_eq "an extended partition: its size in the kernel says nothing, its start does" "same other" "$(_extended 4096 zz5) $(_extended 8192 zz5)"
assert_eq "…and it is never the one to shrink" "other" "$(_extended 4096 zz2)"
assert_eq "…also under the name of a link" "other" "$(ln -sfn /dev/zz2 "${TEST_TMPDIR}/zz-part2"; _extended 4096 "..${TEST_TMPDIR}/zz-part2")"
# Behind an NTFS there is a copy of its first sector, in the MiB that is kept for it
assert_eq "NTFS is as big as the partition will be: stops, the table is as it was" "ABORTED ${_before}" "$(export SHRINK_FS=ntfs NTFS_BYTES=$(( 30000 * 1048576 )) NON_INTERACTIVE=1; _run full) $(_sizes)"
# mount (util-linux 2.42) asks udev what is on a partition: right after mkfs it was "wrong fs type", 12 times out of 12
_run dense >/dev/null
assert_eq "udev is waited for after mkfs, before anything is mounted" "mkfs.ext4 udevadm" "$(grep -oE '^(mkfs\.ext4|udevadm settle)' "${DONE}" | cut -d' ' -f1 | tail -2 | paste -sd' ' -)"
# Anything else may have been done by hand in the shell of the same menu
_by_hand() {
    MENU="${TEST_TMPDIR}/menu"; : > "${MENU}"
    dialog_menu() { shift; printf '%s ' "$@" >> "${MENU}"; echo >> "${MENU}"; if [[ $(wc -l < "${MENU}") -lt 2 ]]; then echo continue; else echo abort; fi; }
    DIALOG_CMD=true NON_INTERACTIVE=0; export MKFS_FAILS=1
    _run full
}
assert_eq "a step after the shrinking can be skipped as before" "ROOT=dysk2 LUKS= 1" \
    "$(_by_hand | sed 's/.*|//') $(grep -c continue "${TEST_TMPDIR}/menu" || true)"
# A program that ends with 0 and has done less than it was asked for is believed by nobody
_disk full
assert_eq "ext4 is still too big: stops" "ABORTED" "$(export EXT4_BLOCKS=9000000 NON_INTERACTIVE=1; _run full)"
assert_eq "the table is as it was" "${_before}" "$(_sizes)"
assert_eq "btrfs is still too big: stops" "ABORTED" "$(export SHRINK_FS=btrfs BTRFS_BYTES=63000000000 NON_INTERACTIVE=1; _run full)"
assert_eq "the table is as it was" "${_before}" "$(_sizes)"
# Without a number btrfs resizes its first device, which here is on another disk
_out=$(export SHRINK_FS=btrfs NON_INTERACTIVE=1; _run full)
assert_eq "btrfs on two disks: the device that is in this partition" "btrfs 2:30000M" "$(grep '^btrfs' "${DONE}" || true)"
assert_eq "and it goes on" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "${_out}"
# An M of ntfsresize is a million bytes, so close to what is used the wizard said yes and it said no.
# One MiB less than the partition, for the copy of the boot sector behind the filesystem.
assert_eq "NTFS: a trial, the size, read back" "trial real info" "$( (export SHRINK_FS=ntfs NON_INTERACTIVE=1; _run full) >/dev/null; sed -n 's/^ntfsresize .*--info.*/info/p; s/^ntfsresize --no-action .*/trial/p; s/^ntfsresize --force --size.*/real/p' "${DONE}" | paste -sd' ' -)"
assert_eq "both times the size in bytes, 1 MiB less than the partition" "--size 31456231424" "$(grep -o -- '--size [^ ]*' "${DONE}" | sort -u | paste -sd' ' -)"
# After a power cut e2fsck finds something to mend, and its 1 means "mended"
assert_eq "e2fsck has mended something: goes on" "mkfs.ext4 dysk2|ROOT=dysk2 LUKS=" "$(export E2FSCK_SAYS=1 NON_INTERACTIVE=1; _run full | sed "s|${TEST_TMPDIR}/||g")"
assert_eq "e2fsck could not mend it: stops" "ABORTED" "$(export E2FSCK_SAYS=4 NON_INTERACTIVE=1; _run full)"
assert_eq "and the table is as it was" "${_before}" "$(_sizes)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
