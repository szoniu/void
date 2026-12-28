#!/usr/bin/env bash
# tests/e2e/vm.sh — virtual machine with one or more disks for installer tests
#
#   vm.sh setup                    live ISO (SHA-256 checked), its kernel, an SSH key
#   vm.sh new <disk> <GB>          (re)create an empty disk
#   vm.sh copy <disk> <new disk>   copy-on-write copy of a disk
#   vm.sh live <disk>...           start the live ISO; the first disk is /dev/vda,
#                                  the second /dev/vdb — swap them to change names
#   vm.sh ssh [command]            root in the machine
#   vm.sh upload [repo]            copy the installer to /root/void in the machine
#   vm.sh stop                     pull the plug (no shutdown in the guest)
#
# Everything lives in $VM_DIR (disks are files) and listens on 127.0.0.1 only.
# Partitioning always happens inside the machine, never on the host's disks.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM_DIR="${VM_DIR:-${HOME}/vm/void}"
NAME="${VM_NAME:-vm-void}"
SSH_PORT="${SSH_PORT:-2244}"
CPUS=4
GUEST_MEM="4G"
# The host does other work too: a hard limit on the whole QEMU process
LIMITS=(-p MemoryMax=5G -p MemorySwapMax=0 -p "CPUQuota=$(( CPUS * 100 ))%" -p CPUWeight=20)

