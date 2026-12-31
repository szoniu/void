#!/usr/bin/env bash
# desktop.sh — Desktop environment installation for Void Linux
source "${LIB_DIR}/protection.sh"

# desktop_install — Install desktop environment (KDE Plasma or GNOME)
desktop_install() {
    einfo "=== Desktop Installation ==="

    _install_gpu_drivers

    local desktop="${DESKTOP_TYPE:-kde}"
    if [[ "${desktop}" == "gnome" ]]; then
        _install_gnome_desktop
        _install_gnome_apps
        _install_gnome_lang
        _configure_gnome_locale
    else
        _install_kde_plasma
        _install_kde_apps
        _install_kde_lang
        _configure_plasma_locale
    fi

    _install_bluetooth
    _install_printing

    einfo "=== Desktop installation complete ==="
}

# _install_gpu_drivers — Install GPU-specific drivers
_install_gpu_drivers() {
    local gpu="${GPU_VENDOR:-}"

    # Hybrid GPU: install iGPU drivers first, then dGPU drivers
    if [[ "${HYBRID_GPU:-no}" == "yes" ]]; then
        case "${IGPU_VENDOR:-}" in
            intel) _install_intel_drivers ;;
            amd)   _install_amd_drivers ;;
        esac
    fi

    case "${gpu}" in
        nvidia)
            _install_nvidia_drivers
            ;;
        amd)
            # Skip if already installed as iGPU above
            if [[ "${HYBRID_GPU:-no}" != "yes" || "${IGPU_VENDOR:-}" != "amd" ]]; then
                _install_amd_drivers
            fi
            ;;
        intel)
            # Skip if already installed as iGPU above
            if [[ "${HYBRID_GPU:-no}" != "yes" || "${IGPU_VENDOR:-}" != "intel" ]]; then
                _install_intel_drivers
            fi
            ;;
        *)
            # none, unknown or empty. The desktop still needs OpenGL, if only
            # software rendering: without mesa-dri the SDDM greeter exits and
            # leaves a black screen.
            einfo "No specific GPU driver — installing mesa-dri for software rendering"
            try "Installing generic Mesa drivers" xbps-install -y mesa-dri
            ;;
    esac
}

# _install_nvidia_drivers — Install NVIDIA proprietary drivers
_install_nvidia_drivers() {
    einfo "Installing NVIDIA drivers..."

    # NVIDIA requires nonfree repo
    if [[ "${ENABLE_NONFREE:-no}" != "yes" ]]; then
        ewarn "NVIDIA drivers require nonfree repo — enabling it"
        local mirror="${MIRROR_URL:-${VOID_REPO_BASE}}"
        mkdir -p /etc/xbps.d
        echo "repository=${mirror}/current/nonfree" > /etc/xbps.d/10-repository-nonfree.conf
        try "Syncing nonfree repo" xbps-install -S
    fi

    if [[ "${GPU_USE_NVIDIA_OPEN:-no}" == "yes" ]]; then
        try "Installing NVIDIA open drivers" xbps-install -y nvidia nvidia-open-dkms
    else
        try "Installing NVIDIA drivers" xbps-install -y nvidia
    fi

    # Load nvidia modules at boot
    mkdir -p /etc/modules-load.d
    cat > /etc/modules-load.d/nvidia.conf << 'NVEOF'
nvidia
nvidia_modeset
nvidia_uvm
nvidia_drm
NVEOF

    # Enable DRM KMS for Wayland
    mkdir -p /etc/modprobe.d
    echo "options nvidia_drm modeset=1 fbdev=1" > /etc/modprobe.d/nvidia.conf

    einfo "NVIDIA drivers installed"
}

# _install_amd_drivers — Install AMD GPU drivers (mesa)
_install_amd_drivers() {
    einfo "Installing AMD GPU drivers..."

    try "Installing AMD drivers" xbps-install -y mesa-dri vulkan-loader mesa-vulkan-radeon

    einfo "AMD GPU drivers installed"
}

# _install_intel_drivers — Install Intel GPU drivers
_install_intel_drivers() {
    einfo "Installing Intel GPU drivers..."

    try "Installing Intel drivers" xbps-install -y mesa-dri vulkan-loader mesa-vulkan-intel intel-video-accel

    einfo "Intel GPU drivers installed"
}

# _install_kde_plasma — Install KDE Plasma desktop
_install_kde_plasma() {
    einfo "Installing KDE Plasma desktop..."

    # Plasma itself only needs Xwayland (plasma-workspace depends on
    # xorg-server-xwayland, not on the full xorg-server), and SDDM pulls in
    # nothing X-related on its own — so a Wayland-only KDE really does end up
    # without xorg-server on disk.
    local -a x_pkgs=(xorg-minimal)
    if [[ "${WAYLAND_ONLY:-no}" == "yes" ]]; then
        x_pkgs=(xorg-server-xwayland)
    fi

    try "Installing KDE Plasma" xbps-install -y \
        kde-plasma \
        kde-baseapps \
        "${x_pkgs[@]}" \
        sddm \
        elogind \
        dbus

    # PipeWire audio
    try "Installing PipeWire" xbps-install -y \
        pipewire \
        wireplumber \
        alsa-pipewire \
        libspa-bluetooth

    # Enable services
    _enable_service "dbus"
    _enable_service "sddm"
    _elogind_through_dbus

    # Disable conflicting services (sddm manages its own tty)
    rm -f /var/service/agetty-tty7 2>/dev/null || true

    # Configure SDDM theme
    mkdir -p /etc/sddm.conf.d
    cat > /etc/sddm.conf.d/void.conf << 'SDDMEOF'
[Theme]
Current=breeze

[General]
InputMethod=
SDDMEOF

    if [[ "${WAYLAND_ONLY:-no}" == "yes" ]]; then
        # SDDM defaults to an X11 greeter; without this it would start
        # xorg-server at boot — which is exactly what Wayland-only avoids.
        # kwin_wayland is the compositor Plasma already ships, so no weston.
        cat > /etc/sddm.conf.d/10-wayland.conf << 'SDDMWLEOF'
[General]
DisplayServer=wayland
GreeterEnvironment=QT_WAYLAND_SHELL_INTEGRATION=layer-shell

[Wayland]
CompositorCommand=kwin_wayland --drm --no-lockscreen --no-global-shortcuts --locale1
SDDMWLEOF
        einfo "  SDDM configured for a Wayland greeter"
    fi

    # PipeWire autostart config
    mkdir -p /etc/pipewire
    if [[ -f /usr/share/pipewire/pipewire.conf ]]; then
        cp /usr/share/pipewire/pipewire.conf /etc/pipewire/
    fi

    # PipeWire XDG autostart (Void uses runit — no system service for PipeWire)
    _create_pipewire_autostart

    einfo "KDE Plasma installed"
}

