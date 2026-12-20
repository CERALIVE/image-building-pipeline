#!/bin/bash
# Device transaction: the caller owns the update flock; this script proves it.
# No -e: every failure must reach fail-closed slot/state bookkeeping.
# shellcheck shell=bash
# allow: SIZE_OK - one device transaction owns the write-ahead and mount lifetime.
set -uo pipefail
readonly KERNEL_STAGE_RECOVER_CONTRACT_VERSION=2
export KERNEL_STAGE_RECOVER_CONTRACT_VERSION

# Reuse slot-sync's read-only gates (its six, connectivity and the selector pair),
# identity readers and COPY/VERIFY library. Sourcing does not run its CLI or acquire
# either lock.
# shellcheck source=mkosi/runtime/ceralive-slot-sync.sh
source "${CERALIVE_SLOT_SYNC_LIB:-/usr/libexec/ceralive/ceralive-slot-sync}" || {
  printf 'cannot load slot-sync library\n' >&2
  exit 75
}
# shellcheck source=mkosi/runtime/ceralive-kernel-state-lib.sh
source "${CERALIVE_KERNEL_STATE_LIB:-/usr/lib/ceralive/ceralive-kernel-state-lib.sh}"
# shellcheck source=lib/shared/slot-reserve.sh
source "${CERALIVE_SLOT_RESERVE_LIB:-/usr/lib/ceralive/slot-reserve.sh}"

PROG=ceralive-kernel-stage
SOURCE_MNT="${CERALIVE_KERNEL_STAGE_SOURCE:-/run/ceralive/kernel-stage/source}"
TARGET_MNT="${CERALIVE_KERNEL_STAGE_TARGET:-/run/ceralive/kernel-stage/target}"
CAPABILITIES="${CERALIVE_UPDATE_CAPABILITIES:-/usr/lib/ceralive/update-capabilities.json}"
BOARD_BOOT="${CERALIVE_BOARD_BOOT:-/usr/lib/ceralive/board-boot.json}"
STATE="${UPDATE_STATE_DIR}/kernel-state.json"
# The write marker lives beside the journal: consumers parse kernel-state.json strictly.
INTENT="${UPDATE_STATE_DIR}/kernel-stage-intent.json"
BOOT_STAGING="${CERALIVE_KERNEL_BOOT_STAGING:-/usr/lib/ceralive/ceralive-kernel-boot-staging}"
BOOT_VERIFY="${CERALIVE_KERNEL_BOOT_VERIFY:-/usr/lib/ceralive/verify-boot-artifacts.sh}"
CHROOT_BIN="${CHROOT_BIN:-chroot}"
COMMAND_TIMEOUT="${CERALIVE_KERNEL_STAGE_COMMAND_TIMEOUT:-600}"
ATTEMPT="" DEB="" PACKAGE="" VERSION="" DEB_SHA="" RELEASE=""
BOOTED_SLOT="" BOOTED_NAME="" BOOTED_SLOT_OBJECT="" TARGET_NAME="" OVERLAY="" BASE_IDENTITY=""
TRANSACTION=0 COMMITTED=0 RECOVERY="" INTENT_STATE="" INTENT_ATTEMPT=""
CHILD_MOUNTS=()

log() { printf '%s: %s\n' "${PROG}" "$*" >&2; }

begin_staging() {
  local now record
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  printf -v record '{"schema":1,"attempt":"%s","package":"%s","version":"%s","deb_sha256":"%s","target_slot":"%s","booted_slot_at_stage":"%s","boot_id_at_activation":null,"state":"staging","reason":null,"timestamps":{"staging":"%s"}}' \
    "${ATTEMPT}" "${PACKAGE}" "${VERSION}" "${DEB_SHA}" "${TARGET_NAME}" "${BOOTED_NAME}" "${now}"
  kernel_snapshot_matches "${STATE}" "${KERNEL_RECORD}" &&
    kernel_atomic_write "${STATE}" "${record}" && kernel_load_state "${UPDATE_STATE_DIR}" &&
    [[ "${KERNEL_RECORD}" == "${record}"$'\n' ]]
}

write_invalid_overlay() {
  kernel_invalidate_overlay "${OVERLAY}" "${ATTEMPT}"
}

# The sidecar records whether this attempt may already have written OTHER:
# `pristine` before the journal exists, `possible` before the first target write.
write_intent() {
  kernel_atomic_write "${INTENT}" "$(printf '{"attempt":"%s","target_write":"%s"}' "${ATTEMPT}" "$1")"
}

