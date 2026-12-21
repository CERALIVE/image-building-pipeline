#!/usr/bin/env bash
#
# tests/slot-sync.test.sh — contract test for ceralive-slot-sync (task 26,
# Metis G3/G4/G14: verified local mirror of the healthy booted slot onto the
# other, lagged one).
#
# ONE file, two tiers — the same shape as tests/mkosi-package-staging.test.sh's
# internal CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT gate, not a second opt-in
# file. Everything that needs no privilege — the full refusal-gate matrix, the
# `check` JSON, the dpkg --verify comparison logic, mark-bad/mark-good call
# ordering, SIGTERM handling, the adaptive-index cleanup and rsync's
# `--checksum` behaviour on plain directories — runs unconditionally as
# `default-shell`. Only the REAL loop-mounted ext4 target + real mount/rsync/
# e2fsck leg (xattrs, ACLs, file capabilities, hardlinks, sparse files, and the
# hidden-/boot-under-a-bind-mount trick) needs root or passwordless sudo, and
# is gated internally by CERALIVE_RUN_REAL_SLOT_SYNC_CONTRACT
# (required|skip, default skip; any other value is a usage error, exit 2) —
# the same shape as this repo's other real-* contract gates.
#
# contract-test profile (docs/shell-profiles.md): `set -uo pipefail`, no `-e`
# — every scenario is independent and the harness owns its own exit code via
# tests/lib/assertions.sh's PASS/FAIL counters.
#
# shellcheck shell=bash
# allow: SIZE_OK — both CLI proof tiers share one private fixture and command-stub environment; the registered entry owns their cleanup.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
# shellcheck source=lib/assertions.sh
source "${HERE}/lib/assertions.sh"

SCRIPT="${ROOT}/mkosi/runtime/ceralive-slot-sync.sh"
SCRIPT="${SLOT_SYNC_SCRIPT_OVERRIDE:-${SCRIPT}}"
EXCLUDE_SRC="${ROOT}/mkosi/runtime/ceralive-slot-sync.exclude"
SERVICE_SRC="${ROOT}/mkosi/runtime/ceralive-slot-sync.service"

[[ -f "${SCRIPT}" ]] || { printf 'FAIL: missing %s\n' "${SCRIPT}" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/var/tmp}/ceralive-slot-sync.XXXXXX")"
cleanup() { rm -rf -- "${WORK}"; }
trap cleanup EXIT

mkdir -p "${WORK}/bin" "${WORK}/data/ceralive/update-state" "${WORK}/data/ceralive/rauc" \
  "${WORK}/run/lock" "${WORK}/mnt"

# ---------------------------------------------------------------------------
# Command stubs (unprivileged tier). Every stub records its argv so a test can
# assert both WHAT ran and in WHAT ORDER.
# ---------------------------------------------------------------------------

RAUC_CALLS="${WORK}/rauc-calls.log"
RSYNC_CALLS="${WORK}/rsync-calls.log"
MOUNT_CALLS="${WORK}/mount-calls.log"
UMOUNT_CALLS="${WORK}/umount-calls.log"
E2FSCK_CALLS="${WORK}/e2fsck-calls.log"
FINDMNT_CALLS="${WORK}/findmnt-calls.log"
export E2FSCK_CALLS FINDMNT_CALLS MOUNT_CALLS RAUC_CALLS
# Eligibility is the real version-3 record on a stand-in FAT /boot, read and written
# through the real adapter that RAUC's custom backend delegates to.
export CERALIVE_BOOT_DIR="${WORK}/boot" CERALIVE_BOOT_STATE_FILE="${WORK}/boot/boot_state"
export CERALIVE_BOOT_SCRIPT_ABI="${ROOT}/mkosi/platform/boot/boot-script-abi.sh"
# shellcheck source=lib/boot-scr-sim.sh
source "${HERE}/lib/boot-scr-sim.sh"
selector_source="${ROOT}/mkosi/platform/boot/boot.scr.cmd"
boot_scr_compile "${selector_source}" "${WORK}/v3.scr" || exit 1
sed '/^setenv cera_state_version /d' "${selector_source}" >"${WORK}/legacy.cmd"
boot_scr_compile "${WORK}/legacy.cmd" "${WORK}/legacy.scr" || exit 1
export BOOT_STATE_BIN="${WORK}/bin/ceralive-boot-state"
printf '#!/bin/bash\nexec bash "%s" "$@"\n' "${ROOT}/mkosi/platform/boot/ceralive-boot-state.sh" >"${BOOT_STATE_BIN}"
chmod +x "${BOOT_STATE_BIN}"
mirror_eligibility() { "${BOOT_STATE_BIN}" get-state B 2>/dev/null || printf unreadable; }
cat >"${WORK}/bin/mirror-checkpoint" <<'EOF'
mirror_checkpoint() {
  if [[ "${MIRROR_KILL_AT:-}" == "$1" ]]; then
    kill -KILL "${MIRROR_PID}"
    exit 0
  fi
}
EOF
: >"${RAUC_CALLS}"; : >"${RSYNC_CALLS}"; : >"${MOUNT_CALLS}"; : >"${UMOUNT_CALLS}"
: >"${WORK}/empty"

cat >"${WORK}/bin/rauc" <<EOF
#!/bin/bash
source "${WORK}/bin/mirror-checkpoint"
printf '%s\n' "\$*" >>"${RAUC_CALLS}"
case "\$*" in
  "status --detailed --output-format=json")
    cat "\${RAUC_JSON_FIXTURE}" ;;
  "status mark-bad other")
    mirror_checkpoint before_mark_bad
    [[ "\${RAUC_MARK_BAD_FAIL:-0}" != 1 ]] || exit 1
    # RAUC_MARK_BAD_LIE: success reported, record unchanged.
    [[ "\${RAUC_MARK_BAD_LIE:-0}" == 1 ]] || "\${BOOT_STATE_BIN}" set-state B bad >/dev/null || exit 1
    mirror_checkpoint after_mark_bad ;;
  "status mark-good other")
    mirror_checkpoint after_receipt
    [[ "\${RAUC_MARK_GOOD_FAIL:-0}" != 1 ]] || exit 1
    "\${BOOT_STATE_BIN}" set-state B good >/dev/null || exit 1
    mirror_checkpoint after_mark_good ;;
  *) exit 0 ;;
esac
EOF
chmod +x "${WORK}/bin/rauc"

cat >"${WORK}/bin/busctl" <<'EOF'
#!/bin/bash
printf 's "%s"\n' "${RAUC_OPERATION_FIXTURE:-idle}"
EOF
chmod +x "${WORK}/bin/busctl"

cat >"${WORK}/bin/systemctl" <<'EOF'
#!/bin/bash
if [[ "$1" == "is-active" ]]; then
  [[ "${HAWKBIT_ACTIVE_FIXTURE:-0}" == 1 ]] && exit 0
  exit 3
fi
exit 0
EOF
chmod +x "${WORK}/bin/systemctl"

# --root=<path> --verify prints whichever fixture matches the root suffix, so a
# test can independently script the source-side and target-side dpkg --verify
# answer without a real dpkg database.
cat >"${WORK}/bin/dpkg" <<EOF
#!/bin/bash
if [[ "\$1" == "--audit" ]]; then
  cat "\${DPKG_AUDIT_FIXTURE:-${WORK}/empty}"
  exit 0
fi
for arg in "\$@"; do
  case "\$arg" in
    --root=*/source) cat "\${DPKG_VERIFY_SOURCE_FIXTURE:-${WORK}/empty}"; rc="\${DPKG_VERIFY_SOURCE_EXIT:-0}" ;;
    --root=*/target) cat "\${DPKG_VERIFY_TARGET_FIXTURE:-${WORK}/empty}"; rc="\${DPKG_VERIFY_TARGET_EXIT:-0}" ;;
    *) continue ;;
  esac
  if [[ -n "\${DPKG_VERIFY_ERROR:-}" ]]; then echo "\$DPKG_VERIFY_ERROR" >&2; fi
  exit "\$rc"
done
exit 0
EOF
chmod +x "${WORK}/bin/dpkg"

cat >"${WORK}/bin/rsync" <<EOF
#!/bin/bash
source "${WORK}/bin/mirror-checkpoint"
printf '%s\n' "\$*" >>"${RSYNC_CALLS}"
if [[ -n "\${RSYNC_READY_FIFO:-}" ]]; then
  printf 'ready\n' >"\${RSYNC_READY_FIFO}"
  IFS= read -r _ <"\${RSYNC_HOLD_FIFO}"
fi
if [[ -n "\${MIRROR_KILL_AT:-}" ]]; then
  /usr/bin/rsync -a --delete "\${@: -2}" || exit 1
  mirror_checkpoint during_mirror
fi
exit "\${RSYNC_EXIT:-0}"
EOF
chmod +x "${WORK}/bin/rsync"

cat >"${WORK}/bin/mount" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"${MOUNT_CALLS}"
[[ "\${MOUNT_EXIT:-0}" == 0 ]] || exit "\${MOUNT_EXIT}"
touch "${WORK}/mounted.\$(basename "\${@: -1}")"
exit 0
EOF
chmod +x "${WORK}/bin/mount"

cat >"${WORK}/bin/umount" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"${UMOUNT_CALLS}"
[[ "\${UMOUNT_EXIT:-0}" == 0 ]] || exit "\${UMOUNT_EXIT}"
if [[ "\$1" == "\${CERALIVE_SLOT_SYNC_TARGET}" && -e "\${STALE_TARGET_MOUNT}" ]]; then
  rm -f "\${STALE_TARGET_MOUNT}"; exit 0
fi
[[ -e "${WORK}/mounted.\$(basename "\$1")" ]] || exit 32
rm -f "${WORK}/mounted.\$(basename "\$1")"
exit 0
EOF
chmod +x "${WORK}/bin/umount"

cat >"${WORK}/bin/findmnt" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"${FINDMNT_CALLS}"
[[ ! -e "${STALE_TARGET_MOUNT}" ]] || exit 0
exit "${FINDMNT_EXIT:-1}"
EOF
chmod +x "${WORK}/bin/findmnt"

cat >"${WORK}/bin/e2fsck" <<'EOF'
#!/bin/bash
source "${STALE_TARGET_MOUNT%/*}/bin/mirror-checkpoint"
printf '%s\n' "$*" >>"${E2FSCK_CALLS}"
case "$1" in
  -fy)
    grep -qxF 'status mark-bad other' "${RAUC_CALLS}" || exit 8
    [[ ! -s "${MOUNT_CALLS}" ]] || exit 8
    if [[ -n "${E2FSCK_READY_FIFO:-}" ]]; then
      printf '%s\n' "$$" >"${E2FSCK_READY_FIFO}"
      IFS= read -r release <"${E2FSCK_HOLD_FIFO}"
    fi
    rc="${E2FSCK_REPAIR_EXIT:-0}"
    if [[ "${rc}" -le 2 ]]; then rm -f "${E2FSCK_DIRTY_FILE}"; fi
    mirror_checkpoint after_repair
    exit "${rc}" ;;
  -fn)
    [[ -e "${E2FSCK_DIRTY_FILE}" ]] && exit 4
    if [[ "${LATE_OVERLAY:-}" == early-journal ]]; then
      printf '{' >"${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json"
    fi
    mirror_checkpoint after_verify
    exit "${E2FSCK_EXIT:-0}" ;;
  *) exit 8 ;;
esac
EOF
chmod +x "${WORK}/bin/e2fsck"

cat >"${WORK}/bin/sync" <<'EOF'
#!/bin/bash
if [[ "${1:-}" == "${CERALIVE_SYNC_RECEIPT_FILE}.tmp."* ]]; then
  file="${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json"
  case "${LATE_OVERLAY:-}" in
    version) sed -i 's/7\.2\.0-ceralive2/7.3.0-ceralive2/' "${file}" ;;
    absent) printf 'unexpected\n' >"${file}" ;;
    journal) printf '{' >"${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json" ;;
    source) sed -i 's/"installedCount": 3/"installedCount": 4/' "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json" ;;
  esac
fi
case "${1:-}" in
  "${CERALIVE_SYNC_RECEIPT_FILE}.tmp."*) [[ "${SYNC_RECEIPT_FAIL:-}" != file ]] || exit 1 ;;
  */update-state)
    if [[ -e "${CERALIVE_SYNC_RECEIPT_FILE}" && "${SYNC_RECEIPT_FAIL:-}" == directory ]]; then exit 1; fi ;;
esac
if [[ $# -gt 0 ]]; then exec sync "$@"; fi
EOF
chmod +x "${WORK}/bin/sync"

cat >"${WORK}/bin/nmcli" <<'EOF'
#!/bin/bash
case "$*" in
  '-t -f UUID,TYPE connection show')
    [[ "${NETWORK_CASE:-none}" != profiles-error ]] || exit 1
    [[ "${NETWORK_CASE:-none}" != none ]] || exit 0
    printf '%s\n' '11111111-1111-4111-8111-111111111111:802-11-wireless' ;;
  '-g connection.autoconnect,802-11-wireless.mode connection show uuid 11111111-1111-4111-8111-111111111111')
    case "${NETWORK_CASE}" in
      profile-error) exit 1 ;;
      ap|mesh|adhoc) printf 'yes\n%s\n' "${NETWORK_CASE}" ;;
      manual) printf 'no\ninfrastructure\n' ;;
      *) printf 'yes\ninfrastructure\n' ;;
    esac ;;
  '-t -f UUID,TYPE,DEVICE connection show --active')
    case "${NETWORK_CASE}" in
      active-error) exit 1 ;;
      hotspot) printf '%s\n' '22222222-2222-4222-8222-222222222222:802-11-wireless:mlan0' ;;
      station) printf '%s\n' '11111111-1111-4111-8111-111111111111:802-11-wireless:mlan0' ;;
    esac ;;
  '-g connection.autoconnect,802-11-wireless.mode connection show uuid 22222222-2222-4222-8222-222222222222')
    printf 'no\nap\n' ;;
  *) exit 2 ;;
esac
EOF
cat >"${WORK}/bin/ip" <<'EOF'
#!/bin/bash
case "$*" in
  '-o -4 route show default')
    case "${NETWORK_CASE}" in
      route-error) exit 1 ;;
      ethernet|down|link-error|active-error) echo 'default via 192.0.2.1 dev lan-test proto dhcp' ;;
      linkdown) echo 'default via 192.0.2.1 dev lan-test proto dhcp linkdown' ;;
      station|hotspot) echo 'default via 192.0.2.1 dev mlan0 proto dhcp' ;;
      *) : ;;
    esac ;;
  '-o link show dev '*)
    case "${NETWORK_CASE}" in
      link-error) exit 1 ;;
      down) printf '3: %s: <BROADCAST,MULTICAST> mtu 1500 state DOWN\n' "${!#}" ;;
      *) printf '3: %s: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 state UP\n' "${!#}" ;;
    esac ;;
  *) exit 2 ;;
