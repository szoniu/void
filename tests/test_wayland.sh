#!/usr/bin/env bash
# tests/test_wayland.sh — Wayland-only mode.
#
# The claim "no X server" is only true if the right packages are swapped AND
# the display manager is handled: GDM depends on the full xorg-server, so a
# Wayland-only GNOME that kept GDM would silently ship Xorg anyway. These
# assertions pin down that logic.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
TEST_LOG_DIR="$(mktemp -d)"; trap 'rm -rf "${TEST_LOG_DIR}"' EXIT
export LOG_FILE="${TEST_LOG_DIR}/test.log"
export DRY_RUN=1
export NON_INTERACTIVE=1
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
source "${LIB_DIR}/config.sh"
source "${DATA_DIR}/gpu_database.sh"
source "${LIB_DIR}/hardware.sh"
source "${LIB_DIR}/desktop.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"; (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"; (( FAIL++ )) || true
    fi
}

assert_true() {
    local desc="$1"; shift
    if "$@"; then echo "  PASS: ${desc}"; (( PASS++ )) || true
    else echo "  FAIL: ${desc}"; (( FAIL++ )) || true; fi
}

assert_false() {
    local desc="$1"; shift
    if "$@"; then echo "  FAIL: ${desc}"; (( FAIL++ )) || true
    else echo "  PASS: ${desc}"; (( PASS++ )) || true; fi
}

echo "=== greetd session mapping ==="

assert_eq "gnome-wayland -> gnome-session"  "gnome-session"       "$(_greetd_session_command gnome-wayland)"
assert_eq "gnome -> gnome-session"          "gnome-session"       "$(_greetd_session_command gnome)"
# Void's niri package has no niri-session (void#34): niri gets the same
# command as its niri-dbus.desktop.
assert_eq "niri -> dbus-run-session niri --session" "dbus-run-session niri --session" "$(_greetd_session_command niri)"
assert_eq "mango -> dbus-run-session mango" "dbus-run-session mango" "$(_greetd_session_command mango)"
assert_eq "hyprland -> dbus-run-session start-hyprland" "dbus-run-session start-hyprland" "$(_greetd_session_command hyprland)"
assert_eq "Hyprland -> dbus-run-session start-hyprland" "dbus-run-session start-hyprland" "$(_greetd_session_command Hyprland)"
assert_eq "sway -> sway"                    "sway"                "$(_greetd_session_command sway)"
assert_eq "plasma -> startplasma-wayland"   "startplasma-wayland" "$(_greetd_session_command plasma)"
assert_eq "unknown falls through verbatim"  "labwc"               "$(_greetd_session_command labwc)"
assert_eq "empty falls back to gnome"       "gnome-session"       "$(_greetd_session_command '')"

echo ""
echo "=== KDE: Xwayland instead of the full X server ==="

kde_fn=$(declare -f _install_kde_plasma)
assert_true  "Wayland-only branch installs xorg-server-xwayland" \
    grep -q "x_pkgs=(xorg-server-xwayland)" <<< "${kde_fn}"
assert_true  "default branch still installs xorg-minimal" \
    grep -q "x_pkgs=(xorg-minimal)" <<< "${kde_fn}"
assert_true  "SDDM greeter is switched to Wayland" \
    grep -q "DisplayServer=wayland" <<< "${kde_fn}"
assert_true  "compositor for the greeter is kwin_wayland" \
    grep -q "CompositorCommand=kwin_wayland" <<< "${kde_fn}"

echo ""
echo "=== GNOME: GDM cannot stay (it depends on xorg-server) ==="

gnome_fn=$(declare -f _install_gnome_desktop)
assert_true  "Wayland-only branch installs greetd" \
    grep -q "greetd" <<< "${gnome_fn}"
assert_true  "Wayland-only branch installs tuigreet" \
    grep -q "tuigreet" <<< "${gnome_fn}"
assert_true  "Wayland-only branch pulls Xwayland for X11 apps" \
    grep -q "xorg-server-xwayland" <<< "${gnome_fn}"

# The gdm service must be enabled only on the non-Wayland-only path.
assert_true "greetd service enabled under Wayland-only" \
    grep -q '_enable_service "greetd"' <<< "${gnome_fn}"
assert_true "gdm service still enabled otherwise" \
    grep -q '_enable_service "gdm"' <<< "${gnome_fn}"

echo ""
echo "=== greetd config ==="

greetd_fn=$(declare -f _configure_greetd)
assert_true "config lists Wayland sessions" \
    grep -q "/usr/share/wayland-sessions" <<< "${greetd_fn}"
assert_true "multi-word session command stays one --cmd argument" \
    grep -qF -- "--cmd '\${session_cmd}'" <<< "${greetd_fn}"
