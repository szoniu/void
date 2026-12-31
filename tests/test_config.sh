#!/usr/bin/env bash
# tests/test_config.sh — Test config save/load round-trip
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Setup mock environment
export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/void-test-config.log"
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/config.sh"

PASS=0
FAIL=0

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "${expected}" == "${actual}" ]]; then
        echo "  PASS: ${desc}"
        (( PASS++ )) || true
    else
        echo "  FAIL: ${desc} — expected '${expected}', got '${actual}'"
        (( FAIL++ )) || true
    fi
}

echo "=== Test: Config Round-Trip ==="

# Set some config values
FILESYSTEM="btrfs"
HOSTNAME="test-host"
LOCALE="pl_PL.UTF-8"
BTRFS_SUBVOLUMES="@:/:@home:/home:@var-log:/var/log"
SWAP_TYPE="zram"
EXTRA_PACKAGES="vim git"
ENABLE_NONFREE="yes"
ENABLE_MANGO="yes"
export FILESYSTEM HOSTNAME LOCALE BTRFS_SUBVOLUMES SWAP_TYPE EXTRA_PACKAGES ENABLE_NONFREE ENABLE_MANGO

# Save
TMPFILE="/tmp/void-test-config-$$.conf"
config_save "${TMPFILE}"

# Clear values
unset FILESYSTEM HOSTNAME LOCALE BTRFS_SUBVOLUMES SWAP_TYPE EXTRA_PACKAGES ENABLE_NONFREE ENABLE_MANGO

# Load
config_load "${TMPFILE}"

# Verify
assert_eq "FILESYSTEM" "btrfs" "${FILESYSTEM:-}"
assert_eq "HOSTNAME" "test-host" "${HOSTNAME:-}"
assert_eq "LOCALE" "pl_PL.UTF-8" "${LOCALE:-}"
assert_eq "BTRFS_SUBVOLUMES" "@:/:@home:/home:@var-log:/var/log" "${BTRFS_SUBVOLUMES:-}"
assert_eq "SWAP_TYPE" "zram" "${SWAP_TYPE:-}"
assert_eq "EXTRA_PACKAGES" "vim git" "${EXTRA_PACKAGES:-}"
assert_eq "ENABLE_NONFREE" "yes" "${ENABLE_NONFREE:-}"
assert_eq "ENABLE_MANGO — zapis i odczyt" "yes" "${ENABLE_MANGO:-}"

# Test config_set / config_get
echo ""
echo "=== Test: config_set / config_get ==="
config_set "HOSTNAME" "new-host"
assert_eq "config_set HOSTNAME" "new-host" "$(config_get HOSTNAME)"

# Test special characters
config_set "EXTRA_PACKAGES" "pkg with spaces"
assert_eq "Spaces in value" "pkg with spaces" "$(config_get EXTRA_PACKAGES)"

config_set "BTRFS_SUBVOLUMES" '@:/:@home:/home'
assert_eq "Special chars (@/:)" "@:/:@home:/home" "$(config_get BTRFS_SUBVOLUMES)"

# Test round-trip with special characters
TMPFILE2="/tmp/void-test-config-special-$$.conf"
config_save "${TMPFILE2}"
unset HOSTNAME EXTRA_PACKAGES BTRFS_SUBVOLUMES
config_load "${TMPFILE2}"
assert_eq "Round-trip HOSTNAME" "new-host" "${HOSTNAME:-}"
assert_eq "Round-trip EXTRA_PACKAGES" "pkg with spaces" "${EXTRA_PACKAGES:-}"
assert_eq "Round-trip BTRFS_SUBVOLUMES" "@:/:@home:/home" "${BTRFS_SUBVOLUMES:-}"

# A btrfs config without a layout (hand-written preset, or a config saved after
# the preset skip jumped over the filesystem screen) must get the default one —
# otherwise nothing is created and `mount -o subvol=@` fails right after mkfs
# (real NUC install, 30.10.2026). An explicit empty layout is a choice and stays.
echo ""
echo "=== Test: btrfs layout fallback in config_load ==="
TMPFILE3="/tmp/void-test-config-layout-$$.conf"
printf "%s\n" "FILESYSTEM='btrfs'" "HOSTNAME='layout-host'" > "${TMPFILE3}"
unset FILESYSTEM BTRFS_SUBVOLUMES
config_load "${TMPFILE3}"
assert_eq "btrfs without a layout gets the default one" \
    "@:/:@home:/home:@var-log:/var/log:@snapshots:/.snapshots" "${BTRFS_SUBVOLUMES:-}"

