#!/usr/bin/env bash
# utils.sh — Utility functions: try (interactive recovery), countdown, dependency checks
source "${LIB_DIR}/protection.sh"

# btrfs_root_on_subvolume — is the root filesystem the @ subvolume?
#
# Only an explicitly empty layout means "no subvolumes"; an unset one was never
# chosen and gets the default (config_load), which has @.
btrfs_root_on_subvolume() {
    [[ "${FILESYSTEM:-}" == "btrfs" && -n "${BTRFS_SUBVOLUMES-@}" ]]
}

# _btrfs_parents_first — A layout in the order it can be mounted in
# With /home/docs before /home, the second one would cover the first. One that is in such
# an order already comes back as it was.
_btrfs_parents_first() {
    local idx seen=$'\n' point bad=0
    local -a pairs
    [[ -n "$1" ]] || return 0
    IFS=':' read -ra pairs <<< "$1"
    for (( idx = 0; idx < ${#pairs[@]}; idx += 2 )); do
        point="${pairs[idx + 1]:-}"
        if [[ "${seen}" == *$'\n'"${point%/}/"* ]]; then bad=1; fi     # something below it came before
        seen+="${point}"$'\n'
    done
    if [[ ${bad} -eq 0 ]]; then printf '%s\n' "$1"; return 0; fi
    for (( idx = 0; idx < ${#pairs[@]}; idx += 2 )); do
        printf '%s:%s\n' "${pairs[idx]}" "${pairs[idx + 1]:-}"
    done | LC_ALL=C sort -t: -k2,2 | paste -sd: -
}

# mount_untouched <partition> <fstype> <dir> [option] — Look at a filesystem of
# somebody else without writing to it (void#56). The option is a subvolume, as in
# "subvol=@". Always followed by release_untouched <dir>.
#
# "ro" alone does write: after an unclean shutdown ext4, xfs and btrfs replay their
# journal first, read-only mount or not. Under a system that is only hibernated that
# destroys the filesystem. ext4 also finishes deleting files that were still open, with
# "noload" as well, and notes errors it meets while reading; only a device that is
# read-only itself keeps it from doing so. So the device stays read-only until the
# filesystem is unmounted.
#
# Without a filesystem type the journal is not skipped, see journal_is_empty.
#
# What is seen can be older than what the journal knows. Never take "nothing there" for
# an answer that allows formatting.
mount_untouched() {
    local opts="ro" rc=0 was
    # In use: whoever mounted it has replayed the journal, and their writes must not fail
    if _device_in_use "$1"; then
        mount -o "ro${4:+,$4}" "$1" "$3" 2>/dev/null || return
        return 0
    fi
    case "$2" in
        ext3|ext4) opts+=",noload" ;;
        xfs)       opts+=",norecovery" ;;
        btrfs)     opts+=",rescue=nologreplay" ;;
    esac
    was=$(blockdev --getro "$1" 2>/dev/null) || was=""
    case "${was}" in
        0) # Noted first, so that cleanup can give it back after Ctrl+C. In a file,
           # because many looks are taken in a subshell.
           if [[ -z "${UNTOUCHED_LIST:-}" ]]; then UNTOUCHED_LIST=$(mktemp "${TMPDIR:-/tmp}/void-untouched.XXXXXX") || return 1; fi
           echo "$1 $3" >> "${UNTOUCHED_LIST}" || return 1
           blockdev --setro "$1" 2>/dev/null || rc=1 ;;
        1) ;;
        *) return 1 ;;    # no way to protect it
    esac
    if [[ ${rc} -eq 0 ]]; then
        mount -o "${opts}${4:+,$4}" "$1" "$3" 2>/dev/null || rc=$?
        # Before Linux 5.9 it was called so
        if [[ ${rc} -ne 0 && "$2" == "btrfs" ]]; then rc=0; mount -o "ro,nologreplay${4:+,$4}" "$1" "$3" 2>/dev/null || rc=$?; fi
    fi
    if [[ ${rc} -ne 0 ]]; then _unlock_untouched "$3"; fi
    return "${rc}"
}

# journal_is_empty <partition> <fstype> <dir> — Is what one sees without the journal all
# there is? Nothing may be mounted from it. Fails also when that cannot be told.
#
# The kernel refuses to mount a read-only device with something in the journal, so the
# mount is the answer. Not for btrfs: it can have a second disk, which is not locked, and
# the log would be replayed through that one. There the superblock says it: log_root, 8
# bytes at 96, is 0 without a log.
journal_is_empty() {
    if [[ "$2" == "btrfs" ]]; then
        [[ "$(od -An -tu8 -j $(( 65536 + 96 )) -N 8 "$1" 2>/dev/null | tr -d ' ')" == "0" ]]
        return
    fi
    mount_untouched "$1" "" "$3" || return 1
    # Still open from the look before, it was not asked anything
    release_untouched "$3"
}

# fstype_on <partition> [what it is said to be] — The filesystem it has now
# blkid of busybox knows no options and prints a whole line: that is no answer.
fstype_on() {
    local real
    real=$(blkid -p -s TYPE -o value "$1" 2>/dev/null) || real=""
    if [[ "${real}" =~ ^[A-Za-z0-9_]+$ ]]; then echo "${real}"; else echo "${2:-}"; fi
}

# journal_knows_more <partition> <fstype> — Can there be files a look without the journal
# does not show? Then "nothing is there" is not true yet.
journal_knows_more() {
    local dir rc=0
    # Whoever has mounted it has replayed the journal
    if _device_in_use "$1"; then return 1; fi
    dir=$(mktemp -d "${TMPDIR:-/tmp}/journal.XXXXXX") || return 0
    journal_is_empty "$1" "$2" "${dir}" || rc=$?
    rmdir "${dir}" 2>/dev/null || true
    [[ ${rc} -ne 0 ]]
}

# release_untouched <dir> — Unmount it and let the device be written to again
# Fails when it was busy and could only be detached: the filesystem is then still open
# in the kernel, and mounting it once more would show the same view of it.
release_untouched() {
    local rc=0
    umount "$1" 2>/dev/null || { rc=1; umount -l "$1" 2>/dev/null || true; }
    _unlock_untouched "$1"
    return "${rc}"
}

# release_all_untouched — For cleanup: what a look has left behind when it was stopped
release_all_untouched() {
    [[ -n "${UNTOUCHED_LIST:-}" && -f "${UNTOUCHED_LIST}" ]] || return 0
    local dir
    while read -r _ dir; do
        if [[ -z "${dir}" ]]; then continue; fi
        umount "${dir}" 2>/dev/null || umount -l "${dir}" 2>/dev/null || true
        _unlock_untouched "${dir}"
        rmdir "${dir}" 2>/dev/null || true
    done <<< "$(cat "${UNTOUCHED_LIST}")"
    rm -f "${UNTOUCHED_LIST}"
}