# read_intent [attempt] — absent (INTENT_STATE empty) or well-formed, and bound to
# <attempt> when given. Anything else is damaged evidence.
read_intent() {
  local record
  local -A marker=()
  INTENT_STATE="" INTENT_ATTEMPT=""
  [[ -e "${INTENT}" || -L "${INTENT}" ]] || return 0
  kernel_read_document "${INTENT}" record || return $?
  kernel_json_read_object "${record}" marker 'attempt target_write' || return 1
  INTENT_STATE="$(kernel_json_unquote "${marker[target_write]:-}")" &&
    [[ "${INTENT_STATE}" =~ ^(pristine|possible)$ ]] &&
    INTENT_ATTEMPT="$(kernel_json_unquote "${marker[attempt]:-}")" || return 1
  kernel_uuid_valid "${INTENT_ATTEMPT}" || { INTENT_ATTEMPT="" INTENT_STATE=""; return 1; }
  [[ -z "${1:-}" || "${INTENT_ATTEMPT}" == "$1" ]]
}

settle_intent() { rm -rf -- "${INTENT}" && "${SYNC_BIN}" "${UPDATE_STATE_DIR}"; }

format_base_identity() {
  local hash="$1" digest="$2" stamp="$3" count="$4"
  kernel_base_valid "${BOOTED_SLOT}" "${hash}" "${digest}" "${stamp}" "${count}" || return 1
  BASE_IDENTITY="$(printf '{"slot":"%s","bundleHash":"%s","checksum":"%s","installedAt":"%s","installedCount":%s}' \
    "${BOOTED_SLOT}" "${hash}" "${digest}" "${stamp}" "${count}")"
}

# RAUC's record describes the bytes of the last bundle install; once a kernel overlay exists the
# slot's base identity is the overlay's. Returns 2 when the booted slot has no overlay.
capture_overlay_base_identity() {
  local file="${UPDATE_STATE_DIR}/slot-overlay-${BOOTED_NAME}.json" base count
  [[ -e "${file}" || -L "${file}" ]] || return 2
  kernel_booted_identity "${BOOTED_NAME}" "" && [[ "${KERNEL_OVERLAY_STATUS}" == confirmed ]] || return 1
  base="$(kernel_json_object "${KERNEL_OVERLAY_RECORD}" base_bundle_identity)" || return 1
  count="$(kernel_json_member "${base}" installedCount)" || return 1
  format_base_identity "$(kernel_json_string "${base}" bundleHash)" "$(kernel_json_string "${base}" checksum)" \
    "$(kernel_json_string "${base}" installedAt)" "${count}"
}

capture_rauc_base_identity() {
  local status bundle checksum installed count
  status="$(kernel_json_object "${BOOTED_SLOT_OBJECT}" slot_status)" || return 1
  bundle="$(kernel_json_object "${status}" bundle)" || return 1
  checksum="$(kernel_json_object "${status}" checksum)" || return 1
  installed="$(kernel_json_object "${status}" installed)" || return 1
  count="$(kernel_json_member "${installed}" count)" || return 1
  format_base_identity "$(kernel_json_string "${bundle}" hash)" "$(kernel_json_string "${checksum}" sha256)" \
    "$(kernel_json_string "${installed}" timestamp)" "${count}"
}

capture_base_identity() {
  local rc=0
  capture_overlay_base_identity || rc=$?
  [[ "${rc}" -eq 2 ]] || return "${rc}"
  capture_rauc_base_identity
}

