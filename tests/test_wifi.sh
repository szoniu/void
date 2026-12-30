#!/usr/bin/env bash
# tests/test_wifi.sh — the Wi-Fi screen: the key, the card, the profile (void#57)
#
# With a real radio link: tests/e2e/wifi.sh.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _VOID_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" TUI_DIR="${SCRIPT_DIR}/tui" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" TMPDIR="${T}"
export WIFI_PROFILE_STAGE="${T}/stage.nmconnection" NM_PROFILE_DIR="${T}/nm"
: > "${LOG_FILE}"
for _m in constants logging utils dialog; do source "${LIB_DIR}/${_m}.sh"; done
source "${TUI_DIR}/wifi_config.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

echo "=== The passphrase ==="
# The stub makes a digest of name and passphrase, and prints the passphrase as well, as the
# real one does. TERMINAL=1: like wpa_supplicant 2.11 of the live ISO, which takes no pipe.
mkdir -p "${T}/bin"
cat > "${T}/bin/wpa_passphrase" <<'STUB'
#!/usr/bin/env bash
echo "$#:$*" >> "${ARGUMENTS}"
if [[ -n "${TERMINAL:-}" && ! -t 0 ]]; then echo "tcgetattr: Inappropriate ioctl for device" >&2; exit 1; fi
if [[ -n "${BROKEN:-}" ]]; then exit 1; fi
IFS= read -r pass
printf 'network={\n\tssid="%s"\n\t#psk="%s"\n\tpsk=%s\n}\n' "$1" "${pass}" "$(printf '%s|%s' "$1" "${pass}" | sha256sum | cut -d' ' -f1)"
STUB
chmod +x "${T}/bin/wpa_passphrase"; PATH="${T}/bin:${PATH}"; export ARGUMENTS="${T}/arguments"; : > "${ARGUMENTS}"
# The whole screen: what it says, and the key it connects with
_screen() {
    : > "${T}/screen"
    ( has_network() { return 1; }; _wifi_list_interfaces() { echo wlan0; }; _wifi_bring_up() { :; }; dialog_infobox() { :; }
      _wifi_pick_ssid() { _WIFI_SSID="${NAME:-Home}"; }; _wifi_stage_nm_profile() { :; }
      _wifi_connect() { echo "connects: $3" >> "${T}/screen"; }
      dialog_msgbox() { echo "$1" >> "${T}/screen"; }; dialog_passwordbox() { echo "${TYPED}"; }
      screen_wifi_config ) > "${T}/output" 2>&1 || true
    paste -sd'|' "${T}/screen"
}
_key() { printf '%s|%s' "$1" "$2" | sha256sum | cut -d' ' -f1; }
export TYPED="good-password"
assert_eq "wpa_passphrase that reads a pipe" "connects: $(_key Home good-password)|Connected" "$(_screen)"
assert_eq "…that wants a terminal, as on the live ISO of 02.2025" "connects: $(_key Home good-password)|Connected" "$(TERMINAL=1 _screen)"
assert_eq "…the passphrase is neither on the screen nor in the log" "0" "$(cat "${T}/output" "${LOG_FILE}" | grep -c good-password || true)"
_net="Home \$(touch ${T}/executed); \"x\"" _pass="secret \$x \`y\` 'z' \"q\" \\ 1"
assert_eq "a passphrase with everything a shell knows" "connects: $(_key "${_net}" "${_pass}")|Connected" "$(TYPED="${_pass}" NAME="${_net}" TERMINAL=1 _screen)"
assert_eq "…the name of the network is no command" "no" "$([[ -e "${T}/executed" ]] && echo yes || echo no)"
assert_eq "…and only names are arguments, never a passphrase" "1:Home|1:${_net}" "$(sort -u "${ARGUMENTS}" | paste -sd'|' -)"
assert_eq "too short: said so" "Invalid Passphrase" "$(TYPED=short12 _screen)"
assert_eq "64 characters: too long" "Invalid Passphrase" "$(TYPED="$(printf 'a%.0s' {1..64})" _screen)"
assert_eq "a control character, which a terminal would take for its own" "Invalid Passphrase" "$(TYPED=$'12345678\x04' _screen)"
assert_eq "the program does not work: that is not a wrong passphrase" "No Wi-Fi Key" "$(BROKEN=1 _screen)"

echo "=== wpa_supplicant of the live medium ==="
# The service of the live ISO takes every card and does not name it (-M). runit brings a
# killed process back until it is told "down".
_connect() {
    : > "${T}/running"; : > "${T}/order"
    ( sv() { echo "sv $*" >> "${T}/order"; touch "${T}/service-down"; }
      pkill() { echo "pkill $*" >> "${T}/order"; if [[ -e "${T}/service-down" && "$*" != *wlan0* ]]; then rm -f "${T}/running"; fi; }
      pgrep() { [[ -e "${T}/running" ]]; }; sleep() { :; }; iw() { echo "Connected to"; }; dhcpcd() { :; }; ensure_dns() { :; }; has_network() { return 0; }
      _wifi_nm_active() { return 1; }
      wpa_supplicant() { [[ ! -e "${T}/running" ]] || return 255; echo "ours" >> "${T}/order"; }
      _wifi_connect wlan0 Home "$(_key a b)" 0 ) >/dev/null 2>&1 || echo "FAILED"
    rm -f "${T}/service-down"; paste -sd'|' "${T}/order"
}
assert_eq "its service goes down first, then the process, then ours starts" "sv down wpa_supplicant|pkill -x wpa_supplicant|ours" "$(_connect)"