# _unlock_untouched <dir> — The devices mount_untouched has locked for this directory
_unlock_untouched() {
    local dev dir rest=""
    [[ -n "${UNTOUCHED_LIST:-}" && -f "${UNTOUCHED_LIST}" ]] || return 0
    while read -r dev dir; do
        if [[ -z "${dev}" ]]; then continue; fi
        if [[ "${dir}" != "$1" ]]; then rest+="${dev} ${dir}"$'\n'; continue; fi
        blockdev --setrw "${dev}" 2>/dev/null || ewarn "${dev} stays read-only until a restart (blockdev --setrw ${dev})"
    done <<< "$(cat "${UNTOUCHED_LIST}")"
    printf '%s' "${rest}" > "${UNTOUCHED_LIST}"
}

# _device_in_use — Is the device part of something that is mounted or open?
#
# findmnt names one device of a btrfs, although others can belong to it: those are in
# sysfs, for as long as it is mounted. Holders are LUKS, LVM and RAID on top of it.
_device_in_use() {
    local name sys="${SYSFS_ROOT:-/sys}"
    findmnt -rn -S "$1" >/dev/null 2>&1 && return 0
    name=$(readlink -f "$1") || return 1
    # A small live system may not have findmnt, and that is not "not mounted": a device
    # made read-only under its user loses what they write
    if ! command -v findmnt >/dev/null 2>&1; then
        local dev rest
        while read -r dev rest; do
            if [[ "${dev}" == /dev/* && "$(readlink -f "${dev}")" == "${name}" ]]; then return 0; fi
        done < "${PROC_MOUNTS:-/proc/mounts}"
    fi
    name="${name##*/}"
    compgen -G "${sys}/fs/btrfs/*/devices/${name}" >/dev/null || compgen -G "${sys}/class/block/${name}/holders/*" >/dev/null
}

# swap_is_active — is device $1 in use as swap right now?
swap_is_active() {
    swapon --show=NAME --noheadings 2>/dev/null | grep -xF "$(readlink -f "$1")" >/dev/null
}

# try — Execute a command with interactive recovery on failure
# Usage: try "description" command [args...]
try() {
    local desc="$1"
    shift

    if [[ "${DRY_RUN:-0}" == "1" ]]; then
        einfo "[DRY-RUN] Would execute: $*"
        return 0
    fi

    while true; do
        einfo "Running: ${desc}"
        elog "Command: $*"

        local exit_code=0
        if [[ "${LIVE_OUTPUT:-0}" == "1" ]]; then
            # Show output on terminal AND log to file. The whole chroot phase
            # runs with LIVE_OUTPUT=1, so EVERY command goes through this pipe.
            # Capture the COMMAND's exit code via PIPESTATUS[0] — `tee`'s exit
            # (broken pipe / disk full) must not mask a real command
            # success/failure. The `if` also stops `set -e` from aborting on a
            # failed pipeline before we read PIPESTATUS.
            if "$@" 2>&1 | tee -a "${LOG_FILE}"; then
                exit_code=0
            else
                exit_code=${PIPESTATUS[0]}
            fi
        else
            "$@" >> "${LOG_FILE}" 2>&1 || exit_code=$?
        fi

        if [[ ${exit_code} -eq 0 ]]; then
            einfo "Success: ${desc}"
            return 0
        fi
        eerror "Failed (exit ${exit_code}): ${desc}"
        eerror "Command: $*"

        if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
            die "Non-interactive mode — aborting on failure: ${desc}"
        fi

        # Restore stderr for dialog UI if it was redirected (fd 4 saved by screen_progress)
        local _stderr_redirected=0
        if { true >&4; } 2>/dev/null; then
            exec 2>&4
            _stderr_redirected=1
        fi

        local choice

        # TRY_NO_CONTINUE=1: what comes next would do harm without this step, so it cannot be
        # skipped. After a filesystem that did not shrink its entry in the table would be cut.
        local -a skip=("continue" "Skip this step and continue")
        local hint="  | (c)ontinue" letters="r/s/c/a"
        if [[ "${TRY_NO_CONTINUE:-0}" == "1" ]]; then skip=() hint="" letters="r/s/a"; fi

        if command -v "${DIALOG_CMD:-dialog}" &>/dev/null; then
            # Full dialog UI available
            choice=$(dialog_menu "Command Failed: ${desc}" \
                "retry"    "Retry the command" \
                "shell"    "Drop to a shell (type 'exit' to return)" \
                ${skip[@]+"${skip[@]}"} \
                "log"      "View last 50 lines of log" \
                "abort"    "Abort installation") || choice="abort"
        else
            # No dialog (e.g. inside chroot) — simple text menu
            echo "" >&2
            echo "=== FAILED: ${desc} ===" >&2
            echo "  (r)etry  | (s)hell${hint}  | (a)bort" >&2
            local _reply=""
            read -r -p "Choice [${letters}]: " _reply < /dev/tty || _reply="a"
            case "${_reply}" in
                r*) choice="retry" ;;
                s*) choice="shell" ;;
                c*) choice="continue" ;;
                *)  choice="abort" ;;
            esac
        fi

        case "${choice}" in
            retry)
                ewarn "Retrying: ${desc}"
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            shell)
                ewarn "Dropping to shell. Type 'exit' to return to installer."
                PS1="(void-installer rescue) \w \$ " bash --norc --noprofile || true
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            continue)
                if [[ "${TRY_NO_CONTINUE:-0}" == "1" ]]; then
                    ewarn "This step cannot be skipped: ${desc}"
                    [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                    continue
                fi
                ewarn "Skipping: ${desc} (user chose to continue)"
                # A "continue" swallows the failure and the phase still sets
                # its checkpoint, so without a durable record an incomplete
                # install looks complete. run_post_install surfaces this file.
                { printf '%s\t%s\tcmd: %s\n' \
                    "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '?')" \
                    "${desc}" "$*" >> "${SKIPPED_LOG}"; } 2>/dev/null || true
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                return 0
                ;;
            log)
                local _tmplog
                _tmplog=$(mktemp) && tail -50 "${LOG_FILE}" > "${_tmplog}" 2>/dev/null
                dialog_textbox "Log (last 50 lines)" "${_tmplog}" || true
                rm -f "${_tmplog}" 2>/dev/null
                [[ ${_stderr_redirected} -eq 1 ]] && exec 2>>"${LOG_FILE}"
                continue
                ;;
            abort)
                die "Aborted by user after failure: ${desc}"
                ;;
        esac
    done
}

# countdown — Display a countdown timer
# Usage: countdown <seconds> <message>
countdown() {
    local seconds="${1:-${COUNTDOWN_DEFAULT}}"
    local msg="${2:-Continuing in}"

    if [[ "${NON_INTERACTIVE:-0}" == "1" ]]; then
        return 0
    fi

    local i
    for ((i = seconds; i > 0; i--)); do
        printf "\r%s %d seconds... " "${msg}" "${i}" >&2
        sleep 1
    done
    printf "\r%s\n" "$(printf '%-60s' '')" >&2
}

