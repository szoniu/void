#!/usr/bin/env bash
# xbps.sh — XBPS package manager configuration and operations
source "${LIB_DIR}/protection.sh"

# xbps_configure_mirror — Set up XBPS mirror in target
xbps_configure_mirror() {
    local mirror; mirror=$(void_mirror)

    einfo "Configuring XBPS mirror: ${mirror}"

    mkdir -p "${MOUNTPOINT}/etc/xbps.d"

    # Override default repository
    echo "repository=${mirror}/current" > "${MOUNTPOINT}/etc/xbps.d/00-repository-main.conf"

    einfo "XBPS mirror configured"
}

# xbps_configure_nonfree — Enable nonfree repository
xbps_configure_nonfree() {
    if [[ "${ENABLE_NONFREE:-no}" != "yes" ]]; then
        return 0
    fi

    local mirror; mirror=$(void_mirror)

    einfo "Enabling nonfree repository"

    mkdir -p "${MOUNTPOINT}/etc/xbps.d"
    echo "repository=${mirror}/current/nonfree" > "${MOUNTPOINT}/etc/xbps.d/10-repository-nonfree.conf"

    einfo "Nonfree repository enabled"
}

# shrink_tool <filesystem> — The program that makes such a filesystem smaller, and its package
shrink_tool() {
    case "$1" in
        ntfs)  echo "ntfsresize ntfs-3g" ;;
        ext4)  echo "resize2fs e2fsprogs" ;;
        btrfs) echo "btrfs btrfs-progs" ;;
    esac
}

# get_shrink_tool <filesystem> — Is that program here? If not, install it; 1 when that fails.
# For the wizard, so without the menu of try: no network there only means a shorter list. Tried once
# for every filesystem (_NO_SHRINK_TOOL): a Windows has several NTFS partitions.
_NO_SHRINK_TOOL=""
get_shrink_tool() {
    local tool package
    read -r tool package <<< "$(shrink_tool "$1")"
    if command -v "${tool}" &>/dev/null; then return 0; fi
    if [[ "${DRY_RUN:-0}" == "1" || " ${_NO_SHRINK_TOOL} " == *" $1 "* ]]; then return 1; fi
    dialog_infobox "Shrink a Partition" "Installing ${package}, which the live medium does not have..." || true
    { xbps-install -Syu xbps && xbps-install -Sy "${package}"; } < /dev/null >> "${LOG_FILE}" 2>&1 || true
    if command -v "${tool}" &>/dev/null; then return 0; fi
    _NO_SHRINK_TOOL+=" $1"
    return 1
}

