# CLAUDE.md — Project context for Claude Code

## What this is

Interactive TUI installer for Void Linux written in Bash. Goal: clone the repo from any live ISO, run `./install.sh` and be guided through the entire process from disk partitioning to a working KDE Plasma desktop. After a crash: `./install.sh --resume` scans disks and resumes from the last checkpoint.

## Architecture

### Two-process model

1. **Outer process** (`install.sh --install`) — disks, ROOTFS, chroot preparation
2. **Inner process** (`install.sh __chroot_phase`) — XBPS update, kernel, desktop, bootloader
3. The installer copies itself into the chroot (`/tmp/void-installer`) and re-invokes itself

### File structure

```
install.sh              — Entry point, argument parsing, phase orchestration
configure.sh            — Wrapper: exec install.sh --configure

lib/                    — Library modules (NEVER execute directly)
├── protection.sh       — Guard: checks $_VOID_INSTALLER
├── constants.sh        — Global constants, paths, CONFIG_VARS[], CHECKPOINTS[]
├── logging.sh          — elog/einfo/ewarn/eerror/die/die_trace, colors, log to file
├── utils.sh            — try (interactive recovery, text fallback without dialog, LIVE_OUTPUT via tee), checkpoint_set/reached/validate/migrate_to_target, is_root/is_efi/has_network/ensure_dns, generate_password_hash, infer_config_from_partition, whole_disk_of/same_device/luks_backing_device/disk_problem
├── resume.sh           — --resume: try_resume_from_disk (also closed LUKS containers), rebase_on_found_partition (device names of this boot), the wizard opened by --resume (resume_abandon, resume_keep_layout)
├── dialog.sh           — Wrapper gum/dialog/whiptail, primitives (msgbox/yesno/menu/radiolist/checklist/gauge/infobox/inputbox/passwordbox), wizard runner (register_wizard_screens + run_wizard), bundled gum extraction
├── config.sh           — config_save/load/set/get/dump/diff (${VAR@Q} quoting), validate_config()
├── hardware.sh         — detect_cpu/gpu(multi-GPU/hybrid)/disks/esp/installed_oses, detect_asus_rog, detect_surface, detect_bluetooth/fingerprint/thunderbolt/sensors/webcam/wwan, serialize/deserialize_detected_oses, get_hardware_summary
├── disk.sh             — Two-phase: disk_plan_add/add_stdin/show/auto/dualboot → cleanup_target_disk + disk_execute_plan (sfdisk), mount/unmount_filesystems, get_uuid/get_partuuid, shrink helpers (disk_plan_shrink)
├── network.sh          — check_network, sync_clock (best effort, never through try), install_network_manager, select_fastest_mirror
├── rootfs.sh           — rootfs_get_url/download/verify/extract (_find_rootfs_file for resume)
├── xbps.sh             — xbps_configure_mirror/nonfree, xbps_update (base-voidstrap → base-system swap), xbps_install_base, install_extra_packages, install_fingerprint_tools, install_thunderbolt_tools, install_sensor_tools, install_wwan_tools, install_asusctl_tools, install_surface_tools
├── kernel.sh           — kernel_install (mainline vs lts vs surface-patched, firmware, microcode), _kernel_install_surface_patched (linux-surface patches)
├── bootloader.sh       — bootloader_install, _configure_grub, _mount_other_oses_for_osprober, _verify_grub_config, _verify_efi_entries
├── secureboot.sh       — is_secureboot_active, secureboot_setup (MOK key generation, kernel signing, shim download from Fedora, EFI boot entry, kernel signing hook)
├── system.sh           — system_set_timezone/locale/hostname/keymap, generate_fstab, install_filesystem_tools, system_create_users, system_finalize, _enable_service
├── desktop.sh          — desktop_install (GPU drivers, KDE Plasma, SDDM, elogind, PipeWire, KDE apps), install_hyprland_ecosystem
├── swap.sh             — swap_setup (zramen, partition, swap file)
├── chroot.sh           — chroot_setup/teardown/exec, copy_dns_info, copy_installer_to_chroot
├── snapper.sh          — snapper_setup (config root, cron timeline/cleanup, grub-btrfsd, wrapper xbps-snapshot)
├── luks.sh             — luks_configure_system (crypttab, dracut+keyfile, cryptsetup), luks_grub_cmdline
├── apple.sh            — detect_apple (DMI), detect_macos_partitions (APFS/HFS+ po GPT GUID), apple_write_early_quirks (applespi→initramfs, hid fnmode), apple_apply_quirks (broadcom-bt-firmware, notatki)
├── hooks.sh            — maybe_exec 'before_X' / 'after_X'
└── preset.sh           — preset_export/import (hardware overlay)

tui/                    — TUI screens
├── welcome.sh          — screen_welcome: branding + prereq check
├── preset_load.sh      — screen_preset_load: skip/file/browse
├── hw_detect.sh        — screen_hw_detect: detect_all_hardware + summary (infobox auto-advance)
├── wifi_config.sh      — screen_wifi_config: skan SSID + wpa_supplicant + dhcpcd, profil NM dla systemu docelowego (pomijany, gdy sieć już działa)
├── disk_select.sh      — screen_disk_select: disk + scheme (auto/dual-boot/manual) + _shrink_wizard()
├── filesystem_select.sh — screen_filesystem_select: ext4/btrfs/xfs + btrfs subvolumes
├── swap_config.sh      — screen_swap_config: zram/partition/file/none
├── network_config.sh   — screen_network_config: hostname + mirror
├── locale_config.sh    — screen_locale_config: timezone + locale + keymap
├── kernel_select.sh    — screen_kernel_select: mainline/lts (+ surface-patched when Surface detected)
├── secureboot_config.sh — screen_secureboot_config: Secure Boot MOK signing yes/no (EFI only)
├── gpu_config.sh       — screen_gpu_config: auto/nvidia/amd/intel/none + nvidia-open + hybrid GPU display
├── desktop_select.sh   — screen_desktop_select: desktop environment (sets DESKTOP_TYPE)
├── desktop_config.sh   — screen_desktop_config: KDE apps checklist
├── user_config.sh      — screen_user_config: root pwd, user, groups
├── extra_packages.sh   — screen_extra_packages: checklist (fastfetch, btop, kitty + conditional hw items) + freeform text
├── preset_save.sh      — screen_preset_save: optional export
├── summary.sh          — screen_summary: validate_config + full summary + "YES" + countdown
└── progress.sh         — screen_progress: resume detection + infobox (short phases) + live terminal (chroot)

data/                   — Static databases + bundled assets
├── gpu_database.sh     — nvidia_generation(), get_gpu_recommendation(), get_hybrid_gpu_recommendation()
├── mirrors.sh          — VOID_MIRRORS[], get_mirror_list_for_dialog()
├── dialogrc            — Dark TUI theme (loaded by DIALOGRC in init_dialog)
├── gum.tar.gz          — Bundled gum v0.17.0 binary (static ELF x86-64, ~4.5 MB)
└── modemmanager/       — ModemManager z main dla XMM7360 (repo xbps, budowany z srcpkgs/)

srcpkgs/                — Szablony xbps-src pakietów, których Void nie ma (README.md: budowanie)

docs/                   — Dokumentacja szczegółowa
└── macbook-apple.md    — Void na Intel MacBooku: Apple EFI, APFS, applespi, BCM4350

presets/                — Example configurations
tests/                  — Tests (bash, standalone)
hooks/                  — *.sh.example
TODO.md                 — Planned improvements
```

### TUI screen conventions

Each screen is a `screen_*()` function that returns:
- `0` (`TUI_NEXT`) — proceed forward
- `1` (`TUI_BACK`) — go back
- `2` (`TUI_ABORT`) — abort

`run_wizard()` in `lib/dialog.sh` manages the screen index based on return code. Cancel in any dialog is treated as `TUI_BACK`.

A screen must not lose a value it was given: preselect from the variable, not from a constant (`_extra_pkg_state` in
`tui/extra_packages.sh` is the pattern). Otherwise Enter-Enter-Enter through a loaded preset silently resets it. In a
menu Enter takes the first row, so the list goes through `menu_current_first`; a value that is not on the list is put on it.

### Configuration variables

All config variables are defined in `CONFIG_VARS[]` in `lib/constants.sh`:

| Variable | Values | Description |
|---|---|---|
| `TARGET_DISK` | /dev/sda, /dev/nvme0n1, ... | Target disk device |
| `PARTITION_SCHEME` | auto/dual-boot/manual | Partitioning strategy |
| `FILESYSTEM` | ext4/btrfs/xfs | Root filesystem type |
| `BTRFS_SUBVOLUMES` | colon-separated pairs | e.g. `@:/:@home:/home:@var:/var`; unset = default layout, explicitly empty = no subvolumes |
| `ENABLE_SNAPPER` | yes/no | Btrfs snapshots: snapper + grub-btrfs (btrfs only) |
| `SWAP_TYPE` | zram/partition/file/none | Swap configuration method |
| `SWAP_SIZE_MIB` | integer | Size for partition or file swap |
| `HOSTNAME` | string | System hostname (RFC 1123) |
| `MIRROR_URL` | URL | XBPS repository mirror |
| `TIMEZONE` | Region/City | e.g. `Europe/Warsaw` |
| `LOCALE` | locale string | e.g. `en_US.UTF-8` |
| `KEYMAP` | keymap name | e.g. `us`, `pl` |
| `KERNEL_TYPE` | mainline/lts/surface-patched | Kernel flavor (surface-patched compiles from source with linux-surface patches) |
| `DESKTOP_TYPE` | kde/... | Desktop environment (set in `tui/desktop_select.sh`) |
| `WAYLAND_ONLY` | yes/no | Install without xorg-server (Xwayland only) |
| `GPU_VENDOR` | nvidia/amd/intel/none/unknown | Detected or selected GPU |
| `GPU_DEVICE_ID` | PCI id | Detected GPU PCI device id |
| `GPU_DEVICE_NAME` | string | Detected GPU model name |
| `GPU_DRIVER` | nvidia/mesa-dri | Driver package recommendation |
| `GPU_USE_NVIDIA_OPEN` | yes/no | Use open kernel module (Turing+) |
| `DESKTOP_EXTRAS` | space-separated | KDE apps: firefox, thunderbird, etc. |
| `ROOT_PASSWORD_HASH` | SHA-512 hash | Root password (never plaintext) |
| `USERNAME` | string | Regular user login |
| `USER_FULLNAME` | string | Full name (GECOS), optional — shown by SDDM instead of the login |
| `USER_PASSWORD_HASH` | SHA-512 hash | User password (never plaintext) |
| `USER_GROUPS` | comma-separated | e.g. `wheel,audio,video,input,storage,network` |
| `EXTRA_PACKAGES` | space-separated | Additional XBPS packages |
| `ENABLE_NONFREE` | yes/no | Enable nonfree XBPS repository |
| `ESP_PARTITION` | /dev/sdX1 | EFI System Partition device |
| `ESP_REUSE` | yes/no | Reuse existing ESP (dual-boot) |
| `ROOT_PARTITION` | /dev/sdX2 | Root filesystem partition device |
| `SWAP_PARTITION` | /dev/sdX3 | Swap partition device (if applicable) |
| `BOOT_PARTITION` | /dev/sdX... | Separate /boot (if applicable) |
| `WINDOWS_DETECTED` | 0/1 | Auto-detected Windows installation |
| `LINUX_DETECTED` | 0/1 | Auto-detected Linux installation |
| `DETECTED_OSES_SERIALIZED` | serialized map | partition=OS name pairs |
| `HYBRID_GPU` | yes/no | Hybrid iGPU+dGPU detected |
| `IGPU_VENDOR` | intel/amd | Integrated GPU vendor |
| `IGPU_DEVICE_NAME` | string | Integrated GPU name |
| `DGPU_VENDOR` | nvidia/amd | Discrete GPU vendor |
| `DGPU_DEVICE_NAME` | string | Discrete GPU name |
| `ASUS_ROG_DETECTED` | 0/1 | ASUS ROG/TUF laptop detected |
| `ENABLE_ASUSCTL` | yes/no | Install asusctl (ROG) |
| `BLUETOOTH_DETECTED` | 0/1 | Bluetooth hardware detected |
| `FINGERPRINT_DETECTED` | 0/1 | Fingerprint reader detected |
| `ENABLE_FINGERPRINT` | yes/no | fprintd enabled (opt-in) |
| `THUNDERBOLT_DETECTED` | 0/1 | Thunderbolt controller detected |
| `ENABLE_THUNDERBOLT` | yes/no | bolt enabled (opt-in) |
| `SENSORS_DETECTED` | 0/1 | IIO sensors detected |
| `ENABLE_SENSORS` | yes/no | iio-sensor-proxy enabled (opt-in) |
| `WEBCAM_DETECTED` | 0/1 | Webcam detected |
| `WWAN_DETECTED` | 0/1 | WWAN/LTE modem detected |
| `ENABLE_WWAN` | yes/no | ModemManager enabled (opt-in) |
| `SURFACE_DETECTED` | 0/1 | Microsoft Surface hardware detected |
| `SURFACE_MODEL` | string | Surface model name (e.g. "Surface Laptop Go 3") |
| `ENABLE_IPTSD` | yes/no | iptsd touchscreen daemon enabled (Surface, opt-in) |
| `ENABLE_SECUREBOOT` | yes/no | Secure Boot MOK signing enabled (opt-in) |
| `ROOT_UUID`, `ESP_UUID`, `SWAP_UUID` | UUID | Recorded after partitioning; whose config this is, and how `--resume` recognises an ESP or swap on another disk |
| `CREATED_ROOT` | label-id, start, size, UUID | Partition a dual-boot run has added; the next `--install` with this file uses it again |
| `ROOT_SIZE_MIB` | integer | Size of the partition added in dual-boot (MiB); unset = the whole free area |
| `SHRINK_PARTITION` | /dev/sdXN | Partition to shrink (dual-boot) |
| `SHRINK_PARTITION_FSTYPE` | ntfs/ext4/btrfs | Filesystem of partition to shrink |
| `SHRINK_NEW_SIZE_MIB` | integer | New size after shrink (MiB) |
| `LUKS_ENABLED` | yes/no | Encrypt the root partition with LUKS |
| `LUKS_PARTITION` | /dev/sdXN | Raw partition holding the LUKS container (root is then /dev/mapper/cryptroot) |
| `LUKS_ALLOW_DISCARDS` | yes/no | Let TRIM through dm-crypt (opt-in — exposes the used-block map) |
| `ENABLE_HYPRLAND` | yes/no | Install Hyprland ecosystem |
| `ENABLE_NIRI` | yes/no | Install niri ecosystem (niri + xwayland-satellite + Waybar/fuzzel/mako) |
| `ENABLE_MANGO` | yes/no | Install mango ecosystem (mangowc + xorg-server-xwayland + Waybar/rofi/foot/mako + portal wlr) |
| `APPLE_DETECTED` | 0/1 | Apple hardware detected (DMI `Apple Inc.`) |
| `APPLE_MODEL` | string | e.g. `MacBook10,1` |
| `APPLE_T2_DETECTED` | 0/1 | T2 chip (2018+) — NOT supported |
| `APPLE_SPI_INPUT` | 0/1 | Keyboard/touchpad on SPI (applespi) |
| `MACOS_DETECTED` | 0/1 | macOS install found (APFS/HFS+, not just Recovery) |

