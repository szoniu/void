#!/usr/bin/env bash
# config.sh — Save/load configuration using ${VAR@Q} quoting
source "${LIB_DIR}/protection.sh"

# config_save — Serialize all CONFIG_VARS to a sourceable bash file
config_save() {
    local file="${1:-${CONFIG_FILE}}"
    local dir
    dir="$(dirname "${file}")"
    mkdir -p "${dir}"

    # A new file put in place of the old one: this may be the only copy on the disk
    # being installed, and a crash in the middle of writing would leave half of it.
    # mktemp makes it 0600 — it contains password hashes.
    local new
    new=$(mktemp "${file}.XXXXXX") || return 1
    (
        {
            echo "#!/usr/bin/env bash"
            echo "# Void TUI Installer configuration"
            echo "# Generated: $(date -Iseconds)"
            echo "# Version: ${INSTALLER_VERSION}"
            echo ""

            local var
            for var in "${CONFIG_VARS[@]}"; do
                if [[ -n "${!var+x}" ]]; then
                    # Use ${VAR@Q} for safe quoting
                    echo "${var}=${!var@Q}"
                fi
            done
        } > "${new}"
    )
    sync "${new}" 2>/dev/null || true
    mv -f "${new}" "${file}"

    einfo "Configuration saved to ${file}"
}

