#!/usr/bin/env bash
# tests/test_checkpoint.sh — Test checkpoint mechanism (set/reached/validate/migrate)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export _VOID_INSTALLER=1
export LIB_DIR="${SCRIPT_DIR}/lib"
export DATA_DIR="${SCRIPT_DIR}/data"
export LOG_FILE="/tmp/void-test-checkpoint.log"
export DRY_RUN=1
export NON_INTERACTIVE=1

# Use temp dirs for testing (avoid touching real system)
TEST_TMPDIR="$(mktemp -d)"
export CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
export CHECKPOINT_DIR_SUFFIX="/tmp/void-installer-checkpoints"
export MOUNTPOINT="${TEST_TMPDIR}/mnt"
: > "${LOG_FILE}"

source "${LIB_DIR}/constants.sh"
source "${LIB_DIR}/logging.sh"
source "${LIB_DIR}/utils.sh"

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

echo "=== Test: checkpoint_set / checkpoint_reached ==="

checkpoint_set "test_phase"
assert_eq "Checkpoint file created" "true" "$([[ -f "${CHECKPOINT_DIR}/test_phase" ]] && echo true || echo false)"
assert_eq "checkpoint_reached returns true" "true" "$(checkpoint_reached "test_phase" && echo true || echo false)"
assert_eq "Non-existent checkpoint returns false" "false" "$(checkpoint_reached "nonexistent" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_clear ==="

checkpoint_clear
assert_eq "Checkpoint dir removed" "false" "$([[ -d "${CHECKPOINT_DIR}" ]] && echo true || echo false)"
assert_eq "checkpoint_reached false after clear" "false" "$(checkpoint_reached "test_phase" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_validate — preflight always re-runs ==="

checkpoint_set "preflight"
assert_eq "preflight validates false (always re-run)" "false" "$(checkpoint_validate "preflight" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_validate — ROOTFS until the first update is done ==="

# Interrupted in the middle, the update leaves files that are there by name only,
# xbps-install and bash among them (void#51): start again from the ROOTFS.
_valid() { local n; for n in rootfs_download rootfs_verify rootfs_extract xbps_preconfig; do checkpoint_validate "$n" && echo -n "$n "; done; true; }
mkdir -p "${MOUNTPOINT}/usr/bin" "${MOUNTPOINT}/etc/xbps.d"
echo x > "${MOUNTPOINT}/usr/bin/xbps-install"
assert_eq "update not finished: unpack and configure again" "" "$(_valid)"
touch "${MOUNTPOINT}/void-x86_64-ROOTFS-20250202.tar.xz.part"
assert_eq "…half a download is no ROOTFS" "" "$(_valid)"
touch "${MOUNTPOINT}/void-x86_64-ROOTFS-20250202.tar.xz"
assert_eq "…the ROOTFS is still on the disk: no new download" "rootfs_download rootfs_verify " "$(_valid)"
rm "${MOUNTPOINT}"/void-*
checkpoint_set "xbps_update"
assert_eq "update finished: nothing of it again, though the ROOTFS is gone" \
    "rootfs_download rootfs_verify rootfs_extract xbps_preconfig " "$(_valid)"
rm "${CHECKPOINT_DIR}/xbps_update"; checkpoint_set "users"
assert_eq "…a later step proves it as well" "rootfs_download rootfs_verify rootfs_extract xbps_preconfig " "$(_valid)"
checkpoint_clear

echo ""
echo "=== Test: checkpoint_validate — unknown checkpoints trusted ==="

assert_eq "Unknown checkpoint trusted" "true" "$(checkpoint_validate "some_unknown_phase" && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_migrate_to_target ==="

# Reset checkpoint dir to /tmp style
CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"
mkdir -p "${CHECKPOINT_DIR}"
checkpoint_set "disks"
checkpoint_set "rootfs_extract"

local_target="${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"

# Migrate
checkpoint_migrate_to_target

