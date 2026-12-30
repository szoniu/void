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

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