# _install_kde_apps — Install selected KDE applications
_install_kde_apps() {
    local extras="${DESKTOP_EXTRAS:-}"

    if [[ -z "${extras}" ]]; then
        return 0
    fi

    einfo "Installing KDE applications..."

    # extras is space-separated from dialog checklist (may have quotes)
    local cleaned
    cleaned=$(echo "${extras}" | tr -d '"')

    # Map app names to package names (where they differ)
    local app pkg
    for app in ${cleaned}; do
        case "${app}" in
            obs-studio) pkg="obs" ;;
            vscode)
                ewarn "vscode is not available in Void repos — skipping (install manually or use flatpak)"
                continue
                ;;
            *) pkg="${app}" ;;
        esac

        einfo "Installing optional app: ${pkg}"
        xbps-install -y "${pkg}" 2>/dev/null || ewarn "Package '${pkg}' not available, skipping"
    done

    einfo "KDE applications installed"
}

# _install_kde_lang — KDE language packs (Void bundles translations in main packages)
_install_kde_lang() {
    # Void Linux includes translations in the main KDE packages (no separate -lang/-l10n pkgs)
    # Nothing to install — locale is configured in _configure_plasma_locale
    return 0
}

# _configure_plasma_locale — Set Plasma locale for new users via skel
_configure_plasma_locale() {
    local locale="${LOCALE:-en_US.UTF-8}"
    local lang="${locale%%_*}"

    if [[ "${lang}" == "en" ]]; then
        return 0
    fi

    einfo "Configuring Plasma locale: ${locale}"

    # plasma-localerc in /etc/skel — new users get correct locale automatically
    mkdir -p /etc/skel/.config
    cat > /etc/skel/.config/plasma-localerc << PLEOF
[Formats]
LANG=${locale}

[Translations]
LANGUAGE=${lang}
PLEOF

    einfo "Plasma locale configured"
}

# _install_gnome_desktop — Install GNOME desktop
_install_gnome_desktop() {
    einfo "Installing GNOME desktop..."

    # GDM in Void depends on the full xorg-server (not just Xwayland), so a
    # Wayland-only GNOME cannot use it — the package would drag Xorg back in
    # no matter what else we leave out. greetd + tuigreet is the replacement:
    # a console greeter that launches the Wayland session directly. GNOME's
    # own components (gnome-shell, gnome-session, mutter) have no xorg-server
    # dependency, so this really does produce a system without it.
    if [[ "${WAYLAND_ONLY:-no}" == "yes" ]]; then
        try "Installing GNOME (Wayland-only)" xbps-install -y \
            gnome \
            xorg-server-xwayland \
            greetd \
            tuigreet \
            elogind \
            dbus
    else
        try "Installing GNOME" xbps-install -y \
            gnome \
            xorg-minimal \
            gdm \
            elogind \
            dbus
    fi

    # PipeWire audio
    try "Installing PipeWire" xbps-install -y \
        pipewire \
        wireplumber \
        alsa-pipewire \
        libspa-bluetooth

    # Enable services
    _enable_service "dbus"
    if [[ "${WAYLAND_ONLY:-no}" == "yes" ]]; then
        _configure_greetd "gnome-wayland"
        _enable_service "greetd"
    else
        _enable_service "gdm"
    fi
    _enable_service "elogind"

    # Disable conflicting services (the display manager owns its own tty)
    rm -f /var/service/agetty-tty7 2>/dev/null || true

    # PipeWire autostart config
    mkdir -p /etc/pipewire
    if [[ -f /usr/share/pipewire/pipewire.conf ]]; then
        cp /usr/share/pipewire/pipewire.conf /etc/pipewire/
    fi

    # PipeWire XDG autostart (Void uses runit — no system service for PipeWire)
    _create_pipewire_autostart

    einfo "GNOME installed"
}

# _install_gnome_apps — Install selected GNOME applications
_install_gnome_apps() {
    local extras="${DESKTOP_EXTRAS:-}"

    if [[ -z "${extras}" ]]; then
        return 0
    fi

    einfo "Installing GNOME applications..."

    # extras is space-separated from dialog checklist (may have quotes)
    local cleaned
    cleaned=$(echo "${extras}" | tr -d '"')

    local app
    for app in ${cleaned}; do
        einfo "Installing optional app: ${app}"
        xbps-install -y "${app}" 2>/dev/null || ewarn "Package '${app}' not available, skipping"
    done

    einfo "GNOME applications installed"
}

# _install_gnome_lang — GNOME language packs (Void bundles translations in main packages)
_install_gnome_lang() {
    # Void Linux includes translations in the main GNOME packages (no separate -locale pkgs)
    # Nothing to install — locale is configured in _configure_gnome_locale
    return 0
}

# _configure_gnome_locale — Set GNOME locale for new users via dconf + skel
_configure_gnome_locale() {
    local locale="${LOCALE:-en_US.UTF-8}"
    local lang="${locale%%_*}"

    if [[ "${lang}" == "en" ]]; then
        return 0
    fi

    einfo "Configuring GNOME locale: ${locale}"

    # dconf profile — system-wide locale override
    mkdir -p /etc/dconf/profile
    cat > /etc/dconf/profile/user << 'DCONFEOF'
user-db:user
system-db:local
DCONFEOF

    mkdir -p /etc/dconf/db/local.d
    cat > /etc/dconf/db/local.d/00-locale << LOCEOF
[system/locale]
region='${locale}'
format-locale='${locale}'
LOCEOF
    dconf update 2>/dev/null || true

    # Skip GNOME initial setup for new users
    mkdir -p /etc/skel/.config
    echo "yes" > /etc/skel/.config/gnome-initial-setup-done

    einfo "GNOME locale configured"
}