printf "%s\n" "FILESYSTEM='btrfs'" "BTRFS_SUBVOLUMES=''" > "${TMPFILE3}"
unset FILESYSTEM BTRFS_SUBVOLUMES
config_load "${TMPFILE3}"
assert_eq "explicit empty layout is kept" "set-empty" "${BTRFS_SUBVOLUMES+set}-${BTRFS_SUBVOLUMES:-empty}"

printf "%s\n" "FILESYSTEM='ext4'" > "${TMPFILE3}"
unset FILESYSTEM BTRFS_SUBVOLUMES
config_load "${TMPFILE3}"
assert_eq "ext4 gets no btrfs layout" "unset" "${BTRFS_SUBVOLUMES-unset}"

# A preset can come from somebody else, and the installer runs as root (void#40)
echo ""
echo "=== Test: values are read, never run ==="
RAN="/tmp/void-test-config-ran-$$"
# _loads <line> — loaded? ran something? what are HOSTNAME and KEYMAP now?
_loads() {
    (
        rm -f "${RAN}"; HOSTNAME=before KEYMAP=de
        printf '%s\n' "KEYMAP='pl'" "$1" > "${TMPFILE3}"
        rc=0; config_load "${TMPFILE3}" >/dev/null 2>&1 || rc=$?
        echo "${rc} $([[ -e "${RAN}" ]] && echo RAN || echo quiet) ${HOSTNAME} ${KEYMAP}"
    )
}
for _line in "HOSTNAME=\"\$(touch ${RAN})\"" "HOSTNAME=\`touch ${RAN}\`" "HOSTNAME=\$(touch ${RAN})" "HOSTNAME=x; touch ${RAN}" \
             "HOSTNAME=x touch ${RAN}" "HOSTNAME=x#\$(touch ${RAN})" "HOSTNAME \$(touch ${RAN})='x'" "HOSTNAME='x'\$(touch ${RAN})" \
             "HOSTNAME=<(touch ${RAN})" "HOSTNAME=\$'x'\$(touch ${RAN})" "HOSTNAME=(\$(touch ${RAN}))" "HOSTNAME=x&touch ${RAN}" \
             "HOSTNAME=\"\${KEYMAP:=\$(touch ${RAN})}\"" "export HOSTNAME=\$(touch ${RAN})" "HOSTNAME='x" \
             "export  HOSTNAME=\$(touch ${RAN})" $'export\tHOSTNAME='"\$(touch ${RAN})" "HOSTNAME[\$(touch ${RAN})]=x" "HOSTNAME+=\$(touch ${RAN})" \
             "HOSTNAME='x'"$'\r'"#\$(touch ${RAN})" "HOSTNAME='x'"$'\v'"#;touch ${RAN}" "HOSTNAME='x'"$'\f'"#\$(touch ${RAN})" $'\r'"HOSTNAME=x"; do
    assert_eq "refused as a whole: $(printf '%q' "${_line//${RAN}/F}")" "1 quiet before de" "$(_loads "${_line}")"
done
# Plain text that becomes a command later on: bash works out numbers in [[ -le ]], and
# /etc/rc.conf and /etc/default/grub are shell scripts of the installed system
for _line in "SWAP_SIZE_MIB='a[\$(touch ${RAN})]'" "SHRINK_NEW_SIZE_MIB='1+1'" "KEYMAP='\$(touch ${RAN})'" "TIMEZONE='\`touch ${RAN}\`'" \
             "USER_PASSWORD_HASH=\$'\$6\$a\$b\\nroot:\$6\$c\$d'" "ROOT_PASSWORD_HASH='a:b'" "SWAP_SIZE_MIB='08'" "SHRINK_NEW_SIZE_MIB='04000'" \
             "UMPC_PANEL_ORIENTATION='right_side_up init=/bin/sh'" "KEYMAP=\$'\\x24(touch ${RAN})'" \
             "UMPC_VIDEO_CONNECTOR='x\";touch ${RAN};\"'" "LOCALE=\$'C\\ntouch ${RAN}'" \
             "KEYMAP='x/;1e touch ${RAN} #'" "LOCALE='x\\)/;1e touch ${RAN} #'" "LOCALE='pl_PL.UTF-8;id'" "KEYMAP='us@altgr'" \
             "SHRINK_PARTITION='/dev/sda1 -o bind /etc'" "ROOT_PARTITION='-t'" "EXTRA_PACKAGES='vim -R http://x/'" "DESKTOP_EXTRAS='-C /tmp/x'" "DESKTOP_EXTRAS='/tmp/*'"; do
    assert_eq "refused, though it is only text: $(printf '%q' "${_line//${RAN}/F}")" "1 quiet before de" "$(_loads "${_line}")"
done
assert_eq "a hash keeps its dollars" '$6$a$b' "$(printf '%s\n' "ROOT_PASSWORD_HASH='\$6\$a\$b'" > "${TMPFILE3}"; config_load "${TMPFILE3}" >/dev/null 2>&1; echo "${ROOT_PASSWORD_HASH}")"
assert_eq "an unknown name is skipped" "0 quiet before pl" "$(_loads "NOBODY=\$(touch ${RAN})")"
assert_eq "a file from Windows loads without the CR" "0 quiet nuc pl" "$(_loads "HOSTNAME='nuc'"$'\r')"
assert_eq "a full name can be anything" "\$(touch x) \`y\`" "$(printf '%s\n' "USER_FULLNAME='\$(touch x) \`y\`'" > "${TMPFILE3}"; config_load "${TMPFILE3}" >/dev/null 2>&1; echo "${USER_FULLNAME}")"
assert_eq "double quotes, spaces at the end, a comment" "0 quiet a b pl" "$(_loads 'HOSTNAME="a b"   # mine: $(no)')"
assert_eq "a plain word" "0 quiet void-1 pl" "$(_loads 'HOSTNAME=void-1')"
assert_eq "an empty value" "0 quiet  pl" "$(_loads 'HOSTNAME=')"
assert_eq "export in front" "0 quiet nuc pl" "$(_loads $'export \t HOSTNAME=\'nuc\'')"
assert_eq "the last line without its end" "0 last" "$(printf "KEYMAP='pl'\nHOSTNAME='last'" > "${TMPFILE3}"; HOSTNAME=x; config_load "${TMPFILE3}" >/dev/null 2>&1; echo "$? ${HOSTNAME}")"
assert_eq "a locale with a variant, a keymap with a hyphen" "ca_ES.UTF-8@valencia br-abnt2" "$(printf '%s\n' "LOCALE='ca_ES.UTF-8@valencia'" "KEYMAP=br-abnt2" > "${TMPFILE3}"; config_load "${TMPFILE3}" >/dev/null 2>&1; echo "${LOCALE} ${KEYMAP}")"
assert_eq "a device by its id, a name with a hyphen inside" "0 quiet nuc pl" "$(_loads $'HOSTNAME=nuc\nROOT_PARTITION=/dev/disk/by-id/nvme-X_1.2:3-part1\nLUKS_PARTITION=\nEXTRA_PACKAGES=\'libreoffice-kde gst-plugins-good1\'')"
# Whatever config_save writes has to come back
for _value in "it's" 'a"b' 'back\slash' $'two\nlines\ttab' $'\e[2J' 'żółć $HOME `x`' "'" "\\'" ' '; do
    USER_FULLNAME="${_value}"; config_save "${TMPFILE3}" >/dev/null 2>&1; USER_FULLNAME=""
    _rc=0; config_load "${TMPFILE3}" >/dev/null 2>&1 || _rc=$?
    assert_eq "round trip: ${_value@Q}" "0 ${_value@Q}" "${_rc} ${USER_FULLNAME@Q}"
    assert_eq "…also in the C locale" "0 ${_value@Q}" "$(export LC_ALL=C; USER_FULLNAME=""; _rc=0; config_load "${TMPFILE3}" >/dev/null 2>&1 || _rc=$?; unset LC_ALL; echo "${_rc} ${USER_FULLNAME@Q}")"
done
rm -f "${RAN}"

# Comparing printed the values and read them back line by line: the second line of one
# was taken for a name, and ${!name} runs a command standing in an index
echo ""
echo "=== Test: comparing with a preset ==="
export DATA_DIR
source "${LIB_DIR}/preset.sh"
printf '%s\n' "USER_FULLNAME=\$'x\\na[\$(touch ${RAN})]=y'" > "${TMPFILE3}"
assert_eq "a command in the second line of a value is not run" "quiet" "$(preset_compare "${TMPFILE3}" >/dev/null 2>&1 || true; [[ -e "${RAN}" ]] && echo RAN || echo quiet)"
printf '%s\n' "KEYMAP='pl'" "HOSTNAME='box'" > "${TMPFILE3}"
assert_eq "only what differs is listed" "DIFF: HOSTNAME: preset='box' current='mine'" "$(for v in "${CONFIG_VARS[@]}"; do unset "${v}"; done; HOSTNAME=mine KEYMAP=pl; preset_compare "${TMPFILE3}" 2>/dev/null)"
rm -f "${RAN}"

echo ""
echo "=== Test: an exported preset is a file of its own ==="
T=$(mktemp -d)
echo old > "${T}/exported.conf"; chmod 644 "${T}/exported.conf"; exec 3< "${T}/exported.conf"
( ROOT_PASSWORD_HASH='$6$a$b' KEYMAP=pl; preset_export "${T}/exported.conf" with-passwords ) >/dev/null 2>&1 || true
assert_eq "whoever had the old file open does not get the hashes" "old" "$(cat <&3)"; exec 3<&-
assert_eq "…the new one has them" "1" "$(grep -c '^ROOT_PASSWORD_HASH=' "${T}/exported.conf" || true)"
assert_eq "…the new one is for its owner only" "-rw-------" "$(command ls -l "${T}/exported.conf" | cut -c1-10)"
assert_eq "…and loads" "pl" "$( ( unset KEYMAP; config_load "${T}/exported.conf" >/dev/null 2>&1; echo "${KEYMAP:-}" ) )"
assert_eq "a directory is refused, nothing gets into it" "1 0 1" "$(mkdir -p "${T}/dir"; rc=0; preset_export "${T}/dir" >/dev/null 2>&1 || rc=$?; echo "${rc} $(find "${T}/dir" -mindepth 1 | wc -l) $(find "${T}" -maxdepth 1 -name 'dir*' | wc -l)")"
assert_eq "a file that is not there is not taken for a good one" "1 1" "$(rc=0; config_is_safe "${T}/none" 2>/dev/null || rc=$?; rc2=0; preset_compare "${T}/none" >/dev/null 2>&1 || rc2=$?; echo "${rc} ${rc2}")"
assert_eq "…with nothing left beside it" "1" "$(find "${T}" -maxdepth 1 -name 'exported.conf*' | wc -l | tr -d ' ')"
rm -rf "${T}"

T=$(mktemp -d); F="${T}/preset.conf"; export CONFIG_FILE="${T}/config.conf"
echo ""
echo "=== Test: whose file it is: the one of a fixed name in /tmp can be anybody's ==="
# ls that gives the file to another user, as only root could
mkdir -p "${T}/owner"
printf '#!/bin/sh\nPATH="${PATH#*:}" ls "$@" | awk -v o="${OWNER}" -v m="${MODE:-}" '\''{ if (o != "") $3 = o; if (m != "") $1 = m; print }'\''\n' > "${T}/owner/ls"; chmod +x "${T}/owner/ls"
# _ours <owner> <who runs it> [who has asked for sudo] — yes or no
_ours() {
    ( export PATH="${T}/owner:${PATH}" OWNER="$1" MODE="${MODE:-}"; unset SUDO_UID DOAS_USER; if [[ -n "${3:-}" ]]; then SUDO_UID="$3"; fi; if [[ -n "${DOAS:-}" ]]; then DOAS_USER="${DOAS}"; fi
      id() { echo 1234; }; eval "$(declare -f config_is_ours | sed "s/\${EUID}/$2/g")"; if config_is_ours "${F}"; then echo yes; else echo no; fi )
}
echo "HOSTNAME='box'" > "${F}"; chmod 600 "${F}"
assert_eq "root's" "yes" "$(_ours 0 0)"
assert_eq "of the one who has asked for sudo" "yes" "$(_ours 1000 0 1000)"
assert_eq "…or for doas" "yes" "$(DOAS=jan _ours 1234 0)"
assert_eq "of somebody else" "no no" "$(_ours 1001 0 1000) $(DOAS=jan _ours 1001 0)"
assert_eq "root by su: nobody has said who asked" "no" "$(_ours 1000 0)"
assert_eq "without root: one's own, and no word of sudo counts" "yes no" "$(_ours 1000 1000) $(_ours 1001 1000 1001)"
assert_eq "others can write to it" "no no" "$(MODE=-rw-rw---- _ours 0 0) $(MODE=-rw-----w- _ours 0 0)"
assert_eq "a link leads anywhere" "no" "$(ln -s "${F}" "${T}/link"; F="${T}/link"; _ours 0 0)"
printf '%s\n' "TARGET_DISK='/dev/null'" "NOBODY='x'" > "${CONFIG_FILE}"; chmod 600 "${CONFIG_FILE}"
_install() { PATH="${T}/owner:${PATH}" OWNER="$1" bash "${SCRIPT_DIR}/install.sh" --install --dry-run --non-interactive "${@:2}" 2>&1 < /dev/null || true; }
assert_eq "--install stops at somebody else's, before it is read" "1 0" "$(_install 4321 > "${T}/out"; grep -c 'was not written by root or by you' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"
rm -f "${T}/absent"
assert_eq "…and at one that is not there: put there a moment later, it would be read unchecked" "1 0" "$(CONFIG_FILE="${T}/absent" _install "" > "${T}/out"; grep -c 'Configuration file not found' "${T}/out" || true) $( ( CONFIG_FILE="${T}/absent"; require_own_config ) >/dev/null 2>&1 && echo 1 || echo 0)"
assert_eq "…reads one's own" "0 1" "$(_install "" > "${T}/out"; grep -c 'was not written by' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"
assert_eq "…and one that is named, whoever wrote it" "0 1" "$(_install 4321 --config "${CONFIG_FILE}" > "${T}/out"; grep -c 'was not written by' "${T}/out" || true) $(grep -c 'NOBODY' "${T}/out" || true)"
rm -rf "${T}"

echo ""
echo "=== Test: what the wizard saves can be loaded ==="
# whiptail puts the chosen items in quotes. The config with them stopped the chroot phase
# of the same installation, after the disk had been erased.
export NON_INTERACTIVE=1
source "${LIB_DIR}/utils.sh"
source "${LIB_DIR}/dialog.sh"
WT=$(mktemp -d); printf '#!/bin/sh\nprintf %%s "\\"firefox\\" \\"kate\\"" >&2\n' > "${WT}/whiptail"; chmod +x "${WT}/whiptail"
assert_eq "a list from whiptail comes without quotes" "firefox kate" "$(DIALOG_CMD="${WT}/whiptail"; dialog_checklist "Apps" firefox "Web" on kate "Text" on 2>/dev/null || true)"
rm -rf "${WT}"
# _summary <variable> <value> — what the summary screen says about it
_summary() { ( printf -v "$1" '%s' "$2"; DRY_RUN=1 validate_config 2>/dev/null || true ) | grep -- "- $1 " || true; }
assert_eq "a value that would be refused later is said on the summary" "1" "$(_summary EXTRA_PACKAGES "vim 'x'" | grep -c 'must not contain' || true)"
assert_eq "…a size with a zero in front too" "- SWAP_SIZE_MIB has to be a number" "$(_summary SWAP_SIZE_MIB 04096)"
assert_eq "…a good one is not mentioned" "" "$(_summary EXTRA_PACKAGES "vim htop")"

# Cleanup
rm -f "${TMPFILE}" "${TMPFILE2}" "${TMPFILE3}" "${LOG_FILE}"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