echo "=== The profile of NetworkManager ==="
# We have only the key made from the passphrase. In a network with both WPA2 and WPA3
# NetworkManager tries WPA3, which needs the passphrase itself, and never connects.
_wifi_write_nm_keyfile "${T}/profile" Home "$(_key a b)" 0
assert_eq "no WPA3" "pmf=1" "$(sed -n '/^\[wifi-security\]/,/^$/p' "${T}/profile" | grep '^pmf=' || true)"
# Some networks with WPA2 want protected frames. With pmf=1 they refuse, and nothing says why.
_seen() { ( _wifi_nm_active() { return "${NM:-1}"; }; iw() { printf '%b' "$1"; }; nmcli() { printf '%b' "$1"; }; list="$1"; iw() { printf '%b' "${list}"; }; nmcli() { printf '%s\n' "${list}"; }; if _wifi_is_wpa2_only wlan0 "$2"; then echo yes; else echo no; fi ); }
_ap() { printf 'BSS 02:00:00:00:00:01(on wlan0)\\n\\tSSID: %s\\n\\tRSN:\\t * Version: 1\\n\\t\\t * Authentication suites: %s\\n' "$1" "$2"; }
assert_eq "WPA2 only" yes "$(_seen "$(_ap Home PSK)$(_ap Cafe 'PSK SAE')" Home)"
assert_eq "both WPA2 and WPA3" no "$(_seen "$(_ap Home 'PSK SAE')$(_ap Cafe PSK)" Home)"
assert_eq "one of its access points offers WPA3" no "$(_seen "$(_ap Home PSK)$(_ap Home 'PSK SAE')" Home)"
assert_eq "not seen: not known to be" no "$(_seen "$(_ap Cafe PSK)" Home)"
assert_eq "NetworkManager says it another way" "yes no no" "$(export NM=0; l=$'WPA2:Home\nWPA2 WPA3:Cafe\n:Open'; echo "$(_seen "${l}" Home) $(_seen "${l}" Cafe) $(_seen "${l}" Other)")"
_WIFI_WPA2_ONLY=1 _wifi_write_nm_keyfile "${T}/wpa2" Home "$(_key a b)" 0
assert_eq "…and there the protection is not switched off" "0" "$(grep -c '^pmf=' "${T}/wpa2" || true)"
touch "${T}/old"; chmod 644 "${T}/old"; _wifi_write_nm_keyfile "${T}/old" Home "$(_key a b)" 0
assert_eq "a file that is there does not give the key its mode" "600" "$(stat -c %a "${T}/old")"
assert_eq "…only for root" "600" "$(stat -c %a "${T}/profile")"
_wifi_write_nm_keyfile "${T}/open" Cafe "" 1
assert_eq "an open network has no security section" "0" "$(grep -c 'security\|pmf\|psk' "${T}/open" || true)"

echo "=== The name of the network ==="
# What iw and nmcli really print: iw writes every byte that is not plain ASCII as \xNN,
# nmcli -t puts a backslash before a colon, unless told not to
_names() {
    ( _wifi_nm_active() { return "${NM:-1}"; }; out="$1"
      iw() { printf '%s\n' "${out}"; }
      nmcli() { if [[ " $* " == *" --escape no "* ]]; then printf '%s\n' "${out}"; else sed 's/:/\\:/g' <<< "${out}"; fi; }
      _wifi_scan_ssids wlan0 | paste -sd'|' - )
}
assert_eq "Polish letters" "Dom Łąka" "$(_names $'\tSSID: Dom \\xc5\\x81\\xc4\\x85ka')"
assert_eq "a backslash, a colon, a slash, a space in front" ' a|back\slash|x/y:z' "$(_names $'\tSSID: back\\x5cslash\n\tSSID: x/y:z\n\tSSID: \\x20a' | tr '|' '\n' | LC_ALL=C sort | paste -sd'|' -)"
assert_eq "NetworkManager: a colon is a colon" "x/y:z" "$(NM=0 _names "x/y:z")"
assert_eq "a name that would clear the screen is not shown" "Home" "$(_names $'\tSSID: \\x1b[2Jevil\n\tSSID: Home\n\tSSID: \\xc2\\x9b2J')"
assert_eq "…nor by NetworkManager" "Home" "$(NM=0 _names $'\e[2Jevil\nHome')"
assert_eq "WPA2 is recognised by such a name too" "yes" "$(_seen "$(_ap 'Dom \\xc5\\x81' PSK)" "Dom Ł")"

