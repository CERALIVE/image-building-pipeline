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
os_read_status "$status" || die 'invalid RAUC shell status'
[[ "$booted_name" == "$primary" ]] \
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
  mode=native
  if command -v "${BOOT_STATE_BIN:-ceralive-boot-state}" >/dev/null; then mode=check; fi
  os_slot_decision "$STATE_DIR" "$other_idx" "$mode" || die 'invalid OS installation identity'
  if [[ "$OS_DECISION" != waiting ]]; then
    if [[ $mode != native && $OS_DECISION != factory ]]; then
      remove_marker || die 'cannot retire OS activation'
    fi
    [[ "$action" != --arm ]] || die 'no waiting OS installation'
    exit 0
  fi
  if [[ $mode != native ]]; then
    os_slot_decision "$STATE_DIR" "$booted_idx" save || die 'cannot persist running OS selection'
    if [[ -s "$ARMED" && "$(<"$ARMED")" == "\"$booted\"" ]]; then
      remove_marker || die 'cannot retire running OS activation'
      [[ "$action" == --arm ]] || exit 0
    fi
  fi
  [[ ! -e "$other_overlay" && ! -L "$other_overlay" ]] || die 'other slot has no staged kernel identity'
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
