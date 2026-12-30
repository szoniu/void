#!/usr/bin/env bash
# tests/e2e/guest.sh — tries on real disks INSIDE the test machine (root, live ISO)
#
#   guest.sh other         fill the disk "other" with somebody else's system
#   guest.sh sums <disk>   checksum of every partition of a disk and of its table
#   guest.sh look          void#56: filesystems the power was cut from keep every byte when the
#                          installer looks at them (files on loop devices, no test disk needed)
#   guest.sh steps         void#44-#48 and #55 step by step, on "target", "other", "shared"
#
# Disks are found by the serial number vm.sh gives them, never by /dev/vdX. No real
# disk has such a number.
set -Eeuo pipefail
shopt -s inherit_errexit

[[ $(id -u) -eq 0 ]] || { echo "only as root in the test machine" >&2; exit 2; }
dev() {
    local s
    for s in /sys/block/vd*/serial; do
        if [[ "$(cat "${s}")" == "VOID-TEST-$1" ]]; then echo "/dev/$(basename "$(dirname "${s}")")"; return 0; fi
    done
    echo "no test disk '$1' in this machine" >&2; exit 2
}
sums() {
    local d p; d=$(dev "$1")
    echo "table $(sfdisk --dump "${d}" | sed "s|${d}||g" | grep -v '^device' | cksum | cut -d' ' -f1)"
    for p in "${d}"?*; do echo "${p#"${d}"} $(cksum < "${p}" | cut -d" " -f1)"; done
}
# Same layout as the installer makes, so names from another boot fit it perfectly
other() {
    local d m; d=$(dev other); m=$(mktemp -d)
    wipefs -qa "${d}"
    printf 'label: gpt\nstart=1MiB, size=300MiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B\nsize=1500MiB\nsize=500MiB\n' | sfdisk -q "${d}"
    udevadm settle
    mkfs.vfat -F 32 "${d}1" >/dev/null; mkfs.ext4 -q "${d}2"
    mount "${d}2" "${m}"; mkdir -p "${m}/etc" "${m}/home/jan"
    printf 'ID=debian\nPRETTY_NAME="Debian of Jan"\n' > "${m}/etc/os-release"
    dd if=/dev/urandom of="${m}/home/jan/photos" bs=1M count=200 status=none
    umount "${m}"
    printf 'their passphrase' | cryptsetup luksFormat --batch-mode --type luks1 --iter-time 200 --key-file - "${d}3"
    printf 'their passphrase' | cryptsetup open --key-file - "${d}3" theirs
    mkfs.ext4 -q /dev/mapper/theirs; udevadm settle; cryptsetup close theirs; rmdir "${m}"
    sync; udevadm settle; echo "other disk ready: ${d}"
}

case "${1:-}" in
    other) other; exit ;;
    sums)  sums "$2"; exit ;;
    steps|look) ;;
    *)     sed -n '4,8p' "$0" >&2; exit 2 ;;
esac

# --- steps -------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T=$(mktemp -d)
export _VOID_INSTALLER=1 SCRIPT_DIR LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/log" SKIPPED_LOG="${T}/skipped" CONFIG_FILE="${T}/conf" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT=/mnt/void
export DRY_RUN=0 NON_INTERACTIVE=1 LUKS_KEYFILE_STAGE="${T}/key"
: > "${LOG_FILE}"
for m in constants logging utils resume dialog config hardware disk luks swap system chroot; do source "${LIB_DIR}/${m}.sh"; done
source "${TUI_DIR}/progress.sh"; source "${TUI_DIR}/disk_select.sh"; source "${TUI_DIR}/summary.sh"

PASS=0 FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; PASS=$(( PASS + 1 )); else echo "  FAIL: $1 — expected '$2', got '$3'"; FAIL=$(( FAIL + 1 )); tail -5 "${T}/step"; fi; }
has() { if [[ "$3" == *"$2"* ]]; then ok "$1" 1 1; else ok "$1" "…$2…" "${3: -300}"; fi; }
# In a subshell with errexit, as install.sh runs it. Not `( … ) || rc=$?`: that
# switches errexit off inside, and a refusal in the middle went unnoticed.
step() { set +e; ( set -e; "$@" ) > "${T}/step" 2>&1; echo $?; set -e; }