# _create_pipewire_autostart — Create XDG autostart entries for PipeWire
# Void uses runit (no systemd user services), so PipeWire must start per-user via XDG autostart
_create_pipewire_autostart() {
    local autostart_dir="/etc/xdg/autostart"
    mkdir -p "${autostart_dir}"

    local svc
    for svc in pipewire pipewire-pulse wireplumber; do
        cat > "${autostart_dir}/${svc}.desktop" << PWEOF
[Desktop Entry]
Type=Application
Name=${svc}
Exec=/usr/bin/${svc}
X-KDE-autostart-phase=0
PWEOF
    done

    einfo "PipeWire XDG autostart entries created"
}

# _install_bluetooth — Install Bluetooth support (auto when hardware detected)
_install_bluetooth() {
    if [[ "${BLUETOOTH_DETECTED:-0}" != "1" ]]; then
        return 0
    fi

    einfo "Installing Bluetooth support..."
    try "Installing bluez" xbps-install -y bluez
    _enable_service "bluetoothd"
    einfo "Bluetooth support installed"
}

# install_hyprland_ecosystem — Hyprland + Waybar, wofi, mako, grim, slurp, ...
#
# Void does NOT ship Hyprland: void-packages has hyprutils/hyprwayland-scanner
# (dependencies) but no Hyprland, hyprpaper, hypridle or hyprlock. The whole
# compositor stack has to come from a third-party repo. Note the package names:
# `Waybar` with a capital W (`waybar` silently resolves to nothing), but the
# compositor is `hyprland` in lower case. `Hyprland` exists in the blackhole
# index only as the virtual `cmd:Hyprland` in `provides`, which xbps-install
# does not resolve — the loop below then skipped the compositor itself (void#32).
install_hyprland_ecosystem() {
    if [[ "${ENABLE_HYPRLAND:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing Hyprland ecosystem..."

    local why="its repository answers, but the package could not be installed" later="xbps-install -S hyprland"
    if ! _setup_hyprland_repo; then
        why="its third-party repository was not available"
        # The official one has no hyprland, so without this entry the command cannot work
        later="echo repository=$(_hyprland_repo_url) > /etc/xbps.d/20-blackhole.conf; ${later}"
    fi

    # Packages that only exist in the third-party repo. hyprland-guiutils carries
    # the dialogs Hyprland itself opens (hyprland-dialog, update screen).
    local -a hypr_third_party=(
        hyprland hyprpaper hypridle hyprlock hyprland-guiutils xdg-desktop-portal-hyprland
    )
    # Packages from official Void repos
    local -a hypr_official=(
        Waybar wofi mako foot grim slurp wl-clipboard brightnessctl
    )

    local pkg
    for pkg in "${hypr_third_party[@]}" "${hypr_official[@]}"; do
        xbps-install -y "${pkg}" 2>/dev/null || ewarn "Package '${pkg}' not available, skipping"
    done

    if [[ ! -x "${SESSION_ROOT:-}/usr/bin/Hyprland" ]]; then
        ewarn "Hyprland itself did not install: ${why}."
        ewarn "The rest of the Wayland tools are installed; try again later, as root: ${later}"
        { printf '%s\t%s\t%s\n' "$(date '+%F %T')" "Hyprland (${why})" \
            "${later}" >> "${SKIPPED_LOG}"; } 2>/dev/null || true
    fi

    if [[ -x "${SESSION_ROOT:-}/usr/bin/start-hyprland" ]]; then _hyprland_write_default_config; fi
    _hyprland_write_session_file

    einfo "Hyprland ecosystem installed"
}

# _hyprland_write_default_config — hyprland.lua and the bar, for new accounts and for the
# one that is there already
#
# In Lua, which it reads since 0.55; from 0.57 on it does not look for hyprland.conf, and
# without a file of ours it starts with an American keyboard. The same configuration as in
# the Gentoo installer.
_hyprland_write_default_config() {
    local skel="${SKEL_DIR:-/etc/skel}/.config" scale="1"
    mkdir -p "${skel}/hypr" "${skel}/waybar"
    if [[ "${APPLE_DETECTED:-0}" == "1" ]]; then scale='"auto"'; fi     # Retina
    local kb_layout; kb_layout=$(_xkb_layout)

    cat > "${skel}/hypr/hyprland.lua" << HYPREOF
-- Hyprland config — generated by ${INSTALLER_NAME}

hl.monitor({ output = "", mode = "preferred", position = "auto", scale = ${scale} })

hl.env("QT_QPA_PLATFORM", "wayland")
hl.env("MOZ_ENABLE_WAYLAND", "1")

hl.config({
    general = { gaps_in = 5, gaps_out = 10 },
    decoration = {
        rounding = 8,      -- with 20 the corner cuts the first letter in foot
        rounding_power = 2,
        shadow = { enabled = true, range = 4, render_power = 3, color = "rgba(1a1a1aee)" },
        blur = { enabled = true, size = 3, passes = 2, vibrancy = 0.1696 },
    },
    input = {
        kb_layout = "${kb_layout}",
        follow_mouse = 1,
        touchpad = { natural_scroll = false },
    },
})

-- Autostart. Void has no service for PipeWire, and only Plasma and GNOME read
-- /etc/xdg/autostart
hl.on("hyprland.start", function() hl.exec_cmd("dbus-update-activation-environment --systemd --all") end)
hl.on("hyprland.start", function() hl.exec_cmd("sh -c 'pipewire & sleep 1; wireplumber & exec pipewire-pulse'") end)
hl.on("hyprland.start", function() hl.exec_cmd("waybar") end)
hl.on("hyprland.start", function() hl.exec_cmd("mako") end)

-- Keys
local mod = "SUPER"
hl.bind(mod .. " + Return", hl.dsp.exec_cmd("foot"))
hl.bind(mod .. " + SPACE", hl.dsp.exec_cmd("wofi --show drun"))
hl.bind(mod .. " + Q", hl.dsp.window.close())
hl.bind(mod .. " + M", hl.dsp.exit())
hl.bind(mod .. " + V", hl.dsp.window.float({ action = "toggle" }))
hl.bind(mod .. " + F", hl.dsp.window.fullscreen())
for _, d in ipairs({ "left", "right", "up", "down" }) do
    hl.bind(mod .. " + " .. d, hl.dsp.focus({ direction = d }))
end
for i = 1, 5 do
    hl.bind(mod .. " + " .. i, hl.dsp.focus({ workspace = i }))
    hl.bind(mod .. " + SHIFT + " .. i, hl.dsp.window.move({ workspace = i }))
end

-- Volume, brightness, a screenshot of the marked part to the clipboard
hl.bind("XF86AudioRaiseVolume", hl.dsp.exec_cmd("wpctl set-volume -l 1.0 @DEFAULT_AUDIO_SINK@ 5%+"), { locked = true, repeating = true })
hl.bind("XF86AudioLowerVolume", hl.dsp.exec_cmd("wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-"), { locked = true, repeating = true })
hl.bind("XF86AudioMute", hl.dsp.exec_cmd("wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle"), { locked = true })
hl.bind("XF86MonBrightnessUp", hl.dsp.exec_cmd("brightnessctl set 5%+"), { locked = true, repeating = true })
hl.bind("XF86MonBrightnessDown", hl.dsp.exec_cmd("brightnessctl set 5%-"), { locked = true, repeating = true })
hl.bind("Print", hl.dsp.exec_cmd("grim -g \\"\$(slurp)\\" - | wl-copy"))
HYPREOF

    # Words, not icons: the font with the icons is a package of its own
    cat > "${skel}/waybar/config.jsonc" << 'WAYBAREOF'
{
    "layer": "top",
    "spacing": 12,
    "modules-left": ["hyprland/workspaces", "niri/workspaces"],
    "modules-center": ["clock"],
    "modules-right": ["tray", "network", "wireplumber", "battery"],
    "clock": { "format": "{:L%a %d %b  %H:%M}", "tooltip-format": "{calendar}" },
    "network": { "format-wifi": "{essid} {signalStrength}%", "format-ethernet": "{ifname}", "format-disconnected": "offline" },
    "wireplumber": { "format": "vol {volume}%", "format-muted": "muted" },
    "battery": { "format": "bat {capacity}%", "format-charging": "bat {capacity}% +" }
}
WAYBAREOF

    # The account can be older than this installation (a kept @home): a configuration that
    # is there stays, also under the name that ours would take over from. Through a link
    # (settings kept in a repository) root would write somewhere else.
    if [[ -z "${USERNAME:-}" ]]; then return 0; fi
    local home file other new
    home=$(getent passwd "${USERNAME}" 2>/dev/null | cut -d: -f6) || true
    if [[ -z "${home}" || ! -d "${home}" ]]; then return 0; fi
    for file in hypr/hyprland.lua waybar/config.jsonc; do
        if [[ -L "${home}/.config" || -L "${home}/.config/${file%/*}" || -L "${home}/.config/${file}" ]]; then continue; fi
        # -L as well: a link that leads nowhere in here can be fine in the running system
        other="hypr/hyprland.conf"; if [[ "${file}" == waybar/* ]]; then other="waybar/config"; fi
        if [[ "${file}" == hypr/* && -e "${home}/.config/${other}" && ! -s "${home}/.config/${file}" ]]; then
            ewarn "The .config/${other} of ${USERNAME} stays as it is, but from version 0.57 on Hyprland reads hyprland.lua only. Ours: /etc/skel/.config/${file}"
        fi
        if [[ -s "${home}/.config/${file}" || -e "${home}/.config/${other}" || -L "${home}/.config/${other}" ]]; then continue; fi
        _user_config_dir "${home}" ".config/${file%/*}"
        # Under its name only when it is whole and the user's: a run after a power cut
        # would take half a file, or one of root's, for a configuration of their own
        new=$(mktemp "${home}/.config/${file}.XXXXXX") || continue
        cp "${skel}/${file}" "${new}"; chmod 644 "${new}"
        chown -h "${USERNAME}:${USERNAME}" "${new}"
        mv -f "${new}" "${home}/.config/${file}"
    done
}

# _setup_hyprland_repo — Add the third-party repo carrying the Hyprland stack.
#
# A dead repository entry is worse than none: xbps reports an error on *every*
# subsequent `xbps-install -S`, and an orphaned package from a dead repo can
# block the whole system update once Void bumps a soname (xbps transactions are
# all-or-nothing). So the entry is only kept when the repo actually answers.
#
# Its public key comes with the installer. xbps would ask whether to take it, and -y is
# no answer to that: with nobody at the keyboard every package was refused later. Nothing
# here ever says yes, so a repository signed with another key is not added.
_hyprland_repo_url() { echo "https://mirror.black-hole.dev/$(xbps-uhelper arch 2>/dev/null || echo x86_64)"; }
_HYPRLAND_REPO_KEY="87:5b:3a:ce:d7:92:67:ef:db:76:1b:19:14:41:c0:79"
# Returns 1 when it was not added now: install_hyprland_ecosystem says then what failed.
# An entry of an earlier try may be there all the same.
_setup_hyprland_repo() {
    local repo_url
    repo_url=$(_hyprland_repo_url)
    local conf="/etc/xbps.d/20-blackhole.conf"

    mkdir -p /etc/xbps.d

    # Clean up entries for repos that are known to be gone, so an upgrade path
    # from an older installer run does not keep erroring out.
    rm -f /etc/xbps.d/20-hyprland-extra.conf \
          /etc/xbps.d/hyprland-void.conf /etc/xbps.d/void-extra.conf 2>/dev/null || true

    if ! curl -fsSL --max-time 15 -o /dev/null "${repo_url}/${repo_url##*/}-repodata" 2>/dev/null; then
        ewarn "Hyprland repo ${repo_url} is unreachable — skipping repo setup"
        return 1
    fi

    if ! { mkdir -p /var/db/xbps/keys && cp "${DATA_DIR}/hyprland-repo-key.plist" "/var/db/xbps/keys/${_HYPRLAND_REPO_KEY}.plist"; } ||
       ! xbps-install -S -i -R "${repo_url}" </dev/null >> "${LOG_FILE}" 2>&1; then
        ewarn "${repo_url} does not answer, or is signed with a key this installer does not know. Not added"
        return 1
    fi

    einfo "Adding Hyprland third-party repository: ${repo_url}"
    echo "repository=${repo_url}" > "${conf}"
    try "Syncing third-party repository" xbps-install -Sy
}

# install_gaming — Install gaming packages (Steam, gamescope, MangoHud)
install_gaming() {
    if [[ "${ENABLE_GAMING:-no}" != "yes" ]]; then
        return 0
    fi

    einfo "Installing gaming packages..."

    # Steam requires nonfree repo (32-bit libs + proprietary)
    # Void glibc supports native Steam (no Flatpak workaround needed)
    local -a gaming_pkgs=(
        steam
        gamescope
        MangoHud
        steam-udev-rules
    )

    local pkg
    for pkg in "${gaming_pkgs[@]}"; do
        xbps-install -y "${pkg}" 2>/dev/null || ewarn "Package '${pkg}' not available, skipping"
    done

    einfo "Gaming packages installed"
    einfo "Note: Run 'steam' to complete Steam setup on first launch"
}

# _install_printing — Install printing support (CUPS)
_install_printing() {
    einfo "Installing printing support..."
    try "Installing CUPS" xbps-install -y cups cups-filters
    _enable_service "cupsd"
    einfo "Printing support installed"
}

# install_niri_ecosystem — niri as a standalone session.
#
# Deliberately a thin base layer: niri plus the pieces a scrollable-tiling
# session cannot work without (Xwayland bridge, launcher, bar, notifications,
# lock/idle, screenshots, clipboard, backlight). Everything here comes from
# official Void repos — note `Waybar` with a capital W. Theming and dotfiles
# are left to the user's own config repo rather than duplicated here.
install_niri_ecosystem() {
    if [[ "${ENABLE_NIRI:-no}" != "yes" ]]; then
        return 0
    fi

    einfo "Installing niri ecosystem..."

    try "Installing niri" xbps-install -y niri

    # xwayland-satellite is what makes X11-only applications work under niri;
    # niri has no built-in Xwayland.
    local -a niri_pkgs=(
        xwayland-satellite
        fuzzel Waybar mako
        swaylock swayidle swaybg
        grim slurp wl-clipboard brightnessctl
        xdg-desktop-portal-gtk
    )

    local pkg
    for pkg in "${niri_pkgs[@]}"; do
        xbps-install -y "${pkg}" 2>/dev/null || ewarn "Package '${pkg}' not available, skipping"
    done

    _niri_write_default_config
    _niri_write_portal_config
    _niri_write_session_file

    einfo "niri ecosystem installed"
}

# install_mango_ecosystem — mango as a standalone wlroots session.
# Built-in Xwayland needs no xwayland-satellite. Keep the package's portal
# configuration: overriding it would disable ScreenCast through wlr.
install_mango_ecosystem() {
    if [[ "${ENABLE_MANGO:-no}" != "yes" ]]; then
        return 0
    fi

    einfo "Installing mango ecosystem..."
    try "Installing mango" xbps-install -y mangowc

    local -a mango_pkgs=(
        xorg-server-xwayland
        foot rofi Waybar mako
        swaylock swayidle swaybg
        grim slurp wl-clipboard brightnessctl
        xdg-desktop-portal-wlr xdg-desktop-portal-gtk
    )

    local pkg
    for pkg in "${mango_pkgs[@]}"; do
        xbps-install -y "${pkg}" 2>/dev/null || ewarn "Package '${pkg}' not available, skipping"
    done

    _mango_write_session_file
    einfo "mango ecosystem installed"
}

# Wayland sessions without systemd (void#34, confirmed on a real Void 30.10.2026).
# Nothing on Void starts a session D-Bus bus, so a compositor launched straight
# from its package's .desktop file runs without one: mango loses its portals,
# and `niri --session` deadlocks at login (dbus-update-activation-environment
# falls back to `dbus-launch --autolaunch`, which talks to niri's own lazily
# started Xwayland while niri waits for it). Each compositor therefore gets its
# own *-dbus.desktop under its own name, so a package update never overwrites
# it. The package's broken entry is hidden for good with noextract — a plain
# `rm` comes back with the next update of the package.
#
# SESSION_ROOT is the filesystem root these helpers write under; empty in the
# installer (chroot), a scratch directory in tests.
_SESSIONS_NOEXTRACT_CONF="/etc/xbps.d/90-sesje-bez-dbus.conf"

# _write_dbus_session_file <file> <name> <command> <DesktopNames>
_write_dbus_session_file() {
    local file="$1" name="$2" command="$3" desktop_names="$4"
    local dir="${SESSION_ROOT:-}/usr/share/wayland-sessions"

    mkdir -p "${dir}"
    cat > "${dir}/${file}" << EOF
[Desktop Entry]
Name=${name}
Comment=${desktop_names%%;*} z sesyjną magistralą D-Bus (Void, bez systemd)
Exec=${command}
Type=Application
DesktopNames=${desktop_names}
EOF
    einfo "  ${name} session written (/usr/share/wayland-sessions/${file})"
}

# _hide_package_session <file> — drop a package's session entry that does not
# work without a session bus, and keep it dropped across package updates.
_hide_package_session() {
    local session="/usr/share/wayland-sessions/$1"
    local conf="${SESSION_ROOT:-}${_SESSIONS_NOEXTRACT_CONF}"

    mkdir -p "${conf%/*}"
    if [[ ! -f "${conf}" ]]; then
        printf '%s\n' "# Sesje bez dbus-run-session nie działają na Voidzie — w SDDM zostają *-dbus.desktop (void#34)" > "${conf}"
    fi
    grep -qxF "noextract=${session}" "${conf}" || printf 'noextract=%s\n' "${session}" >> "${conf}"
    rm -f "${SESSION_ROOT:-}${session}"
}

_mango_write_session_file() {
    _write_dbus_session_file mango-dbus.desktop "Mango (D-Bus)" "dbus-run-session mango" "mango;wlroots"
    _hide_package_session mango.desktop
}

_niri_write_session_file() {
    _write_dbus_session_file niri-dbus.desktop "Niri (D-Bus)" "dbus-run-session niri --session" "niri"
    _hide_package_session niri.desktop
}

# Hyprland's own entry (Exec=/usr/bin/start-hyprland) stays visible next to
# this one: whether it works without a session bus has not been checked on a
# real Void yet (dotfiles#348), so nothing is hidden on a guess. Hyprland comes
# from a third-party repo that may be down; without its launcher the entry would
# only log the user straight back out, so it is not written.
_hyprland_write_session_file() {
    if [[ ! -x "${SESSION_ROOT:-}/usr/bin/start-hyprland" ]]; then
        ewarn "  start-hyprland not installed — Hyprland (D-Bus) session not written"
        return 0
    fi
    _write_dbus_session_file hyprland-dbus.desktop "Hyprland (D-Bus)" "dbus-run-session start-hyprland" "Hyprland"
}

# _xkb_layout — The name the compositors know for the keymap of the console
# kbd and xkb call the same keyboard differently, and with a name xkb does not know the
# session falls back to another layout.
_xkb_layout() {
    case "${KEYMAP:-us}" in
        br|br-*)  echo "br" ;;
        uk)       echo "gb" ;;
        jp106)    echo "jp" ;;
        *-latin1*|*-nodeadkeys) echo "${KEYMAP%%-*}" ;;     # de-latin1, fr-latin1...
        *)        echo "${KEYMAP:-us}" ;;
    esac
}

