#!/usr/bin/env bash
# tests/test_live_iso.sh — narzędzia na live medium i ekran wyboru w gumie.
#
# Dwie usterki, które widać dopiero przy klawiaturze: stary xbps z live ISO
# odmawia każdej instalacji, a gum gubi zaznaczenia pozycji z przecinkiem
# w opisie (void#35). Gum jest tu prawdziwy (z data/gum.tar.gz), na
# pseudoterminalu — zaślepka nie wie, jak gum dzieli --selected.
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
export DRY_RUN=0
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/xbps.sh"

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

echo "=== Live ISO: xbps przed brakującymi narzędziami ==="

# _live_run <kod xbps-install> <narzędzie obecne...> — katalog z zaślepkami
# jest całym PATH-em, więc „brak curl” nie zależy od maszyny z testem.
_live_run() {
    local rc="$1"; shift
    local bin="${TEST_TMPDIR}/bin" t
    rm -rf "${bin}"; mkdir -p "${bin}"
    : > "${TEST_TMPDIR}/calls"
    printf '#!/bin/bash\necho "$*" >> "%s"\nexit %s\n' "${TEST_TMPDIR}/calls" "${rc}" \
        > "${bin}/xbps-install"
    for t in "$@"; do printf '#!/bin/bash\n' > "${bin}/${t}"; done
    # chmod przed dowiązaniami: idzie za nimi, więc ruszyłby prawdziwe /usr/bin.
    chmod +x "${bin}/"*
    for t in date tee; do ln -s "$(command -v "${t}")" "${bin}/${t}"; done
    local out=0
    ( PATH="${bin}"; hash -r; ensure_live_tools ) > /dev/null 2>&1 || out=$?
    LIVE_RC="${out}"
    LIVE_CALLS="$(paste -sd'|' "${TEST_TMPDIR}/calls")"
}

_live_run 0
assert_eq "brak curl i xz: najpierw xbps, potem narzędzia" \
    "-Syu xbps|-Sy curl xz" "${LIVE_CALLS}"
assert_eq "brak curl i xz: powodzenie" "0" "${LIVE_RC}"

_live_run 0 xz
assert_eq "brak samego curl" "-Syu xbps|-Sy curl" "${LIVE_CALLS}"

_live_run 0 curl xz
assert_eq "komplet narzędzi: bez xbps-install" "" "${LIVE_CALLS}"

_live_run 1
assert_eq "błąd xbps nie jest połykany" "nonzero" \
    "$([[ "${LIVE_RC}" -ne 0 ]] && echo nonzero || echo zero)"

# --install z plikiem: program do zmniejszenia partycji też trzeba mieć, zanim ruszy plan dysku
export SHRINK_PARTITION=/dev/vda2 SHRINK_PARTITION_FSTYPE=ntfs
_live_run 0 curl xz
assert_eq "do zmniejszenia jest NTFS: ntfs-3g" "-Syu xbps|-Sy ntfs-3g" "${LIVE_CALLS}"
_live_run 0 curl xz ntfsresize
assert_eq "…program już jest: nic" "" "${LIVE_CALLS}"
SHRINK_PARTITION_FSTYPE=btrfs; _live_run 0 curl xz
assert_eq "…btrfs" "-Syu xbps|-Sy btrfs-progs" "${LIVE_CALLS}"
unset SHRINK_PARTITION SHRINK_PARTITION_FSTYPE

assert_eq "preflight woła ensure_live_tools" "1" \
    "$(sed -n '/^preflight_checks()/,/^}/p' "${SCRIPT_DIR}/install.sh" | grep -c '^ *ensure_live_tools$')"

pre=$(sed -n '/^preflight_checks()/,/^}/p' "${SCRIPT_DIR}/install.sh")
clock_line=$(grep -n '^ *sync_clock$' <<< "${pre}" | cut -d: -f1)
tools_line=$(grep -n '^ *ensure_live_tools$' <<< "${pre}" | cut -d: -f1)
assert_eq "zegar ustawiony przed pobieraniem po HTTPS" "tak" \
    "$([[ "${clock_line:-999}" -lt "${tools_line:-0}" ]] && echo tak || echo nie)"

echo "=== README: xbps przed pierwszym pakietem w każdym przepisie live ISO ==="