# --- look (void#56) ----------------------------------------------------------
# crashed <name> <fstype> <function> — a filesystem as it is after a power cut: made and
# filled by the function while mounted, and its file copied before it is unmounted.
# LOOP is the device with the copy.
crashed() {
    local img="${T}/$1.img" m="${T}/m"
    local -a make=(-qf) how=(-o loop)
    case "$2" in ext4) make=(-qF) ;; ntfs) make=(-QF); how+=(-t ntfs3) ;; esac
    mkdir -p "${m}"; rm -f "${img}" "${img}.live"; truncate -s 400M "${img}.live"
    "mkfs.$2" "${make[@]}" "${img}.live" >/dev/null 2>&1 || return 1
    mount "${how[@]}" "${img}.live" "${m}" || return 1
    "$3" "${m}"
    if [[ -n "${CLOSED:-}" ]]; then exec 7>&-; umount "${m}"; fi
    cp --sparse=always "${img}.live" "${img}"
    if [[ -z "${CLOSED:-}" ]]; then exec 7>&-; umount "${m}"; fi
    rm -f "${img}.live"
    LOOP=$(losetup -f --show "${img}"); udevadm settle
}
gone() { local l; for l in $(losetup -nO NAME,BACK-FILE | awk -v t="${T}/" 'index($2, t) { print $1 }'); do umount -A "${l}" 2>/dev/null || true; losetup -d "${l}"; done; rm -f "${T}"/*.img*; }
sum() { blockdev --flushbufs "$1"; cksum < "$1" | cut -d' ' -f1; }
# closed <name> <fstype> <function> — the same, unmounted as it should be
closed() { CLOSED=1 crashed "$@"; }
# Everything in its place, as in a system that is older than half a minute
_settle() { sync -f "$1"; if fsfreeze -f "$1" 2>/dev/null; then fsfreeze -u "$1"; fi; }
# Somebody else's system: written out, then more work that is still in the journal, and
# a file that is deleted but open
_debian() {
    mkdir -p "$1/etc" "$1/home" "$1/Windows/System32"; printf 'PRETTY_NAME="Debian of Jan"\n' > "$1/etc/os-release"
    head -c 3M /dev/urandom > "$1/open"; _settle "$1"
    exec 7< "$1/open"; rm "$1/open"
    # Windows that is hibernated, for ntfs-3g
    { printf hibr; head -c 1M /dev/zero; } > "$1/hiberfil.sys"
    local i; for i in 1 2 3 4 5; do echo "${i}" > "$1/home/${i}"; done; sync "$1/home/5"
}
_debian_void() { _debian "$1"; mkdir -p "$1${CHECKPOINT_DIR_SUFFIX}"; touch "$1${CHECKPOINT_DIR_SUFFIX}/"{disks,finalize}; _settle "$1"; echo x > "$1/home/6"; sync "$1/home/6"; }
# The disks phase as the installer does it, and the power is cut after the next one
_interrupted() {
    MOUNTPOINT="$1"; CHECKPOINT_DIR="${T}/cp" FILESYSTEM="${fs}"; rm -rf "${CHECKPOINT_DIR}"
    checkpoint_set preflight; checkpoint_migrate_to_target; checkpoint_set disks; checkpoint_set rootfs
} >/dev/null 2>&1
# …and some way into the next phase: the root directory and /tmp grow, and only the journal
# has all of it. The number makes every try a little different.
_later() {
    local i; _interrupted "$1"
    for (( i = 0; i < 20 + TRY * 7; i++ )); do mkdir -p "$1/new-directory-${i}/a"; echo x > "$1/tmp/file-${i}"; done
    sync -f "$1"; for (( i = 0; i < TRY * 3; i++ )); do rmdir "$1/new-directory-${i}/a" "$1/new-directory-${i}"; done; sync "$1/tmp/file-1"
}
# A system the installer was only started from: preflight, and no config of its own
_started_from() { _debian "$1"; mkdir -p "$1${CHECKPOINT_DIR_SUFFIX}"; touch "$1${CHECKPOINT_DIR_SUFFIX}/preflight"; _settle "$1"; echo x > "$1/home/6"; sync "$1/home/6"; }
_data() { btrfs -q subvolume create "$1/photos" >/dev/null; echo x > "$1/photos/1"; }
_in_rootfs() { btrfs -q subvolume create "$1/@rootfs" >/dev/null; _debian "$1/@rootfs"; }
# A system whose os-release only the journal knows
_upgraded() { mkdir -p "$1/etc" "$1/home"; echo x > "$1/home/1"; _settle "$1"; printf 'PRETTY_NAME="Debian of Jan"\n' > "$1/etc/os-release"; sync "$1/etc/os-release"; }
_just_made() { mkdir -p "$1/boot/efi"; sync -f "$1"; }
_one_photo() { sync -f "$1"; echo data > "$1/photo"; sync "$1/photo"; }
_names() { command ls "$1${CHECKPOINT_DIR_SUFFIX}" 2>/dev/null | paste -sd' ' - || true; }

look() {
    local fs before had
    declare -gA DETECTED_OSES=(); BITLOCKER_PARTITIONS=""
    for fs in ext4 xfs btrfs ntfs; do
        echo "=== ${fs} ==="
        if ! command -v "mkfs.${fs}" >/dev/null; then echo "  NOT TRIED: no mkfs.${fs} here"; continue; fi
        if ! crashed other "${fs}" _debian; then echo "  NOT TRIED: cannot make or mount it"; gone; continue; fi
        before=$(sum "${LOOP}"); DETECTED_OSES=()
        detect_installed_oses >/dev/null 2>&1 || true
        if [[ "${fs}" == ntfs ]]; then had="Windows (system)"; else had="Debian of Jan"; fi
        # A copy of a mounted NTFS is often damaged, and no driver takes it, whatever the way
        if [[ "${fs}" != ntfs ]]; then ok "the system on it is found" "${had}" "${DETECTED_OSES[${LOOP}]:-}"; fi
        with_installed_root "${LOOP}" "${fs}" _names >/dev/null || true
        ok "it is not empty" "not empty" "$(_has_no_files "${LOOP}" "${fs}" && echo empty || echo "not empty")"
        [[ "${fs}" != btrfs ]] || disk_get_partition_used_mib "${LOOP}" btrfs >/dev/null
        ok "nothing was written to it" "${before}" "$(sum "${LOOP}")"
        ok "the device can be written to again" 0 "$(blockdev --getro "${LOOP}")"
        # Without this the line above proves nothing
        mount -o ro "${LOOP}" "${T}/m" 2>/dev/null && umount "${T}/m"
        echo "  a plain 'mount -o ro' $([[ "$(sum "${LOOP}")" == "${before}" ]] && echo 'changes nothing here' || echo 'does write to it')"
        gone; closed clean "${fs}" _debian; before=$(sum "${LOOP}"); DETECTED_OSES=()
        detect_installed_oses >/dev/null 2>&1 || true
        ok "shut down properly: found as well" "${had}" "${DETECTED_OSES[${LOOP}]:-}"
        ok "…and nothing was written" "${before}" "$(sum "${LOOP}")"
        if mount_untouched "${LOOP}" "${fs}" "${T}/m"; then
            echo "  driver: $(findmnt -nro FSTYPE "${T}/m")"
            ok "read-only while it is looked at" 1 "$(blockdev --getro "${LOOP}")"; release_untouched "${T}/m"
        fi
        # The live medium may have ntfs-3g or only the driver of the kernel
        if [[ "${fs}" == ntfs && -e /usr/bin/ntfs-3g ]]; then
            local h; for h in /usr/bin/mount.ntfs*; do mv "${h}" "${h}.away"; done
            DETECTED_OSES=(); detect_installed_oses >/dev/null 2>&1 || true
            ok "with the driver of the kernel: found as well" "${had}" "${DETECTED_OSES[${LOOP}]:-}"
            ok "…and nothing was written" "${before}" "$(sum "${LOOP}")"
            if mount_untouched "${LOOP}" "${fs}" "${T}/m"; then echo "  driver: $(findmnt -nro FSTYPE "${T}/m")"; release_untouched "${T}/m"; fi
            for h in /usr/bin/mount.ntfs*.away; do mv "${h}" "${h%.away}"; done
        fi
        gone
        [[ "${fs}" != ntfs ]] || continue
        crashed finished "${fs}" _debian_void; before=$(sum "${LOOP}")
        ok "a finished system of ours is not resumed" "$(printf '1 %s' "${before}")" "$(with_installed_root "${LOOP}" "${fs}" _is_resumable "" && echo 0 "$(sum "${LOOP}")" || echo 1 "$(sum "${LOOP}")")"
        gone
        crashed from "${fs}" _started_from; before=$(sum "${LOOP}")
        with_installed_root "${LOOP}" "${fs}" _names >/dev/null || true
        ok "nor one the installer was only started from; nothing is written to it" "${before}" "$(sum "${LOOP}")"
        gone; crashed upgraded "${fs}" _upgraded; before=$(sum "${LOOP}"); detect_installed_oses >/dev/null 2>&1 || true
        ok "a system only the journal knows of: found, or erasing it takes more than a yes" yes \
            "$([[ -n "${DETECTED_OSES[${LOOP}]:-}" || -n "$(_opaque_contents "${fs}" "${LOOP}")" ]] && echo yes || echo "no: ${UNREADABLE_PARTITIONS}")"
        ok "…and nothing is written" "${before}" "$(sum "${LOOP}")"
        if [[ "${fs}" == btrfs ]]; then
            gone; closed data btrfs _data; before=$(sum "${LOOP}"); detect_installed_oses >/dev/null 2>&1 || true
            ok "a clean btrfs with data and no system: nothing to say" "[]" "[${DETECTED_OSES[${LOOP}]:-}$(_opaque_contents btrfs "${LOOP}")]"
            gone; crashed sub btrfs _in_rootfs; before=$(sum "${LOOP}"); detect_installed_oses >/dev/null 2>&1 || true
            ok "a system in a subvolume nobody has a list of" "Debian of Jan" "${DETECTED_OSES[${LOOP}]:-}"
            ok "…and nothing is written" "${before}" "$(sum "${LOOP}")"
        fi
        gone; crashed ours "${fs}" _interrupted
        ok "an installation of ours, seconds old, is found" "disks preflight rootfs" "$(with_installed_root "${LOOP}" "${fs}" _names)"
        ok "…and can be resumed" yes "$(with_installed_root "${LOOP}" "${fs}" _is_resumable "" && echo yes || echo no)"
        local TRY rc bad="" asked=0
        for TRY in 1 2 3 4 5 6; do _NEEDS_JOURNAL="";
            gone; crashed later "${fs}" _later; rc=0
            with_installed_root "${LOOP}" "${fs}" _is_resumable "" || rc=$?
            if [[ ${rc} -eq 32 && "${_NEEDS_JOURNAL}" == "${LOOP}" ]]; then asked=$(( asked + 1 )); elif [[ ${rc} -ne 0 ]]; then bad+=" ${TRY}:${rc}"; fi
        done
        ok "a phase later it is found, or said to need its journal: never 'nothing there' (void#57)" "" "${bad}"
        echo "  needed the journal: ${asked} of 6"
        gone; crashed made "${fs}" _just_made
        ok "a filesystem just made is empty" 0 "$(_has_no_files "${LOOP}" "${fs}" && echo 0 || echo 1)"
        gone; crashed photo "${fs}" _one_photo
        ok "one with a file only the journal knows of is not" 1 "$(_has_no_files "${LOOP}" "${fs}" && echo 0 || echo 1)"
        gone
    done
    echo ""; echo "Passed: ${PASS}"; echo "Failed: ${FAIL}"; [[ ${FAIL} -eq 0 ]]
}
if [[ "$1" == look ]]; then : > "${T}/step"; trap 'gone; rm -rf "${T}"' EXIT; look; exit; fi

TARGET=$(dev target) OTHER=$(dev other) SHARED=$(dev shared)
OTHER_SUMS=$(sums other)
untouched() { ok "the other disk is untouched" "${OTHER_SUMS}" "$(sums other)"; }

HOSTNAME=e2e TIMEZONE=UTC LOCALE=en_US.UTF-8 USERNAME=jan ROOT_PASSWORD_HASH=x USER_PASSWORD_HASH=x KERNEL_TYPE=mainline GPU_VENDOR=none
SWAP_TYPE=zram LUKS_ALLOW_DISCARDS=no ESP_REUSE=no
# What the disks phase does; the state is left on the disk, not in this shell
_disks() {
    disk_plan_reset; rm -rf "${CHECKPOINT_DIR}"
    disk_execute_plan; mount_filesystems; checkpoint_set preflight; checkpoint_migrate_to_target; _save_config_to_target; checkpoint_set disks; checkpoint_settle
}
_auto() { TARGET_DISK="$1" PARTITION_SCHEME=auto FILESYSTEM="$2" ROOT_PARTITION="" LUKS_PARTITION=""
          _LUKS_PASSPHRASE="${3:-}"; if [[ -n "${3:-}" ]]; then LUKS_ENABLED=yes; else LUKS_ENABLED=no; fi; _disks; }
_unplug() {   # what a reboot forgets
    umount -R "${MOUNTPOINT}" 2>/dev/null || true
    local m; for m in $(lsblk -nrpo NAME,TYPE | awk '$2 == "crypt" { print $1 }' | sort -u); do cryptsetup close "${m##*/}" || true; done
    rm -rf "${CONFIG_FILE}" "${CHECKPOINT_DIR}"; _LUKS_PASSPHRASE=""
}
_passphrase() { eval "dialog_passwordbox() { echo '$1'; }"; }
# The other disk has a closed container, so --resume asks which installation it is.
# The first answer is the visible one.
dialog_menu() { printf '%s\n' "$@" > "${T}/menu"; echo "$2"; }
# --resume up to the point where the phases would start
_resume() {
    NON_INTERACTIVE=0; try_resume_from_disk || return $(( 10 + $? ))
    config_load "${CONFIG_FILE}"; rebase_on_found_partition; MODE=resume
    if [[ "${LUKS_ENABLED:-no}" == yes ]]; then luks_open_for_resume; fi
    mount_filesystems; _require_kept_disk
    echo "RESUMED ${TARGET_DISK} esp=${ESP_PARTITION} root=${ROOT_PARTITION} luks=${LUKS_PARTITION:-}"
}
_said() { grep -o 'RESUMED.*' "${T}/step" || true; }