assert_true "greeter runs as the unprivileged _greeter user" \
    grep -q 'user = "_greeter"' <<< "${greetd_fn}"

echo ""
echo "=== Verification is real, not assumed ==="

verify_fn=$(declare -f verify_wayland_only)
assert_true "checks whether xorg-server is actually installed" \
    grep -q "xbps-query xorg-server" <<< "${verify_fn}"
assert_true "tells the user how to find the culprit" \
    grep -q "xbps-query -X xorg-server" <<< "${verify_fn}"

# No-op when the mode is off — must not warn on a normal install.
WAYLAND_ONLY="no"
out=$(verify_wayland_only 2>&1) || true
assert_eq "silent when Wayland-only is off" "" "${out}"

echo ""
echo "=== Validation and plumbing ==="

_valid_base() {
    TARGET_DISK="/dev/sda"; PARTITION_SCHEME="auto"; FILESYSTEM="ext4"
    SWAP_TYPE="zram"; HOSTNAME="void"; TIMEZONE="Europe/Warsaw"
    LOCALE="en_US.UTF-8"; KEYMAP="us"; KERNEL_TYPE="mainline"
    GPU_VENDOR="intel"; DESKTOP_TYPE="kde"; USERNAME="user"
    ROOT_PASSWORD_HASH='$6$x$y'; USER_PASSWORD_HASH='$6$x$y'
    ESP_PARTITION="/dev/sda1"; ROOT_PARTITION="/dev/sda2"
    LUKS_ENABLED="no"; WAYLAND_ONLY="no"
}

_valid_base
WAYLAND_ONLY="sometimes"
out=$(validate_config 2>&1) && rc=0 || rc=$?
assert_eq "bad WAYLAND_ONLY rejected" "1" "${rc}"

_valid_base
WAYLAND_ONLY="yes"
validate_config >/dev/null 2>&1 && rc=0 || rc=$?
assert_eq "WAYLAND_ONLY=yes is valid" "0" "${rc}"

found=0
for known in "${CONFIG_VARS[@]}"; do
    [[ "${known}" == "WAYLAND_ONLY" ]] && found=1 && break
done
assert_eq "WAYLAND_ONLY is in CONFIG_VARS" "1" "${found}"

echo "=== Sesje bez systemd: pliki *-dbus.desktop i noextract (void#34) ==="
# The writers run for real against a scratch root; assertions check the files
# they leave, not the text of the functions.
sroot=$(mktemp -d)
sdir="${sroot}/usr/share/wayland-sessions"
# The Hyprland entry is only written when its launcher is installed.
mkdir -p "${sroot}/usr/bin" && printf '#!/bin/sh\n' > "${sroot}/usr/bin/start-hyprland" && chmod 755 "${sroot}/usr/bin/start-hyprland"
nconf="${sroot}${_SESSIONS_NOEXTRACT_CONF}"
mkdir -p "${sdir}"
# What the packages ship: entries that do not work without a session bus.
printf '[Desktop Entry]\nExec=mango\n' > "${sdir}/mango.desktop"
printf '[Desktop Entry]\nExec=/usr/bin/niri --session\n' > "${sdir}/niri.desktop"
printf '[Desktop Entry]\nExec=/usr/bin/start-hyprland\n' > "${sdir}/hyprland.desktop"

SESSION_ROOT="${sroot}" _mango_write_session_file > /dev/null 2>&1
SESSION_ROOT="${sroot}" _niri_write_session_file > /dev/null 2>&1
SESSION_ROOT="${sroot}" _hyprland_write_session_file > /dev/null 2>&1

assert_true "mango-dbus.desktop uruchamia mango z D-Bus" \
    grep -qx 'Exec=dbus-run-session mango' "${sdir}/mango-dbus.desktop"
assert_true "mango-dbus.desktop: nazwa w SDDM" \
    grep -qx 'Name=Mango (D-Bus)' "${sdir}/mango-dbus.desktop"
assert_true "niri-dbus.desktop uruchamia niri --session z D-Bus" \
    grep -qx 'Exec=dbus-run-session niri --session' "${sdir}/niri-dbus.desktop"
assert_true "niri-dbus.desktop: DesktopNames=niri" \
    grep -qx 'DesktopNames=niri' "${sdir}/niri-dbus.desktop"
assert_true "hyprland-dbus.desktop uruchamia start-hyprland z D-Bus" \
    grep -qx 'Exec=dbus-run-session start-hyprland' "${sdir}/hyprland-dbus.desktop"
bare=$(mktemp -d)
SESSION_ROOT="${bare}" _hyprland_write_session_file > /dev/null 2>&1
assert_false "bez start-hyprland: brak hyprland-dbus.desktop" \
    test -e "${bare}/usr/share/wayland-sessions/hyprland-dbus.desktop"
