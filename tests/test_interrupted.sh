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
printf '#!/bin/bash\necho "xbps-install $*" >> "%s/calls"\n[[ "$1" != -fy ]] || touch "%s/fixed"\n[[ -z "${OFFLINE:-}" || "$1" != -Sy ]]\n' "${T}" "${T}" > "${T}/bin/xbps-install"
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
ERROR: pam-base: unexistent file /etc/pam.d/system-auth
ERROR: file: hash mismatch for /usr/bin/file.
ERROR: nspr: cannot read /var/db/xbps/.nspr-files.plist, ignoring...
ERROR: mango: unexistent file /usr/share/wayland-sessions/mango.desktop.
OUT
exit 1
STUB
cat > "${T}/bin/xbps-query" <<STUB
#!/bin/bash
case "\$*" in
    "-o /etc/pam.d/system-auth") echo "pam-base-0.4_3: /etc/pam.d/system-auth (configuration file)" ;;
    "-o /etc/avahi/avahi-daemon.conf") echo "avahi-0.8_2: /etc/avahi/avahi-daemon.conf (configuration file)" ;;
    "-p pkgver "*) echo "\${3}-\${MM_VERSION:-1.0}_1" ;;
esac
STUB
chmod +x "${T}/bin/"*

# _repair [VAR=value...] — a system whose zramen is from a finished step, openssh and
# avahi from the interrupted one
_repair() {
    local f r="${T}/root"
    rm -rf "${r}" "${T}/cp" "${T}/calls" "${T}/fixed" "${SKIPPED_LOG}"; : > "${T}/rc"
    mkdir -p "${r}"/{etc/avahi,etc/pam.d,etc/sv/zramen,usr/bin,var/db/xbps/https___repo,var/cache/xbps,home/jan} "${T}/cp"
    : > "${r}/etc/exports"; echo x > "${r}/var/cache/xbps/old.xbps"; echo zstd > "${r}/etc/sv/zramen/conf"
    for f in zramen pam-base file mango; do echo x > "${r}/var/db/xbps/.${f}-files.plist"; done
    touch "${T}/cp/xbps_update" "${T}/cp/kernel"
    sleep 0.1
    if [[ "$*" != *HEALTHY* ]]; then : > "${r}/etc/avahi/avahi-daemon.conf"; touch -d 2020-05-31 "${r}/etc/avahi/avahi-daemon.conf"; fi
    # Files of packages from a finished step, written again by the interrupted one
    if [[ "$*" != *HEALTHY* ]]; then : > "${r}/etc/pam.d/system-auth"; : > "${r}/usr/bin/file"; fi
    echo set > "${r}/etc/hostname"; : > "${r}/home/jan/empty"
    : > "${r}/var/db/xbps/.nspr-files.plist"
    for f in openssh avahi; do echo x > "${r}/var/db/xbps/.${f}-files.plist"; done
    echo x > "${r}/var/cache/xbps/openssh.xbps"; : > "${r}/var/db/xbps/https___repo/x86_64-repodata"
    touch "${T}/cp/preflight"        # every run sets it anew: it says nothing about packages
    # Not `( … ) || …`: that switches errexit off inside, and the installer runs with it
    set +e
    # shellcheck disable=SC2163
    ( set -e; for f in "$@"; do export "$f"; done; PATH="${T}/bin:${PATH}"; xbps_repair_interrupted ) > "${T}/out" 2>&1
    f=$?; set -e
    [[ ${f} -eq 0 ]] || echo "code ${f}" > "${T}/rc"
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
assert_eq "the index of the repository stays: xbps replaces a damaged one, and without a network it is all there is" "yes" "$(_has var/db/xbps/https___repo)"

echo "=== Damaged packages ==="
# A plain xbps-install says "already installed" and ends with 0
# zramen: a setting of a finished step. mango: its session file is removed on purpose.
# file and pam-base are from a finished step too, but what is damaged is newer.
_before="xbps-install -Sy|xbps-install -yu xbps|xbps-install -yu"
assert_eq "update, forced reinstallation of what the interruption damaged, configuration" \
    "${_before}|xbps-install -fy avahi file nspr openssh pam-base|xbps-reconfigure -a" "$(paste -sd'|' "${T}/calls")"
assert_eq "what was changed on purpose is named in the log" "1" "$(grep -c 'left alone: mango zramen' "${T}/out" || true)"
assert_eq "all well: nothing for the last message" "no" "$([[ -e "${SKIPPED_LOG}" ]] && echo yes || echo no)"
_repair HEALTHY=1
assert_eq "nothing damaged: nothing reinstalled" "${_before}|xbps-reconfigure -a" "$(paste -sd'|' "${T}/calls")"
_repair HEALTHY=1 OFFLINE=1
assert_eq "no network, nothing damaged: goes on" "" "$(cat "${T}/rc")"
_repair MM_VERSION=1.25.95.20261101
assert_eq "a package from our own repository comes from there again" "1" "$(grep -c -- "-fy -R ${DATA_DIR}/modemmanager avahi" "${T}/calls" || true)"
_repair STUBBORN=openssh
assert_eq "still damaged afterwards: goes on, but the last message says so" "1" "$(grep -c 'openssh' "${SKIPPED_LOG}" || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