# _user_config_dir <home> <relative path> — mkdir -p under the user's home where
# every level belongs to the user. A plain `mkdir -p` as root followed by
# `chown -R` on the leaf left ~/.config itself owned by root: Firefox then
# refused its profile and nothing could write to ~/.config (void#34,
# 30.10.2026). A level that already exists is handed over only when root owns
# it (left by an older installer run before --resume); anything the user owns
# is not touched.
_user_config_dir() {
    local path="$1" part
    local -a parts
    [[ -n "${path}" && -d "${path}" ]] || return 0
    IFS='/' read -ra parts <<< "$2"
    for part in "${parts[@]}"; do
        [[ -n "${part}" ]] || continue
        path="${path}/${part}"
        if [[ ! -d "${path}" ]]; then
            mkdir "${path}" && chown "${USERNAME}:${USERNAME}" "${path}"
        elif [[ "$(stat -c %u "${path}" 2>/dev/null)" == "0" ]]; then
            chown "${USERNAME}:${USERNAME}" "${path}"
        fi
    done
}

# _elogind_through_dbus — One way of starting elogind next to SDDM: D-Bus
#
# /etc/sv/sddm/run of the package starts elogind through D-Bus, always before the runit
# service of elogind gets to it. With both, two things went wrong: the wrapper of the
# service could mount an EMPTY tmpfs over /run/user of somebody already logged in (no
# desktop comes up), and runsv started a second copy every second, "elogind is already
# running" each time (void#52; void-oneau 30.11. and 28.12.2026, dotfiles
# docs/void-elogind-run-user.md). So the service stays off, and what its wrapper
# (/usr/libexec/elogind/elogind.wrapper) mounts is mounted in /etc/rc.local, which runit
# runs in stage 2 before the services. Not in fstab (a failed mount there ends in an
# emergency shell) and not in /etc/sv/sddm/run (owned by the package).
# GDM and greetd do not start elogind in their run files: there the service stays on.
# SERVICE_ROOT as in _enable_service.
_elogind_through_dbus() {
    local root="${SERVICE_ROOT:-}" line
    local rc="${root}/etc/rc.local"
    local tmpfs='-t tmpfs -o nosuid,nodev,noexec,mode=0755 none'
    local -a lines=(
        "mountpoint -q /run/user || mount ${tmpfs} /run/user"
        "mkdir -p /run/systemd"
        "mountpoint -q /run/systemd || mount ${tmpfs} /run/systemd"
        "mkdir -p /sys/fs/cgroup/elogind"
        "mountpoint -q /sys/fs/cgroup/elogind || mount -t cgroup -o none,name=elogind cgroup /sys/fs/cgroup/elogind"
    )

    # Enabled by an earlier version of the installer, or by somebody's hook
    rm -f "${root}/var/service/elogind" "${root}/etc/runit/runsvdir/default/elogind" 2>/dev/null || true

    if [[ ! -f "${rc}" ]]; then
        mkdir -p "${rc%/*}"
        printf '#!/bin/sh\n' > "${rc}"
    fi
    if ! grep -qF 'elogind (void-installer)' "${rc}"; then
        printf '\n# Montowania dla elogind (void-installer): przy SDDM startuje go D-Bus, bez usługi runit\n' >> "${rc}"
    fi
    for line in "${lines[@]}"; do
        if ! grep -qxF "${line}" "${rc}"; then printf '%s\n' "${line}" >> "${rc}"; fi
    done
    # runit's stage 2 runs it only when executable: [ -x /etc/rc.local ]
    chmod 755 "${rc}"
    einfo "  elogind: started through D-Bus by SDDM, its mounts are in /etc/rc.local"
}

