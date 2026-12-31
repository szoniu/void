#!/usr/bin/env bash
# tui/filesystem_select.sh — Filesystem selection: ext4 / btrfs / XFS
source "${LIB_DIR}/protection.sh"

# _btrfs_layout — The layout to offer: the one there is, not the default over it (void#41)
# $1 — filesystem before this screen. ext4 and XFS leave an empty layout behind, which
# says nothing about btrfs; with btrfs an empty one is a choice.
_btrfs_layout() {
    if [[ -z "${BTRFS_SUBVOLUMES+x}" || ( -z "${BTRFS_SUBVOLUMES}" && "$1" != "btrfs" ) ]]; then
        echo "${BTRFS_DEFAULT_SUBVOLUMES}"
    else
        echo "${BTRFS_SUBVOLUMES}"
    fi
}

# _btrfs_layout_text — "@:/:@home:/home" as lines of "  @  -> /" for a dialog
_btrfs_layout_text() {
    local -a parts
    local i
    IFS=':' read -ra parts <<< "$1"
    for (( i = 0; i < ${#parts[@]}; i += 2 )); do
        printf '  %-11s -> %s\\n' "${parts[i]}" "${parts[i+1]:-?}"
    done
}

screen_filesystem_select() {
    local fs_before="${FILESYSTEM:-}" layout
    # In manual mode, detect filesystem from already-formatted partition
    if [[ "${PARTITION_SCHEME:-}" == "manual" && -n "${ROOT_PARTITION:-}" ]]; then
        local detected_fs
        detected_fs=$(blkid -o value -s TYPE "${ROOT_PARTITION}" 2>/dev/null) || true
        if [[ -n "${detected_fs}" ]]; then
            FILESYSTEM="${detected_fs}"
            export FILESYSTEM
            einfo "Detected filesystem on ${ROOT_PARTITION}: ${FILESYSTEM}"

            # For btrfs, ask about subvolumes even in manual mode
            if [[ "${FILESYSTEM}" == "btrfs" ]]; then
                local without=""
                layout=$(_btrfs_layout "${fs_before}")
                if [[ -z "${layout}" ]]; then layout="${BTRFS_DEFAULT_SUBVOLUMES}" without="defaultno"; fi
                local make=0
                dialog_yesno "Btrfs Subvolumes" \
                    "Detected btrfs on ${ROOT_PARTITION}.\n\n\
Create these subvolumes?\n\n\
$(_btrfs_layout_text "${layout}")\n\
Select No to skip subvolume creation." "${without}" || make=$?
                if [[ ${make} -gt 1 ]]; then return "${TUI_BACK}"; fi    # Esc goes back
                if [[ ${make} -eq 0 ]]; then
                    BTRFS_SUBVOLUMES="${layout}"
                else
                    BTRFS_SUBVOLUMES=""
                fi
                export BTRFS_SUBVOLUMES
            else
                unset BTRFS_SUBVOLUMES
            fi

            return "${TUI_NEXT}"
        fi
    fi

    local current="${FILESYSTEM:-ext4}"
    local on_ext4="off" on_btrfs="off" on_xfs="off"
    case "${current}" in
        ext4)  on_ext4="on" ;;
        btrfs) on_btrfs="on" ;;
        xfs)   on_xfs="on" ;;
    esac

    local choice
    choice=$(dialog_radiolist "Root Filesystem" \
        "ext4"  "ext4 — stable, proven, recommended for beginners" "${on_ext4}" \
        "btrfs" "btrfs — snapshots, subvolumes, compression" "${on_btrfs}" \
        "xfs"   "XFS — high performance, good for large files" "${on_xfs}") \
        || return "${TUI_BACK}"

    if [[ -z "${choice}" ]]; then
        return "${TUI_BACK}"
    fi

    FILESYSTEM="${choice}"
    export FILESYSTEM

    # Btrfs subvolumes configuration
    if [[ "${FILESYSTEM}" == "btrfs" ]]; then
        local question="No btrfs subvolumes will be created, so no snapshots either.\n\nKeep it that way?"
        BTRFS_SUBVOLUMES=$(_btrfs_layout "${fs_before}")
        if [[ -n "${BTRFS_SUBVOLUMES}" ]]; then
            question="The following btrfs subvolumes will be created:\n\n$(_btrfs_layout_text "${BTRFS_SUBVOLUMES}")\nUse them?"
        fi

        local layout_ok=0
        dialog_yesno "Btrfs Subvolumes" "${question}" || layout_ok=$?
        if [[ ${layout_ok} -gt 1 ]]; then return "${TUI_BACK}"; fi    # Esc goes back
        if [[ ${layout_ok} -eq 1 ]]; then
            local custom
            custom=$(dialog_inputbox "Custom Subvolumes" \
                "Enter subvolumes (format: name:mountpoint pairs, colon-separated):\n\
Example: @:/:@home:/home:@var-log:/var/log\n\n\
Leave empty to install without subvolumes (no snapshots)." \
                "${BTRFS_SUBVOLUMES:-${BTRFS_DEFAULT_SUBVOLUMES}}") || return "${TUI_BACK}"
            BTRFS_SUBVOLUMES="${custom}"
        fi

        export BTRFS_SUBVOLUMES
    else
        # Not empty: with btrfs from a preset loaded later that would mean "no
        # subvolumes, by choice"
        unset BTRFS_SUBVOLUMES
    fi

    _screen_snapshots_prompt "${fs_before}" || return "${TUI_BACK}"
    _screen_luks_prompt || return "${TUI_BACK}"

    einfo "Filesystem: ${FILESYSTEM}, LUKS: ${LUKS_ENABLED:-no}"
    return "${TUI_NEXT}"
}