rm -rf "${bare}"
assert_false "pakietowe mango.desktop usunięte" test -e "${sdir}/mango.desktop"
assert_false "pakietowe niri.desktop usunięte" test -e "${sdir}/niri.desktop"
assert_true "pakietowe hyprland.desktop zostaje (nie sprawdzone bez D-Bus)" \
    test -e "${sdir}/hyprland.desktop"
assert_true "noextract dla mango.desktop" \
    grep -qx 'noextract=/usr/share/wayland-sessions/mango.desktop' "${nconf}"
assert_true "noextract dla niri.desktop" \
    grep -qx 'noextract=/usr/share/wayland-sessions/niri.desktop' "${nconf}"
assert_false "bez noextract dla hyprland.desktop" \
    grep -q 'hyprland.desktop' "${nconf}"

# Twice in a row (resume, re-run): no duplicated noextract lines.
SESSION_ROOT="${sroot}" _mango_write_session_file > /dev/null 2>&1
SESSION_ROOT="${sroot}" _niri_write_session_file > /dev/null 2>&1
assert_eq "noextract bez duplikatów po drugim przebiegu" "2" \
    "$(grep -c '^noextract=' "${nconf}")"
rm -rf "${sroot}"

echo "=== KDE: pakiety właściwe, nie przejściowe ==="
kde_cmd=$(sed -n '/^_install_kde_plasma()/,/^}/p' "${LIB_DIR}/desktop.sh")
for pkg in kde-plasma kde-baseapps; do
    assert_true "KDE: ${pkg}" grep -qx " *${pkg} .*" <<< "${kde_cmd}"
done
assert_false "KDE: bez kde5" grep -q 'kde5' <<< "${kde_cmd}"

echo "=== Ekosystem mango ==="

_run_mango() (
    ENABLE_MANGO="$1"
    SESSION_ROOT="${2:-}"
    xbps-install() { printf 'xbps-install %s\n' "$*"; }
    install_mango_ecosystem
)
mroot=$(mktemp -d)
mango_out=$(_run_mango yes "${mroot}" 2>&1)
assert_true "instalacja mango zapisuje sesję SDDM" \
    test -f "${mroot}/usr/share/wayland-sessions/mango-dbus.desktop"
rm -rf "${mroot}"
assert_true "mango włączone: instalacja mangowc w dry-run" \
    grep -q 'Would execute: xbps-install -y mangowc' <<< "${mango_out}"
for pkg in xorg-server-xwayland foot rofi Waybar mako swaylock swayidle swaybg grim slurp wl-clipboard brightnessctl xdg-desktop-portal-wlr xdg-desktop-portal-gtk; do
    assert_true "mango włączone: pakiet ${pkg}" \
        grep -qx "xbps-install -y ${pkg}" <<< "${mango_out}"
done
assert_false "mango nie instaluje xwayland-satellite" \
    grep -q 'xwayland-satellite' <<< "${mango_out}"
assert_eq "mango wyłączone: brak instalacji" "" "$(_run_mango no 2>&1)"

echo "=== Ekosystem niri: sesja SDDM ==="
nroot=$(mktemp -d)
mkdir -p "${nroot}/usr/share/wayland-sessions"
printf '[Desktop Entry]\nExec=/usr/bin/niri --session\n' > "${nroot}/usr/share/wayland-sessions/niri.desktop"
(
    ENABLE_NIRI=yes
    SESSION_ROOT="${nroot}"
    xbps-install() { :; }
    _niri_write_default_config() { :; }
    _niri_write_portal_config() { :; }
    install_niri_ecosystem
) > /dev/null 2>&1
assert_true "instalacja niri zapisuje niri-dbus.desktop" \
    test -f "${nroot}/usr/share/wayland-sessions/niri-dbus.desktop"
assert_false "…a pakietowe niri.desktop, które zawiesza logowanie, znika" \
    test -e "${nroot}/usr/share/wayland-sessions/niri.desktop"
rm -rf "${nroot}"

echo "=== Ekosystem Hyprland: nazwa pakietu i sesja (void#32) ==="
hroot=$(mktemp -d)
mkdir -p "${hroot}/usr/bin" && printf '#!/bin/sh\n' > "${hroot}/usr/bin/start-hyprland" && chmod 755 "${hroot}/usr/bin/start-hyprland"
hypr_out=$(
    ENABLE_HYPRLAND=yes
    SESSION_ROOT="${hroot}"
    _setup_hyprland_repo() { echo "repo-blackhole"; }
    xbps-install() { printf 'xbps-install %s\n' "$*"; }
    export SKEL_DIR="${hroot}/skel"; unset USERNAME
    install_hyprland_ecosystem 2>&1
)
repo_line=$(grep -nx 'repo-blackhole' <<< "${hypr_out}" | head -1 | cut -d: -f1)
pkg_line=$(grep -n '^xbps-install ' <<< "${hypr_out}" | head -1 | cut -d: -f1)
assert_true "repo blackhole przed pierwszym pakietem" test "${repo_line:-999}" -lt "${pkg_line:-0}"
for pkg in hyprland hyprpaper hypridle hyprlock hyprland-guiutils xdg-desktop-portal-hyprland; do
    assert_true "Hyprland: pakiet ${pkg}" grep -qx "xbps-install -y ${pkg}" <<< "${hypr_out}"
