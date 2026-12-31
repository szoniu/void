#!/usr/bin/env bash
# tui/desktop_config.sh — Desktop applications selection for Void Linux
source "${LIB_DIR}/protection.sh"

# _ask_apps <name> <description> <on|off>... — The list of applications
#
# Ticked is what a preset or an earlier visit has said, and the given state only when
# nothing has been chosen yet (unset): Enter must not lose it (void#47). Applications
# from a preset that are not on the list stay chosen. Sets DESKTOP_EXTRAS.
_ask_apps() {
    local -a items=()
    local chosen=" ${DESKTOP_EXTRAS:-} " unlisted state app extras
    chosen="${chosen//\"/}"     # a preset saved with whiptail
    unlisted="${chosen// /  }"     # two spaces between names, each one is taken out with its own
    while (( $# >= 3 )); do
        state="$3"
        if [[ -n "${DESKTOP_EXTRAS+x}" ]]; then
            state="off"
            if [[ "${chosen}" == *" $1 "* ]]; then state="on"; fi
        fi
        items+=("$1" "$2" "${state}")
        unlisted="${unlisted// $1 / }"
        shift 3
    done
    extras=$(dialog_checklist "Desktop Applications" "${items[@]}") || return 1
    for app in ${unlisted}; do extras+="${extras:+ }${app}"; done
    DESKTOP_EXTRAS="${extras}"
    export DESKTOP_EXTRAS
}

screen_desktop_config() {
    local desktop="${DESKTOP_TYPE:-kde}"

    if [[ "${desktop}" == "gnome" ]]; then
        _screen_desktop_config_gnome
    else
        _screen_desktop_config_kde
    fi
}

_screen_desktop_config_kde() {
    local info_text=""
    info_text+="The following desktop environment will be installed:\n\n"
    info_text+="  KDE Plasma Desktop (kde-plasma + kde-baseapps)\n"
    info_text+="  Display Manager: SDDM\n"
    info_text+="  Audio: PipeWire (with PulseAudio compatibility)\n"
    info_text+="  Session: elogind (required for KDE without systemd)\n"
    info_text+="  Networking: NetworkManager\n\n"
    info_text+="Additional applications can be selected below."

    dialog_msgbox "Desktop Environment" "${info_text}" || return "${TUI_ABORT}"

    # Desktop application checklist
    _ask_apps \
        "konsole"      "Terminal emulator"        "on"  \
        "dolphin"      "File manager"             "on"  \
        "kate"         "Text editor"              "on"  \
        "firefox"      "Firefox web browser"      "on"  \
        "gwenview"     "Image viewer"             "on"  \
        "okular"       "Document viewer"          "on"  \
        "ark"          "Archive manager"          "on"  \
        "spectacle"    "Screenshot tool"          "on"  \
        "kcalc"        "Calculator"               "off" \
        "kwalletmanager" "Wallet manager"         "off" \
        "elisa"        "Music player"             "off" \
        "vlc"          "VLC media player"         "off" \
        "gimp"         "Image editor"             "off" \
        "inkscape"     "Vector graphics editor"   "off" \
        "krita"        "Digital painting"         "off" \
        "kdenlive"     "Video editor"             "off" \
        "obs"          "Screen recorder/streamer" "off" \
        "libreoffice"  "LibreOffice suite"        "off" \
        "thunderbird"  "Thunderbird email client" "off" \
        || return "${TUI_BACK}"

    einfo "Desktop extras: ${DESKTOP_EXTRAS}"
    return "${TUI_NEXT}"
}

_screen_desktop_config_gnome() {
    local info_text=""
    info_text+="The following desktop environment will be installed:\n\n"
    info_text+="  GNOME Desktop\n"
    info_text+="  Display Manager: GDM\n"
    info_text+="  Audio: PipeWire (with PulseAudio compatibility)\n"
    info_text+="  Session: elogind (required for GNOME without systemd)\n"
    info_text+="  Networking: NetworkManager\n\n"
    info_text+="Additional applications can be selected below."

    dialog_msgbox "Desktop Environment" "${info_text}" || return "${TUI_ABORT}"

    # GNOME application checklist
    _ask_apps \
        "gnome-tweaks"   "GNOME Tweaks"                  "on"  \
        "gnome-calendar" "GNOME Calendar"                "off" \
        "gnome-weather"  "GNOME Weather"                 "off" \
        "gnome-maps"     "GNOME Maps"                    "off" \
        "gnome-boxes"    "Virtual machines (GNOME Boxes)" "off" \
        "firefox"        "Firefox web browser"           "on"  \
        "vlc"            "VLC media player"              "off" \
        "libreoffice"    "LibreOffice suite"             "off" \
        "gimp"           "GIMP image editor"             "off" \
        || return "${TUI_BACK}"

    einfo "Desktop extras: ${DESKTOP_EXTRAS}"
    return "${TUI_NEXT}"
}