esac
EOF
cat >"${WORK}/bin/network-timeout" <<'EOF'
#!/bin/bash
shift
exec "$@"
EOF
chmod +x "${WORK}/bin/"{nmcli,ip,network-timeout}
export NMCLI="${WORK}/bin/nmcli" IP_BIN="${WORK}/bin/ip" TIMEOUT_BIN="${WORK}/bin/network-timeout"

# ---------------------------------------------------------------------------
# Environment: every path the script reads is overridden into WORK, so the
# unprivileged tier never touches a real device path.
# ---------------------------------------------------------------------------

export RAUC_BIN="${WORK}/bin/rauc"
export SYSTEMCTL_BIN="${WORK}/bin/systemctl"
export CERALIVE_BUSCTL="${WORK}/bin/busctl"
export DPKG_BIN="${WORK}/bin/dpkg"
export UNAME_BIN="${WORK}/bin/uname" DPKG_QUERY_BIN="${WORK}/bin/dpkg-query"
cat >"${UNAME_BIN}" <<'EOF'
#!/bin/bash
[[ "$*" == -r ]] || exit 1
echo 7.2.0-ceralive-rk3588
EOF
cat >"${DPKG_QUERY_BIN}" <<'EOF'
#!/bin/bash
[[ "${*: -1}" == linux-image-7.2.0-ceralive-rk3588 ]] || exit 1
printf 'hold ok installed\t%s\n' "${INSTALLED_VERSION:-7.2.0-ceralive2}"
EOF
chmod +x "${UNAME_BIN}" "${DPKG_QUERY_BIN}"
export RSYNC_BIN="${WORK}/bin/rsync"
export MOUNT_BIN="${WORK}/bin/mount"
export UMOUNT_BIN="${WORK}/bin/umount"
export E2FSCK_BIN="${WORK}/bin/e2fsck"
export FINDMNT_BIN="${WORK}/bin/findmnt"
export E2FSCK_DIRTY_FILE="${WORK}/dirty-target"
export STALE_TARGET_MOUNT="${WORK}/stale-target-mount"
export SYNC_BIN="${WORK}/bin/sync"
export SHA256SUM_BIN="sha256sum"

export CERALIVE_UPDATE_LOCK_PATH="${WORK}/run/lock/ceralive-update.lock"
export CERALIVE_ACTIVATION_LOCK="${WORK}/run/lock/activation.lock"
export CERALIVE_DPKG_LOCK_FRONTEND="${WORK}/run/lock/dpkg-lock-frontend"
export CERALIVE_PARTLABEL_FAILURE="${WORK}/run/partlabel-guard.failed"
export CERALIVE_SLOT_SYNC_DATA_ROOT="${WORK}/data"
export CERALIVE_UPDATE_STATE_DIR="${WORK}/data/ceralive/update-state"
export CERALIVE_HEALTHY_STATE_FILE="${WORK}/data/ceralive/update-state/healthy-state.json"
export CERALIVE_SYNC_RECEIPT_FILE="${WORK}/data/ceralive/update-state/sync-receipt.json"
export CERALIVE_RAUC_DATA_DIR="${WORK}/data/ceralive/rauc"
export CERALIVE_SLOT_SYNC_SOURCE="${WORK}/mnt/source"
export CERALIVE_SLOT_SYNC_TARGET="${WORK}/mnt/target"
export CERALIVE_SLOT_SYNC_BIND_SOURCE="${WORK}/srcroot"
export CERALIVE_SLOT_SYNC_EXCLUDE="${EXCLUDE_SRC}"
export CERALIVE_PRUNE_PATHS_LIST="${WORK}/prune-paths.list.absent"
export CERALIVE_HEALTHCHECK_BOOT_ID_FILE="${WORK}/boot-id"
export CERALIVE_DPKG_STATUS_FILE="${WORK}/dpkg-status"
export CERALIVE_HAWKBIT_SERVICE="rauc-hawkbit-updater.service"
export CERALIVE_OS_RELEASE_FILE="${WORK}/os-release"
export CERALIVE_IMAGE_VERSION_FILE="${WORK}/image-version.absent"
export CERALIVE_OS_RELEASE_VERSION_FILE="${WORK}/os-release-version"
export RAUC_JSON_FIXTURE="${WORK}/rauc-status.json"

mkdir -p "${WORK}/srcroot"
printf '00000000-0000-4000-8000-00000000dead\n' >"${WORK}/boot-id"
printf 'a dpkg status db\n' >"${WORK}/dpkg-status"
printf 'BUILD_ID="2026.9.99"\n' >"${WORK}/os-release"

BOOT_ID="$(<"${WORK}/boot-id")"
BUILD_ID="2026.9.99"
DPKG_SHA="$(sha256sum "${WORK}/dpkg-status" | awk '{print $1}')"

healthy_state_write() {
  cat >"${CERALIVE_HEALTHY_STATE_FILE}" <<EOF
{"boot_id":"$1","slot":"rootfs.0","build_id":"$3","dpkg_status_sha256":"$2","recorded_at":"2026-09-23T00:00:00Z"}
EOF
}

# rauc_json_fixture <other-slot-extra-json-fragment> — a two-slot rootfs.0
# (booted, class rootfs) / rootfs.1 (other, class rootfs) status document,
# matching RAUC's own emitted shape (json_slot_names/json_slot_object depend on
# this exact nesting: name -> {class, device, ..., [bundle], [installed],
# [activated], status}).
rauc_json_fixture() {
  local other_extra="${1:-}"
  cat >"${RAUC_JSON_FIXTURE}" <<EOF
{"compatible":"ceralive-test","variant":"","booted":"A","boot_primary":"rootfs.0","slots":[{"rootfs.0":{"class":"rootfs","device":"${WORK}/mnt/source","type":"ext4","bootname":"A","state":"booted","parent":null,"mountpoint":"/","boot_status":"good","bundle":{"compatible":"ceralive-test","version":"${BUILD_ID}"},"installed":{"timestamp":"2026-09-20T00:00:00Z","count":3},"activated":{"timestamp":"2026-09-20T00:00:05Z","count":3},"status":"ok"}},{"rootfs.1":{"class":"rootfs","device":"${WORK}/dev/rootfs_b","type":"ext4","bootname":"B","state":"inactive","parent":null,"mountpoint":null,"boot_status":"good"${other_extra},"status":"ok"}}]}
EOF
}

reset_happy_fixtures() {
  rm -f "${CERALIVE_PARTLABEL_FAILURE}"
  unset DPKG_AUDIT_FIXTURE DPKG_VERIFY_SOURCE_FIXTURE DPKG_VERIFY_TARGET_FIXTURE
  unset DPKG_VERIFY_SOURCE_EXIT DPKG_VERIFY_TARGET_EXIT DPKG_VERIFY_ERROR
  unset RAUC_OPERATION_FIXTURE HAWKBIT_ACTIVE_FIXTURE RAUC_MARK_BAD_FAIL RAUC_MARK_GOOD_FAIL RAUC_MARK_BAD_LIE
  unset RSYNC_EXIT RSYNC_READY_FIFO RSYNC_HOLD_FIFO MOUNT_EXIT E2FSCK_EXIT
  unset UMOUNT_EXIT
  unset E2FSCK_REPAIR_EXIT E2FSCK_READY_FIFO E2FSCK_HOLD_FIFO FINDMNT_EXIT
  rm -f "${E2FSCK_DIRTY_FILE}"
  rm -f "${STALE_TARGET_MOUNT}" "${WORK}"/mounted.*
  : >"${E2FSCK_CALLS}"
  : >"${FINDMNT_CALLS}"
  unset SYNC_RECEIPT_FAIL
  printf '2026.10.68\n' >"${CERALIVE_OS_RELEASE_VERSION_FILE}"
  rauc_json_fixture ""   # other slot NEVER installed -> not pending
  healthy_state_write "${BOOT_ID}" "${DPKG_SHA}" "${BUILD_ID}"
  rm -f "${CERALIVE_SYNC_RECEIPT_FILE}"
  mkdir -p "${CERALIVE_BOOT_DIR}"
  cp "${WORK}/v3.scr" "${CERALIVE_BOOT_DIR}/boot.scr"
  "${BOOT_STATE_BIN}" init >/dev/null
  : >"${RAUC_CALLS}"; : >"${RSYNC_CALLS}"; : >"${MOUNT_CALLS}"; : >"${UMOUNT_CALLS}"
}

run_check() { "${SCRIPT}" check; }
run_run()   { "${SCRIPT}" run; }

# Final grant and lock controls.
reset_happy_fixtures
cp -r "${CERALIVE_UPDATE_STATE_DIR}" "${WORK}/before-lock"
exec 7>"${CERALIVE_ACTIVATION_LOCK}"
flock -xn 7 || exit 1
out="$(run_run 2>&1)"; rc=$?
assert_eq "slot-sync: activation lock busy" 75 "${rc}"
[[ "${out}" == *activation-lock-busy* && ! -s "${RAUC_CALLS}" && ! -s "${MOUNT_CALLS}" &&
   ! -s "${E2FSCK_CALLS}" && ! -s "${RSYNC_CALLS}" ]] &&
  diff -qr "${WORK}/before-lock" "${CERALIVE_UPDATE_STATE_DIR}" >/dev/null &&
  flock -n "${CERALIVE_UPDATE_LOCK_PATH}" true && flock -n "${CERALIVE_DPKG_LOCK_FRONTEND}" true \
  && ok "slot-sync: no mutation and earlier locks released" || bad "slot-sync: contention: ${out}"
exec 7>&-
out="$(run_run 2>&1)"; rc=$?
[[ "${rc}" == 0 && -s "${CERALIVE_SYNC_RECEIPT_FILE}" ]] && grep -Fxq 'status mark-good other' "${RAUC_CALLS}" \
  && ok "activation lock released: mirror succeeds" || bad "activation lock retry: ${out}"

reset_happy_fixtures
"${BOOT_STATE_BIN}" set-state B bad
jq '.status="confirmed"' "${ROOT}/tests/fixtures/kernel-stage-contract/pending-overlay.json" \
  >"${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json"
