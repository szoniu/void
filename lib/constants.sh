#!/usr/bin/env bash
# constants.sh — Global constants for the Void installer
source "${LIB_DIR}/protection.sh"

readonly INSTALLER_VERSION="1.0.0"
readonly INSTALLER_NAME="Void Linux TUI Installer"

# Paths (use defaults, allow override from environment)
: "${MOUNTPOINT:=/mnt/void}"
: "${CHROOT_INSTALLER_DIR:=/tmp/void-installer}"
: "${LOG_FILE:=/tmp/void-installer.log}"
: "${SKIPPED_LOG:=/tmp/void-installer-skipped.log}"
# device-mapper name for the LUKS container (/dev/mapper/<name>)
: "${LUKS_NAME:=cryptroot}"
# Keyfile staged by the outer process, installed into the target by lib/luks.sh
: "${LUKS_KEYFILE_STAGE:=/tmp/void-installer-luks.key}"
: "${LUKS_KEYFILE_TARGET:=/boot/luks-keyfile}"
: "${CHECKPOINT_DIR:=/tmp/void-installer-checkpoints}"
: "${CHECKPOINT_DIR_SUFFIX:=/tmp/void-installer-checkpoints}"
: "${CONFIG_FILE:=/tmp/void-installer.conf}"
# The copy on the disk being installed, for --resume. A fixed name: with
# `--config my.conf` it was saved as my.conf and --resume never found it.
: "${CONFIG_ON_TARGET:=/tmp/void-installer.conf}"

# bash sets HOSTNAME by itself, to the name of the live medium, so "is it empty?" was
# never true: --resume did not read the name on the installed disk, and a config without
# one passed validation (void#29). From here on it is an ordinary setting.
unset HOSTNAME

# Void ROOTFS URLs
readonly VOID_REPO_BASE="https://repo-default.voidlinux.org"
readonly ROOTFS_BASE_URL="${VOID_REPO_BASE}/live/current"
readonly ROOTFS_FILENAME_PATTERN="void-x86_64-ROOTFS-*.tar.xz"
readonly ROOTFS_SHA256_URL="${ROOTFS_BASE_URL}/sha256sum.txt"

# Default btrfs layout (name:mountpoint pairs) — the filesystem screen offers it
# and config_load falls back to it when a btrfs config never set one.
readonly BTRFS_DEFAULT_SUBVOLUMES="@:/:@home:/home:@var-log:/var/log:@snapshots:/.snapshots"

# Partition sizes (MiB)
readonly ESP_SIZE_MIB=512
readonly SWAP_DEFAULT_SIZE_MIB=4096
readonly VOID_MIN_SIZE_MIB=10240  # 10 GiB minimum for Void

# Accounts of the base system and of packages this installer can bring
: "${SYSTEM_ACCOUNTS:=root nobody bin daemon sys adm mail lp ftp http sshd dbus polkitd avahi colord cups sddm gdm lightdm greeter pulse pipewire rtkit usbmux tss nm-openvpn openvpn libvirt-qemu}"

# GPT partition type GUIDs (for sfdisk)
readonly GPT_TYPE_EFI="C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
readonly GPT_TYPE_LINUX="0FC63DAF-8483-4772-8E79-3D69D8477DE4"
readonly GPT_TYPE_SWAP="0657FD6D-A4AB-43C4-84E5-0933C84B4F4F"

# GRUB
# Timeouts
readonly COUNTDOWN_DEFAULT=10
readonly DIALOG_TIMEOUT=0

# Gum (bundled TUI backend)
: "${GUM_VERSION:=0.17.0}"

# Exit codes for TUI screens
readonly TUI_NEXT=0
readonly TUI_BACK=1
readonly TUI_ABORT=2

# Checkpoint names
readonly -a CHECKPOINTS=(
    "preflight"
    "disks"
    "rootfs_download"
    "rootfs_verify"
    "rootfs_extract"
    "xbps_preconfig"
    "chroot"
    # Inner chroot checkpoints:
    "xbps_update"
    "system_config"
    "kernel"
    "fstab"
    "networking"
    "bootloader"
    "snapshots"
    "secureboot"
    "swap_setup"
    "desktop"
    "users"
    "extras"
    "umpc_quirks"
    "apple_quirks"
    "finalize"
)