### Void-specific patterns

#### XBPS package management

Void uses XBPS (X Binary Package System), not portage or apt:
- `xbps-install -Syu` — sync repos and update all packages
- `xbps-install -y <pkg>` — install package (non-interactive)
- `xbps-remove -y <pkg>` — remove package
- `xbps-query <pkg>` — check if installed
- `xbps-reconfigure -f <pkg>` — reconfigure a package (triggers hooks)
- `xbps-reconfigure -fa` — reconfigure all packages (important at finalize)

Mirror configuration lives in `/etc/xbps.d/` as `.conf` files:
- `00-repository-main.conf` — `repository=https://mirror/current`
- `10-repository-nonfree.conf` — `repository=https://mirror/current/nonfree`

#### Runit service management

Void uses runit, not systemd or OpenRC. Services are enabled by creating symlinks:
```bash
ln -sf /etc/sv/<service> /var/service/<service>
```
Services are disabled by removing the symlink. No `systemctl enable` or `rc-update add`.

Essential services enabled by the installer:
- `agetty-tty1`, `agetty-tty2`, `agetty-tty3` — virtual consoles
- `udevd` — device manager
- `dbus` — message bus (required by KDE)
- `sddm` — display manager
- `elogind` — session manager (only with GDM and greetd; next to SDDM it is started through D-Bus, see below)
- `NetworkManager` — network management
- `zramen` — zram swap (if SWAP_TYPE=zram)

#### base-voidstrap to base-system swap

The ROOTFS tarball contains `base-voidstrap` (minimal bootstrap package). During `xbps_update()`, the installer:
1. Updates XBPS itself (`xbps-install -Syu xbps`)
2. Full system update (`xbps-install -Syu`)
3. Installs `base-system` (full base meta-package)
4. Removes `base-voidstrap` (superseded by base-system)

This transition is critical — skipping it leaves the system with a minimal package set.

#### Nonfree repository

NVIDIA proprietary drivers require the nonfree repository. The installer:
- Asks via `ENABLE_NONFREE` config variable
- Writes `10-repository-nonfree.conf` to `/etc/xbps.d/`
- Auto-enables nonfree if NVIDIA GPU is selected (even if user said no)

#### elogind requirement for KDE

KDE Plasma on Void (runit) requires `elogind` for session management. Without it, KDE cannot manage permissions, power actions, or seat allocation. The installer installs elogind alongside KDE; SDDM starts it.

#### Hyprland ecosystem (opcjonalny)

`install_hyprland_ecosystem()` w `lib/desktop.sh` — instaluje standalone ekosystem Hyprland. Wywoływana z `install.sh` gdy `ENABLE_HYPRLAND=yes`.

Pakiety: `hyprland hyprpaper hypridle hyprlock hyprland-guiutils xdg-desktop-portal-hyprland` z repo blackhole oraz `Waybar wofi mako foot grim slurp wl-clipboard brightnessctl` z oficjalnego. Pakiet kompozytora to **`hyprland` małą literą**: `Hyprland` jest w indeksie blackhole tylko wirtualnym `cmd:Hyprland`, którego `xbps-install` nie rozwiązuje, więc pętla po cichu pomijała sam kompozytor (void#32). Sesja SDDM „Hyprland (D-Bus)” (`hyprland-dbus.desktop`, `dbus-run-session start-hyprland`) stoi obok pakietowej, której nie ukrywamy, dopóki nikt nie sprawdził jej na żywym Voidzie bez magistrali (dotfiles#348).

Konfiguracja (`_hyprland_write_default_config`, ta sama co w gentoo): `~/.config/hypr/hyprland.lua` i `~/.config/waybar/config.jsonc`, w `/etc/skel` i w domu konta, ale nigdy zamiast własnej (zachowany `@home`; także `hyprland.conf`, bo `.lua` by go przesłonił). Hyprland czyta Lua od 0.55, a od 0.57 innego pliku nie szuka i nie mówi o tym; składnię sprawdza `Hyprland --verify-config -c <plik>`, a czy plik jest brany, dopiero zalogowana sesja (`hyprctl devices`, `hyprctl binds`). PipeWire startuje z tego pliku, bo `/etc/xdg/autostart` czytają tylko Plasma i GNOME.

Opcja widoczna w ekranie 13 (Extra Packages) jako `hyprland-ecosystem`. Użytkownik może wybrać Hyprland ecosystem niezależnie od KDE Plasma.

#### Intel Apple hardware (MacBook/iMac)

Detal i przepis instalacji: **`docs/macbook-apple.md`**. W skrócie, co robi kod:

- `detect_apple()` (`lib/apple.sh`) — DMI `sys_vendor` = `Apple Inc.`; `APPLE_SPI_INPUT`
  z obecności ACPI `APP000D` (fallback: lista modeli MacBook8/9/10, MacBookPro13/14).
  `APPLE_T2_DETECTED` z PCI vendor `0x106b` — T2 (2018+) wymaga apple-bce/t2linux,
  których instalator NIE ma: głośne ostrzeżenie zamiast mylącej porażki później.
- `detect_macos_partitions()` — APFS/HFS+ po **GPT type GUID**, bo `lsblk`/libblkid na
  starszym live medium nie zna APFS. Wołane z `detect_installed_oses()` za strażnikiem
  `declare -F` (testy sourcują `hardware.sh` bez `apple.sh`). Bez tego tryb `auto`
  wymazałby macOS **bez** żądania wpisania `ERASE`.
- `bootloader_install()` — na Apple **drugi** `grub-install --removable`
  (`EFI/BOOT/BOOTX64.EFI`), bo firmware Apple gubi wpisy NVRAM od `efibootmgr`.
- `apple_write_early_quirks()` — wołane z `kernel_install()` **przed** dracutem:
  `applespi`/`spi_pxa2xx_platform`/`intel_lpss_pci` do `force_drivers` + `modules-load.d`,
  `hid_apple fnmode=2`.
- Ekran Secure Boot pomijany (Intel Mac bez T2 nie ma UEFI Secure Boot).
- Checkpoint `apple_quirks` (po `umpc_quirks`): `broadcom-bt-firmware` + `POST-INSTALL-APPLE.txt`.

#### Flatpak (issue #15)

Sam pakiet `flatpak` daje system, w którym `flatpak install` kończy się „no
remote refs found". `configure_flatpak()` (`lib/desktop.sh`, faza extras, tylko
gdy użytkownik wybrał flatpak) dokłada trzy brakujące części:

- **remote Flathub** (`--if-not-exists`, więc idempotentnie),
- **portal** — `xdg-desktop-portal` + wariant pod środowisko (`-gnome`, `-kde`,
  inaczej `-gtk`); bez niego okna wyboru pliku i udostępnianie ekranu w
  sandboxie **po cichu nie działają**,
- **`/etc/profile.d/flatpak.sh`** dopisujące `/var/lib/flatpak/exports/share`
  do `XDG_DATA_DIRS` — bez tego aplikacje instalują się poprawnie i **nigdy nie
  pojawiają się w menu**.

`remote-add` pobiera `.flatpakrepo` (z kluczem GPG), więc wymaga sieci; porażka
nie jest fatalna — komenda do powtórzenia ląduje w `POST-INSTALL-FLATPAK.txt`.

#### Preset skip and btrfs without subvolumes (void#35)

- **Skip after `disk_select` stops at `screen_user_config`** when any of `ACCOUNT_VARS` (`lib/constants.sh`) is empty,
  then goes to the summary. `validate_config` requires the same list, so the skip cannot jump past something the summary
  rejects. Back from the password screen ends the skip.
- **A preset has no password hashes** unless `preset_export` is told `with-passwords` (`PRESET_SECRET_VARS`). The question
  has its cursor on "No"; the config of the installation itself (`config_save`) still carries them.
- **Back never lands on `screen_preset_save`** (`run_wizard`): there "No" returned to the summary and its errors. Do not
  rely on ESC alone for a way back — whiptail 0.52.24 ignores it. gum's ESC is 128, dialog's 255, "No" is 1.
- **`btrfs_root_on_subvolume()`** (`lib/utils.sh`) is the only question to ask about the root layout: `BTRFS_SUBVOLUMES`
  unset = default, explicitly empty = top level. `mount_filesystems` records an existing `@` in manual mode as `@:/`.
- **The chroot gets `config_save` output, not a copy of `CONFIG_FILE`** — the wizard writes that file before partitioning.
- **`rootflags` safety net appends a line** to `/etc/default/grub` instead of replacing `GRUB_CMDLINE_LINUX`, which
  carries the LUKS parameters.

#### Btrfs snapshots — snapper + grub-btrfs (issue #8)

Void pakietuje pod runit dokładnie to, co na innych dystrybucjach trzeba dłubać
ręcznie: `snapper` ma serwis `snapperd`, a **`grub-btrfs` ma serwis `grub-btrfs`**
z `grub-btrfsd` — watcherem inotify na `/.snapshots`, który sam regeneruje menu
GRUB (odpowiednik systemowego path unita). Harmonogram to `cronie` + run-parts
(`/etc/cron.hourly`, `/etc/cron.daily`), bo timerów systemd nie ma.

- **`create-config` kontra własny `@snapshots`.** `snapper create-config` upiera
  się przy stworzeniu WŁASNEGO subwoluminu `.snapshots` i przewraca się, gdy
  ścieżka jest punktem montowania. `_snapper_create_root_config()` robi standardowy
  taniec: odmontuj nasz `@snapshots` → `create-config` → skasuj subwolumin, który
  snapper właśnie zrobił → zamontuj nasz z powrotem. Bez tego snapshoty lądują
  na subwoluminie, którego fstab nie zna.
- **XBPS nie ma hooków transakcyjnych** (nie ma odpowiednika `snap-pac`), więc
  „snapshot przed aktualizacją" jest jawnym poleceniem `xbps-snapshot -Su`
  (`/usr/local/bin`), a nie udawaną automatyką.
- Retencja domyślnie 5 godzinnych / 7 dziennych / 2 tygodniowe / 1 miesięczny —
  ustawienia snappera z pudełka (10/10/10/10/10) zapychają mały SSD szybciej,
  niż ktokolwiek się spodziewa.
- `_snapper_set_option()` kotwiczy klucz (`^KEY=`), żeby `NUMBER_LIMIT` nie
  nadpisał `NUMBER_LIMIT_IMPORTANT`.

#### Standalone GRUB przy Secure Boot: stub, nie pełne menu

`_rebuild_grub_with_sbat()` (`lib/secureboot.sh`) wkompilowywał **pełny**
`/boot/grub/grub.cfg` do podpisanego standalone. Skutek: menu zamarza — każda
aktualizacja kernela (i każdy wpis snapshotu od grub-btrfs) przepisuje
**zewnętrzny** `grub.cfg`, którego taki obraz nigdy nie czyta. Nowe kernele
znikają z menu, a bez ręcznego rebuild+resign nie da się ich dodać.
Realny incydent na hoście z Gentoo: po bumpie kernela maszyna dalej bootowała
stary, mimo że nowy był widoczny w `grub.cfg` (`~/dotfiles/docs/grub-btrfs-standalone.md`).

Teraz embedowany jest **stub przekierowujący** (`_write_grub_redirect_stub`):
`search --fs-uuid` → `set prefix` → `configfile` na żywy plik na dysku. Config
nie musi być podpisany — shim weryfikuje binarkę GRUB i kernel, nie `grub.cfg`.
Trzy warianty ścieżki: `/@/boot/grub` dla btrfs (root na subwoluminie `@`),
`/boot/grub` dla ext4/xfs, a przy LUKS na początek dochodzi
`cryptomount -u <uuid-bez-myślników>`, bo bez odblokowania kontenera nie ma
czego przeszukiwać.