# check_dependencies — Verify required tools are available
check_dependencies() {
    local -a missing=()
    local dep

    local -a required_deps=(
        bash
        mkfs.ext4
        mkfs.vfat
        sfdisk
        mount
        umount
        blkid
        lsblk
        blockdev
        curl
        tar
        sha256sum
        chroot
        bc
    )

    for dep in "${required_deps[@]}"; do
        if ! command -v "${dep}" &>/dev/null; then
            missing+=("${dep}")
        fi
    done

    # dialog or whiptail
    if ! command -v dialog &>/dev/null && ! command -v whiptail &>/dev/null; then
        missing+=("dialog|whiptail")
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        eerror "Missing required dependencies:"
        local m
        for m in "${missing[@]}"; do
            eerror "  - ${m}"
        done
        return 1
    fi

    einfo "All dependencies satisfied"
    return 0
}

# is_efi — Check if booted in EFI mode
# EFI_SYSFS is overridable so the checks can be tested off a UEFI machine.
is_efi() {
    [[ -d "${EFI_SYSFS:-/sys/firmware/efi}" ]]
}

# is_efi_32bit — 64-bit CPU with 32-bit UEFI firmware (many Atom tablets, early Intel
# Macs). grub-install --target=x86_64-efi succeeds there and the machine then never
# boots, so it has to be refused up front (void#39). Kernels without fw_platform_size
# say nothing; that is not a "yes".
is_efi_32bit() {
    local size=""
    read -r size 2>/dev/null < "${EFI_SYSFS:-/sys/firmware/efi}/fw_platform_size" || true
    [[ "${size}" == "32" ]]
}

# is_root — Check if running as root
is_root() {
    [[ "$(id -u)" -eq 0 ]]
}

# void_mirror — Return the configured mirror, coerced to https://.
# The ROOTFS is authenticated only by a sha256sum.txt fetched from the SAME
# mirror, so a plain-http mirror (or an http:// preset) is a MITM hole: an
# attacker rewriting http traffic can swap both the tarball and its checksum.
# Coerce http->https here; non-http(s) schemes are hard-rejected earlier by
# validate_config (die in a $() subshell would not abort the parent, so this
# helper never dies — it degrades safely to the default https base).
void_mirror() {
    local m="${MIRROR_URL:-${VOID_REPO_BASE}}"
    case "${m}" in
        https://*) printf '%s' "${m}" ;;
        http://*)
            ewarn "Mirror uses http:// — upgrading to https:// (MITM protection)"
            printf '%s' "https://${m#http://}" ;;
        *)
            ewarn "Mirror '${m}' is not http(s) — falling back to ${VOID_REPO_BASE}"
            printf '%s' "${VOID_REPO_BASE}" ;;
    esac
}

# is_supported_arch — This installer is hardwired for x86_64. The Void ROOTFS
# URL, XBPS packages, grub-x86_64-efi target and bundled x86_64 gum binary are
# all x86_64-only. On any other arch (e.g. aarch64 — Microsoft Surface Laptop 7
# / Snapdragon X, ARM laptops/SBCs) it would download an x86_64 ROOTFS, WIPE
# THE DISK, then die on the first chroot exec. Refuse before anything
# destructive. NOT bypassable: an x86_64 install cannot succeed on non-x86_64.
is_supported_arch() {
    case "$(uname -m 2>/dev/null)" in
        x86_64|amd64) return 0 ;;
        *) return 1 ;;
    esac
}

# ensure_dns — Add fallback nameserver if DNS resolution fails
ensure_dns() {
    local name conf="${RESOLV_CONF:-/etc/resolv.conf}"
    for name in voidlinux.org google.com; do
        # Time for the second nameserver too: by default the first gets 5 seconds
        if RES_OPTIONS="timeout:2 attempts:1" timeout 15 getent hosts "${name}" &>/dev/null; then return 0; fi
    done
    # No names. Is it only them, or is there no network?
    if timeout 3 bash -c 'exec 3<>/dev/tcp/8.8.8.8/53' &>/dev/null || ping -c 1 -W 3 8.8.8.8 &>/dev/null; then
        ewarn "DNS resolution failed, adding fallback nameserver 8.8.8.8"
        if ! grep -q '8.8.8.8' "${conf}" 2>/dev/null; then
            # A last line without an end would become one with this
            if [[ -n "$(tail -c1 "${conf}" 2>/dev/null)" ]]; then { echo "" >> "${conf}"; } 2>/dev/null || true; fi
            { echo "nameserver 8.8.8.8" >> "${conf}"; } 2>/dev/null || ewarn "Cannot write ${conf}"
        fi
    fi
}

# has_network — Check basic network connectivity
# Ping is dropped in many networks. So port 443 of the repository, which is what the
# installation needs: without curl, which the live medium may not have, and without TLS,
# which fails when the clock is wrong, and that is set later.
has_network() {
    ping -c 1 -W 3 voidlinux.org &>/dev/null && return 0
    ping -c 1 -W 3 google.com &>/dev/null && return 0
    timeout 8 bash -c 'exec 3<>/dev/tcp/repo-default.voidlinux.org/443' &>/dev/null
}

# _sync_esp <directory> <phase> — To the disk with what the phase has written to the ESP
#
# Stops when the device refuses: the boot loader may be incomplete. Going on ended with a system
# that does not start and with the checkpoint `finalize`, after which --resume does nothing.
# "I/O error" is what musl calls it. A sync that knows no -f is no error.
_sync_esp() {
    local why
    if why=$(LC_ALL=C sync -f "$1" 2>&1); then return 0; fi
    sync
    if [[ "${why}" != *"nput/output error"* && "${why}" != *"I/O error"* && "${why}" != *"o space left"* && "${why}" != *"ead-only file system"* ]]; then return 0; fi
    die "The EFI partition could not be written in the phase \"$2\" (${why##*: }), so the boot loader on it may be incomplete. What is installed so far is kept. Check the disk, then run ./install.sh --resume: it repeats this phase."
}

# has_terminal — Is there anybody to ask? The terminal and not stdin: the dialogs read from it
has_terminal() { { : < /dev/tty; } 2>/dev/null; }