assert_eq "CHECKPOINT_DIR updated" "${local_target}" "${CHECKPOINT_DIR}"
assert_eq "disks checkpoint migrated" "true" "$([[ -f "${local_target}/disks" ]] && echo true || echo false)"
assert_eq "rootfs_extract checkpoint migrated" "true" "$([[ -f "${local_target}/rootfs_extract" ]] && echo true || echo false)"
assert_eq "Old dir removed" "false" "$([[ -d "${TEST_TMPDIR}/checkpoints" ]] && echo true || echo false)"

# Left behind, they came back with every --resume, also after they were found invalid
CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"; mkdir -p "${CHECKPOINT_DIR}" "${MOUNTPOINT}${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}"
touch "${MOUNTPOINT}${MOUNTPOINT}${CHECKPOINT_DIR_SUFFIX}/kernel"
checkpoint_migrate_to_target
assert_eq "Those of an older installer in the wrong place are gone" "false" "$([[ -e "${MOUNTPOINT}${MOUNTPOINT%/*}" ]] && echo true || echo false)"

echo ""
echo "=== Test: checkpoint_migrate idempotency ==="

# Second call should be a no-op (already on target)
checkpoint_migrate_to_target
assert_eq "Idempotent migrate succeeds" "true" "$(checkpoint_reached "disks" && echo true || echo false)"

echo ""
echo "=== Test: xfs puts the directory in its place, where --resume sees it without the journal ==="
fsfreeze() { echo "$1 ${2/#${MOUNTPOINT}/TARGET} $([[ -f "${local_target}/disks" ]] && echo after || echo before)" >> "${TEST_TMPDIR}/freeze"; [[ "$1" != -f || -z "${NO_FREEZE:-}" ]]; }
for _fs in xfs ext4 btrfs; do
    CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"; rm -rf "${local_target}"; : > "${TEST_TMPDIR}/freeze"
    checkpoint_set "disks" >/dev/null 2>&1
    FILESYSTEM="${_fs}" checkpoint_migrate_to_target
    assert_eq "${_fs}" "$([[ "${_fs}" != xfs ]] || echo "-f TARGET after|-u TARGET after")" "$(paste -sd'|' - < "${TEST_TMPDIR}/freeze")"
done
CHECKPOINT_DIR="${TEST_TMPDIR}/checkpoints"; rm -rf "${local_target}"; : > "${TEST_TMPDIR}/freeze"
checkpoint_set "disks" >/dev/null 2>&1
NO_FREEZE=1 FILESYSTEM=xfs checkpoint_migrate_to_target
assert_eq "what was not frozen is not thawed" "-f TARGET after" "$(paste -sd'|' - < "${TEST_TMPDIR}/freeze")"
unset -f fsfreeze

# Cleanup
rm -rf "${TEST_TMPDIR}"
rm -f "${LOG_FILE}"

echo ""
echo "=== Test: data goes to the disk before the checkpoint ==="
# A checkpoint that survives a power cut without its data makes --resume skip a
# phase whose files are empty
out=$(
    CHECKPOINT_DIR="$(mktemp -d)"; mkdir -p "${MOUNTPOINT}/boot/efi"
    sync() { echo "sync $* $([[ -e "${CHECKPOINT_DIR}/rootfs_extract" ]] && echo after || echo before)"; }
    checkpoint_set rootfs_extract 2>/dev/null
    rm -rf "${CHECKPOINT_DIR}"
)
assert_eq "every sync comes before the checkpoint" "" "$(grep -v ' before$' <<< "${out}" || true)"
assert_eq "…the first one of the filesystem it is on, not of the whole machine" "sync -f 0" "$(sed -n 1p <<< "${out}" | cut -d' ' -f1,2) $(sed -n 1p <<< "${out}" | grep -c 'boot/efi' || true)"
assert_eq "…and the ESP is flushed as well" "1" "$(grep -c "${MOUNTPOINT}/boot/efi before" <<< "${out}" || true)"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"

[[ ${FAIL} -eq 0 ]] && exit 0 || exit 1
