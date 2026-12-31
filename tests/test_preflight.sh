#!/usr/bin/env bash
# tests/test_preflight.sh — is there a network, also when it drops ping; and windows where
# there is nobody to look at them (void#47)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _VOID_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0
export LOCK_FILE="${T}/lock"    # not the one of an installer, or of this test, running next to it
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

echo "=== A network that drops ping ==="
# _net <ping works?> <port 443 of the repository answers?> — 0 there is a network, 1 there is none
_net() {
    ( ping() { return "$PING"; }; PING="$1" PORT="$2"
      timeout() { echo "$*" >> "${T}/asked"; return "${PORT}"; }
      if has_network; then echo 0; else echo 1; fi )
}
assert_eq "ping works" 0 "$(_net 0 1)"
assert_eq "ping dropped, the repository answers" 0 "$(_net 1 0)"
assert_eq "…asked with a time limit, and without curl: the live medium of Void may have none" "yes" \
    "$([[ "$(tail -1 "${T}/asked")" == [0-9]*" bash "*/dev/tcp/repo-default.voidlinux.org/443* ]] && echo yes || echo no)"
assert_eq "nothing works" 1 "$(_net 1 1)"
# The real thing: a port that listens and one that does not
_port() { ( ping() { return 1; }; timeout() { local a=("$@"); a[-1]="${a[-1]//repo-default.voidlinux.org\/443/127.0.0.1\/$PORT}"; command timeout "${a[@]}"; }; PORT="$1"; has_network && echo yes || echo no ); }
assert_eq "a closed port is no network" "no" "$(_port 1)"

echo "=== Nameservers ==="
# _dns <names resolve: 0 yes> <port 53 of 8.8.8.8 answers> [what is in resolv.conf] — exit code, then what is in the file
_dns() {
    ( local names="$1" raw="$2" rc=0; RESOLV_CONF="${T}/resolv.conf"; printf '%s' "${3:-}" > "${RESOLV_CONF}"
      timeout() { if [[ "$2" == getent ]]; then return "${names}"; fi; return "${raw}"; }
      ping() { return 1; }
      ensure_dns > /dev/null 2>&1 || rc=$?
      echo "${rc} $(paste -sd'|' "${RESOLV_CONF}")" )
}
assert_eq "names resolve, ping dropped: nothing to do" "0 " "$(_dns 0 1)"
assert_eq "names do not resolve, the network is up: one more nameserver" "0 nameserver 8.8.8.8" "$(_dns 1 0)"
assert_eq "…next to the one that is there" "0 nameserver 10.0.0.1|nameserver 8.8.8.8" "$(_dns 1 0 $'nameserver 10.0.0.1\n')"
assert_eq "…also when its last line has no end" "0 nameserver 10.0.0.1|nameserver 8.8.8.8" "$(_dns 1 0 'nameserver 10.0.0.1')"
assert_eq "…and once" "0 nameserver 8.8.8.8" "$(_dns 1 0 $'nameserver 8.8.8.8\n')"
assert_eq "no network: the installer goes on to say so" "0 " "$(_dns 1 1)"
assert_eq "resolv.conf cannot be written: the installer goes on" "0" \
    "$( ( set +e; timeout() { [[ "$2" == bash ]]; }; ping() { return 1; }; RESOLV_CONF="${T}/no/such/dir/resolv.conf"; set -e; ensure_dns ) >/dev/null 2>&1; echo $?)"

echo "=== No terminal ==="
# In a session of its own there is none, whatever this test is run from. With gum, the usual one
_alone() {
    printf '%s\n' "set -euo pipefail; export _VOID_INSTALLER=1 LIB_DIR='${LIB_DIR}' DATA_DIR='${DATA_DIR}' LOG_FILE='${T}/log' NON_INTERACTIVE=1 TERM=xterm" \
        'for m in constants logging utils dialog; do source "${LIB_DIR}/${m}.sh"; done; init_dialog' "$1" 'echo WENT-ON' > "${T}/alone.sh"
    setsid -w timeout 20 bash "${T}/alone.sh" < /dev/null > "${T}/said" 2>&1 || true
    grep -oE 'WENT-ON|the text of the window|/dev/tty: .*' "${T}/said" | paste -sd'|' -
}
assert_eq "a message is printed, and it goes on" "the text of the window|WENT-ON" "$(_alone 'dialog_msgbox "Title" "the text of the window"')"
assert_eq "…a note between two phases, too" "the text of the window|WENT-ON" "$(_alone 'dialog_infobox "Title" "the text of the window"')"
_alone 'dialog_msgbox "Title" "first line\n\nlast line, a disk called \x1b[2J"' >/dev/null
assert_eq "…line by line" "first line||last line" "$(sed -n '/^first/,/^last/p' "${T}/said" | cut -d, -f1 | paste -sd'|' -)"
assert_eq "…and the label of a disk gives no orders to the terminal" "0" "$(grep -c $'\x1b' "${T}/said" || true)"
assert_eq "giving the terminal back says nothing when there is none" "WENT-ON" "$(_alone restore_terminal)"
printf '%s\n' "FILESYSTEM='ext5'" > "${T}/bad.conf"
setsid -w timeout 30 bash "${SCRIPT_DIR}/install.sh" --install --non-interactive --dry-run --config "${T}/bad.conf" < /dev/null > "${T}/said" 2>&1 || true
assert_eq "a wrong config: the reason is said, not something about /dev/tty" "invalid configuration|" \
    "$(grep -oE 'invalid configuration' "${T}/said" | head -1)|$(grep -o '/dev/tty.*' "${T}/said" | head -1 || true)"

# Every window would answer itself, and the wizard went round between its first two screens
setsid -w timeout 20 bash "${SCRIPT_DIR}/install.sh" --configure --dry-run < /dev/null > "${T}/said" 2>&1 && rc=0 || rc=$?
assert_eq "the wizard: says that it needs a terminal, and ends" "1 1" "${rc} $(grep -c 'needs a terminal' "${T}/said" || true)"
# _reboot <NON_INTERACTIVE> — is anybody asked at the end?
_reboot() { ( eval "$(sed -n '/^run_post_install() {/,/^}/p' "${SCRIPT_DIR}/install.sh")"; MOUNTPOINT="${T}/none"; SKIPPED_LOG="${T}/none"; NON_INTERACTIVE="$1"
    unmount_filesystems() { :; }; show_installation_result() { :; }; dialog_yesno() { echo ASKED >&3; return 1; }; reboot() { echo REBOOT >&3; }; has_terminal() { :; }
    run_post_install 3>&1 >/dev/null 2>&1 ) || true; }
assert_eq "--non-interactive does not wait for an answer about the restart" "" "$(_reboot 1)"
assert_eq "…somebody there is asked" "ASKED" "$(_reboot 0)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
