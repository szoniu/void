#!/usr/bin/env bash
# tests/e2e/xbps-repair.sh — a cut-off package installation against the real xbps
# (void#51), in a Docker container: no disk, no root on the host, a few minutes
#
# The container plays the live ISO and /target the disk. Files written by the
# interrupted phase are emptied, as ext4 leaves them after a power cut, and the
# installer's own functions have to bring the system back.
set -Eeuo pipefail
shopt -s inherit_errexit
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

if [[ "${1:-}" != inside ]]; then
    exec docker run --rm --name "${NAME:-void-xbps-repair}" --cpus 2 --cpu-shares 200 --memory 2g \
        -v "${REPO}:/repo:ro" ghcr.io/void-linux/void-glibc-full:latest \
        /bin/sh -c 'xbps-install -Syu xbps >/dev/null 2>&1; xbps-install -y bash >/dev/null 2>&1; exec bash /repo/tests/e2e/xbps-repair.sh inside'
fi

export _VOID_INSTALLER=1 LIB_DIR=/repo/lib DATA_DIR=/repo/data TUI_DIR=/repo/tui SCRIPT_DIR=/repo
export MOUNTPOINT=/target DRY_RUN=0 NON_INTERACTIVE=1 LOG_FILE=/tmp/log SKIPPED_LOG=/tmp/skipped KERNEL_TYPE=mainline
export CHECKPOINT_DIR=/target/tmp/void-installer-checkpoints
: > "${LOG_FILE}"; mkdir -p "${CHECKPOINT_DIR}" /target/tmp/repo
xbps-install -y tar xz curl findutils coreutils > /tmp/setup 2>&1 || { tail -5 /tmp/setup; exit 1; }
for m in constants logging utils resume dialog config hardware disk luks swap rootfs xbps chroot hooks; do source "${LIB_DIR}/${m}.sh"; done
source "${TUI_DIR}/progress.sh"
chroot_teardown() { :; }          # nothing is mounted here
cp -a /repo/lib /repo/data /target/tmp/repo/
cp -L /etc/resolv.conf /tmp/resolv.conf

trap 'echo "=== stopped at line ${LINENO}, end of the log of the chroot:"; tail -25 /tmp/chroot.log; exit 1' ERR
BAD=0
check() { if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; else echo "  FAIL: $1 — expected '$2', got '$3'"; BAD=1; fi; }
# in_target <commands> — as the inner process: the libraries, in the chroot
in_target() {
    mkdir -p /target/etc; cp /tmp/resolv.conf /target/etc/resolv.conf
    chroot /target /usr/bin/env CHECKPOINT_DIR=/tmp/void-installer-checkpoints LIB_DIR=/tmp/repo/lib DATA_DIR=/tmp/repo/data \
        /bin/bash -Eeuo pipefail -c 'for m in constants logging utils xbps; do source "$LIB_DIR/$m.sh"; done; '"$1" >> /tmp/chroot.log 2>&1
}
# damage <checkpoint> <directory...> — empty half of the files written since then. The
# package database and the account files are written aside, synced and renamed.
damage() {
    local ref="$1"; shift
    ( cd /target; find "$@" -xdev -type f -size +0 -cnewer "${ref}" ! -name pkgdb-0.38.plist ! -path 'etc/passwd*' ! -path 'etc/shadow*' ! -path 'etc/group*' ! -path 'etc/gshadow*' | sort > /tmp/written; shuf -n "$(( $(wc -l < /tmp/written) / 2 ))" --random-source=/repo/data/gum.tar.gz /tmp/written > /tmp/victims
      cat >> /tmp/victims <<< "${ALSO:-}"; sed -i '/^$/d' /tmp/victims; xargs -d '\n' truncate -s 0 < /tmp/victims )
    echo "  emptied $(wc -l < /tmp/victims) of $(wc -l < /tmp/written) files, in /etc: $(grep -c '^etc/' /tmp/victims || true)"
}
problems() { { chroot /target xbps-pkgdb -a 2>&1 || true; } | grep -v '^Failed' || true; }
empty_conf() {   # empty files in /etc that a package ships with something in them
    local p f; for f in $(cd /target; find etc -xdev -type f -empty); do
        p=$(chroot /target xbps-query -o "/$f" | sed -n '1s/-[^-]*:.*//p'); [[ -z "$p" ]] || echo "$p:/$f"; done
}

echo "=== Cut off during the first update ==="
rootfs_download; rootfs_verify; rootfs_extract; checkpoint_set rootfs_extract
in_target xbps_update
damage "${CHECKPOINT_DIR}/rootfs_extract" boot var/cache/xbps
ALSO=$'usr/bin/bash\nusr/bin/xbps-install\netc/sudoers\netc/pam.d/system-login' damage "${CHECKPOINT_DIR}/rootfs_extract" etc usr
check "as found on a real disk: the chroot has no shell" "no" "$(chroot /target /bin/bash -c true 2>/dev/null && echo yes || echo no)"
_validate_and_clean_checkpoints
for phase in rootfs_download rootfs_verify rootfs_extract; do
    if ! checkpoint_reached "${phase}"; then _execute_phase "${phase}" "${phase}" > /dev/null 2>&1; fi
done
in_target 'xbps_update; checkpoint_set xbps_update'
check "every package is whole" "" "$(problems)"
check "no empty configuration of a package" "" "$(empty_conf)"
check "/etc/sudoers is there" "yes" "$([[ -s /target/etc/sudoers ]] && echo yes || echo no)"

echo "=== Cut off during a later phase ==="
in_target 'xbps-install -y avahi'
changed=$(chroot /target xbps-query -f avahi | awk '/^\/usr\/share\/.*[a-z]$/ && !found { print; found = 1 }')
echo x >> "/target${changed}"      # a setting made by a finished step
in_target 'checkpoint_set users'
in_target 'xbps-install -y wget NetworkManager'
cp /target/var/db/xbps/pkgdb-0.38.plist /tmp/pkgdb-full
in_target 'xbps-install -y sddm'
# sddm is unpacked, but the package database does not know about it yet
cp /tmp/pkgdb-full /target/var/db/xbps/pkgdb-0.38.plist
# The last two are from the first update, damaged by the interrupted step all the same
ALSO=$'etc/wgetrc\nusr/bin/nmcli\netc/pam.d/sddm\netc/pam.d/system-auth\nusr/bin/ssh' damage "${CHECKPOINT_DIR}/users" etc usr var/cache/xbps var/db/xbps
in_target 'xbps-install -y sddm' || true
check "without the repair: broken" "yes" "$([[ -n "$(problems)$(empty_conf)" ]] && echo yes || echo no)"
in_target xbps_repair_interrupted
in_target 'xbps-install -y wget NetworkManager; xbps-install -y sddm'
check "every package is whole, except the one changed by a finished step" \
    "ERROR: avahi: hash mismatch for ${changed}. ERROR: avahi: files check FAILED." "$(problems | paste -sd' ' -)"
check "no empty configuration of a package" "" "$(empty_conf)"
check "the login of sddm is there" "yes" "$([[ -s /target/etc/pam.d/sddm ]] && echo yes || echo no)"
check "/etc/pam.d/system-auth is there" "yes" "$([[ -s /target/etc/pam.d/system-auth ]] && echo yes || echo no)"
check "nothing skipped" "no" "$([[ -s /target/tmp/skipped ]] && echo yes || echo no)"
if [[ ${BAD} -eq 0 ]]; then echo "ALL PASSED"; else tail -15 /tmp/chroot.log; echo "FAILED"; exit 1; fi