# What screen_user_config collects and a preset may lack. Read by
# validate_config (required) and by the preset skip in run_wizard (which
# stops at the password screen when any of these is empty) — one list, so the
# skip cannot jump past something the summary then rejects.
readonly -a ACCOUNT_VARS=(USERNAME ROOT_PASSWORD_HASH USER_PASSWORD_HASH)

# Tools offered only when their hardware is there: <what was detected>:<what was chosen>
readonly -a HW_TOOLS=(
    ASUS_ROG_DETECTED:ENABLE_ASUSCTL
    FINGERPRINT_DETECTED:ENABLE_FINGERPRINT
    THUNDERBOLT_DETECTED:ENABLE_THUNDERBOLT
    SENSORS_DETECTED:ENABLE_SENSORS
    WWAN_DETECTED:ENABLE_WWAN
    SURFACE_DETECTED:ENABLE_IPTSD
)

# Configuration variable names (for save/load)
readonly -a CONFIG_VARS=(
    TARGET_DISK
    PARTITION_SCHEME
    FILESYSTEM
    BTRFS_SUBVOLUMES
    ENABLE_SNAPPER
    SWAP_TYPE
    SWAP_SIZE_MIB
    HOSTNAME
    MIRROR_URL
    TIMEZONE
    LOCALE
    KEYMAP
    CONSOLE_FONT
    KERNEL_TYPE
    DESKTOP_TYPE
    WAYLAND_ONLY
    GPU_VENDOR
    GPU_DEVICE_ID
    GPU_DEVICE_NAME
    GPU_DRIVER
    GPU_USE_NVIDIA_OPEN
    DESKTOP_EXTRAS
    ROOT_PASSWORD_HASH
    USERNAME
    USER_PASSWORD_HASH
    USER_FULLNAME
    USER_GROUPS
    EXTRA_PACKAGES
    ENABLE_NONFREE
    ESP_PARTITION
    ESP_REUSE
    ROOT_PARTITION
    SWAP_PARTITION
    BOOT_PARTITION  # reserved for future separate /boot support
    ROOT_UUID       # recorded after partitioning: whose configuration this is,
    ESP_UUID        # and how --resume knows an ESP or swap on another disk
    SWAP_UUID       # after the device names changed
    CREATED_ROOT    # the partition a dual-boot run has added, for the next --install
    HYBRID_GPU
    IGPU_VENDOR
    IGPU_DEVICE_NAME
    DGPU_VENDOR
    DGPU_DEVICE_NAME
    ASUS_ROG_DETECTED
    ENABLE_ASUSCTL
    WINDOWS_DETECTED
    LINUX_DETECTED
    BITLOCKER_DETECTED
    BITLOCKER_PARTITIONS
    DETECTED_OSES_SERIALIZED
    BLUETOOTH_DETECTED
    FINGERPRINT_DETECTED
    ENABLE_FINGERPRINT
    THUNDERBOLT_DETECTED
    ENABLE_THUNDERBOLT
    SENSORS_DETECTED
    ENABLE_SENSORS
    WEBCAM_DETECTED
    WWAN_DETECTED
    ENABLE_WWAN
    SURFACE_DETECTED
    SURFACE_MODEL
    APPLE_DETECTED
    APPLE_T2_DETECTED
    APPLE_MODEL
    APPLE_SPI_INPUT
    MACOS_DETECTED
    ENABLE_IPTSD
    UMPC_DETECTED
    UMPC_VENDOR
    UMPC_MODEL
    UMPC_PANEL_ORIENTATION
    UMPC_VIDEO_CONNECTOR
    UMPC_FBCON_ROTATE
    UMPC_ALC287_QUIRK
    UMPC_GPD_FAN
    ENABLE_SECUREBOOT
    SHRINK_PARTITION
    SHRINK_PARTITION_FSTYPE
    SHRINK_NEW_SIZE_MIB
    ROOT_SIZE_MIB
    LUKS_ENABLED
    LUKS_PARTITION
    LUKS_ALLOW_DISCARDS
    ENABLE_HYPRLAND
    ENABLE_NIRI
    ENABLE_MANGO
    ENABLE_NOCTALIA
    NOCTALIA_COMPOSITOR
    ENABLE_GAMING
)