# _niri_write_portal_config — niri is smithay-based, not wlroots, and the
# default portal chain silently drops FileChooser: "Open file/folder" dialogs
# in GTK/Electron apps then never appear at all (no error, no window). Pin the
# implementations that do work. Same override as the dotfiles repo ships.
_niri_write_portal_config() {
    mkdir -p /etc/xdg-desktop-portal
    cat > /etc/xdg-desktop-portal/niri-portals.conf << 'EOF'
[preferred]
default=gnome;gtk
org.freedesktop.impl.portal.FileChooser=gtk
org.freedesktop.impl.portal.Access=gtk
org.freedesktop.impl.portal.Notification=gtk
org.freedesktop.impl.portal.Secret=gnome-keyring
EOF
    einfo "  niri portal overrides written (/etc/xdg-desktop-portal/niri-portals.conf)"
}

# _niri_write_default_config — Minimal working config in /etc/skel.
# Only what a first login needs: a terminal, a launcher, Xwayland, and a
# HiDPI-friendly scale on Apple Retina panels.
_niri_write_default_config() {
    local skel="/etc/skel/.config/niri"
    mkdir -p "${skel}"

    # Retina MacBook panels are unusable at scale 1; 1.5 is the sane default
    # (2.0 leaves too little logical space on a 12" 2304x1440 screen).
    local scale="1.0"
    if [[ "${APPLE_DETECTED:-0}" == "1" ]]; then
        scale="1.5"
    fi

    local kb_layout; kb_layout=$(_xkb_layout)

    cat > "${skel}/config.kdl" << EOF
// niri config — generated by ${INSTALLER_NAME:-void-installer}
// Reference: https://yalter.github.io/niri/

input {
    keyboard {
        xkb {
            layout "${kb_layout}"
        }
    }
    touchpad {
        tap
        natural-scroll
    }
}

output "eDP-1" {
    scale ${scale}
}

spawn-at-startup "xwayland-satellite"
spawn-at-startup "waybar"
spawn-at-startup "mako"

environment {
    DISPLAY ":0"
    QT_QPA_PLATFORM "wayland"
    MOZ_ENABLE_WAYLAND "1"
}

binds {
    Mod+Return { spawn "kitty"; }
    Mod+D { spawn "fuzzel"; }
    Mod+Q { close-window; }
    Mod+Left { focus-column-left; }
    Mod+Right { focus-column-right; }
    Mod+Down { focus-window-down; }
    Mod+Up { focus-window-up; }
    Mod+Shift+Left { move-column-left; }
    Mod+Shift+Right { move-column-right; }
    Mod+F { maximize-column; }
    Mod+Shift+F { fullscreen-window; }
    Mod+Shift+E { quit; }
    Mod+Shift+S { screenshot; }
    Mod+L { spawn "swaylock"; }

    XF86MonBrightnessUp { spawn "brightnessctl" "set" "5%+"; }
    XF86MonBrightnessDown { spawn "brightnessctl" "set" "5%-"; }
}
EOF

    # Copy into an already-created user account as well
    if [[ -n "${USERNAME:-}" ]]; then
        local user_home
        user_home=$(getent passwd "${USERNAME}" 2>/dev/null | cut -d: -f6) || true
        if [[ -n "${user_home}" && -d "${user_home}" ]]; then
            _user_config_dir "${user_home}" ".config/niri"
            cp "${skel}/config.kdl" "${user_home}/.config/niri/" 2>/dev/null || true
            chown -R "${USERNAME}:${USERNAME}" "${user_home}/.config/niri" 2>/dev/null || true
        fi
    fi

    einfo "  niri config written to /etc/skel/.config/niri/config.kdl (scale ${scale})"
}

