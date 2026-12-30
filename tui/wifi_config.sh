#!/usr/bin/env bash
# tui/wifi_config.sh — Wi-Fi setup on the live medium (Forgejo issue #11).
#
# Needed because machines like the 12" MacBook have a single USB-C port and no
# ethernet at all: without Wi-Fi the installer cannot fetch the ROOTFS, let
# alone any package. The screen is a no-op when the network already works, so
# wired setups never see it.
#
# Two backends, picked at runtime:
#   - NetworkManager, when the live medium runs it (every desktop-flavour Void
#     ISO: xfce, gnome, kde...). Fighting NM with a hand-started wpa_supplicant
#     breaks the link instead of creating one, so there we write a keyfile and
#     let NM bring it up.
#   - wpa_supplicant + dhcpcd otherwise (the `base` flavour has iw,
#     wpa_supplicant, dhcpcd and linux-firmware-network via base-system and
#     linux-base, so nothing extra is needed).
#
# The passphrase never appears in a command line: wpa_passphrase reads it from
# stdin, and only the derived 64-hex PSK is ever written — including into the
# NM keyfile, which is the same file later carried to the installed system.
source "${LIB_DIR}/protection.sh"

# Where the NetworkManager profile is staged for the installed system.
: "${WIFI_PROFILE_STAGE:=/tmp/void-installer-wifi.nmconnection}"
# Where NetworkManager of the live medium keeps its profiles
: "${NM_PROFILE_DIR:=/etc/NetworkManager/system-connections}"