done
assert_false "Hyprland: bez nazwy 'Hyprland' (w repo to tylko cmd:Hyprland)" \
    grep -qx 'xbps-install -y Hyprland' <<< "${hypr_out}"
assert_true "Hyprland: terminal pod SUPER+Return" grep -qx 'xbps-install -y foot' <<< "${hypr_out}"
assert_true "instalacja Hyprlanda zapisuje hyprland-dbus.desktop" \
    test -f "${hroot}/usr/share/wayland-sessions/hyprland-dbus.desktop"
assert_eq "…i konfigurację dla nowych kont" "hypr/hyprland.lua waybar/config.jsonc" "$(cd "${hroot}/skel/.config" && find . -type f | sed 's|^\./||' | sort | paste -sd' ' -)"
rm -rf "${hroot}"

echo "=== Hyprland: nasza konfiguracja ==="
# _hypr_home <plik zastany w domu, treść>... — prawdziwa funkcja; pliki w domu konta po niej
_hypr_home() {
    (
        W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT; mkdir "${W}/home"; export SKEL_DIR="${W}/skel" USERNAME=jan
        if [[ -n "${_hypr_empty:-}" ]]; then mkdir -p "${W}/home/.config/hypr"; : > "${W}/home/.config/hypr/hyprland.lua"; fi
        while [[ $# -gt 0 ]]; do mkdir -p "$(dirname "${W}/home/$1")"; echo "$2" > "${W}/home/$1"; shift 2; done
        chown() { echo "$*" >> "${W}/chown"; }; getent() { echo "jan:x:1000:1000::${W}/home:/bin/bash"; }
        _hyprland_write_default_config >/dev/null 2>&1; cd "${W}/home"
        if [[ -n "${SHOW:-}" ]]; then cat "${SHOW}"; return; fi
        find . -type f | sort | while read -r f; do if cmp -s "${f}" "${W}/skel/${f}"; then echo "${f#./.config/}"; else echo "${f#./.config/}=$(<"${f}")"; fi; done | paste -sd' ' -
    )
}
assert_eq "konto, które już jest, dostaje oba pliki" "hypr/hyprland.lua waybar/config.jsonc" "$(_hypr_home)"
assert_eq "własna konfiguracja z zachowanego @home zostaje" "hypr/hyprland.lua=moja waybar/config.jsonc=moj" \
    "$(_hypr_home .config/hypr/hyprland.lua moja .config/waybar/config.jsonc moj)"
# Prąd odcięty w poprzednim podejściu: pusty plik to nie jest własna konfiguracja
assert_eq "pusty plik po przerwanej instalacji jest pisany od nowa" "hypr/hyprland.lua waybar/config.jsonc" \
    "$(_hypr_empty=1 _hypr_home)"
assert_eq "przerwane między zapisem a zmianą właściciela: pod właściwą nazwą nie ma nic cudzego" "" "$(
    W=$(mktemp -d); mkdir "${W}/home"; export SKEL_DIR="${W}/skel" USERNAME=jan; getent() { echo "jan:x:1000:1000::${W}/home:/bin/bash"; }
    chown() { [[ "$*" != *hyprland.lua* ]] || exit 0; }; ( _hyprland_write_default_config >/dev/null 2>&1 ) || true
    find "${W}/home" -name hyprland.lua; rm -rf "${W}")"
assert_eq "prawa pliku: do odczytu dla programów, nie 0600 po mktemp" "-rw-r--r--" "$(W=$(mktemp -d); mkdir "${W}/home"; export SKEL_DIR="${W}/skel" USERNAME=jan; getent() { echo "jan:x:1000:1000::${W}/home:/bin/bash"; }
    chown() { :; }; _hyprland_write_default_config >/dev/null 2>&1; command ls -l "${W}/home/.config/hypr/hyprland.lua" | cut -c1-10; rm -rf "${W}")"
assert_eq "…także w starym pliku: nasz .lua by go przesłonił" "hypr/hyprland.conf=stara waybar/config.jsonc" "$(_hypr_home .config/hypr/hyprland.conf stara)"
assert_eq "…i słychać, że nowy Hyprland go nie przeczyta; bez niego cisza" "1 0" "$(
    W=$(mktemp -d); mkdir -p "${W}/home/.config/hypr"; echo stara > "${W}/home/.config/hypr/hyprland.conf"; export SKEL_DIR="${W}/skel" USERNAME=jan
    getent() { echo "jan:x:1000:1000::${W}/home:/bin/bash"; }; chown() { :; }; _n() { _hyprland_write_default_config 2>&1 | grep -c 'hyprland.conf.*0.57' || true; }
    a=$(_n); rm "${W}/home/.config/hypr/hyprland.conf"; echo "${a} $(_n)"; rm -rf "${W}")"
