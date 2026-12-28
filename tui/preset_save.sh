#!/usr/bin/env bash
# tui/preset_save.sh — Optional preset export for Void Linux
source "${LIB_DIR}/protection.sh"

screen_preset_save() {
    # "No" skips the export, ESC goes back. Treating both as "next" left no way
    # out of a summary that reported configuration errors (void#35).
    local yn_rc=0
    dialog_yesno "Save Preset" \
        "Would you like to export your configuration as a preset?\n\n\
This allows you to reuse this configuration on other machines.\n\n\
No = continue without saving, ESC = go back." || yn_rc=$?
    case "${yn_rc}" in
        0) ;;
        1) return "${TUI_NEXT}" ;;
        *) return "${TUI_BACK}" ;;  # 128 from gum, 255 from dialog/whiptail
    esac

    local file
    file=$(dialog_inputbox "Preset File" \
        "Enter the path to save the preset:" \
        "/root/void-preset-$(date +%Y%m%d).conf") || return "${TUI_BACK}"

    if [[ -z "${file}" ]]; then
        dialog_msgbox "Save Preset" "No path given — preset not saved."
        return "${TUI_NEXT}"
    fi

    if ! preset_export "${file}"; then
        dialog_msgbox "Preset Not Saved" \
            "Could not write ${file}.\n\nThe installation goes on without a preset." || true
        return "${TUI_NEXT}"
    fi

    dialog_msgbox "Preset Saved" \
        "Configuration preset saved to:\n  ${file}\n\n\
You can load this preset on another machine using:\n\
  ./install.sh --configure  (then select 'Load preset')"

    return "${TUI_NEXT}"
}
