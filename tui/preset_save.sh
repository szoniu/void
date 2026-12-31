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
    while true; do
        file=$(dialog_inputbox "Preset File" \
            "Enter the path to save the preset:" \
            "/root/void-preset-$(date +%Y%m%d).conf") || return "${TUI_BACK}"
        # At the end the wizard writes its own settings there, passwords included
        if [[ -z "${file}" || "$(realpath -m -- "${file}")" != "$(realpath -m -- "${CONFIG_FILE}")" ]]; then break; fi
        dialog_msgbox "Another Path, Please" \
            "${file} is the file of this installation. It gets all of the settings, with the passwords, once the wizard is done." || true
    done

    if [[ -z "${file}" ]]; then
        dialog_msgbox "Save Preset" "No path given — preset not saved."
        return "${TUI_NEXT}"
    fi

    # The same three answers. The cursor stands on "No": Enter must not put them in.
    local -a passwords=()
    local without="\n\nPasswords are not in it: the wizard asks for them after loading."
    if [[ -n "${ROOT_PASSWORD_HASH:-}${USER_PASSWORD_HASH:-}" ]]; then
        yn_rc=0
        dialog_yesno "Passwords in the Preset" \
            "Should the preset contain the passwords (as hashes)?\n\n\
No = the wizard asks for them on the other machine.\n\n\
Yes = the other machine gets the same passwords. Whoever gets the file can try to guess them.\n\n\
ESC = go back, nothing is saved." \
            defaultno || yn_rc=$?
        case "${yn_rc}" in
            0) passwords=(with-passwords); without="" ;;
            1) ;;
            *) return "${TUI_BACK}" ;;
        esac
    fi

    if ! preset_export "${file}" "${passwords[@]}"; then
        dialog_msgbox "Preset Not Saved" \
            "Could not write ${file}.\n\nThe installation goes on without a preset." || true
        return "${TUI_NEXT}"
    fi

    dialog_msgbox "Preset Saved" \
        "Configuration preset saved to:\n  ${file}\n\n\
You can load this preset on another machine using:\n\
  ./install.sh --configure  (then select 'Load preset')${without}"

    return "${TUI_NEXT}"
}