cp "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json" "${WORK}/early-source"
out="$(LATE_OVERLAY=early-journal run_run 2>&1)"; rc=$?
assert_eq "early journal: mirror refuses before overlay publication" 1 "${rc}"
[[ "${out}" == *"journal"* && "$(<"${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json")" == '{' &&
   ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" && "$("${BOOT_STATE_BIN}" get-order)" == A ]] &&
  ! grep -q 'mark-good' "${RAUC_CALLS}" &&
  cmp -s "${WORK}/early-source" "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json" &&
  jq -e '.status=="invalid"' "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json" >/dev/null \
  && ok "early journal: retained invalid target without receipt or grant" || bad "early journal: published untrusted identity: ${out}"
rm -f "${CERALIVE_UPDATE_STATE_DIR}"/{slot-overlay-A,slot-overlay-B,kernel-state}.json

for fault in version absent source journal; do
  reset_happy_fixtures
  "${BOOT_STATE_BIN}" set-state B bad
  if [[ "${fault}" != absent && "${fault}" != journal ]]; then
    jq '.status="confirmed"' "${ROOT}/tests/fixtures/kernel-stage-contract/pending-overlay.json" \
      >"${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json"
  fi
  out="$(LATE_OVERLAY="${fault}" run_run 2>&1)"; rc=$?
  assert_eq "late ${fault}: damaged mirror refuses grant" 1 "${rc}"
  if [[ "${fault}" == journal ]]; then
    [[ "$(<"${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json")" == '{' &&
       ! -e "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json" &&
       ! -e "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json" ]] \
      && ok "late journal: only the journal changed" || bad "late journal: wrong fault"
    rm -f "${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json"
  fi
  [[ "${out}" == *"overlay"* && -s "${CERALIVE_SYNC_RECEIPT_FILE}" &&
     "$("${BOOT_STATE_BIN}" get-order)" == A ]] && ! grep -q 'mark-good' "${RAUC_CALLS}" \
    && ok "late ${fault}: receipt persisted but OTHER remains excluded" || bad "late ${fault}: grant or wrong boundary: ${out}"
  rm -f "${CERALIVE_UPDATE_STATE_DIR}"/slot-overlay-{A,B}.json
done

# A receipt predates this storage fault. Neither a matching running version
# alone nor a matching journal alone can certify the changed source.
for mismatch in revision journal installed; do
  reset_happy_fixtures
  "${BOOT_STATE_BIN}" set-state B bad
  dir="${CERALIVE_UPDATE_STATE_DIR}"
  records="${ROOT}/tests/fixtures/kernel-stage-contract"
  jq '.target_slot="A" | .booted_slot_at_stage="B" | .state="succeeded" |
    .boot_id_at_activation="bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"' \
    "${records}/staged-state.json" >"${dir}/kernel-state.json"
  jq '.status="confirmed"' "${records}/pending-overlay.json" >"${dir}/slot-overlay-A.json"
  cp "${records}/invalid-overlay.json" "${dir}/slot-overlay-B.json"
  run_check | jq -e '.would_refuse == false' >/dev/null \
    && ok "${mismatch}: intact source passes admission" || bad "${mismatch}: invalid setup"
  case "${mismatch}" in
    revision) sed -i 's/7\.2\.0-ceralive2/7.2.0-ceralive3/' "${dir}/slot-overlay-A.json" ;;
    journal) sed -i 's/7\.2\.0-ceralive2/7.2.0-ceralive3/' "${dir}/kernel-state.json" ;;
    installed) export INSTALLED_VERSION=7.2.0-ceralive3 ;;
  esac
  cp -r "${dir}" "${WORK}/before-${mismatch}"
  out="$(run_check)"
  jq -e '.would_refuse and .refuse_reason=="invalid booted kernel overlay"' <<<"${out}" >/dev/null \
    && ok "${mismatch}: check refuses inconsistent source" || bad "${mismatch}: check admitted source: ${out}"
  out="$(run_run 2>&1)"; rc=$?
  assert_eq "${mismatch}: mirror refuses inconsistent source" 1 "${rc}"
  [[ "${out}" == *"invalid booted kernel overlay"* && "$("${BOOT_STATE_BIN}" get-order)" == A &&
     ! -s "${MOUNT_CALLS}" && ! -s "${E2FSCK_CALLS}" && ! -s "${RSYNC_CALLS}" ]] &&
    ! grep -q 'mark-' "${RAUC_CALLS}" && diff -qr "${WORK}/before-${mismatch}" "${dir}" >/dev/null \
    && ok "${mismatch}: intent and rollback untouched" || bad "${mismatch}: order=$("${BOOT_STATE_BIN}" get-order) rc=${rc}"
  unset INSTALLED_VERSION
  rm -f "${dir}"/{kernel-state,kernel-stage-intent,slot-overlay-A,slot-overlay-B}.json
done

reset_happy_fixtures
rauc_json_fixture ',"installed":{"timestamp":"2026-11-01T00:00:00Z"},"activated":{"timestamp":"2026-09-01T00:00:00Z"}'
run_check | jq -e '.would_refuse and .refuse_reason=="other-slot-pending-activation"' >/dev/null &&
  ok 'newer installation blocks mirror check' || bad 'pending install overlooked'
out="$(run_run 2>&1)"; rc=$?
[[ "$rc" == 75 && ! -s "$E2FSCK_CALLS" ]] && ok 'pending installation not overwritten' || bad "pending OS overwritten: $out"

reset_happy_fixtures
mkdir "$CERALIVE_SYNC_RECEIPT_FILE"
out="$(run_run 2>&1)"; rc=$?
[[ "$rc" == 1 && "$("$BOOT_STATE_BIN" get-order)" == A ]] && ! grep -q mark-good "$RAUC_CALLS" &&
  ok 'receipt directory cannot count as publication' || bad "receipt directory granted: $out"
rm -rf -- "$CERALIVE_SYNC_RECEIPT_FILE"
reset_happy_fixtures
echo old >"$CERALIVE_SYNC_RECEIPT_FILE"
mkdir -p "$CERALIVE_RAUC_DATA_DIR/slot.rootfs.1/hash-previous"
out="$(E2FSCK_REPAIR_EXIT=4 run_run 2>&1)"; rc=$?
[[ "$rc" == 1 && ! -e "$CERALIVE_SYNC_RECEIPT_FILE" && ! -e "$CERALIVE_RAUC_DATA_DIR/slot.rootfs.1/hash-previous" ]] &&
  ok 'receipt and index retired before failed repair' || bad "stale evidence after repair: $out"

# The shipped x86 root uses RAUC's native grub backend; it has neither the
# RK3588 parser nor a boot.scr. GRUB marks OTHER bad without removing it from ORDER.
(
  reset_happy_fixtures
  rm -f -- "${CERALIVE_BOOT_DIR}/boot.scr" "${CERALIVE_BOOT_STATE_FILE}".[12]
  mkdir -p "${WORK}/grub-bin"
  printf '[system]\nbootloader=grub\n' >"${WORK}/grub.conf"
  export CERALIVE_PARTLABEL_RAUC_CONF="${WORK}/grub.conf"
  export BOOT_STATE_BIN=/nonexistent-boot-state
  printf 'ORDER=A B\nA_OK=1\nB_OK=1\n' >"${WORK}/grubenv"
  cat >"${WORK}/grub-bin/rauc" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"${RAUC_CALLS}"
case "$*" in
  'status --detailed --output-format=json') cat "${RAUC_JSON_FIXTURE}" ;;
  'status mark-bad other') sed -i 's/^B_OK=.*/B_OK=0/' "${GRUB_TEST_ENV}" ;;
  'status mark-good other') sed -i 's/^B_OK=.*/B_OK=1/' "${GRUB_TEST_ENV}" ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "${WORK}/grub-bin/rauc"
  export RAUC_BIN="${WORK}/grub-bin/rauc" GRUB_TEST_ENV="${WORK}/grubenv"
  check_out="$(run_check 2>&1)"
  run_out="$(run_run 2>&1)" && grep -Fq '"would_refuse":false' <<<"${check_out}" &&
    [[ -s "${RSYNC_CALLS}" && -s "${CERALIVE_SYNC_RECEIPT_FILE}" ]] &&
    grep -Fxq 'B_OK=1' "${GRUB_TEST_ENV}" || { printf '%s\n%s\n' "${check_out}" "${run_out}"; exit 1; }
) >"${WORK}/grub-test.out" 2>&1 && ok "native GRUB check and mirror work without boot.scr or the RK codec" \
  || bad "native GRUB mirror refused: $(<"${WORK}/grub-test.out")"

# A real adapter write under I/O failure, not a synthetic RAUC failure code.
mkdir -p "${WORK}/bad-io"
for f in sync dd; do
  cat >"${WORK}/bad-io/${f}" <<'EOF'
#!/bin/bash
case "${IO_FAULT}:${0##*/} $* " in
  spare-write:dd*" of="*/boot_state.2\ *|spare-sync:sync\ -f*/boot_state.2\ |used-sync:sync\ -f*/boot_state.1\ )
    exit 1 ;;
esac
exec "/usr/bin/${0##*/}" "$@"
EOF
  chmod +x "${WORK}/bad-io/${f}"
