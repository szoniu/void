#!/usr/bin/env bash
# network.sh — Network checks, mirror selection, NetworkManager installation
source "${LIB_DIR}/protection.sh"

# check_network — Verify network connectivity
check_network() {
    einfo "Checking network connectivity..."

    if has_network; then
        einfo "Network connectivity OK"
        return 0
    else
        eerror "No network connectivity"
        return 1
    fi
}

# sync_clock — Set the clock from the network, if that works at all
#
# Not through try: many networks let no NTP through, and a clock that is right anyway is no
# reason to ask, or to stop with --non-interactive. A wrong one shows at the download, where
# the certificates do not fit.
sync_clock() {
    local -a cmd limit=()
    if pgrep -x chronyd &>/dev/null || pgrep -x ntpd &>/dev/null; then
        einfo "NTP daemon already running, clock should be synced"
        return 0
    elif command -v ntpdate &>/dev/null; then
        cmd=(ntpdate -u pool.ntp.org)    # -u: not from port 123, that is blocked more often
    elif command -v sntp &>/dev/null; then
        cmd=(sntp -sS pool.ntp.org)
    elif command -v chronyd &>/dev/null; then
        cmd=(chronyd -q 'pool pool.ntp.org iburst')
    elif command -v ntpd &>/dev/null; then
        cmd=(ntpd -gq)
    else
        ewarn "No time-sync tool found. The clock says $(date). If that is wrong, set it (date -s ...): HTTPS does not work with a wrong clock"
        return 0
    fi
    einfo "Setting the clock from the network..."
    # chronyd and ntpd wait for a server as long as it takes
    if command -v timeout &>/dev/null; then limit=(timeout "${CLOCK_TIMEOUT:-30}"); fi
    if "${limit[@]}" "${cmd[@]}" >> "${LOG_FILE}" 2>&1; then
        einfo "Clock set: $(date)"
    else
        ewarn "The clock could not be set from the network. It says $(date). If that is wrong, set it (date -s ...): HTTPS does not work with a wrong clock"
    fi
}

# install_network_manager — Install and enable NetworkManager (runit)
install_network_manager() {
    einfo "Installing NetworkManager..."

    try "Installing NetworkManager" xbps-install -y NetworkManager

    # Enable runit services (dbus is a dependency of NetworkManager)
    try "Enabling dbus service" ln -sf /etc/sv/dbus /var/service/dbus
    try "Enabling NetworkManager service" ln -sf /etc/sv/NetworkManager /var/service/NetworkManager

    _install_staged_wifi_profile

    einfo "NetworkManager installed and enabled"
}

# _install_staged_wifi_profile — Carry the Wi-Fi network used during install
# over to the installed system. The keyfile is written by tui/wifi_config.sh
# and copied into the chroot with the installer; it holds only the derived
# PSK, never the typed passphrase.
_install_staged_wifi_profile() {
    local staged="${WIFI_PROFILE_STAGE:-/tmp/void-installer-wifi.nmconnection}"
    [[ -f "${staged}" ]] || return 0

    mkdir -p /etc/NetworkManager/system-connections
    if install -m 600 "${staged}" /etc/NetworkManager/system-connections/ 2>/dev/null; then
        einfo "Wi-Fi profile installed for NetworkManager (first boot comes up online)"
    else
        ewarn "Could not install the staged Wi-Fi profile"
    fi
}

# select_fastest_mirror — Test mirrors and select the fastest one
# This is optional and can be time-consuming
select_fastest_mirror() {
    local -a results=()
    local url

    einfo "Testing mirror speeds..."

    for url in "${VOID_MIRRORS[@]}"; do
        # Test download speed against the current/ index
        local start_time end_time elapsed
        start_time=$(date +%s%N)
        if curl -fsSL --max-time 5 -o /dev/null "${url}/current/" 2>/dev/null; then
            end_time=$(date +%s%N)
            elapsed=$(( (end_time - start_time) / 1000000 ))  # ms
            results+=("${elapsed}|${url}")
        fi
    done

    if [[ ${#results[@]} -eq 0 ]]; then
        ewarn "No mirrors responded, using default"
        echo "${VOID_MIRRORS[0]}"
        return
    fi

    # Sort by speed and return fastest
    local fastest
    fastest=$(printf '%s\n' "${results[@]}" | sort -t'|' -k1 -n | head -1 | cut -d'|' -f2)
    einfo "Fastest mirror: ${fastest}"
    echo "${fastest}"
}
