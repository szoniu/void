#!/usr/bin/env bash
# tests/e2e/two-disks.sh ext4|luks [old installer] — the whole installer, a power
# cut and disks in a different order (void#44)
#
# Host side; the machine is vm.sh. The installation is started with install.sh and
# the plug is pulled during the chroot phase. Then the machine starts with the two
# disks swapped, so the saved names point at somebody else's disk, and --resume is
# run by "hand" (keys.py). With a second argument (a directory with an older
# installer) the same --resume is first run with that one, on copies of the disks.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIND="${1:?ext4 or luks}" OLD="${2:-}"
export VM_DIR="${VM_DIR:-${HOME}/vm/void}"   # as in vm.sh
vm() { "${HERE}/vm.sh" "$@"; }
guest() { vm ssh bash /root/void/tests/e2e/guest.sh "$@"; }
# keys <seconds> <until> <command...> — Enter for messages and for "Resume?"
keys() { local t="$1" u="$2"; shift 2; python3 "${HERE}/keys.py" -t "${t}" -u "${u}" "${K[@]}" -- "${HERE}/vm.sh" tty "$@"; }
say() { printf '\n=== %s\n' "$*"; }
check() { if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; else echo "  FAIL: $1"; diff <(echo "$2") <(echo "$3") | sed 's/^/    /' || true; BAD=1; fi; }
BAD=0
PASSPHRASE="correct horse"
IN_CHROOT='Phase: XBPS update'
LOG=/mnt/void/var/log/void-installer.log

LUKS=no FS=ext4
if [[ "${KIND}" == luks ]]; then LUKS=yes FS=btrfs; fi
CONFIG="TARGET_DISK='/dev/vdb'
PARTITION_SCHEME='auto'
FILESYSTEM='${FS}'
LUKS_ENABLED='${LUKS}'
SWAP_TYPE='zram'
HOSTNAME='twodisks'
TIMEZONE='UTC'
LOCALE='en_US.UTF-8'
KEYMAP='us'
KERNEL_TYPE='mainline'
GPU_VENDOR='none'
USERNAME='jan'
ROOT_PASSWORD_HASH='x'
USER_PASSWORD_HASH='x'"

vm stop
say "First start: the other disk is vda, the target is vdb"
vm new target 12
vm live other target; vm upload
guest other
other=$(guest sums other)
vm ssh "cat > /root/two.conf" <<< "${CONFIG}"

say "Installation (${KIND}), power cut in the chroot phase"
K=(-k 'LUKS Passphrase='"${PASSPHRASE}"'\r' -k 'Confirm Passphrase='"${PASSPHRASE}"'\r')
keys 420 "${IN_CHROOT}" bash /root/void/install.sh --install --config /root/two.conf | tail -4
sleep 12     # let it work: the disk has to look like one after a real crash
# Frozen and flushed first. Pulled in the middle of unpacking, the plug leaves
# packages with empty files, which is another fault (void#51).
vm ssh "pkill -STOP -f '[i]nstall.sh|[x]bps-install'; sync; ls /mnt/void/tmp/void-installer-checkpoints | paste -sd' '"
vm stop

if [[ -n "${OLD}" ]]; then
    say "The old installer, disks swapped (on copies)"
    vm copy target target-old; vm copy other other-old
    vm live target-old other-old; vm upload "${OLD}"
    K=(-k 'Press any key=\r' -k 'Resume Installation=\r')
    keys 100 "${IN_CHROOT}" bash /root/void/install.sh --resume | grep -a -E 'Found|mounted|FAILED' | tail -5 || true
    vm ssh 'findmnt -nro SOURCE,TARGET /mnt/void; ls /mnt/void' | paste -sd' ' || true
    # The old installer has no guest.sh of its own
    vm ssh 'cat > /root/guest.sh; umount -R /mnt/void 2>/dev/null; true' < "${HERE}/guest.sh"
    old=$(vm ssh bash /root/guest.sh sums other-old)
    if [[ "${old}" == "${other}" ]]; then
        echo "  the old installer left the other disk alone"
    else
        echo "  the old installer CHANGED the other disk:"; diff <(echo "${other}") <(echo "${old}") | sed 's/^/    /' || true
    fi
    vm stop
fi

say "Second start: the target is vda now, the other disk is vdb"
vm live target other; vm upload
target=$(guest sums target)
check "the other disk before --resume" "${other}" "$(guest sums other)"

if [[ "${KIND}" == luks ]]; then
    say "--resume with a wrong passphrase"
    K=(-k 'is encrypted=wrong one\r')
    keys 120 'never appears' bash /root/void/install.sh --resume > "${VM_DIR}/wrong.txt" && rc=0 || rc=$?
    check "stops with an error" 1 "${rc}"
    check "says what happened" 1 "$(grep -a -c 'were not unlocked: /dev/vda2 /dev/vdb3' "${VM_DIR}/wrong.txt" | sed 's/^[1-9].*/1/')"
    check "no wizard, no question about a disk" 0 "$(grep -a -c 'Select Target Disk\|Welcome' "${VM_DIR}/wrong.txt" || true)"
    check "the target is as the power cut left it" "${target}" "$(guest sums target)"
    check "the other disk is untouched" "${other}" "$(guest sums other)"
fi

say "--resume"
K=(-k "vda2 is encrypted=${PASSPHRASE}"'\r' -k 'Press any key=\r' -k 'Resume Installation=\r')
keys 420 "${IN_CHROOT}" bash /root/void/install.sh --resume > "${VM_DIR}/resume.txt" && rc=0 || rc=$?
grep -a -E 'Found|Disk:|EFI:|is /dev|is now|now \(' "${VM_DIR}/resume.txt" | sort -u | head -12 || true
check "goes on to the chroot phase" 0 "${rc}"
check "root of the target disk is mounted" "/dev/vda" "$(vm ssh 'mountpoint -q /mnt/void && lsblk -nsrpo NAME,TYPE $(findmnt -nro SOURCE /mnt/void | sed "s/\[.*//") | awk "\$2 == \"disk\" { print \$1 }"' || true)"
check "with its ESP" "/dev/vda1" "$(vm ssh 'findmnt -nro SOURCE /mnt/void/boot/efi' || true)"
check "nothing of the other disk is mounted" "" "$(vm ssh 'findmnt -nro TARGET | while read -r t; do findmnt -nro SOURCE "$t"; done | grep vdb' || true)"
check "the saved config has the names of today" "ESP_PARTITION='/dev/vda1' TARGET_DISK='/dev/vda'" \
    "$(vm ssh "grep -E '^(TARGET_DISK|ESP_PARTITION)=' /mnt/void/tmp/void-installer.conf | sort | paste -sd' '" || true)"
check "the other disk is untouched" "${other}" "$(guest sums other)"
vm stop
if [[ ${BAD} -eq 0 ]]; then echo "ALL PASSED"; else echo "FAILED"; exit 1; fi
