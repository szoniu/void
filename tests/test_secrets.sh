#!/usr/bin/env bash
# tests/test_secrets.sh — hash hasła nie wycieka do logu ani do cudzych oczu.
#
# try() zapisuje do logu całe polecenie, więc hash podany w argumencie lądował
# w /var/log/void-installer.log gotowego systemu, czytelnym dla każdego
# (void-oneau, 30.10.2026).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export NON_INTERACTIVE=1
TEST_TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TEST_TMPDIR}"' EXIT
export LOG_FILE="${TEST_TMPDIR}/test.log"
export SKIPPED_LOG="${TEST_TMPDIR}/skipped.log"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/config.sh"
source "${LIB_DIR}/preset.sh"
source "${LIB_DIR}/system.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"; (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"; (( FAIL++ )) || true
    fi
}

# "rw-------" z ls zamiast stat: składnia stat różni się między GNU a BSD.
_mode() { command ls -l "$1" | cut -c2-10; }

echo "=== Log: tylko dla właściciela ==="
(
    umask 022
    init_logging >/dev/null 2>&1
)
assert_eq "nowy log ma prawa 600" "rw-------" "$(_mode "${LOG_FILE}")"
chmod 644 "${LOG_FILE}"
( LOG_APPEND=1; init_logging >/dev/null 2>&1 )
assert_eq "log z przerwanej instalacji też" "rw-------" "$(_mode "${LOG_FILE}")"

echo "=== Hasła: hash dociera do chpasswd, ale nie do logu ani argumentów ==="

# Zaślepki są programami, nie funkcjami: chpasswd uruchamia osobna powłoka.
# ps w zaślepce widzi argumenty tej powłoki, tak jak zobaczyłby je każdy.
BIN="${TEST_TMPDIR}/bin"; mkdir -p "${BIN}"
cat > "${BIN}/chpasswd" <<'STUB'
#!/usr/bin/env bash
cat >> "${TEST_TMPDIR}/chpasswd.in"
ps -o args= -p "${PPID}" >> "${TEST_TMPDIR}/argv" 2>/dev/null || true
STUB
chmod +x "${BIN}/chpasswd"
export TEST_TMPDIR

ROOT_PASSWORD_HASH='$6$sol$HASHROOTA' USERNAME="maciej" USER_PASSWORD_HASH='$6$sol$HASHKONTA'
USER_GROUPS="wheel"
(
    export PATH="${BIN}:${PATH}"
    getent() { :; }
    id() { return 1; }
    useradd() { :; }
    # Reszta funkcji pisze po /etc i woła menedżer pakietów.
    xbps-install() { :; }; _configure_sudo_wheel() { :; }
    DRY_RUN=0
    export SYS_ROOT="${T:-${TEST_TMPDIR:-/nonexistent}}/empty"    # never the accounts of the machine this runs on
    system_create_users >/dev/null 2>&1
) || true
assert_eq "chpasswd dostaje oba konta z hashami" \
    'root:$6$sol$HASHROOTA|maciej:$6$sol$HASHKONTA' "$(paste -sd'|' - < "${TEST_TMPDIR}/chpasswd.in")"
assert_eq "w logu nie ma hasha"          "0" "$(grep -c 'HASHROOTA\|HASHKONTA' "${LOG_FILE}" || true)"
assert_eq "w argumentach procesu nie ma hasha" "0" "$(grep -c 'HASHROOTA\|HASHKONTA' "${TEST_TMPDIR}/argv" || true)"
assert_eq "log mówi, czyje hasło ustawiono" "tak" \
    "$(grep -q 'password' "${LOG_FILE}" && echo tak || echo nie)"

echo "=== Preset: hashe haseł tylko na życzenie (void#47) ==="
preset_export "${TEST_TMPDIR}/bez.conf" >/dev/null 2>&1
assert_eq "bez słowa o hasłach: hasha nie ma, także w komentarzu" "0" \
    "$(grep -c 'HASHROOTA\|HASHKONTA\|PASSWORD_HASH' "${TEST_TMPDIR}/bez.conf" || true)"
assert_eq "…a reszta konta zostaje" "USERNAME='maciej'" "$(grep '^USERNAME=' "${TEST_TMPDIR}/bez.conf" || true)"
assert_eq "…i plik mówi, że o hasła zapyta kreator" "1" "$(grep -c '^# .*asks for' "${TEST_TMPDIR}/bez.conf" || true)"
preset_export "${TEST_TMPDIR}/inne.conf" yes >/dev/null 2>&1
assert_eq "zgodą jest tylko with-passwords, nie byle co" "0" "$(grep -c 'HASHROOTA\|HASHKONTA' "${TEST_TMPDIR}/inne.conf" || true)"
( IFS=:; preset_export "${TEST_TMPDIR}/ifs.conf" >/dev/null 2>&1 )
assert_eq "…także gdy wołający zmienił IFS" "0" "$(grep -c 'HASHROOTA\|HASHKONTA' "${TEST_TMPDIR}/ifs.conf" || true)"
assert_eq "wczytany w nowej sesji: brakuje samych haseł" "ROOT_PASSWORD_HASH USER_PASSWORD_HASH" "$(
    unset "${ACCOUNT_VARS[@]}"; preset_import "${TEST_TMPDIR}/bez.conf" >/dev/null 2>&1
    for v in "${ACCOUNT_VARS[@]}"; do [[ -n "${!v:-}" ]] || echo "${v}"; done | paste -sd' ' -)"
assert_eq "wczytany po innym w tej samej sesji: nie dziedziczy cudzych haseł" "maciej brak brak" "$(
    USERNAME=alice ROOT_PASSWORD_HASH='$6$cudzy$1' USER_PASSWORD_HASH='$6$cudzy$2'
    preset_import "${TEST_TMPDIR}/bez.conf" >/dev/null 2>&1; echo "${USERNAME} ${ROOT_PASSWORD_HASH:-brak} ${USER_PASSWORD_HASH:-brak}")"
echo 'HOSTNAME="$(id)"' > "${TEST_TMPDIR}/zly.conf"
assert_eq "…a gdy się nie wczytał, nic się nie zmienia" '$6$moj$1 $6$moj$2' "$(
    ROOT_PASSWORD_HASH='$6$moj$1' USER_PASSWORD_HASH='$6$moj$2'
    preset_import "${TEST_TMPDIR}/zly.conf" >/dev/null 2>&1 || true; echo "${ROOT_PASSWORD_HASH:-brak} ${USER_PASSWORD_HASH:-brak}")"

echo "=== Preset z hashami: tylko dla właściciela ==="
(
    umask 022
    preset_export "${TEST_TMPDIR}/nowy.conf" with-passwords >/dev/null 2>&1
    : > "${TEST_TMPDIR}/stary.conf"
    preset_export "${TEST_TMPDIR}/stary.conf" with-passwords >/dev/null 2>&1
)
assert_eq "nowy preset ma prawa 600" "rw-------" "$(_mode "${TEST_TMPDIR}/nowy.conf")"
assert_eq "nadpisany preset też"     "rw-------" "$(_mode "${TEST_TMPDIR}/stary.conf")"
assert_eq "oba hashe są w presecie"  "2" \
    "$(grep -c '^[A-Z]*_PASSWORD_HASH=.*HASH\(ROOTA\|KONTA\)' "${TEST_TMPDIR}/nowy.conf" || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