done
for fault in spare-write spare-sync used-sync; do
  reset_happy_fixtures
  out="$(PATH="${WORK}/bad-io:${PATH}" IO_FAULT="${fault}" run_run 2>&1)"; rc=$?
  [[ "${rc}" != 0 && ! -s "${RSYNC_CALLS}" && ! -s "${E2FSCK_CALLS}" &&
     ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] && grep -q 'mark-bad other failed' <<<"${out}" \
    && ok "mirror ${fault}: no destructive write or receipt" || bad "mirror ${fault}: ${rc} ${out}"
done

# ===========================================================================
# 1. Refusal-gate matrix (run) — each gate + each lock produces exit 75 and a
#    distinguishable, named reason, and NEVER reaches mark-bad/mark-good.
# ===========================================================================

reset_happy_fixtures
touch "${CERALIVE_PARTLABEL_FAILURE}"
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 1 (partlabel-guard-failed) exit code" 75 "${rc}"
assert_contains "gate 1 reason in stderr" <(printf '%s' "${out}") "partlabel-guard-failed" 2>/dev/null \
  || { printf '%s' "${out}" | grep -qF 'partlabel-guard-failed' && ok "gate 1 reason in stderr" || bad "gate 1 reason in stderr: ${out}"; }
[[ ! -s "${RAUC_CALLS}" ]] && ok "gate 1 never reaches rauc" || bad "gate 1 called rauc: $(<"${RAUC_CALLS}")"

reset_happy_fixtures
printf 'some malformed conffile\n' >"${WORK}/dpkg-audit.txt"
export DPKG_AUDIT_FIXTURE="${WORK}/dpkg-audit.txt"
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 2 (dpkg-audit-nonempty) exit code" 75 "${rc}"
printf '%s' "${out}" | grep -qF 'dpkg-audit-nonempty' && ok "gate 2 reason in stderr" || bad "gate 2 reason: ${out}"
unset DPKG_AUDIT_FIXTURE

reset_happy_fixtures
export RAUC_OPERATION_FIXTURE="installing"
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 3 (rauc-operation-busy) exit code" 75 "${rc}"
printf '%s' "${out}" | grep -qF 'rauc-operation-busy' && ok "gate 3 reason in stderr" || bad "gate 3 reason: ${out}"
unset RAUC_OPERATION_FIXTURE

reset_happy_fixtures
rauc_json_fixture ',"installed":{"timestamp":"2026-09-22T00:00:00Z","count":1}'
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 4 (other-slot-pending-activation) exit code" 75 "${rc}"
printf '%s' "${out}" | grep -qF 'other-slot-pending-activation' && ok "gate 4 reason in stderr" || bad "gate 4 reason: ${out}"

reset_happy_fixtures
export HAWKBIT_ACTIVE_FIXTURE=1
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 5 (hawkbit-updater-active) exit code" 75 "${rc}"
printf '%s' "${out}" | grep -qF 'hawkbit-updater-active' && ok "gate 5 reason in stderr" || bad "gate 5 reason: ${out}"
unset HAWKBIT_ACTIVE_FIXTURE

reset_happy_fixtures
rm -f "${CERALIVE_HEALTHY_STATE_FILE}"
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 6a (healthy-state-missing) exit code" 75 "${rc}"
printf '%s' "${out}" | grep -qF 'healthy-state-missing' && ok "gate 6a reason in stderr" || bad "gate 6a reason: ${out}"

reset_happy_fixtures
healthy_state_write "wrong-boot-id" "${DPKG_SHA}" "${BUILD_ID}"
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 6b (healthy-state-mismatch, boot_id) exit code" 75 "${rc}"
printf '%s' "${out}" | grep -qF 'healthy-state-mismatch' && ok "gate 6b reason in stderr" || bad "gate 6b reason: ${out}"

reset_happy_fixtures
healthy_state_write "${BOOT_ID}" "deadbeef" "${BUILD_ID}"
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 6c (healthy-state-mismatch, dpkg sha) exit code" 75 "${rc}"

reset_happy_fixtures
healthy_state_write "${BOOT_ID}" "${DPKG_SHA}" "some-other-build"
out="$(run_run 2>&1)"; rc=$?
assert_eq "gate 6d (healthy-state-mismatch, build_id) exit code" 75 "${rc}"

reset_happy_fixtures
exec 7>"${CERALIVE_UPDATE_LOCK_PATH}"
flock -x 7
out="$(run_run 2>&1)"; rc=$?
flock -u 7; exec 7>&-
assert_eq "lock 1 (update-lock-busy) exit code" 75 "${rc}"
printf '%s' "${out}" | grep -qF 'update-lock-busy' && ok "lock 1 reason in stderr" || bad "lock 1 reason: ${out}"

reset_happy_fixtures
exec 7>"${CERALIVE_DPKG_LOCK_FRONTEND}"
flock -x 7
out="$(run_run 2>&1)"; rc=$?
flock -u 7; exec 7>&-
assert_eq "lock 2 (dpkg-lock-busy) exit code" 75 "${rc}"
printf '%s' "${out}" | grep -qF 'dpkg-lock-busy' && ok "lock 2 reason in stderr" || bad "lock 2 reason: ${out}"

# ===========================================================================
# 2. `check` — read-only, takes no locks, reports gate inputs as JSON.
# ===========================================================================

reset_happy_fixtures
cp "${HERE}/fixtures/rauc-1.15.2-rock-status.json" "${RAUC_JSON_FIXTURE}"
eval "$(sed -n '/^json_slots_array()/,/^}/p; /^json_slot_names()/,/^}/p; /^json_slot_object()/,/^}/p' "${SCRIPT}")"
real_rauc_json="$(<"${RAUC_JSON_FIXTURE}")"
assert_eq "real RAUC 1.15.2: names exclude all nested bundle keys" $'rootfs.1\nrootfs.0\ncerts.0' "$(json_slot_names "${real_rauc_json}")"
real_slot="$(json_slot_object "${real_rauc_json}" rootfs.0)"
[[ "${real_slot}" == *'"slot_status":{"bundle":{"compatible":null}}}' ]] && ok "real RAUC 1.15.2: slot object includes the complete nested bundle" || bad "truncated slot object: ${real_slot}"
deep_replacement='"compatible":{"extra":{"depth":4}}'
deep_json="${real_rauc_json//\"compatible\":null/${deep_replacement}}"
deep_slot="$(json_slot_object "${deep_json}" rootfs.0)"
[[ "${deep_slot}" == *'"compatible":{"extra":{"depth":4}}}}}' ]] && ok "nested object depth beyond RAUC 1.15.2 stays balanced" || bad "truncated deep slot object: ${deep_slot}"
healthy_state_write "wrong-boot-id" "${DPKG_SHA}" "${BUILD_ID}"
out="$(run_check)"; rc=$?
assert_eq "real RAUC 1.15.2: check exits successfully" 0 "${rc}"
printf '%s' "${out}" | grep -qF '"other_slot":"rootfs.0"' && ok "real RAUC 1.15.2: only the inactive rootfs slot is selected" || bad "check output: ${out}"
printf '%s' "${out}" | grep -qF '"other_slot_device":"/dev/disk/by-partlabel/rootfs_a"' && ok "real RAUC 1.15.2: complete nested slot object exposes device" || bad "check output: ${out}"
printf '%s' "${out}" | grep -qF '"refuse_reason":"healthy-state-mismatch"' && ok "real RAUC 1.15.2: reports the actual blocking gate" || bad "check output: ${out}"

reset_happy_fixtures
out="$(run_check)"; rc=$?
assert_eq "check exit code on healthy fixture" 0 "${rc}"
printf '%s' "${out}" | grep -qF '"would_refuse":false' && ok "check: healthy fixture would not refuse" || bad "check output: ${out}"
printf '%s' "${out}" | grep -qF '"rauc_operation":"idle"' && ok "check: reports rauc_operation" || bad "check output: ${out}"
printf '%s' "${out}" | grep -qF '"other_slot":"rootfs.1"' && ok "check: resolves other_slot by name (never a PARTLABEL)" || bad "check output: ${out}"
printf '%s' "${out}" | grep -qF "\"other_slot_device\":\"${WORK}/dev/rootfs_b\"" && ok "check: resolves other_slot_device from rauc status" || bad "check output: ${out}"
grep -qF 'status --detailed --output-format=json' "${RAUC_CALLS}" && ok "check calls rauc status --detailed --output-format=json" || bad "check did not query rauc status"
[[ ! -e "${CERALIVE_UPDATE_LOCK_PATH}.held" ]] && ok "check takes no destructive action" || bad "check acted destructively"
[[ ! -s "${E2FSCK_CALLS}" && ! -s "${FINDMNT_CALLS}" && ! -s "${MOUNT_CALLS}" ]] && ! grep -qF 'mark-' "${RAUC_CALLS}" \
  && ok "check runs no fsck, mount-state probe, mount or slot marking" || bad "check ran a mutating or probing command"

reset_happy_fixtures
rauc_json_fixture ',"installed":{"timestamp":"2026-09-22T00:00:00Z","count":1}'
out="$(run_check)"
printf '%s' "${out}" | grep -qF '"would_refuse":true' && ok "check: pending-activation fixture reports would_refuse" || bad "check output: ${out}"
printf '%s' "${out}" | grep -qF '"refuse_reason":"other-slot-pending-activation"' && ok "check: reports the exact refuse reason" || bad "check output: ${out}"
printf '%s' "${out}" | grep -qF '"other_slot_installed":true' && ok "check: other_slot_installed true" || bad "check output: ${out}"
printf '%s' "${out}" | grep -qF '"other_slot_activated":false' && ok "check: other_slot_activated false" || bad "check output: ${out}"

# ===========================================================================
# 3. Happy path: full run, stubbed mount/rsync/e2fsck, real filesystem ops for
#    adaptive-index deletion and the sync-receipt.
# ===========================================================================

reset_happy_fixtures
mkdir -p "${CERALIVE_RAUC_DATA_DIR}/slot.rootfs.1/hash-deadbeef" "${CERALIVE_RAUC_DATA_DIR}/slot.rootfs.0/hash-untouched"
printf 'stale-index-bytes\n' >"${CERALIVE_RAUC_DATA_DIR}/slot.rootfs.1/hash-deadbeef/block-hash-index"
printf 'must-not-be-touched\n' >"${CERALIVE_RAUC_DATA_DIR}/slot.rootfs.0/hash-untouched/block-hash-index"

out="$(run_run 2>&1)"; rc=$?
assert_eq "happy path exit code" 0 "${rc}"

grep -qF 'status mark-bad other' "${RAUC_CALLS}" && ok "happy path calls mark-bad other" || bad "happy path did not call mark-bad: $(<"${RAUC_CALLS}")"
grep -qF 'status mark-good other' "${RAUC_CALLS}" && ok "happy path calls mark-good other" || bad "happy path did not call mark-good: $(<"${RAUC_CALLS}")"
bad_line="$(grep -n 'mark-bad other' "${RAUC_CALLS}" | head -n1 | cut -d: -f1)"
good_line="$(grep -n 'mark-good other' "${RAUC_CALLS}" | head -n1 | cut -d: -f1)"
if [[ -n "${bad_line}" && -n "${good_line}" && "${bad_line}" -lt "${good_line}" ]]; then
  ok "mark-bad precedes mark-good"
else
  bad "mark-bad/mark-good ordering wrong: ${bad_line} vs ${good_line}"
fi

grep -qF -- '--checksum' "${RSYNC_CALLS}" && ok "rsync invoked with --checksum" || bad "rsync call missing --checksum: $(<"${RSYNC_CALLS}")"
grep -qF -- '--delete' "${RSYNC_CALLS}" && ok "rsync invoked with --delete" || bad "rsync call missing --delete"
grep -qF -- '-aHAXS' "${RSYNC_CALLS}" && ok "rsync invoked with -aHAXS" || bad "rsync call missing -aHAXS"
grep -qF -- "--exclude-from=${EXCLUDE_SRC}" "${RSYNC_CALLS}" && ok "rsync uses the shipped exclude file" || bad "rsync exclude-from missing: $(<"${RSYNC_CALLS}")"

[[ -e "${CERALIVE_RAUC_DATA_DIR}/slot.rootfs.1/hash-deadbeef" ]] && bad "stale adaptive index for the target slot survived" \
  || ok "stale adaptive index for the mirrored (target) slot was deleted"
[[ -e "${CERALIVE_RAUC_DATA_DIR}/slot.rootfs.0/hash-untouched" ]] && ok "the OTHER slot's own adaptive index was left untouched" \
  || bad "deletion was not scoped to the target slot — it touched a different slot's data"

[[ -f "${CERALIVE_SYNC_RECEIPT_FILE}" ]] && ok "sync-receipt.json written" || bad "sync-receipt.json missing"
receipt="$(<"${CERALIVE_SYNC_RECEIPT_FILE}")"
printf '%s' "${receipt}" | grep -qF "\"state_sha256\": \"${DPKG_SHA}\"" && ok "receipt state_sha256 == current dpkg status sha256" || bad "receipt: ${receipt}"
printf '%s' "${receipt}" | grep -qF "\"build_id\": \"${BUILD_ID}\"" && ok "receipt build_id from /etc/os-release BUILD_ID" || bad "receipt: ${receipt}"
grep -qxF '  "image_version": "2026.10.68",' "${CERALIVE_SYNC_RECEIPT_FILE}" \
  && ok "receipt image_version uses the OS release stamp, not the different bundle/BUILD_ID" || bad "receipt OS release missing or guessed: ${receipt}"
grep -qxF '  "target_slot": "rootfs.1",' "${CERALIVE_SYNC_RECEIPT_FILE}" \
  && ok "receipt target_slot is the mirrored (other) slot" || bad "receipt: ${receipt}"
completed_at="$(sed -n 's/^  "completed_at": "\([0-9TZ:-]*\)"$/\1/p' "${CERALIVE_SYNC_RECEIPT_FILE}")"
[[ "${completed_at}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
  && ok "receipt completion timestamp is UTC" || bad "invalid completed_at: ${completed_at}"
cat >"${WORK}/expected-receipt.json" <<EOF
{
  "state_sha256": "${DPKG_SHA}",
  "build_id": "${BUILD_ID}",
  "image_version": "2026.10.68",
  "target_slot": "rootfs.1",
  "completed_at": "${completed_at}"
}
EOF
cmp -s "${WORK}/expected-receipt.json" "${CERALIVE_SYNC_RECEIPT_FILE}" \
  && ok "receipt retains exactly five keys, their order and two-space format" || bad "receipt wire shape changed: ${receipt}"

grep -qF "${WORK}/srcroot" "${MOUNT_CALLS}" && ok "bind-mounts BIND_SOURCE_ROOT at the source mountpoint" || bad "mount calls: $(<"${MOUNT_CALLS}")"
grep -qE '^--bind ' "${MOUNT_CALLS}" && ok "source mount uses --bind (non-recursive, never --rbind)" || bad "mount calls: $(<"${MOUNT_CALLS}")"
grep -qF -- '--rbind' "${MOUNT_CALLS}" && bad "source mount used --rbind (must be non-recursive --bind)" || ok "source mount never uses --rbind"
grep -qF "${WORK}/mnt/target" "${UMOUNT_CALLS}" && grep -qF "${WORK}/srcroot" "${MOUNT_CALLS}" \
  && ok "both mounts were exercised" || bad "expected both source and target mount activity"
grep -qF "${CERALIVE_SLOT_SYNC_SOURCE}" "${UMOUNT_CALLS}" && grep -qF "${CERALIVE_SLOT_SYNC_TARGET}" "${UMOUNT_CALLS}" \
  && ok "both mountpoints were unmounted on success" || bad "unmount calls: $(<"${UMOUNT_CALLS}")"

# ===========================================================================
# 3a. Repair only the unmounted, already-bad target before mirroring it.
# ===========================================================================

# Given: the target has orphan-list damage that rsync cannot repair.
reset_happy_fixtures
touch "${E2FSCK_DIRTY_FILE}"
export E2FSCK_REPAIR_EXIT=1
# When: the CLI repairs and mirrors the target.
out="$(run_run 2>&1)"; rc=$?
# Then: corrected filesystems are mirrored and independently checked clean.
assert_eq "pre-fsck rc=1: dirty target mirror succeeds" 0 "${rc}"
assert_eq "pre-fsck rc=1: repair then read-only verification target the other device" \
  "$(printf '%s\n' "-fy ${WORK}/dev/rootfs_b" "-fn ${WORK}/dev/rootfs_b")" "$(<"${E2FSCK_CALLS}")"
grep -qF 'status mark-good other' "${RAUC_CALLS}" \
  && ok "pre-fsck rc=1: repaired mirror marked good" || bad "repaired mirror was not marked good: ${out}"

for repair_rc in 2 3 4 8; do
  # Given: repair reports a reboot requirement or an unrepaired filesystem.
  reset_happy_fixtures
  export E2FSCK_REPAIR_EXIT="${repair_rc}"
  # When: the CLI attempts the destructive mirror.
  out="$(run_run 2>&1)"; rc=$?
  # Then: it leaves the target bad without mounting or copying anything.
  assert_eq "pre-fsck rc=${repair_rc}: unrepairable target aborts" 1 "${rc}"
  grep -qF 'status mark-bad other' "${RAUC_CALLS}" \
    && ok "pre-fsck rc=${repair_rc}: target marked bad" || bad "pre-fsck: mark-bad missing"
  grep -qF 'status mark-good other' "${RAUC_CALLS}" \
    && bad "pre-fsck rc=${repair_rc}: mark-good called" || ok "pre-fsck rc=${repair_rc}: target stays bad"
  [[ ! -s "${MOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" ]] \
    && ok "pre-fsck rc=${repair_rc}: no mount or rsync" || bad "unrepairable target was mounted or mirrored"
done

for umount_rc in 0 1; do
  # Given: a killed run left the target mounted at our own mountpoint.
  reset_happy_fixtures
  touch "${STALE_TARGET_MOUNT}"
  export UMOUNT_EXIT="${umount_rc}"
  # When: the next run tries to clear the stale mount before checking the device.
  out="$(run_run 2>&1)"; rc=$?
  # Then: a removable stale mount recovers; a busy mount still refuses repair.
  if [[ "${umount_rc}" -eq 0 ]]; then
    assert_eq "stale target mount: mirror recovers without operator cleanup" 0 "${rc}"
    grep -qF 'status mark-good other' "${RAUC_CALLS}" \
      && ok "stale target mount: recovered mirror marked good" || bad "stale mount blocked recovery: ${out}"
  else
    assert_eq "busy stale target mount: repair refused" 1 "${rc}"
    [[ ! -s "${E2FSCK_CALLS}" && ! -s "${MOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" ]] \
      && ok "busy stale target mount: no fsck, mount or rsync" || bad "busy target was repaired or mirrored"
    grep -qF 'status mark-good other' "${RAUC_CALLS}" \
      && bad "busy stale target mount marked good" || ok "busy stale target mount: target stays bad"
  fi
done

for findmnt_rc in 0 2; do
  # Given: the target is mounted, or mount-state inspection fails.
  reset_happy_fixtures
  export FINDMNT_EXIT="${findmnt_rc}"
  # When: the CLI considers repairing the target.
  out="$(run_run 2>&1)"; rc=$?
  # Then: no filesystem repair, mount or mirror may run; the slot stays bad.
  assert_eq "mount-state rc=${findmnt_rc}: target repair refused" 1 "${rc}"
  assert_eq "mount-state rc=${findmnt_rc}: checks the target device, not its future mountpoint" \
    "-rn -S ${WORK}/dev/rootfs_b" "$(<"${FINDMNT_CALLS}")"
  [[ ! -s "${E2FSCK_CALLS}" && ! -s "${MOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" ]] \
    && ok "mount-state rc=${findmnt_rc}: no fsck, mount or rsync" || bad "unsafe target was repaired or mirrored"
  grep -qF 'status mark-bad other' "${RAUC_CALLS}" \
    && ok "mount-state rc=${findmnt_rc}: target marked bad" || bad "mount-state: mark-bad missing"
  grep -qF 'status mark-good other' "${RAUC_CALLS}" \
    && bad "mount-state rc=${findmnt_rc}: mark-good called" || ok "mount-state rc=${findmnt_rc}: target stays bad"
done

# Given: a healthy mirror whose final read-only filesystem check fails.
reset_happy_fixtures
export E2FSCK_EXIT=4
# When: the CLI completes the copy but cannot verify the result.
out="$(run_run 2>&1)"; rc=$?
# Then: successful pre-repair must not bypass the final verification.
assert_eq "final fsck still rejects a corrupt mirrored result" 1 "${rc}"
grep -qF 'status mark-good other' "${RAUC_CALLS}" \
  && bad "final fsck failure marked good" || ok "final fsck failure leaves the target bad"

# Given: pre-fsck blocks after notifying the test that it has started.
reset_happy_fixtures
export E2FSCK_READY_FIFO="${WORK}/fsck-ready"
export E2FSCK_HOLD_FIFO="${WORK}/fsck-hold"
mkfifo "${E2FSCK_READY_FIFO}" "${E2FSCK_HOLD_FIFO}"
exec 6<>"${E2FSCK_READY_FIFO}"
"${SCRIPT}" run >"${WORK}/fsck-term.out" 2>&1 &
run_pid=$!
# When: TERM is delivered to the script (not directly to the fsck child).
if IFS= read -r -t 10 <&6; then
  kill -TERM "${run_pid}"
  wait "${run_pid}"; rc=$?
  # Then: cancellation stops pre-fsck, releases locks, and never confirms a slot.
  assert_eq "SIGTERM during pre-fsck exits 143" 143 "${rc}"
  grep -qF 'status mark-bad other' "${RAUC_CALLS}" \
    && ok "pre-fsck TERM: target already bad" || bad "pre-fsck TERM: mark-bad missing"
  grep -qF 'status mark-good other' "${RAUC_CALLS}" \
    && bad "pre-fsck TERM: mark-good called" || ok "pre-fsck TERM: target stays bad"
  [[ ! -s "${MOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" ]] \
    && ok "pre-fsck TERM: no mount or rsync" || bad "pre-fsck TERM continued mirroring"
  flock -n "${CERALIVE_UPDATE_LOCK_PATH}" true \
    && ok "pre-fsck TERM: child releases the update lock" || bad "pre-fsck TERM leaked the update lock"
else
  bad "pre-fsck TERM never reached repair: $(<"${WORK}/fsck-term.out")"
  kill -KILL "${run_pid}" 2>/dev/null || true
  wait "${run_pid}" 2>/dev/null || true
fi
exec 6>&-

# ===========================================================================
# 3b. Absent or malformed OS release retains the legacy bundle-version fallback.
# ===========================================================================

for stamp_case in absent empty malformed no-newline extra-line blank-line whitespace nul; do
  # Given: a healthy mirror with an absent or malformed release stamp.
  reset_happy_fixtures
  case "${stamp_case}" in
    absent) rm -f "${CERALIVE_OS_RELEASE_VERSION_FILE}" ;;
    empty) : >"${CERALIVE_OS_RELEASE_VERSION_FILE}" ;;
    malformed) printf '36d8131\n' >"${CERALIVE_OS_RELEASE_VERSION_FILE}" ;;
    no-newline) printf '2026.10.68' >"${CERALIVE_OS_RELEASE_VERSION_FILE}" ;;
    extra-line) printf '2026.10.68\n2026.10.69\n' >"${CERALIVE_OS_RELEASE_VERSION_FILE}" ;;
    blank-line) printf '2026.10.68\n\n' >"${CERALIVE_OS_RELEASE_VERSION_FILE}" ;;
    whitespace) printf ' 2026.10.68\n' >"${CERALIVE_OS_RELEASE_VERSION_FILE}" ;;
    nul) printf '2026.10.68\0\n' >"${CERALIVE_OS_RELEASE_VERSION_FILE}" ;;
  esac
  # When: the CLI completes its mirror.
  out="$(run_run 2>&1)"; rc=$?
  # Then: malformed input cannot replace the known bundle identity.
  assert_eq "${stamp_case} release stamp does not block mirroring" 0 "${rc}"
  grep -qxF "  \"image_version\": \"${BUILD_ID}\"," "${CERALIVE_SYNC_RECEIPT_FILE}" \
    && ok "${stamp_case} release stamp falls back to the booted bundle version" || bad "${stamp_case} release stamp guessed or omitted image_version: $(<"${CERALIVE_SYNC_RECEIPT_FILE}")"
