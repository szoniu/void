#!/usr/bin/env bash
# preset.sh — Export/import presets with hardware overlay
source "${LIB_DIR}/protection.sh"

# Hardware-specific variables that should be re-detected, not imported
readonly -a PRESET_HW_VARS=(
    GPU_VENDOR
    GPU_DEVICE_ID
    GPU_DEVICE_NAME
    GPU_DRIVER
    GPU_USE_NVIDIA_OPEN
    TARGET_DISK
    ESP_PARTITION
    ROOT_PARTITION
    SWAP_PARTITION
    ROOT_UUID
    ESP_UUID
    SWAP_UUID
    CREATED_ROOT
    ESP_REUSE
    ROOT_SIZE_MIB
    # Derived from THIS machine's panel resolution — a preset from a 4K MacBook
    # would otherwise install terminus-font and set ter-v32n on a 1366x768 laptop.
    CONSOLE_FONT
    BITLOCKER_DETECTED
    BITLOCKER_PARTITIONS
)

# Left out of a preset unless asked for: it goes to other machines and other people, and
# a hash can be tried at leisure by whoever has the file. Without them the wizard asks.
readonly -a PRESET_SECRET_VARS=(ROOT_PASSWORD_HASH USER_PASSWORD_HASH)

# preset_export <file> [with-passwords] — Save configuration as a portable preset
preset_export() {
    local file="$1"
    local dir var
    local -A left_out=()
    for var in "${PRESET_HW_VARS[@]}" "${PRESET_SECRET_VARS[@]}"; do left_out["${var}"]=1; done
    if [[ "${2:-}" == "with-passwords" ]]; then
        for var in "${PRESET_SECRET_VARS[@]}"; do unset "left_out[${var}]"; done
    fi
    dir="$(dirname "${file}")"
    mkdir -p "${dir}" || return 1

    # It can carry password hashes: a new file (mktemp makes it 0600) in place of the old
    # one, which may belong to somebody else and stay readable for them.
    # A directory is no place for it: mv would put it inside, under a random name.
    local new
    if [[ -d "${file}" ]]; then eerror "${file} is a directory"; return 1; fi
    new=$(mktemp "${file}.XXXXXX") || return 1

    {
        echo "#!/usr/bin/env bash"
        echo "# Void TUI Installer Preset"
        echo "# Exported: $(date -Iseconds)"
        echo "# Version: ${INSTALLER_VERSION}"
        echo "# Host: $(hostname 2>/dev/null || echo unknown)"
        echo "#"
        echo "# Hardware-specific values (will be re-detected on import):"
        local hw_var
        for hw_var in "${PRESET_HW_VARS[@]}"; do
            if [[ -n "${!hw_var+x}" ]]; then
                echo "# ${hw_var}=${!hw_var@Q}"
            fi
        done
        echo ""
        echo "# --- Portable configuration ---"
        if [[ "${2:-}" != "with-passwords" ]]; then echo "# Passwords are not stored here, the wizard asks for them."; fi

        for var in "${CONFIG_VARS[@]}"; do
            if [[ -n "${left_out[${var}]:-}" ]]; then continue; fi

            if [[ -n "${!var+x}" ]]; then
                echo "${var}=${!var@Q}"
            fi
        done
    } > "${new}" && mv -f "${new}" "${file}" || { rm -f "${new}"; return 1; }

    einfo "Preset exported to ${file}"
}

# preset_import — Load a preset and re-detect hardware
preset_import() {
    local file="$1"

    if [[ ! -f "${file}" ]]; then
        eerror "Preset file not found: ${file}"
        return 1
    fi

    # Save current hardware values
    local -A saved_hw=()
    local hw_var
    for hw_var in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${!hw_var+x}" ]]; then
            saved_hw["${hw_var}"]="${!hw_var}"
        fi
    done

    # Tools for hardware that the machine of the preset did not have: "no" is there
    # because nobody was asked, so it does not count (void#47). Written by hand, without
    # a word about the hardware, it does.
    local pair tool
    local -A no_answer=()
    while IFS= read -r tool; do no_answer["${tool}"]="${!tool:-}"; done < <(
        for pair in "${HW_TOOLS[@]}"; do unset "${pair%%:*}"; done
        config_load "${file}" >/dev/null 2>&1 || exit 0
        for pair in "${HW_TOOLS[@]}"; do
            hw_var="${pair%%:*}"
            if [[ "${!hw_var-1}" != "1" ]]; then echo "${pair#*:}"; fi
        done
    )


    # Passwords go with the user they were given to: loaded over another preset, one
    # without them gave its user the password of the previous one, and nobody was asked.
    local -A before=()
    for hw_var in "${PRESET_SECRET_VARS[@]}"; do before["${hw_var}"]="${!hw_var:-}"; unset "${hw_var}"; done

    # Load preset (only non-hardware values)
    if ! config_load "${file}"; then
        for hw_var in "${PRESET_SECRET_VARS[@]}"; do
            if [[ -n "${before[${hw_var}]}" ]]; then printf -v "${hw_var}" '%s' "${before[${hw_var}]}"; fi
        done
        return 1
    fi
    for tool in "${!no_answer[@]}"; do
        if [[ -n "${no_answer[${tool}]}" ]]; then printf -v "${tool}" '%s' "${no_answer[${tool}]}"; else unset "${tool}"; fi
    done

    # Restore hardware values (re-detected values take priority)
    for hw_var in "${PRESET_HW_VARS[@]}"; do
        if [[ -n "${saved_hw[${hw_var}]+x}" ]]; then
            printf -v "${hw_var}" '%s' "${saved_hw[${hw_var}]}"
            # Intentional indirect export of the variable *named* by ${hw_var}.
            # shellcheck disable=SC2163
            export "${hw_var}"
        else
            # Not known on this machine yet, so whatever the file says (a full
            # config instead of an exported preset) is about another one
            unset "${hw_var}"
        fi
    done

    einfo "Preset imported from ${file}"
    einfo "Hardware-specific values preserved from current detection"
}

# preset_compare — Compare preset with current config, return differences
#
# The preset is sourced in a subshell and compared there. Printing its values and reading
# them back line by line took the second line of a value for a name, and ${!name} runs a
# command standing in an index: FULLNAME=$'x\na[$(command)]=y'.
preset_compare() {
    local file="$1" safe_file var rc=0
    local -A now=()
    safe_file=$(mktemp "${TMPDIR:-/tmp}/void-preset-cmp.XXXXXX") || return 1
    for var in "${CONFIG_VARS[@]}"; do now["${var}"]="${!var:-}"; done

    if _config_plain_lines "${file}" > "${safe_file}"; then
        (
            # shellcheck disable=SC1090
            source "${safe_file}" 2>/dev/null
            for var in "${CONFIG_VARS[@]}"; do
                if [[ "${!var:-}" != "${now[${var}]}" ]]; then
                    echo "DIFF: ${var}: preset='${!var:-}' current='${now[${var}]}'"
                fi
            done
        )
    else
        rc=1
    fi
    rm -f "${safe_file}"
    return "${rc}"
}