echo "=== btrfs, then --resume ==="
ok "installed" 0 "$(step _auto "${TARGET}" btrfs)"; _unplug
ok "found inside @" 0 "$(step _resume)"
ok "with the names of this boot" "RESUMED ${TARGET} esp=${TARGET}1 root=${TARGET}2 luks=" "$(_said)"; _unplug
has "the closed container of the other disk is offered as well" "look into the encrypted ${OTHER}3" "$(cat "${T}/menu")"

echo "=== What the wizard of --resume reads from the disk (void#55) ==="
_own_layout() { BTRFS_SUBVOLUMES="@:/:@home:/home:@games:/games:@snapshots:/.snapshots" _auto "${TARGET}" btrfs; mkdir "${MOUNTPOINT}/plain"; }
ok "installed with a subvolume of the user's own" 0 "$(step _own_layout)"; _unplug
# The config is lost and there is no fstab yet; the filesystem screen has said $1
_layout() {
    NON_INTERACTIVE=0; try_resume_from_disk; unset BTRFS_SUBVOLUMES; resume_remember; BTRFS_SUBVOLUMES="$1"
    dialog_inputbox() { echo "ASKED $1" >&2; echo "${ANSWER}"; }
    rc=0; resume_keep_layout || rc=$?; echo "LAYOUT ${rc} ${BTRFS_SUBVOLUMES}"
}
ANSWER=/home/games
ok "not named on the screen" 0 "$(step _layout "@:/:@home:/home")"
ok "…it is asked about, by its real name, and nothing else is" "ASKED Subvolume @games" "$(grep ASKED "${T}/step")"
has "…and mounted after the one it is in" "LAYOUT 0 @:/:@snapshots:/.snapshots:@home:/home:@games:/home/games" "$(cat "${T}/step")"
ANSWER=""
ok "the user says it belongs to another system" 0 "$(step _layout "@:/:@home:/home")"
has "…left alone" "LAYOUT 0 @:/:@snapshots:/.snapshots:@home:/home" "$(cat "${T}/step")"; _unplug