done

for sync_failure in file directory; do
  # Given: receipt persistence fails at one durability boundary.
  reset_happy_fixtures
  export SYNC_RECEIPT_FAIL="${sync_failure}"
  # When: the mirror reaches receipt publication.
  out="$(run_run 2>&1)"; rc=$?
  # Then: the target must stay unconfirmed.
  assert_eq "receipt ${sync_failure} fsync failure aborts mirroring" 1 "${rc}"
  [[ "${out}" == *"sync receipt ${sync_failure} fsync failed"* ]] \
    && ok "receipt ${sync_failure} fault reached publication" || bad "wrong sync failure: ${out}"
  grep -qF 'status mark-good other' "${RAUC_CALLS}" \
    && bad "mark-good followed receipt ${sync_failure} fsync failure" || ok "receipt ${sync_failure} fsync failure leaves target bad"
done

# ===========================================================================
# 4. dpkg --verify comparison: mismatch aborts, identical non-empty passes,
#    and prune-paths.list filtering makes a pruned-only difference a non-issue.
# ===========================================================================

# Keep both state readers beside the isolated executable, but not the mirror library.
cp "${SCRIPT}" "${WORK}/slot-sync"
cp "${ROOT}/mkosi/runtime/ceralive-"{kernel,healthy}-state-lib.sh "${WORK}/"
: >"${WORK}/empty-lib"
printf 'slot_mirror_copy_verify() { return 42; }\n' >"${WORK}/failed-call"
printf 'slot_mirror_copy_verify() { return 0; }\nreturn 42\n' >"${WORK}/failed-load"
for failure in missing-lib empty-lib failed-load failed-call; do
  reset_happy_fixtures
  out="$(CERALIVE_SLOT_MIRROR_LIB="${WORK}/${failure}" \
    bash "${WORK}/slot-sync" run 2>&1)"; rc=$?
  assert_eq "${failure}: mirror aborts" 1 "${rc}"
  grep -qxF 'status mark-good other' "${RAUC_CALLS}" \
    && bad "${failure}: marked other good" || ok "${failure}: no mark-good"
  [[ ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] \
    && ok "${failure}: no receipt" || bad "${failure}: published receipt"
done

printf '??5?????? c /etc/modified-conffile.conf\n' >"${WORK}/verify-both.txt"
for failure in target source both diagnostic stderr-only mixed; do
  reset_happy_fixtures
  case "${failure}" in
    target) export DPKG_VERIFY_TARGET_EXIT=1 ;;
    source) export DPKG_VERIFY_SOURCE_EXIT=137 ;;
    both) export DPKG_VERIFY_SOURCE_EXIT=2 DPKG_VERIFY_TARGET_EXIT=2 DPKG_VERIFY_ERROR='dpkg: error: cannot read database' ;;
    diagnostic) export DPKG_VERIFY_SOURCE_EXIT=1 DPKG_VERIFY_TARGET_EXIT=1 DPKG_VERIFY_ERROR='cannot read database' ;;
    stderr-only|mixed)
      export DPKG_VERIFY_SOURCE_EXIT=1 DPKG_VERIFY_TARGET_EXIT=1 DPKG_VERIFY_ERROR='missing /var/lib/dpkg/status'
      if [[ "${failure}" == mixed ]]; then
        export DPKG_VERIFY_SOURCE_FIXTURE="${WORK}/verify-both.txt" DPKG_VERIFY_TARGET_FIXTURE="${WORK}/verify-both.txt"
      fi ;;
  esac
  out="$(run_run 2>&1)"; rc=$?
  assert_eq "${failure} verify failure aborts" 1 "${rc}"
  grep -qF 'status mark-good other' "${RAUC_CALLS}" \
    && bad "${failure} verify failure marked other good" || ok "${failure} verify failure leaves other bad"
  [[ ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] \
    && ok "${failure} verify failure leaves no receipt" || bad "${failure} verify failure published receipt"
done

reset_happy_fixtures
printf '??5?????? c /etc/only-on-source.conf\n' >"${WORK}/verify-source.txt"
printf '\n' >"${WORK}/verify-target.txt"
export DPKG_VERIFY_SOURCE_FIXTURE="${WORK}/verify-source.txt"
export DPKG_VERIFY_TARGET_FIXTURE="${WORK}/verify-target.txt"
out="$(run_run 2>&1)"; rc=$?
assert_eq "dpkg-verify mismatch aborts (exit code)" 1 "${rc}"
grep -qF 'status mark-good other' "${RAUC_CALLS}" && bad "mark-good called despite a verify mismatch" || ok "mark-good NEVER called on a verify mismatch"
grep -qF "${CERALIVE_SLOT_SYNC_TARGET}" "${UMOUNT_CALLS}" && ok "target unmounted after an aborted verify comparison" || bad "target was not unmounted: $(<"${UMOUNT_CALLS}")"

reset_happy_fixtures
export DPKG_VERIFY_SOURCE_FIXTURE="${WORK}/verify-both.txt"
export DPKG_VERIFY_TARGET_FIXTURE="${WORK}/verify-both.txt"
out="$(run_run 2>&1)"; rc=$?
assert_eq "identical non-empty verify output (conffile modified on both) does not fail" 0 "${rc}"
[[ -s "${CERALIVE_SYNC_RECEIPT_FILE}" ]] && ok "stdout findings publish receipt" || bad "stdout findings lost receipt"
grep -qF 'status mark-good other' "${RAUC_CALLS}" && ok "mark-good called when verify output is identical, even though non-empty" || bad "mark-good not called: $(<"${RAUC_CALLS}")"

reset_happy_fixtures
export DPKG_VERIFY_SOURCE_FIXTURE="${WORK}/verify-both.txt"
export DPKG_VERIFY_TARGET_FIXTURE="${WORK}/verify-both.txt"
export DPKG_VERIFY_SOURCE_EXIT=1 DPKG_VERIFY_TARGET_EXIT=1
out="$(run_run 2>&1)"; rc=$?
assert_eq "matching conffile findings with verify status 1 pass" 0 "${rc}"
grep -qF 'status mark-good other' "${RAUC_CALLS}" && ok "matching findings allow mark-good" || bad "matching findings blocked mark-good"

reset_happy_fixtures
printf '??5?????? c /var/log/pruned.log\n' >"${WORK}/verify-source-pruned.txt"
: >"${WORK}/verify-target-pruned.txt"
printf '/var/log/*\n' >"${WORK}/prune-paths.list"
export CERALIVE_PRUNE_PATHS_LIST="${WORK}/prune-paths.list"
export DPKG_VERIFY_SOURCE_FIXTURE="${WORK}/verify-source-pruned.txt"
export DPKG_VERIFY_TARGET_FIXTURE="${WORK}/verify-target-pruned.txt"
out="$(run_run 2>&1)"; rc=$?
assert_eq "a prune-paths.list-matched difference is not a verify failure" 0 "${rc}"
export CERALIVE_PRUNE_PATHS_LIST="${WORK}/prune-paths.list.absent"

# ===========================================================================
# 5. Operational abort mid-rsync leaves the target marked bad.
# ===========================================================================

reset_happy_fixtures
export RSYNC_EXIT=1
out="$(run_run 2>&1)"; rc=$?
assert_eq "rsync failure aborts (not a refusal — operational exit code)" 1 "${rc}"
grep -qF 'status mark-bad other' "${RAUC_CALLS}" && ok "target was marked bad before the failing rsync" || bad "mark-bad missing: $(<"${RAUC_CALLS}")"
grep -qF 'status mark-good other' "${RAUC_CALLS}" && bad "mark-good called despite a failed rsync" || ok "mark-good NEVER called after a failed rsync — target stays bad"
grep -qF "${CERALIVE_SLOT_SYNC_TARGET}" "${UMOUNT_CALLS}" && ok "target unmounted after a failed rsync" || bad "target not unmounted: $(<"${UMOUNT_CALLS}")"
unset RSYNC_EXIT

# ===========================================================================
# 6. SIGTERM mid-rsync: unmount, leave bad, exit 143.
# ===========================================================================

reset_happy_fixtures
export RSYNC_READY_FIFO="${WORK}/rsync-ready" RSYNC_HOLD_FIFO="${WORK}/rsync-hold"
mkfifo "${RSYNC_READY_FIFO}" "${RSYNC_HOLD_FIFO}"
exec {rsync_ready}<>"${RSYNC_READY_FIFO}"
exec {rsync_hold}<>"${RSYNC_HOLD_FIFO}"
"${SCRIPT}" run >"${WORK}/sigterm-run.out" 2>&1 &
run_pid=$!
if read -r -t 20 -u "${rsync_ready}" ready && [[ "${ready}" == ready && -s "${RSYNC_CALLS}" ]]; then
  ok "SIGTERM scenario: reached the rsync phase before signalling"
  kill -TERM "${run_pid}" 2>/dev/null
  wait "${run_pid}"
  term_rc=$?
  assert_eq "SIGTERM exit code" 143 "${term_rc}"
  grep -qF 'status mark-bad other' "${RAUC_CALLS}" && ok "SIGTERM: target had already been marked bad" || bad "SIGTERM: mark-bad missing"
  grep -qF 'status mark-good other' "${RAUC_CALLS}" && bad "SIGTERM: mark-good was called — target must stay bad" || ok "SIGTERM: mark-good NEVER called"
  grep -qF "${CERALIVE_SLOT_SYNC_TARGET}" "${UMOUNT_CALLS}" && ok "SIGTERM: target unmounted" || bad "SIGTERM: target not unmounted: $(<"${UMOUNT_CALLS}")"
  grep -qF "${CERALIVE_SLOT_SYNC_SOURCE}" "${UMOUNT_CALLS}" && ok "SIGTERM: source unmounted" || bad "SIGTERM: source not unmounted: $(<"${UMOUNT_CALLS}")"
else
  bad "SIGTERM scenario never reached the rsync phase within the deadline: $(<"${WORK}/sigterm-run.out")"
  kill -KILL "${run_pid}" 2>/dev/null || true
fi
exec {rsync_ready}>&- {rsync_hold}>&-
unset RSYNC_READY_FIFO RSYNC_HOLD_FIFO

# ===========================================================================
# 7. --checksum genuinely matters: same size + same mtime, different content.
#    Extracts the shipped rsync flags by TEXT from the real script (the
#    "static test reads by TEXT" rule) and drives the REAL rsync binary
#    directly on plain directories — no mount needed for this property.
# ===========================================================================

shipped_rsync_flags="$(grep -A1 'local -a rsync_args=' "${SCRIPT}" | tr -d '\n')"
printf '%s' "${shipped_rsync_flags}" | grep -qF -- '--checksum' \
  && ok "shipped rsync invocation carries --checksum (extracted by text from the real script)" \
  || bad "shipped rsync invocation is missing --checksum: ${shipped_rsync_flags}"

if command -v rsync >/dev/null 2>&1; then
  mkdir -p "${WORK}/checksum-src" "${WORK}/checksum-dst"
  printf 'AAAA' >"${WORK}/checksum-src/same-size-same-mtime.bin"
  printf 'BBBB' >"${WORK}/checksum-dst/same-size-same-mtime.bin"
  touch -t 202601010000 "${WORK}/checksum-src/same-size-same-mtime.bin" "${WORK}/checksum-dst/same-size-same-mtime.bin"
  rsync -aHAXS --checksum --numeric-ids --delete \
    "${WORK}/checksum-src/" "${WORK}/checksum-dst/" >/dev/null
  if [[ "$(<"${WORK}/checksum-dst/same-size-same-mtime.bin")" == "AAAA" ]]; then
    ok "--checksum copies a same-size/same-mtime file whose CONTENT differs"
  else
    bad "--checksum did not catch a content-only difference (quick-check would have skipped it)"
  fi
else
  bad "rsync is not available on this host — cannot prove the --checksum property"
fi

# ===========================================================================
# 8. Static contract: the unit, the exclude list, and the wiring.
# ===========================================================================

[[ -f "${SERVICE_SRC}" ]] && ok "ceralive-slot-sync.service exists" || bad "missing ${SERVICE_SRC}"
grep -qE '^\[Install\]' "${SERVICE_SRC}" && bad "ceralive-slot-sync.service carries an [Install] section — it must not be boot-enabled" \
  || ok "ceralive-slot-sync.service carries NO [Install] section"
grep -qF 'Type=oneshot' "${SERVICE_SRC}" && ok "unit is Type=oneshot" || bad "unit is not Type=oneshot"
grep -qF 'IOSchedulingClass=idle' "${SERVICE_SRC}" && ok "unit sets IOSchedulingClass=idle" || bad "unit missing IOSchedulingClass=idle"
grep -qF 'Nice=19' "${SERVICE_SRC}" && ok "unit sets Nice=19" || bad "unit missing Nice=19"
grep -qF '/usr/libexec/ceralive/ceralive-slot-sync run' "${SERVICE_SRC}" && ok "unit's ExecStart targets /usr/libexec/ceralive/ceralive-slot-sync run" || bad "unit ExecStart wrong"

for entry in '/var/cache/apt/archives/\*' '/tmp/\*' '/var/tmp/\*' '/run/\*' '/proc/\*' '/sys/\*' '/dev/\*' '/lost\+found'; do
  grep -qE "^${entry}$" "${EXCLUDE_SRC}" && ok "exclude list carries ${entry}" || bad "exclude list missing ${entry}"
done

grep -qF 'setup_slot_sync' "${ROOT}/mkosi/customize/postinst.d/services.sh" \
  && ok "setup_slot_sync is wired into configure_services()" \
  || bad "setup_slot_sync is not called anywhere in postinst.d/services.sh"
grep -qF 'setup_slot_sync() {' "${ROOT}/mkosi/customize/postinst.d/persistence.sh" \
  && ok "setup_slot_sync is defined in postinst.d/persistence.sh" \
  || bad "setup_slot_sync is not defined in postinst.d/persistence.sh"
# This effort's Todo 22 (verity bundles) is uncommitted WIP in
# mkosi.images/runtime/mkosi.postinst.chroot; this task must not touch it —
# confirm the wiring above does not depend on editing that file.
grep -qF 'setup_slot_sync' "${ROOT}/mkosi/mkosi.images/runtime/mkosi.postinst.chroot" \
  && bad "setup_slot_sync must not be called directly from mkosi.postinst.chroot (Todo 22 owns that file right now)" \
  || ok "no new call added to mkosi.postinst.chroot — wiring goes through configure_services() instead"

# Kernel lifecycle gates use real producer records with all other gates valid.
for state in staging staged armed activating activated; do
  reset_happy_fixtures
  jq --arg state "${state}" '.state = $state | .boot_id_at_activation = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"' \
    "${ROOT}/tests/fixtures/kernel-stage-contract/staged-state.json" >"${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json"
  out="$(run_run 2>&1)"; rc=$?
  assert_eq "kernel ${state} refuses mirror" 75 "${rc}"
  printf '%s' "${out}" | grep -Fq kernel_staged_pending \
    && ok "kernel ${state} exact refusal" || bad "kernel ${state} reason: ${out}"
  if grep -Eq 'mark-(bad|good)' "${RAUC_CALLS}" || [[ -s "${MOUNT_CALLS}" ]]; then
    bad "kernel ${state} mutated slot"
  else
    ok "kernel ${state} performs no slot mutation"
  fi
  out="$(run_check)"
  printf '%s' "${out}" | jq -e '.would_refuse and .refuse_reason == "kernel_staged_pending"' >/dev/null \
    && ok "kernel ${state} check predicts refusal" || bad "kernel ${state} check: ${out}"
done
printf '{"state":' >"${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json"
out="$(run_run 2>&1)"; rc=$?
assert_eq "corrupt kernel state refuses mirror" 75 "${rc}"
printf '%s' "${out}" | grep -Fq kernel_state_invalid \
  && ok 'corrupt kernel state exact refusal' || bad "corrupt state reason: ${out}"

reset_happy_fixtures
jq '.state = "rolled_back" | .boot_id_at_activation = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"' \
  "${ROOT}/tests/fixtures/kernel-stage-contract/staged-state.json" >"${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json"
cp "${ROOT}/tests/fixtures/kernel-stage-contract/pending-overlay.json" "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json"
out="$(run_run 2>&1)"; rc=$?
assert_eq "rolled back kernel permits verified repair" 0 "${rc}"
[[ ! -e "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json" ]] \
  && ok 'repair mirrors booted overlay absence over obsolete pending overlay' \
  || bad 'repair retained obsolete overlay'
grep -Fq 'status mark-good other' "${RAUC_CALLS}" && ok 'repair marks mirrored other eligible' || bad 'repair never marked other eligible'

reset_happy_fixtures
rm "${CERALIVE_UPDATE_STATE_DIR}/kernel-state.json"
jq '.status = "confirmed"' "${ROOT}/tests/fixtures/kernel-stage-contract/pending-overlay.json" \
  >"${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json"
cp "${ROOT}/tests/fixtures/kernel-stage-contract/invalid-overlay.json" "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json"
out="$(run_run 2>&1)"; rc=$?
assert_eq "upgraded booted slot mirror succeeds" 0 "${rc}"
cmp -s "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json" "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json" \
  && ok 'verified mirror copies upgraded booted overlay bytes' || bad 'mirror overlay differs'
reset_happy_fixtures
printf '\0' >>"${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json"
out="$(run_run 2>&1)"; rc=$?
assert_eq "damaged booted overlay aborts mirror" 1 "${rc}"
[[ "${out}" == *"invalid booted kernel overlay"* ]] && ! grep -Fq 'mark-good' "${RAUC_CALLS}" \
  && ok 'damaged identity never certifies OTHER' || bad "damaged identity mirror: ${out}"
reset_happy_fixtures
"${BOOT_STATE_BIN}" set-state B bad
jq '.status="confirmed" | .kernel.version="7.3.0-ceralive2"' \
  "${ROOT}/tests/fixtures/kernel-stage-contract/pending-overlay.json" >"${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-A.json"
cp "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json" "${WORK}/before-identity"
out="$(run_check)"
jq -e '.would_refuse and .refuse_reason=="invalid booted kernel overlay"' <<<"${out}" >/dev/null \
  && ok "check rejects package/version disagreement" || bad "contradictory check: ${out}"
out="$(run_run 2>&1)"; rc=$?
assert_eq "contradictory mirror source refuses before writing" 1 "${rc}"
[[ "$("${BOOT_STATE_BIN}" get-order)" == A && ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" &&
   ! -s "${E2FSCK_CALLS}" && ! -s "${RSYNC_CALLS}" ]] &&
  cmp -s "${WORK}/before-identity" "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json" \
  && ok "contradictory source leaves B unlisted and untouched" || bad "contradictory identity changed OTHER"
rm "${CERALIVE_UPDATE_STATE_DIR}"/slot-overlay-{A,B}.json

# Both writers use the same connectivity admission; exercise their actual
# entry points and inspect the target/boot state, not just the diagnostic.
for network_case in offline ethernet station ap mesh adhoc manual hotspot down linkdown profiles-error \
  profile-error route-error link-error active-error; do
  export NETWORK_CASE="${network_case}"
  case "${network_case}" in
    ethernet|station|ap|mesh|adhoc|manual) network_rc=0 ;;
    *) network_rc=75 ;;
  esac
  reset_happy_fixtures
  out="$(run_check 2>&1)"; rc=$?
  assert_eq "IS-13 ${network_case}: check remains diagnostic" 0 "${rc}"
  if [[ "${network_rc}" == 75 ]]; then
    jq -e '.would_refuse and .refuse_reason == "network-not-connected"' <<<"${out}" >/dev/null \
      && ok "IS-13 ${network_case}: check refuses" || bad "IS-13 ${network_case}: check reported ${out}"
  else
    jq -e '.would_refuse == false' <<<"${out}" >/dev/null \
      && ok "IS-13 ${network_case}: check admits" || bad "IS-13 ${network_case}: check reported ${out}"
  fi
  out="$(run_run 2>&1)"; rc=$?
  assert_eq "IS-13 ${network_case}: slot-sync exit" "${network_rc}" "${rc}"
  if [[ "${network_rc}" == 75 ]]; then
    [[ "${out}" == *network-not-connected* && ! -s "${E2FSCK_CALLS}" && ! -s "${MOUNT_CALLS}" &&
      ! -s "${RSYNC_CALLS}" && ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] &&
      ! grep -q 'mark-' "${RAUC_CALLS}" \
      && ok "IS-13 ${network_case}: slot sync leaves previous slot alone" ||
      bad "IS-13 ${network_case}: slot sync wrote or refused for a different reason: ${out}"
  else
    [[ -s "${RSYNC_CALLS}" && -s "${CERALIVE_SYNC_RECEIPT_FILE}" ]] \
      && ok "IS-13 ${network_case}: slot sync completed copy" || bad "IS-13 ${network_case}: slot sync did not copy"
  fi
done
unset NETWORK_CASE

# An interrupted mirror can leave a stale target mount. Neither command may
# clear it or alter the rollback slot while connectivity admission refuses.
reset_happy_fixtures
export NETWORK_CASE=offline
: >"${STALE_TARGET_MOUNT}"
out="$(run_check 2>&1)"; rc=$?
[[ "${rc}" == 0 ]] && jq -e '.would_refuse and .refuse_reason == "network-not-connected"' <<<"${out}" >/dev/null &&
  [[ ! -s "${UMOUNT_CALLS}" && -e "${STALE_TARGET_MOUNT}" ]] && ! grep -q 'mark-' "${RAUC_CALLS}" \
  && ok 'IS-13 stale mirror: offline check is read-only' || bad "IS-13 stale mirror: check exit=${rc}: ${out}"
out="$(run_run 2>&1)"; rc=$?
[[ "${rc}" == 75 && "${out}" == *network-not-connected* && -e "${STALE_TARGET_MOUNT}" &&
   ! -s "${UMOUNT_CALLS}" && ! -s "${E2FSCK_CALLS}" && ! -s "${RSYNC_CALLS}" &&
   ! -s "${MOUNT_CALLS}" && ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] && ! grep -q 'mark-' "${RAUC_CALLS}" \
  && ok 'IS-13 stale mirror: offline run does not change target' || bad "IS-13 stale mirror: run exit=${rc}: ${out}"
reset_happy_fixtures
unset NETWORK_CASE

# Mirror eligibility is the commit point: the final mark-good has no
# subsequent state transition. Exercise the offline retry and check at each
# observable boundary, including the receipt-published/eligibility-bad window.
for point in before_mark_bad after_mark_bad after_repair during_mirror after_verify after_receipt after_mark_good; do
  reset_happy_fixtures
  mkdir -p "${CERALIVE_SLOT_SYNC_SOURCE}" "${CERALIVE_SLOT_SYNC_TARGET}"
  printf 'new mirror\n' >"${CERALIVE_SLOT_SYNC_SOURCE}/image"
  printf 'old rollback\n' >"${CERALIVE_SLOT_SYNC_TARGET}/image"
  NETWORK_CASE=station MIRROR_KILL_AT="${point}" bash -c \
    'export MIRROR_PID=$$; exec "$@"' mirror "${SCRIPT}" run >"${WORK}/mirror-crash.out" 2>&1
  crash_rc=$?
  flock -w 5 "${CERALIVE_UPDATE_LOCK_PATH}" true || bad "mirror crash matrix ${point}: helper retained lock"
  expected_eligibility=bad expected_bytes='old rollback' expected_receipt=absent
  case "${point}" in before_mark_bad|after_mark_good) expected_eligibility=good ;; esac
  case "${point}" in during_mirror|after_verify|after_receipt|after_mark_good) expected_bytes='new mirror' ;; esac
  case "${point}" in after_receipt|after_mark_good) expected_receipt=present ;; esac
  receipt=absent
  if [[ -f "${CERALIVE_SYNC_RECEIPT_FILE}" ]]; then
    receipt=present
    cp "${CERALIVE_SYNC_RECEIPT_FILE}" "${WORK}/mirror-receipt"
  fi
  if [[ "${crash_rc}" != 137 || "$(mirror_eligibility)" != "${expected_eligibility}" ||
        "$(<"${CERALIVE_SLOT_SYNC_TARGET}/image")" != "${expected_bytes}" || "${receipt}" != "${expected_receipt}" ]]; then
    bad "mirror crash matrix ${point}: incorrect crash snapshot (exit ${crash_rc})"; continue
  fi
  case "${point}" in
    after_repair|during_mirror|after_verify)
      jq -e '.status=="invalid" and .reason=="kernel_staging" and (.attempt | length==36)' \
        "${CERALIVE_UPDATE_STATE_DIR}/slot-overlay-B.json" >/dev/null \
        && ok "${point}: manual boot sees unfinished mirror" || bad "${point}: interrupted mirror has no invalidation" ;;
  esac
  : >"${RAUC_CALLS}"; : >"${E2FSCK_CALLS}"; : >"${UMOUNT_CALLS}"; : >"${RSYNC_CALLS}"; : >"${MOUNT_CALLS}"
  check="$(NETWORK_CASE=offline run_check 2>&1)"; checked=$?
  out="$(NETWORK_CASE=offline run_run 2>&1)"; rc=$?
  if [[ "${checked}/${rc}" == 0/75 && "${out}" == *network-not-connected* &&
        "$(mirror_eligibility)" == "${expected_eligibility}" &&
        "$(<"${CERALIVE_SLOT_SYNC_TARGET}/image")" == "${expected_bytes}" &&
        ! -s "${E2FSCK_CALLS}" && ! -s "${UMOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" && ! -s "${MOUNT_CALLS}" ]] &&
    jq -e '.would_refuse and .refuse_reason == "network-not-connected"' <<<"${check}" >/dev/null &&
    ! grep -q 'mark-' "${RAUC_CALLS}" &&
    { if [[ "${receipt}" == present ]]; then cmp -s "${WORK}/mirror-receipt" "${CERALIVE_SYNC_RECEIPT_FILE}"; else
        [[ ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]]
      fi; }; then
    ok "mirror crash matrix ${point}: check/run preserve ${expected_eligibility} slot and ${receipt} receipt"
  else
    bad "mirror crash matrix ${point}: expected read-only check and offline refusal with no writes (check=${checked}, run=${rc}): ${out}"
  fi
  # Online, the retry repairs and mirrors from the start; mark-good stays last.
  : >"${RAUC_CALLS}"; : >"${E2FSCK_CALLS}"; : >"${RSYNC_CALLS}"
  out="$(NETWORK_CASE=station MIRROR_KILL_AT=none run_run 2>&1)"; rc=$?
  if [[ "${rc}" == 0 && "$(mirror_eligibility)" == good &&
        "$(<"${CERALIVE_SLOT_SYNC_TARGET}/image")" == 'new mirror' && -s "${CERALIVE_SYNC_RECEIPT_FILE}" &&
        "$(grep '^status mark-' "${RAUC_CALLS}")" == $'status mark-bad other\nstatus mark-good other' &&
        "$(cut -d' ' -f1 "${E2FSCK_CALLS}")" == $'-fy\n-fn' && -s "${RSYNC_CALLS}" ]]; then
    ok "mirror crash matrix ${point}: online retry mirrors again and marks good last"
  else
    bad "mirror crash matrix ${point}: online retry exit=${rc}: ${out}"
  fi
