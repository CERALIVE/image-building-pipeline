#!/usr/bin/env bash
set -uo pipefail

STATE_DIR="${CERALIVE_ACTIVATION_STATE_DIR:-${CERALIVE_UPDATE_STATE_DIR:-/data/ceralive/update-state}}"
ARMED="${STATE_DIR}/activation-armed"
STREAMING="${CERALIVE_STREAMING_MARKER:-/run/ceralive/streaming}"

log() { printf 'ceralive-rauc-activate: %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

remove_marker() {
  rm -f -- "$ARMED" || return 1
  # The marker file was flushed on arm. Persist its removal, including on retry.
  [[ ! -d "$STATE_DIR" ]] || "${SYNC_BIN:-sync}" "$STATE_DIR"
}

state_lib="$(dirname "${BASH_SOURCE[0]}")/ceralive-kernel-state-lib.sh"
[[ -f "${state_lib}" ]] || state_lib=/usr/lib/ceralive/ceralive-kernel-state-lib.sh
# shellcheck source=mkosi/runtime/ceralive-kernel-state-lib.sh
source "${CERALIVE_KERNEL_STATE_LIB:-${state_lib}}"

[[ $# -le 1 ]] || die 'usage: ceralive-rauc-activate [--arm|--disarm|--now]'
action="${1:---stop}"
case "$action" in --arm|--disarm|--now|--stop) ;; *) die "invalid action: $action" ;; esac
[[ $(id -u) -eq 0 ]] || die 'root is required (use systemctl start ceralive-rauc-arm@<action>.service)'

kernel_lock_activation 10 || die 'cannot acquire activation lock'
kernel_load_state "${STATE_DIR}" || die 'invalid kernel state'

# An armed journal is the kernel's permission; the marker is an OS update's, and what
# CeraUI and the interrupted-switch check look at.
if [[ "$action" == --stop && ! -f "$ARMED" && "${KERNEL_STATE}" != armed ]]; then
  exit 0
fi
case "${KERNEL_STATE}" in
  staged|armed)
    if ! kernel_overlay_matches "${STATE_DIR}/slot-overlay-${KERNEL_TARGET}.json" pending; then
      # A stale request cannot revoke a slot that already finished its trial.
      if kernel_overlay_valid "${STATE_DIR}/slot-overlay-${KERNEL_TARGET}.json" confirmed; then
        die 'kernel overlay already confirmed'
      fi
      kernel_exclude_refused_target || die 'cannot unlist target with invalid kernel overlay'
      [[ "${KERNEL_STATE}" == staged ]] || kernel_transition failed kernel_identity_mismatch ||
        die 'cannot settle damaged armed kernel overlay'
      die 'kernel overlay does not match staged attempt'
    fi
    kernel_reconcile_arm || die 'cannot settle older arm'
    [[ "${KERNEL_STATE}" != failed ]] || die 'kernel was set aside'
    [[ "$action" != --stop || "${KERNEL_STATE}" == armed ]] || exit 0 ;;
esac

if [[ "$action" == --disarm ]]; then
  if [[ "${KERNEL_STATE}" == armed || "${KERNEL_STATE}" == staged ]]; then
    kernel_pending_reason '"disarmed"' || die 'cannot persist disarm'
    if [[ "${KERNEL_STATE}" == armed ]]; then
      kernel_transition staged || die 'cannot disarm kernel state'
    fi
  fi
  remove_marker || die 'cannot persist disarm'
  log 'activation disarmed'
  exit 0
fi
if [[ -e "$STREAMING" ]]; then
  if [[ "$action" == --stop ]]; then
    log 'streaming still present: deferring activation'
    exit 0
  fi
  [[ "$action" == --arm ]] || die 'streaming still present: activation refused'
fi