echo "=== A finished system is not progress (void#55) ==="
ok "an installation" 0 "$(step _auto "${TARGET}" ext4)"; _unplug
_used_root() { PARTITION_SCHEME=manual ROOT_PARTITION="${TARGET}2" FILESYSTEM=ext4; _refuse_used_root; }
ok "the manual scheme does not install over it" 1 "$(step _used_root)"
has "…with a reason" "format the partition first" "$(cat "${T}/step")"
mount "${TARGET}2" "${MOUNTPOINT}"
_adopt() { MODE=install TARGET_DISK="${TARGET}" ROOT_PARTITION=""; _adopt_mounted_progress; }
ok "interrupted and still mounted: progress" 0 "$(step _adopt)"
touch "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/finalize"
ok "finished: not any more" 1 "$(step _adopt)"
rm "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/finalize"; _unplug

echo "=== An account the power cut has left half made (void#56) ==="
# The real useradd and its files; a user of this live system that nobody else has
useradd -m -s /bin/bash e2ejan; sed -i '/^e2ejan:/d' /etc/group /etc/gshadow; rm -rf /home/e2ejan
_account() { USERNAME=e2ejan USER_FULLNAME="Jan Probny" USER_GROUPS=wheel,audio ROOT_PASSWORD_HASH="" USER_PASSWORD_HASH=""
             xbps-install() { :; }; _configure_sudo_wheel() { :; }; system_create_users; }