# checkpoint_set — Mark a phase as completed
# Optional 2nd arg is stored as the checkpoint file's content so a later
# resume can tell *what* was done, not just *that* it was done (e.g. which
# kernel type was built — see checkpoint_validate "kernel").
checkpoint_set() {
    local name="$1"
    local meta="${2:-}"
    mkdir -p "${CHECKPOINT_DIR}"
    # What the checkpoint stands for goes to the disk first. After a power cut the
    # checkpoint of the ROOTFS was there, but 1174 of its files were empty, bash
    # among them, and --resume had no shell to go on with.
    # The ESP is a filesystem of its own, with the boot loader on it.
    sync -f "${CHECKPOINT_DIR}" 2>/dev/null || sync
    local esp
    for esp in "${MOUNTPOINT}/boot/efi" /boot/efi; do
        [[ -d "${esp}" ]] || continue
        # /boot/efi outside the chroot is that of the system the installer was started from
        if [[ "${esp}" == /boot/efi && "${_IN_CHROOT:-0}" != "1" ]]; then sync -f "${esp}" 2>/dev/null || true; continue; fi
        _sync_esp "${esp}" "${name}"
    done
    if [[ -n "${meta}" ]]; then
        printf '%s\n' "${meta}" > "${CHECKPOINT_DIR}/${name}"
    else
        touch "${CHECKPOINT_DIR}/${name}"
    fi
    checkpoint_settle
    einfo "Checkpoint set: ${name}"
}

# checkpoint_settle — Put the checkpoints in their place on the disk, not only in the journal
#
# --resume looks for an interrupted installation without replaying a journal
# (mount_untouched). xfs keeps what sync has written in the journal for up to half a
# minute; freezing it puts everything in its place. After every checkpoint: the directory
# with them has just changed, and half a change cannot be read at all (void#57).
checkpoint_settle() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    sync -f "${CHECKPOINT_DIR}" 2>/dev/null || sync
    # Only the target with the checkpoints on it, not what an earlier run has left there:
    # fsfreeze takes any directory and freezes what it lies on.
    # Ctrl+C must not come in between, everything would hang.
    # By the filesystem that is there: in the manual scheme the config can be wrong.
    local fstype target="${MOUNTPOINT}"
    # The inner process has the target as its /
    if [[ "${_IN_CHROOT:-0}" == "1" && "${CHECKPOINT_DIR}" == "${CHECKPOINT_DIR_SUFFIX}" ]]; then target="/"; fi
    fstype=$(findmnt -nro FSTYPE "${target}" 2>/dev/null | tail -1) || fstype=""
    if [[ "${CHECKPOINT_DIR}" == "${target%/}"/* ]] && mountpoint -q "${target}" 2>/dev/null && [[ "${fstype:-${FILESYSTEM:-}}" == "xfs" ]]; then
        ( trap '' INT TERM HUP; if fsfreeze -f "${target}" 2>/dev/null; then fsfreeze -u "${target}"; fi ) || \
            die "Cannot thaw ${target}: fsfreeze -u ${target}"
    fi
}

# checkpoint_reached — Check if a phase is already completed
checkpoint_reached() {
    local name="$1"
    [[ -f "${CHECKPOINT_DIR}/${name}" ]]
}

# checkpoint_clear — Remove all checkpoints
checkpoint_clear() {
    rm -rf "${CHECKPOINT_DIR}"
    einfo "All checkpoints cleared"
}

# checkpoint_validate — Check if a checkpoint's artifact actually exists
# Returns 0 if checkpoint is valid, 1 if it should be re-run
checkpoint_validate() {
    local name="$1"
    case "${name}" in
        preflight)
            return 1 ;;  # always re-run (fast)
        disks)
            [[ -b "${ROOT_PARTITION:-}" ]] && mountpoint -q "${MOUNTPOINT}" 2>/dev/null ;;
        # An update of the packages cut off in the middle leaves files that are there
        # by name only, xbps-install and bash among them (void#51). Until it is
        # finished, start again from the ROOTFS, which stays on the disk for that.
        rootfs_download|rootfs_verify)
            xbps_update_done || compgen -G "${MOUNTPOINT}/void-x86_64-ROOTFS-*.tar.xz" >/dev/null ;;
        rootfs_extract|xbps_preconfig)
            xbps_update_done ;;
        chroot)
            [[ -f "${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/finalize" ]] ;;
        kernel)
            # A vmlinuz must exist on the target...
            if ! ls "${MOUNTPOINT}/boot/vmlinuz-"* &>/dev/null 2>&1 && \
               ! ls /boot/vmlinuz-* &>/dev/null 2>&1; then
                return 1
            fi
            # ...and it must be the kernel type the user wants *now*. The
            # checkpoint file records the type it was built for; if the user
            # switched (e.g. mainline -> lts -> surface-patched on a re-run or
            # --resume) the recorded type won't match KERNEL_TYPE, so the
            # phase must re-run instead of silently keeping the old kernel.
            local recorded
            recorded=$(cat "${CHECKPOINT_DIR}/kernel" 2>/dev/null) || true
            recorded="${recorded//[[:space:]]/}"
            [[ -z "${recorded}" ]] && return 0  # legacy checkpoint (no type) — trust it
            [[ "${recorded}" == "${KERNEL_TYPE:-mainline}" ]] ;;
        *)
            return 0 ;;  # trust checkpoint for the rest
    esac
}

# xbps_update_done — Is the first update of the packages behind us?
# Any later step of the chroot proves it, also when its own checkpoint is missing.
xbps_update_done() {
    local cp_name inner=0
    for cp_name in "${CHECKPOINTS[@]}"; do
        if [[ "${cp_name}" == "xbps_update" ]]; then inner=1; fi
        if [[ ${inner} -eq 1 ]] && checkpoint_reached "${cp_name}"; then return 0; fi
    done
    return 1
}

# checkpoint_adopt_nested — Bring in what an older installer has set in the chroot
# $1 — root directory of the target, $2 — where to
#
# Installers before void#36 kept those under the host's path. Not seen, a system that is
# nearly finished would be unpacked over again. A newer checkpoint is never replaced.
checkpoint_adopt_nested() {
    local nested="$1${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}" f
    [[ -d "${nested}" && ! -L "${nested}" && -O "${nested}" ]] || return 0
    for f in "${nested}"/*; do
        if [[ -f "${f}" && ! -e "$2/${f##*/}" ]]; then cp -a "${f}" "$2/" || return 1; fi
    done
}

# checkpoint_migrate_to_target — Move checkpoints from /tmp to target disk
# Called after mounting filesystems so checkpoints survive reformat
checkpoint_migrate_to_target() {
    local target_dir="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}" nested="${MOUNTPOINT}${MOUNTPOINT}"
    # Taken over already (checkpoint_adopt_nested). Left there, they would come back
    # with every --resume, also after they were found invalid.
    if [[ -d "${nested}${CHECKPOINT_DIR_SUFFIX}" ]]; then
        rm -rf "${nested}${CHECKPOINT_DIR_SUFFIX}"
        ( cd "${MOUNTPOINT}" && rmdir -p ".${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX%/*}" ) 2>/dev/null || true
    fi
    [[ "${CHECKPOINT_DIR}" == "${target_dir}" ]] && return 0
    mkdir -p "${target_dir}"
    [[ -d "${CHECKPOINT_DIR}" ]] && cp -a "${CHECKPOINT_DIR}/"* "${target_dir}/" 2>/dev/null || true
    rm -rf "${CHECKPOINT_DIR}"
    CHECKPOINT_DIR="${target_dir}"
    export CHECKPOINT_DIR
}