# The pinned RAUC 1.15.2 reports per-slot install/activation timestamps in the detailed
# shell status. Never source that output: slot metadata may contain bundle text.
status="$(rauc status --detailed --output-format=shell)" || die 'RAUC status unavailable'
declare -A bootnames=() states=() installed=() activated=() counts=()
primary='' booted='' slot_names='' slot_indexes=''
while IFS= read -r line; do
  key="${line%%=*}"
  value="${line#*=}"
  case "$key" in
    RAUC_BOOT_PRIMARY|RAUC_SYSTEM_BOOTED_BOOTNAME|RAUC_SYSTEM_SLOTS|RAUC_SLOTS|\
    RAUC_SLOT_BOOTNAME_*|RAUC_SLOT_STATE_*|\
    RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_*|RAUC_SLOT_STATUS_INSTALLED_COUNT_*|RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_*) ;;
    *) continue ;;
  esac
  [[ "$value" == "'"*"'" && ${#value} -ge 2 ]] || die "invalid RAUC shell value for $key"
  value="${value:1:${#value}-2}"
  [[ "$value" != *"'"* ]] || die "unsupported RAUC shell quoting in $key"
  case "$key" in
    RAUC_BOOT_PRIMARY) primary="$value" ;;
    RAUC_SYSTEM_BOOTED_BOOTNAME) booted="$value" ;;
    RAUC_SYSTEM_SLOTS) slot_names="$value" ;;
    RAUC_SLOTS) slot_indexes="$value" ;;
    RAUC_SLOT_BOOTNAME_*) bootnames["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATE_*) states["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_*) installed["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATUS_INSTALLED_COUNT_*) counts["${key##*_}"]="$value" ;;
    RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_*) activated["${key##*_}"]="$value" ;;
  esac
done <<<"$status"

[[ -n "$primary" && -n "$booted" ]] || die 'RAUC booted/primary identity missing'
read -r -a names <<<"$slot_names"
read -r -a indexes <<<"$slot_indexes"
[[ ${#names[@]} -eq ${#indexes[@]} && ${#names[@]} -gt 0 ]] || die 'RAUC slot indexes/names mismatch'
booted_name='' other='' other_idx='' rootfs_count=0
for position in "${!names[@]}"; do
  idx="${indexes[$position]}"
  [[ "$idx" =~ ^[1-9][0-9]*$ ]] || die 'invalid RAUC slot index'
  [[ "${names[$position]}" == rootfs.* ]] || continue
  [[ -n "${bootnames[$idx]:-}" ]] || die 'RAUC rootfs bootname missing'
  rootfs_count=$((rootfs_count + 1))
  if [[ "${bootnames[$idx]}" == "$booted" ]]; then
    booted_name="${names[$position]}"
    booted_idx="$idx"
  else
    other="${names[$position]}"
    other_idx="$idx"
    [[ "${states[$idx]:-}" == inactive ]] || die 'other rootfs is not inactive'
  fi
done
[[ "$rootfs_count" == 2 && "$booted_name" == "$primary" && -n "$other_idx" ]] \
  || die 'RAUC primary/booted rootfs mismatch or not exactly two bootable slots'

kernel_pending=0
case "${KERNEL_STATE}" in
  staged|armed)
    [[ "${KERNEL_TARGET}" == "${bootnames[$other_idx]}" && "${KERNEL_BOOTED}" == "${booted}" ]] \
      || die 'kernel target differs from inactive slot'
    kernel_pending=1 ;;
  staging|activating|activated) die 'kernel transaction is not ready for activation' ;;
esac
other_overlay="${STATE_DIR}/slot-overlay-${bootnames[$other_idx]}.json"
if [[ "${kernel_pending}" == 0 ]]; then
selector="${BOOT_STATE_BIN:-ceralive-boot-state}"
if command -v "$selector" >/dev/null; then
  order="$("$selector" get-order)" || die 'cannot read OS selection'
  target="${bootnames[$other_idx]}"
  if [[ "${order%% *}" == "$target" ]] ||
    os_selection_seen "$STATE_DIR" "$target" "${installed[$other_idx]:-}" "${counts[$other_idx]:-}" check "${activated[$other_idx]:-}"; then
    remove_marker || die 'cannot retire OS activation'
    [[ "$action" != --arm ]] || die 'OS installation already selected'
    exit 0
  fi
  # A second OS switch can change the order without an intervening mirror.
  if [[ -n "${installed[$booted_idx]:-}" && -n "${counts[$booted_idx]:-}" ]]; then
    os_selection_seen "$STATE_DIR" "$booted" "${installed[$booted_idx]}" "${counts[$booted_idx]}" save "${activated[$booted_idx]:-}" ||
      die 'cannot persist running OS selection'
  fi
  if [[ -s "$ARMED" && "$(<"$ARMED")" == "\"$booted\"" && "${order%% *}" == "$booted" ]]; then
    remove_marker || die 'cannot retire running OS activation'
    [[ "$action" == --arm ]] || exit 0
  fi
fi
[[ ! -e "$other_overlay" && ! -L "$other_overlay" ]] || die 'other slot has no staged kernel identity'
stamp="${installed[$other_idx]:-}"
previous="${activated[$other_idx]:-}"
if [[ -z "$stamp" ]]; then
  [[ "$action" == --arm ]] && die 'no installed other rootfs to arm'
  log 'no installed other rootfs: activation deferred'
  exit 0
fi
kernel_utc_timestamp_valid "$stamp" || die 'invalid RAUC installed timestamp'
if [[ -n "$previous" ]]; then
  kernel_utc_timestamp_valid "$previous" || die 'invalid RAUC activated timestamp'
fi
# Without the RK3588 selector, a completed RAUC install clears activation.
if ! command -v "$selector" >/dev/null && [[ -n "$previous" ]]; then
  [[ "$action" == --arm ]] && die 'other rootfs already activated; no pending install'
  log 'other rootfs has no unactivated install'
  exit 0
fi
fi

if [[ "$action" == --arm ]]; then
  install -d -m 0750 "$STATE_DIR" || die 'cannot create activation state directory'
  if [[ "${KERNEL_STATE}" == staged ]]; then
    if [[ "$(kernel_json_member "${KERNEL_OVERLAY_RECORD}" reason)" == '"disarmed"' ]]; then
      kernel_pending_reason null || die 'cannot rearm kernel'
    fi
    kernel_transition armed || die 'cannot persist armed kernel state'
  fi
  umask 077
  if (( kernel_pending )); then
    : >"$ARMED" || die 'cannot arm activation'
  else
    kernel_slot_valid "${bootnames[$other_idx]}" &&
      kernel_atomic_write "$ARMED" "\"${bootnames[$other_idx]}\"" || die 'cannot arm OS activation'
  fi
  log "armed pending $other"
  exit 0
fi
[[ -f "$ARMED" || "${KERNEL_STATE}" == armed ]] || die 'activation is not armed'
if (( ! kernel_pending )) && [[ -s "$ARMED" ]]; then
  [[ "$(<"$ARMED")" == "\"${bootnames[$other_idx]}\"" ]] || die 'OS activation names another slot'
fi
[[ ! -e "$STREAMING" ]] || die 'streaming began during activation check'
selector="${BOOT_STATE_BIN:-ceralive-boot-state}"
if command -v "$selector" >/dev/null; then
  [[ "$("$selector" get-left "$booted")" =~ ^[1-3]$ ]] || die 'running slot has no attempts left to fall back on'
fi
if [[ "${kernel_pending}" == 1 ]]; then
  [[ "${KERNEL_STATE}" == armed ]] || die 'expected armed kernel state'
  boot_id="$(<"${CERALIVE_HEALTHCHECK_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}")" \
    || die 'cannot read activation boot identity'
  kernel_uuid_valid "${boot_id}" || die 'invalid activation boot identity'
  # An unlisted target beside the marker later proves that the switch never happened.
  { [[ -f "$ARMED" ]] || : >"$ARMED"; } && "${SYNC_BIN:-sync}" "$STATE_DIR" &&
    kernel_exclude_refused_target || die 'cannot prove the target unlisted'
  kernel_transition activating "" "${boot_id}" || die 'cannot persist activating kernel state'
fi
kernel_grant_matches "${other_overlay}" "${KERNEL_OVERLAY_RECORD:-}" || die 'kernel overlay or journal changed before activation'
rauc status mark-active other || die 'RAUC mark-active other failed'
remove_marker || die 'marked active but failed to disarm; inspect RAUC state'
if [[ "${kernel_pending}" == 1 ]]; then
  kernel_transition activated || die 'cannot persist activated kernel state'
fi
log "activated staged $other ($action); no reboot requested"
