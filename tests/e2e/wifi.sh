#!/usr/bin/env bash
# tests/e2e/wifi.sh — the Wi-Fi screen of the installer against a real access point (void#57)
#
#   VM_DIR=… HWSIM=<mac80211_hwsim.ko for the kernel of the live ISO> tests/e2e/wifi.sh [repo]
#
# Two radios of the kernel's simulator in the test machine: hostapd with a DHCP server on
# one, in a network namespace of its own, the installer on the other. Void does not build
# the module; tests/e2e/hwsim.sh of the multiboot repository does. The first part uses
# wpa_supplicant of the live ISO as it is, the second one NetworkManager from the repository
# with the profile the installed system gets. Another repo = its installer is tried instead.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
vm() { "${HERE}/vm.sh" "$@"; }
: "${HWSIM:?mac80211_hwsim.ko for the kernel of the live ISO}"

vm new wifi 1; vm live wifi; vm upload "${1:-${HERE}/../..}"
vm ssh 'cat > /root/hwsim.ko' < "${HWSIM}"
vm ssh 'cat > /root/guest-wifi.sh' <<'GUEST'
set -euo pipefail
NET="Łąka: \\5; a" PASS_PHRASE="secret-password-1"     # everything iw and nmcli write in their own way
export _VOID_INSTALLER=1 LIB_DIR=/root/void/lib TUI_DIR=/root/void/tui DATA_DIR=/root/void/data LOG_FILE=/tmp/wifi.log NON_INTERACTIVE=1 WIFI_PROFILE_STAGE=/root/profile
for m in constants logging utils dialog; do source "${LIB_DIR}/${m}.sh"; done; source "${TUI_DIR}/wifi_config.sh"
P=0 F=0; ok() { if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; P=$(( P + 1 )); else echo "  FAIL: $1 — expected '$2', got '$3'"; F=$(( F + 1 )); fi; }
trap 'echo "stopped at line ${LINENO}"' ERR