# _greetd_session_command — Map a session name to the command that starts it.
# gnome-session needs its wrapper. niri and mango need a session bus that
# nothing else starts on Void, the same commands as their *-dbus.desktop
# files: Void's niri package has no niri-session at all (void#34).
_greetd_session_command() {
    case "${1:-}" in
        gnome-wayland|gnome) echo "gnome-session" ;;
        niri)                echo "dbus-run-session niri --session" ;;
        mango)               echo "dbus-run-session mango" ;;
        hyprland|Hyprland)   echo "dbus-run-session start-hyprland" ;;
        sway)                echo "sway" ;;
        plasma|kde)          echo "startplasma-wayland" ;;
        *)                   echo "${1:-gnome-session}" ;;
    esac
}

# _configure_greetd — Point greetd at tuigreet and the chosen Wayland session.
# Args: default session command (e.g. "gnome-wayland", "niri", "sway")
#
# greetd is the Wayland-only alternative to GDM/SDDM: it has no X dependency
# at all, runs the greeter on a plain TTY, and execs the session directly.
# tuigreet is the text UI on top of it (both are in the official Void repo).
_configure_greetd() {
    local session="${1:-gnome-wayland}"

    local session_cmd
    session_cmd=$(_greetd_session_command "${session}")

    mkdir -p /etc/greetd

    # --remember keeps the last user; --time shows a clock. The session list
    # is read from /usr/share/wayland-sessions, so anything else the user
    # installs later (niri, sway) shows up without touching this file.
    # greetd runs the command through sh, so a multi-word session command
    # ("dbus-run-session mango") must stay one --cmd argument: keep the quotes.
    cat > /etc/greetd/config.toml << GREETDCONF
# greetd — written by ${INSTALLER_NAME:-void-installer}
# Wayland-only session management: no X server anywhere in the chain.

[terminal]
vt = 7

[default_session]
command = "tuigreet --time --remember --sessions /usr/share/wayland-sessions --cmd '${session_cmd}'"
user = "_greeter"
GREETDCONF

    chmod 644 /etc/greetd/config.toml

    einfo "  greetd configured (tuigreet, default session: ${session_cmd})"
}