# _pick <answer of the menu> [typed name] — code, name, hidden?
_pick() {
    ( _wifi_scan_ssids() { printf '%s\n' "skip" "Dom Łąka"; }; dialog_infobox() { :; }
      dialog_menu() { shift; printf '%s=%s;' "$@" > "${T}/menu"; echo "${ANSWER}"; }; dialog_inputbox() { echo "${TYPED}"; }
      _WIFI_SSID="" _WIFI_HIDDEN=0 rc=0; ANSWER="$1" TYPED="${2:-}"; _wifi_pick_ssid wlan0 || rc=$?; echo "${rc} [${_WIFI_SSID}] ${_WIFI_HIDDEN}" )
}
assert_eq "chosen by its number, it is the name that is used" "0 [Dom Łąka] 0" "$(_pick 2)"
assert_eq "a network called skip is a network" "0 [skip] 0" "$(_pick 1)"
assert_eq "without a network" "2 [] 0" "$(_pick skip)"
assert_eq "one that hides its name: asked for by it" "0 [Tajna] 1" "$(_pick manual Tajna)"

echo "=== The name in the files ==="
_name=$'Dom Łąka; "x"\\n'
_wifi_write_nm_keyfile "${T}/named" "${_name}" "$(_key a b)" 0
assert_eq "NetworkManager gets its bytes" "${_name}" "$(sed -n 's/^ssid=//p' "${T}/named" | tr ';' '\n' | grep . | while read -r b; do printf "\\x$(printf %x "${b}")"; done)"
assert_eq "…and a name of ours for the connection" "id=void-installer" "$(grep '^id=' "${T}/named")"
assert_eq "…a plain one keeps its own" "id=Home 5GHz_a.b" "$(_wifi_write_nm_keyfile "${T}/named" "Home 5GHz_a.b" "" 1; grep '^id=' "${T}/named")"
assert_eq "…hidden, when it is" "1 0" "$(_WIFI_HIDDEN=1 _wifi_write_nm_keyfile "${T}/named" Home "" 1; grep -c '^hidden=true$' "${T}/named" || true) $(_wifi_write_nm_keyfile "${T}/named" Home "" 1; grep -c hidden "${T}/named" || true)"
# wpa_supplicant: the file it is started with
_supplicant() {
    ( _wifi_nm_active() { return 1; }; _wifi_stop_supplicants() { :; }; iw() { echo "Connected to"; }; dhcpcd() { :; }; ensure_dns() { :; }; has_network() { return 0; }
      wpa_supplicant() { cat "${*: -1}" > "${T}/conf"; stat -c %a "${*: -1}" > "${T}/conf.mode"; }; _wifi_connect wlan0 "$1" "$(_key a b)" 0 ) >/dev/null 2>&1
}
_supplicant "${_name}"
assert_eq "wpa_supplicant gets it in hex" "${_name}" "$(printf '%b' "$(sed -n 's/^ *ssid=//p' "${T}/conf" | sed 's/../\\x&/g')")"
assert_eq "…in a file of its own for root only" "600" "$(cat "${T}/conf.mode")"
assert_eq "…a hidden one is asked for by its name" "1" "$(_WIFI_HIDDEN=1 _supplicant Home; grep -c scan_ssid=1 "${T}/conf" || true)"

echo "=== Without a network, and going back ==="
# _offline <answer> — no card: can the configuration be finished?
_offline() { ( has_network() { return 1; }; _wifi_list_interfaces() { :; }; ANSWER="$1"; dialog_yesno() { return "${ANSWER}"; }; rc=0; screen_wifi_config >/dev/null 2>&1 || rc=$?; echo "${rc}" ); }
assert_eq "no card: one can go on without a network" "${TUI_NEXT}" "$(_offline 0)"
assert_eq "…or go back" "${TUI_BACK}" "$(_offline 1)"
_online() { ( has_network() { return 0; }; _WIZARD_DIRECTION="$1"; rc=0; screen_wifi_config >/dev/null 2>&1 || rc=$?; echo "${rc}" ); }
assert_eq "the network works: nothing to ask, on we go" "${TUI_NEXT}" "$(_online next)"
assert_eq "…on the way back too, back" "${TUI_BACK}" "$(_online back)"
# The real wizard: Back from the third screen has to reach the first one
assert_eq "Back does not bounce off a screen with no question" "a b c a b c d" "$(
    has_network() { return 0; }; v() { echo "$1" >> "${T}/visited"; }; : > "${T}/visited"
    sa() { v a; }; sb() { v b; screen_wifi_config; }; sc() { v c; [[ "$(grep -c c "${T}/visited")" -gt 1 ]] || return "${TUI_BACK}"; }; sd() { v d; }
    register_wizard_screens sa sb sc sd; run_wizard >/dev/null 2>&1; paste -sd' ' "${T}/visited" | sed 's/c b a/c a/')"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