done
reset_happy_fixtures

# A rejected first revocation stops before any target write; a rejected final
# grant leaves the verified mirror ineligible until a later run succeeds.
for rejected in mark-bad mark-good; do
  reset_happy_fixtures
  mkdir -p "${CERALIVE_SLOT_SYNC_SOURCE}" "${CERALIVE_SLOT_SYNC_TARGET}"
  printf 'new mirror\n' >"${CERALIVE_SLOT_SYNC_SOURCE}/image"
  printf 'old rollback\n' >"${CERALIVE_SLOT_SYNC_TARGET}/image"
  if [[ "${rejected}" == mark-bad ]]; then
    out="$(NETWORK_CASE=station MIRROR_KILL_AT=none RAUC_MARK_BAD_FAIL=1 run_run 2>&1)"; rc=$?
    [[ "${rc}" == 1 && "$(mirror_eligibility)" == good &&
       "$(<"${CERALIVE_SLOT_SYNC_TARGET}/image")" == 'old rollback' && ! -s "${E2FSCK_CALLS}" &&
       ! -s "${MOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" && ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] &&
      ! grep -q 'mark-good' "${RAUC_CALLS}" \
      && ok "rejected mark-bad: no target write, rollback slot stays good" \
      || bad "rejected mark-bad: exit=${rc}: ${out}"
  else
    out="$(NETWORK_CASE=station MIRROR_KILL_AT=none RAUC_MARK_GOOD_FAIL=1 run_run 2>&1)"; rc=$?
    [[ "${rc}" == 1 && "$(mirror_eligibility)" == bad &&
       "$(<"${CERALIVE_SLOT_SYNC_TARGET}/image")" == 'new mirror' && -s "${CERALIVE_SYNC_RECEIPT_FILE}" ]] \
      && ok "rejected mark-good: verified mirror stays ineligible" \
      || bad "rejected mark-good: exit=${rc}: ${out}"
  fi
  : >"${RAUC_CALLS}"; : >"${E2FSCK_CALLS}"; : >"${RSYNC_CALLS}"; : >"${MOUNT_CALLS}"
  before="$(mirror_eligibility)"
  out="$(NETWORK_CASE=offline run_run 2>&1)"; rc=$?
  [[ "${rc}" == 75 && "$(mirror_eligibility)" == "${before}" && ! -s "${E2FSCK_CALLS}" &&
     ! -s "${MOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" ]] && ! grep -q 'mark-' "${RAUC_CALLS}" \
    && ok "rejected ${rejected}: offline retry leaves the ${before} slot alone" \
    || bad "rejected ${rejected}: offline retry exit=${rc}: ${out}"
  out="$(NETWORK_CASE=station MIRROR_KILL_AT=none run_run 2>&1)"; rc=$?
  [[ "${rc}" == 0 && "$(mirror_eligibility)" == good &&
     "$(<"${CERALIVE_SLOT_SYNC_TARGET}/image")" == 'new mirror' ]] \
    && ok "rejected ${rejected}: online retry completes and marks good" \
    || bad "rejected ${rejected}: online retry exit=${rc}: ${out}"
done
reset_happy_fixtures

(
  umask 022 # dpkg-deb requires a readable control directory inside its package tree.
  PASS=0 FAIL=0
  REPO="${ROOT}"
  # shellcheck source=tests/lib/kernel-stage-fixture.sh
  source "${HERE}/lib/kernel-stage-fixture.sh"
  stage_fixture_init || exit 1
  for network_case in offline ethernet station ap mesh adhoc manual hotspot down linkdown profiles-error \
    profile-error route-error link-error active-error; do
    export NETWORK_CASE="${network_case}"
    stage_fixture_reset
    out="$(stage_run 2>&1)"; rc=$?
    case "${network_case}" in
      ethernet|station|ap|mesh|adhoc|manual)
        assert_eq "IS-13 ${network_case}: kernel-stage exit" 0 "${rc}"
        [[ "$(jq -r .state "${FIXTURE}/state/kernel-state.json")" == staged ]] \
          && ok "IS-13 ${network_case}: kernel stage completed copy" || bad "IS-13 ${network_case}: kernel stage did not copy" ;;
      *)
        assert_eq "IS-13 ${network_case}: kernel-stage exit" 75 "${rc}"
        [[ "${out}" == *network-not-connected* && ! -e "${FIXTURE}/state/kernel-state.json" &&
          "$(stage_eligibility)" == good && -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] &&
          ! grep -qE 'mark-|^fsck |^mount |^mirror$' "${FIXTURE}/events" \
          && ok "IS-13 ${network_case}: kernel stage leaves previous slot alone" ||
          bad "IS-13 ${network_case}: kernel stage wrote or refused for a different reason: ${out}" ;;
    esac
  done
  # Kill from the first RAUC call before its side effect, after the durable
  # staging record exists. Exercise both entrances into interrupted recovery.
  for entry in new-attempt --recover; do
    stage_fixture_reset
    state="${FIXTURE}/state/kernel-state.json"
    overlay="${FIXTURE}/state/slot-overlay-B.json"
    target="${CERALIVE_KERNEL_STAGE_TARGET}/rollback"
    printf '%s\n' 'rollback-image-content' >"${target}"
    NETWORK_CASE=ethernet KILL_AT=before_mark_bad stage_run >"${WORK}/interrupted.out" 2>&1
    assert_eq "IS-13 ${entry}: pre-write crash exit" 137 "$?"
    assert_eq "IS-13 ${entry}: interrupted record persisted" staging "$(jq -r .state "${state}")"
    assert_eq "IS-13 ${entry}: rollback slot still eligible after crash" good "$(stage_eligibility)"
    cp "${state}" "${WORK}/interrupted-state"
    cp "${overlay}" "${WORK}/interrupted-overlay"
    : >"${FIXTURE}/events"
    if [[ "${entry}" == new-attempt ]]; then
      out="$(NETWORK_CASE=offline TEST_ATTEMPT=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb stage_run 2>&1)"
    else
      out="$(NETWORK_CASE=offline stage_recover 2>&1)"
    fi
    rc=$?
    assert_eq "IS-13 ${entry}: offline retry exit" 75 "${rc}"
    assert_eq "IS-13 ${entry}: offline retry verdict" 'ceralive-kernel-stage: network-not-connected' "${out}"
    assert_eq "IS-13 ${entry}: offline retry preserves eligibility" good "$(stage_eligibility)"
    assert_eq "IS-13 ${entry}: offline retry preserves rollback bytes" rollback-image-content "$(<"${target}")"
    cmp -s "${state}" "${WORK}/interrupted-state" && cmp -s "${overlay}" "${WORK}/interrupted-overlay" &&
      [[ -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] && ! grep -qE 'mark-|^umount |^mount |^fsck |^mirror$' "${FIXTURE}/events" \
      && ok "IS-13 ${entry}: offline retry leaves recovery untouched" \
      || bad "IS-13 ${entry}: offline retry ran recovery"
  done
  printf 'IS-13 kernel-stage results: %s passed, %s failed\n' "${PASS}" "${FAIL}"
  (( FAIL == 0 ))
) >"${WORK}/kernel-network.out" 2>&1
rc=$?
cat "${WORK}/kernel-network.out"
assert_eq "IS-13 kernel-stage network matrix" 0 "${rc}"

for receipt in nested duplicate vt ff; do
  reset_happy_fixtures
  case "${receipt}" in
    nested) jq '{unexpected: .}' "${CERALIVE_HEALTHY_STATE_FILE}" >"${WORK}/bad-health" ;;
    duplicate)
      record="$(<"${CERALIVE_HEALTHY_STATE_FILE}")"
      printf '%s,"boot_id":"contradictory-boot"}\n' "${record%\}}" >"${WORK}/bad-health" ;;
    vt|ff)
      "${BOOT_STATE_BIN}" set-state B bad
      head -c -1 "${CERALIVE_HEALTHY_STATE_FILE}" >"${WORK}/bad-health"
      if [[ "${receipt}" == vt ]]; then printf '\v'; else printf '\f'; fi >>"${WORK}/bad-health" ;;
  esac
  cp "${WORK}/bad-health" "${CERALIVE_HEALTHY_STATE_FILE}"
  boot_record_copy "${CERALIVE_BOOT_STATE_FILE}" "${WORK}/receipt-order"
  out="$(run_check)"
  jq -e '.would_refuse and .refuse_reason=="healthy-state-mismatch"' <<<"${out}" >/dev/null \
    && ok "${receipt} receipt: check refuses" || bad "${receipt} receipt: check ${out}"
  out="$(run_run 2>&1)"; rc=$?
  [[ "${rc}" == 75 && "${out}" == *healthy-state-mismatch* ]] &&
    boot_record_same "${WORK}/receipt-order" "${CERALIVE_BOOT_STATE_FILE}" && [[ ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] &&
    ! grep -q 'mark-' "${RAUC_CALLS}" && [[ ! -s "${E2FSCK_CALLS}" && ! -s "${RSYNC_CALLS}" ]] \
    && ok "${receipt} health receipt cannot authorize a mirror" \
    || bad "${receipt} health receipt: mirror exit=${rc}: ${out}"
done

# The selector pair is admission. A legacy boot.scr, an unreadable record or a booted
# slot missing from the order refuses before any write; `check` reports the same
# refusal, writes nothing, and keeps exactly the published JSON keys.
CHECK_KEYS='["dpkg_audit_empty","hawkbit_updater_active","healthy_state_boot_id_match","healthy_state_build_id_match","healthy_state_dpkg_sha256_match","other_slot","other_slot_activated","other_slot_device","other_slot_installed","partlabel_guard_failed","rauc_operation","refuse_reason","would_refuse"]'
for selector_case in legacy-selector bad-script-crc unreadable-record booted-unlisted; do
  reset_happy_fixtures
  case "${selector_case}" in
    legacy-selector) cp "${WORK}/legacy.scr" "${CERALIVE_BOOT_DIR}/boot.scr"; reason="selector-not-qualified" ;;
    bad-script-crc)
      printf X | dd of="${CERALIVE_BOOT_DIR}/boot.scr" bs=1 seek=75 conv=notrunc status=none
      reason="selector-not-qualified" ;;
    unreadable-record) truncate -s 100 "${CERALIVE_BOOT_STATE_FILE}".[12]; reason="selector-state-invalid" ;;
    booted-unlisted) boot_record_state "${CERALIVE_BOOT_STATE_FILE}" B 0 3; reason="booted-slot-not-admitted" ;;
  esac
  boot_record_copy "${CERALIVE_BOOT_STATE_FILE}" "${WORK}/record-before"
  out="$(run_check 2>&1)"; rc=$?
  [[ "${rc}" == 0 ]] && jq -e --arg reason "${reason}" --argjson keys "${CHECK_KEYS}" \
    '.would_refuse and .refuse_reason == $reason and (keys == $keys)' <<<"${out}" >/dev/null &&
    boot_record_same "${WORK}/record-before" "${CERALIVE_BOOT_STATE_FILE}" \
    && ok "selector ${selector_case}: check refuses read-only with the published keys" \
    || bad "selector ${selector_case}: check reported ${out}"
  out="$(run_run 2>&1)"; rc=$?
  [[ "${rc}" == 75 && "${out}" == *"${reason}"* && ! -s "${E2FSCK_CALLS}" && ! -s "${MOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" ]] &&
    ! grep -q 'mark-' "${RAUC_CALLS}" && boot_record_same "${WORK}/record-before" "${CERALIVE_BOOT_STATE_FILE}" \
    && ok "selector ${selector_case}: run refuses before any write" || bad "selector ${selector_case}: run exit=${rc}: ${out}"