stage_cleanup_children() {
  local i rc=0
  for ((i=${#CHILD_MOUNTS[@]}-1; i>=0; i--)); do
    stage_worker "${UMOUNT_BIN}" "${CHILD_MOUNTS[i]}" || rc=1
  done
  CHILD_MOUNTS=()
  return "${rc}"
}

stage_cleanup_mounts() {
  local rc=0
  stage_cleanup_children || rc=1
  if [[ "${SOURCE_MOUNTED}" -eq 1 ]]; then
    stage_worker "${UMOUNT_BIN}" "${SOURCE_MNT}" || rc=1
    SOURCE_MOUNTED=0
  fi
  if [[ "${TARGET_MOUNTED}" -eq 1 ]]; then
    stage_worker "${UMOUNT_BIN}" "${TARGET_MNT}" || rc=1
    TARGET_MOUNTED=0
  fi
  return "${rc}"
}

target_listed() { gate_selector "${BOOTED_NAME}" && [[ " ${SELECTOR_ORDER} " == *" ${TARGET_NAME} "* ]]; }
target_excluded() { gate_selector "${BOOTED_NAME}" && [[ " ${SELECTOR_ORDER} " != *" ${TARGET_NAME} "* ]]; }

# A failed flush may leave an unlisted order visible in cache even on the next
# recovery run. Set-state always rewrites and flushes, even if already unlisted.
revoke_other() {
  if target_listed && "${RAUC_BIN}" status mark-bad other >/dev/null && target_excluded; then return 0; fi
  if gate_selector "${BOOTED_NAME}" &&
    "${BOOT_STATE_BIN}" set-state "${TARGET_NAME}" bad >/dev/null && target_excluded; then return 0; fi
  log "eligibility_revocation_failed slot=${TARGET_NAME}${REFUSE_REASON:+ ${REFUSE_REASON}}"
  return 1
}

# quarantine <reason> — revoke OTHER, invalidate its overlay, run the journal
# settlement, drop the marker. Each step starts only after the previous one is
# durable, so a cut leaves the record unsettled and the next pass repeats it all.
quarantine() {
  kernel_snapshot_matches "${STATE}" "${KERNEL_RECORD}" || { REFUSE_REASON=state_settlement_failed; return 1; }
  revoke_other || { REFUSE_REASON=eligibility_revocation_failed; return 1; }
  write_invalid_overlay || { REFUSE_REASON=overlay_invalidation_failed; return 1; }
  kernel_transition failed "$1" || { REFUSE_REASON=state_settlement_failed; return 1; }
  settle_intent || { REFUSE_REASON=intent_settlement_failed; return 1; }
}

# The commit is durable state, not what this run believes: `staged` for this
# attempt beside its matching pending overlay. A run that dies after it (or after a
# rename whose directory sync failed) must never undo it.
# Probe in a subshell so a foreign record cannot become our abort snapshot.
attempt_committed() (
  kernel_load_state "${UPDATE_STATE_DIR}" && [[ "${KERNEL_STATE}" == staged && "${KERNEL_ATTEMPT}" == "${ATTEMPT}" ]] &&
    kernel_overlay_matches "${OVERLAY}" pending
)

stage_exit() {
  local rc=$?
  trap - EXIT TERM INT
  if [[ -n "${WORKER_PID}" ]]; then
    kill -TERM -- "-${WORKER_PID}" 2>/dev/null || true
    wait "${WORKER_PID}" 2>/dev/null || true
  fi
  stage_cleanup_mounts || rc=75
  if [[ "${TRANSACTION}" -eq 1 && "${COMMITTED}" -eq 0 ]]; then
    # Revocation failure leaves `staging` unsettled: the next pass repeats it first.
    attempt_committed || quarantine "${REFUSE_REASON:-kernel_staging_failed}" || log "${REFUSE_REASON}"
    rc=75
  fi
  exit "${rc}"
}

die() {
  log "$*"
  REFUSE_REASON="$*"
  kernel_reason_json "${REFUSE_REASON}" >/dev/null || REFUSE_REASON=kernel_staging_failed
  exit 75
}

# A bounded worker group makes TERM reach dpkg/mount/fsck children as well.
stage_worker() {
  local rc
  set -m
  timeout --kill-after=10 "${COMMAND_TIMEOUT}" "$@" &
  WORKER_PID=$!
  set +m
  wait "${WORKER_PID}"
  rc=$?
  WORKER_PID=""
  return "${rc}"
}

prove_update_lock() {
  local fd major minor ino identity found=0
  [[ -f "${LOCK_UPDATE}" ]] || return 1
  read -r major minor ino < <(stat -Lc '%Hd %Ld %i' "${LOCK_UPDATE}") || return 1
  printf -v identity '%02x:%02x:%s' "${major}" "${minor}" "${ino}"
  for fd in /proc/$$/fd/*; do
    [[ "$(readlink -f "${fd}")" == "$(readlink -f "${LOCK_UPDATE}")" ]] || continue
    [[ "$(stat -Lc '%d:%i' "${fd}")" == "$(stat -Lc '%d:%i' "${LOCK_UPDATE}")" ]] || continue
    found=1
    break
  done
  [[ "${found}" -eq 1 ]] || return 1
  awk -v pid="${PPID}" -v inode="${identity}" '
    $2=="FLOCK" && $3=="ADVISORY" && $4=="WRITE" && $5==pid && $6==inode && $7=="0" && $8=="EOF" {owned=1}
    END {exit !owned}
  ' /proc/locks
}

validate_deb() {
  local deb="$1" control
  [[ -f "${deb}" && ! -L "${deb}" ]] || return 1
  [[ "$("${SHA256SUM_BIN}" "${deb}" | awk '{print $1}')" == "${DEB_SHA}" ]] || return 1
  control="$(dpkg-deb -f "${deb}" Package Version Architecture)" || return 1
  [[ "${control}" == "$(printf 'Package: %s\nVersion: %s\nArchitecture: arm64' "${PACKAGE}" "${VERSION}")" ]]
}

resolve_stage_slots() {
  local json name obj primary count=0
  json="$(rauc_status_json)"
  primary="$(json_field "${json}" boot_primary)"
  resolve_other_rootfs_slot || die "${REFUSE_REASON}"
  while IFS= read -r name; do
    obj="$(json_slot_object "${json}" "${name}")"
    [[ "$(json_field "${obj}" class)" == rootfs ]] || continue
    count=$((count+1))
    if [[ "$(json_field "${obj}" state)" == booted ]]; then
      BOOTED_SLOT="${name}"
      BOOTED_NAME="$(json_field "${obj}" bootname)"
      BOOTED_SLOT_OBJECT="${obj}"
    fi
  done < <(json_slot_names "${json}")
  TARGET_NAME="$(json_field "${OTHER_SLOT_OBJECT}" bootname)"
  kernel_slot_valid "${BOOTED_NAME}" && kernel_slot_valid "${TARGET_NAME}" &&
    [[ "${count}" -eq 2 && "${TARGET_NAME}" != "${BOOTED_NAME}" && "${BOOTED_SLOT}" == "${primary}" ]] || die boot_primary_mismatch
  [[ "$(json_field "${OTHER_SLOT_OBJECT}" state)" == inactive ]] || die target_not_inactive
  # Resolve through RAUC's configured PARTLABEL, not a guessed block partition.
  [[ "${OTHER_SLOT_DEVICE}" == "${CERALIVE_PARTLABEL_DIR:-/dev/disk/by-partlabel}/${OTHER_SLOT_DEVICE##*/}" &&
     "${OTHER_SLOT_DEVICE##*/}" =~ ^[a-zA-Z0-9_-]+$ ]] || die target_partlabel_invalid
  [[ "$(readlink -f "${OTHER_SLOT_DEVICE}")" != "$(readlink -f "$(json_field "$(booted_rootfs_slot_object)" device)")" ]] \
    || die target_is_booted
  OVERLAY="${UPDATE_STATE_DIR}/slot-overlay-${TARGET_NAME}.json"
}

