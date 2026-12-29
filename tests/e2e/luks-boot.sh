#!/usr/bin/env bash
# tests/e2e/luks-boot.sh — cold start of an encrypted installation: how many times
# the passphrase is asked for, and whether other disks are looked into (void#53)
#
# Host side; the machine is vm.sh. The installer runs up to the boot loader, then the
# machine starts from the disk. OVMF has the serial port among its consoles, so GRUB
# and the initramfs both ask there. A second disk plays somebody else's system. The
# first start is with the parameter as it was before the fix, on a copy of the disk.
#
#   luks-boot.sh         all of it
#   luks-boot.sh boot    only the starts, from the disk installed before
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export VM_DIR="${VM_DIR:-${HOME}/vm/void}"   # as in vm.sh
vm() { "${HERE}/vm.sh" "$@"; }
say() { printf '\n=== %s\n' "$*"; }
check() { if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; else echo "  FAIL: $1 — expected '$2', got '$3'"; BAD=1; fi; }
BAD=0
PASSPHRASE="correct horse"

CONFIG="TARGET_DISK='/dev/vda'
PARTITION_SCHEME='auto'
FILESYSTEM='ext4'
LUKS_ENABLED='yes'
SWAP_TYPE='zram'
HOSTNAME='luksboot'
TIMEZONE='UTC'
LOCALE='en_US.UTF-8'
KEYMAP='us'
KERNEL_TYPE='mainline'
GPU_VENDOR='none'
USERNAME='jan'
ROOT_PASSWORD_HASH='$(openssl passwd -6 -stdin <<< test)'
USER_PASSWORD_HASH='$(openssl passwd -6 -stdin <<< test)'"

if [[ "${1:-}" != boot ]]; then
    vm stop; vm new target 12; [[ -f "${VM_DIR}/other.qcow2" ]] || vm new other 4
    vm live target other; vm upload
    vm ssh bash /root/void/tests/e2e/guest.sh other
    vm ssh "cat > /root/luks.conf" <<< "${CONFIG}"
    # Runs in the chroot after the boot loader: a way in, and the initramfs telling
    # on the serial port what it does. The desktop does not matter here.
    vm ssh 'cat > /root/void/hooks/after_bootloader.sh; chmod +x /root/void/hooks/after_bootloader.sh' <<HOOK
#!/bin/bash
mkdir -p /root/.ssh; echo '$(cat "${VM_DIR}/id_vm.pub")' > /root/.ssh/authorized_keys; chmod 700 /root/.ssh
ln -sf /etc/sv/sshd /etc/runit/runsvdir/default/
sed -i 's/quiet loglevel=3/rd.info console=tty0 console=ttyS0,115200/' /etc/default/grub
grub-mkconfig -o /boot/grub/grub.cfg
sync; echo "READY TO BOOT"; sleep infinity
HOOK
    say "Installation up to the boot loader"
    python3 "${HERE}/keys.py" -t 2400 -u 'READY TO BOOT' -k 'LUKS Passphrase='"${PASSPHRASE}"'\r' -k 'Confirm Passphrase='"${PASSPHRASE}"'\r' \
        -- "${HERE}/vm.sh" tty bash /root/void/install.sh --install --config /root/luks.conf > "${VM_DIR}/install.txt" || { tail -20 "${VM_DIR}/install.txt"; exit 1; }
    vm ssh 'sync'; vm stop
fi

# boot <disk> <name> — start from the disk and type the passphrase whenever it is asked for
boot() {
    vm disk "$1" other
    ASKED=$(python3 "${HERE}/serial-boot.py" "${VM_DIR}/serial.sock" "${VM_DIR}/serial.log" "${PASSPHRASE}") || ASKED+=" (and then nothing came for 300 s)"
    for _ in $(seq 1 60); do vm ssh true 2>/dev/null && break; sleep 2; done
    cp "${VM_DIR}/serial.log" "${VM_DIR}/serial-$2.log"
    check "it starts" "luksboot" "$(vm ssh hostname 2>/dev/null || true)"
    KEY=$(vm ssh 'tr " " "\n" < /proc/cmdline | grep -E "^(rd.info|rd.luks.key=.*|console=ttyS0.*)$" | sort | paste -sd" "' || true)
    echo "  passphrase asked for: ${ASKED}"
    PROBED=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "${VM_DIR}/serial-$2.log" | grep -a -o 'Probing /dev/[^ ]* for' | sort -u | cut -d' ' -f2 | paste -sd' ' -) || true
    echo "  looked for the key on: ${PROBED:-no disk}"
}
TOLD="console=ttyS0,115200 rd.info rd.luks.key=/boot/luks-keyfile"

say "The parameter from before the fix (on a copy of the disk)"
vm stop; vm copy target target-old
boot target-old change
vm ssh "sed -i 's#\(rd.luks.key=[^ :]*\):/#\1#' /etc/default/grub && grub-mkconfig -o /boot/grub/grub.cfg && sync" >/dev/null 2>&1; vm stop
boot target-old old
check "the old parameter is in use, and dracut tells what it does" "${TOLD}" "${KEY}"
# Also proof that the check below can see it
check "the disk of the other system is looked into" "yes" "$([[ "${PROBED}" == */dev/vdb* ]] && echo yes || echo no)"
vm stop

say "Cold start as installed"
boot target new
check "the parameter with :/ is in use" "${TOLD}:/" "${KEY}"
check "GRUB asks, the initramfs does not" "grub" "${ASKED}"
check "no disk is mounted to look for the key" "" "${PROBED}"
vm stop
if [[ ${BAD} -eq 0 ]]; then echo "ALL PASSED"; else echo "FAILED"; exit 1; fi