LIVE_URL="https://repo-default.voidlinux.org/live/current"
LIVE_ISO="void-live-x86_64-20250202-base.iso"
LIVE_CMDLINE="root=live:CDLABEL=VOID_LIVE ro init=/sbin/init rd.luks=0 rd.md=0 rd.dm=0 loglevel=4 vconsole.keymap=us locale.LANG=en_US.UTF-8 rd.live.overlay.overlayfs=1 console=tty0 console=ttyS0,115200"
SSH_OPTS=(-i "${VM_DIR}/id_vm" -p "${SSH_PORT}" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5
          -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

die() { echo "vm.sh: $*" >&2; exit 1; }

first_of() { local f; for f in "$@"; do if [[ -e "${f}" ]]; then echo "${f}"; return 0; fi; done; die "none of: $*"; }
qemu() { command -v qemu-system-x86_64 || first_of /usr/libexec/qemu-kvm; }
ovmf() { first_of "/usr/share/edk2/ovmf/OVMF_$1.fd" "/usr/share/OVMF/OVMF_$1.fd" "/usr/share/edk2/x64/OVMF_$1.4m.fd"; }
# The name goes into a path and into QEMU options, where a comma separates fields
disk() { [[ "${1:-}" =~ ^[a-z0-9-]{1,10}$ ]] || die "disk name: up to 10 of a-z 0-9 -"; echo "${VM_DIR}/$1.qcow2"; }
running() { systemctl --user is-active --quiet "${NAME}.service"; }

setup() {
    mkdir -p "${VM_DIR}"; cd "${VM_DIR}"
    if [[ ! -f "${LIVE_ISO}" ]]; then
        local sum
        curl -fsSL -o sha256sum.txt "${LIVE_URL}/sha256sum.txt"
        sum=$(sed -n "s/^SHA256 (${LIVE_ISO}) = //p" sha256sum.txt)
        [[ -n "${sum}" ]] || die "no checksum for ${LIVE_ISO}"
        curl -fsSL -C - -o "${LIVE_ISO}.part" "${LIVE_URL}/${LIVE_ISO}"
        echo "${sum}  ${LIVE_ISO}.part" | sha256sum -c - || die "bad checksum of ${LIVE_ISO}.part"
        mv "${LIVE_ISO}.part" "${LIVE_ISO}"
    fi
    [[ -f vmlinuz ]] || python3 "${HERE}/iso.py" "${LIVE_ISO}" /boot/vmlinuz vmlinuz
    [[ -f initrd ]]  || python3 "${HERE}/iso.py" "${LIVE_ISO}" /boot/initrd initrd
    [[ -f id_vm ]]   || ssh-keygen -q -t ed25519 -N "" -C "${NAME}" -f id_vm
    echo "ready: ${VM_DIR}"
}

live() {
    running && die "already running (vm.sh stop)"
    [[ -w /dev/kvm ]] || die "no access to /dev/kvm"
    [[ $# -gt 0 ]] || die "which disks?"
    cd "${VM_DIR}"
    cp "$(ovmf VARS)" vars.fd; chmod u+w vars.fd

    # shellcheck disable=SC2054  # commas belong to QEMU options
    local -a q=(
        -name "${NAME}" -machine q35,accel=kvm -cpu host -smp "${CPUS}" -m "${GUEST_MEM}"
        -drive "if=pflash,format=raw,readonly=on,file=$(ovmf CODE)"
        -drive "if=pflash,format=raw,file=${VM_DIR}/vars.fd"
        -device virtio-rng-pci -display none
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" -device virtio-net-pci,netdev=n0
        -chardev "socket,id=s0,path=${VM_DIR}/serial.sock,server=on,wait=off,logfile=${VM_DIR}/serial.log"
        -serial chardev:s0
        -cdrom "${VM_DIR}/${LIVE_ISO}" -kernel "${VM_DIR}/vmlinuz" -initrd "${VM_DIR}/initrd" -append "${LIVE_CMDLINE}"
    )
    local d file n=0
    for d in "$@"; do
        file=$(disk "${d}")
        [[ -f "${file}" ]] || die "no disk ${d} (vm.sh new ${d} <GB>)"
        # By this serial number guest.sh knows a disk it is allowed to erase
        q+=(-drive "file=${file},if=none,id=d${n},format=qcow2,discard=unmap"
            -device "virtio-blk-pci,drive=d${n},serial=VOID-TEST-${d}")
        n=$(( n + 1 ))
    done

    rm -f serial.sock serial.log
    systemctl --user reset-failed "${NAME}.service" 2>/dev/null || true
    systemd-run --user --quiet --collect --unit="${NAME}" "${LIMITS[@]}" -- "$(qemu)" "${q[@]}"
    sleep 2
    running || { journalctl --user -u "${NAME}" -n 20 --no-pager >&2; die "QEMU did not start"; }

    python3 "${HERE}/konsola.py" "${VM_DIR}/serial.sock" "${VM_DIR}/id_vm.pub" root voidlinux
    for n in $(seq 1 30); do
        if ssh "${SSH_OPTS[@]}" root@127.0.0.1 true 2>/dev/null; then echo "live: $*"; return 0; fi
        sleep 1
    done
    die "SSH does not answer"
}

upload() {
    local repo="${1:-${HERE}/../..}"
    tar -C "${repo}" -cf - install.sh configure.sh lib tui data hooks presets tests | \
        ssh "${SSH_OPTS[@]}" root@127.0.0.1 'rm -rf /root/void && mkdir -p /root/void && tar -C /root/void -xf -'
}

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
cmd="${1:-}"
if [[ $# -gt 0 ]]; then shift; fi
case "${cmd}" in
    setup)  setup ;;
    new)    f=$(disk "$1"); rm -f "${f}"; qemu-img create -q -f qcow2 "${f}" "${2:?GB}G" ;;
    copy)   f=$(disk "$2"); rm -f "${f}"; qemu-img create -q -f qcow2 -F qcow2 -b "$(disk "$1")" "${f}" ;;
    live)   live "$@" ;;
    ssh)    exec ssh "${SSH_OPTS[@]}" root@127.0.0.1 "$@" ;;
    tty)    exec ssh -tt "${SSH_OPTS[@]}" root@127.0.0.1 "$@" ;;
    upload) upload "$@" ;;
    stop)   if running; then systemctl --user kill -s KILL "${NAME}.service"; fi
            for _ in $(seq 1 20); do running || exit 0; sleep 0.5; done; die "still running" ;;
    *)      sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
