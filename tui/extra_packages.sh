#!/usr/bin/env bash
# tui/extra_packages.sh — Additional packages + nonfree repo + peripheral tools
source "${LIB_DIR}/protection.sh"

# _extra_pkg_state — "on"/"off" for a checklist package. A list that already
# exists (preset, or an earlier pass through this screen) decides; the default
# only applies when nobody has chosen yet.
_extra_pkg_state() {
    local pkg="$1" default="$2"
    if [[ -z "${EXTRA_PACKAGES+x}" ]]; then
        echo "${default}"
    elif [[ " ${EXTRA_PACKAGES} " == *" ${pkg} "* ]]; then
        echo "on"
    else
        echo "off"
    fi
}

# _hw_tool_state <answer so far> — Ticked unless somebody has said "no"
_hw_tool_state() { if [[ "$1" == "no" ]]; then echo "off"; else echo "on"; fi; }

screen_extra_packages() {
    # Step 1: Build checklist — base items + conditional hardware items
    local -a base_packages=(
        "fastfetch"    "System info tool (like neofetch)"        "on"
        "btop"         "Resource monitor (top/htop alternative)" "on"
        "kitty"        "GPU-accelerated terminal emulator"       "on"
        "fish-shell"   "Fish shell"                              "off"
        "zsh"          "Z shell"                                 "off"
        "neovim"       "Neovim text editor"                      "off"
        "tmux"         "Terminal multiplexer"                    "off"
        "htop"         "Interactive process viewer"              "off"
        "ranger"       "Console file manager"                    "off"
        "flatpak"      "Flatpak application manager"             "off"
        "v4l-utils"    "Video4Linux webcam/capture utilities"    "off"
    )
    local -a checklist_args=()
    local offered=" " i
    for (( i = 0; i < ${#base_packages[@]}; i += 3 )); do
        checklist_args+=("${base_packages[i]}" "${base_packages[i+1]}" \
            "$(_extra_pkg_state "${base_packages[i]}" "${base_packages[i+2]}")")
        offered+="${base_packages[i]} "
    done

    # Chosen packages the checklist does not offer go to the free-form field
    local -a chosen=() typed=()
    local pkg
    read -ra chosen <<< "${EXTRA_PACKAGES:-}"
    for pkg in "${chosen[@]}"; do
        [[ "${offered}" == *" ${pkg} "* ]] || typed+=("${pkg}")
    done

    # Conditional: ASUS ROG tools (only shown when ROG hardware detected)
    if [[ "${ASUS_ROG_DETECTED:-0}" == "1" ]]; then
        checklist_args+=("asusctl" "ASUS ROG control (fan curves, RGB, performance)" "$(_hw_tool_state "${ENABLE_ASUSCTL:-}")")
    fi

    # Conditional: Fingerprint reader (only shown when fingerprint hardware detected)
    if [[ "${FINGERPRINT_DETECTED:-0}" == "1" ]]; then
        checklist_args+=("fingerprint" "Fingerprint auth (fprintd + libfprint)" "$(_hw_tool_state "${ENABLE_FINGERPRINT:-}")")
    fi

    # Conditional: Thunderbolt (only shown when Thunderbolt controller detected)
    if [[ "${THUNDERBOLT_DETECTED:-0}" == "1" ]]; then
        checklist_args+=("thunderbolt" "Thunderbolt device manager (bolt)" "$(_hw_tool_state "${ENABLE_THUNDERBOLT:-}")")
    fi

    # Conditional: IIO sensors (only shown when sensors detected)
    if [[ "${SENSORS_DETECTED:-0}" == "1" ]]; then
        checklist_args+=("iio-sensors" "Auto-rotation / ambient light sensor proxy" "$(_hw_tool_state "${ENABLE_SENSORS:-}")")
    fi

    # Conditional: WWAN LTE modem (only shown when WWAN hardware detected)
    if [[ "${WWAN_DETECTED:-0}" == "1" ]]; then
        checklist_args+=("wwan-tools" "WWAN LTE modem support (ModemManager)" "$(_hw_tool_state "${ENABLE_WWAN:-}")")
    fi

    # Conditional: Surface touchscreen daemon (only shown when Surface hardware detected)
    if [[ "${SURFACE_DETECTED:-0}" == "1" ]]; then
        checklist_args+=("surface-tools" "Surface touchscreen daemon (iptsd)" "$(_hw_tool_state "${ENABLE_IPTSD:-}")")
    fi

    # niri ecosystem — scrollable-tiling Wayland session (all packages are in
    # official Void repos, unlike the Hyprland stack)
    checklist_args+=("niri-ecosystem" "niri + ekosystem (Waybar, fuzzel, mako, xwayland-satellite...)" "$( [[ "${ENABLE_NIRI:-no}" == "yes" ]] && echo "on" || echo "off" )")
    checklist_args+=("mango-ecosystem" "mango + ekosystem (Waybar, rofi, foot, mako, portal wlr...)" "$( [[ "${ENABLE_MANGO:-no}" == "yes" ]] && echo "on" || echo "off" )")

    # Hyprland ecosystem — standalone Wayland desktop (needs a third-party repo)
    checklist_args+=("hyprland-ecosystem" "Hyprland + ekosystem (Waybar, wofi, mako, grim... — repo third-party)" "$( [[ "${ENABLE_HYPRLAND:-no}" == "yes" ]] && echo "on" || echo "off" )")

    # Noctalia Shell — Wayland shell with compositor
    checklist_args+=("noctalia-shell" "Noctalia Shell (Wayland shell + compositor)" "$( [[ "${ENABLE_NOCTALIA:-no}" == "yes" ]] && echo "on" || echo "off" )")

    # Gaming — Steam, gamescope, MangoHud
    checklist_args+=("gaming" "Gaming (Steam, gamescope, MangoHud)" "$( [[ "${ENABLE_GAMING:-no}" == "yes" ]] && echo "on" || echo "off" )")

    checklist_args+=(
        "nonfree-repo" "Enable nonfree repository"               "$( [[ "${ENABLE_NONFREE:-no}" == "yes" ]] && echo "on" || echo "off" )"
    )

    local selections
    selections=$(dialog_checklist "Extra Packages" "${checklist_args[@]}") || return "${TUI_BACK}"

    # Parse checklist selections
    local cleaned
    cleaned=$(echo "${selections}" | tr -d '"')

    local -a pkgs=()
    ENABLE_NONFREE="no"
    ENABLE_HYPRLAND="no"
    ENABLE_NIRI="no"
    ENABLE_MANGO="no"
    ENABLE_NOCTALIA="no"
    ENABLE_GAMING="no"
    # Not ticked is "no" only for what was on the list
    local pair detected
    for pair in "${HW_TOOLS[@]}"; do
        detected="${pair%%:*}"
        if [[ "${!detected:-0}" == "1" ]]; then printf -v "${pair#*:}" '%s' "no"; fi
    done

    local item
    for item in ${cleaned}; do
        case "${item}" in
            nonfree-repo)
                ENABLE_NONFREE="yes"
                ;;
            asusctl)
                ENABLE_ASUSCTL="yes"
                ;;
            fingerprint)
                ENABLE_FINGERPRINT="yes"
                ;;
            thunderbolt)
                ENABLE_THUNDERBOLT="yes"
                ;;
            iio-sensors)
                ENABLE_SENSORS="yes"
                ;;
            wwan-tools)
                ENABLE_WWAN="yes"
                ;;
            surface-tools)
                ENABLE_IPTSD="yes"
                ;;
            hyprland-ecosystem)
                ENABLE_HYPRLAND="yes"
                ;;
            niri-ecosystem)
                ENABLE_NIRI="yes"
                ;;
            mango-ecosystem)
                ENABLE_MANGO="yes"
                ;;
            gaming)
                ENABLE_GAMING="yes"
                # Gaming requires nonfree repo (Steam)
                ENABLE_NONFREE="yes"
                ;;
            noctalia-shell)
                ENABLE_NOCTALIA="yes"
                # Ask which Wayland compositor to install
                local compositor on_hyprland="off" on_niri="off" on_sway="off"
                case "${NOCTALIA_COMPOSITOR:-}" in
                    niri) on_niri="on" ;;
                    sway) on_sway="on" ;;
                    *)    on_hyprland="on" ;;
                esac
                compositor=$(dialog_radiolist "Select Wayland Compositor for Noctalia" \
                    "Hyprland" "Hyprland — dynamic tiling Wayland compositor" "${on_hyprland}" \
                    "niri"     "Niri — scrollable-tiling Wayland compositor"  "${on_niri}" \
                    "sway"     "Sway — i3-compatible Wayland compositor"      "${on_sway}" \
                ) || return "${TUI_BACK}"
                NOCTALIA_COMPOSITOR=$(echo "${compositor}" | tr -d '"')
                export NOCTALIA_COMPOSITOR
                ;;
            *)
                pkgs+=("${item}")
                ;;
        esac
    done

    export ENABLE_NONFREE ENABLE_HYPRLAND ENABLE_NIRI ENABLE_MANGO ENABLE_NOCTALIA ENABLE_GAMING \
           ENABLE_ASUSCTL ENABLE_FINGERPRINT ENABLE_THUNDERBOLT ENABLE_SENSORS ENABLE_WWAN \
           ENABLE_IPTSD

    # Step 2: Free-form input for additional packages
    local extra
    extra=$(dialog_inputbox "Additional Packages" \
        "Enter any additional packages (space-separated).\n\n\
Examples: nano lsof curl git\n\n\
Leave empty to skip:" \
        "${typed[*]}") || return "${TUI_BACK}"

    # Combine checklist + free-form packages
    local all_pkgs="${pkgs[*]}"
    [[ -n "${extra}" ]] && all_pkgs="${all_pkgs:+${all_pkgs} }${extra}"

    EXTRA_PACKAGES="${all_pkgs}"
    export EXTRA_PACKAGES

    einfo "Extra packages: ${EXTRA_PACKAGES:-none}"
    [[ "${ENABLE_NONFREE}" == "yes" ]] && einfo "Nonfree repository: enabled"
    [[ "${ENABLE_HYPRLAND}" == "yes" ]] && einfo "Hyprland ecosystem: enabled"
    [[ "${ENABLE_NIRI:-no}" == "yes" ]] && einfo "niri ecosystem: enabled"
    [[ "${ENABLE_MANGO:-no}" == "yes" ]] && einfo "mango ecosystem: enabled"
    [[ "${ENABLE_NOCTALIA}" == "yes" ]] && einfo "Noctalia Shell: enabled (compositor: ${NOCTALIA_COMPOSITOR:-Hyprland})"
    [[ "${ENABLE_GAMING}" == "yes" ]] && einfo "Gaming: enabled (Steam, gamescope, MangoHud)"
    [[ "${ENABLE_ASUSCTL:-no}" == "yes" ]] && einfo "ASUS ROG tools: enabled"
    [[ "${ENABLE_FINGERPRINT:-no}" == "yes" ]] && einfo "Fingerprint reader: fprintd enabled"
    [[ "${ENABLE_THUNDERBOLT:-no}" == "yes" ]] && einfo "Thunderbolt: bolt enabled"
    [[ "${ENABLE_SENSORS:-no}" == "yes" ]] && einfo "IIO sensors: iio-sensor-proxy enabled"
    [[ "${ENABLE_WWAN:-no}" == "yes" ]] && einfo "WWAN LTE: ModemManager enabled"
    [[ "${ENABLE_IPTSD:-no}" == "yes" ]] && einfo "Surface tools: iptsd enabled"
    return "${TUI_NEXT}"
}