# --- Config inference from installed partition ---

# _partition_to_disk — Strip partition suffix to get disk device
# /dev/sda2 -> /dev/sda, /dev/nvme0n1p3 -> /dev/nvme0n1, /dev/mmcblk0p1 -> /dev/mmcblk0
# By name only: the device may not exist (a config written on another boot).
_partition_to_disk() {
    local part="$1"
    if [[ "${part}" =~ ^(/dev/[a-z]+[0-9]([a-z0-9]*[0-9])?)p[0-9]+$ ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "${part}" =~ ^/dev/(mmcblk|loop|nbd|pmem|md)[0-9]+$ ]]; then
        echo "${part}"
    elif [[ "${part}" =~ ^(/dev/[a-z]+)[0-9]+$ ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "${part}"
    fi
}

# _partition_path — Device path of partition number $2 on disk $1
_partition_path() {
    if [[ "$1" =~ [0-9]$ ]]; then echo "$1p$2"; else echo "$1$2"; fi
}

# whole_disk_of — The disk an existing device is on, through LUKS and LVM too
whole_disk_of() {
    local disk
    disk=$(lsblk -nsrpo NAME,TYPE "$1" 2>/dev/null | awk '$2 == "disk" { print $1; exit }') || true
    if [[ -n "${disk}" ]]; then echo "${disk}"; else _partition_to_disk "$1"; fi
}

# is_on_partition — is device $1 the partition $2, or built on it (LUKS, LVM)?
is_on_partition() {
    [[ -n "$1" && -n "$2" ]] || return 1
    same_device "$1" "$2" || \
        lsblk -nsrpo NAME "$1" 2>/dev/null | grep -xF -- "$2" >/dev/null
}

# mounts_of — Where the devices listed in $1 (one per line) are mounted
# As in /proc/mounts: a space is written \040. Not lsblk MOUNTPOINT: for a btrfs
# with subvolumes that shows one mount out of many, and it need not be `/`.
# The source is whatever name the mount was made with, /dev/disk/by-uuid/... for
# the root of some distributions, so both sides are resolved first.
mounts_of() {
    local dev source target _rest
    local -A wanted=()
    while IFS= read -r dev; do
        if [[ -n "${dev}" ]]; then wanted["$(readlink -f "${dev}" 2>/dev/null || echo "${dev}")"]=1; fi
    done <<< "$1"
    while read -r source target _rest; do
        [[ "${source}" == /* ]] || continue
        source=$(readlink -f "${source}" 2>/dev/null || echo "${source}")
        if [[ -n "${source}" && -n "${wanted[${source}]:-}" ]]; then echo "${target}"; fi
    done < "${PROC_MOUNTS:-/proc/mounts}"
}

# same_device — do two paths name the same device?
same_device() {
    local first
    # A path that leads nowhere is not the same device as another such path
    first=$(readlink -f "$1" 2>/dev/null) || return 1
    [[ "${first}" == "$(readlink -f "$2" 2>/dev/null)" ]]
}

# disk_problem — Why disk $1 cannot be used by scheme $2 (prints nothing when it can)
disk_problem() {
    local disk="$1" scheme="${2:-auto}" type ro mounts
    # -d: the device itself, one value per call — names and labels can hold spaces
    type=$(lsblk -dnro TYPE "${disk}" 2>/dev/null) || { echo "cannot be examined"; return 0; }
    [[ "${type}" == "disk" ]] || { echo "is not a whole disk"; return 0; }
    ro=$(lsblk -dnro RO "${disk}" 2>/dev/null) || ro=""
    [[ "${ro}" != "1" ]] || { echo "is read-only"; return 0; }

    # Erasing the disk the installer is running from. In dual-boot it is fine:
    # only the new partition is formatted.
    [[ "${scheme}" == "auto" ]] || return 0
    mounts=$(mounts_of "$(lsblk -nrpo NAME "${disk}" 2>/dev/null || true)") || mounts=""
    if grep -Ex '/|/usr|/run/initramfs/.*|/run/live/.*|/run/archiso/.*|/lib/live/.*|/usr/lib/live/.*|/iso|/cdrom' <<< "${mounts}" >/dev/null; then
        echo "holds the running live system"
    fi
}

# is_dm_name — a device-mapper name that is safe in a path and on a command line
is_dm_name() {
    [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]
}

# luks_backing_device — The partition under an open mapping (empty if not open)
luks_backing_device() {
    # status exits non-zero for a closed mapping; "not open" is an answer here
    { cryptsetup status "$1" 2>/dev/null || true; } | \
        sed -n 's/^[[:space:]]*device:[[:space:]]*//p' | head -1
}

# _resolve_uuid — Resolve UUID to device path
_resolve_uuid() {
    blkid -U "$1" 2>/dev/null || true
}

# _infer_from_fstab — Parse /etc/fstab for partition and filesystem info
_infer_from_fstab() {
    local mp="$1"
    local fstab="${mp}/etc/fstab"
    [[ -f "${fstab}" ]] || return 0

    local line dev mpoint fstype opts rest
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line}" || "${line}" =~ ^[[:space:]]*$ ]] && continue

        read -r dev mpoint fstype opts rest <<< "${line}" || true
        [[ -z "${dev}" || -z "${mpoint}" ]] && continue

        # Resolve UUID= to device path
        if [[ "${dev}" =~ ^UUID=(.+)$ ]]; then
            local uuid="${BASH_REMATCH[1]}"
            local resolved
            resolved=$(_resolve_uuid "${uuid}")
            [[ -n "${resolved}" ]] && dev="${resolved}"
        fi

        case "${mpoint}" in
            /)
                if [[ -n "${dev}" && ! "${dev}" =~ ^UUID= ]]; then
                    ROOT_PARTITION="${dev}"
                    export ROOT_PARTITION
                fi
                case "${fstype}" in
                    ext4|xfs)
                        FILESYSTEM="${fstype}"
                        export FILESYSTEM
                        ;;
                    btrfs)
                        FILESYSTEM="btrfs"
                        export FILESYSTEM
                        # Collect btrfs subvolume mappings from fstab
                        if [[ "${opts}" =~ subvol=([^,]+) ]]; then
                            local _subvol="${BASH_REMATCH[1]//\\040/ }"
                            local _mpt="${mpoint}"
                            if [[ -z "${BTRFS_SUBVOLUMES:-}" ]]; then
                                BTRFS_SUBVOLUMES="${_subvol}:${_mpt}"
                            else
                                BTRFS_SUBVOLUMES="${BTRFS_SUBVOLUMES}:${_subvol}:${_mpt}"
                            fi
                            export BTRFS_SUBVOLUMES
                        else
                            # Installed without subvolumes. Left unset, the
                            # default layout would be filled in on the next
                            # config_load and fstab rewritten for a @ that is
                            # not there.
                            BTRFS_SUBVOLUMES=""
                            export BTRFS_SUBVOLUMES
                        fi
                        ;;
                esac
                ;;
            /boot/efi|/boot|/efi)
                if [[ "${fstype}" == "vfat" && -n "${dev}" && ! "${dev}" =~ ^UUID= ]]; then
                    ESP_PARTITION="${dev}"
                    export ESP_PARTITION
                fi
                ;;
        esac

        # Collect btrfs subvolume mappings for non-root mount points
        if [[ "${fstype}" == "btrfs" && "${mpoint}" != "/" && "${opts}" =~ subvol=([^,]+) ]]; then
            local _subvol="${BASH_REMATCH[1]//\\040/ }"
            if [[ -n "${BTRFS_SUBVOLUMES:-}" ]]; then
                BTRFS_SUBVOLUMES="${BTRFS_SUBVOLUMES}:${_subvol}:${mpoint}"
                export BTRFS_SUBVOLUMES
            fi
        fi

        # Swap detection by fstype
        # A file is no partition: taken for one it matched no disk, and --resume stopped
        if [[ "${fstype}" == "swap" && "${dev}" == /* && "${dev}" != /dev/* ]]; then
            SWAP_TYPE="file"
            export SWAP_TYPE
        elif [[ "${fstype}" == "swap" && -n "${dev}" && ! "${dev}" =~ ^UUID= ]]; then
            SWAP_PARTITION="${dev}"
            SWAP_TYPE="partition"
            export SWAP_PARTITION SWAP_TYPE
        fi
    done < "${fstab}"
}

# _infer_from_xbps_conf — Parse /etc/xbps.d/*.conf for mirror URL and nonfree repo
_infer_from_xbps_conf() {
    local mp="$1"
    local confdir="${mp}/etc/xbps.d"
    [[ -d "${confdir}" ]] || return 0

    local f line
    for f in "${confdir}"/*.conf; do
        [[ -f "${f}" ]] || continue
        while IFS= read -r line; do
            [[ "${line}" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line}" || "${line}" =~ ^[[:space:]]*$ ]] && continue

            # repository= lines contain mirror URLs
            if [[ "${line}" =~ ^repository= ]]; then
                local url="${line#repository=}"
                # Check for nonfree repo
                if [[ "${url}" == *"/nonfree"* ]]; then
                    ENABLE_NONFREE="yes"
                    export ENABLE_NONFREE
                fi
                # Extract base mirror URL (strip /current, /current/nonfree etc.)
                if [[ -z "${MIRROR_URL:-}" && "${url}" != *"/nonfree"* ]]; then
                    # e.g. https://repo-default.voidlinux.org/current -> https://repo-default.voidlinux.org
                    local base_url="${url%/current*}"
                    if [[ -n "${base_url}" ]]; then
                        MIRROR_URL="${base_url}"
                        export MIRROR_URL
                    fi
                fi
            fi
        done < "${f}"
    done
}

# _infer_from_rc_conf — Parse /etc/rc.conf for HOSTNAME, KEYMAP, TIMEZONE
_infer_from_rc_conf() {
    local mp="$1"
    local rcconf="${mp}/etc/rc.conf"
    [[ -f "${rcconf}" ]] || return 0

    local line varname value
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line}" || "${line}" =~ ^[[:space:]]*$ ]] && continue
        [[ "${line}" == *=* ]] || continue

        varname="${line%%=*}"
        value="${line#*=}"
        # Strip surrounding quotes
        value="${value#\"}"
        value="${value%\"}"
        value="${value#\'}"
        value="${value%\'}"

        case "${varname}" in
            HOSTNAME)
                if [[ -n "${value}" && -z "${HOSTNAME:-}" ]]; then
                    HOSTNAME="${value}"
                    export HOSTNAME
                fi
                ;;
            KEYMAP)
                if [[ -n "${value}" && -z "${KEYMAP:-}" ]]; then
                    KEYMAP="${value}"
                    export KEYMAP
                fi
                ;;
            TIMEZONE)
                if [[ -n "${value}" && -z "${TIMEZONE:-}" ]]; then
                    TIMEZONE="${value}"
                    export TIMEZONE
                fi
                ;;
        esac
    done < "${rcconf}"
}

# _infer_from_hostname — Read hostname from system config
_infer_from_hostname() {
    local mp="$1"

    # Already set (e.g. from rc.conf)?
    [[ -n "${HOSTNAME:-}" ]] && return 0

    # /etc/hostname (standard)
    if [[ -f "${mp}/etc/hostname" ]]; then
        local h
        h=$(sed -n '/^[[:space:]]*$/d; /^[[:space:]]*#/d; p; q' "${mp}/etc/hostname") || true
        h="${h%%[[:space:]]*}"
        if [[ -n "${h}" ]]; then
            HOSTNAME="${h}"
            export HOSTNAME
            return 0
        fi
    fi
}

# _infer_from_timezone — Read timezone
_infer_from_timezone() {
    local mp="$1"

    # Already set (e.g. from rc.conf)?
    [[ -n "${TIMEZONE:-}" ]] && return 0

    if [[ -f "${mp}/etc/timezone" ]]; then
        local tz
        tz=$(sed -n '/^[[:space:]]*$/d; /^[[:space:]]*#/d; p; q' "${mp}/etc/timezone") || true
        tz="${tz%%[[:space:]]*}"
        if [[ -n "${tz}" ]]; then
            TIMEZONE="${tz}"
            export TIMEZONE
            return 0
        fi
    fi

    # Fallback: readlink /etc/localtime
    if [[ -L "${mp}/etc/localtime" ]]; then
        local target
        target=$(readlink "${mp}/etc/localtime" 2>/dev/null) || true
        if [[ "${target}" == *zoneinfo/* ]]; then
            TIMEZONE="${target#*zoneinfo/}"
            export TIMEZONE
            return 0
        fi
    fi
}

# _infer_from_locale — Read locale from /etc/default/libc-locales (Void glibc)
_infer_from_locale() {
    local mp="$1"
    local localefile="${mp}/etc/default/libc-locales"
    [[ -f "${localefile}" ]] || return 0

    local line
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line}" || "${line}" =~ ^[[:space:]]*$ ]] && continue
        # First uncommented line, e.g. "pl_PL.UTF-8 UTF-8"
        local loc="${line%% *}"
        if [[ -n "${loc}" ]]; then
            LOCALE="${loc}"
            export LOCALE
            return 0
        fi
    done < "${localefile}"
}

# _infer_from_keymap — Read keymap from /etc/rc.conf or /etc/vconsole.conf
_infer_from_keymap() {
    local mp="$1"

    # Already set (e.g. from rc.conf)?
    [[ -n "${KEYMAP:-}" ]] && return 0

    # Fallback: /etc/vconsole.conf (systemd-compatible)
    if [[ -f "${mp}/etc/vconsole.conf" ]]; then
        local km
        km=$(sed -n "s/^KEYMAP=[\"']*\([^\"']*\).*/\1/p; T; q" "${mp}/etc/vconsole.conf") || true
        if [[ -n "${km}" ]]; then
            KEYMAP="${km}"
            export KEYMAP
            return 0
        fi
    fi
}

# _infer_kernel_type — Detect kernel type from installed xbps packages
_infer_kernel_type() {
    local mp="$1"
    local pkgdb="${mp}/var/db/xbps"
    [[ -d "${pkgdb}" ]] || return 0

    # Check for linux-lts package (e.g. .linux-lts-6.1.XXX_1.x86_64.plist)
    if ls "${pkgdb}"/.linux-lts-* &>/dev/null 2>&1; then
        KERNEL_TYPE="lts"
        export KERNEL_TYPE
        return 0
    fi

    # Check for Surface-patched kernel (vmlinuz with "surface" in name)
    local vmlinuz
    for vmlinuz in "${mp}"/boot/vmlinuz-*surface*; do
        if [[ -f "${vmlinuz}" ]]; then
            KERNEL_TYPE="surface-patched"
            export KERNEL_TYPE
            return 0
        fi
    done

    # Check for default linux package (e.g. .linux-6.x.y_1.x86_64.plist)
    # Void's mainline kernel package is "linux" (no "mainline" suffix)
    if ls "${pkgdb}"/.linux-[0-9]* &>/dev/null 2>&1; then
        KERNEL_TYPE="mainline"
        export KERNEL_TYPE
        return 0
    fi
}

# _infer_swap_type — Detect swap type if fstab didn't have swap partition
_infer_swap_type() {
    local mp="$1"

    # Already set from fstab?
    [[ -n "${SWAP_TYPE:-}" ]] && return 0

    # zramen runit service (Void zram)
    if [[ -d "${mp}/etc/sv/zramen" ]]; then
        SWAP_TYPE="zram"
        export SWAP_TYPE
        return 0
    fi

    # zram service symlink in runsvdir
    if [[ -L "${mp}/var/service/zramen" ]] || [[ -L "${mp}/etc/runit/runsvdir/default/zramen" ]]; then
        SWAP_TYPE="zram"
        export SWAP_TYPE
        return 0
    fi

    # swap file
    if [[ -f "${mp}/var/swapfile" || -f "${mp}/var/swap/swapfile" || -f "${mp}/swapfile" ]]; then
        SWAP_TYPE="file"
        export SWAP_TYPE
        return 0
    fi

    # Nothing there yet is not "none": before the swap phase it is only not known
    checkpoint_reached "swap_setup" || return 0
    SWAP_TYPE="none"
    export SWAP_TYPE
}

# _infer_partition_scheme — Determine if auto or dual-boot
# By the disk of the ESP. Another system on the same disk: scheme_from_neighbours.
_infer_partition_scheme() {
    local esp_disk="" root_disk=""

    if [[ -n "${ESP_PARTITION:-}" ]]; then
        esp_disk=$(_partition_to_disk "${ESP_PARTITION}")
    fi
    if [[ -n "${TARGET_DISK:-}" ]]; then
        root_disk="${TARGET_DISK}"
    fi

    if [[ -n "${esp_disk}" && -n "${root_disk}" && "${esp_disk}" != "${root_disk}" ]]; then
        PARTITION_SCHEME="dual-boot"
        ESP_REUSE="yes"
        export PARTITION_SCHEME ESP_REUSE
    else
        PARTITION_SCHEME="auto"
        export PARTITION_SCHEME
    fi
}

# _infer_sufficient_config — Check if inferred config has minimum required vars
# Void always uses runit — no INIT_SYSTEM requirement
_infer_sufficient_config() {
    [[ -n "${ROOT_PARTITION:-}" ]] || return 1
    [[ -n "${ESP_PARTITION:-}" ]] || return 1
    [[ -n "${FILESYSTEM:-}" ]] || return 1
    [[ -n "${TARGET_DISK:-}" ]] || return 1
    return 0
}

# _infer_surface_from_installed — Detect Surface tools from installed system
_infer_surface_from_installed() {
    local mp="$1"

    # Check for iptsd binary or runit service
    if [[ -x "${mp}/usr/bin/iptsd" ]] || [[ -d "${mp}/etc/sv/iptsd" ]]; then
        ENABLE_IPTSD="yes"
        export ENABLE_IPTSD
    fi
}

# _infer_secureboot_from_installed — Detect Secure Boot setup from installed system
_infer_secureboot_from_installed() {
    local mp="$1"

    # Check for MOK keys
    if [[ -f "${mp}/root/secureboot/MOK.priv" ]]; then
        ENABLE_SECUREBOOT="yes"
        export ENABLE_SECUREBOOT
        return 0
    fi

    # Check for shim on ESP
    if [[ -f "${mp}/boot/efi/EFI/Void/shimx64.efi" ]]; then
        ENABLE_SECUREBOOT="yes"
        export ENABLE_SECUREBOOT
        return 0
    fi

    # Check for kernel signing hook
    if [[ -f "${mp}/etc/kernel.d/post-install/20-secureboot-sign" ]]; then
        ENABLE_SECUREBOOT="yes"
        export ENABLE_SECUREBOOT
        return 0
    fi
}

# _infer_peripherals_from_installed — Recover the opt-in peripheral choices.
#
# Without this a `--resume` that lost its config would silently drop fprintd,
# bolt, iio-sensor-proxy and ModemManager: the hardware is still detected, but
# ENABLE_* defaults to "no", so the phase that installs them does nothing and
# the finished system quietly lacks the fingerprint reader the user asked for.
#
# Detection is by installed binary and by enabled runit service rather than by
# XBPS plist name — binaries and service directories are stable, package file
# names carry versions.
_infer_peripherals_from_installed() {
    local mp="$1"

    if [[ -x "${mp}/usr/bin/fprintd-enroll" ]] || [[ -d "${mp}/var/service/fprintd" ]]; then
        ENABLE_FINGERPRINT="yes"; FINGERPRINT_DETECTED=1
        export ENABLE_FINGERPRINT FINGERPRINT_DETECTED
    fi

    if [[ -x "${mp}/usr/bin/boltctl" ]] || [[ -d "${mp}/var/service/bolt" ]]; then
        ENABLE_THUNDERBOLT="yes"; THUNDERBOLT_DETECTED=1
        export ENABLE_THUNDERBOLT THUNDERBOLT_DETECTED
    fi

    if [[ -x "${mp}/usr/libexec/iio-sensor-proxy" ]] || \
       [[ -d "${mp}/var/service/iio-sensor-proxy" ]]; then
        ENABLE_SENSORS="yes"; SENSORS_DETECTED=1
        export ENABLE_SENSORS SENSORS_DETECTED
    fi

    if [[ -x "${mp}/usr/sbin/ModemManager" ]] || [[ -d "${mp}/var/service/ModemManager" ]]; then
        ENABLE_WWAN="yes"; WWAN_DETECTED=1
        export ENABLE_WWAN WWAN_DETECTED
    fi

    if [[ -d "${mp}/var/service/bluetoothd" ]]; then
        BLUETOOTH_DETECTED=1
        export BLUETOOTH_DETECTED
    fi

    # Wayland-only leaves a fingerprint of its own: greetd instead of a
    # display manager, and no xorg-server.
    if [[ -d "${mp}/var/service/greetd" ]] && [[ ! -x "${mp}/usr/bin/Xorg" ]]; then
        WAYLAND_ONLY="yes"
        export WAYLAND_ONLY
    fi

    # Snapshots: snapper's config is the reliable marker
    if [[ -f "${mp}/etc/snapper/configs/root" ]]; then
        ENABLE_SNAPPER="yes"
        export ENABLE_SNAPPER
    fi
}

# _infer_luks_from_installed — Recover LUKS settings from /etc/crypttab.
# A resumed run has to know the raw container partition: ROOT_PARTITION found
# by the disk scan is the mapper device, and the GRUB cmdline plus crypttab
# both need the UUID of the partition underneath it.
_infer_luks_from_installed() {
    local mp="$1"
    local crypttab="${mp}/etc/crypttab"

    [[ -f "${crypttab}" ]] || return 0

    local name source_field rest
    while read -r name source_field rest; do
        [[ -z "${name}" || "${name}" == \#* ]] && continue

        # The name ends up in cryptsetup calls and /dev/mapper paths, and this
        # file comes from a disk nobody has vouched for (void#46).
        if ! is_dm_name "${name}"; then
            ewarn "Ignoring a crypttab entry with an unusable name"
            continue
        fi

        LUKS_ENABLED="yes"
        LUKS_NAME="${name}"

        # source is UUID=<uuid> (what we write) or a bare device path
        if [[ "${source_field}" == UUID=* ]]; then
            local uuid="${source_field#UUID=}"
            local dev
            dev=$(_resolve_uuid "${uuid}") || true
            [[ -n "${dev}" ]] && LUKS_PARTITION="${dev}"
        elif [[ "${source_field}" == /dev/* ]]; then
            LUKS_PARTITION="${source_field}"
        fi

        # rest is "<keyfile> <options>"; the discard decision has to survive a
        # resume, or the run would rewrite crypttab without it and silently
        # revoke a choice the user already made.
        #
        # Both spellings count. The installer writes dracut's `allow-discards`,
        # but the file may have been written by hand or by another distribution
        # following systemd's crypttab(5), where the token is `discard` — and
        # reading an existing decision is exactly where being liberal is right.
        local options_field="${rest#* }"
        local opts_normalized=",${options_field//[[:space:]]/},"
        if [[ "${opts_normalized}" == *",allow-discards,"* || "${opts_normalized}" == *",discard,"* ]]; then
            LUKS_ALLOW_DISCARDS="yes"
        else
            LUKS_ALLOW_DISCARDS="no"
        fi

        export LUKS_ENABLED LUKS_NAME LUKS_PARTITION LUKS_ALLOW_DISCARDS
        einfo "Inferred LUKS: ${LUKS_NAME} on ${LUKS_PARTITION:-unknown} (discard: ${LUKS_ALLOW_DISCARDS})"
        break
    done < "${crypttab}"
}

# _infer_all — Run every reader against one root directory
_infer_all() {
    local mp="$1"
    # Each one is defensive: a missing file means "nothing learned"
    _infer_from_fstab "${mp}"
    _infer_from_xbps_conf "${mp}"
    _infer_from_rc_conf "${mp}"
    _infer_from_hostname "${mp}"
    _infer_from_timezone "${mp}"
    _infer_from_locale "${mp}"
    _infer_from_keymap "${mp}"
    _infer_kernel_type "${mp}"
    _infer_swap_type "${mp}"
    _infer_surface_from_installed "${mp}"
    _infer_secureboot_from_installed "${mp}"
    _infer_luks_from_installed "${mp}"
    _infer_peripherals_from_installed "${mp}"
    return 0
}

# infer_config_from_partition — Read config from an installed system's files
# Usage: infer_config_from_partition /dev/sdX2 ext4
# Returns: 0 = sufficient config inferred, 1 = insufficient
infer_config_from_partition() {
    local part="$1"
    local fstype="$2"

    # Set direct values from arguments
    ROOT_PARTITION="${part}"
    FILESYSTEM="${fstype}"

    with_installed_root "${part}" "${fstype}" _infer_all || true

    # crypttab is written later than fstab, so its absence proves nothing. An open
    # container under the root does.
    luks_from_mapping "${part}" || true

    # With LUKS the root is /dev/mapper/<name>; the disk is under the container
    TARGET_DISK=$(_partition_to_disk "${LUKS_PARTITION:-${ROOT_PARTITION}}")
    export ROOT_PARTITION FILESYSTEM TARGET_DISK
    _infer_partition_scheme

    if _infer_sufficient_config; then
        einfo "Config inference: sufficient configuration inferred from ${part}"
        return 0
    else
        ewarn "Config inference: insufficient data from ${part}"
        return 1
    fi
}

# bytes_to_human — Convert bytes to human readable
bytes_to_human() {
    local bytes="$1"
    if ((bytes >= 1073741824)); then
        printf "%.1f GiB" "$(echo "scale=1; ${bytes}/1073741824" | bc)"
    elif ((bytes >= 1048576)); then
        printf "%.1f MiB" "$(echo "scale=1; ${bytes}/1048576" | bc)"
    elif ((bytes >= 1024)); then
        printf "%.1f KiB" "$(echo "scale=1; ${bytes}/1024" | bc)"
    else
        printf "%d B" "${bytes}"
    fi
}

# get_cpu_count — Number of CPUs
get_cpu_count() {
    nproc 2>/dev/null || echo 4
}

# generate_password_hash — Create SHA-512 password hash
generate_password_hash() {
    local password="$1"
    openssl passwd -6 -stdin <<< "${password}" 2>/dev/null || \
    mkpasswd -m sha-512 --stdin <<< "${password}" 2>/dev/null || \
    { eerror "Cannot generate password hash: neither openssl nor mkpasswd available"; return 1; }
}
