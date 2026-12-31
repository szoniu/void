#!/usr/bin/env bash
# tui/summary.sh — Full summary + confirmation + countdown for Void Linux
source "${LIB_DIR}/protection.sh"

# _new_root_size — How big the partition added next to another system will be
_new_root_size() {
    if [[ -n "${ROOT_SIZE_MIB:-}" ]]; then
        echo "${ROOT_SIZE_MIB} MiB, the rest of the free space stays free"
    elif [[ -n "${SHRINK_PARTITION:-}" ]]; then
        echo "all of the space freed from ${SHRINK_PARTITION}"
    else
        echo "all of the free space, $(disk_get_free_space_mib "${TARGET_DISK}") MiB"
    fi
}

screen_summary() {
    # Going on with an installation found by --resume: show what is on the disk,
    # not what the filesystem screens were told
    if resuming_in_wizard; then
        resume_keep_layout || return "${TUI_BACK}"
    fi

    # Validate configuration before showing summary
    local validation_errors
    validation_errors=$(validate_config) || {
        dialog_msgbox "Configuration Errors" \
            "Fix these issues before proceeding:\n\n${validation_errors}"
        return "${TUI_BACK}"
    }

    local summary=""
    summary+="=== Installation Summary ===\n\n"
    summary+="Init system:  runit\n"
    summary+="Target disk:  ${TARGET_DISK:-?}\n"
    summary+="Partitioning: ${PARTITION_SCHEME:-auto}\n"
    summary+="Filesystem:   ${FILESYSTEM:-ext4}\n"
    [[ "${FILESYSTEM}" == "btrfs" ]] && summary+="Subvolumes:   ${BTRFS_SUBVOLUMES:-none}\n"
    summary+="Swap:         ${SWAP_TYPE:-zram}"
    [[ -n "${SWAP_SIZE_MIB:-}" ]] && summary+=" (${SWAP_SIZE_MIB} MiB)"
    summary+="\n"
    summary+="\n"
    summary+="Hostname:     ${HOSTNAME:-void}\n"
    summary+="Mirror:       ${MIRROR_URL:-auto}\n"
    summary+="Timezone:     ${TIMEZONE:-UTC}\n"
    summary+="Locale:       ${LOCALE:-en_US.UTF-8}\n"
    summary+="Keymap:       ${KEYMAP:-us}\n"
    summary+="\n"
    summary+="Kernel:       ${KERNEL_TYPE:-mainline}\n"
    if [[ "${HYBRID_GPU:-no}" == "yes" ]]; then
        summary+="GPU:          ${IGPU_VENDOR:-?} + ${DGPU_DEVICE_NAME:-?} (PRIME)\n"
    else
        summary+="GPU:          ${GPU_VENDOR:-unknown} (${GPU_DRIVER:-auto})\n"
    fi
    summary+="Nonfree repo: ${ENABLE_NONFREE:-no}\n"
    [[ "${ENABLE_SNAPPER:-no}" == "yes" ]] && summary+="Snapshots:    snapper + grub-btrfs (hourly timeline)\n"
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        summary+="Encryption:   LUKS on ${LUKS_PARTITION:-root} (passphrase at every boot)\n"
        if [[ "${LUKS_ALLOW_DISCARDS:-no}" == "yes" ]]; then
            summary+="              TRIM allowed — used-block map visible on the disk\n"
        else
            summary+="              TRIM off — weekly fstrim will not reach this disk\n"
        fi
    fi
    [[ "${ENABLE_HYPRLAND:-no}" == "yes" ]] && summary+="Hyprland:     ecosystem enabled\n"
    [[ "${ENABLE_NIRI:-no}" == "yes" ]] && summary+="niri:         ecosystem enabled\n"
    [[ "${ENABLE_MANGO:-no}" == "yes" ]] && summary+="mango:        ecosystem enabled\n"
    [[ "${ENABLE_NOCTALIA:-no}" == "yes" ]] && summary+="Noctalia:     ${NOCTALIA_COMPOSITOR:-Hyprland} compositor\n"
    [[ "${ENABLE_GAMING:-no}" == "yes" ]] && summary+="Gaming:       Steam, gamescope, MangoHud\n"
    [[ "${ASUS_ROG_DETECTED:-0}" == "1" ]] && summary+="ASUS ROG:     detected\n"
    [[ "${ENABLE_ASUSCTL:-no}" == "yes" ]] && summary+="ROG tools:    asusctl enabled\n"
    [[ "${ENABLE_FINGERPRINT:-no}" == "yes" ]] && summary+="Fingerprint:  fprintd enabled\n"
    [[ "${ENABLE_THUNDERBOLT:-no}" == "yes" ]] && summary+="Thunderbolt:  bolt enabled\n"
    [[ "${ENABLE_SENSORS:-no}" == "yes" ]] && summary+="IIO sensors:  iio-sensor-proxy enabled\n"
    [[ "${ENABLE_WWAN:-no}" == "yes" ]] && summary+="WWAN LTE:     ModemManager enabled\n"
    [[ "${SURFACE_DETECTED:-0}" == "1" ]] && summary+="Surface:      ${SURFACE_MODEL:-detected}\n"
    if [[ "${APPLE_DETECTED:-0}" == "1" ]]; then
        summary+="Apple Mac:    ${APPLE_MODEL:-detected}\n"
        [[ "${APPLE_T2_DETECTED:-0}" == "1" ]] && \
            summary+="              *** T2 CHIP — NOT SUPPORTED (see t2linux.org) ***\n"
        summary+="              GRUB also installed to EFI/BOOT (Apple firmware)\n"
        [[ "${APPLE_SPI_INPUT:-0}" == "1" ]] && \
            summary+="              SPI keyboard/touchpad forced into initramfs\n"
    fi
    [[ "${ENABLE_IPTSD:-no}" == "yes" ]] && summary+="Surface tools: iptsd touchscreen\n"
    [[ "${ENABLE_SECUREBOOT:-no}" == "yes" ]] && summary+="Secure Boot:  MOK signing enabled\n"
    summary+="\n"
    summary+="Username:     ${USERNAME:-user}${USER_FULLNAME:+ (${USER_FULLNAME})}\n"
    if [[ "${DESKTOP_TYPE:-kde}" == "gnome" ]]; then
        if [[ "${WAYLAND_ONLY:-no}" == "yes" ]]; then
            summary+="Desktop:      GNOME + greetd (Wayland-only) + PipeWire\n"
        else
            summary+="Desktop:      GNOME + GDM + PipeWire\n"
        fi
        [[ -n "${DESKTOP_EXTRAS:-}" ]] && summary+="GNOME apps:   ${DESKTOP_EXTRAS}\n"
    else
        if [[ "${WAYLAND_ONLY:-no}" == "yes" ]]; then
            summary+="Desktop:      KDE Plasma + SDDM (Wayland-only) + PipeWire\n"
        else
            summary+="Desktop:      KDE Plasma + SDDM + PipeWire\n"
        fi
        [[ -n "${DESKTOP_EXTRAS:-}" ]] && summary+="KDE apps:     ${DESKTOP_EXTRAS}\n"
    fi
    [[ -n "${EXTRA_PACKAGES:-}" ]] && summary+="Extra pkgs:   ${EXTRA_PACKAGES}\n"

    if [[ "${PARTITION_SCHEME:-}" == "dual-boot" && -z "${ROOT_PARTITION:-}" ]]; then
        summary+="New partition: $(_new_root_size)\n"
    fi
    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        summary+="Shrink:       ${SHRINK_PARTITION} (${SHRINK_PARTITION_FSTYPE:-?}) -> ${SHRINK_NEW_SIZE_MIB:-?} MiB\n"
    fi

    if [[ "${ESP_REUSE:-no}" == "yes" ]]; then
        summary+="\nDual-boot:    YES (reusing ESP ${ESP_PARTITION:-?})\n"
    fi

    # macOS being wiped deserves its own line — an APFS container holds the
    # whole system, and there is no way back without a reinstall from Recovery.
    if [[ "${MACOS_DETECTED:-0}" == "1" && "${PARTITION_SCHEME:-}" == "auto" ]]; then
        summary+="\n*** macOS ON THIS DISK WILL BE ERASED ***\n"
        summary+="    Recovery partition included. Reinstalling macOS later\n"
        summary+="    means internet recovery (Cmd+Opt+R at power-on).\n"
    fi

    # Show detected operating systems
    if [[ ${#DETECTED_OSES[@]} -gt 0 ]]; then
        summary+="\nDetected OSes:\n"
        local p
        for p in "${!DETECTED_OSES[@]}"; do
            summary+="  ${p}: ${DETECTED_OSES[${p}]}\n"
        done
    fi

    # Show summary
    dialog_msgbox "Installation Summary" "${summary}" || return "${TUI_BACK}"

    # Destructive warning
    if resuming_in_wizard; then
        dialog_yesno "Resume Installation" \
            "The installation on ${ROOT_PARTITION} will be continued.\n\nNo partition will be created or formatted. Continue?" \
            || return "${TUI_BACK}"
    elif [[ "${PARTITION_SCHEME:-auto}" == "auto" ]]; then
        local warning=""
        warning+="!!! WARNING: DATA DESTRUCTION !!!\n\n"
        warning+="The following disk will be COMPLETELY ERASED:\n\n"
        warning+="  ${TARGET_DISK:-?}\n\n"
        warning+="ALL existing data on this disk will be permanently lost.\n"
        warning+="This action CANNOT be undone.\n\n"
        warning+="Type 'YES' in the next dialog to confirm."

        dialog_msgbox "WARNING" "${warning}" || return "${TUI_BACK}"

        local confirmation
        confirmation=$(dialog_inputbox "Confirm Installation" \
            "Type YES (all caps) to confirm and begin installation:" \
            "") || return "${TUI_BACK}"

        if [[ "${confirmation}" != "YES" ]]; then
            dialog_msgbox "Cancelled" "Installation cancelled. You typed: '${confirmation}'"
            return "${TUI_BACK}"
        fi
    elif [[ "${PARTITION_SCHEME:-auto}" == "dual-boot" ]]; then
        local warning=""
        warning+="!!! DUAL-BOOT INSTALLATION !!!\n\n"

        # What WILL be formatted
        warning+="WILL BE FORMATTED (data destroyed):\n"
        if [[ -n "${ROOT_PARTITION:-}" ]]; then
            warning+="  ${ROOT_PARTITION} -> ${FILESYSTEM:-ext4}\n"
        else
            warning+="  (new partition will be created: $(_new_root_size)) -> ${FILESYSTEM:-ext4}\n"
        fi
        if [[ -n "${SHRINK_PARTITION:-}" ]]; then
            warning+="WILL BE SHRUNK (data preserved):\n"
            warning+="  ${SHRINK_PARTITION} (${SHRINK_PARTITION_FSTYPE:-?}) -> ${SHRINK_NEW_SIZE_MIB:-?} MiB\n"
        fi
        warning+="\n"

        # What will SURVIVE
        warning+="WILL BE PRESERVED:\n"
        warning+="  ${ESP_PARTITION:-?}: EFI System Partition\n"
        local p
        for p in "${!DETECTED_OSES[@]}"; do
            # Also a system inside the container that is about to be formatted
            is_on_partition "${p}" "${ROOT_PARTITION:-}" && continue
            warning+="  ${p}: ${DETECTED_OSES[${p}]}\n"
        done

        warning+="\nType 'YES' in the next dialog to confirm."

        dialog_msgbox "WARNING" "${warning}" || return "${TUI_BACK}"

        local confirmation
        confirmation=$(dialog_inputbox "Confirm Dual-Boot Installation" \
            "Type YES (all caps) to confirm and begin installation:" \
            "") || return "${TUI_BACK}"

        if [[ "${confirmation}" != "YES" ]]; then
            dialog_msgbox "Cancelled" "Installation cancelled. You typed: '${confirmation}'"
            return "${TUI_BACK}"
        fi
    else
        dialog_yesno "Confirm Installation" \
            "Ready to begin installation. Continue?" "defaultno" \
            || return "${TUI_BACK}"
    fi

    # Countdown
    einfo "Installation starting in ${COUNTDOWN_DEFAULT} seconds..."
    # whiptail turns Ctrl+C off for as long as its window is open, and this is the last
    # chance to use it (void#56)
    if [[ "${DIALOG_CMD:-}" != "gum" ]]; then
        local left
        printf '\033[H\033[2J' >/dev/tty
        for (( left = COUNTDOWN_DEFAULT; left > 0; left-- )); do
            printf '\r  Installation will begin in %2d seconds. Press Ctrl+C to abort. ' "${left}" >/dev/tty
            sleep 1
        done
        echo "" >/dev/tty
        return "${TUI_NEXT}"
    fi
    (
        local i
        for (( i = COUNTDOWN_DEFAULT; i > 0; i-- )); do
            echo "$(( (COUNTDOWN_DEFAULT - i) * 100 / COUNTDOWN_DEFAULT ))"
            sleep 1
        done
        echo "100"
    ) | dialog_gauge "Starting Installation" \
        "Installation will begin in ${COUNTDOWN_DEFAULT} seconds...\nPress Ctrl+C to abort."

    return "${TUI_NEXT}"
}