done

# A mark-bad that reports success but leaves OTHER listed must stop before e2fsck:
# only the order read back from the record counts.
reset_happy_fixtures
out="$(RAUC_MARK_BAD_LIE=1 run_run 2>&1)"; rc=$?
[[ "${rc}" == 1 && "${out}" == *'still listed in the boot order after mark-bad'* && "$(mirror_eligibility)" == good &&
   ! -s "${E2FSCK_CALLS}" && ! -s "${MOUNT_CALLS}" && ! -s "${RSYNC_CALLS}" ]] && ! grep -q 'mark-good' "${RAUC_CALLS}" \
  && ok "weak mark-bad read-back: no target write" || bad "weak mark-bad read-back: exit=${rc}: ${out}"

# `bad` is not exclusion: an exhausted OTHER at the head of the order is still the
# selector's last resort. The writer unlists it before writing, and grants it last.
reset_happy_fixtures
boot_record_state "${CERALIVE_BOOT_STATE_FILE}" 'B A' 3 0
out="$(run_run 2>&1)"; rc=$?
[[ "${rc}" == 0 && "${out}" == *'marked bad and unlisted'* && "$("${BOOT_STATE_BIN}" get-order)" == 'A B' &&
   "$("${BOOT_STATE_BIN}" get-left B)" == 3 ]] \
  && ok "exhausted-but-listed OTHER is unlisted before the mirror and re-granted after" \
  || bad "exhausted-but-listed OTHER: exit=${rc} order=$("${BOOT_STATE_BIN}" get-order): ${out}"
reset_happy_fixtures

# ===========================================================================
# 9. PRIVILEGED leg: real loop-mounted ext4 target + real mount/rsync/e2fsck.
#    Proves xattr/ACL/file-cap/hardlink/sparse preservation and the hidden
#    ext4-under-a-non-recursive-bind-mount trick. Gated like the other real-*
#    contracts in this repo: skip by default, required fails hard if the host
#    cannot actually run it.
# ===========================================================================

SLOT_SYNC_CONTRACT="${CERALIVE_RUN_REAL_SLOT_SYNC_CONTRACT:-skip}"
case "${SLOT_SYNC_CONTRACT}" in
  required | skip) ;;
  *)
    echo "ERROR: CERALIVE_RUN_REAL_SLOT_SYNC_CONTRACT must be 'required' or 'skip'" >&2
    exit 2
    ;;
esac

real_slot_sync_available() {
  [[ "$(id -u)" == "0" ]] || sudo -n true 2>/dev/null || return 1
  for tool in losetup mkfs.ext4 mount umount e2fsck setfacl getfacl setcap getcap rsync; do
    command -v "${tool}" >/dev/null 2>&1 || return 1
  done
  return 0
}

as_root() {
  if [[ "$(id -u)" == "0" ]]; then "$@"; else sudo -n "$@"; fi
}

