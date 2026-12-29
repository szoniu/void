#!/usr/bin/env bash
# tests/test_interrupted.sh — packages after a power cut in the kernel, desktop or
# any later phase (void#51)
#
# The xbps tools are stubs; what they say is copied from xbps 0.60.7. The same
# function against the real ones: tests/e2e/xbps-repair.sh (Docker).
set -Eeuo pipefail
shopt -s inherit_errexit   # as in install.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="${T}/test.log" SKIPPED_LOG="${T}/skipped.log" CHECKPOINT_DIR="${T}/cp" MOUNTPOINT="${T}/mnt"
export DRY_RUN=0 NON_INTERACTIVE=1 XBPS_ROOT="${T}/root"
: > "${LOG_FILE}"
for _m in constants logging utils xbps; do source "${LIB_DIR}/${_m}.sh"; done

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then
        echo "  PASS: $1"; (( PASS++ )) || true
    else
        echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true
    fi
}

mkdir -p "${T}/bin"
printf '#!/bin/bash\necho "xbps-install $*" >> "%s/calls"\n[[ "$1" != -fy ]] || touch "%s/fixed"\n' "${T}" "${T}" > "${T}/bin/xbps-install"
printf '#!/bin/bash\necho "xbps-reconfigure $*" >> "%s/calls"\n' "${T}" > "${T}/bin/xbps-reconfigure"
# Findings once, and again after the repair when STUBBORN names a package
cat > "${T}/bin/xbps-pkgdb" <<STUB
#!/bin/bash
[[ -n "\${HEALTHY:-}" ]] && exit 0
if [[ -e "${T}/fixed" ]]; then
    [[ -n "\${STUBBORN:-}" ]] || exit 0
    echo "ERROR: \${STUBBORN}: unexistent file /etc/x" >&2; exit 1
fi
cat >&2 <<'OUT'
ERROR: openssh: unexistent file /usr/bin/scp.
ERROR: openssh: hash mismatch for /usr/bin/ssh.
ERROR: openssh: files check FAILED.
ERROR: zramen: hash mismatch for /etc/sv/zramen/conf.
ERROR: zramen: files check FAILED.
ERROR: avahi: unexistent file /etc/avahi/avahi-daemon.conf
ERROR: avahi: conf files check FAILED.
Failed to check \`avahi'
OUT
exit 1
STUB
chmod +x "${T}/bin/"*

# _repair [VAR=value...] — a system whose zramen is from a finished step, openssh and
# avahi from the interrupted one
_repair() {
    local f r="${T}/root"
    rm -rf "${r}" "${T}/cp" "${T}/calls" "${T}/fixed" "${SKIPPED_LOG}"
    mkdir -p "${r}"/{etc/avahi,var/db/xbps/https___repo,var/cache/xbps,home/jan} "${T}/cp"
    : > "${r}/etc/exports"; echo x > "${r}/var/db/xbps/.zramen-files.plist"; echo x > "${r}/var/cache/xbps/old.xbps"
    touch "${T}/cp/xbps_update" "${T}/cp/kernel"
    sleep 0.1
    : > "${r}/etc/avahi/avahi-daemon.conf"; touch -d 2020-05-31 "${r}/etc/avahi/avahi-daemon.conf"
    echo set > "${r}/etc/hostname"; : > "${r}/home/jan/empty"
    for f in openssh avahi; do echo x > "${r}/var/db/xbps/.${f}-files.plist"; done
    echo x > "${r}/var/cache/xbps/openssh.xbps"; : > "${r}/var/db/xbps/https___repo/x86_64-repodata"
    touch "${T}/cp/preflight"        # every run sets it anew: it says nothing about packages
    # shellcheck disable=SC2163
    ( for f in "$@"; do export "$f"; done; PATH="${T}/bin:${PATH}"; xbps_repair_interrupted ) > "${T}/out" 2>&1 || echo "code $?"
}

echo "=== Empty files of the interrupted phase ==="
_repair
_has() { [[ -e "${T}/root/$1" ]] && echo yes || echo no; }
# xbps takes it for the user's own file and leaves it, also when it installs the package anew
assert_eq "an empty file in /etc is removed" "no" "$(_has etc/avahi/avahi-daemon.conf)"
assert_eq "one from a finished step stays" "yes" "$(_has etc/exports)"
assert_eq "files with something in them stay" "yes" "$(_has etc/hostname)"
assert_eq "homes are left alone" "yes" "$(_has home/jan/empty)"
assert_eq "downloaded packages: only those of the interrupted phase go" "yes no" "$(_has var/cache/xbps/old.xbps) $(_has var/cache/xbps/openssh.xbps)"
assert_eq "the index of the repository goes as well" "no" "$(_has var/db/xbps/https___repo)"

echo "=== Damaged packages ==="
# A plain xbps-install says "already installed" and ends with 0
assert_eq "index, forced reinstallation of those from the interrupted phase, configuration" \
    "xbps-install -S|xbps-install -fy avahi openssh|xbps-reconfigure -a" "$(paste -sd'|' "${T}/calls")"
assert_eq "all well: nothing for the last message" "no" "$([[ -e "${SKIPPED_LOG}" ]] && echo yes || echo no)"
_repair HEALTHY=1
assert_eq "nothing damaged: nothing reinstalled" "xbps-install -S|xbps-reconfigure -a" "$(paste -sd'|' "${T}/calls")"
_repair STUBBORN=openssh
assert_eq "still damaged afterwards: goes on, but the last message says so" "1" "$(grep -c 'openssh' "${SKIPPED_LOG}" || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
