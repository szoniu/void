#!/usr/bin/env bash
# swap.sh — Swap configuration for Void Linux (zram, partition, file)
source "${LIB_DIR}/protection.sh"

# swap_setup — Configure swap based on SWAP_TYPE
swap_setup() {
    local swap_type="${SWAP_TYPE:-none}"

    case "${swap_type}" in
        zram)
            _setup_zram
            ;;
        partition)
            _setup_swap_partition
            ;;
        file)
            _setup_swap_file
            ;;
        none)
            einfo "No swap configured"
            ;;
        *)
            ewarn "Unknown swap type: ${swap_type}"
            ;;
    esac
}

# _setup_zram — Configure zram swap using zramen
_setup_zram() {
    einfo "Setting up zram swap (zramen)..."

    try "Installing zramen" xbps-install -y zramen

    _zram_use_zstd

    # Enable zramen runit service
    _enable_service "zramen"

    einfo "zram swap configured"
}

# _zram_use_zstd — zstd zamiast domyślnego lz4 (lepsza kompresja)
# Usługa zramen czyta wyłącznie /etc/sv/zramen/conf. To conf_file pakietu, więc
# aktualizacja go nie nadpisze. Rozmiar zostaje domyślny: 25% RAM-u.
# ZRAM_ROOT: jak SERVICE_ROOT, pusty na prawdziwej instalacji.
_zram_use_zstd() {
    local conf="${ZRAM_ROOT:-}/etc/sv/zramen/conf"

    if [[ ! -f "${conf}" ]]; then
        ewarn "No ${conf} — zram stays on zramen's default algorithm"
        return 0
    fi
    sed -i '/^export ZRAM_COMP_ALGORITHM=/d' "${conf}"
    echo 'export ZRAM_COMP_ALGORITHM=zstd' >> "${conf}"
}

# _setup_swap_partition — Enable swap partition
_setup_swap_partition() {
    local swap_part="${SWAP_PARTITION:-}"

    if [[ -z "${swap_part}" ]]; then
        ewarn "No swap partition specified"
        return 0
    fi

    einfo "Enabling swap partition: ${swap_part}"

    # Normally there is nothing left to do: the disk plan has formatted the
    # partition and mount_filesystems has switched it on. mkswap fails on an
    # active one, and on an inactive one it would change the UUID that fstab
    # already points at — so only a partition without a swap signature gets it.
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        if swap_is_active "${swap_part}"; then
            einfo "Swap partition ${swap_part} is already active"
            return 0
        fi
        local content
        content=$(_device_content "${swap_part}")
        case "${content}" in
            swap)  ;;
            blank) try "Formatting swap partition" mkswap "${swap_part}" ;;
            *)     ewarn "${swap_part} holds ${content}, not swap. It was not formatted and is not used"; return 0 ;;
        esac
        try "Activating swap partition" swapon "${swap_part}"
    fi

    einfo "Swap partition enabled"
}

# _setup_swap_file — Create and enable swap file
#
# On btrfs it gets a subvolume of its own: with an active swap file in it a subvolume
# cannot be snapshotted ("Text file busy"), so with the file in @ every snapshot of
# snapper failed (void#47, checked on a machine 30.12.2026). A nested subvolume is not
# part of the snapshot. SWAP_ROOT: like SERVICE_ROOT, empty in a real installation.
_setup_swap_file() {
    local size_mib="${SWAP_SIZE_MIB:-${SWAP_DEFAULT_SIZE_MIB}}"
    local root="${SWAP_ROOT:-}" swap_file="/var/swapfile" dir="/var/swap"
    if [[ "${FILESYSTEM:-ext4}" == "btrfs" ]]; then swap_file="${dir}/swapfile"; fi

    einfo "Creating ${size_mib} MiB swap file..."

    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        # The phase was cut off after it had made one: the size may be another now
        if [[ -e "${root}${swap_file}" ]]; then
            swapoff "${root}${swap_file}" 2>/dev/null || true
            rm -f "${root}${swap_file}"
        fi
        if [[ "${FILESYSTEM:-ext4}" == "btrfs" ]]; then
            # Made in @ by an earlier version of the installer, before it was cut off
            if [[ -e "${root}/var/swapfile" ]]; then
                swapoff "${root}/var/swapfile" 2>/dev/null || true
                rm -f "${root}/var/swapfile"
                sed -i '\|^/var/swapfile[[:space:]]|d' "${root}/etc/fstab"
            fi
            # A plain directory there is what a snapshot leaves in place of the subvolume;
            # the file in it would be in @ again
            if [[ -d "${root}${dir}" ]] && ! _is_btrfs_subvolume "${root}${dir}"; then rmdir "${root}${dir}" 2>/dev/null || true; fi
            if [[ ! -d "${root}${dir}" ]]; then
                try "Creating a subvolume for the swap file" btrfs subvolume create "${root}${dir}"
            fi
            chmod 700 "${root}${dir}"
            # btrfs requires special handling for swap files
            try "Creating btrfs swap file" \
                btrfs filesystem mkswapfile --size "${size_mib}m" "${root}${swap_file}"
        else
            install -m 0600 /dev/null "${root}${swap_file}"
            try "Allocating swap file" \
                dd if=/dev/zero of="${root}${swap_file}" bs=1M count="${size_mib}" status=progress
            try "Formatting swap file" mkswap "${root}${swap_file}"
        fi

        try "Activating swap file" swapon "${root}${swap_file}"

        # Add to fstab, once. nofail: the root of a snapshot has this line but not the
        # file, and Void ends in an emergency shell when "swapon -a" fails.
        if ! grep -q "^${swap_file}[[:space:]]" "${root}/etc/fstab" 2>/dev/null; then
            echo "${swap_file}    none    swap    sw,nofail    0 0" >> "${root}/etc/fstab"
        fi
    fi

    einfo "Swap file created: ${swap_file} (${size_mib} MiB)"
}