# ~/.config/hypr bywa dowiązaniem do repozytorium z ustawieniami: root pisałby tam
_hypr_link() {
    ( W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT; mkdir -p "${W}/home" "${W}/repo"; export SKEL_DIR="${W}/skel" USERNAME=jan
      chown() { :; }; getent() { echo "jan:x:1000:1000::${W}/home:/bin/bash"; }
      mkdir -p "$(dirname "${W}/home/$1")"; case "$1" in *.*/*.*) ln -s "${W}/repo/nie-ma" "${W}/home/$1" ;; *) ln -s "${W}/repo" "${W}/home/$1" ;; esac
      _hyprland_write_default_config >/dev/null 2>&1; find "${W}/repo" "${W}/home/.config/hypr" -type f 2>/dev/null | grep -cv waybar || true )
}
for _d in .config .config/hypr .config/waybar .config/hypr/hyprland.conf .config/hypr/hyprland.lua; do assert_eq "dowiązanie ${_d}: nic przez nie ani obok" "$([[ "${_d}" == *waybar ]] && echo 1 || echo 0)" "$(_hypr_link "${_d}")"; done
assert_eq "wszystko, co powstało, jest tego konta" ".config .config/hypr .config/hypr/hyprland.lua .config/waybar .config/waybar/config.jsonc" "$(
    W=$(mktemp -d); mkdir "${W}/home"; export SKEL_DIR="${W}/skel" USERNAME=jan; getent() { echo "jan:x:1000:1000::${W}/home:/bin/bash"; }
    chown() { [[ "$*" != *jan:jan* ]] || { f="${*: -1}"; f="${f#"${W}/home/"}"; [[ "$1" != -h ]] || f="${f%.*}"; echo "${f}" >> "${W}/chown"; }; }; _hyprland_write_default_config >/dev/null 2>&1; sort "${W}/chown" | paste -sd' ' -; rm -rf "${W}")"
assert_eq "Retina: skala w cudzysłowie, inaczej w Lua to nil" "1" "$(APPLE_DETECTED=1 SHOW=.config/hypr/hyprland.lua _hypr_home | grep -c 'scale = "auto" })' || true)"
assert_eq "…i pasek pod drugą nazwą" "hypr/hyprland.lua waybar/config=moj" "$(_hypr_home .config/waybar/config moj)"
_lua=$(KEYMAP=uk SHOW=.config/hypr/hyprland.lua _hypr_home)
assert_eq "klawiatura w nazwie, którą zna xkb" "1" "$(grep -c '^ *kb_layout = "gb",$' <<< "${_lua}" || true)"
for _k in 'exec_cmd("waybar") end' 'exec_cmd("mako") end' '" + SPACE", hl.dsp.exec_cmd("wofi --show drun")' '" + Return", hl.dsp.exec_cmd("foot")' 'pipewire & sleep 1; wireplumber &' 'grim -g \"$(slurp)\" - | wl-copy'; do
    assert_eq "jest: ${_k}" "1" "$(grep -cF "${_k}" <<< "${_lua}" || true)"
done
assert_eq "bez Hyprlanda końcowe okno nie mówi, że wszystko się udało" "Hyprland" "$(
    ENABLE_HYPRLAND=yes SKIPPED_LOG=$(mktemp) SESSION_ROOT=/nonexistent; _setup_hyprland_repo() { :; }; xbps-install() { return 1; }
    install_hyprland_ecosystem >/dev/null 2>&1; cut -f2 "${SKIPPED_LOG}" | grep -o '^Hyprland'; rm -f "${SKIPPED_LOG}")"

echo "=== Repozytorium Hyprlanda: klucz z instalatora, bez pytania (void#32) ==="
# Prawdziwa funkcja na podmienionym katalogu. xbps-install odpowiada jak prawdziwy: gdy
# nie zna klucza, pyta, a bez odpowiedzi kończy się błędem
_repo_hyprlanda() {
    (
        R=$(mktemp -d); trap 'rm -rf "${R}"' EXIT; mkdir -p "${R}/xbps.d"; KEY="$1"
        eval "$(declare -f _setup_hyprland_repo | sed "s|/var/db/xbps/keys|${R}/keys|g; s|/etc/xbps.d|${R}/xbps.d|g")"
        DRY_RUN=0; curl() { [[ "${CURL:-ok}" == ok ]]; }; xbps-uhelper() { echo x86_64; }
        xbps-install() {
            echo "$*" >> "${R}/slad"
            if [[ "$*" != *"-R "* || -s "${R}/keys/${KEY}.plist" ]]; then return 0; fi
            read -r a && echo "odpowiedź:${a}" >> "${R}/slad"; return 1
        }
        if [[ -n "${OLD-1}" ]]; then echo "repository=stary" > "${R}/xbps.d/20-blackhole.conf"; fi     # po wcześniejszej próbie
        [[ -z "${NO_DATA:-}" ]] || DATA_DIR=/nonexistent
        # „y” na wejściu: nikt nie może go wziąć za zgodę na obcy klucz
        rc=0; _setup_hyprland_repo >/dev/null 2>&1 <<< "y" || rc=$?
        cd "${R}"; echo "${rc} $(cat xbps.d/*.conf 2>/dev/null || echo bez-wpisu) $(paste -sd, slad 2>/dev/null)"
    )
}
_url="https://mirror.black-hole.dev/x86_64"
assert_eq "klucz ten co w instalatorze: wpis i synchronizacja" "0 repository=${_url} -S -i -R ${_url},-Sy" "$(_repo_hyprlanda "${_HYPRLAND_REPO_KEY}")"
assert_eq "nowe repozytorium podpisane innym kluczem: bez wpisu i bez zgody" "1 bez-wpisu -S -i -R ${_url}" "$(OLD="" _repo_hyprlanda "00:11:22:33")"
# Wpis powstaje dopiero po udanej próbie, więc był dobry: chwilowa awaria nie może zostawić
# zainstalowanych pakietów bez ich repozytorium
assert_eq "wpis z udanego podejścia przeżywa nieudaną próbę" "1 repository=stary -S -i -R ${_url}" "$(_repo_hyprlanda "00:11:22:33")"
assert_eq "brak pliku z kluczem nie kończy instalacji" "1 bez-wpisu " "$(OLD="" NO_DATA=1 _repo_hyprlanda "${_HYPRLAND_REPO_KEY}")"
assert_eq "repozytorium nie odpowiada: nic nie dochodzi, stary wpis bez zmian" "1 repository=stary " "$(CURL=nie _repo_hyprlanda "${_HYPRLAND_REPO_KEY}")"
# xbps szuka klucza po nazwie pliku, a nazwa to MD5 klucza w zapisie ssh
_plist_key() { sed -n 's|.*<data>\(.*\)</data>.*|\1|p' "${SCRIPT_DIR}/data/hyprland-repo-key.plist" | base64 -d; }
assert_eq "w pliku jest klucz publiczny, nic więcej" "1 0" "$(_plist_key | grep -c 'BEGIN PUBLIC KEY') $(_plist_key | grep -c PRIVATE || true)"
if command -v ssh-keygen >/dev/null 2>&1; then
    _pem=$(mktemp); _plist_key > "${_pem}"
    assert_eq "odcisk w kodzie jest odciskiem tego klucza" "MD5:${_HYPRLAND_REPO_KEY}" \
        "$(ssh-keygen -l -E md5 -f <(ssh-keygen -i -m PKCS8 -f "${_pem}") | cut -d' ' -f2)"
    rm -f "${_pem}"
fi

echo "=== Katalogi w domu użytkownika: każdy nowy poziom dla użytkownika (void#34) ==="
uhome=$(mktemp -d)
chown_log="${uhome}.chown"
(
    USERNAME=jan
    chown() { echo "$*" >> "${chown_log}"; }
    _user_config_dir "${uhome}" ".config/niri"
)
assert_true "założone ~/.config/niri" test -d "${uhome}/.config/niri"
assert_eq "chown dla ~/.config i ~/.config/niri" \
    "jan:jan ${uhome}/.config|jan:jan ${uhome}/.config/niri" \
    "$(paste -sd'|' "${chown_log}")"
: > "${chown_log}"
(
    USERNAME=jan
    chown() { echo "$*" >> "${chown_log}"; }
    _user_config_dir "${uhome}" ".config/hypr"
)
assert_eq "istniejący ~/.config bez zmian, chown tylko nowego poziomu" \
    "jan:jan ${uhome}/.config/hypr" "$(paste -sd'|' "${chown_log}")"
: > "${chown_log}"
(
    USERNAME=jan
    chown() { echo "$*" >> "${chown_log}"; }
    # stat reports root as the owner of ~/.config, as after an older installer run.
    stat() { if [[ "${*: -1}" == "${uhome}/.config" ]]; then echo 0; else command stat "$@"; fi; }
    _user_config_dir "${uhome}" ".config/sway"
)
assert_eq "istniejący ~/.config roota wraca do użytkownika (--resume)" \
    "jan:jan ${uhome}/.config|jan:jan ${uhome}/.config/sway" "$(paste -sd'|' "${chown_log}")"
: > "${chown_log}"
( USERNAME=jan; mkdir() { echo "mkdir $*" >> "${chown_log}"; }; chown() { echo "$*" >> "${chown_log}"; }; _user_config_dir "" ".config/x" )
assert_eq "pusty katalog domowy: nic nie zakłada (bez /.config w korzeniu)" "" "$(cat "${chown_log}")"
assert_false "bez gołego 'mkdir -p' w katalogu domowym" \
    grep -qE 'mkdir -p "\$\{user_home\}' "${SCRIPT_DIR}/lib/desktop.sh"
rm -rf "${uhome}" "${chown_log}"

echo "=== SDDM: elogind startuje tylko przez D-Bus, montowania w rc.local (void#52) ==="
# To samo, co montuje /usr/libexec/elogind/elogind.wrapper usługi runit
rlines=('mountpoint -q /run/user || mount -t tmpfs -o nosuid,nodev,noexec,mode=0755 none /run/user'
        'mountpoint -q /run/systemd || mount -t tmpfs -o nosuid,nodev,noexec,mode=0755 none /run/systemd'
        'mountpoint -q /sys/fs/cgroup/elogind || mount -t cgroup -o none,name=elogind cgroup /sys/fs/cgroup/elogind')
# _rc_check <opis> <korzeń> — każde montowanie raz, plik wykonywalny i poprawny
_rc_check() {
    local l n=""
    for l in "${rlines[@]}"; do n+="$(grep -cxF "${l}" "$2/etc/rc.local" || true) "; done
    assert_eq "$1: każde montowanie dokładnie raz" "1 1 1 " "${n}"
    assert_true "$1: rc.local wykonywalny" test -x "$2/etc/rc.local"
    assert_true "$1: rc.local bez błędu składni" sh -n "$2/etc/rc.local"
}
rroot=$(mktemp -d)
mkdir -p "${rroot}/etc/sv/elogind" "${rroot}/var/service"
printf '#!/bin/sh\n# Default rc.local for void; add your custom commands here.\n' > "${rroot}/etc/rc.local"
chmod 644 "${rroot}/etc/rc.local"
SERVICE_ROOT="${rroot}" _elogind_through_dbus > /dev/null 2>&1
SERVICE_ROOT="${rroot}" _elogind_through_dbus > /dev/null 2>&1
_rc_check "faza uruchomiona dwa razy" "${rroot}"
assert_true "domyślna treść rc.local zostaje" \
    grep -q 'Default rc.local for void' "${rroot}/etc/rc.local"
# Katalog, w którym nic nie jest zamontowane, musi istnieć przed montowaniem
assert_eq "katalogi, których może nie być, powstają przed montowaniem" "yes yes" \
    "$(for d in /run/systemd /sys/fs/cgroup/elogind; do
        a=$(grep -nxF "mkdir -p ${d}" "${rroot}/etc/rc.local" | cut -d: -f1); b=$(grep -n "^mountpoint -q ${d} " "${rroot}/etc/rc.local" | cut -d: -f1)
        [[ -n "${a}" && "${a}" -lt "${b:-0}" ]] && echo yes || echo no; done | tr '\n' ' ' | sed 's/ $//')"

# Wznowienie instalacji zaczętej starszą wersją: usługa już włączona, jedna linia w rc.local
rm -f "${rroot}/etc/rc.local"
printf '#!/bin/sh\n\n# /run/user jako tmpfs przed usługami: wyścig elogind z SDDM (void-installer)\n%s\n' "${rlines[0]}" > "${rroot}/etc/rc.local"
ln -s /etc/sv/elogind "${rroot}/var/service/elogind"
SERVICE_ROOT="${rroot}" _elogind_through_dbus > /dev/null 2>&1
_rc_check "po starszej wersji instalatora" "${rroot}"
assert_false "…a jej usługa elogind jest wyłączona" test -L "${rroot}/var/service/elogind"
rm -rf "${rroot}"
# W chroocie /var/service bywa wiszącym dowiązaniem, usługi są wtedy w runsvdir/default
rroot=$(mktemp -d); mkdir -p "${rroot}/etc/runit/runsvdir/default"; ln -s /etc/sv/elogind "${rroot}/etc/runit/runsvdir/default/elogind"
SERVICE_ROOT="${rroot}" _elogind_through_dbus > /dev/null 2>&1
assert_eq "brak rc.local: nowy plik z shebangiem" "#!/bin/sh" "$(head -1 "${rroot}/etc/rc.local")"
_rc_check "brak rc.local" "${rroot}"
assert_false "usługa włączona w runsvdir/default też znika" test -L "${rroot}/etc/runit/runsvdir/default/elogind"
rm -rf "${rroot}"

# Samej funkcji nie uruchamiamy: pisze do /etc maszyny, na której biegnie test
assert_true "KDE (SDDM): elogind przez D-Bus" \
    grep -q '_elogind_through_dbus' <<< "$(declare -f _install_kde_plasma)"
assert_false "KDE (SDDM): bez usługi runit, obok D-Busa startowałaby co sekundę" \
    grep -q '_enable_service "elogind"' <<< "$(declare -f _install_kde_plasma)"
# GDM i greetd nie budzą elogind w swoich plikach run
assert_true "GNOME (GDM, greetd): usługa runit elogind zostaje" \
    grep -q '_enable_service "elogind"' <<< "$(declare -f _install_gnome_desktop)"

echo "=== Klawiatura w kompozytorach: nazwa z xkb, nie z konsoli (void#47) ==="
for _case in "pl pl" "us us" "br-abnt2 br" "br br" "uk gb" "jp106 jp" "de-latin1 de" "ru ru"; do
    assert_eq "${_case% *}" "${_case#* }" "$(KEYMAP="${_case% *}"; _xkb_layout)"
done
assert_eq "bez wyboru: us" "us" "$(unset KEYMAP; _xkb_layout)"
assert_eq "żaden kompozytor nie bierze nazwy konsoli" "0" "$(grep -c 'kb_layout="${KEYMAP' "${SCRIPT_DIR}/lib/desktop.sh" || true)"

echo "=== Ekran pakietów: mango ==="
source "${SCRIPT_DIR}/tui/extra_packages.sh"
# The checklist stub "returns" the given selection and records its arguments,
# so the screen's own parsing, resets and exports run unchanged.
_screen_with() (
    local wybor="$1"
    dialog_checklist() { printf '%s\n' "$@" > "${LOG_FILE}.args"; echo "${wybor}"; }
    dialog_inputbox() { echo ""; }
    screen_extra_packages > /dev/null 2>&1
    echo "mango=${ENABLE_MANGO} niri=${ENABLE_NIRI} extra=${EXTRA_PACKAGES}"
)
assert_eq "wybór mango włącza ENABLE_MANGO" "mango=yes niri=no extra=" \
    "$(ENABLE_MANGO=no ENABLE_NIRI=no _screen_with '"mango-ecosystem"')"
assert_eq "ponowny wybór bez mango i niri zeruje oba" "mango=no niri=no extra=btop" \
    "$(ENABLE_MANGO=yes ENABLE_NIRI=yes _screen_with '"btop"')"
ENABLE_MANGO=yes _screen_with '"mango-ecosystem"' > /dev/null
assert_eq "mango zaznaczone, gdy ENABLE_MANGO=yes" "on" \
    "$(grep -A2 -x 'mango-ecosystem' "${LOG_FILE}.args" | tail -1)"
rm -f "${LOG_FILE}.args"

rm -f "${LOG_FILE}"

echo "=== Hyprland się nie zainstalował: co zawiodło (void#32) ==="
# _bez_hyprlanda <repozytorium odpowiada: 0/1> — co zostaje w pamięci pominiętych kroków
_bez_hyprlanda() {
    ( W=$(mktemp -d); trap 'rm -rf "${W}"' EXIT; export SKIPPED_LOG="${W}/pominiete" SESSION_ROOT="${W}/system" LOG_FILE="${W}/log" ENABLE_HYPRLAND=yes; ODP="$1"
      _setup_hyprland_repo() { return "${ODP}"; }; xbps-install() { return 2; }; _hyprland_write_session_file() { :; }; _hyprland_write_default_config() { :; }
      install_hyprland_ecosystem >/dev/null 2>"${W}/ekran"; cut -f2,3 "${SKIPPED_LOG}" | tr '\t' '~'; grep -c 'may be down' "${W}/ekran" || true ) | paste -sd'|' -
}
assert_eq "repozytorium nie odpowiada: tak jest napisane" "Hyprland (its third-party repository was not available)~echo repository=https://mirror.black-hole.dev/$(xbps-uhelper arch 2>/dev/null || echo x86_64) > /etc/xbps.d/20-blackhole.conf; xbps-install -S hyprland|0" "$(_bez_hyprlanda 1)"
assert_eq "repozytorium działa, a pakiet nie wszedł: to nie wina repozytorium" "Hyprland (its repository answers, but the package could not be installed)~xbps-install -S hyprland|0" "$(_bez_hyprlanda 0)"
# Prawdziwa funkcja: martwe repozytorium to kod 1, ale instalacja idzie dalej
assert_eq "martwe repozytorium: kod mówi, że go nie dodano" "1" "$( ( curl() { return 22; }; mkdir() { :; }; rm() { :; }; rc=0; _setup_hyprland_repo >/dev/null 2>&1 || rc=$?; echo "${rc}" ) )"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