ok "goes on with it" 0 "$(step _account)"
ok "home directory, its owner and mode as useradd makes them" "e2ejan:e2ejan $(useradd -m e2eref; stat -c %a /home/e2eref) yes" \
    "$(stat -c '%U:%G %a' /home/e2ejan) $(cmp -s /home/e2ejan/.bash_profile /home/e2eref/.bash_profile && echo yes)"
ok "in the groups, and can log in" "/home/e2ejan audio e2ejan wheel" "$(su - e2ejan -c 'pwd; id -Gn | tr " " "\n" | sort' | paste -sd' ' -)"
userdel -r e2ejan 2>/dev/null || true; userdel -r e2eref 2>/dev/null || true

echo "=== A filesystem that cannot be mounted (void#55) ==="
dd if=/dev/zero of="${TARGET}2" bs=4096 seek=1 count=1 conv=notrunc status=none; sync; udevadm settle
_passphrase "none of them"
ok "--resume: code 3, not 'nothing found'" 13 "$(step _resume)"
_problem() { NON_INTERACTIVE=0; try_resume_from_disk || echo "PROBLEM ${RESUME_PROBLEM}"; }
step _problem >/dev/null
has "…it is named" "could not be mounted: ${TARGET}2." "$(cat "${T}/step")"
has "…next to the ones that are locked" "were not unlocked: ${OTHER}3" "$(cat "${T}/step")"; _unplug