# verify_wayland_only — Report whether xorg-server actually stayed off the
# system. A package chosen on the extras screen can still pull it in, and a
# silent "Wayland-only" that shipped Xorg anyway would be a lie.
verify_wayland_only() {
    [[ "${WAYLAND_ONLY:-no}" == "yes" ]] || return 0

    if xbps-query xorg-server &>/dev/null; then
        ewarn "Wayland-only was requested, but xorg-server IS installed."
        ewarn "Something pulled it in as a dependency. Find out what with:"
        ewarn "  xbps-query -X xorg-server"
        _wayland_only_note "installed"
    else
        einfo "Wayland-only verified: xorg-server is not installed"
        _wayland_only_note "clean"
    fi
}

# _wayland_only_note — Post-install notes for the Wayland-only setup.
_wayland_only_note() {
    local state="$1"
    local note="/root/POST-INSTALL-WAYLAND.txt"

    {
        echo "Wayland-only installation"
        echo "========================="
        echo ""
        if [[ "${state}" == "clean" ]]; then
            echo "xorg-server is NOT installed. X11 applications still run,"
            echo "through Xwayland (xorg-server-xwayland)."
        else
            echo "NOTE: xorg-server ended up installed after all — some package"
            echo "pulled it in. Check with:  xbps-query -X xorg-server"
        fi
        echo ""
        if [[ "${DESKTOP_TYPE:-kde}" == "gnome" ]]; then
            cat << 'EOF'
Login manager: greetd + tuigreet (GDM is not used).
GDM in Void depends on the full xorg-server, which is why it was replaced.

  Config:   /etc/greetd/config.toml
  Service:  ln -sf /etc/sv/greetd /var/service/greetd

To go back to GDM later:
  xbps-install -y gdm            # this also installs xorg-server
  rm /var/service/greetd
  ln -sf /etc/sv/gdm /var/service/gdm
EOF
        else
            cat << 'EOF'
Login manager: SDDM with a Wayland greeter (kwin_wayland as compositor).

  Config:   /etc/sddm.conf.d/10-wayland.conf

If the greeter fails to start, delete that file and reboot — SDDM falls
back to X11, but you then need the full xorg-server:
  xbps-install -y xorg-minimal
EOF
        fi
    } > "${note}"

    einfo "  Notes written to ${note}"
}