# Explicit skip must not even probe sudo. Unset retains automatic detection.
if [[ "${CERALIVE_RUN_REAL_SLOT_SYNC_CONTRACT:-}" != skip ]] && real_slot_sync_available; then
  PRIV_WORK="${WORK}/priv"
  mkdir -p "${PRIV_WORK}"
  loop_dev=""

  priv_cleanup() {
    as_root umount "${CERALIVE_SLOT_SYNC_SOURCE}" 2>/dev/null || true
    as_root umount "${CERALIVE_SLOT_SYNC_TARGET}" 2>/dev/null || true
    as_root umount "${PRIV_WORK}/mnt-check" 2>/dev/null || true
    if [[ -n "${loop_dev}" ]]; then
      as_root losetup -d "${loop_dev}" 2>/dev/null || true
    fi
    as_root umount "${PRIV_WORK}/hidden-boot-check" 2>/dev/null || true
    as_root umount "${PRIV_WORK}/fixture/boot" 2>/dev/null || true
  }
  trap 'priv_cleanup; cleanup' EXIT

  truncate -s 96M "${PRIV_WORK}/target.img"
  loop_dev="$(as_root losetup --find --show "${PRIV_WORK}/target.img")"
  if [[ -z "${loop_dev}" ]]; then
    bad "privileged leg: could not attach a loop device"
  else
    as_root mkfs.ext4 -q -F -L rootfs_test "${loop_dev}"
    as_root chmod 0666 "${loop_dev}"

    # Bind-source fixture: a plain directory tree with a real /boot subdir
    # (the ext4-level content the FAT mount hides), plus xattr/ACL/cap/
    # hardlink/sparse special files.
    mkdir -p "${PRIV_WORK}/fixture/boot" "${PRIV_WORK}/fixture/usr/bin" "${PRIV_WORK}/fixture/etc"
    printf 'ext4-level-boot-content\n' >"${PRIV_WORK}/fixture/boot/hidden-marker.txt"

    # Hardlink pair.
    printf 'hardlinked payload\n' >"${PRIV_WORK}/fixture/etc/original"
    ln "${PRIV_WORK}/fixture/etc/original" "${PRIV_WORK}/fixture/etc/hardlinked"

    # Sparse file: a real 8 MiB hole with two written bytes at each end.
    dd if=/dev/zero of="${PRIV_WORK}/fixture/etc/sparse.bin" bs=1 count=1 seek=8388606 conv=notrunc status=none 2>/dev/null || true
    truncate -s 8388607 "${PRIV_WORK}/fixture/etc/sparse.bin"

    # xattr + ACL + file capability, each best-effort so an unsupported
    # underlying test-host filesystem degrades a single sub-check rather than
    # the whole privileged leg.
    if setfattr -n user.ceralive.test -v hello "${PRIV_WORK}/fixture/etc/original" 2>/dev/null; then
      xattr_ok=1
    else
      xattr_ok=0
    fi
    if setfacl -m u:nobody:r "${PRIV_WORK}/fixture/etc/original" 2>/dev/null; then
      acl_ok=1
    else
      acl_ok=0
    fi
    printf '#!/bin/sh\nexit 0\n' >"${PRIV_WORK}/fixture/usr/bin/capped"
    chmod +x "${PRIV_WORK}/fixture/usr/bin/capped"
    if as_root setcap cap_net_bind_service=+ep "${PRIV_WORK}/fixture/usr/bin/capped" 2>/dev/null; then
      cap_ok=1
    else
      cap_ok=0
    fi

    # The hidden-/boot-under-a-non-recursive-bind-mount property, proven in
    # isolation first: mount a tmpfs OVER the fixture's own ext4-level /boot
    # (simulating the FAT mount install-boot.sh:171-180 documents), then
    # non-recursively bind the fixture root elsewhere and confirm /boot there
    # resolves to the ORIGINAL content, not the tmpfs.
    as_root mount -t tmpfs tmpfs "${PRIV_WORK}/fixture/boot"
    printf 'fat-level-content-must-not-appear\n' | as_root tee "${PRIV_WORK}/fixture/boot/fat-marker.txt" >/dev/null
    mkdir -p "${PRIV_WORK}/hidden-boot-check"
    as_root mount --bind "${PRIV_WORK}/fixture" "${PRIV_WORK}/hidden-boot-check"
    if [[ -f "${PRIV_WORK}/hidden-boot-check/boot/hidden-marker.txt" && ! -e "${PRIV_WORK}/hidden-boot-check/boot/fat-marker.txt" ]]; then
      ok "non-recursive bind mount exposes the ext4-level /boot content, not the tmpfs mounted over it"
    else
      bad "non-recursive bind mount did not expose the hidden ext4-level /boot content as documented"
    fi
    as_root umount "${PRIV_WORK}/hidden-boot-check" 2>/dev/null || true
    as_root umount "${PRIV_WORK}/fixture/boot" 2>/dev/null || true

    # Full end-to-end run against the real loop device, still with the
    # unprivileged rauc/busctl/systemctl/dpkg stubs (no real D-Bus/RAUC
    # service or dpkg database needed to prove the filesystem-level contract).
    export MOUNT_BIN="mount"
    export UMOUNT_BIN="umount"
    export RSYNC_BIN="rsync"
    export E2FSCK_BIN="e2fsck"
    reset_happy_fixtures
    export CERALIVE_SLOT_SYNC_BIND_SOURCE="${PRIV_WORK}/fixture"
    rauc_json_fixture ""
    # rewrite the device in the fixture to the real loop device
    sed -i "s#${WORK}/dev/rootfs_b#${loop_dev}#" "${RAUC_JSON_FIXTURE}"

    priv_run_log="${PRIV_WORK}/run.log"
    # RAUC_BIN/SYSTEMCTL_BIN/CERALIVE_BUSCTL/DPKG_BIN are absolute stub paths
    # and need no PATH help. MOUNT_BIN/UMOUNT_BIN/RSYNC_BIN/E2FSCK_BIN are bare
    # names that must resolve to the REAL binaries via the unmodified system
    # PATH — a "${WORK}/bin:${PATH}" prefix here would resolve them to this
    # same file's own mount/rsync/e2fsck STUBS instead, which only record argv
    # and exit 0, so the leg would "succeed" while mounting and copying nothing.
    priv_run() {
      as_root env \
      RAUC_BIN="${WORK}/bin/rauc" SYSTEMCTL_BIN="${WORK}/bin/systemctl" \
      CERALIVE_BUSCTL="${WORK}/bin/busctl" DPKG_BIN="${WORK}/bin/dpkg" \
      MOUNT_BIN=mount UMOUNT_BIN=umount RSYNC_BIN=rsync E2FSCK_BIN=e2fsck FINDMNT_BIN=findmnt SYNC_BIN=sync \
      SHA256SUM_BIN=sha256sum \
      RAUC_JSON_FIXTURE="${RAUC_JSON_FIXTURE}" \
      CERALIVE_UPDATE_LOCK_PATH="${CERALIVE_UPDATE_LOCK_PATH}" \
      CERALIVE_ACTIVATION_LOCK="${CERALIVE_ACTIVATION_LOCK}" \
      CERALIVE_DPKG_LOCK_FRONTEND="${CERALIVE_DPKG_LOCK_FRONTEND}" \
      CERALIVE_PARTLABEL_FAILURE="${CERALIVE_PARTLABEL_FAILURE}" \
      CERALIVE_SLOT_SYNC_DATA_ROOT="${CERALIVE_SLOT_SYNC_DATA_ROOT}" \
      CERALIVE_UPDATE_STATE_DIR="${CERALIVE_UPDATE_STATE_DIR}" \
      CERALIVE_HEALTHY_STATE_FILE="${CERALIVE_HEALTHY_STATE_FILE}" \
      CERALIVE_SYNC_RECEIPT_FILE="${CERALIVE_SYNC_RECEIPT_FILE}" \
      CERALIVE_RAUC_DATA_DIR="${CERALIVE_RAUC_DATA_DIR}" \
      CERALIVE_SLOT_SYNC_SOURCE="${CERALIVE_SLOT_SYNC_SOURCE}" \
      CERALIVE_SLOT_SYNC_TARGET="${CERALIVE_SLOT_SYNC_TARGET}" \
      CERALIVE_SLOT_SYNC_BIND_SOURCE="${PRIV_WORK}/fixture" \
      CERALIVE_SLOT_SYNC_EXCLUDE="${EXCLUDE_SRC}" \
      CERALIVE_PRUNE_PATHS_LIST="${WORK}/prune-paths.list.absent" \
      CERALIVE_HEALTHCHECK_BOOT_ID_FILE="${WORK}/boot-id" \
      CERALIVE_DPKG_STATUS_FILE="${WORK}/dpkg-status" \
      CERALIVE_HAWKBIT_SERVICE="rauc-hawkbit-updater.service" \
      CERALIVE_OS_RELEASE_FILE="${WORK}/os-release" \
      CERALIVE_IMAGE_VERSION_FILE="${WORK}/image-version.absent" \
      CERALIVE_OS_RELEASE_VERSION_FILE="${CERALIVE_OS_RELEASE_VERSION_FILE}" \
      CERALIVE_BOOT_DIR="${CERALIVE_BOOT_DIR}" CERALIVE_BOOT_STATE_FILE="${CERALIVE_BOOT_STATE_FILE}" \
      CERALIVE_BOOT_SCRIPT_ABI="${CERALIVE_BOOT_SCRIPT_ABI}" \
      BOOT_STATE_BIN="${BOOT_STATE_BIN}" NMCLI="${NMCLI}" IP_BIN="${IP_BIN}" TIMEOUT_BIN="${TIMEOUT_BIN}" \
      bash "${SCRIPT}" run >"${priv_run_log}" 2>&1
    }

    # Given: neither script-owned mountpoint has anything mounted on it.
    # When: the real CLI encounters umount rc 32 during its best-effort clear.
    priv_run
    priv_rc=$?
    # Then: it still completes a verified mirror and confirms the target.
    [[ "${priv_rc}" -eq 0 && -f "${CERALIVE_SYNC_RECEIPT_FILE}" ]] \
      && grep -qF 'status mark-good other' "${RAUC_CALLS}" \
      && ok "privileged leg: no-stale-mount run succeeds, marks good and publishes a receipt" \
      || bad "privileged leg: no-stale-mount run failed (rc=${priv_rc}): $(<"${priv_run_log}")"

    : >"${RAUC_CALLS}"
    rm -f "${CERALIVE_SYNC_RECEIPT_FILE}"
    # Given: SIGKILL left the real target mounted at the previous run's mountpoint.
    mkdir -p "${CERALIVE_SLOT_SYNC_TARGET}"
    as_root mount "${loop_dev}" "${CERALIVE_SLOT_SYNC_TARGET}" \
      && ok "privileged leg: stale target mount prepared" || bad "privileged leg: could not prepare stale target mount"
    priv_run_log="${PRIV_WORK}/stale-run.log"
    # When: the real CLI must clear that mount before its repair guard.
    priv_run
    priv_rc=$?
    # Then: the recovered run completes the same verified mirror as a clean run.
    if [[ "${priv_rc}" -eq 0 ]]; then
      ok "privileged leg: real end-to-end run succeeded"
    else
      bad "privileged leg: real end-to-end run failed (rc=${priv_rc}): $(<"${priv_run_log}")"
    fi
    grep -qF 'status mark-good other' "${RAUC_CALLS}" \
      && ok "privileged leg: stale-mount recovery marked the target good" || bad "privileged leg: stale-mount recovery left target bad"
    [[ -f "${CERALIVE_SYNC_RECEIPT_FILE}" ]] \
      && ok "privileged leg: stale-mount recovery published a receipt" || bad "privileged leg: stale-mount recovery receipt missing"

    # Inspect the mirrored content by mounting the loop device read-only.
    mkdir -p "${PRIV_WORK}/mnt-check"
    as_root mount -o ro "${loop_dev}" "${PRIV_WORK}/mnt-check"

    [[ -f "${PRIV_WORK}/mnt-check/boot/hidden-marker.txt" ]] \
      && ok "privileged leg: hidden ext4-level /boot content was mirrored onto the target" \
      || bad "privileged leg: /boot/hidden-marker.txt missing on the target"

    src_links="$(stat -c '%h' "${PRIV_WORK}/fixture/etc/original")"
    dst_links="$(as_root stat -c '%h' "${PRIV_WORK}/mnt-check/etc/original" 2>/dev/null || echo 0)"
    if [[ -f "${PRIV_WORK}/mnt-check/etc/hardlinked" ]] && [[ "${dst_links}" -ge 2 ]]; then
      ok "privileged leg: hardlink pair preserved (link count ${dst_links}, source ${src_links})"
    else
      bad "privileged leg: hardlink was not preserved (target link count: ${dst_links})"
    fi

    src_blocks="$(stat -c '%b' "${PRIV_WORK}/fixture/etc/sparse.bin")"
    dst_blocks="$(as_root stat -c '%b' "${PRIV_WORK}/mnt-check/etc/sparse.bin" 2>/dev/null || echo -1)"
    dst_size="$(as_root stat -c '%s' "${PRIV_WORK}/mnt-check/etc/sparse.bin" 2>/dev/null || echo -1)"
    if [[ "${dst_size}" == "8388607" && "${dst_blocks}" -le $(( src_blocks + 16 )) ]]; then
      ok "privileged leg: sparse file preserved as sparse (size=${dst_size}, blocks src=${src_blocks} dst=${dst_blocks})"
    else
      bad "privileged leg: sparse file was materialised or truncated (size=${dst_size}, blocks src=${src_blocks} dst=${dst_blocks})"
    fi

    if [[ "${xattr_ok}" -eq 1 ]]; then
      if as_root getfattr -n user.ceralive.test --only-values "${PRIV_WORK}/mnt-check/etc/original" 2>/dev/null | grep -qF hello; then
        ok "privileged leg: xattr preserved"
      else
        bad "privileged leg: xattr NOT preserved"
      fi
    else
      echo "== SKIP xattr preservation check (setfattr unsupported on this host filesystem) =="
    fi

    if [[ "${acl_ok}" -eq 1 ]]; then
      if as_root getfacl -p "${PRIV_WORK}/mnt-check/etc/original" 2>/dev/null | grep -qF 'user:nobody:r'; then
        ok "privileged leg: ACL preserved"
      else
        bad "privileged leg: ACL NOT preserved"
      fi
    else
      echo "== SKIP ACL preservation check (setfacl unsupported on this host filesystem) =="
    fi

    if [[ "${cap_ok}" -eq 1 ]]; then
      if as_root getcap "${PRIV_WORK}/mnt-check/usr/bin/capped" 2>/dev/null | grep -qF 'cap_net_bind_service'; then
        ok "privileged leg: file capability preserved (getcap)"
      else
        bad "privileged leg: file capability NOT preserved"
      fi
    else
      echo "== SKIP file-capability preservation check (setcap unsupported on this host filesystem) =="
    fi

    as_root umount "${PRIV_WORK}/mnt-check" 2>/dev/null || true
    as_root e2fsck -fn "${loop_dev}" >"${PRIV_WORK}/e2fsck.log" 2>&1
    fsck_rc=$?
    [[ "${fsck_rc}" -eq 0 ]] && ok "privileged leg: e2fsck -fn on the mirrored target is clean" \
      || bad "privileged leg: e2fsck -fn reported errors (rc=${fsck_rc}): $(<"${PRIV_WORK}/e2fsck.log")"

    as_root losetup -d "${loop_dev}"
    loop_dev=""
  fi
else
  if [[ "${SLOT_SYNC_CONTRACT}" == "required" ]]; then
    echo "FAIL: CERALIVE_RUN_REAL_SLOT_SYNC_CONTRACT=required but this host cannot run the real loop/ext4/xattr/ACL/cap leg (needs root or passwordless sudo, plus losetup/mkfs.ext4/mount/umount/e2fsck/setfacl/getfacl/setcap/getcap/rsync)" >&2
    exit 1
  fi
  echo "== SKIP real loop-mounted-ext4 slot-sync contract (set CERALIVE_RUN_REAL_SLOT_SYNC_CONTRACT=required) =="
fi

printf '\nRESULT: %d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