screen_wifi_config() {
    # Already online (ethernet, tethering, or a previous pass) — nothing to do.
    if has_network; then
        einfo "Network is already up — skipping Wi-Fi configuration"
        nothing_to_ask
        return
    fi

    local -a ifaces=()
    local wif
    while IFS= read -r wif; do
        [[ -n "${wif}" ]] && ifaces+=("${wif}")
    done < <(_wifi_list_interfaces)

    if [[ ${#ifaces[@]} -eq 0 ]]; then
        _wifi_go_on_offline "No network connection and no Wi-Fi interface was found.\n\n\
If this machine has a Broadcom card, the live medium may be\n\
missing its firmware — check with:  dmesg | grep brcmfmac\n\n\
A USB ethernet adapter or USB tethering from a phone also works."
        return
    fi

    local iface="${ifaces[0]}"
    if [[ ${#ifaces[@]} -gt 1 ]]; then
        local -a iface_items=()
        local i
        for i in "${ifaces[@]}"; do
            iface_items+=("${i}" "Wireless interface")
        done
        iface=$(dialog_menu "Select Wi-Fi Interface" "${iface_items[@]}") \
            || return "${TUI_BACK}"
    fi

    _wifi_bring_up "${iface}" || {
        _wifi_go_on_offline "Could not bring up ${iface}.\n\nCheck 'rfkill list' and 'dmesg | tail'."
        return
    }

    # Scan and let the user pick an SSID (or type a hidden one).
    # _wifi_pick_ssid draws dialogs, so it returns via _WIFI_SSID rather than
    # stdout — capturing it in $() would swallow the UI along with the value.
    _WIFI_SSID="" _WIFI_HIDDEN=0
    local pick=0
    _wifi_pick_ssid "${iface}" || pick=$?
    if [[ ${pick} -eq 2 ]]; then return "${TUI_NEXT}"; fi     # without a network
    if [[ ${pick} -ne 0 ]]; then return "${TUI_BACK}"; fi
    local ssid="${_WIFI_SSID}"
    [[ -z "${ssid}" ]] && return "${TUI_BACK}"

    local psk_hex="" open_network=0
    local passphrase
    passphrase=$(dialog_passwordbox "Wi-Fi Password" \
        "Passphrase for \"${ssid}\"\n\n(leave empty for an open network):") \
        || return "${TUI_BACK}"

    if [[ -z "${passphrase}" ]]; then
        open_network=1
    elif ! _wifi_passphrase_ok "${passphrase}"; then
        dialog_msgbox "Invalid Passphrase" "WPA passphrases must be 8-63 characters."
        return "${TUI_BACK}"
    else
        psk_hex=$(_wifi_psk "${ssid}" "${passphrase}")
        if [[ -z "${psk_hex}" ]]; then
            dialog_msgbox "No Wi-Fi Key" \
                "wpa_passphrase on this live medium did not compute a key for\n\"${ssid}\". This is not a wrong passphrase.\n\n\
Connect with a cable or a phone (USB tethering), or bring\n\
Wi-Fi up by hand before starting the installer."
            return "${TUI_BACK}"
        fi
    fi

    dialog_infobox "Connecting" "Associating with \"${ssid}\" on ${iface}..."

    _WIFI_WPA2_ONLY=0
    if [[ "${open_network}" != "1" ]] && _wifi_is_wpa2_only "${iface}" "${ssid}"; then _WIFI_WPA2_ONLY=1; fi

    if ! _wifi_connect "${iface}" "${ssid}" "${psk_hex}" "${open_network}"; then
        dialog_msgbox "Connection Failed" \
            "Could not connect to \"${ssid}\".\n\n\
Common causes: wrong passphrase, 5 GHz-only network the\n\
card's firmware does not support, or a captive portal.\n\n\
Log: ${LOG_FILE:-/tmp/void-installer.log}"
        return "${TUI_BACK}"
    fi

    _wifi_stage_nm_profile "${ssid}" "${psk_hex}" "${open_network}"

    dialog_msgbox "Connected" \
        "Wi-Fi is up on ${iface} (\"${ssid}\").\n\n\
The network was saved for the installed system, so the first\n\
boot comes up online via NetworkManager."

    return "${TUI_NEXT}"
}

# _wifi_go_on_offline — Say what is wrong and offer to go on
#
# Preparing a config (--configure) or a dry run needs no network. A real installation
# asks for one again in preflight, before it touches the disk.
_wifi_go_on_offline() {
    if dialog_yesno "No Network" \
        "$1\n\nContinue without a network? The configuration can be finished,\nbut the installation itself will not start." "defaultno"; then
        return "${TUI_NEXT}"
    fi
    return "${TUI_BACK}"
}

# _wifi_passphrase_ok — 8 to 63 bytes, and no control characters: a terminal between
# us and wpa_passphrase would take those for its own
_wifi_passphrase_ok() {
    local LC_ALL=C
    [[ ${#1} -ge 8 && ${#1} -le 63 && "$1" != *[[:cntrl:]]* ]]
}

# _wifi_psk <ssid> <passphrase> — the 64-hex PSK, or nothing
#
# wpa_passphrase gets the passphrase on stdin, so it never shows up in `ps`. The one
# of the Void live ISO of 02.2025 (wpa_supplicant 2.11) takes it only from a terminal
# ("tcgetattr: Inappropriate ioctl") and every passphrase looked wrong. script(1)
# gives it one. The name of the network goes through the environment: it belongs to
# whoever runs the access point, and script hands its command to a shell.
_wifi_psk() {
    local psk
    psk=$(printf '%s\n' "$2" | wpa_passphrase "$1" 2>/dev/null | _wifi_psk_line) || true
    if [[ -z "${psk}" ]]; then
        if ! command -v script >/dev/null 2>&1; then ewarn "No Wi-Fi key: wpa_passphrase wants a terminal and script (util-linux) is missing"; fi
        # shellcheck disable=SC2016  # the inner shell expands it
        psk=$(printf '%s\n' "$2" | WIFI_NETWORK="$1" SHELL=/bin/sh \
            script -qec 'wpa_passphrase "$WIFI_NETWORK"' /dev/null 2>/dev/null | tr -d '\r' | _wifi_psk_line) || true
    fi
    printf '%s' "${psk}"
}

# The other line, #psk="...", is the passphrase itself: it goes no further
_wifi_psk_line() { sed -n 's/^[[:space:]]*psk=\([0-9a-fA-F]\{64\}\)$/\1/p' | head -1; }

# _wifi_list_interfaces — Print wireless interface names, one per line.
_wifi_list_interfaces() {
    local dir name
    for dir in /sys/class/net/*/wireless; do
        [[ -d "${dir}" ]] || continue
        name="${dir%/wireless}"
        printf '%s\n' "${name##*/}"
    done
}

# _wifi_bring_up — rfkill unblock + link up.
_wifi_bring_up() {
    local iface="$1"

    if command -v rfkill >/dev/null 2>&1; then
        rfkill unblock wifi 2>/dev/null || true
    fi

    ip link set "${iface}" up 2>/dev/null || return 1

    # Give the card a moment to come out of reset before scanning.
    sleep 2
    return 0
}

# _wifi_pick_ssid — Scan, present SSIDs, set _WIFI_SSID to the choice.
_wifi_pick_ssid() {
    local iface="$1"

    dialog_infobox "Scanning" "Scanning for Wi-Fi networks on ${iface}..."

    local -a ssids=()
    local line
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        ssids+=("${line}")
    done < <(_wifi_scan_ssids "${iface}")

    # Numbers as tags: a network can be called anything, "skip" included
    local -a menu_items=()
    local i
    for (( i = 0; i < ${#ssids[@]}; i++ )); do
        menu_items+=("$(( i + 1 ))" "${ssids[i]}")
    done
    menu_items+=("manual" "Enter SSID manually (hidden network)")
    menu_items+=("skip" "Continue without a network")

    local choice
    choice=$(dialog_menu "Select Wi-Fi Network" "${menu_items[@]}") || return 1

    case "${choice}" in
        skip)   return 2 ;;
        # Such a network answers only when it is asked for by name
        manual) _WIFI_SSID=$(dialog_inputbox "Wi-Fi Network" "Enter the SSID:" "") || return 1
                _WIFI_HIDDEN=1 ;;
        *)      _WIFI_SSID="${ssids[choice - 1]}" ;;
    esac
    return 0
}

# _wifi_printable — Drop names with control characters
# Whoever runs an access point in range picks its name, and the menu prints it to root's
# terminal: an escape sequence in it would be obeyed. Compared as bytes; the second
# pattern is the same thing written in UTF-8 (U+0080 to U+009F).
_wifi_printable() {
    LC_ALL=C grep -av -e "$(printf '[\001-\037\177]')" -e "$(printf '\302[\200-\237]')" || true
}

# _wifi_iw_names — The names in the output of iw as they are
# It writes everything but plain ASCII as \xNN, the backslash included. A network with a
# Polish letter in its name could be picked, but the name sent was another one.
_wifi_iw_names() {
    local line
    while IFS= read -r line; do
        if [[ "${line}" =~ ^([[:space:]]*SSID:\ )(.*)$ ]]; then printf '%s%b\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
        else printf '%s\n' "${line}"; fi
    done
}

# _wifi_scan_ssids — Print unique, non-empty SSIDs seen by `iw scan`.
# Falls back to an empty list (hidden-network entry still offered) when the
# scan fails, which happens on cards that need a moment longer after reset.
_wifi_scan_ssids() {
    local iface="$1"

    if _wifi_nm_active; then
        # Without --escape no it writes "a:b" as "a\:b"
        nmcli -t --escape no -f SSID device wifi list --rescan yes 2>/dev/null \
            | _wifi_printable | grep -v '^$' | sort -u | head -40 || true
        return 0
    fi

    iw dev "${iface}" scan 2>/dev/null \
        | _wifi_iw_names \
        | sed -n 's/^[[:space:]]*SSID: \(.\+\)$/\1/p' \
        | _wifi_printable \
        | grep -v '^[[:space:]]*$' \
        | sort -u \
        | head -40 || true
}

# _wifi_is_wpa2_only <interface> <ssid> — Seen, and nobody of that name offers WPA3?
# A hidden network, or one the last scan has missed, is not known to be.
_wifi_is_wpa2_only() {
    # The name in the environment: awk would take a backslash in -v for its own
    if _wifi_nm_active; then
        nmcli -t --escape no -f SECURITY,SSID device wifi list 2>/dev/null | WIFI_NETWORK="$2" awk '
            { i = index($0, ":") }
            substr($0, i + 1) == ENVIRON["WIFI_NETWORK"] { seen = 1; if (substr($0, 1, i) ~ /WPA3|SAE/) sae = 1 }
            END { exit !(seen && !sae) }'
        return
    fi
    iw dev "$1" scan dump 2>/dev/null | _wifi_iw_names | WIFI_NETWORK="$2" awk '
        /^BSS / { here = 0 }
        /^[ \t]*SSID: / { name = $0; sub(/^[ \t]*SSID: /, "", name); here = (name == ENVIRON["WIFI_NETWORK"]); if (here) seen = 1 }
        here && /Authentication suites:.*SAE/ { sae = 1 }
        END { exit !(seen && !sae) }'
}

# _wifi_connect — Write a wpa_supplicant config, associate, then DHCP.
_wifi_connect() {
    local iface="$1" ssid="$2" psk_hex="$3" open_network="$4"

    if _wifi_nm_active; then
        _wifi_connect_nm "${ssid}" "${psk_hex}" "${open_network}"
        return $?
    fi

    # A new file: it carries the key
    local conf
    conf=$(mktemp "${TMPDIR:-/tmp}/void-installer-wpa.XXXXXX") || return 1
    local old_umask
    old_umask=$(umask)
    umask 077

    {
        echo "ctrl_interface=/run/wpa_supplicant"
        echo "network={"
        # As hex: wpa_supplicant knows no escaping inside quotes, and the name is
        # whatever the access point sends
        printf '    ssid=%s\n' "$(printf '%s' "${ssid}" | od -An -v -tx1 | tr -d ' \n')"
        if [[ "${_WIFI_HIDDEN:-0}" == "1" ]]; then echo "    scan_ssid=1"; fi
        if [[ "${open_network}" == "1" ]]; then
            echo "    key_mgmt=NONE"
        else
            echo "    psk=${psk_hex}"
        fi
        echo "}"
    } > "${conf}"

    umask "${old_umask}"

    _wifi_stop_supplicants
    if ! wpa_supplicant -B -i "${iface}" -c "${conf}" >>"${LOG_FILE:-/dev/null}" 2>&1; then
        return 1
    fi

    # Wait for association before asking for a lease.
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if iw dev "${iface}" link 2>/dev/null | grep -q "Connected to"; then
            break
        fi
        sleep 1
    done

    if command -v dhcpcd >/dev/null 2>&1; then
        dhcpcd "${iface}" >>"${LOG_FILE:-/dev/null}" 2>&1 || true
    elif command -v dhclient >/dev/null 2>&1; then
        dhclient "${iface}" >>"${LOG_FILE:-/dev/null}" 2>&1 || true
    fi

    # Live media often lack a resolver even once the lease is in.
    ensure_dns || true

    for i in 1 2 3 4 5 6 7 8 9 10; do
        if has_network; then
            return 0
        fi
        sleep 2
    done

    return 1
}

# _wifi_stop_supplicants — whichever holds the card, or ours cannot start
#
# The one of the Void live ISO takes every card by itself and has no card in its
# arguments; a second one ends with "ctrl_iface exists". runit would bring it back,
# so its service goes down first. NetworkManager is not running here, and a working
# network would have skipped the screen, so nobody else needs it.
_wifi_stop_supplicants() {
    local _
    if command -v sv >/dev/null 2>&1; then sv down wpa_supplicant >/dev/null 2>&1 || true; fi
    pkill -x wpa_supplicant 2>/dev/null || true
    for _ in {1..25}; do
        if ! pgrep -x wpa_supplicant >/dev/null 2>&1; then return 0; fi
        sleep 0.2
    done
    ewarn "wpa_supplicant of the live medium does not stop - the connection may fail"
}

# _wifi_stage_nm_profile — Write a NetworkManager keyfile for the installed
# system. Only the derived PSK is stored, never the typed passphrase.
_wifi_stage_nm_profile() {
    local ssid="$1" psk_hex="$2" open_network="$3"

    _wifi_write_nm_keyfile "${WIFI_PROFILE_STAGE}" "${ssid}" "${psk_hex}" "${open_network}"
    chmod 600 "${WIFI_PROFILE_STAGE}" 2>/dev/null || true

    einfo "Wi-Fi profile staged at ${WIFI_PROFILE_STAGE}"
}

# _wifi_nm_active — True when NetworkManager is running on the live medium.
# Desktop-flavour Void ISOs (xfce, gnome, kde, ...) enable it by default; the
# base flavour does not ship it at all.
_wifi_nm_active() {
    command -v nmcli >/dev/null 2>&1 || return 1
    nmcli -t -f RUNNING general 2>/dev/null | grep -q '^running$'
}

# _wifi_connect_nm — Connect through NetworkManager by dropping in a keyfile.
# `nmcli device wifi connect ... password X` would put the passphrase in argv
# (visible in ps); a keyfile with the derived PSK avoids that entirely and is
# byte-identical to what the installed system will get.
_wifi_connect_nm() {
    local ssid="$1" psk_hex="$2" open_network="$3"

    # A fixed file name: an access point called ../../something must not choose
    # where root writes. NetworkManager goes by the id inside.
    local profile="${NM_PROFILE_DIR}/void-installer.nmconnection"
    mkdir -p "${NM_PROFILE_DIR}"

    _wifi_write_nm_keyfile "${profile}" "${ssid}" "${psk_hex}" "${open_network}" || return 1
    chmod 600 "${profile}" 2>/dev/null || true

    nmcli connection reload >>"${LOG_FILE:-/dev/null}" 2>&1 || true
    nmcli connection up id "$(_wifi_profile_id "${ssid}")" >>"${LOG_FILE:-/dev/null}" 2>&1 || true

    ensure_dns || true

    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if has_network; then
            return 0
        fi
        sleep 2
    done

    return 1
}

# _wifi_profile_id — What NetworkManager calls the connection
# The name of the network, when it is one a keyfile takes as it is.
_wifi_profile_id() {
    local LC_ALL=C
    if [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9\ ._-]*[A-Za-z0-9._-])?$ ]]; then echo "$1"; else echo "void-installer"; fi
}

# _wifi_write_nm_keyfile — Write one NetworkManager keyfile.
# Shared by the live-medium connection and the profile staged for the target,
# so both can never drift apart.
_wifi_write_nm_keyfile() {
    local path="$1" ssid="$2" psk_hex="$3" open_network="$4"

    # One that is there keeps its mode, and could be readable by all
    rm -f "${path}"
    local old_umask
    old_umask=$(umask)
    umask 077

    {
        echo "[connection]"
        echo "id=$(_wifi_profile_id "${ssid}")"
        echo "type=wifi"
        echo ""
        echo "[wifi]"
        echo "mode=infrastructure"
        # As a list of bytes: in a keyfile "\", ";" and a space in front mean something else
        echo "ssid=$(printf '%s' "${ssid}" | od -An -v -tu1 | tr -s ' \n' ';' | sed 's/^;//')"
        if [[ "${_WIFI_HIDDEN:-0}" == "1" ]]; then echo "hidden=true"; fi
        if [[ "${open_network}" != "1" ]]; then
            echo ""
            echo "[wifi-security]"
            echo "key-mgmt=wpa-psk"
            # Off. In a network with both WPA2 and WPA3 NetworkManager would try WPA3,
            # which needs the passphrase itself, and all we have is the key made from it.
            # Not where only WPA2 is offered: it can be one that wants protected frames.
            if [[ "${_WIFI_WPA2_ONLY:-0}" != "1" ]]; then echo "pmf=1"; fi
            echo "psk=${psk_hex}"
        fi
        echo ""
        echo "[ipv4]"
        echo "method=auto"
        echo ""
        echo "[ipv6]"
        echo "method=auto"
    } > "${path}"

    umask "${old_umask}"
}