# _screen_snapshots_prompt — Offer snapper + grub-btrfs on btrfs layouts.
#
# Requires a @snapshots subvolume: snapper stores snapshots under /.snapshots,
# and without a dedicated subvolume there they would end up inside @ — which
# means every snapshot would contain the previous ones, and a rollback could
# not work.
_screen_snapshots_prompt() {
    if [[ "${FILESYSTEM:-}" != "btrfs" ]]; then
        ENABLE_SNAPPER="no"
        export ENABLE_SNAPPER
        return 0
    fi

    if [[ "${BTRFS_SUBVOLUMES:-}" != *"@snapshots"* ]]; then
        ENABLE_SNAPPER="no"
        export ENABLE_SNAPPER
        einfo "No @snapshots subvolume in the layout — snapshots not offered"
        return 0
    fi

    # With another filesystem before, "no" was not an answer but the only possibility
    local answer=0 was=""
    if [[ "${1:-}" == "btrfs" ]]; then was="${ENABLE_SNAPPER:-}"; fi
    dialog_yesno "Btrfs Snapshots" \
        "Set up automatic snapshots (snapper + grub-btrfs)?\n\n\
  - hourly timeline snapshot, daily cleanup (via cron)\n\
  - snapshots appear in the GRUB menu automatically\n\
  - 'xbps-snapshot -Su' wraps an update in two snapshots\n\n\
Useful on a rolling release: a bad update is one reboot\n\
away from being undone. Costs disk space — retention is\n\
5 hourly / 7 daily / 2 weekly / 1 monthly by default." \
        "$(cursor_on "${was}")" || answer=$?
    if [[ ${answer} -gt 1 ]]; then return 1; fi    # Esc goes back
    if [[ ${answer} -eq 0 ]]; then
        ENABLE_SNAPPER="yes"
    else
        ENABLE_SNAPPER="no"
    fi
    export ENABLE_SNAPPER

    return 0
}