# _config_plain_lines <file> — Its assignments to known variables, safe to source
#
# The file can be somebody else's preset and the installer runs as root, so the value
# must be text and nothing else: what config_save writes ('…' and $'…'), "…" with
# nothing to expand in it, or a plain word. Checking the name alone let
# HOSTNAME="$(command)" through (void#40). Returns 1 when any line is not like that.
#
# Blank means space and tab here, not [[:space:]]: to bash a CR is part of the word, so
# after it "#" starts no comment. Comments are not passed on at all.
# Names of the options that the last file had and this version does not, for a window
_CONFIG_DROPPED=""
_config_plain_lines() {
    _CONFIG_DROPPED=""
    local file="$1" line name bad=0 line_num=0
    local q="'" value assignment
    value="([[:alnum:]_@%+=:,./^-]|\\\\${q}|${q}[^${q}]*${q}|[\$]${q}([^${q}\\\\]|\\\\.)*${q}|\"[^\"\$\`\\\\]*\")*"
    assignment="^[ "$'\t'"]*(export[ "$'\t'"]+)?([A-Z_][A-Z0-9_]*)=(${value})([ "$'\t'"]+#.*)?[ "$'\t'"]*\$"

    [[ -r "${file}" ]] || return 1
    while IFS= read -r line || [[ -n "${line}" ]]; do
        (( line_num++ )) || true
        line="${line%$'\r'}"     # a file saved on Windows
        if [[ "${line}" =~ ^[[:space:]]*(#|$) ]]; then continue; fi

        name="${line#"${line%%[![:space:]]*}"}"
        if [[ "${name}" =~ ^export[[:space:]]+(.*)$ ]]; then name="${BASH_REMATCH[1]}"; fi
        name="${name%%[!A-Za-z0-9_]*}"
        if [[ " ${CONFIG_VARS[*]} " != *" ${name} "* ]]; then
            # An option of an older version that was off anyway is not worth a warning
            if [[ "${line#*=}" =~ ^(\'\'|\"\"|\'no\'|\"no\"|no)?[[:blank:]]*(#.*)?$ ]]; then
                elog "Unknown variable at line ${line_num}: ${name}, not in use (skipping)"
            else
                ewarn "Unknown variable at line ${line_num}: ${name} (skipping)"
                _CONFIG_DROPPED+="  ${name:-line ${line_num}}\n"
            fi
        elif [[ "${line}" =~ ${assignment} ]]; then
            printf '%s=%s\n' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
        else
            eerror "Line ${line_num} of ${file}: the value of ${name} is not plain text. Write it in single quotes, without \$( ) and variables"
            bad=1
        fi
    done < "${file}"
    return "${bad}"
}

# _config_values_fit <plain lines> — Do the values stay text where they are used?
#
# Sizes are compared as numbers, and bash works those out, a command in an index
# included. Others end up in /etc/rc.conf or /etc/default/grub, which are shell scripts
# of the installed system. So: digits, or nothing a shell would act on. A hash goes to
# chpasswd as "user:hash", where a second line would set the password of root. Panel
# settings go on the kernel command line, where a space starts another parameter. Free
# text (names of people and devices) never gets into such a place.
_config_values_fit() (
    bad=0
    # shellcheck disable=SC1090  # assignments of plain text only, and in a subshell
    source "$1"
    while IFS='=' read -r name _; do
        value="${!name}"
        # A word starting with "-" is an option to the package manager, another
        # repository for instance
        if [[ "${name}" =~ ^(EXTRA_PACKAGES|DESKTOP_EXTRAS)$ && ( " ${value}" == *[[:space:]]-* || "${value}" == *[*?[]* ) ]]; then
            eerror "${name} must not contain options or patterns, only names"
            bad=1; continue
        fi
        case "${name}" in
            SWAP_SIZE_MIB|SHRINK_NEW_SIZE_MIB|ROOT_SIZE_MIB)
                if [[ "${value}" =~ ^(0|[1-9][0-9]*)?$ ]]; then continue; fi
                eerror "${name} has to be a number" ;;
            *_PASSWORD_HASH)
                if [[ "${value}" =~ ^[]A-Za-z0-9./\$=,\!*_[-]*$ ]]; then continue; fi
                eerror "${name} has to be a password hash" ;;
            UMPC_PANEL_ORIENTATION|UMPC_VIDEO_CONNECTOR|UMPC_FBCON_ROTATE)
                if [[ "${value}" =~ ^[A-Za-z0-9_.-]*$ ]]; then continue; fi
                eerror "${name} has to be one plain word" ;;
            KEYMAP|LOCALE|CONSOLE_FONT)     # sed puts them in place, and "e" in sed runs a command
                if [[ "${value}" =~ ^[A-Za-z0-9_.-]*$ || ( "${name}" == "LOCALE" && "${value}" =~ ^[A-Za-z0-9_.@-]*$ ) ]]; then continue; fi
                eerror "${name} has to be one plain word" ;;
            TARGET_DISK|*_PARTITION)
                if [[ "${value}" =~ ^(/[A-Za-z0-9_./:@+=,-]+)?$ ]]; then continue; fi
                eerror "${name} has to be the path of a device" ;;
            USER_FULLNAME|DETECTED_OSES_SERIALIZED|*_DEVICE_NAME|*_MODEL|UMPC_VENDOR)
                continue ;;
            *)  if [[ "${value}" != *[\$\`\"\\\'[:cntrl:]]* ]]; then continue; fi
                eerror "${name} must not contain quotes, \$, \`, \\ or control characters" ;;
        esac
        bad=1
    done < "$1"
    exit "${bad}"
)

# config_is_safe <file> — Would config_load take it?
config_is_safe() {
    local plain rc=0
    plain=$(mktemp "${TMPDIR:-/tmp}/void-config-check.XXXXXX") || return 1
    _config_plain_lines "$1" > "${plain}" && _config_values_fit "${plain}" || rc=1
    rm -f "${plain}"
    return "${rc}"
}

# config_is_ours <file> — Was it put there by root, or by whoever runs this?
#
# The file of a fixed name in /tmp can be anybody's, and plain values are enough for harm:
# another disk, the hash of somebody else's password. sudo and doas say who has asked, so
# --configure as a user and then "sudo ./install.sh --install" works. ls, because every
# system has its own stat.
config_is_ours() {
    local mode owner asked="${SUDO_UID:-}"
    [[ -f "$1" && ! -L "$1" ]] || return 1
    read -r mode _ owner _ <<< "$(command ls -ldn "$1" 2>/dev/null)" || return 1
    if [[ "${mode:5:1}" == "w" || "${mode:8:1}" == "w" ]]; then return 1; fi     # others can write to it
    if [[ -z "${asked}" && -n "${DOAS_USER:-}" ]]; then asked=$(id -u "${DOAS_USER}" 2>/dev/null) || asked=""; fi
    [[ "${owner}" == "0" || "${owner}" == "${EUID}" ]] || [[ "${EUID}" == "0" && -n "${asked}" && "${owner}" == "${asked}" ]]
}

# require_own_config — Stop at a config nobody has named and somebody else has written
#
# One that is not there stops it as well: let through, it could be put there by somebody
# else before config_load reads it.
require_own_config() {
    if [[ ! -e "${CONFIG_FILE}" && ! -L "${CONFIG_FILE}" ]]; then die "Configuration file not found: ${CONFIG_FILE}. Make one with ./install.sh --configure, or name yours with --config"; fi
    if config_is_ours "${CONFIG_FILE}"; then return 0; fi
    die "${CONFIG_FILE} was not written by root or by you, or others can change it. Nothing was changed. If it is the one you want, look into it and name it: ./install.sh --install --config ${CONFIG_FILE}"
}

# say_dropped_options <file> — After config_load: a window with what was chosen in an older
# version and is gone, or a slip of the pen. Nobody is there to close it in an unattended
# run, the warning is in the log.
say_dropped_options() {
    if [[ -z "${_CONFIG_DROPPED}" || "${NON_INTERACTIVE:-0}" == "1" ]]; then return 0; fi
    dialog_msgbox "Not in This Installer" "$1 is loaded, except for what this version does not have:\n\n${_CONFIG_DROPPED%\\n}" || true
}

# config_load — Load configuration from file
config_load() {
    local file="${1:-${CONFIG_FILE}}"

    if [[ ! -f "${file}" ]]; then
        eerror "Configuration file not found: ${file}"
        return 1
    fi

    # Only what has passed the check is sourced, and nothing of the file is taken when
    # a single line has not: half a configuration is worse than none.
    local safe_file
    safe_file=$(mktemp "${TMPDIR:-/tmp}/void-config-safe.XXXXXX") || return 1
    if ! _config_plain_lines "${file}" > "${safe_file}" || ! _config_values_fit "${safe_file}"; then
        rm -f "${safe_file}"
        eerror "Nothing was loaded from ${file}"
        return 1
    fi
    # shellcheck disable=SC1090
    source "${safe_file}"
    rm -f "${safe_file}"

    # A btrfs config that never set a layout (a hand-written preset, or one saved
    # after the preset skip jumped over the filesystem screen) would otherwise
    # reach mount_filesystems with no subvolumes: nothing gets created and
    # `mount -o subvol=@` fails right after mkfs. Unset means "never chosen", so
    # take the default the screen offers; an explicit empty value (the user
    # declined subvolumes) is kept.
    if [[ "${FILESYSTEM:-}" == "btrfs" && -z "${BTRFS_SUBVOLUMES+x}" ]]; then
        BTRFS_SUBVOLUMES="${BTRFS_DEFAULT_SUBVOLUMES}"
        export BTRFS_SUBVOLUMES
        einfo "No btrfs subvolume layout in ${file} — using the default"
    fi

    einfo "Configuration loaded from ${file}"
}

# config_get — Get a config variable value (for external scripts)
config_get() {
    local var="$1"
    echo "${!var:-}"
}

# config_set — Set a config variable
config_set() {
    local var="$1" value="$2"

    # Validate variable name is in CONFIG_VARS
    local found=0
    local known_var
    for known_var in "${CONFIG_VARS[@]}"; do
        if [[ "${var}" == "${known_var}" ]]; then
            found=1
            break
        fi
    done

    if [[ ${found} -eq 0 ]]; then
        ewarn "Setting unknown config variable: ${var}"
    fi

    printf -v "${var}" '%s' "${value}"
    # Intentional indirect export of the variable *named* by ${var}.
    # shellcheck disable=SC2163
    export "${var}"
}

# config_dump — Print current configuration to stdout
config_dump() {
    local var
    for var in "${CONFIG_VARS[@]}"; do
        if [[ -n "${!var+x}" ]]; then
            echo "${var}=${!var@Q}"
        fi
    done
}

# config_diff — Compare two config files, showing differences
config_diff() {
    local file1="$1" file2="$2"
    diff --unified=0 \
        <(sort "${file1}" | grep -v '^#' | grep -v '^$') \
        <(sort "${file2}" | grep -v '^#' | grep -v '^$') || true
}

# validate_config — Check configuration consistency before installation
# Prints error messages to stdout. Returns 0 if valid, 1 if errors found.
#
# _validate_phase_pending — is the phase that consumes a field still ahead?
#
# In "full" mode every phase is ahead by definition. In "resume" mode the
# answer comes from the checkpoints, which _recover_resume_data() has already
# copied into CHECKPOINT_DIR by the time the gate runs (lib/utils.sh) — so a
# field whose phase is done is not demanded. Unknown state answers "pending",
# which is the strict side.
_validate_phase_pending() {
    local mode="$1" phase="$2"
    [[ "${mode}" != "resume" ]] && return 0
    declare -F checkpoint_reached >/dev/null || return 0
    checkpoint_reached "${phase}" && return 1
    return 0
}

# _matches_ascii <text> <pattern> — With [a-z] meaning those 26 letters
# In en_US.UTF-8 bash counts "ł" among them, and useradd does not.
_matches_ascii() {
    local LC_ALL=C
    [[ "$1" =~ $2 ]]
}

# $1 — validation mode:
#   full   (default) every field the wizard collects must be present. Used by
#          the summary screen and by --install, where the config file is
#          expected to be complete.
#   resume a field is demanded only while the phase that consumes it is still
#          ahead. An inferred --resume config cannot recover USERNAME or the
#          password hashes (nothing readable stores them) and never sets
#          GPU_VENDOR at all — there is no _infer_* for it, because the value
#          comes from detect_gpu(), which only the wizard runs. Demanding those
#          would turn every inferred resume into a full wizard run, i.e. break
#          the recovery path this gate exists to protect. Keying on the
#          checkpoint rather than on "MODE=resume" also closes the opposite
#          hole: a resume that crashed BEFORE the users phase still has to
#          carry account fields, or it would install a system nobody can log
#          into. Every other check applies in both modes: enums, formats,
#          block devices and cross-field consistency are what actually stand
#          between a hand-edited value and a destructive phase.
validate_config() {
    local mode="${1:-full}"
    local -a errors=()

    # --- Required variables (must be non-empty) ---
    local -a required=(TARGET_DISK FILESYSTEM)
    _validate_phase_pending "${mode}" "system_config" && required+=(HOSTNAME TIMEZONE LOCALE)
    _validate_phase_pending "${mode}" "kernel"        && required+=(KERNEL_TYPE)
    _validate_phase_pending "${mode}" "desktop"       && required+=(GPU_VENDOR)
    _validate_phase_pending "${mode}" "users"         && required+=("${ACCOUNT_VARS[@]}")
    local var
    for var in "${required[@]}"; do
        if [[ -z "${!var:-}" ]]; then
            errors+=("${var} is required but not set")
        fi
    done

    # The rule of useradd, without the leading underscore: Void names its own accounts
    # that way. Found out only by the users phase, the disk would be erased already.
    # Later the account is there, and its name no longer ours to judge.
    if [[ -n "${USERNAME:-}" ]] && _validate_phase_pending "${mode}" "users"; then
        if ! _matches_ascii "${USERNAME}" '^[a-z][a-z0-9_-]{0,31}$'; then
            errors+=("USERNAME='${USERNAME}' — lowercase letters, digits, underscore and hyphen, a letter first")
        elif [[ " ${SYSTEM_ACCOUNTS} " == *" ${USERNAME} "* ]]; then
            errors+=("USERNAME='${USERNAME}' — Void uses this name for a system account")
        fi
    fi

    # --- Enum validation (only check if non-empty) ---
    if [[ -n "${PARTITION_SCHEME:-}" ]] && \
       [[ "${PARTITION_SCHEME}" != "auto" && "${PARTITION_SCHEME}" != "dual-boot" && "${PARTITION_SCHEME}" != "manual" ]]; then
        errors+=("PARTITION_SCHEME='${PARTITION_SCHEME}' — must be auto, dual-boot, or manual")
    fi

    if [[ -n "${FILESYSTEM:-}" ]] && \
       [[ "${FILESYSTEM}" != "ext4" && "${FILESYSTEM}" != "btrfs" && "${FILESYSTEM}" != "xfs" ]]; then
        errors+=("FILESYSTEM='${FILESYSTEM}' — must be ext4, btrfs, or xfs")
    fi

    if [[ -n "${SWAP_TYPE:-}" ]] && \
       [[ "${SWAP_TYPE}" != "zram" && "${SWAP_TYPE}" != "partition" && "${SWAP_TYPE}" != "file" && "${SWAP_TYPE}" != "none" ]]; then
        errors+=("SWAP_TYPE='${SWAP_TYPE}' — must be zram, partition, file, or none")
    fi

    if [[ -n "${KERNEL_TYPE:-}" ]] && \
       [[ "${KERNEL_TYPE}" != "mainline" && "${KERNEL_TYPE}" != "lts" && "${KERNEL_TYPE}" != "surface-patched" ]]; then
        errors+=("KERNEL_TYPE='${KERNEL_TYPE}' — must be mainline, lts, or surface-patched")
    fi

    if [[ "${ENABLE_SECUREBOOT:-no}" == "yes" && -z "${ESP_PARTITION:-}" ]]; then
        errors+=("ENABLE_SECUREBOOT=yes requires ESP_PARTITION to be set")
    fi

    if [[ "${ENABLE_SNAPPER:-no}" != "no" && "${ENABLE_SNAPPER:-no}" != "yes" ]]; then
        errors+=("ENABLE_SNAPPER='${ENABLE_SNAPPER}' — must be yes or no")
    fi

    if [[ "${ENABLE_SNAPPER:-no}" == "yes" && "${FILESYSTEM:-}" != "btrfs" ]]; then
        errors+=("ENABLE_SNAPPER=yes requires FILESYSTEM=btrfs (got '${FILESYSTEM:-unset}')")
    fi

    # /.snapshots has to be its own subvolume (see _screen_snapshots_prompt).
    # An unset layout is fine: config_load fills in the default, which has it.
    if [[ "${ENABLE_SNAPPER:-no}" == "yes" && "${FILESYSTEM:-}" == "btrfs" ]] && \
       [[ "${BTRFS_SUBVOLUMES-${BTRFS_DEFAULT_SUBVOLUMES}}" != *"@snapshots"* ]]; then
        errors+=("ENABLE_SNAPPER=yes requires a @snapshots subvolume in BTRFS_SUBVOLUMES")
    fi

    if [[ "${WAYLAND_ONLY:-no}" != "no" && "${WAYLAND_ONLY:-no}" != "yes" ]]; then
        errors+=("WAYLAND_ONLY='${WAYLAND_ONLY}' — must be yes or no")
    fi

    if [[ "${LUKS_ENABLED:-no}" != "no" && "${LUKS_ENABLED:-no}" != "yes" ]]; then
        errors+=("LUKS_ENABLED='${LUKS_ENABLED}' — must be yes or no")
    fi

    if [[ "${LUKS_ALLOW_DISCARDS:-no}" != "no" && "${LUKS_ALLOW_DISCARDS:-no}" != "yes" ]]; then
        errors+=("LUKS_ALLOW_DISCARDS='${LUKS_ALLOW_DISCARDS}' — must be yes or no")
    fi

    # A stale yes from a preset would otherwise sit in the config claiming a
    # security trade-off that nothing acts on — the option only has meaning
    # for a container this installer opens.
    if [[ "${LUKS_ALLOW_DISCARDS:-no}" == "yes" && "${LUKS_ENABLED:-no}" != "yes" ]]; then
        errors+=("LUKS_ALLOW_DISCARDS=yes requires LUKS_ENABLED=yes")
    fi

    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        # ROOT_PARTITION is the mapper device once LUKS is planned; the raw
        # partition must still be recorded, otherwise crypttab and the GRUB
        # cmdline have no UUID to point at.
        #
        # But it is disk_plan_auto/disk_plan_dualboot that assign it, and those
        # run from disk_execute_plan — i.e. AFTER this gate on every path,
        # including the summary screen. Demanding it unconditionally rejected
        # every fresh LUKS install at the summary, with no way forward but
        # editing the config by hand. So the check keys on the state that
        # proves the plan already ran: ROOT_PARTITION pointing at a mapper
        # node. Then an empty LUKS_PARTITION is a real defect.
        if [[ -z "${LUKS_PARTITION:-}" ]] && [[ "${PARTITION_SCHEME:-}" != "manual" ]] && \
           [[ "${ROOT_PARTITION:-}" == /dev/mapper/* ]]; then
            errors+=("LUKS_ENABLED=yes and root is ${ROOT_PARTITION}, but LUKS_PARTITION is empty")
        fi
        if [[ "${PARTITION_SCHEME:-}" == "manual" ]]; then
            errors+=("LUKS is not supported with manual partitioning — set up the container yourself and choose 'no'")
        fi
    fi

    if [[ -n "${DESKTOP_TYPE:-}" ]] && \
       [[ "${DESKTOP_TYPE}" != "kde" && "${DESKTOP_TYPE}" != "gnome" ]]; then
        errors+=("DESKTOP_TYPE='${DESKTOP_TYPE}' — must be kde or gnome")
    fi

    if [[ -n "${GPU_VENDOR:-}" ]] && \
       [[ "${GPU_VENDOR}" != "nvidia" && "${GPU_VENDOR}" != "amd" && "${GPU_VENDOR}" != "intel" && "${GPU_VENDOR}" != "none" && "${GPU_VENDOR}" != "unknown" ]]; then
        errors+=("GPU_VENDOR='${GPU_VENDOR}' — must be nvidia, amd, intel, none, or unknown")
    fi

    # --- Format validation ---
    # Hostname: RFC 1123
    if [[ -n "${HOSTNAME:-}" ]] && _validate_phase_pending "${mode}" "system_config" && \
       ! _matches_ascii "${HOSTNAME}" '^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$'; then
        errors+=("HOSTNAME='${HOSTNAME}' — invalid (RFC 1123: alphanumeric + hyphens, 1-63 chars)")
    fi

    # A colon separates /etc/passwd fields, so useradd rejects it
    if [[ "${USER_FULLNAME:-}" == *[:$'\n']* ]]; then
        errors+=("USER_FULLNAME — cannot contain a colon or a line break")
    fi

    # Locale: xx_XX.UTF-8
    # A console font name is used as a GLOB (compgen -G) and as a sed replacement
    # in system_set_console_font. Catching it here means a bad value from a
    # hand-edited preset or an inferred --resume config fails the pre-flight gate
    # instead of silently doing nothing halfway through the chroot.
    if [[ -n "${CONSOLE_FONT:-}" ]] && \
       [[ ! "${CONSOLE_FONT}" =~ ^[A-Za-z0-9._-]+$ ]]; then
        errors+=("CONSOLE_FONT='${CONSOLE_FONT}' — only letters, digits, dot, underscore and hyphen")
    fi

    if [[ -n "${LOCALE:-}" ]] && \
       [[ ! "${LOCALE}" =~ ^[a-z]{2}_[A-Z]{2}\.UTF-8$ ]]; then
        errors+=("LOCALE='${LOCALE}' — must match xx_XX.UTF-8 format")
    fi

    # Mirror must be https:// — the ROOTFS is authenticated only by a checksum
    # file fetched from the same mirror, so plain http is a MITM hole. http://
    # is auto-upgraded by void_mirror() at runtime; any other scheme is fatal.
    if [[ -n "${MIRROR_URL:-}" ]] && \
       [[ ! "${MIRROR_URL}" =~ ^https?:// ]]; then
        errors+=("MIRROR_URL='${MIRROR_URL}' — must be an http(s):// URL (https strongly preferred)")
    fi

    # --- Block device checks (skip in DRY_RUN) ---
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        if [[ -n "${TARGET_DISK:-}" && "${PARTITION_SCHEME:-auto}" != "manual" ]] && \
           [[ ! -b "${TARGET_DISK}" ]]; then
            errors+=("TARGET_DISK='${TARGET_DISK}' — block device does not exist")
        elif [[ -n "${TARGET_DISK:-}" && "${PARTITION_SCHEME:-auto}" != "manual" ]]; then
            local problem
            problem=$(disk_problem "${TARGET_DISK}" "${PARTITION_SCHEME:-auto}")
            if [[ -n "${problem}" ]]; then errors+=("TARGET_DISK='${TARGET_DISK}' ${problem}"); fi
        fi

        if [[ "${PARTITION_SCHEME:-}" == "dual-boot" && "${ESP_REUSE:-no}" == "yes" ]] && \
           [[ -n "${ESP_PARTITION:-}" && ! -b "${ESP_PARTITION}" ]]; then
            errors+=("ESP_PARTITION='${ESP_PARTITION}' — block device does not exist")
        fi

        # An encrypted root is /dev/mapper/<name>, and that node does not
        # exist until screen_progress opens the container — which happens
        # AFTER this gate, on purpose (unlocking prompts for a passphrase and
        # touches the disk; validation comes first). So a missing mapper node
        # is not a configuration error here. The raw partition underneath is,
        # and it exists regardless of the container's state — so a typo in a
        # hand-edited preset is still caught, just on the field that can
        # actually be checked at this point.
        if [[ "${PARTITION_SCHEME:-}" == "dual-boot" ]]; then
            if [[ "${LUKS_ENABLED:-no}" == "yes" && "${ROOT_PARTITION:-}" == /dev/mapper/* ]]; then
                if [[ -n "${LUKS_PARTITION:-}" && ! -b "${LUKS_PARTITION}" ]]; then
                    errors+=("LUKS_PARTITION='${LUKS_PARTITION}' — block device does not exist")
                fi
            elif [[ -n "${ROOT_PARTITION:-}" && ! -b "${ROOT_PARTITION}" ]]; then
                errors+=("ROOT_PARTITION='${ROOT_PARTITION}' — block device does not exist")
            fi
        fi
    fi

    # --- Cross-field logic ---
    # Pages of memory are written to swap, keys and passwords among them. A partition next
    # to the encrypted root keeps them readable for anybody who has the disk. One that an
    # installation begun earlier has made already does not stop --resume.
    if [[ "${LUKS_ENABLED:-no}" == "yes" && "${SWAP_TYPE:-}" == "partition" ]] && \
       _validate_phase_pending "${mode}" "disks" && \
       ! { [[ -n "${SWAP_PARTITION:-}" ]] && declare -F resuming_in_wizard >/dev/null && resuming_in_wizard; }; then
        errors+=("SWAP_TYPE=partition — not encrypted, next to an encrypted root. Use zram or file")
    fi

    # The size is needed only to make it. Read back from the installed system there is
    # none, and --resume opened the wizard for nothing.
    if [[ "${SWAP_TYPE:-}" == "file" ]] && _validate_phase_pending "${mode}" "swap_setup" && \
       [[ ! "${SWAP_SIZE_MIB:-}" =~ ^[1-9][0-9]*$ ]]; then
        errors+=("SWAP_TYPE=file requires SWAP_SIZE_MIB > 0")
    fi

    if [[ "${PARTITION_SCHEME:-}" == "dual-boot" ]] && \
       [[ -z "${ESP_PARTITION:-}" ]]; then
        errors+=("PARTITION_SCHEME=dual-boot requires ESP_PARTITION to be set")
    fi

    if [[ "${PARTITION_SCHEME:-}" == "dual-boot" && -n "${ROOT_SIZE_MIB:-}" && -z "${ROOT_PARTITION:-}" ]]; then
        if [[ ! "${ROOT_SIZE_MIB}" =~ ^[1-9][0-9]{0,9}$ ]] || (( ROOT_SIZE_MIB < VOID_MIN_SIZE_MIB )); then
            errors+=("ROOT_SIZE_MIB='${ROOT_SIZE_MIB}' — must be at least ${VOID_MIN_SIZE_MIB} (MiB), or empty for all of the free space")
        fi
    fi

    if [[ -n "${SHRINK_PARTITION:-}" ]]; then
        # Empty as well: only the entry in the partition table would be made smaller then
        if [[ "${SHRINK_PARTITION_FSTYPE:-}" != "ntfs" && "${SHRINK_PARTITION_FSTYPE:-}" != "ext4" && "${SHRINK_PARTITION_FSTYPE:-}" != "btrfs" ]]; then
            errors+=("SHRINK_PARTITION_FSTYPE='${SHRINK_PARTITION_FSTYPE:-}' — must be ntfs, ext4, or btrfs")
        fi
        if [[ ! "${SHRINK_NEW_SIZE_MIB:-}" =~ ^[1-9][0-9]*$ ]]; then
            errors+=("SHRINK_PARTITION set requires SHRINK_NEW_SIZE_MIB > 0")
        fi
    fi

    # --- Can it be read back? ---
    # The chroot phase, --install and --resume take the saved file only when every value
    # fits. Found out there, it is after the disk has been erased, or too late to go back
    # to the screen where it was typed.
    local plain line
    if plain=$(mktemp "${TMPDIR:-/tmp}/void-config-check.XXXXXX"); then
        config_dump > "${plain}"
        while IFS= read -r line; do
            if [[ "${line}" == *"[ERROR]"* ]]; then errors+=("${line#*"[ERROR] "}"); fi
        done < <(_config_values_fit "${plain}" 2>&1 || true)
        rm -f "${plain}"
    fi

    # --- Output ---
    if [[ ${#errors[@]} -gt 0 ]]; then
        local err
        for err in "${errors[@]}"; do
            echo "- ${err}"
        done
        return 1
    fi

    return 0
}

# validate_config_gate — Pre-flight validation for entry points that skip the
# summary screen.
#
# validate_config() used to have exactly ONE production caller (tui/summary.sh),
# so `--install` (config file straight to screen_progress) and the inferred
# `--resume` path ran with NO gate at all: a hand-edited preset or a value
# recovered from a half-installed system went to the destructive phases with its
# enums, block devices and cross-field consistency unchecked (Forgejo #27).
#
# Called from screen_progress() before anything touches the disk. On the wizard
# path this repeats the summary screen's check, which is free and keeps the gate
# in one place rather than three.
#
# Failure handling differs by context on purpose:
#   - non-interactive: die, because there is nobody to fix the config and the
#     next step formats a disk.
#   - interactive: show the errors and offer the wizard, which is the friendlier
#     answer on --resume after a crash — the alternative is telling someone
#     mid-recovery to go hand-edit a file.
validate_config_gate() {
    local mode="full"
    [[ "${MODE:-}" == "resume" ]] && mode="resume"

    # GPU_VENDOR has no _infer_* counterpart — the value comes from
    # detect_gpu(), which only the wizard runs (via tui/hw_detect.sh). An
    # inferred --resume config therefore arrives without it, and the desktop
    # phase genuinely needs it. Re-detecting is the right answer rather than
    # the strict one: it is the same machine as the first attempt, and
    # detect_gpu only reads lspci/sysfs — it touches nothing.
    if [[ "${mode}" == "resume" && -z "${GPU_VENDOR:-}" ]] && \
       declare -F detect_gpu >/dev/null; then
        detect_gpu || true
    fi

    local errors
    errors=$(validate_config "${mode}") && return 0

    eerror "Configuration validation failed:"
    local line
    while IFS= read -r line; do
        [[ -n "${line}" ]] && eerror "  ${line}"
    done <<< "${errors}"

    if [[ "${NON_INTERACTIVE:-0}" == "1" ]] || ! declare -F dialog_yesno >/dev/null; then
        die "Refusing to start the installation with an invalid configuration"
    fi

    # dialog/whiptail collapse embedded newlines when wrapping (that is what
    # --cr-wrap exists for), so a multi-line error list would arrive as one
    # run-on paragraph. The rest of the repo builds dialog text with literal
    # \n sequences, which dialog does expand — so match that.
    dialog_msgbox "Configuration Errors" \
        "The configuration cannot be installed as it stands:\n\n${errors//$'\n'/\\n}"

    if ! declare -F run_configuration_wizard >/dev/null; then
        die "Refusing to start the installation with an invalid configuration"
    fi

    if ! dialog_yesno "Fix Configuration" \
        "Open the configuration wizard to correct this?\n\nChoosing 'No' aborts the installation."; then
        die "Aborted — configuration was not corrected"
    fi

    run_configuration_wizard

    # The wizard's own summary screen validates in "full" mode, but it can be
    # left by other routes; re-check rather than trust that it was reached.
    errors=$(validate_config "${mode}") && return 0

    die "Configuration is still invalid after the wizard:"$'\n'"${errors}"
}
