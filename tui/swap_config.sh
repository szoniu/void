#!/usr/bin/env bash
# tui/swap_config.sh — Swap configuration: zram / partition / file / none
source "${LIB_DIR}/protection.sh"

screen_swap_config() {
    # Pre-select "partition" if user already specified a swap partition (manual mode)
    local current="${SWAP_TYPE:-zram}"
    [[ -n "${SWAP_PARTITION:-}" && -z "${SWAP_TYPE:-}" ]] && current="partition"
    # Not next to an encrypted root: see validate_config
    if [[ "${LUKS_ENABLED:-no}" == "yes" && "${current}" == "partition" ]]; then
        # The one an interrupted installation has made already stays
        if [[ -z "${SWAP_PARTITION:-}" ]] || ! resuming_in_wizard; then current="zram"; fi
    fi

    local -a items=()
    _swap_item() { items+=("$1" "$2" "$([[ "${current}" == "$1" ]] && echo on || echo off)"); }
    _swap_item "zram" "zram — compressed RAM swap (recommended)"
    if [[ "${LUKS_ENABLED:-no}" != "yes" || "${current}" == "partition" ]]; then
        _swap_item "partition" "Swap partition — traditional disk swap"
    fi
    _swap_item "file" "Swap file — file-based swap on root"
    _swap_item "none" "No swap — not recommended for low-RAM systems"
    unset -f _swap_item

    local choice
    choice=$(dialog_radiolist "Swap Configuration" "${items[@]}") || return "${TUI_BACK}"

    if [[ -z "${choice}" ]]; then
        return "${TUI_BACK}"
    fi

    SWAP_TYPE="${choice}"
    export SWAP_TYPE

    case "${SWAP_TYPE}" in
        zram)
            SWAP_SIZE_MIB=""  # zram auto-sizes
            ;;
        partition)
            if [[ -z "${SWAP_PARTITION:-}" ]]; then
                local size
                size=$(dialog_inputbox "Swap Partition Size" \
                    "Enter swap partition size in MiB:" \
                    "${SWAP_SIZE_MIB:-${SWAP_DEFAULT_SIZE_MIB}}") || return "${TUI_BACK}"
                SWAP_SIZE_MIB="${size}"
            fi
            ;;
        file)
            local size
            size=$(dialog_inputbox "Swap File Size" \
                "Enter swap file size in MiB:" \
                "${SWAP_SIZE_MIB:-${SWAP_DEFAULT_SIZE_MIB}}") || return "${TUI_BACK}"
            SWAP_SIZE_MIB="${size}"
            ;;
        none)
            SWAP_SIZE_MIB=""
            ;;
    esac

    export SWAP_SIZE_MIB

    einfo "Swap: ${SWAP_TYPE} (${SWAP_SIZE_MIB:-auto})"
    return "${TUI_NEXT}"
}