#### Wayland-only (issue #16)

`WAYLAND_ONLY=yes` ma znaczyć „na dysku nie ma `xorg-server`" — a to zależy od
**display managera**, nie od samego środowiska. Zweryfikowane w `void-packages`:

| Pakiet | Zależność od Xorg |
|---|---|
| `plasma-workspace` | tylko `xorg-server-xwayland` |
| `sddm` | `depends="dbus"` — zero X |
| `gnome-core`/`gnome-shell`/`gnome-session`/`mutter` | brak |
| **`gdm`** | **`xorg-server`** (twarda) |
| `xwayland-satellite` | `xorg-server-xwayland` |

Stąd dwie różne ścieżki:

- **KDE** — `xorg-minimal` → `xorg-server-xwayland`, a greeter SDDM przełączany na
  Wayland (`/etc/sddm.conf.d/10-wayland.conf`, `CompositorCommand=kwin_wayland`).
  Bez tego SDDM wystartowałby X-owy greeter i wciągnął `xorg-server` mimo wszystko.
- **GNOME** — GDM **musi** zniknąć, bo sam ciągnie `xorg-server`. Zastępuje go
  `greetd` + `tuigreet` (oba w oficjalnym repo, `vsv greetd` daje serwis runit,
  greeter chodzi jako `_greeter`). GNOME na Wayland działa bez GDM.

`verify_wayland_only()` po fazie extras sprawdza `xbps-query xorg-server` i mówi
wprost, gdy coś jednak go wciągnęło (`xbps-query -X xorg-server` wskaże co) —
cicha obietnica „bez Xorg", która i tak dowiozła Xorg, byłaby gorsza niż brak opcji.

#### LUKS (szyfrowanie roota)

Kontener tworzy `lib/disk.sh` (proces zewnętrzny — tam żyje hasło), a system
docelowy okablowuje `lib/luks.sh` (faza chroot, po kernelu a przed bootloaderem).

- **LUKS1, nie LUKS2** — GRUB obsługuje LUKS2 tylko z PBKDF2, nie z domyślnym
  Argon2i, a `/boot` leży na zaszyfrowanym roocie, więc GRUB **musi** otworzyć
  kontener. Stąd też `GRUB_ENABLE_CRYPTODISK=y`.
- **Hasło nigdy w argv ani w logu.** `disk_plan_add_secret_stdin()` oznacza wpis
  planu jako sekret: `disk_plan_show` pisze „(secret withheld)", a
  `disk_execute_plan` podaje hasło przez **zmienną środowiskową**, nie przez
  interpolację do `bash -c` (argv widzi każdy user, `/proc/PID/environ` tylko root).
  `cryptsetup ... --key-file -` czyta je ze stdin.
- **Hasła NIE ma w `CONFIG_VARS`** — `config_save` zapisałby je na dysk, co
  przekreśla sens szyfrowania. Skutek: `--resume` i `--install` z presetu pytają
  o nie ponownie (`luks_prompt_passphrase`).