# configure_flatpak — Add the Flathub remote and wire up the desktop bits.
#
# Installing the `flatpak` package alone leaves a system where `flatpak
# install` fails with "no remote refs found": there is no configured
# repository, and nothing in the installer used to add one. Two more pieces
# are needed for installed apps to behave like native ones:
#   - a portal implementation, or file dialogs and screen sharing inside the
#     sandbox silently do nothing
#   - /var/lib/flatpak/exports/share on XDG_DATA_DIRS, or the apps install
#     fine and then never appear in the menu
configure_flatpak() {
    # Only when the user actually asked for flatpak on the extras screen
    [[ "${EXTRA_PACKAGES:-}" == *flatpak* ]] || return 0

    einfo "Configuring Flatpak..."

    if ! command -v flatpak >/dev/null 2>&1; then
        ewarn "flatpak is not installed — skipping Flathub setup"
        return 0
    fi

    # A portal is what lets sandboxed apps open files and share the screen.
    # GNOME has its own; everything else gets the GTK one.
    local portal="xdg-desktop-portal-gtk"
    [[ "${DESKTOP_TYPE:-kde}" == "gnome" ]] && portal="xdg-desktop-portal-gnome"
    [[ "${DESKTOP_TYPE:-kde}" == "kde" ]] && portal="xdg-desktop-portal-kde"

    xbps-install -y xdg-desktop-portal "${portal}" 2>/dev/null \
        || ewarn "Could not install ${portal} — file dialogs in flatpaks may not work"

    # remote-add fetches the .flatpakrepo (which carries the GPG key), so it
    # needs network. Failure here is not fatal: the user can rerun the same
    # command later, and it is written into the notes below.
    if flatpak remote-add --if-not-exists flathub \
        https://dl.flathub.org/repo/flathub.flatpakrepo 2>/dev/null; then
        einfo "  Flathub remote added"
    else
        ewarn "Could not add the Flathub remote (no network?) — see /root/POST-INSTALL-FLATPAK.txt"
    fi

    _flatpak_write_profile
    _flatpak_write_note

    einfo "Flatpak configured"
}

# _flatpak_write_profile — Put flatpak exports on XDG_DATA_DIRS.
# Without this, installed flatpaks never show up in the application menu:
# their .desktop files live under /var/lib/flatpak/exports/share, which the
# default XDG_DATA_DIRS does not include.
_flatpak_write_profile() {
    mkdir -p /etc/profile.d
    cat > /etc/profile.d/flatpak.sh << 'EOF'
# Flatpak exports on XDG_DATA_DIRS — written by the Void installer.
# Without this, installed flatpaks do not appear in the application menu.
case ":${XDG_DATA_DIRS:-/usr/local/share:/usr/share}:" in
    *":/var/lib/flatpak/exports/share:"*) ;;
    *) export XDG_DATA_DIRS="${XDG_DATA_DIRS:-/usr/local/share:/usr/share}:/var/lib/flatpak/exports/share:$HOME/.local/share/flatpak/exports/share" ;;
esac
EOF
    chmod 644 /etc/profile.d/flatpak.sh
    einfo "  XDG_DATA_DIRS extended for flatpak exports"
}

# _flatpak_write_note — What to do if the remote could not be added.
_flatpak_write_note() {
    cat > /root/POST-INSTALL-FLATPAK.txt << 'EOF'
Flatpak
=======

Flathub remote (rerun if it could not be added during install — it needs
network):

  flatpak remote-add --if-not-exists flathub \
      https://dl.flathub.org/repo/flathub.flatpakrepo

Then:

  flatpak search <name>
  flatpak install flathub <app-id>
  flatpak update

Notes
-----
- Applications appear in the menu because /etc/profile.d/flatpak.sh puts
  /var/lib/flatpak/exports/share on XDG_DATA_DIRS. Log out and back in after
  the first install if an entry is missing.
- A portal (xdg-desktop-portal + the one matching your desktop) is installed:
  without it, file dialogs and screen sharing inside a sandboxed app fail
  silently.
- Per-user installs: flatpak install --user flathub <app-id>
EOF
    einfo "  Notes written to /root/POST-INSTALL-FLATPAK.txt"
}