# ensure_live_tools — Narzędzia instalatora na live medium (proces zewnętrzny)
#
# Live ISO z 02.02.2025 ma xbps starszy niż repo i odmawia KAŻDEJ instalacji
# („The 'xbps' package must be updated”), dopóki nie zaktualizuje się sam xbps.
ensure_live_tools() {
    local -a missing=()
    local tool
    for tool in curl xz; do
        command -v "${tool}" &>/dev/null || missing+=("${tool}")
    done
    # Zmniejszanie z pliku ustawień; kreator dobiera program sam (get_shrink_tool)
    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        local package
        read -r tool package <<< "$(shrink_tool "${SHRINK_PARTITION_FSTYPE:-}")"
        if [[ -n "${tool}" ]] && ! command -v "${tool}" &>/dev/null; then missing+=("${package}"); fi
    fi
    (( ${#missing[@]} > 0 )) || return 0

    try "Updating xbps on the live medium" xbps-install -Syu xbps
    try "Installing missing tools: ${missing[*]}" xbps-install -Sy "${missing[@]}"
}

# xbps_update — Update XBPS and install base-system (inside chroot)
xbps_update() {
    einfo "Updating XBPS package manager..."

    # First update xbps itself
    try "Updating xbps" xbps-install -Syu -y xbps

    # Full system update
    try "System update" xbps-install -Syu -y

    # Install base-system (replaces base-voidstrap from ROOTFS)
    try "Installing base-system" xbps-install -y base-system

    # Remove base-voidstrap (replaced by base-system)
    if xbps-query base-voidstrap &>/dev/null; then
        try "Removing base-voidstrap" xbps-remove -y base-voidstrap
    fi

    einfo "XBPS update complete"
}

# xbps_repair_interrupted — Make good what an interrupted phase has left behind
#
# Runs when the chroot is entered again after the first update. Everything up to the
# last checkpoint is on the disk, checkpoint_set waits for it. What was written later
# may be there by name only, as an empty file, and xbps does not mend it by itself:
#   - a damaged package counts as installed, a plain xbps-install ends with 0;
#   - an empty file in /etc is taken for the user's own and left, also when the
#     package is only about to be installed, and xbps-pkgdb says nothing about it;
#   - a damaged download makes the next transaction fail.
xbps_repair_interrupted() {
    local root="${XBPS_ROOT:-}" last="" inner=0 cp_name pkg file
    for cp_name in "${CHECKPOINTS[@]}"; do
        if [[ "${cp_name}" == "xbps_update" ]]; then inner=1; fi
        if [[ ${inner} -eq 1 ]] && checkpoint_reached "${cp_name}" && \
           [[ -z "${last}" || "${CHECKPOINT_DIR}/${cp_name}" -nt "${last}" ]]; then
            last="${CHECKPOINT_DIR}/${cp_name}"
        fi
    done
    [[ -n "${last}" ]] || return 0

    einfo "Checking the packages after the last finished step..."
    # Their owners are reinstalled below, whichever step they are from: without
    # /etc/pam.d/system-auth nobody can log in
    local broken=" "
    while IFS= read -r file; do
        [[ -n "${file}" ]] || continue
        rm -f "${file}"
        pkg=$(xbps-query -o "${file#"${root}"}" 2>/dev/null | sed -n '1s/-[^-]*: .*//p') || pkg=""
        if [[ -n "${pkg}" && "${broken}" != *" ${pkg} "* ]]; then broken+="${pkg} "; fi
    done <<< "$(find "${root}/etc" -xdev -type f -empty -cnewer "${last}")"
    if [[ -d "${root}/var/cache/xbps" ]]; then
        find "${root}/var/cache/xbps" -xdev -type f -cnewer "${last}" -delete || ewarn "The package cache could not be cleaned"
    fi

    # The repository may have moved on since then, and new packages do not go with old
    # libraries. No network is no reason to stop here: maybe nothing is missing.
    xbps-install -Sy >> "${LOG_FILE}" 2>&1 || ewarn "The package index could not be refreshed"
    try "Updating xbps" xbps-install -yu xbps
    try "Updating packages" xbps-install -yu

    local alone=" "
    while read -r pkg file; do
        [[ -n "${pkg}" && "${broken}${alone}" != *" ${pkg} "* ]] || continue
        # By the file, not by the package. One changed before the last checkpoint is a
        # setting of a finished step, which would not be made again; one that is gone
        # was removed by it, unless the whole package is from the interrupted step.
        if [[ -n "$(find "${root}${file}" "${root}/var/db/xbps/.${pkg}-files.plist" -maxdepth 0 -cnewer "${last}" 2>/dev/null)" ]]; then
            broken+="${pkg} "
        fi
    done <<< "$(_xbps_faults)"
    for pkg in $(_xbps_faults | cut -d' ' -f1 | sort -u); do
        if [[ "${broken}" != *" ${pkg} "* ]]; then alone+="${pkg} "; fi
    done
    if [[ "${alone}" != " " ]]; then einfo "Changed by a finished step, left alone:${alone% }"; fi

    if [[ "${broken}" != " " ]]; then
        local -a list from=()
        read -ra list <<< "$(printf '%s\n' ${broken} | sort | paste -sd' ')"
        # Built by us, not in any repository (install_wwan_tools)
        for pkg in "${list[@]}"; do
            if [[ "$(xbps-query -p pkgver "${pkg}" 2>/dev/null)" == *-1.25.95.* ]]; then from=(-R "${DATA_DIR}/modemmanager"); fi
        done
        ewarn "Damaged by the interruption: ${list[*]}"
        try "Reinstalling ${#list[@]} damaged packages" xbps-install -fy "${from[@]}" "${list[@]}"
        local left=""
        for pkg in $(_xbps_faults | cut -d' ' -f1 | sort -u); do
            if [[ "${broken}" == *" ${pkg} "* ]]; then left+="${left:+ }${pkg}"; fi
        done
        if [[ -n "${left}" ]]; then
            ewarn "Still damaged: ${left}"
            printf '%s\t%s\tcmd: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "Repairing packages: ${left}" \
                "xbps-pkgdb -a" >> "${SKIPPED_LOG}" || true
        fi
    fi
    # Those unpacked but not configured yet. The finalize phase does all of them again
    # and asks what to do when one fails.
    xbps-reconfigure -a >> "${LOG_FILE}" 2>&1 || ewarn "Not every package could be configured"
}

# _xbps_faults — "package file" for everything xbps-pkgdb finds fault with
#   ERROR: openssh: hash mismatch for /usr/bin/ssh.
#   ERROR: avahi: unexistent file /etc/avahi/hosts
#   ERROR: nspr: cannot read /var/db/xbps/.nspr-files.plist, ignoring...
_xbps_faults() {
    { xbps-pkgdb -a 2>&1 || true; } | \
        sed -n 's/, ignoring\.*$//; s/\.$//; s/^ERROR: \([^: ]*\): [^/]* \(\/.*\)$/\1 \2/p' | sort -u
}

# xbps_install_base — Install essential base packages
xbps_install_base() {
    # Essential packages — fail hard if missing
    local -a essential_pkgs=(
        sudo
    )

    # Optional packages — warn and skip if unavailable
    local -a optional_pkgs=(
        bash-completion
        man-pages
        wget
        curl
    )

    einfo "Installing base packages..."

    try "Installing essential packages" xbps-install -y "${essential_pkgs[@]}"

    local pkg
    for pkg in "${optional_pkgs[@]}"; do
        einfo "Installing optional package: ${pkg}"
        xbps-install -y "${pkg}" 2>/dev/null || ewarn "Package '${pkg}' not available, skipping"
    done

    einfo "Base packages installed"
}

# install_extra_packages — Install user-selected extra packages
install_extra_packages() {
    local extras="${EXTRA_PACKAGES:-}"

    if [[ -z "${extras}" ]]; then
        einfo "No extra packages to install"
        return 0
    fi

    einfo "Installing extra packages: ${extras}"

    # Split space-separated list into array
    local -a pkg_list
    read -ra pkg_list <<< "${extras}"

    if [[ ${#pkg_list[@]} -gt 0 ]]; then
        local pkg
        for pkg in "${pkg_list[@]}"; do
            einfo "Installing extra package: ${pkg}"
            xbps-install -y "${pkg}" 2>/dev/null || ewarn "Package '${pkg}' not available, skipping"
        done
    fi

    einfo "Extra packages installed"
}

# install_fingerprint_tools — Install fingerprint reader support + PAM config
install_fingerprint_tools() {
    if [[ "${ENABLE_FINGERPRINT:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing fingerprint reader support..."
    try "Installing fprintd" xbps-install -y fprintd libfprint

    # Configure PAM for fingerprint authentication
    # fprintd on Void uses D-Bus activation (no runit service needed)
    # pam_fprintd.so is installed by fprintd to /usr/lib/security/
    _configure_fingerprint_pam

    einfo "Fingerprint support installed (PAM configured for SDDM + KDE lock screen)"
}

# _configure_fingerprint_pam — Add pam_fprintd.so to PAM configs
# Enables fingerprint auth for: SDDM login, KDE lock screen, sudo
_configure_fingerprint_pam() {
    local pam_line="auth    sufficient    pam_fprintd.so"

    # SDDM login
    if [[ -f /etc/pam.d/sddm ]]; then
        if ! grep -q "pam_fprintd" /etc/pam.d/sddm 2>/dev/null; then
            sed -i "1a\\${pam_line}" /etc/pam.d/sddm
            einfo "PAM: fingerprint enabled for SDDM login"
        fi
    fi

    # KDE lock screen (kscreenlocker)
    if [[ -f /etc/pam.d/kde ]]; then
        if ! grep -q "pam_fprintd" /etc/pam.d/kde 2>/dev/null; then
            sed -i "1a\\${pam_line}" /etc/pam.d/kde
            einfo "PAM: fingerprint enabled for KDE lock screen"
        fi
    fi

    # system-auth (fallback — covers login, su, etc.)
    if [[ -f /etc/pam.d/system-auth ]]; then
        if ! grep -q "pam_fprintd" /etc/pam.d/system-auth 2>/dev/null; then
            # Insert before first auth line
            sed -i "/^auth.*pam_unix/i\\${pam_line}" /etc/pam.d/system-auth
            einfo "PAM: fingerprint enabled for system-auth"
        fi
    fi
}

# install_thunderbolt_tools — Install Thunderbolt device manager
install_thunderbolt_tools() {
    if [[ "${ENABLE_THUNDERBOLT:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing Thunderbolt support..."
    try "Installing bolt" xbps-install -y bolt
    _enable_service "boltd"
    einfo "Thunderbolt support installed"
}

# install_sensor_tools — Install IIO sensor proxy
install_sensor_tools() {
    if [[ "${ENABLE_SENSORS:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing IIO sensor support..."
    try "Installing iio-sensor-proxy" xbps-install -y iio-sensor-proxy
    einfo "IIO sensor support installed"
}

# install_wwan_tools — Install WWAN/LTE modem support
install_wwan_tools() {
    if [[ "${ENABLE_WWAN:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing WWAN/LTE support..."
    # xxd: wołany przez skrypt FCC unlock dla XMM7360, w Voidzie osobny pakiet
    try "Installing WWAN libraries" xbps-install -y libmbim libqmi xxd
    # Nie WWAN_DETECTED: wznowienie bez configu ustawia je dla każdego
    # ModemManagera znalezionego na dysku, także przy innym modemie.
    if _has_xmm7360; then
        _wwan_install_bundled_modemmanager
        _wwan_xmm7360_config
    else
        try "Installing ModemManager" xbps-install -y ModemManager
    fi
    # ModemManager on Void has no runit service — it uses D-Bus activation.
    # NetworkManager will auto-start it via D-Bus when a modem is detected.
    einfo "WWAN/LTE support installed"
}

# _has_xmm7360 — Czy w maszynie jest Intel XMM7360 (8086:7360)
# Z /sys, bo w chroocie może nie być lspci. PCI_DEVICES_DIR: tylko dla testów.
_has_xmm7360() {
    local dev
    for dev in "${PCI_DEVICES_DIR:-/sys/bus/pci/devices}"/*; do
        [[ "$(cat "${dev}/vendor" "${dev}/device" 2>/dev/null)" == $'0x8086\n0x7360' ]] && return 0
    done
    return 1
}

# _wwan_install_bundled_modemmanager — ModemManager z main (data/modemmanager)
#
# Wydanie 1.24.2 z repo Voida nie obsługuje XMM7360, a 1.26 jeszcze nie wyszło.
# Pakiet jest zbudowany z srcpkgs/ModemManager (przepis: srcpkgs/README.md) i ma
# wersję 1.25.95.<data>, więc 1.26.0 z repo Voida zastąpi go zwykłą aktualizacją.
# Gdy nie wejdzie (np. Void podbił soname zależności), zostaje 1.24.2: instalacja
# idzie dalej, a brak LTE trafia na listę pominiętych kroków.
_wwan_install_bundled_modemmanager() {
    local repo="${DATA_DIR}/modemmanager"

    einfo "Installing bundled ModemManager (XMM7360 support)..."
    # -u: KDE i NetworkManager wciągają libmm-glib 1.24.2 wcześniej
    if xbps-install -yu -R "${repo}" libmm-glib ModemManager >> "${LOG_FILE}" 2>&1; then
        einfo "Bundled ModemManager installed"
        return 0
    fi

    ewarn "Bundled ModemManager did not install — falling back to Void's (no XMM7360 support)"
    { printf '%s\t%s\tcmd: %s\n' \
        "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '?')" \
        "ModemManager z obsługą modemu XMM7360" \
        "przebudowa według srcpkgs/README.md w repo szoniu/void" >> "${SKIPPED_LOG}"; } 2>/dev/null || true
    try "Installing ModemManager" xbps-install -y ModemManager
}

# _wwan_xmm7360_config — FCC unlock i zasilanie modemu XMM7360
# Także po zapasowym 1.24.2: przebudowany pakiet albo 1.26 z Voida ma zadziałać od razu.
# WWAN_ROOT: jak SERVICE_ROOT, pusty na prawdziwej instalacji.
_wwan_xmm7360_config() {
    local root="${WWAN_ROOT:-}"

    # Modem startuje z zablokowanym radiem. Skrypt jest w pakiecie, ale MM uruchamia
    # tylko te włączone dowiązaniem. W /etc, żeby przeżyło przejście na 1.26 z repo.
    mkdir -p "${root}/etc/ModemManager/fcc-unlock.d"
    ln -sfn "/usr/share/ModemManager/fcc-unlock.available.d/8086:7360" \
        "${root}/etc/ModemManager/fcc-unlock.d/8086:7360"

    # Koszt: modem jest stale zasilony, więc bateria może schodzić szybciej, także
    # gdy LTE nie jest używane. Zysk: L850-GL po uśpieniu PCIe potrafi się zawiesić
    # do pełnego wyłączenia. Do porównania na T490s (dotfiles#392, komentarz 5738);
    # jeśli modem wraca po wybudzeniu bez reguły, reguła stąd wypada.
    mkdir -p "${root}/etc/udev/rules.d"
    cat > "${root}/etc/udev/rules.d/80-xmm7360-power.rules" << 'UDEVEOF'
# Intel XMM7360 (Fibocom L850-GL): bez usypiania PCIe, bo modem po nim się zawiesza.
# Kosztem baterii: modem jest stale zasilony. Usuń plik, jeśli wybudzanie działa bez niego.
ACTION=="add", SUBSYSTEM=="pci", ATTR{vendor}=="0x8086", ATTR{device}=="0x7360", ATTR{power/control}="on"
UDEVEOF
    einfo "XMM7360: FCC unlock enabled, PCIe runtime suspend disabled"
}

# install_asusctl_tools — Install ASUS ROG tools
install_asusctl_tools() {
    if [[ "${ENABLE_ASUSCTL:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing ASUS ROG tools..."
    try "Installing asusctl" xbps-install -y asusctl
    _enable_service "asusd"
    einfo "ASUS ROG tools installed"
}

# install_surface_tools — Install Surface touchscreen daemon (iptsd) from source
install_surface_tools() {
    if [[ "${ENABLE_IPTSD:-no}" != "yes" ]]; then
        return 0
    fi

    einfo "Installing Surface tools (iptsd from source)..."

    # iptsd is not in Void repos — build from source
    try "Installing iptsd build dependencies" \
        xbps-install -y git meson ninja gcc pkg-config \
        inih-devel fmt-devel spdlog eigen cli11

    local iptsd_src="/tmp/iptsd-build"
    rm -rf "${iptsd_src}"

    try "Cloning iptsd" \
        git clone --depth 1 https://github.com/linux-surface/iptsd.git "${iptsd_src}"

    # meson options vary by iptsd version — try with service_manager=none, fallback to plain
    if ! meson setup "${iptsd_src}/build" "${iptsd_src}" \
        -Dprefix=/usr -Dservice_manager=none 2>/dev/null; then
        rm -rf "${iptsd_src}/build"
        try "Configuring iptsd" \
            meson setup "${iptsd_src}/build" "${iptsd_src}" -Dprefix=/usr
    fi

    try "Building iptsd" \
        ninja -C "${iptsd_src}/build"

    try "Installing iptsd" \
        ninja -C "${iptsd_src}/build" install

    # Create runit service (Void-specific — Gentoo uses systemd/OpenRC)
    _create_iptsd_runit_service

    _enable_service "iptsd"

    rm -rf "${iptsd_src}"
    einfo "Surface tools installed"
}

# _create_iptsd_runit_service — Create runit service for iptsd daemon
_create_iptsd_runit_service() {
    local sv_dir="/etc/sv/iptsd"
    mkdir -p "${sv_dir}/log"

    cat > "${sv_dir}/run" << 'IPTSDEOF'
#!/bin/sh
exec iptsd
IPTSDEOF
    chmod +x "${sv_dir}/run"

    cat > "${sv_dir}/log/run" << 'LOGEOF'
#!/bin/sh
exec svlogd -tt /var/log/iptsd
LOGEOF
    chmod +x "${sv_dir}/log/run"
    mkdir -p /var/log/iptsd

    einfo "Created runit service for iptsd"
}