- **Plan zawsze zakłada NOWY kontener** (void#45). Po nim i tak idzie `mkfs`, a nagłówek
  poprzedniego systemu pod tym samym adresem był otwierany nowym hasłem i instalacja padała
  po zapisaniu tablicy partycji. Istniejącej instalacji pilnuje nie plan, tylko `--resume`,
  które do planu nie dochodzi. Partycja `crypto_LUKS` albo LVM wymaga `ERASE`, także przy kasowaniu całego dysku.
- **Nazwa `/dev/mapper/cryptroot` niczego nie dowodzi** (void#46): może na niej leżeć inny dysk.
  `_refuse_busy_mapping` przerywa przed pierwszym zapisem, a `luks_open_for_resume` przyjmuje
  otwarte mapowanie tylko wtedy, gdy leży na `LUKS_PARTITION`. Inna nazwa: `LUKS_NAME=… ./install.sh`.
  Nazwa i ścieżki idą do `bash -c` jako argumenty, nazwa z cudzego `crypttab` przez `is_dm_name`.
- **Keyfile w initramfs** usuwa drugie pytanie o hasło (GRUB pyta, żeby odczytać
  `/boot`, initramfs pytałby ponownie o roota). Jest bezpieczny **tylko** dlatego,
  że initramfs leży na zaszyfrowanym roocie — `_luks_keyfile_is_safe()` odmawia,
  gdy `BOOT_PARTITION` jest ustawione (osobny, niezaszyfrowany `/boot`).
- **`rd.luks.key` musi się kończyć na `:/`** (void#53): dopiero to znaczy „klucz leży w initramfs”. Bez tego
  dracut zakłada regułę udev, która przy starcie montuje każde urządzenie blokowe, także cudze, w poszukiwaniu pliku.
- **Kolejność w planie jest krytyczna:** `luksFormat` → `luksOpen` → `mkfs`.
  mkfs przed otwarciem kontenera nadpisałby nagłówek LUKS.
- **TRIM na zaszyfrowanym roocie jest OPT-IN** (`LUKS_ALLOW_DISCARDS`, domyślnie
  `no`, ekran szyfrowania pyta z kursorem na „No"; na dysku obrotowym nie pyta
  wcale). dm-crypt nie przepuszcza discardu, dopóki mapping nie zostanie otwarty
  z `allow-discards` — bez tego cotygodniowy `fstrim` z `setup_periodic_trim()`
  nie przycina na tym dysku NICZEGO poza ESP. Włączenie kosztuje: discard ujawnia
  mapę zajętych bloków i pozwala wnioskować o typie systemu plików **przez**
  warstwę szyfrowania, i dlatego cryptsetup ma to domyślnie wyłączone. Decyzja
  jest jawna i widoczna w podsumowaniu przed fazą destrukcyjną.
  **Trzy pułapki dracuta, każda cicha** (zweryfikowane w źródle dracut-ng 112,
  czyli wersji, którą pakietuje Void — `modules.d/70crypt/`):
  1. **W polu opcji crypttab token brzmi `allow-discards`, NIE `discard`.**
     Pętla w `cryptroot-ask.sh` dopasowuje wyłącznie `noauto`, `swap`, `tmp`,
     `allow-discards` i `header=*`; systemd-owe `discard` wpada w `case` bez
     gałęzi i jest ignorowane **bez słowa błędu**.
  2. **`rd.luks.allow-discards=<uuid>` jest no-opem** — ten sam plik porównuje
     żądane UUID-y ze zmienną `$luksdev`, której nigdzie nie ustawia (upstreamowy
     bug), a ponieważ `getargs` zwróciło wartość, bezargumentowa gałąź `elif`
     też się nie wykona. Dlatego piszemy `rd.luks.allow-discards` **bez wartości**;
     zakres i tak ogranicza `rd.luks.uuid=<uuid>` z tego samego cmdline.
  3. **Void buduje GENERIC initramfs** (hook kernela woła gołe `dracut --force`,
     pakiet nie dokłada `conf.d` z `hostonly`), a moduł crypt kopiuje
     `/etc/crypttab` do obrazu tylko `if [[ $hostonly ]]` — stąd jawne
     `install_items+=" /etc/crypttab "` w `/etc/dracut.conf.d/10-luks.conf`.
  Wpięcia są cztery: crypttab (każdy boot), cmdline (gdy crypttab jednak nie
  trafi do obrazu), `--allow-discards` przy `cryptsetup luksOpen` w `lib/disk.sh`
  (mapping, na którym pracuje mkfs w trakcie instalacji) i odczyt z crypttab
  w `_infer_luks_from_installed()` — bez tego `--resume` przepisałby crypttab
  i po cichu cofnął wybór użytkownika (czyta OBIE pisownie, bo plik mógł
  powstać ręcznie). Wynik sprawdza `verify_luks_discards()` — tak jak
  `verify_wayland_only()` przy Wayland-only: cicha obietnica „TRIM działa",
  która i tak nie działa, jest gorsza niż brak opcji; przy niepowodzeniu
  zostaje `/root/POST-INSTALL-LUKS-TRIM.txt`.
  Prymityw `dialog_yesno` przyjmuje trzeci argument `defaultno` — Enter nie może
  włączyć czegoś takiego przypadkiem.
- **Klawiatura w initramfs.** Prompt na hasło leci z initramfs — na MacBookach
  z klawiaturą SPI działa tylko dzięki `force_drivers` z `lib/apple.sh`.
  Tryb `manual` nie jest wspierany (`validate_config` to blokuje).

#### Wi-Fi na live medium (issue #11)

`tui/wifi_config.sh` między `hw_detect` a `disk_select`. Pomija się sam, gdy `has_network`.
Hasło idzie do `wpa_passphrase` przez **stdin** (nigdy w argumencie — widoczne w `ps`; ten z live ISO z 02.2025 czyta tylko z terminala, więc dostaje go od `script`),
zapisywany jest tylko 64-hex PSK. Profil NetworkManagera ląduje w
`/tmp/void-installer-wifi.nmconnection`, `copy_installer_to_chroot()` przenosi go do
chroota, a `install_network_manager()` instaluje do `/etc/NetworkManager/system-connections`
— pierwszy boot wstaje online. Konieczne na sprzęcie bez portu Ethernet (MacBook 12").
Usługa `wpa_supplicant -M` nośnika trzyma kartę i runit ją przywraca, dlatego najpierw `sv down`. Profil ma `pmf=1`,
bo w sieci WPA2/WPA3 NetworkManager próbowałby WPA3, do którego sam klucz nie wystarcza. Nie ma go tam, gdzie skan
pokazuje samo WPA2 (`_wifi_is_wpa2_only`): taka sieć może wymagać chronionych ramek. Próba na udawanym routerze:
`tests/e2e/wifi.sh` (potrzebuje modułu `mac80211_hwsim`).
Nazwa sieci to bajty, które wybiera właściciel routera: `iw` pisze je jako `\xNN` (`_wifi_iw_names`), `nmcli` bez
`--escape no` dokłada `\` przed dwukropkiem, a znaki sterujące nie trafiają na ekran (`_wifi_printable`). Do
`wpa_supplicant` idzie szesnastkowo, do NetworkManagera jako lista bajtów. Bez sieci da się dokończyć konfigurację,
instalacja i tak pyta o nią w preflight. Ekran, który nie ma o co pytać, kończy się przez `nothing_to_ask`: przy cofaniu
cofa dalej, inaczej Wstecz się od niego odbija.

#### Pakiety Wayland w Void — pułapki nazw i repo

- **`Waybar`, nie `waybar`** — mała litera nie rozwiązuje się do niczego.
- **Hyprland nie istnieje w oficjalnym repo Void** (są tylko `hyprutils`,
  `hyprwayland-scanner`). `hyprland` (małą literą), `hyprpaper`, `hypridle`, `hyprlock` wymagają repo
  third-party — `_setup_hyprland_repo()` dodaje `mirror.black-hole.dev`, ale **tylko po
  sprawdzeniu, że repo odpowiada**: martwy wpis w `/etc/xbps.d/` sypie błędem przy każdym
  `xbps-install -S`, a osierocony pakiet blokuje aktualizację całego systemu przy podbiciu
  soname (XBPS jest all-or-nothing).
- **`-y` nie przyjmuje klucza nowego repozytorium:** xbps i tak pyta, a bez odpowiedzi odrzuca potem każdy pakiet
  („RSA signature is not valid”). Klucz publiczny jest więc w `data/hyprland-repo-key.plist`, a instalator nigdy nie
  odpowiada „y”: repozytorium z innym kluczem nie zostaje dodane. Zmiana klucza u źródła = nowy plik i `_HYPRLAND_REPO_KEY`.
- **Noctalii instalator nie zna** (decyzja z 31.12.2026): wersja 5 to inny program, a 4 nie działa na `quickshell`
  z repo Voida. Opcję ze starego presetu `config_load` pomija z ostrzeżeniem, a kreator mówi o niej w oknie.
- **niri jest w oficjalnym repo** (razem z `xwayland-satellite`, `fuzzel`, `mako`,
  `swaylock`, `swayidle`, `Waybar`) — `install_niri_ecosystem()` w `lib/desktop.sh`,
  opcja `niri-ecosystem` w ekranie 13. Sesja niri działa obok GNOME/GDM.
- **mango (`mangowc`) jest w oficjalnym repo** — `install_mango_ecosystem()` w `lib/desktop.sh`, opcja
  `mango-ecosystem` w ekranie 13. Ma wbudowany Xwayland (bez `xwayland-satellite`) i własne
  `mango-portals.conf` (ScreenCast przez wlr) — nie nadpisuj go jak przy niri. Sam nie zakłada magistrali
  D-Bus: sesja SDDM to `mango-dbus.desktop` z `dbus-run-session mango` (własna nazwa, żeby aktualizacja
  pakietu jej nie nadpisała), greetd mapuje `mango` tak samo w `_greetd_session_command`.
- **Sesje bez systemd (void#34, potwierdzone 30.10.2026 na żywym Voidzie):** na Voidzie nikt nie zakłada
  sesyjnej magistrali D-Bus. niri z pakietowego `niri.desktop` (`niri --session`) zawiesza się przy
  logowaniu (`dbus-update-activation-environment` → `dbus-launch --autolaunch` do Xwaylanda samego niri,
  który czeka na skrypt), a `niri-session` w pakiecie Voida nie istnieje. Dlatego każdy kompozytor ma
  własny `*-dbus.desktop` (`_write_dbus_session_file`), a niedziałające wpisy pakietów (`mango.desktop`,
  `niri.desktop`) znikają z SDDM przez `noextract` w `/etc/xbps.d/90-sesje-bez-dbus.conf`
  (`_hide_package_session`) — samo `rm` cofa najbliższa aktualizacja pakietu. Testy piszą pliki pod
  `SESSION_ROOT` (jak `SERVICE_ROOT` w `_enable_service`).
- **`~/.config` jako root:** `mkdir -p "${user_home}/.config/X"` + `chown -R` na liściu zostawiało samo
  `~/.config` z właścicielem root (Firefox odmawia profilu, wizard dotfiles nie zapisuje). Katalogi w domu
  użytkownika zakłada `_user_config_dir`, który oddaje użytkownikowi każdy nowo założony poziom; test pilnuje,
  że w `lib/desktop.sh` nie ma już gołego `mkdir -p "${user_home}…`.
- **Przy SDDM elogind startuje tylko przez D-Bus** (void#52): robi to `/etc/sv/sddm/run` z pakietu, zawsze przed
  usługą runit. Z obiema naraz `runsv` co sekundę uruchamiał drugą kopię („already running”, logi rotowały po 2 h),
  a wrapper usługi potrafił zamontować pusty tmpfs na `/run/user` zalogowanego (żaden pulpit nie wstawał).
  `_elogind_through_dbus` usługi nie włącza, a trzy montowania z `elogind.wrapper` robi `/etc/rc.local`: biegnie
  w etapie 2 przed usługami i musi być wykonywalny (`[ -x /etc/rc.local ]` w `/etc/runit/2`). Nie fstab (błąd
  montowania = emergency shell) i nie `sv/sddm/run` (plik pakietu). GDM i greetd nie budzą elogind w swoich `run`,
  tam zostaje usługa. Szczegóły: dotfiles `docs/void-elogind-run-user.md`.

#### Microsoft Surface support

`detect_surface()` in `lib/hardware.sh` — DMI detection via `sys_vendor="Microsoft Corporation"` + `product_name="Surface*"`. Sets `SURFACE_DETECTED=0/1` and `SURFACE_MODEL`.

When Surface detected, `tui/kernel_select.sh` offers 3 kernel options:
- `mainline` — standard Void binary kernel (default, good upstream Surface support)
- `lts` — LTS binary kernel
- `surface-patched` — compiled from source with linux-surface patches (~30-60 min)

`_kernel_install_surface_patched()` in `lib/kernel.sh`:
1. Installs standard kernel as fallback
2. Downloads matching kernel source from kernel.org
3. Clones `https://github.com/linux-surface/linux-surface.git`
4. Applies patches from `patches/X.Y/` (dry-run first, skips failures)
5. Copies Void kernel config as base, runs `make olddefconfig`
6. Builds kernel with `-surface` extraversion
7. Installs modules, kernel, generates initramfs with dracut

`install_surface_tools()` in `lib/xbps.sh` — builds iptsd (Intel Precise Touch & Stylus daemon) from source (not in Void repos). Creates runit service at `/etc/sv/iptsd/`. Visible in extra_packages checklist when `SURFACE_DETECTED=1`.

#### WWAN: Intel XMM7360 / Fibocom L850-GL (dotfiles#392)

ModemManager 1.24.2 z repo Voida nie obsługuje tego modemu, obsługa jest dotąd tylko na `main`.
Dlatego `install_wwan_tools` przy 8086:7360 instaluje pakiet z `data/modemmanager/`, zbudowany
z `srcpkgs/ModemManager` (budowanie, nowszy commit, powrót do 1.24.2: `srcpkgs/README.md`).

- Wersja `1.25.95.<data commita>` leży między 1.24.2 a 1.26.0: bez `hold`, wydanie z Voida zastąpi go samo.
- `xbps-install -yu`, nie `-y`: `libmm-glib` 1.24.2 jest już w systemie, bo wciągają go KDE i NetworkManager.
- Gdy pakiet nie wejdzie (Void podbił soname), zostaje 1.24.2, a brak LTE trafia do `SKIPPED_LOG`.
- FCC unlock jest wyłączony, póki nie ma dowiązania w `/etc/ModemManager/fcc-unlock.d/`; skrypt woła `xxd`.
- Reguła udev `power/control=on` kosztuje baterię; wypadnie, jeśli test na T490s pokaże, że modem
  wraca po uśpieniu bez niej.

#### Secure Boot (MOK/shim)

`lib/secureboot.sh` — Secure Boot via MOK (Machine Owner Key) approach. Shim downloaded from Fedora (signed by Microsoft UEFI CA). No `shim` package in Void repos.

`secureboot_setup()` flow:
1. Install `sbsigntool` + `openssl` from XBPS
2. Generate MOK key pair: `/root/secureboot/MOK.{priv,der,pem}` (RSA 2048, 36500 days)
3. Sign all `/boot/vmlinuz-*` kernels with `sbsign`
4. Download `shimx64.efi` + `mmx64.efi` from Fedora koji RPM, extract with `bsdtar`
5. Copy to `/boot/efi/EFI/Void/`, sign GRUB with MOK key
6. Create EFI boot entry "Void (Secure Boot)" → `\EFI\Void\shimx64.efi`
7. Try `mokutil --import` for enrollment (optional, mokutil may not be available)
8. Copy `MOK.der` to ESP as fallback for manual MokManager enrollment
9. Create kernel signing hook at `/etc/kernel.d/post-install/20-secureboot-sign`

Boot chain: `Firmware → shimx64.efi (Microsoft-signed) → grubx64.efi (MOK-signed) → vmlinuz (MOK-signed)`

MOK enrollment password: `void`. At first boot, MokManager appears → "Enroll MOK" → password: `void`.

TUI screen `tui/secureboot_config.sh` — shown only on EFI systems, after kernel_select. Yes/no dialog explaining MOK process. Different message based on current Secure Boot state.

Checkpoint: `secureboot` — runs after `bootloader`, before `swap_setup`.

#### /etc/rc.conf for hostname and keymap

Void uses `/etc/rc.conf` for system-wide settings. The installer writes:
- `KEYMAP="<keymap>"` — console keymap
- Also writes `/etc/vconsole.conf` for compatibility
- Hostname goes to `/etc/hostname` (standard) + `/etc/hosts`
- `/etc/rc.conf` may also contain `HOSTNAME=` and `TIMEZONE=` (used by config inference)

#### /etc/default/libc-locales for locale

Void glibc generates locales via `/etc/default/libc-locales`:
1. Uncomment desired locale (e.g. `pl_PL.UTF-8 UTF-8`)
2. Always enable `en_US.UTF-8` as fallback
3. Run `xbps-reconfigure -f glibc-locales` to generate
4. Write `LANG=<locale>` to `/etc/locale.conf`

#### grub-x86_64-efi package name

Void's GRUB package for EFI is `grub-x86_64-efi` (not `grub` or `grub2`). The installer also installs `efibootmgr` and optionally `os-prober` for dual-boot.

#### zramen for zram swap

Void uses `zramen` package (not `zram-generator` or `zram-init` from other distros). It provides a runit service that creates zram devices at boot. Enable with: `ln -sf /etc/sv/zramen /var/service/zramen`. The service reads only `/etc/sv/zramen/conf`; `_zram_use_zstd()` sets `zstd` there (default lz4) and leaves the size at 25% of RAM.

#### Kernel packages

Two kernel flavors are available:
- `linux` + `linux-headers` — mainline kernel (default, rolling)
- `linux-lts` + `linux-lts-headers` — LTS kernel (stable)

Firmware is installed via `linux-firmware`, `linux-firmware-amd`, `linux-firmware-intel`, `linux-firmware-nvidia`. Intel microcode is installed as `intel-ucode` (not `intel-microcode`). AMD microcode is bundled in `linux-firmware`.

#### GPU drivers

| GPU | Packages | Notes |
|---|---|---|
| NVIDIA | `nvidia` (from nonfree) | Requires nonfree repo, DRM KMS configured via modprobe.d |
| AMD | `mesa-dri vulkan-loader mesa-vulkan-radeon` | Open source mesa stack |
| Intel | `mesa-dri vulkan-loader mesa-vulkan-intel intel-video-accel` | Open source mesa + VA-API |
| none, unknown | `mesa-dri` | Software rendering; without it the SDDM greeter exits and leaves a black screen (void#38) |

NVIDIA DRM KMS is configured via `/etc/modprobe.d/nvidia.conf` with `options nvidia_drm modeset=1 fbdev=1`. Module loading is configured in `/etc/modules-load.d/nvidia.conf`.

#### ROOTFS (not stage3)

Void uses ROOTFS tarballs (not stage3 like Gentoo). Published at `https://repo-default.voidlinux.org/live/current/`. Verification uses SHA256 (from `sha256sum.txt`), not GPG-signed DIGESTS.

### Two-phase disk operations

1. `disk_plan_auto()` / `disk_plan_dualboot()` — builds `DISK_ACTIONS[]` + `DISK_STDIN[]`
2. `disk_execute_plan()` — iterates and executes via `try` (stdin piped for sfdisk)

Partitioning uses `sfdisk` (util-linux) — atomic stdin script instead of sequential calls. A single `sfdisk` command creates the GPT label + all partitions at once. `disk_plan_add_stdin()` stores stdin data in `DISK_STDIN[]` (parallel array to `DISK_ACTIONS[]`).

### Checkpoints

`checkpoint_set "name"` creates a file in `$CHECKPOINT_DIR`. `checkpoint_reached "name"` checks for it. After mounting the target disk, `checkpoint_migrate_to_target()` moves checkpoints from `/tmp` to `${MOUNTPOINT}/tmp/void-installer-checkpoints/` — they disappear automatically when the disk is reformatted.

Resume after crash: `screen_progress()` checks for existing checkpoints and asks the user whether to resume. `checkpoint_validate()` verifies phase artifacts (e.g. whether ROOTFS is extracted, whether kernel is installed) — invalid checkpoints are removed.

**In the chroot `CHECKPOINT_DIR` is `CHECKPOINT_DIR_SUFFIX`** (void#36). The exported value carries the host's path; used
inside, the checkpoints went to `/mnt/void/mnt/void/tmp/…`, where the outer process never saw them. A checkpoint found
invalid is removed from the copy `--resume` works on AND from the disk, or it comes back with `checkpoint_migrate_to_target`.

**After a power cut a file can be there by name only** (void#51). `checkpoint_set` syncs, so everything up to the last
checkpoint is whole; what came later may be empty. xbps does not notice: a damaged package is "already installed" (code 0),
an empty file in `/etc` is taken for the user's own and kept even by a package only about to be installed, and
`xbps-pkgdb -a` says nothing about it. Two answers, depending on where it stopped:

- **Before `xbps_update` is finished: from the ROOTFS again.** `rootfs_forget_update` removes what the phase has written
  (by ctime, newer than the `rootfs_extract` checkpoint, in `/etc`, `/usr`, `/boot` and the xbps directories), then the
  tarball is unpacked over the rest. It therefore stays on the disk until the update is done (`rootfs_remove_tarball`).
  Whether that point is behind us is one question, `xbps_update_done`; past it nothing is ever unpacked over the system.
- **Later: `xbps_repair_interrupted`** at every new entry to the chroot. Empty files in `/etc` newer than the last checkpoint
  go and their packages are reinstalled, the system is updated (the repository may have moved on since), and
  `xbps-install -f` mends what `xbps-pkgdb -a` finds damaged. What decides is the ctime of the damaged FILE: one changed
  before the last checkpoint is a setting of a finished step (zramen, a hidden session file) and is left alone.
- **`finalize` is written before anything is cleaned up.** `system_finalize` used to clear the checkpoints first; once they
  were in the right place, a crash at that moment left a finished system that the next run offered to format.
- **What is cleaned up are two configs with password hashes**: `CONFIG_ON_TARGET`, and the one in the copy of the installer
  the chroot runs from (`CHROOT_INSTALLER_DIR`). The whole copy goes: under the tmpfs on `/tmp` nobody would see it stayed.

`tests/e2e/xbps-repair.sh` runs both against the real xbps in Docker (a few minutes, no root on the host).

**`--resume` mode** (`lib/resume.sh`): `try_resume_from_disk()` scans partitions (ext4/xfs/btrfs, for btrfs `subvol=@` first) looking for checkpoints and config; when nothing is found it asks for the passphrase of closed LUKS containers and looks inside; with several interrupted installations, or one next to a closed container, it asks which (unattended: takes the visible one). Returns: 0 = config + checkpoints, 1 = only checkpoints, 2 = nothing found, 3 = no answer, the reason in `RESUME_PROBLEM` (a container stayed locked, its name is taken, nothing was chosen, a partition cannot be mounted). `with_installed_root` returns 32 when mounting fails, so that "cannot look" is never told as "nothing there" (`RESUME_UNREADABLE`). 2 and 3 end with a message and never open the wizard. What is copied off the disk lives in a private directory (`_RESUME_DIR`) deleted on exit: under the usual names in `/tmp` it outlived a refused resume, and the next run took it for its own progress. `_save_config_to_target()` in `tui/progress.sh` saves config to the target disk after the partitioning phase.

**`--resume` never partitions or formats** (void#44). `_KEEP_DISK=1` makes the disks phase mount only; a disk that cannot be unlocked or mounted ends the run (`_require_kept_disk`) instead of invalidating the checkpoints. Outside `--resume` only an installation still mounted at `MOUNTPOINT` from this session counts, and only when it is on the partition or disk chosen now (`_adopt_mounted_progress`); one from another disk is neither asked about nor touched, and a finished system is not progress: the wizard goes on (ERASE was typed there), `--install` stops, because a connection lost at the very end leaves a finished system mounted. The manual scheme formats nothing, so `_refuse_used_root` stops it on a partition that has checkpoints of ours: they would count as done. Rules that go with it:

- **Device names in the recovered config are from another boot.** `rebase_on_found_partition()` recomputes them from the partition the data was found on. Same disk: by partition number. Another disk (ESP or swap in dual-boot): only by UUID, from fstab or `ESP_UUID`/`SWAP_UUID`; no UUID, or two partitions with it, means stop, and so do a config and an fstab that name different ESPs. `ROOT_UUID` says whose config it is, and when it is there nothing else does: found on another filesystem the config is ignored, a root under a new name (`/dev/md127`, a container opened by hand) is recognised by it, and a matching partition number does not excuse another UUID.
- **A finished installation keeps its checkpoints on disk** (`/tmp` there is hidden under tmpfs), so `chroot` or `finalize` among them means "not resumable". Neither is `preflight` alone, nor the partition mounted at `/`.
- **The wizard opened by `--resume`** (config lost or incomplete): the same disk means going on, with no question about the scheme and with filesystem, subvolumes and LUKS read from the disk (`resume_keep_layout`); what was known before the first screen is remembered (`resume_remember`), so a preset cannot replace it. An ESP named in fstab but not connected is not replaced by another one. What the disk does not say is asked or offered, never dropped: a btrfs subvolume outside the default layout, a swap partition the auto scheme has made (next to another system only after a "yes"). Subvolumes are listed parents first (`_btrfs_parents_first`, also for a layout typed in for a new installation): that is the order they are mounted in, here and by fstab. Another disk means a new installation (`resume_abandon`): `MODE=full`, the old root unmounted, its checkpoints left on the old disk (void#48).
- **Another system on the disk of the root means dual-boot** (`scheme_from_neighbours`), also when the ESP is on the same disk. Without a config the systems are looked for again; GRUB lists them only with `ESP_REUSE` or `*_DETECTED` set.
- **`mount_filesystems` refuses a foreign root** already mounted at `MOUNTPOINT`, and `disk_execute_plan` unmounts leftovers first (`release_mountpoint`).

**Config inference (rc=1)**: When `--resume` finds checkpoints but no config, `infer_config_from_partition()` in `lib/utils.sh` reads configuration from files on the target partition:
- `/etc/fstab` — partitions, filesystem, swap
- `/etc/xbps.d/*.conf` — mirror URL, nonfree repo
- `/etc/rc.conf` — hostname, keymap, timezone
- `/etc/hostname` — hostname (fallback)
- `/etc/timezone` or `/etc/localtime` symlink — timezone (fallback)
- `/etc/default/libc-locales` — locale
- `/etc/vconsole.conf` — keymap (fallback)
- `/var/db/xbps/.linux-lts-*` or `.linux-*` — kernel type
- `/etc/sv/zramen`, `/var/service/zramen` — zram swap detection
- `/var/swapfile` — swap file detection; no swap at all means `none` only after the `swap_setup` phase, before it `SWAP_TYPE` stays unset

Returns 0 if sufficient (ROOT_PARTITION, ESP_PARTITION, FILESYSTEM, TARGET_DISK), 1 if not — then the wizard is launched with pre-filled values. Tests stub commands (`mount`, `findmnt`, `lsblk`, `blkid`), never installer functions: a test branch in the code used to skip the mounting and hid void#36.

### Function `try`

`try "description" command args...` — on failure displays a Retry/Shell/Continue/Log/Abort menu. Every command that can fail MUST go through `try`.

Two modes of operation:
- **Normal**: command output goes to log file (silent). Dialog UI for recovery menu.
- **`LIVE_OUTPUT=1`**: command output goes to `tee` (terminal + log). Set during chroot phase.

When `dialog` is not available (e.g. inside fresh chroot), `try()` uses a simple text menu: `(r)etry | (s)hell | (c)ontinue | (a)bort`.

### gum TUI backend

Third TUI backend alongside `dialog` and `whiptail`. Static binary bundled in repo as `data/gum.tar.gz` (gum v0.17.0, ~4.5 MB). Zero network dependencies.

- `_extract_bundled_gum()` extracts to a new `mktemp -d` directory of this run, verifies `gum --version`; `remove_bundled_gum` deletes it on exit. Never a fixed path under `/tmp`: root would run what another user put there
- It is called by the shell function `gum()`, `PATH` stays as it was: anybody can read the name of the directory, and in the chroot or once it is deleted that name is free, so a directory made under it would come first for every command
- Detection priority: gum > dialog > whiptail. Opt-out: `GUM_BACKEND=0`
- Desc→tag mapping via parallel arrays (gum 0.17.0 `--label-delimiter` is broken)
- Phantom ESC detection: `EPOCHREALTIME` with 150ms threshold, 3 retries then text fallback
- Terminal response handling: `COLORFGBG="15;0"`, `stty -echo`, `_gum_drain_tty()`
- **`_gum_ask` is the only place that starts gum to ask something** (void#54). A terminal in its normal mode turns
  Enter into a line feed: pressed before gum took the terminal over, it waited as Ctrl+J, "down" to `gum choose`, and
  the next Enter confirmed the wrong item. `_gum_ask` runs `stty -icrnl` before the drain and puts the state back after
  every answer, Esc and failure; `restore_terminal` in the exit trap does it for Ctrl-C. Leaving `-icrnl` on would hang
  the plain prompts (`read -r` never sees an end of line). An answer within 300 ms of
  gum's start (measured with `gum --version`, it depends on the load) shows the window again, at most twice.

### Hybrid GPU & ASUS ROG detection

`detect_gpu()` scans ALL GPUs from `lspci -nn` (not just `head -1`). Classification:
- NVIDIA = always dGPU; Intel = always iGPU; AMD — if NVIDIA also present then iGPU, otherwise single
- PCI slot heuristic: bus `00` = iGPU, `01+` = dGPU
- When 2 GPUs: `HYBRID_GPU=yes`, `IGPU_*`, `DGPU_*` set, `GPU_VENDOR`=dGPU vendor
- `GPU_DRIVER` via `get_hybrid_gpu_recommendation()` in `data/gpu_database.sh`

ASUS ROG detection: `detect_asus_rog()` — DMI sysfs. Sets `ASUS_ROG_DETECTED=0/1`.

### Peripheral detection

6 detection functions in `lib/hardware.sh`, called from `detect_all_hardware()`:
- `detect_bluetooth()` — `/sys/class/bluetooth/hci*`
- `detect_fingerprint()` — USB vendor IDs (06cb, 27c6, 147e, 138a, 04f3) from `/sys/bus/usb`, not `lsusb`, which the live medium may lack
- `detect_thunderbolt()` — sysfs + lspci
- `detect_sensors()` — IIO sysfs
- `detect_webcam()` — `/sys/class/video4linux/video*/name`
- `detect_wwan()` — `lspci -nnd 8086:7360`

Opt-in in `tui/extra_packages.sh` checklist (visible only when detected):
- Fingerprint → fprintd, Thunderbolt → bolt, IIO sensors → iio-sensor-proxy, WWAN → ModemManager
- Pairs "detected → chosen" are in `HW_TOOLS` (`lib/constants.sh`). A preset's answer counts only when its machine had the
  hardware (`preset_import`); `settle_hw_tools` after the detection gives the rest what Enter on the screen gives, because
  the jump to the summary does not show that screen. "no" is only ever somebody's answer: hardware that is not here
  leaves the variable unset
- Bluetooth → auto-installed with desktop (`_install_bluetooth()` in `lib/desktop.sh`)

### Partition shrink wizard

When dual-boot selected and not enough free space, `_shrink_wizard()` in `tui/disk_select.sh` offers to shrink an existing partition:
- Supported: NTFS (ntfsresize), ext4 (resize2fs), btrfs (btrfs filesystem resize)
- Safety: 1 GiB margin, minimum VOID_MIN_SIZE_MIB (10 GiB)
- Only a partition of the chosen disk (`_partition_number`): `vg-root2` and `/dev/md2` end in a digit too, and the entry cut off in the table would be that of partition 2
- The live medium has no `ntfsresize`: the wizard (`get_shrink_tool`) and preflight (`ensure_live_tools`) install `ntfs-3g`. What cannot be installed is said, not left out in silence
- A failed action of the shrinking cannot be skipped (`DISK_CRITICAL`, `TRY_NO_CONTINUE=1` in `try`), others can, they may have been done by hand in the shell of the same menu; and the filesystem has to be named: cutting the entry in the table after a filesystem that did not shrink cuts off data. For the same reason its size is read back after every resize, and btrfs is told which device (`<devid>:<size>`): without a number it resizes its first one, which can be on another disk
- Helpers in `lib/disk.sh`: `disk_get_free_space_mib()`, `disk_get_partition_size_mib()`, `disk_get_partition_used_mib()`, `disk_can_shrink_fstype()`, `disk_plan_shrink()`

### Config validation

`validate_config()` in `lib/config.sh` — validates config BEFORE install.
Checks: required variables, enum values (KERNEL_TYPE ∈ {mainline, lts, surface-patched},
FILESYSTEM ∈ {ext4, btrfs, xfs}), hostname RFC 1123, block device existence, cross-field
consistency.

Two callers, and the second one is the one that matters: `screen_summary()`, and
`validate_config_gate()` as the FIRST statement of `screen_progress()`. Until the
gate landed, `--install` (config file straight to `screen_progress`) and the inferred
`--resume` path reached the destructive phases with NOTHING checked (Forgejo #27).
Non-interactively the gate dies; interactively it lists the errors and offers the
wizard — the friendlier answer mid-recovery.

Three things about it are load-bearing, each one a bug that reached `main` first:

- **The gate runs BEFORE the LUKS container is unlocked**, because unlocking prompts
  for a passphrase and touches the disk. So `/dev/mapper/<name>` cannot exist yet, and
  testing it with `-b` turned every dual-boot+LUKS resume into a dead end. The raw
  `LUKS_PARTITION` underneath is checked instead — it exists regardless of the
  container's state, so a typo in a hand-edited preset is still caught.
- **`LUKS_PARTITION` is assigned by `disk_plan_auto`/`disk_plan_dualboot`**, which run
  from `disk_execute_plan` — after every caller of `validate_config`, the summary screen
  included. Demanding it unconditionally rejected every fresh encrypted install AT THE
  SUMMARY, with no way forward but hand-editing the config. The check now keys on
  `ROOT_PARTITION` pointing at a mapper node, which proves the plan already ran.
- **Relaxation keys on the CHECKPOINT, not on `MODE`** (`_validate_phase_pending`). A
  field is demanded only while the phase consuming it is still ahead: accounts until
  `users`, `GPU_VENDOR` until `desktop`, and so on. Keying on `MODE=resume` alone was
  wrong in both directions — it waived account fields for a resume that crashed BEFORE
  the users phase (a system nobody can log into), and it still demanded `GPU_VENDOR`,
  which has no `_infer_*` at all, so every inferred resume was blocked. The gate
  re-runs `detect_gpu()` for that one instead: same machine, reads only lspci/sysfs.

## Running tests

```bash
bash tests/test_config.sh        # Config round-trip
bash tests/test_hardware.sh      # GPU database
bash tests/test_disk.sh          # Disk planning dry-run with sfdisk
bash tests/test_checkpoint.sh    # Checkpoint validate + migrate
bash tests/test_untouched.sh     # Looking at other systems' partitions writes nothing (void#56)
bash tests/test_resume.sh        # Resume: scan, LUKS, device names of this boot, wizard
bash tests/test_progress.sh      # When the disk may be partitioned and when never
bash tests/test_interrupted.sh    # Packages after a power cut in a later phase (stubs with real xbps messages)
bash tests/test_install.sh       # install.sh itself: traps, dry run, chroot arguments; void#47
bash tests/test_second_run.sh    # A second installer next to a running one: refused, --help and --dry-run change nothing
bash tests/test_multiboot.sh     # Multi-boot OS detection + serialization
bash tests/test_infer_config.sh  # Config inference from installed system
bash tests/test_validate.sh      # validate_config() — pre-install safety gate
bash tests/test_shrink.sh        # Shrink planning + safety gate (destructive path)
bash tests/test_dualboot_partition.sh # Dual-boot: only the partition sfdisk created gets formatted (image file)
bash tests/test_apple.sh         # Apple/macOS detection + GPT GUID + config plumbing
bash tests/test_phase_order.sh   # Structural guards: phase order, resume, rootflags, package names
bash tests/test_luks.sh          # LUKS planning, secret handling, validation gates
bash tests/test_wayland.sh       # Wayland-only: package swaps, greetd, verification
bash tests/test_snapper.sh       # Snapshots + GRUB redirect stub (Secure Boot)
bash tests/test_hybrid_gpu.sh    # GPU classification, hybrid setups, NVIDIA generations
bash tests/test_peripherals.sh   # Peripheral opt-ins, resume recovery, Flatpak wiring
bash tests/test_system.sh        # Service enablement, sudo drop-in, chroot leftovers
bash tests/test_live_iso.sh       # Live ISO xbps/tools, gum preselection (real gum in a pty)
bash tests/test_gum_keys.sh       # Enter pressed before a gum window is there; terminal restored on every way out
bash tests/test_secrets.sh        # Password hashes: not in the log, not in argv; log and preset 0600
bash tests/test_preflight.sh     # A network that drops ping, nameservers, windows without a terminal
bash tests/test_wifi.sh          # Wi-Fi screen: passphrase from a terminal, whose card, profile without WPA3
bash tests/test_efi_entry.sh     # The firmware entry points to this partition
bash tests/test_preset_wizard.sh  # Preset skip, way back, package list, GECOS, btrfs layouts, GRUB rootflags
bash tests/shellcheck.sh         # Static analysis / lint (needs shellcheck)
```

All tests are standalone — they do not require root or hardware. They use `DRY_RUN=1` and `NON_INTERACTIVE=1`. The full suite is 30 functional files (2100 assertions) + `shellcheck.sh` (lints all 86 `.sh` files; needs `shellcheck` installed).

Real disks only in a virtual machine: `tests/e2e/vm.sh` (QEMU, live ISO, any number of disks; their order decides who is `/dev/vda`).

```bash
tests/e2e/vm.sh setup; for d in target:12 other:4 shared:14; do tests/e2e/vm.sh new ${d%:*} ${d#*:}; done
tests/e2e/vm.sh live target other shared && tests/e2e/vm.sh upload
tests/e2e/vm.sh ssh bash /root/void/tests/e2e/guest.sh other     # somebody else's system on "other"
tests/e2e/vm.sh ssh bash /root/void/tests/e2e/guest.sh look      # void#56: checksums of ext4, xfs, btrfs, ntfs after a look
tests/e2e/vm.sh ssh bash /root/void/tests/e2e/guest.sh steps     # void#44-#48, #55 step by step
tests/e2e/two-disks.sh ext4      # whole installer, power cut, disks swapped, --resume (also: xfs, luks)
tests/e2e/wifi.sh                # Wi-Fi screen against a simulated access point (HWSIM=<module>)
tests/e2e/luks-boot.sh           # encrypted install up to GRUB, then cold starts from the disk (void#53)
```

`tests/e2e/screen.py` types on the keyboard of the machine and takes pictures of its screen (boot loader, login screen).
On a host without systemd QEMU runs in a Docker container: `tests/e2e/vm.sh image` once.
Nothing to install, no membership in the `kvm` group. `VM_DIR`, `VM_NAME` and `SSH_PORT` keep machines of several sessions apart.

## Known patterns and pitfalls

### Fixes ported from the Gentoo installer (each one cost a real machine)

- **Resume must never blind-reformat.** A missing `disks` checkpoint does NOT mean
  an empty disk — checkpoint migration glitches, `checkpoint_validate` pruning or
  an aborted re-run can drop it while a complete install sits on the partition.
  So `--resume` never runs `disk_execute_plan` at all (`_KEEP_DISK`, see
  "Checkpoints"). In Gentoo this nearly wiped a built system twice.
- **The rescue console needs a readable font.** `CONSOLE_FONT` (empty = unchanged) writes
  `FONT=` into `/etc/rc.conf` next to `KEYMAP`, installing `terminus-font` on demand.
  The stock VGA face is unreadable on a 4K/Retina panel — which is exactly the screen
  you land on when the graphical session will not start. `suggest_console_font()`
  (`lib/hardware.sh`) scales the proposal off the internal panel's LONGEST EDGE and
  falls back to a guess on `APPLE_DETECTED`. Longest edge, not width: UMPCs ship
  natively PORTRAIT panels (1200x1920), so judging by width called the densest display
  we support low-resolution and left it with the stock font; below 1920px it suggests nothing rather
  than pull in a package for no gain. The TUI list is hard-coded on purpose (the live
  medium cannot enumerate the TARGET's `/usr/share/kbd/consolefonts`), so the name is
  validated in the chroot and skipped with a warning if absent — a `FONT=` pointing at
  a missing face leaves the console broken, i.e. the failure this exists to prevent.
- **runit has no `fstrim.timer`, so nothing trimmed SSDs at all.** `setup_periodic_trim()`
  (`lib/system.sh`) writes `/etc/cron.weekly/fstrim` (`fstrim -av`, mode 0755) when the
  target disk is non-rotational. Chosen over `discard=async` in the mount options: one
  script covers btrfs/ext4/xfs instead of btrfs only, and a weekly batch cannot stall
  I/O the way continuous discard does on cheap SSDs. An UNKNOWN device (dm/md/virtio,
  no `queue/rotational`) is treated as non-rotational on purpose — `fstrim -av` skips
  what cannot discard, so scheduling costs nothing while skipping would silently drop
  TRIM on exactly the unusual storage stacks. `cronie` moved out of `snapper_setup` into
  the shared `_ensure_cronie()`: it used to arrive only with snapshots, so an install
  without them had no scheduler at all. On a LUKS install the job is still written but
  WARNS that it will not trim the encrypted root — dm-crypt drops discard unless
  crypttab carries `discard`, and that default is upstream's SECURITY choice (discard
  leaks the used-block map through the encryption layer), not ours to flip silently
  from a commit about a cron job. `/etc/cron.weekly` on Void runs through ANACRON, whose
  `0anacron` skips everything ON BATTERY unless `ANACRON_RUN_ON_BATTERY_POWER=yes` — and
  Void ships that line commented out, so on a laptop installer the job would never fire.
  `_anacron_allow_on_battery()` opens that gate (it also un-blocks the daily snapper
  cleanup, which wants it for the same reason). `_ensure_cronie()` detects the package by
  `/etc/sv/cronie`, NOT by `command -v crond`: Void ships the daemon as `cronie-crond` and
  creates `crond` via xbps-alternatives at configure time. `setup_periodic_trim` is called
  LAST in the fstab phase because it is the only network step there — an abort before
  `generate_fstab`/`luks_configure_system` would leave the target unbootable for the sake
  of a maintenance job.
- **A BitLocker partition is an INVISIBLE Windows install.** Windows 11 24H2
  encrypts by default on consumer machines, and an encrypted volume cannot be
  mounted and has no readable `/Windows/System32` — so `_detect_ntfs_on_partition()`
  never flagged it and a disk holding an entire Windows install showed up as empty:
  no warning, no `ERASE` prompt. `detect_bitlocker()` (`lib/hardware.sh`) runs
  BEFORE the probe loop and marks those partitions, which also skips them (they
  cannot be probed). Two detection paths on purpose: `blkid`/`lsblk` `FSTYPE=BitLocker`,
  and — when libblkid is older than util-linux 2.30 and reports NO fstype at all —
  the `-FVE-FS-` volume signature at offset 3, read straight from the header. The
  flag is serialized, so a resumed install does not forget the disk is encrypted,
  and the shrink wizard says what to do in Windows instead of "unsupported
  filesystem" (`bitlocker_fstype_is_encrypted()`, mirroring `apple_fstype_is_macos()`).
  State is RESET on every scan, not inherited: the variables are in CONFIG_VARS,
  so a stale path arrives from a preset before detection runs — and the probe loop
  skips whatever is listed, which would hide a real OS and downgrade the ERASE gate.
  The signature read is restricted to `TYPE=part` and wrapped in a timeout, because
  a raw LBA0 read from an optical drive with a damaged disc stalls hardware detection
  for tens of seconds with nothing on screen.
  Both shrink gates consult BITLOCKER_PARTITIONS, not the fstype string: an
  encrypted volume can report itself as plain `ntfs`, and that is precisely the
  case the signature check exists for — so a gate keyed on fstype would hand
  ciphertext to ntfsresize. The second gate sits in disk_plan_shrink because that
  path is reachable from a hand-edited preset or an inferred --resume config,
  with the wizard never running.
  Same class of bug as macOS being invisible before APFS detection landed.
- **`users` runs BEFORE `kernel`/`desktop`.** Those are the longest, most
  failure-prone phases; with `users` last, a desktop failure left root with the
  ROOTFS's locked `*` password and no user account — nothing could log in. An
  empty `ROOT_PASSWORD_HASH` now warns loudly. Bonus: `/etc/skel` configs written
  by the desktop phase can be copied into a real home directory.
- **btrfs subvolumes mount on the resume path too.** Mounting `@home` used to sit
  inside the "root not yet mounted" branch, so a resumed `users` phase ran with
  `@home` unmounted: `useradd -m` wrote the home into `@`, and at boot fstab
  mounted an empty `@home` over it (login bounced back to the greeter).
  `mount_filesystems()` is now idempotent per mount (`mountpoint -q` guards).
- **Never hardcode `rootflags=subvol=@`.** GRUB's `10_linux` detects the mounted
  subvolume and injects it, so setting it in `GRUB_CMDLINE_LINUX` duplicates the
  option. A safety net after `grub-mkconfig` adds it only if `grub.cfg` lacks it.
- **Apple firmware drops NVRAM boot entries.** On `APPLE_DETECTED` the removable
  path (`EFI/BOOT/BOOTX64.EFI`) is the PRIMARY `grub-install`; the named entry is
  best-effort (`|| true`) so an `efibootmgr` failure on a Mac does not drop the
  user into the `try()` recovery menu.
- **Logs and skipped steps must survive.** The chroot phase logs to
  `/var/log/void-installer.log` (append across resumes) because `/tmp` is tmpfs
  and vanished exactly when a post-mortem was needed. `try()`'s "continue" choice
  appends to `SKIPPED_LOG` and `run_post_install` surfaces it — otherwise an
  incomplete install looks complete.
- **GPU classification is by vendor composition, not PCI bus.** Modern AMD APU
  iGPUs sit on a high bus (`c1:`/`64:`), never `00`, so the old heuristic
  misclassified AMD-iGPU + NVIDIA-dGPU laptops and lost hybrid/PRIME.
- **Laptop power management** (`install_power_management()`, battery-gated):
  `power-profiles-daemon` is what the GNOME/KDE power applet talks to — without it
  the desktop shows no profiles at all — plus `thermald` on Intel, which matters
  most on fanless machines.
- **Wi-Fi backend follows the live medium.** `tui/wifi_config.sh` uses nmcli when
  NetworkManager runs (every desktop-flavour Void ISO) and wpa_supplicant+dhcpcd
  otherwise. Starting a hand-rolled wpa_supplicant next to NM breaks the link
  rather than creating it. Either way only the derived 64-hex PSK is written,
  via one shared keyfile writer, and `base-system`/`linux-base` guarantee `iw`,
  `wpa_supplicant`, `dhcpcd` and `linux-firmware-network` are present.

- **The live ISO's xbps is older than the repo and refuses EVERY install** ("The 'xbps' package
  must be updated") until `xbps-install -Syu xbps` runs once. `ensure_live_tools()` does it in
  preflight, through `try` — the old `|| true` hid the failure until ROOTFS download. The same
  line precedes the first package in every README recipe (`tests/test_live_iso.sh` checks that).
- **gum splits `--selected` on commas**: escape them as `\,`, or an item with a comma in its
  description comes up unticked and one Enter switches it off (void#35). Tested on the real gum
  in a pty — a stub cannot show it.
- `(( var++ ))` at var=0 returns exit 1 under `set -e` — always add `|| true`
- **A function must not end on a bare test.** `detect_gpu` ended with
  `[[ "${GPU_VENDOR}" == "nvidia" ]] && einfo ...`, so on every non-NVIDIA machine
  it returned 1 — and `detect_all_hardware` runs under `set -e`. It only looked
  harmless because the wizard calls the screen from a conditional context, which
  suspends errexit for the whole call chain. Close such functions with `return 0`.
  Found by `test_hybrid_gpu.sh`, not by use.
- `lib/constants.sh` uses `: "${VAR:=default}"` instead of `readonly` so tests can override values
- `lib/protection.sh` checks `$_VOID_INSTALLER` — tests must export this
- `config_save` uses `${VAR@Q}` (bash 4.4+) for safe quoting, creates files with `umask 077` (contains password hashes)
- `config_load` and `preset_compare` source only what `_config_plain_lines` lets through: known CONFIG_VARS whose VALUE is
  plain text as well (`'…'`, `$'…'`, `"…"` with nothing to expand, a plain word). One other line and nothing of the file is
  loaded. Checking the name alone ran `HOSTNAME="$(…)"` from somebody else's preset as root (void#40)
- **Plain text can still run later**, so `_config_values_fit` looks at the values too: bash works out `a[$(…)]` in
  `[[ x -le 0 ]]`, and `/etc/rc.conf` and `/etc/default/grub` are shell scripts of the installed system. A new numeric
  variable goes on its list of sizes, a new free-text one on the list of exceptions
- **The config of the fixed name in `/tmp` has to belong to root or to whoever ran `sudo` or `doas`** (`config_is_ours`, decided 30.12.2026)
  and nobody else may write to it. One named with `--config` is always taken. After `su` nobody knows who asked: name the file.
- **What the wizard has saved must load again**: `validate_config` runs the same check, so a value that would be refused is
  said on the summary, not in the chroot phase after the disk has been erased. whiptail puts chosen items in quotes;
  `dialog_checklist` takes them off.
- **Never print values and read them back by lines** (`preset_compare`): the second line of a value was taken for a name, and
  `${!name}` runs a command standing in an index.
- **`[[:space:]]` is not what bash splits words on**: a CR, VT or FF before `#` starts no comment, so a pattern that treats
  it as blank lets `X='a'<CR>#$(…)` through. Use space and tab, and do not pass comments on
- Dialog: `2>&1 >/dev/tty` (dialog) vs `3>&1 1>&2 2>&3` (whiptail) — both handled in `lib/dialog.sh`
- Files in lib/ are NEVER executed directly — always sourced
- **`$*` vs `"$@"` vs `printf '%q '`**: When a command is built as a string and later executed via `bash -c`, `$*` loses quoting of arguments with spaces (e.g. `"EFI System Partition"` becomes three separate tokens). Solution: `printf '%q ' "$@"` preserves quoting. Applies to: `disk_plan_add()`, `disk_plan_add_stdin()`, `chroot_exec()`, `dialog_prgbox()`. Direct execution (`"$@"`) does not have this problem (e.g. `try()` line 23).
- **Variable interpolation in strings of other languages**: Do not insert bash variables directly into Python/Perl code (e.g. `python3 -c "...('${password}')..."`). Special characters can break syntax or enable injection. Pass via environment variables (`VOID_PW="${password}" python3 -c "...os.environ['VOID_PW']..."`).
- **Void ROOTFS SHA256 verification**: Void publishes a single `sha256sum.txt` file (not GPG-signed DIGESTS like Gentoo). The file contains SHA256 hashes for all live images and ROOTFS tarballs. Parse with `sed` to extract the correct filename — the ROOTFS filename includes a date stamp (`void-x86_64-ROOTFS-20240314.tar.xz`).
- **Checkpoints on target disk**: After mounting the target disk, checkpoints are migrated from `/tmp` to `${MOUNTPOINT}/tmp/void-installer-checkpoints/`. Reformatting the disk automatically erases checkpoints. On resume, `checkpoint_validate()` verifies artifacts before skipping a phase.
- **stderr redirect and dialog UI**: When stderr is redirected to log file (`exec 2>>LOG`), `dialog` is invisible (it writes to stderr). `try()` must temporarily restore stderr (fd 4) to show the recovery menu. Pattern: `if { true >&4; } 2>/dev/null; then exec 2>&4; fi`.
- **`dialog` missing in chroot**: Fresh ROOTFS may not have `dialog`. `try()` must have a text fallback (`read -r` from `/dev/tty`) instead of `dialog_menu`. Check: `command -v "${DIALOG_CMD:-dialog}"`.
- **`set -euo pipefail` + `grep` in `$()`**: `grep` returns exit 1 on no match. With `pipefail` the entire pipeline fails. Effect: `var=$(cmd | grep pattern | head -1)` kills the script BEFORE reaching `if [[ -z "$var" ]]`. Solution: `|| true` at the end of `$()`.
- **Partitions from previous installation block `sfdisk`**: On reinstallation, target disk partitions may still be mounted. `sfdisk` refuses to write if partitions are in use. Solution: `cleanup_target_disk()` lets go of the disk first, including mounts from `/dev/mapper` and swap files, and stops while nothing is written if something (LVM, RAID, a program behind a lazy unmount) still holds it. All reasons to refuse are checked BEFORE the first `swapoff` and `umount`: `/` sorts last, so found on the way it was reported after `/home` had been taken from the running system. Mounts are read from `/proc/mounts` (`mounts_of`), not from `lsblk MOUNTPOINT`, which shows one btrfs mount out of many. In dual-boot it touches only the partitions being changed: the others may be a running system.
- **`mount` asks udev what is on a partition** (util-linux 2.42): right after `mkfs` on one that udev knew as empty it ended with "wrong fs type",
  12 times out of 12 on the medium of NixOS (02.01.2027, ext4 and xfs). So `disk_execute_plan` ends with `udevadm settle`.
- **A partition node proves nothing after `sfdisk`**: `/dev/sda2` may be the OLD second partition when something keeps the disk busy. `_reread_partition_table` compares the kernel's start and size (sysfs) with the table on the disk and dies on a mismatch. A mounted ESP makes `partprobe` and `blockdev --rereadpt` fail; `partx --update` is what works then.
- **The ERASE question goes by `_systems_on_disk`**: LUKS and LVM partitions count as "possibly a whole system" (nothing can look inside), and an open container belongs to the disk under it, not to the one its name starts with.
- **`config_save` replaces the file** (mktemp, sync, mv): the copy on the target is the only one, and a crash while writing left half of it.
- **bash sets `HOSTNAME` by itself** (the name of the live medium), so `lib/constants.sh` unsets it: without that "is it empty?"
  was never true, and `--resume` never read the name on the installed disk (void#29).
- **Hostname validation**: Hostname goes to `/etc/hostname` and `/etc/hosts`. Validate with RFC 1123 regex: `^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`.
- **`eval` on external data**: Do not use `eval "${line}"` on `blkid` output or config files. A malicious partition label can contain code. Parse via `case`/`read` or `declare`.
- **`try_resume_from_disk()` returns 0/1/2/3, not boolean** (see "Checkpoints"). Do not use `if try_resume_from_disk` — always `rc=0; try_resume_from_disk || rc=$?; case ${rc}`.
- **DNS on Live ISO**: Live ISO may not have DNS configured. `ensure_dns()` in preflight automatically adds `8.8.8.8` if ping by IP works but by name does not.
- **`cmd </dev/tty 2>/dev/null` still complains when there is no terminal**: bash opens the files from left to right. Write `2>/dev/null </dev/tty`. `dialog_msgbox` and `dialog_infobox` print their text then (`_nobody_to_see`), under `set -e` drawing on `/dev/tty` ended the installation.
- **`has_network` is a ping or a connection to port 443 of the repository**, never curl over HTTPS: the live medium may not have it, and TLS fails before the clock is set.
- **Dialog theme**: `data/dialogrc` loaded by `export DIALOGRC=` in `init_dialog()`. Whiptail ignores DIALOGRC. Gum uses `GUM_CHOOSE_*`/`GUM_INPUT_*` env vars.
- **The bare console (`TERM=linux`) gets ASCII**: its font has no long dash, arrow, tick, rounded corner or Polish letter.
  `screen_text` (`lib/logging.sh`) is called by every dialog and by `_log` for the screen, and changes nothing on any other
  terminal; `_GUM_*` in `lib/dialog.sh` is what gum draws by itself. Tags of items and what is typed in are left alone.
  A new character in a text needs a pair in `_SCREEN_ASCII`. `tr` works on bytes, never use it on such characters.
- **Text in dialogs goes through `dialog_text`**, never `echo -e`: `lsblk` writes control characters of a disk label as `\x1b`, and `echo -e` turned them back into escapes that could clear the screen above the ERASE question.
- **`die` during the phases restores stderr from fd 4**, otherwise the reason for stopping lands only in the log.
- **Exit trap cleans up only this process's mounts** (`_CHROOT_MOUNTED`): judging by the mount point, a second `./install.sh --help` took `/proc` and `/dev` away from a running installation.
- **One installer at a time** (`take_lock` in `install.sh`, gentoo#28): `/run/void-installer.pid` holds the process number and is taken before the log or anything else is touched. A number left by `kill -9` stops nobody: only a living `install.sh` counts. The file is emptied, not removed: `flock` on it decides between two started in the same moment. After `kill -9` of the outer process the chroot phase works on, and `--resume` refuses until that has ended. `--help`, `--dry-run` and the chroot phase, which sees the same `/run`, need no lock; a dry run has a log of its own, `…-dry-run.log`.
- **A dry run works in a directory of its own** (`_DRY_DIR`: mount point, checkpoints, config) and does not run user hooks.
- **gum TUI backend**: `data/gum.tar.gz` extracted by `_extract_bundled_gum()`. Opt-out: `GUM_BACKEND=0`. Priority: gum > dialog > whiptail.
- **Phantom ESC in gum**: gum/termenv sends OSC 11 (background color query) and CPR. `COLORFGBG="15;0"` suppresses OSC 11. `EPOCHREALTIME` with 150ms threshold detects phantom ESC from terminal responses vs real user ESC.
- **32-bit UEFI firmware on a 64-bit CPU is refused up front** (`is_efi_32bit`, void#39), in the welcome screen (also with
  `--force`) and in preflight: `grub-install --target=x86_64-efi` succeeds there and the machine never boots.
- **`lsblk` columns next to a free-text one (`MODEL`, `LABEL`) are read with `-P`** (`_lsblk_field`): a model has spaces in
  it and may be missing, so the fields after it moved.
- **ESP mount path**: ESP is mounted at `/boot/efi` consistently (disk.sh, bootloader.sh, system.sh fstab).
- **`ROOTFS_FILE` unbound on resume**: When the `rootfs_download` checkpoint survived but the phase is skipped, `ROOTFS_FILE` is not set. `rootfs_verify()`/`rootfs_extract()` use `_find_rootfs_file()` for fallback — searches for `void-x86_64-ROOTFS-*.tar.xz` on `MOUNTPOINT`.
- **Passwords/hashes NEVER in command arguments**: `openssl passwd -6 "${password}"` and `usermod -p "${hash}"` are visible in `ps aux`. Use: `openssl passwd -6 -stdin <<< "${password}"` and `_set_password_hash` (`lib/system.sh`), which passes the hash through the environment. A positional argument is not enough: `ps` shows it, and `try()` writes the whole command to `/var/log/void-installer.log` (real leak, 30.10.2026). The log and exported presets are 0600.
- **`eval echo "~${user}"` leads to injection**: Use `getent passwd "${user}" | cut -d: -f6` instead.
- **`xbps-reconfigure -fa` at finalize**: This reconfigures ALL installed packages, triggering post-install hooks (initramfs generation, locale generation, etc.). This is the Void equivalent of Gentoo's `dispatch-conf` + `env-update`. Must run at the very end.
- **elogind vs ConsoleKit**: KDE on Void requires elogind (or systemd-logind). ConsoleKit is deprecated and does not work with modern KDE. Always install `elogind` with KDE; next to SDDM its runit service stays off (void#52).
- **SDDM tty conflict**: SDDM manages its own TTY. The installer removes `/var/service/agetty-tty7` to prevent conflicts. If agetty grabs tty7 before SDDM, the display manager fails to start.
- **PipeWire autostart**: PipeWire on Void (runit) does not have a system-wide runit service. It starts per-user via XDG autostart or KDE session management. The installer copies the default config from `/usr/share/pipewire/pipewire.conf` to `/etc/pipewire/`.
- **btrfs swap file**: `btrfs filesystem mkswapfile`, not `dd` + `mkswap`, and in a subvolume of its own (`/var/swap`): a
  subvolume with an active swap file in it cannot be snapshotted ("Text file busy", checked on a machine), so in `@` it
  stopped every snapshot of snapper (void#47).
- **No swap partition next to an encrypted root**: memory goes there in the clear, keys included. The screen does not offer it
  and `validate_config` refuses it; one an interrupted installation has made already does not stop `--resume`.
- **Killing `tee` can cascade-kill the current command**: When `try()` uses `| tee`, killing the `tee` process causes a broken pipe leading to SIGPIPE to the command. Effect: the command dies mid-work. Do NOT kill tee during ongoing operations — wait until it hangs (no activity in `top`).
- **Exit code `0` on actual error in `try()`**: After `if cmd; then ...; fi` without `else`, bash sets `$?` to 0 regardless of the command's exit code ("if no condition tested true" implies exit 0). Effect: `try()` displays "Failed (exit 0)" despite an actual error. Cosmetic bug — error detection works correctly.
- **`_infer_kernel_type` checks `/var/db/xbps/`**: XBPS package database lives in `/var/db/xbps/`. Installed package plist files follow the pattern `.linux-lts-6.1.XXX_1.x86_64.plist`. The inference function uses `ls` patterns to detect kernel type.
- **NVIDIA on Void requires nonfree repo**: The `nvidia` driver package is in the nonfree repository. If the user selects NVIDIA but didn't enable nonfree, `_install_nvidia_drivers()` auto-enables the nonfree repo to prevent a confusing install failure.
- **Dual-boot root partition (Forgejo nixos#3)**: never compute the number of the partition `sfdisk --append` creates. It takes the first free one, so with partitions 1, 2, 4 it is 3, while "count + 1" and "last line of the dump" are both 4 — somebody else's data. `disk_plan_dualboot` plans only the append; `_disk_resolve_appended_root` compares the partition table from right before and after it (`sfdisk --dump`, not `lsblk`: udev re-reads the table and the kernel briefly loses partitions) and aborts unless exactly one is new; LUKS and mkfs are queued after that. `tests/test_dualboot_partition.sh` runs this with the real `sfdisk` on an image file.
- **`--install` again after a failed dual-boot** (void#49): the partition added by `sfdisk --append` is noted in the config
  file as `CREATED_ROOT` (what it is, not what it is called) and used again, without shrinking twice. Only when it is blank
  or holds an unfinished installation (`_require_unfinished`); a finished one, other files (btrfs: in any subvolume), a LUKS
  container and whatever cannot be read stop the run before anything is changed, because nobody has typed `ERASE` for them.
  It is noted right after `sfdisk`, before waiting for the kernel, which can end the run.
- **A start must not look for hibernated sessions of others**: without `resume=` dracut takes the first partition marked
  `swsuspend` on any disk, and the kernel wipes the mark of an image it cannot use, so one start of Void lost the session
  of a system on another disk (measured 31.12.2026). `_configure_grub` writes `resume=PARTUUID=` with our own swap partition
  or `noresume`. Bare `noresume` everywhere would take away the hibernation of Void itself, which works with such a
  partition. One shared with another system loses its session anyway, `swapon` rewrites the mark. The live medium has neither: starting it is enough to lose the session, the installer cannot help.
  `noresume` never goes without `nohibernate`: elogind 252 of Void does not read `noresume` (255 does), so with a swap file
  it said `CanHibernate: yes`, the computer went off and started from zero (measured 01.01.2027). With `nohibernate` the
  kernel refuses, so elogind answers `na`; suspend to RAM stays.
- **"Blank" is an answer, not a missing one**: `_device_content` reads the device and asks `blkid -p`, where 2 means nothing
  found and 8 means unclear. `blkid -s TYPE` alone says nothing for a disk with a partition table, and `mkswap` ruined it.
- **The new partition takes the whole free area unless `ROOT_SIZE_MIB` says less** (void#30): asked in `_root_size_prompt`, Enter
  gives the whole. A size that does not fit stops the run, it is never made smaller without a word. After shrinking there is
  no question: the shrink wizard has asked how much to free.
- **MBR and `sfdisk --append`**: it takes the first free area, not the largest, and turns the GPT type into 0, "empty".
  `disk_execute_plan` gives the start of the largest area and `type=83` there. With all four places in the table taken only
  the inside of an extended partition counts (`_mbr_room`), and without one the plan stops before shrinking anything.
- **A read from `/dev/tty` that fails is no answer**: with the connection lost the numbered list asked for ever, and a text field
  took its default. It ends like Esc.
- **An answer of `dialog_yesno` is its exit code, never its output**: gum and dialog draw on stdout, so
  `$(dialog_yesno … && echo yes)` never equals `yes` (void#37). Codes: 0 yes, 1 no, anything else is Esc.
- **Swap in the manual scheme** is formatted only when the partition is blank; one with a filesystem is refused.
- **Answers from an earlier pass through `screen_disk_select`** are unset once a scheme is chosen: a partition the user refused to `ERASE` stayed in `ROOT_PARTITION` and was formatted after choosing "new".
- **Swap partition**: the disk plan formats it and `mount_filesystems` switches it on, so the `swap` phase must leave an active or already formatted one alone (`swap_is_active`, void#42).
- **A swap partition is taken without asking only on a disk with nothing but our root, ESP and swap** (`_disk_is_ours`): an encrypted neighbour has no name, but its swap is still its own.
- **An entry of the firmware counts only when it is active (`*`) and in `BootOrder`**; on a disk with an MBR blkid and efibootmgr write the partition differently (`_efi_entries_here`).
- **UEFI entries go by the partition, not by the name** (void#57): `grub-install` 2.16 adds none when any entry has the same path of the loader, also one left by an earlier installation for a partition that is gone. `_ensure_efi_entry` adds it by PARTUUID; old ones are never deleted.
- **Without the journal one sees less than there is,** so "nothing is here" takes an empty journal as well (`journal_knows_more`): `--resume` asks about a partition that was not shut down properly before it says that nothing was found, and the manual scheme stops before mounting it.
- **xfs without its journal can be unreadable** (void#57): the directory with the checkpoints ends with an error in the middle of a change, which is not "there is none". `checkpoint_set` calls `checkpoint_settle` every time, in the chroot for `/`; when it cannot be opened all the same (`_is_half_written`), `--resume` asks whose partition it is and replays the journal only after a "yes".
- **`chpasswd` cut off leaves `/etc/shadow+` with the hashes** (shadow 4.8.1 of Void; newer ones `shadow.cioXXXXXX`) and a lock that makes `useradd` refuse to work. `_drop_account_leftovers` removes both. With the real tools: `tests/e2e/accounts.sh` (Docker).
- **An empty `modules.dep` mends itself here** (measured 30.12.2026): `xbps-reconfigure -fa` at finalize runs `depmod` before `dracut`.
- **Looking at a partition goes through `mount_untouched` … `release_untouched`, never `mount -o ro`** (void#56): read-only
  mounts replay the journal of ext4, xfs and btrfs, so they write, and under a hibernated system that destroys the
  filesystem. The device is read-only until it is unmounted, because ext4 also notes errors it meets while reading; `cleanup`
  gives it back after Ctrl+C (`UNTOUCHED_LIST`). A device in use, also the second disk of a mounted btrfs, is not locked.
- **With the journal** are mounted only our own *unfinished* installation (`_is_resumable`: a finished Void keeps its
  checkpoints and may be hibernated) and a partition without any file (`_has_no_files`). `checkpoint_settle` puts the first
  checkpoints in their place, because xfs keeps even synced ones in the journal for up to 30 s. `fsfreeze` takes any
  directory and stops the disk it lies on, so never in a dry run and only on a mount point.
- **Without the journal one can see less than there is**, so "nothing found" never allows formatting: what cannot be read is in
  `UNREADABLE_PARTITIONS`, and erasing it takes typing `ERASE`, like LUKS. A btrfs is searched from its top level
  (`_os_releases`), not by a list of names: Debian has its root in `@rootfs`, Fedora in `root`. A read error there means
  "unknown", never "nothing". os-prober itself only uses `grub-mount`, which
  does not write.
- **An account that exists is not a finished one** (void#56): `useradd` writes `/etc/passwd` to the disk at once, the group
  and `/home/<user>` follow. After a power cut in between `--resume` finishes the rest (`_finish_account`). The home
  directory can be older than the installation (a kept `@home`): only what is missing or empty is written. Tests that get
  there set `SYS_ROOT`, `PASSWD_FILE` and `GROUP_FILE`, or they work on the accounts of the machine they run on.
- **A user name is judged before the disk is erased** (`SYSTEM_ACCOUNTS`, `validate_config`): the users phase cannot ask again.
- **The mounted root is made private** (`_keep_mounts_here`) before anything is mounted below it: under systemd some twenty
  services of the live medium get copies of all mounts and keep the disk, and the LUKS container, busy.
  One mounted before the start: its ESP is unmounted first. Cut off with it, the services keep that copy for ever
  (measured with two namespaces).
- **A write error on the ESP stops the installation** (`_sync_esp`). It went on to the end and wrote `finalize`, after which
  `--resume` refuses, and the system did not start.
- **`before_disks` never runs with `--resume`**, and hooks get the settings in their environment without the password hashes
  (`_run_hook`): a config file has no `export` in it.
- **Esc on a question goes back** (exit code over 1), it is never "no": on the encryption screen it left the disk
  unencrypted. The plain question without gum follows the same rule, Enter is the default there, and no terminal is no consent.
- **os-prober mount/unmount cycle**: For accurate GRUB dual-boot detection, other OS partitions must be mounted before `grub-mkconfig`. The installer mounts detected OS partitions read-only in `/mnt/osprober-*`, runs grub-mkconfig, then unmounts them. Missing this step causes os-prober to miss Windows/Linux entries.
- **`blkid` parsing without `eval`**: The ESP detection code in `hardware.sh` parses `blkid -o export` output line-by-line using `read` and `case` instead of `eval` — safe against injection via partition labels.
- **Secure Boot shim download requires network**: `_setup_shim()` downloads shim RPM from Fedora koji. If network fails in chroot, `try` provides recovery. The shim is extracted with `bsdtar` (libarchive, in Void base).
- **mokutil may not be in Void repos**: `_enroll_mok()` tries `xbps-install -y mokutil` but doesn't fail if unavailable. Fallback: MOK.der is copied to ESP for manual enrollment via MokManager UI at boot.
- **iptsd built from source**: Not in Void repos. `install_surface_tools()` clones from GitHub, builds with meson/ninja, creates runit service manually. Build deps: meson, ninja, gcc, inih-devel, fmt-devel, spdlog, eigen, cli11. Note: iptsd is only needed for IPTS devices (Surface Pro, Surface Book, Surface Laptop 1-5, Surface Laptop Studio). Surface Go and Surface Laptop Go series use standard HID multitouch and do NOT need iptsd.
- **Surface kernel compilation time**: `_kernel_install_surface_patched()` compiles kernel from source (~30-60 min on Surface Laptop Go 3). Standard kernel is installed first as fallback. If compilation fails, user can continue with fallback kernel.
- **linux-surface patches may not apply cleanly**: Patches are version-matched to `patches/X.Y/` directory. If no exact match, uses highest available version. Each patch is dry-run first; failures are skipped gracefully with warnings.
- **Kernel signing hook for XBPS updates**: `/etc/kernel.d/post-install/20-secureboot-sign` auto-signs kernels on XBPS kernel updates. Requires `/root/secureboot/MOK.priv` to exist.
- **Surface detection via DMI**: `detect_surface()` reads `sys_vendor` (not `board_vendor` like ASUS ROG). Matches `"Microsoft Corporation"` + `product_name == Surface*`.

## Readiness status (audit 2026-05-17, remediated 2026-05-17)

Core is mature and at near-parity with the working Gentoo reference installer (`../gentoo`): two-process model, checkpoints, resume, `try()` recovery, two-phase sfdisk, dual-boot/os-prober, Secure Boot MOK/shim are faithfully ported. `_verify_grub_config` is byte-identical to Gentoo; `disk.sh` adds LUKS close + `blockdev --rereadpt` fallback beyond the reference. The full suite is 9 functional test files (255 assertions) + `shellcheck.sh` (52 files clean) — all green.

All audit-identified gaps have been remediated:

1. **Architecture guard** — `is_supported_arch()` in `lib/utils.sh`; gated FIRST in `tui/welcome.sh` (before anything touches the disk), `TUI_ABORT` on non-x86_64.
2. **Dual-boot partition number** — not computed any more: the new partition is found by comparing the partition list before and after `sfdisk --append` (see "Dual-boot root partition" above).
3. **`tee`/`pipefail` exit code** — `try()` (`lib/utils.sh`) uses `if "$@" | tee …; then 0; else ${PIPESTATUS[0]}` so the command's real exit code is captured, not `tee`'s.
4. **Download authenticity** — `void_mirror()` coerces http→https (every ROOTFS/XBPS consumer uses it); `validate_config` rejects non-http(s) `MIRROR_URL`; shim path is HTTPS-only with RPM/PE magic + size checks and an optional enforced `_SHIM_FEDORA_SHA256` pin (empty by default — see comment in `lib/secureboot.sh`).
5. **Resume robustness** — `tui/progress.sh` no longer silences the early mount (guards on `-b ROOT_PARTITION`, warns visibly); the chroot phase always re-mounts ESP + refreshes the installer copy + DNS before `chroot_setup`.
6. **Kernel checkpoint metadata** — `checkpoint_set "kernel" "${KERNEL_TYPE}"`; `checkpoint_validate "kernel"` re-runs the phase when the recorded type ≠ current `KERNEL_TYPE` (legacy metadata-less checkpoints still trusted).

Medium fixes applied: locale `sed` now escapes regex metachars (`lib/system.sh`); `disk_execute_plan` clears `DETECTED_OSES`/`WINDOWS_DETECTED`/`LINUX_DETECTED` after `auto` scheme; clock-sync guards `ntpd` with `command -v` and warns loudly if the year is implausible. Extra hardening beyond the audit: `disk_plan_shrink` has a hard safety gate (refuses shrink below used space + 1 GiB margin) and an NTFS `--no-action` dry-run before the destructive resize.

Tests added to reach Gentoo-level coverage: `test_validate.sh` (39), `test_shrink.sh` (39, incl. the safety gate), `shellcheck.sh` (lints all `.sh`).

## Debugging during live installation

Void Live ISO provides access to multiple TTYs (`Ctrl+Alt+F1`..`F6`). TTY1 = installer, TTY2-6 = free consoles. SSH on Live ISO can be configured manually.

### Multi-boot safety

The installer detects installed OSes (Windows, Linux) by scanning partitions. Results are stored in `DETECTED_OSES[]` (assoc array) and serialized to `DETECTED_OSES_SERIALIZED` for config save/load.

Safeguards:
- Dual-boot offered when Windows OR another Linux is detected (not only Windows)
- Partitions in the menu show: size, fstype, label, [OS name]
- Selecting a partition with an OS requires typing `ERASE`
- Summary in dual-boot mode requires `YES` and shows what will survive
- GRUB: os-prober mounts other OSes, grub.cfg verification, EFI entry verification
- `efibootmgr` checks that Windows/Void entries survived

## How to add a new TUI screen

1. Create `tui/new_screen.sh` with a `screen_new_screen()` function
2. Add `source "${TUI_DIR}/new_screen.sh"` in `install.sh`
3. Add `screen_new_screen` to `register_wizard_screens` in `run_configuration_wizard()`
4. The screen must return `TUI_NEXT`/`TUI_BACK`/`TUI_ABORT`

## How to add a new configuration variable

1. Add the name to `CONFIG_VARS[]` in `lib/constants.sh`
2. Set the value in the appropriate TUI screen + `export`
3. Use it in the appropriate `lib/` module

## How to add a new installation phase

1. Add the checkpoint name to `CHECKPOINTS[]` in `lib/constants.sh`
2. Add logic in `_do_chroot_phases()` (chroot) or the outer process phase dispatcher in `install.sh`
3. Add an entry to `INSTALL_PHASES[]` in `tui/progress.sh`
4. Wrap the block with `if ! checkpoint_reached "name"; then ... checkpoint_set "name"; fi`