echo "=== Another system on the same disk, the config is lost (void#55) ==="
wipefs -qa "${TARGET}"
printf 'label: gpt\nstart=1MiB, size=300MiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B\nsize=500MiB\n' | sfdisk -q "${TARGET}"; udevadm settle
mkfs.vfat -F 32 "${TARGET}1" >/dev/null; mkfs.ext4 -q "${TARGET}2"; mkdir -p /mnt/theirs
mount "${TARGET}2" /mnt/theirs; mkdir /mnt/theirs/etc; printf 'ID=debian\nPRETTY_NAME="Debian of Ala"\n' > /mnt/theirs/etc/os-release; umount /mnt/theirs
_beside() {
    TARGET_DISK="${TARGET}" PARTITION_SCHEME=dual-boot FILESYSTEM=ext4 ESP_PARTITION="${TARGET}1" ESP_REUSE=yes ROOT_PARTITION="" LUKS_PARTITION="" SHRINK_PARTITION="" LUKS_ENABLED=no
    _disks; mkdir -p "${MOUNTPOINT}/etc"; printf 'ID=void\nPRETTY_NAME="Void"\n' > "${MOUNTPOINT}/etc/os-release"
    FSTAB_ROOT="${MOUNTPOINT}" generate_fstab; rm "${MOUNTPOINT}${CONFIG_ON_TARGET}"
}
ok "installed next to it, as far as fstab" 0 "$(step _beside)"; _unplug
_worked_out() {
    unset PARTITION_SCHEME ESP_REUSE ESP_PARTITION SWAP_TYPE DETECTED_OSES_SERIALIZED; NON_INTERACTIVE=0
    rc=0; try_resume_from_disk || rc=$?; infer_config_from_partition "${RESUME_FOUND_PARTITION}" "${RESUME_FOUND_FSTYPE}"
    rebase_on_found_partition; refresh_detected_oses
    echo "SCHEME ${rc} ${RESUME_FOUND_PARTITION} ${PARTITION_SCHEME} reuse=${ESP_REUSE:-no} ${!DETECTED_OSES[*]} linux=${LINUX_DETECTED}"
}
ok "worked out from the installed system" 0 "$(step _worked_out)"
ok "…dual-boot with that one, and the half-installed Void is not on the list" \
    "SCHEME 1 ${TARGET}3 dual-boot reuse=yes ${TARGET}2 linux=1" "$(grep -o 'SCHEME.*' "${T}/step" | sed "s|${OTHER}2 *||; s|  *linux| linux|")"; _unplug

echo "=== --resume without root (void#55) ==="
rm -rf /tmp/void-as-user; cp -R "${SCRIPT_DIR}" /tmp/void-as-user; chmod -R a+rX /tmp/void-as-user
_as_user() { env -u LOG_FILE -u SKIPPED_LOG -u CONFIG_FILE -u CHECKPOINT_DIR LOG_FILE=/tmp/void-user.log chroot --userspec=65534:65534 / /bin/bash /tmp/void-as-user/install.sh --resume < /dev/null; }
ok "stops" 1 "$(step _as_user)"
has "…saying why" "run it as root" "$(cat "${T}/step")"; rm -rf /tmp/void-as-user
untouched

echo "=== LUKS twice on the same disk, with different passphrases (void#45) ==="
ok "first" 0 "$(step _auto "${TARGET}" ext4 "first passphrase")"; _unplug
ok "second: the old header does not matter" 0 "$(step _auto "${TARGET}" ext4 "second passphrase")"
ok "once more without cleaning up after it" 0 "$(step _auto "${TARGET}" ext4 "second passphrase")"; _unplug
before=$(sums target)
_passphrase "first passphrase"
ok "--resume with a wrong passphrase: code 3" 13 "$(step _resume)"
ok "…and the target is as it was" "${before}" "$(sums target)"
_passphrase "second passphrase"
ok "--resume with the right one" 0 "$(step _resume)"
ok "…root on the mapping" "RESUMED ${TARGET} esp=${TARGET}1 root=/dev/mapper/cryptroot luks=${TARGET}2" "$(_said)"; _unplug
# An older attempt without encryption on another disk used to be continued instead
ok "one that is not encrypted on the shared disk" 0 "$(step _auto "${SHARED}" ext4)"; _unplug
_encrypted() { dialog_menu() { echo encrypted; }; _resume; }
ok "the encrypted one can still be chosen (void#55)" 0 "$(step _encrypted)"
ok "…and is the one that goes on" "RESUMED ${TARGET} esp=${TARGET}1 root=/dev/mapper/cryptroot luks=${TARGET}2" "$(_said)"; _unplug
wipefs -qa "${SHARED}2"
untouched