# A journal that cannot be read, or whose target is now booted (it names OTHER only
# as its read-only source), is no authority to settle anything. Revoke OTHER unless
# its own records prove it untouched; keep every record as evidence. $2: journal|source.
refuse_untrusted() {
  local untouched=0
  case "$1/$2" in
    confirmed/*|absent/source) untouched=1 ;;
  esac
  if [[ "$2" == journal ]] && ! { read_intent && [[ "${INTENT_STATE}" != possible ]]; }; then untouched=0; fi
  (( untouched )) || revoke_other || true
  log interrupted_state_invalid
  die kernel_identity_mismatch
}

# No journal: only the marker and OTHER's overlay are left. No marker or a pristine
# one beside an absent/confirmed overlay is no evidence of a write; anything else is,
# and settling it needs OTHER proven unlisted.
recover_without_journal() {
  local intent_dirty=1 acted=0
  read_intent && [[ "${INTENT_STATE}" != possible ]] && intent_dirty=0
  if (( ! intent_dirty )) && [[ "$1" == absent || "$1" == confirmed ]]; then
    settle_intent || die intent_settlement_failed
    RECOVERY=settled
    return
  fi
  [[ -e "${INTENT}" || -L "${INTENT}" ]] && acted=1
  if target_listed; then
    acted=1
    # With no journal, recovery can precede admission. Preserve selection
    # before exclusion, without writing on the inconsistent-journal path.
    (other_slot_clear save) || log 'no OS selection saved before exclusion'
  fi
  clear_stale_mounts
  revoke_other || die eligibility_revocation_failed
  # A pending kernel with no journal can no longer spend its permission.
  if [[ "$1" == pending ]]; then rm -f -- "${ARMED}" || die intent_settlement_failed; fi
  # CeraUI requires a UUID attempt on an invalid overlay; never invent one.
  ATTEMPT="${INTENT_ATTEMPT}"
  [[ -n "${ATTEMPT}" ]] || ATTEMPT="${KERNEL_OVERLAY_ATTEMPT:-}"
  if kernel_uuid_valid "${ATTEMPT}" && [[ "$1" != invalid ]]; then
    write_invalid_overlay || die overlay_invalidation_failed
    acted=1
  fi
  settle_intent || die intent_settlement_failed
  if (( acted )); then RECOVERY=quarantined; else RECOVERY=settled; fi
}

# Settle what an earlier attempt left, under the same flock, before anything else:
# keep a committed attempt for activation, quarantine an uncommitted one, preserve an
# untouched rollback slot while offline, or refuse with the evidence in place.
recover_staging() {
  local overlay=absent untouched=0 own="${UPDATE_STATE_DIR}/slot-overlay-${BOOTED_NAME}.json"
  # On trial, OTHER is the only proven root. Nothing here may revoke it.
  if [[ -e "${own}" || -L "${own}" ]] && ! kernel_overlay_valid "${own}" confirmed; then
    kernel_load_state "${UPDATE_STATE_DIR}" || KERNEL_STATE="" KERNEL_TARGET="" KERNEL_ATTEMPT=""
    kernel_admit_booted "${BOOTED_NAME}" "$(current_boot_id)" && die kernel_activation_pending
    die kernel_identity_mismatch
  fi
  if [[ -e "${OVERLAY}" || -L "${OVERLAY}" ]]; then
    if kernel_load_overlay "${OVERLAY}"; then
      overlay="${KERNEL_OVERLAY_STATUS}"
    else
      [[ $? != 2 ]] || refuse_untrusted dirty journal
      overlay=dirty
      KERNEL_OVERLAY_ATTEMPT=""
    fi
  fi
  read_intent || [[ $? != 2 ]] || refuse_untrusted dirty journal
  if ! kernel_load_state "${UPDATE_STATE_DIR}"; then
    # An interrupted writer with inconsistent entry times needs its original
    # anchors preserved. A partial decode can veto recovery, never authorize it.
    [[ "$KERNEL_STATE" != staging ]] || refuse_untrusted "$overlay" journal
    [[ "$overlay" == absent || "$overlay" == confirmed || "$overlay" == invalid ]] &&
      gate_healthy_state && [[ "$HEALTHY_SLOT" == "$BOOTED_NAME" ]] &&
      ( KERNEL_TARGET=""; kernel_booted_identity "$BOOTED_NAME" "" ) &&
      kernel_retire_inconsistent "$UPDATE_STATE_DIR" "$BOOTED_NAME" || refuse_untrusted "$overlay" journal
  fi
  if [[ -z "${KERNEL_STATE}" ]]; then
    recover_without_journal "${overlay}"
    return
  fi
  case "${KERNEL_STATE}" in
    failed|succeeded|rolled_back)
      # A finished journal never vouches for a slot whose own record says unproven.
      [[ "${overlay}" == absent || "${overlay}" == confirmed ]] || target_excluded || revoke_other || die eligibility_revocation_failed
      # A finished kernel no longer needs its empty marker. Keep named OS markers.
      if [[ -f "$ARMED" && ! -L "$ARMED" && ! -s "$ARMED" ]]; then
        rm -f -- "$ARMED" || die intent_settlement_failed
      fi
      settle_intent || die intent_settlement_failed; RECOVERY=settled; return ;;
    activating|activated)
      if gate_selector "${BOOTED_NAME}" && kernel_replaced_trial "${BOOTED_NAME}" "${SELECTOR_ORDER}"; then
        kernel_transition failed kernel_interrupted || die state_settlement_failed
        RECOVERY=settled
      else
        RECOVERY=activation
      fi
      return ;;
  esac
  # Do not let a new request replace the old interrupted attempt's identity.
  [[ "${KERNEL_TARGET}" == "${TARGET_NAME}" && "${KERNEL_BOOTED}" == "${BOOTED_NAME}" ]] \
    || refuse_untrusted "${overlay}" source
  ATTEMPT="${KERNEL_ATTEMPT}" PACKAGE="${KERNEL_PACKAGE}" VERSION="${KERNEL_VERSION}" DEB_SHA="${KERNEL_SHA}"
  if [[ "${KERNEL_STATE}" != staging ]]; then
    if kernel_overlay_matches "${OVERLAY}" pending; then
      settle_intent || die intent_settlement_failed
      RECOVERY=committed
      return
    fi
    clear_stale_mounts
    quarantine kernel_staging_failed || die "${REFUSE_REASON}"
    RECOVERY=quarantined
    return
  fi
  # Every writer, the marker-free base one included, revokes OTHER and invalidates its
  # overlay before its first target write; `possible` precedes that write.
  if read_intent "${ATTEMPT}"; then
    case "${INTENT_STATE}" in
      pristine) [[ "${overlay}" == pending ]] || untouched=1 ;;
      "") [[ "${overlay}" == absent || "${overlay}" == confirmed ]] && untouched=1 ;;
    esac
  fi
  if (( untouched )) && [[ "${overlay}" == absent || "${overlay}" == confirmed ]] && target_listed; then
    gate_network || die "${REFUSE_REASON}"
  fi
  clear_stale_mounts
  quarantine kernel_interrupted || die "${REFUSE_REASON}"
  RECOVERY=quarantined
}

clear_stale_mounts() {
  local path
  for path in /run /dev/pts /dev /sys /proc; do
    stage_worker "${UMOUNT_BIN}" "${TARGET_MNT}${path}" 2>/dev/null || true
  done
  stage_worker "${UMOUNT_BIN}" "${SOURCE_MNT}" 2>/dev/null || true
  stage_worker "${UMOUNT_BIN}" "${TARGET_MNT}" 2>/dev/null || true
}

assert_unmounted() {
  local mounts rc
  mounts="$("${FINDMNT_BIN}" -rn -o TARGET)" || die mount_table_unavailable
  while IFS= read -r path; do
    [[ "${path}" != "${TARGET_MNT}" && "${path}" != "${TARGET_MNT}/"* &&
       "${path}" != "${SOURCE_MNT}" && "${path}" != "${SOURCE_MNT}/"* ]] || die target_still_mounted
  done <<<"${mounts}"
  "${FINDMNT_BIN}" -rn -S "${OTHER_SLOT_DEVICE}" >/dev/null
  rc=$?
  [[ "${rc}" -eq 1 ]] || die target_device_mounted
}

mount_child() {
  local path="$1"; shift
  stage_worker "${MOUNT_BIN}" "$@" "${TARGET_MNT}${path}" || die child_mount_failed
  CHILD_MOUNTS+=("${TARGET_MNT}${path}")
}

stage_main() {
  [[ "$(id -u)" -eq 0 ]] || die root_required
  prove_update_lock || die update_lock_not_owned
  [[ "${COMMAND_TIMEOUT}" =~ ^[1-9][0-9]{0,3}$ ]] || die invalid_timeout
  exec 8>"${LOCK_DPKG_FRONTEND}" || die dpkg_lock_unavailable
  flock -n -x 8 || die dpkg_lock_busy
  kernel_lock_activation 0 || die activation_lock_busy
  resolve_stage_slots
  recover_staging
  if [[ "${1:-}" == --recover ]]; then
    [[ "${RECOVERY}" != activation ]] || die kernel_activation_pending
    return 0
  fi
  [[ "${RECOVERY}" != quarantined ]] || die kernel_interrupted
  while (($#)); do
    [[ $# -ge 2 ]] || die invalid_arguments
    case "$1" in
      --attempt) ATTEMPT="$2" ;; --deb) DEB="$2" ;; --package) PACKAGE="$2" ;;
      --version) VERSION="$2" ;; --sha256) DEB_SHA="$2" ;; *) die invalid_arguments ;;
    esac
    shift 2
  done
  kernel_uuid_valid "${ATTEMPT}" || die invalid_arguments
  kernel_digest_valid "${DEB_SHA}" || die invalid_arguments
  kernel_identity_valid "${PACKAGE}" "${VERSION}" "${DEB_SHA}" || die invalid_version
  RELEASE="${PACKAGE#linux-image-}"
  local board_regex dtb size count listing available total free block_size required
  board_regex="$(kernel_json_field "${BOARD_BOOT}" kernel_package_regex)"
  dtb="$(kernel_json_field "${BOARD_BOOT}" dtb_name)"
  [[ "${board_regex}" == ^*\$ && "${PACKAGE}" =~ ${board_regex} &&
     "${dtb}" =~ ^[a-zA-Z0-9_-]+[.]dtb$ ]] || die board_identity_invalid
  validate_deb "${DEB}" || die kernel_origin_mismatch
  size="$(dpkg-deb -f "${DEB}" Installed-Size)" || die invalid_deb
  [[ "${size}" =~ ^[1-9][0-9]{0,8}$ ]] || die invalid_installed_size
  listing="$(dpkg-deb --fsys-tarfile "${DEB}" | tar -tf -)" || die invalid_deb
  count="$(printf '%s\n' "${listing}" | wc -l)"
  [[ -r "${CAPABILITIES}" ]] && grep -q '"kernel-apt-stage"' "${CAPABILITIES}" || die capability_missing
  [[ ! -e "${ARMED}" || -s "${ARMED}" ]] || die activation_armed
  [[ "${RECOVERY}" != committed && "${RECOVERY}" != activation ]] || die kernel_staged_pending
  gate_partlabel_guard || die "${REFUSE_REASON}"
  gate_dpkg_audit || die "${REFUSE_REASON}"
  gate_rauc_idle || die "${REFUSE_REASON}"
  gate_other_slot_pending || die "${REFUSE_REASON}"
  gate_hawkbit_idle || die "${REFUSE_REASON}"
  gate_healthy_state || die "${REFUSE_REASON}"
  [[ "${HEALTHY_SLOT}" == "${BOOTED_NAME}" || "${HEALTHY_SLOT}" == "${BOOTED_SLOT}" ]] || die healthy_slot_mismatch
  capture_base_identity || { log booted_rauc_byte_identity_unavailable; die kernel_identity_mismatch; }
  gate_network || die "${REFUSE_REASON}"
  gate_selector "${BOOTED_NAME}" || die "${REFUSE_REASON}"
  require_slot_mirror || die "slot mirror unavailable"

  mkdir -p "${UPDATE_STATE_DIR}" || die state_directory_failed
  write_intent pristine || die intent_persistence_failed
  begin_staging || die staging_state_failed
  TRANSACTION=1
  "${RAUC_BIN}" status mark-bad other >/dev/null || die mark_bad_failed
  target_excluded || die eligibility_revocation_failed
  rm -f -- "${SYNC_RECEIPT_FILE}" || die receipt_retirement_failed
  delete_adaptive_index "${OTHER_SLOT_NAME}" || die index_retirement_failed
  if [[ -d "${RAUC_DATA_DIR}/slot.${OTHER_SLOT_NAME}" ]]; then
    "${SYNC_BIN}" "${RAUC_DATA_DIR}/slot.${OTHER_SLOT_NAME}" || die index_retirement_sync_failed
  fi
  write_invalid_overlay || die overlay_invalidation_failed
  "${SYNC_BIN}" "${UPDATE_STATE_DIR}" || die retirement_sync_failed

  # Clear every owned mount from a killed attempt before repairing the target.
  clear_stale_mounts
  assert_unmounted
  # A repair can change bytes before the read-write mount or any file copy.
  write_intent possible || die intent_persistence_failed
  stage_worker "${E2FSCK_BIN}" -fy "${OTHER_SLOT_DEVICE}"
  local repair_rc=$?
  [[ "${repair_rc}" -le 1 ]] || die target_repair_failed
  mkdir -p "${SOURCE_MNT}" "${TARGET_MNT}" || die mount_directory_failed
  stage_worker "${MOUNT_BIN}" -t ext4 -o rw "${OTHER_SLOT_DEVICE}" "${TARGET_MNT}" || die target_mount_failed
  TARGET_MOUNTED=1
  stage_worker "${MOUNT_BIN}" --bind "${BIND_SOURCE_ROOT}" "${SOURCE_MNT}" || die source_mount_failed
  SOURCE_MOUNTED=1
  slot_mirror_copy_verify -aHAXS --checksum --numeric-ids --delete \
    --include=/dev/ --include=/dev/null --include=/dev/zero --include=/dev/console \
    --include=/dev/tty --include=/dev/random --include=/dev/urandom "--exclude-from=${EXCLUDE_FILE}" \
    || die "slot mirror failed (rc=$?)"
  read -r available block_size total free < <(stat -f -c '%a %S %c %d' "${TARGET_MNT}")
  for required in "${available}" "${block_size}" "${total}" "${free}"; do
    [[ "${required}" =~ ^[0-9]{1,15}$ ]] || die capacity_unknown
  done
  required=$(( (total+9)/10 )); (( required >= 20000 )) || required=20000
  (( available*block_size >= size*1024*2+536870912 )) || die insufficient_bavail
  (( free >= required+count )) || die insufficient_inodes
  local cache=/var/cache/ceralive-kernel-stage/candidate.deb
  mkdir -p "${TARGET_MNT}${cache%/*}" || die cache_directory_failed
  cp -- "${DEB}" "${TARGET_MNT}${cache}" || die package_copy_failed
  validate_deb "${TARGET_MNT}${cache}" || die kernel_origin_mismatch
  mount_child /proc --bind /proc
  mount_child /sys --bind /sys
  mount_child /dev --bind /dev
  mount_child /dev/pts --bind /dev/pts
  mount_child /run -t tmpfs -o mode=0755,nosuid,nodev tmpfs
  stage_worker "${CHROOT_BIN}" "${TARGET_MNT}" /bin/bash -s -- "${PACKAGE}" "${VERSION}" "${cache}" <<'CHROOT' || die dpkg_install_failed
set -euo pipefail
package="$1" version="$2" cache="$3"
export DEBIAN_FRONTEND=noninteractive SYSTEMD_OFFLINE=1
dpkg -i "${cache}"
installed="$(dpkg-query -W -f='${Package} ${db:Status-Status}\n')"
while read -r old status; do
  [[ "${old}" =~ ^linux-image-[0-9]+[.][0-9]+[.][0-9]+-ceralive-rk3588$ ]] || continue
  [[ "${old}" != "${package}" && "${status}" == installed ]] || continue
  apt-mark unhold "${old}"
  dpkg --purge "${old}"
done <<<"${installed}"
pref=/etc/apt/preferences.d/ceralive-kernel-freeze
[[ -f "${pref}" && ! -L "${pref}" ]]
awk 'BEGIN {RS=""; ORS="\n\n"} !/Package: linux-image-[0-9]+[.][0-9]+[.][0-9]+-ceralive-rk3588([ \n]|$)/ {print}' "${pref}" >"${pref}.new"
printf 'Package: %s\nPin: version %s\nPin-Priority: 1001\n' "${package}" "${version}" >>"${pref}.new"
chmod 0644 "${pref}.new"
mv -f "${pref}.new" "${pref}"
apt-mark hold "${package}"
holds="$(apt-mark showhold)"
grep -qxF "${package}" <<<"${holds}"
[[ "$(dpkg-query -W -f='${Version}' "${package}")" == "${version}" ]]
/usr/libexec/ceralive/ceralive-reprune
audit="$(dpkg --audit)"
[[ -z "${audit}" ]]
rm -f -- "${cache}"
CHROOT
  # The root-directory verifier indexes the tree: never let it walk live /proc.
  stage_cleanup_children || die unmount_failed
  stage_worker "${BOOT_STAGING}" "${TARGET_MNT}" --kernel-release "${RELEASE}" || die boot_staging_failed
  stage_worker "${BOOT_VERIFY}" --root-dir "${TARGET_MNT}" --dtb-name "${dtb}" || die boot_verification_failed
  stage_worker "${BOOT_STAGING}" firmware-check "${TARGET_MNT}" --kernel-release "${RELEASE}" \
    --firmware-root "${TARGET_MNT}/lib/firmware" || die firmware_missing
  stage_cleanup_mounts || die unmount_failed
  assert_unmounted
  slot_reserve_assert_ext4 "${OTHER_SLOT_DEVICE}" "${OTHER_SLOT_NAME}" || die slot_reserve_failed
  stage_worker "${E2FSCK_BIN}" -fn "${OTHER_SLOT_DEVICE}" || die final_fsck_failed

  # `staged` is the commit point. It permits arming, never booting: only mark-active
  # lists a trial, so OTHER stays unlisted here.
  kernel_snapshot_matches "${STATE}" "${KERNEL_RECORD}" || die state_settlement_failed
  local pending
  printf -v pending '{"base_bundle_identity":%s,"kernel":{"package":"%s","version":"%s","deb_sha256":"%s"},"attempt":"%s","status":"pending","reason":null}' \
    "${BASE_IDENTITY}" "${PACKAGE}" "${VERSION}" "${DEB_SHA}" "${ATTEMPT}"
  kernel_atomic_write "${OVERLAY}" "${pending}" || die pending_overlay_failed
  kernel_transition staged || die staged_state_failed
  COMMITTED=1
  kernel_grant_matches "${OVERLAY}" "${pending}"$'\n' && target_excluded || die kernel_identity_mismatch
  settle_intent || die intent_settlement_failed
  target_excluded || die eligibility_revocation_failed
}

trap stage_exit EXIT
trap 'die kernel_interrupted' TERM INT
stage_main "$@"
