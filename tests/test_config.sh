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
             "UMPC_VIDEO_CONNECTOR='x\";touch ${RAN};\"'" "LOCALE=\$'C\\ntouch ${RAN}'"; do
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
# Whatever config_save writes has to come back
for _value in "it's" 'a"b' 'back\slash' $'two\nlines\ttab' $'\e[2J' 'żółć $HOME `x`' "'" "\\'" ' '; do
    USER_FULLNAME="${_value}"; config_save "${TMPFILE3}" >/dev/null 2>&1; USER_FULLNAME=""
    _rc=0; config_load "${TMPFILE3}" >/dev/null 2>&1 || _rc=$?
    assert_eq "round trip: ${_value@Q}" "0 ${_value@Q}" "${_rc} ${USER_FULLNAME@Q}"
    assert_eq "…also in the C locale" "0 ${_value@Q}" "$(export LC_ALL=C; USER_FULLNAME=""; _rc=0; config_load "${TMPFILE3}" >/dev/null 2>&1 || _rc=$?; unset LC_ALL; echo "${_rc} ${USER_FULLNAME@Q}")"
done
rm -f "${RAN}"

# Cleanup
rm -f "${TMPFILE}" "${TMPFILE2}" "${TMPFILE3}" "${LOG_FILE}"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