echo "=== Swap file switched on inside the chroot ==="
_swapfile() {
    _auto "${TARGET}" ext4 "second passphrase"
    # Just enough of a system to run swapon in: the live one's /usr
    mkdir -p "${MOUNTPOINT}/usr" "${MOUNTPOINT}/var"; mount --bind /usr "${MOUNTPOINT}/usr"
    ln -s usr/bin "${MOUNTPOINT}/bin"; ln -s usr/lib "${MOUNTPOINT}/lib"; ln -s usr/lib "${MOUNTPOINT}/lib64"
    dd if=/dev/zero of="${MOUNTPOINT}/var/swapfile" bs=1M count=32 status=none; chmod 600 "${MOUNTPOINT}/var/swapfile"
    mkswap "${MOUNTPOINT}/var/swapfile" >/dev/null
    chroot "${MOUNTPOINT}" /usr/bin/swapon /var/swapfile
    echo "SEEN $(awk 'NR > 1 { print $1 }' /proc/swaps)"
    unmount_filesystems
}
ok "installed, switched on, unmounted" 0 "$(step _swapfile)"
has "…from outside it is under the mount point" "SEEN ${MOUNTPOINT}/var/swapfile" "$(cat "${T}/step")"
ok "…it is off again, nothing is mounted, the container is closed" "0 none closed" \
    "$(awk 'NR > 1' /proc/swaps | wc -l) $(findmnt -nro SOURCE "${MOUNTPOINT}" || echo none) $([[ -e /dev/mapper/cryptroot ]] && echo open || echo closed)"
_unplug

echo "=== 'cryptroot' is open on the other disk (void#46) ==="
printf 'their passphrase' | cryptsetup open --key-file - "${OTHER}3" cryptroot
before=$(sums target)
ok "new installation stops" 1 "$(step _auto "${TARGET}" ext4 "second passphrase")"
has "…and says why" "in use by another disk (${OTHER}3)" "$(cat "${T}/step")"
ok "…before the first write" "${before}" "$(sums target)"
cryptsetup close cryptroot; _unplug; untouched

echo "=== Something else holds the disk ==="
if command -v dmsetup >/dev/null; then
    echo "0 2048 linear ${TARGET}2 0" | dmsetup create holder
    ok "stops" 1 "$(step _auto "${TARGET}" ext4)"
    has "…naming it" "/dev/mapper/holder" "$(cat "${T}/step")"
    ok "…before the first write" "${before}" "$(sums target)"
    dmsetup remove holder
fi

echo "=== A program still uses a partition of the disk ==="
ok "an installation without encryption" 0 "$(step _auto "${TARGET}" ext4)"; _unplug
mkdir -p /mnt/busy; mount -o ro "${TARGET}2" /mnt/busy; ( cd /mnt/busy && exec sleep 300 ) & busy=$!
sleep 1; before=$(sums target)
ok "stops" 1 "$(step _auto "${TARGET}" ext4)"
has "…with a reason" "still using a partition" "$(cat "${T}/step")"
ok "…before the first write" "${before}" "$(sums target)"
kill "${busy}"; wait "${busy}" 2>/dev/null || true; umount /mnt/busy 2>/dev/null || true
ok "…and once the program is gone it goes through" 0 "$(step _auto "${TARGET}" ext4)"; _unplug

echo "=== Dual-boot next to a foreign encrypted system, ESP on the other disk ==="
wipefs -qa "${SHARED}"
printf 'label: gpt\nstart=1MiB, size=1GiB\nsize=500MiB\nsize=100MiB\nsize=300MiB\n' | sfdisk -q "${SHARED}"; sfdisk -q --delete "${SHARED}" 3
udevadm settle; mkfs.ext4 -q "${SHARED}1"
printf 'their passphrase' | cryptsetup luksFormat --batch-mode --type luks1 --iter-time 200 --key-file - "${SHARED}2"
printf 'their passphrase' | cryptsetup open --key-file - "${SHARED}2" theirs; mkfs.ext4 -q /dev/mapper/theirs; mkfs.ext4 -q "${SHARED}4"
mkdir -p /mnt/theirs; mount /dev/mapper/theirs /mnt/theirs; echo hello > /mnt/theirs/file; sync
_dual() { TARGET_DISK="${SHARED}" PARTITION_SCHEME=dual-boot FILESYSTEM=ext4 ESP_PARTITION="${OTHER}1" ESP_REUSE=yes
          ROOT_PARTITION="" LUKS_PARTITION="" SHRINK_PARTITION=""; _LUKS_PASSPHRASE="${1:-}"
          if [[ -n "${1:-}" ]]; then LUKS_ENABLED=yes; else LUKS_ENABLED=no; fi; _disks; }