# The screen itself, with a person who types the name and the passphrase. Online means the
# router answers: the cable of the test machine does not count.
has_network() { ping -c1 -W1 -I wlan0 192.168.77.1 >/dev/null 2>&1; }; ensure_dns() { :; }
# A person who looks for the name on the list
dialog_menu() { shift; while (( $# >= 2 )); do if [[ "$2" == "${NET}" ]]; then echo "$1"; return; fi; shift 2; done; echo "not on the list" >> /tmp/said; return 1; }
dialog_infobox() { :; }; dialog_passwordbox() { echo "${PASS_PHRASE}"; }; dialog_msgbox() { echo "$1" >> /tmp/said; }
address() { ip -4 -o addr show dev wlan0 | awk '{ sub(/\/.*/, "", $4); print $4 }' | grep '^192.168.77\.' || echo none; }

echo "== wpa_supplicant of the live ISO: $(wpa_supplicant -v | head -1), $(pgrep -a wpa_supplicant || echo 'not running')"
{ xbps-install -Syu xbps; xbps-install -y hostapd dnsmasq; } >/dev/null 2>&1
modprobe mac80211; insmod /root/hwsim.ko radios=2; sleep 2
ip netns add router; iw phy "$(basename "$(readlink /sys/class/net/wlan1/phy80211)")" set netns name router
R="ip netns exec router"; ${R} ip link set lo up; ${R} ip addr add 192.168.77.1/24 dev wlan1
router() {    # <settings of hostapd>
    ${R} pkill hostapd || true; ${R} pkill dnsmasq || true; sleep 1
    printf 'interface=wlan1\ndriver=nl80211\nssid=%s\nhw_mode=g\nchannel=1\nwpa=2\nrsn_pairwise=CCMP\nwpa_passphrase=%s\n%b' "${NET}" "${PASS_PHRASE}" "$1" > /root/hostapd.conf
    ${R} hostapd -B /root/hostapd.conf >/dev/null
    ${R} dnsmasq --port=0 --leasefile-ro --interface=wlan1 --dhcp-range=192.168.77.50,192.168.77.60,1h
}
WPA2='wpa_key_mgmt=WPA-PSK\n' MIXED='wpa_key_mgmt=WPA-PSK SAE\nieee80211w=1\nsae_require_mfp=1\n' WPA3='wpa_key_mgmt=SAE\nieee80211w=2\n' STRICT='wpa_key_mgmt=WPA-PSK-SHA256\nieee80211w=2\n'

router "${WPA2}"; : > /tmp/said; rc=0
screen_wifi_config >/dev/null 2>&1 || rc=$?
ok "the screen connects through wpa_supplicant" "0 Connected" "${rc} $(paste -sd'|' /tmp/said)"
ok "…with an address from the router" yes "$([[ "$(address)" != none ]] && echo yes || echo no)"
ok "…the passphrase is not in the log" 0 "$(grep -c "${PASS_PHRASE}" "${LOG_FILE}" || true)"
[[ ${rc} -eq 0 ]] || { tail -5 "${LOG_FILE}"; }

echo "== NetworkManager, as in the installed system"
sv down wpa_supplicant; pkill wpa_supplicant || true; pkill -f 'dhcpcd.*wlan0' || true; ip addr flush dev wlan0
mkdir -p /etc/NetworkManager/conf.d; printf '[keyfile]\nunmanaged-devices=interface-name:eth0\n' > /etc/NetworkManager/conf.d/test.conf
xbps-install -y NetworkManager >/dev/null 2>&1; ln -sf /etc/sv/dbus /etc/sv/NetworkManager /var/service/
for _ in {1..30}; do if nmcli general status >/dev/null 2>&1; then break; fi; sleep 1; done; nmcli --version
# Without the first part there is no profile: make one with a key that is right
if [[ ! -s "${WIFI_PROFILE_STAGE}" ]]; then
    _wifi_stage_nm_profile "${NET}" "$(printf '%s\n' "${PASS_PHRASE}" | SHELL=/bin/sh script -qec "wpa_passphrase '${NET}'" /dev/null | tr -d '\r' | sed -n 's/^\tpsk=//p')" 0 >/dev/null
fi
ID=$(_wifi_profile_id "${NET}")
KEY=$(sed -n 's/^psk=//p' "${WIFI_PROFILE_STAGE}")
nm() {    # <settings of hostapd> [sed for the profile] — yes or no
    router "$1"; f=/etc/NetworkManager/system-connections/installer.nmconnection
    nmcli connection down "${ID}" >/dev/null 2>&1 || true; rm -f "${f}"; nmcli connection reload
    # The list has to forget the settings of the router before
    for _ in 1 2 3; do nmcli device wifi rescan ifname wlan0 >/dev/null 2>&1 || true; sleep 12; done
    _WIFI_WPA2_ONLY=0; if _wifi_is_wpa2_only wlan0 "${NET}"; then _WIFI_WPA2_ONLY=1; fi
    _wifi_write_nm_keyfile "${f}" "${NET}" "${KEY}" 0; sed -i "${2:-}" "${f}"; chmod 600 "${f}"; nmcli connection reload
    nmcli -w 25 connection up "${ID}" ifname wlan0 >/dev/null 2>&1 || true
    if [[ "$(address)" != none ]]; then echo yes; else echo no; fi
}
ok "a network with WPA2" yes "$(nm "${WPA2}")"
ok "one with both WPA2 and WPA3" yes "$(nm "${MIXED}")"
ok "…without pmf=1 it does not connect, so this can tell" no "$(nm "${MIXED}" '/^pmf=/d')"
ok "WPA2 that wants protected frames" yes "$(nm "${STRICT}")"
ok "…with pmf=1 it does not connect, so this can tell" no "$(nm "${STRICT}" 's/^key-mgmt=.*/&\npmf=1/')"
ok "WPA3 only: the key alone is not enough" no "$(nm "${WPA3}")"
echo ""; echo "Passed: ${P}"; echo "Failed: ${F}"; [[ ${F} -eq 0 ]]
GUEST
rc=0; vm ssh bash /root/guest-wifi.sh || rc=$?
vm stop
exit "${rc}"