# _screen_luks_prompt — Offer full-disk encryption for the root partition.
#
# Only offered for schemes where the installer creates the root filesystem:
# in manual mode the partition already exists (and may already be a container
# the user set up themselves), so the installer does not touch it.
#
# "no" is written down only when somebody has said it. Everywhere else the variable is
# unset, which means the same to the rest of the installer: the cursor of the question
# stands on the answer given before, and Enter must not leave a disk unencrypted because
# the window with the passphrase was cancelled.
_screen_luks_prompt() {
    if [[ "${PARTITION_SCHEME:-}" == "manual" ]]; then
        _luks_discards_off
        return 0
    fi

    # Void's live ISO ships cryptsetup in every flavour, but the installer
    # also runs from other live media.
    if [[ "${DRY_RUN:-0}" != "1" ]] && ! command -v cryptsetup >/dev/null 2>&1; then
        unset LUKS_ENABLED
        _luks_discards_off
        einfo "cryptsetup not available on this live medium — encryption not offered"
        return 0
    fi

    local warn=""
    if [[ "${APPLE_SPI_INPUT:-0}" == "1" ]]; then
        # The passphrase prompt runs from the initramfs, before the desktop
        # exists — on these Macs that only works because the SPI keyboard
        # modules are forced into the initramfs (lib/apple.sh).
        warn="\n\nThis Mac's keyboard is on SPI; the installer puts its\ndrivers in the initramfs so you can type the passphrase\nat boot. An external USB keyboard is a good backup.\n"
    fi

    # Esc goes back instead of counting as "no": leaving the disk unencrypted has to be
    # an answer, not an accident (void#56).
    local answer=0
    dialog_yesno "Disk Encryption (LUKS)" \
        "Encrypt the root partition with LUKS?\n\n\
Everything except the EFI partition is encrypted. You type\n\
a passphrase at every boot, before the system starts.\n\n\
There is NO recovery if the passphrase is lost.${warn}" \
        "$(cursor_on "${LUKS_ENABLED:-}")" || answer=$?
    if [[ ${answer} -gt 1 ]]; then return 1; fi

    if [[ ${answer} -eq 0 ]]; then
        LUKS_ENABLED="yes"
        export LUKS_ENABLED

        if ! luks_prompt_passphrase; then
            unset LUKS_ENABLED
            _luks_discards_off
            return 1
        fi

        _screen_luks_discards_prompt || return 1
    else
        LUKS_ENABLED="no"
        export LUKS_ENABLED
        _luks_discards_off
    fi

    return 0
}

# _luks_discards_off — Keep the discard setting from surviving a path where
# encryption ends up disabled. The variable is in CONFIG_VARS, so a preset or
# an earlier pass through this screen can carry a stale "yes" into a run with
# no container at all — which validate_config then rejects.
_luks_discards_off() {
    LUKS_ALLOW_DISCARDS="no"
    export LUKS_ALLOW_DISCARDS
    return 0
}

# _screen_luks_discards_prompt — TRIM on the encrypted root (Forgejo #25).
#
# dm-crypt does not pass discard through unless the mapping is opened with
# allow-discards, so on an encrypted install the weekly fstrim job trims
# nothing but the ESP. Turning it on is a real trade-off, not a detail:
# discard reveals which blocks are in use through the encryption layer, which
# is why cryptsetup and every distribution default to off. Hence an explicit
# question with the selection parked on No, plus a line in the summary.
_screen_luks_discards_prompt() {
    # A spinning disk has nothing to trim, and setup_periodic_trim() returns
    # before it even writes the cron job there — asking would offer a security
    # trade-off in exchange for nothing. Say so rather than presenting a choice
    # whose "yes" branch is inert.
    if declare -F _disk_is_rotational >/dev/null \
        && [[ -n "${TARGET_DISK:-}" ]] \
        && _disk_is_rotational "${TARGET_DISK}"; then
        LUKS_ALLOW_DISCARDS="no"
        export LUKS_ALLOW_DISCARDS
        einfo "${TARGET_DISK} is a rotational disk — TRIM does not apply, not asking"
        return 0
    fi

    local answer=0
    dialog_yesno "TRIM on the Encrypted Disk" \
        "Allow TRIM (discard) on the encrypted root?\n\n\
Without it the weekly TRIM job cannot reach anything on\n\
the encrypted disk — on an SSD that means write speed\n\
degrading over time and cells wearing out faster.\n\n\
With it, someone with access to the powered-off disk can\n\
see HOW MUCH space is used and roughly where, and can\n\
often tell the filesystem type — without the passphrase.\n\
The data itself stays encrypted either way.\n\n\
Say yes on a laptop SSD you care about keeping fast.\n\
Say no if the disk may end up in someone else's hands\n\
and even the used-block map matters." "defaultno" || answer=$?
    if [[ ${answer} -gt 1 ]]; then return 1; fi    # Esc goes back
    if [[ ${answer} -eq 0 ]]; then
        LUKS_ALLOW_DISCARDS="yes"
        ewarn "TRIM enabled on the encrypted root — the used-block map is visible"
    else
        LUKS_ALLOW_DISCARDS="no"
    fi
    export LUKS_ALLOW_DISCARDS

    return 0
}