foreign() { sums shared | grep -E '^(1|4) '; }
before=$(foreign)
ok "installed into the free space while their system is in use" 0 "$(step _dual)"
ok "…on the partition that was created" "${SHARED}3" "$(findmnt -nro SOURCE "${MOUNTPOINT}")"
ok "their container stays open and mounted" "/dev/mapper/theirs hello" "$(findmnt -nro SOURCE /mnt/theirs) $(cat /mnt/theirs/file)"
ok "their partitions are untouched" "${before}" "$(foreign)"
umount /mnt/theirs; _unplug
_resume_shared() { dialog_menu() { printf '%s\n' "$@" > "${T}/menu"; echo "${SHARED}3"; }; _resume; }
ok "--resume, with another interrupted installation on the target disk" 0 "$(step _resume_shared)"
has "…asks which" "${TARGET}2" "$(cat "${T}/menu")"
ok "…with the ESP of the other disk" "RESUMED ${SHARED} esp=${OTHER}1 root=${SHARED}3 luks=" "$(_said)"; _unplug
wipefs -qa "${TARGET}2"
mount "${SHARED}3" /mnt/theirs; sed -i '/^ESP_UUID/d' /mnt/theirs/tmp/void-installer.conf; umount /mnt/theirs
ok "a config without the UUID, no fstab yet: stops" 1 "$(step _resume)"
has "…with a reason" "was on another disk" "$(cat "${T}/step")"; _unplug

echo "=== Dual-boot on an existing partition that already holds a container (void#45) ==="
# Somebody has prepared it by hand: LUKS2, their own passphrase, a file inside
printf 'their own passphrase' | cryptsetup luksFormat --batch-mode --type luks2 --pbkdf-memory 32768 --iter-time 200 --key-file - "${SHARED}3"
_existing() { TARGET_DISK="${SHARED}" PARTITION_SCHEME=dual-boot FILESYSTEM=ext4 ESP_PARTITION="${OTHER}1" ESP_REUSE=yes
              ROOT_PARTITION="${SHARED}3" LUKS_PARTITION="" SHRINK_PARTITION="" LUKS_ENABLED=yes; _LUKS_PASSPHRASE="$1"; _disks; }
ok "installed with another passphrase" 0 "$(step _existing "typed in the installer")"; _unplug
ok "a new LUKS1 container, which GRUB can open" "1" "$(cryptsetup luksDump "${SHARED}3" | sed -n 's/^Version:[[:space:]]*//p')"
ok "the passphrase from the installer opens it" 0 "$(printf 'typed in the installer' | cryptsetup open --test-passphrase --key-file - "${SHARED}3"; echo $?)"
ok "the old one does not" refused "$(printf 'their own passphrase' | cryptsetup open --test-passphrase --key-file - "${SHARED}3" 2>/dev/null && echo opens || echo refused)"
ok "the partitions next to it are untouched" "${before}" "$(foreign)"
wipefs -qa "${SHARED}3"

echo "=== Another disk chosen in the wizard of --resume (void#48) ==="
ok "an interrupted installation on the target disk" 0 "$(step _auto "${TARGET}" ext4 "second passphrase")"; _unplug
_passphrase "second passphrase"
_other_disk() {
    _resume; AVAILABLE_DISKS=("${SHARED##*/}|24G|x|virtio" "${TARGET##*/}|12G|x|virtio") ESP_PARTITIONS=("${OTHER}1") LINUX_DETECTED=1
    declare -gA DETECTED_OSES=()
    dialog_menu() { case "$1" in *Disk*) echo "${SHARED}" ;; *Scheme*) echo dual-boot ;; *ESP*) echo "${OTHER}1" ;; *Select*) echo "${SHARED}3" ;; *) echo existing ;; esac; }
    dialog_yesno() { return 0; }; dialog_msgbox() { :; }; dialog_inputbox() { echo ERASE; }
    resume_remember; screen_disk_select; resuming_in_wizard && return 9
    LUKS_ENABLED=no; resume_abandon
    [[ -z "$(findmnt -nro SOURCE "${MOUNTPOINT}")" && ! -e /dev/mapper/cryptroot ]] || return 8
    NON_INTERACTIVE=1 _disks; echo "MODE ${MODE} on $(findmnt -nro SOURCE "${MOUNTPOINT}")"
}
ok "goes to the other disk" 0 "$(step _other_disk)"
has "…as a new installation" "MODE full on ${SHARED}3" "$(cat "${T}/step")"; _unplug
wipefs -qa "${SHARED}3"
ok "and the first one can still be resumed" 0 "$(step _resume)"
ok "…where it was" "RESUMED ${TARGET} esp=${TARGET}1 root=/dev/mapper/cryptroot luks=${TARGET}2" "$(_said)"; _unplug
ok "their partitions are untouched" "${before}" "$(foreign)"
# The ESP was mounted for writing on purpose; everything else may not change
ok "the other disk is untouched except its ESP" "$(grep -v '^1 ' <<< "${OTHER_SUMS}")" "$(sums other | grep -v '^1 ')"

echo ""; echo "Passed: ${PASS}"; echo "Failed: ${FAIL}"; [[ ${FAIL} -eq 0 ]]