# W każdym bloku kodu, który woła `xbps-install -Sy <pakiet>`, wcześniej w tym
# samym bloku musi stać aktualizacja xbps.
bad=$(awk '
    /^[ >]*```/ { inblock = !inblock; updated = 0; next }
    inblock && /xbps-install -Syu xbps/ { updated = 1; next }
    inblock && /xbps-install -Sy [a-z]/ && !updated { print FNR }
' "${SCRIPT_DIR}/README.md" | paste -sd' ')
assert_eq "README bez xbps-install -Sy przed aktualizacją xbps" "" "${bad}"

echo "=== Gum: zaznaczenia z przecinkiem w opisie (void#35) ==="

if [[ "$(uname -sm)" == "Linux x86_64" ]] && command -v script &>/dev/null; then
    tar xzf "${DATA_DIR}/gum.tar.gz" -C "${TEST_TMPDIR}"
    mkdir -p "${TEST_TMPDIR}/gumbin"
    cp "$(find "${TEST_TMPDIR}" -type f -name gum | head -1)" "${TEST_TMPDIR}/gumbin/gum"

    cat > "${TEST_TMPDIR}/pick.sh" <<'PICK'
#!/usr/bin/env bash
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/dialog.sh"
export DIALOG_CMD=gum
"$@" > "${PICK_OUT}"
PICK

    # _pick <plik> <funkcja dialogu> <argumenty...> — użytkownik wraca do ekranu
    # i niczego nie zmienia, czyli sam Enter. Co sekundę, aż jest wynik: start
    # gumu trwa różnie, a wcześniejsze klawisze zjada _gum_drain_tty.
    _pick() {
        export PICK_OUT="${TEST_TMPDIR}/$1"; shift
        ( for _ in {1..15}; do sleep 1; [[ -s "${PICK_OUT}" ]] && break; printf '\r'; done ) | \
            PATH="${TEST_TMPDIR}/gumbin:${PATH}" TERM=xterm-256color COLORFGBG="15;0" \
            timeout 20 script -qec "bash '${TEST_TMPDIR}/pick.sh' $(printf '%q ' "$@")" \
            /dev/null > /dev/null 2>&1 || true
    }
    # _yesno_key <plik> <klawisz> — kod dialog_yesno w gumie po klawiszu.
    # Stdout nie jest terminalem, inaczej gum style pyta o kolor tła i czeka na
    # odpowiedź, której potok nie da.
    cat > "${TEST_TMPDIR}/yesno.sh" <<'YESNO'
#!/usr/bin/env bash
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/dialog.sh"
export DIALOG_CMD=gum
rc=0; dialog_yesno "Test" "Zapisać?" > /dev/null || rc=$?
echo "${rc}" > "${YESNO_OUT}"
YESNO
    _yesno_key() {
        export YESNO_OUT="${TEST_TMPDIR}/$1"
        ( for _ in {1..15}; do sleep 1; [[ -s "${YESNO_OUT}" ]] && break; printf '%b' "$2"; done ) | \
            PATH="${TEST_TMPDIR}/gumbin:${PATH}" TERM=xterm-256color COLORFGBG="15;0" \
            timeout 20 script -qec "bash '${TEST_TMPDIR}/yesno.sh'" \
            /dev/null > /dev/null 2>&1 || true
    }
    # Ekran zapisu presetu odróżnia Esc (wstecz) od „No” (dalej) po tym kodzie.
    _yesno_key yn_esc '\e' &
    _yesno_key yn_no '\e[B\r' &
    _pick check dialog_checklist "Test" \
        "plain"  "Bez przecinka"            "on" \
        "niri"   "niri (Waybar, fuzzel...)" "on" \
        "mango"  "mango (Waybar, rofi...)"  "off" \
        "hypr"   "Hyprland (a, b, c)"       "on" &
    _pick radio dialog_radiolist "Test" \
        "a" "Pierwsza"             "off" \
        "b" "Druga (domyślna, z przecinkiem)" "on" &
    wait
    assert_eq "yesno: Esc to 128" "128" "$(cat "${TEST_TMPDIR}/yn_esc" 2>/dev/null)"
    assert_eq "yesno: No to 1" "1" "$(cat "${TEST_TMPDIR}/yn_no" 2>/dev/null)"
    assert_eq "checklist: Enter zachowuje wszystkie zaznaczenia" "plain niri hypr" \
        "$(cat "${TEST_TMPDIR}/check" 2>/dev/null)"
    assert_eq "radiolist: Enter zostawia domyślną" "b" \
        "$(cat "${TEST_TMPDIR}/radio" 2>/dev/null)"
else
    echo "  SKIP: gum wymaga Linux x86_64 i polecenia script"
fi

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
