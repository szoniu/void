#!/usr/bin/env bash
# tui/network_config.sh — Hostname and mirror selection
source "${LIB_DIR}/protection.sh"

screen_network_config() {
    # Hostname
    local hostname
    hostname=$(dialog_inputbox "Hostname" \
        "Enter the hostname for your system:" \
        "${HOSTNAME:-void}") || return "${TUI_BACK}"

    HOSTNAME="${hostname}"
    export HOSTNAME

    # Mirror selection
    local -a mirror_items
    readarray -t mirror_items < <(get_mirror_list_for_dialog)

    local mirror
    menu_current_first "${MIRROR_URL:-}" "${mirror_items[@]}"
    mirror=$(dialog_menu "Void Linux Mirror" "${MENU_ITEMS[@]}") || return "${TUI_BACK}"

    MIRROR_URL="${mirror}"
    export MIRROR_URL

    einfo "Hostname: ${HOSTNAME}, Mirror: ${MIRROR_URL}"
    return "${TUI_NEXT}"
}
