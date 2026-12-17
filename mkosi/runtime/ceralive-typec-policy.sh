#!/bin/bash
#
# ceralive-typec-policy — request host data role on settled sink/device attaches.
#
# Rock 5B+ exception (CeraUI#414): its kernel must start sink-first so a front
# charger cannot cut the board's only supply during probe. Only a confirmed back
# input (SARADC channel 6, two readings) permits source preference and a bounded
# source->dual cycle to make an attached camera charge. Absent/unknown back power
# permits only the normal host request. Other boards retain their DR_SWAP policy.
# PR_SWAP is never requested: the proven correction is a port_type cycle, always
# restoring dual, rather than writing power_role. A tmpfs marker suppresses the
# cycle's partner-add recursion; a failed-attach marker prevents charger loops.
#
# udev starts the systemd oneshot on partner and port add events. The boot enable
# is a second coldplug path, so every run inspects CURRENT sysfs state and is safe
# when the partner was already attached before userspace started.
#
# Test seams (production uses every default):
#   CERALIVE_TYPEC_CLASS_DIR   Type-C class dir (default /sys/class/typec)
#   CERALIVE_TYPEC_PORT        connector name (default port0)
#   CERALIVE_TYPEC_WAIT        settle deadline seconds (default 10)
#   CERALIVE_TYPEC_POLL        settle poll interval seconds (default 0.25)
#   CERALIVE_TYPEC_DATA_ROLE_WRITE write target (default current data_role;
#                                  test-only rejected/readback seam)
#   CERALIVE_TYPEC_DT_ROOT     device tree (default /proc/device-tree)
#   CERALIVE_TYPEC_IIO_DIR     IIO devices (default /sys/bus/iio/devices)
#   CERALIVE_TYPEC_PLATFORM_DIR platform devices (default /sys/devices/platform)
#   CERALIVE_TYPEC_RUN_DIR     volatile state (default /run/ceralive-typec)
#   CERALIVE_TYPEC_ADC_RETRY   unknown ADC retry seconds (default 15)
#   CERALIVE_TYPEC_MODE        recheck skips ADC retry and starts no new DR_SWAP
#   CERALIVE_TYPEC_SETTLED_POWER_ROLE post-cycle readback (default power_role)
#   CERALIVE_TYPEC_PROC               procfs (default /proc)
#   CERALIVE_TYPEC_NOPARTNER_MAX      no-partner burst size (default 3)
#   CERALIVE_TYPEC_NOPARTNER_SPACING  seconds between those cycles (default 30)

set -uo pipefail

CLASS_DIR="${CERALIVE_TYPEC_CLASS_DIR:-/sys/class/typec}"
PORT="${CERALIVE_TYPEC_PORT:-port0}"
WAIT_SECONDS="${CERALIVE_TYPEC_WAIT:-10}"
POLL_INTERVAL="${CERALIVE_TYPEC_POLL:-0.25}"

# Journal priority from the message's own tag: ERROR -> err, WARNING -> warning,
# everything else -> notice. The ten-second recheck unit caps its journal at
# notice (LogLevelMax) so systemd's per-tick start/finish lines are dropped; the
# lines this script prints are state changes and must stay above that cap.
log() {
  local prio=5
  case "$*" in ERROR:*) prio=3 ;; WARNING:*) prio=4 ;; esac
  if [[ "${rock:-0}" == 1 && -n "${now:-}" ]]; then
    case "$*" in
      ERROR:*|WARNING:*|DR_SWAP*requesting*)
        # One fixed slot per diagnostic and swap attempt, not per peer.
        local slot="$RUN_DIR/log-${BASH_LINENO[0]}-${attempt:-0}" last
        if [[ -r "$slot" ]] && read -r last <"$slot" &&
           [[ "$last" =~ ^[0-9]+$ ]] && (( now - last < 300 )); then
          return 0
        fi
        echo "$now" 2>/dev/null >"$slot" ;;
    esac
  fi
  printf '<%s>ceralive-typec-policy: %s\n' "${prio}" "$*"
}
die() { printf '<3>ceralive-typec-policy: %s\n' "$*" >&2; exit 1; }

[[ "${WAIT_SECONDS}" =~ ^[0-9]+$ ]] || die "CERALIVE_TYPEC_WAIT must be an unsigned integer"
NOPARTNER_MAX="${CERALIVE_TYPEC_NOPARTNER_MAX:-3}"
NOPARTNER_SPACING="${CERALIVE_TYPEC_NOPARTNER_SPACING:-30}"
[[ "${NOPARTNER_MAX}" =~ ^[0-9]+$ && "${NOPARTNER_SPACING}" =~ ^[0-9]+$ ]] \
  || die "CERALIVE_TYPEC_NOPARTNER_MAX and _SPACING must be unsigned integers"

PORT_DIR="${CLASS_DIR}/${PORT}"
PARTNER_DIR="${PORT_DIR}-partner"
DATA_ROLE="${PORT_DIR}/data_role"
POWER_ROLE="${PORT_DIR}/power_role"
DATA_ROLE_WRITE="${CERALIVE_TYPEC_DATA_ROLE_WRITE:-${DATA_ROLE}}"
RUN_DIR="${CERALIVE_TYPEC_RUN_DIR:-/run/ceralive-typec}"
MODE="${CERALIVE_TYPEC_MODE:-normal}"
rock_settled_source=0
rock=0
partner=""
pending=0
expires=0

rock_clock() {
  local uptime
  read -r uptime _ 2>/dev/null <"${CERALIVE_TYPEC_PROC:-/proc}/uptime" ||
    read -r uptime _ </proc/uptime || return 1
  now="${uptime%%.*}"
  [[ "$now" =~ ^[0-9]+$ ]]
}

# Follow the class symlink to the registered partner, not the reusable port
# name. PD identity alone is often absent and need not distinguish two peers.
generation() {
  stat -Lc '%d:%i:%W' -- "$PARTNER_DIR" 2>/dev/null
}

record_failure() {
  local current identity=unknown
  current="$(generation)" || { rm -f "$RUN_DIR/failed"; return 0; }
  if [[ -r "$PARTNER_DIR/identity/id_header" ]]; then
    read -r identity <"$PARTNER_DIR/identity/id_header" || identity=unknown
  fi
  printf '%s\n' "$current" >"$RUN_DIR/failed-generation" &&
    printf '%s\n' "$identity" >"$RUN_DIR/failed" ||
    log "ERROR: cannot record failed Rock attachment"
}

# active_role <file> — the entry the kernel marked active. `[dual] source sink`
# -> dual. Falls back to the raw trimmed value for a kernel that ever drops the
# brackets, so the idempotency check degrades to "compare literally" rather than
# to "always rewrite".
active_role() {
  local raw token
  raw="$(cat -- "$1" 2>/dev/null)" || return 1
  token="$(printf '%s\n' "${raw}" | sed -n 's/.*\[\([a-z_]\{1,\}\)\].*/\1/p')"
  if [[ -n "${token}" ]]; then
    printf '%s\n' "${token}"
  else
    printf '%s\n' "${raw//[[:space:]]/}"
  fi
}

# Before partner registration, neither the Type-C class nor udev reports
# SNK_DEBOUNCED. Use the controller's own IRQ, not the draining TCPM log.
rock_irq_count() {
  awk '
    $NF == "fsc_interrupt_int_n" {
      for (i = 2; i <= NF && $i ~ /^[0-9]+$/; i++) sum += $i
      if (i > 2) printf "%.0f\n", sum
    }
  ' "${CERALIVE_TYPEC_PROC:-/proc}/interrupts" 2>/dev/null
}

# A reset or wrap starts a new counter, not a new attachment.
rock_irq_decreased() {
  (( $1 < $2 )) || return 1
  printf '%s\n' "$1" >"${RUN_DIR}/irq" || log "ERROR: cannot rebaseline Rock IRQ"
  return 0
}

# DWC3 enters host mode before enumeration. Type-C data_role can still
# report host after detach, so require the front switch's actual idle state.
rock_usb_idle() {
  local role usb_device
  if ! read -r role 2>/dev/null <"${CLASS_DIR}/../usb_role/fc000000.usb-role-switch/role"; then
    if [[ ! -e "$RUN_DIR/switch-missing" ]]; then
      log "INFO: Rock USB role switch unavailable, deferring connector work"
      touch "$RUN_DIR/switch-missing"
    fi
    return 1
  fi
  if [[ -e "$RUN_DIR/switch-missing" ]]; then
    rm -f "$RUN_DIR/switch-missing"
    log "INFO: Rock USB role switch available again"
  fi
  [[ "$role" == device ]] || return 1
  # Exclude root hub interfaces like 9-0:1.0 on both buses.
  for usb_device in "${CERALIVE_TYPEC_PLATFORM_DIR:-/sys/devices/platform}"/fc000000.usb/xhci-hcd.*/usb*/[0-9]*-[1-9]*; do
    [[ ! -d "$usb_device" ]] || return 1
  done
  return 0
}

# Both absent counts are allowed for initial probes and normal attaches.
# A partial sample, a new edge or a starting host defers the entire write.
rock_quiet() {
  local before="$1" after
  rock_usb_idle || return 1
  sleep 0.5
  if [[ "${2:-}" == powered ]]; then
    [[ "$(rock_power)" == present ]] || return 1
  fi
  after="$(rock_irq_count)"
  if [[ -n "$before" || -n "$after" ]]; then
    [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ ]] || return 1
    if [[ -e "$RUN_DIR/irq" ]]; then
      rock_irq_decreased "$after" "$before" && return 1
    fi
    (( after == before )) || return 1
  fi
  rock_usb_idle
}

# Only a normal add/boot activation creates work. Keep it through a busy
# controller, but never transfer a queued request to an unrelated attachment.
save_request() {
  printf '%s %s\n' "$partner" "$expires" >"$RUN_DIR/request" ||
    log "ERROR: cannot save deferred host request"
}

rock_request() {
  local saved
  if [[ -n "$partner" && "$MODE" != recheck ]]; then
    expires=$((now + 60))
    save_request
    pending=1
  elif [[ -r "$RUN_DIR/request" ]]; then
    if read -r saved expires <"$RUN_DIR/request" &&
       [[ -n "$partner" && "$partner" == "$saved" && "$expires" =~ ^[0-9]+$ ]] &&
       (( now <= expires )); then
      pending=1
    else
      rm -f "$RUN_DIR/request"
    fi
  fi
}

rock_power() {
  local adc first second
  for adc in "${CERALIVE_TYPEC_IIO_DIR:-/sys/bus/iio/devices}"/iio:device*; do
    [[ -r "${adc}/name" && "$(cat "${adc}/name")" == fec10000.adc ]] || continue
    first="$(cat "${adc}/in_voltage6_raw" 2>/dev/null)"
    sleep 0.1
    second="$(cat "${adc}/in_voltage6_raw" 2>/dev/null)"
    if [[ "$first" =~ ^[0-9]+$ && "$second" =~ ^[0-9]+$ ]]; then
      if (( 10#$first >= 500 && 10#$second >= 500 )); then echo present; return; fi
      if (( 10#$first <= 100 && 10#$second <= 100 )); then echo absent; return; fi
    fi
    break
  done
  echo unknown
}

# A late sighting is not a minute of presence. A replacement between ticks
# starts its own interval even when no invocation saw the empty port.
rock_presence() {
  local saved since
  if [[ -z "$partner" ]]; then
    rm -f "$RUN_DIR/present"
  elif [[ -r "$RUN_DIR/present" ]] && read -r saved since <"$RUN_DIR/present" &&
       [[ "$saved" == "$partner" && "$since" =~ ^[0-9]+$ ]]; then
    if (( now - since >= 60 )); then rm -f "$RUN_DIR/nopartner"; fi
  else
    printf '%s %s\n' "$partner" "$now" >"$RUN_DIR/present" ||
      log "ERROR: cannot record Rock partner presence"
  fi
}

reserve_restore() {
  printf '%s %s\n' "$1" "$2" >"$RUN_DIR/restore.next" &&
    mv -fT "$RUN_DIR/restore.next" "$RUN_DIR/restore"
}

rock_back_power_correction() {
  local decision previous="" retry deadline stamp=0
  local settled_power original_port_type
  local blind=0 tries=0 last=0 irq seen="" restore_failed=0 failures=0
  retry="${CERALIVE_TYPEC_ADC_RETRY:-15}"
  [[ "${MODE}" != recheck ]] || retry=0
  [[ "${retry}" =~ ^[0-9]+$ ]] || die "CERALIVE_TYPEC_ADC_RETRY must be an unsigned integer"

  # A detached partner starts a new attach, regardless of the current ADC result.
  partner="$(generation)"
  rock_request
  rock_presence
  if [[ -z "$partner" || ! -r "$RUN_DIR/failed-generation" ||
        "$(<"$RUN_DIR/failed-generation")" != "$partner" ]]; then
    rm -f "${RUN_DIR}/failed"
  fi
  deadline=$((SECONDS + retry))
  while :; do
    decision="$(rock_power)"
    [[ "${decision}" == unknown ]] && (( SECONDS < deadline )) || break
    sleep 1
  done
  [[ ! -r "${RUN_DIR}/state" ]] || previous="$(cat "${RUN_DIR}/state")"
  if [[ "${previous}" != "${decision}" ]]; then
    log "INFO: Rock back power=${decision}"
  fi
  printf '%s\n' "${decision}" >"${RUN_DIR}/state" || log "ERROR: cannot record Rock back-power state"
  if [[ "$decision" != present ]]; then
    [[ "$MODE" != recheck ]] || return 1
    return 0
  fi

  # A killed oneshot cannot run a trap. Reconcile before preference, partner
  # suppression or either probe budget. Never initiate a second source cycle.
  if [[ -e "$RUN_DIR/restore" ]]; then
    local repairs interrupted
    case "$(active_role "$PORT_DIR/port_type")" in
      dual|sink) rm -f "$RUN_DIR/restore" ;;
      source)
        read -r repairs interrupted <"$RUN_DIR/restore" || return 1
        [[ "$repairs" =~ ^[0-2]$ ]] || return 1
        rock_quiet "$(rock_irq_count)" powered || return 1
        reserve_restore "$((repairs + 1))" "$interrupted" || return 1
        if printf '%s\n' dual 2>/dev/null >"$PORT_DIR/port_type"; then
          rm -f "$RUN_DIR/restore"
          if [[ -n "$interrupted" && "$interrupted" == "$(generation)" ]]; then
            record_failure
          fi
          log "INFO: restored Rock dual role after incomplete correction"
        else
          log "ERROR: Rock dual recovery rejected ($((repairs + 1))/3)"
        fi
        return 1 ;;
      *) return 1 ;;
    esac
  fi

  # Set Try.SRC before the no-partner exit, so the next attach needs no reset.
  if [[ ! -r "${PORT_DIR}/preferred_role" ]]; then
    log "ERROR: cannot set Rock source preference"
    return 0
  fi
  if [[ "$(active_role "${PORT_DIR}/preferred_role")" != source ]]; then
    [[ "$(rock_power)" == present ]] || return 1
    if ! printf '%s\n' source 2>/dev/null >"${PORT_DIR}/preferred_role"; then
      log "ERROR: cannot set Rock source preference"
      return 0
    fi
    log "INFO: Rock back power present: set preferred_role=source"
  fi
  irq="$(rock_irq_count)"
  if [[ -e "${PARTNER_DIR}" ]]; then
    # An observed partner ends blind boot probing. Its own traffic is not
    # evidence of a later stalled attach.
    if [[ "$irq" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "$irq" >"${RUN_DIR}/irq" || return 0
    fi
    [[ ! -e "${RUN_DIR}/failed" ]] || return 0
  else
    # A camera that advertises Rp but never drives VBUS leaves tcpm waiting in
    # SNK_DEBOUNCED and no partner is ever created. Only the ten-second recheck
    # (coldplug has settled by then) looks for it, a bounded number of times.
    [[ "${MODE}" == recheck ]] || return 0
    [[ ! -r "${RUN_DIR}/nopartner" ]] || read -r tries last <"${RUN_DIR}/nopartner"
    [[ "${tries}" =~ ^[0-9]+$ && "${last}" =~ ^[0-9]+$ ]] || { tries=0; last=0; }
    (( NOPARTNER_MAX > 0 )) || return 0
    if [[ -e "${RUN_DIR}/irq" ]] || (( tries >= NOPARTNER_MAX )); then
      # Leave new activity pending through the cooldown. Never refill just
      # because time passed: even an empty port interrupts during our reset.
      [[ "$irq" =~ ^[0-9]+$ ]] || return 0
      if [[ ! -e "${RUN_DIR}/irq" ]]; then
        printf '%s\n' "$irq" >"${RUN_DIR}/irq"
        return 0
      fi
      read -r seen <"${RUN_DIR}/irq" || return 0
      [[ "$seen" =~ ^[0-9]+$ ]] || return 0
      rock_irq_decreased "$irq" "$seen" && return 0
      (( irq > seen )) || return 0
    fi
    (( tries == 0 || now - last >= NOPARTNER_SPACING )) || return 0
    if (( tries >= NOPARTNER_MAX )); then
      (( now - last >= 60 )) || return 0
      # Stay exhausted: one new edge buys one cycle, not a fresh burst.
      tries=$((NOPARTNER_MAX - 1))
    fi
    blind=1
  fi
  if (( blind == 0 )); then
    deadline=$((SECONDS + WAIT_SECONDS))
    while [[ ! -r "${POWER_ROLE}" ]]; do
      (( SECONDS < deadline )) || return 0
      sleep "${POLL_INTERVAL}"
    done
    [[ -e "${PARTNER_DIR}" && "$(active_role "${POWER_ROLE}")" == sink ]] || return 0
    if [[ -s "$RUN_DIR/corrected" ]]; then
      read -r stamp failures <"$RUN_DIR/corrected" || return 1
      [[ "$stamp" =~ ^[0-9]+$ && "$failures" =~ ^[0-9]+$ ]] || return 1
      (( now - stamp >= 10 )) || return 0
      if (( now - stamp >= 300 )); then failures=0; fi
      (( failures < 3 )) || return 0
    fi
  fi
  original_port_type="$(active_role "${PORT_DIR}/port_type")"
  case "${original_port_type}" in
    dual | sink | source) ;;
    *)
      log "ERROR: cannot record Rock port_type before correction — no port_type write"
      return 0
      ;;
  esac
  # The mic took 251 ms from host startup to enumeration. Require a quiet
  # half second before spending a try; a new IRQ stays pending for next tick.
  rock_quiet "$irq" powered || return 1
  rock_clock || return 1
  if (( blind )); then
    [[ ! -e "${PARTNER_DIR}" ]] || return 0
    if ! mkdir -p "${RUN_DIR}" || ! printf '%s %s\n' "$((tries + 1))" "${now}" >"${RUN_DIR}/nopartner"; then
      log "ERROR: cannot record Rock no-partner try — no port_type write"
      return 0
    fi
  else
    [[ -n "$partner" && "$(generation)" == "$partner" &&
       "$(active_role "$POWER_ROLE")" == sink ]] || return 1
    # Reserve before source so rejection and interruption count too.
    if ! printf '%s %s\n' "$now" "$((failures + 1))" >"$RUN_DIR/corrected"; then
      log "ERROR: cannot record Rock correction marker — no port_type write"
      return 1
    fi
  fi
  if (( blind )); then
    # Consume a late edge only once USB, settlement and marker checks pass.
    if [[ -n "$seen" ]]; then
      printf '%s\n' "$irq" >"${RUN_DIR}/irq" || return 0
    fi
    log "INFO: Rock back power present, no partner seen: cycling port_type=source then dual (try $((tries + 1))/${NOPARTNER_MAX})"
  else
    log "INFO: Rock back power present: cycling port_type=source then dual"
  fi
  reserve_restore 0 "$partner" || { log "ERROR: cannot record Rock restoration"; return 1; }
  [[ "$(rock_power)" == present && "$(generation)" == "$partner" &&
     "$(rock_irq_count)" == "$irq" ]] &&
    rock_usb_idle || return 1
  if (( ! blind )); then
    [[ "$(active_role "$POWER_ROLE")" == sink ]] || return 1
  fi
  if ! printf '%s\n' source 2>/dev/null >"${PORT_DIR}/port_type"; then
    rm -f "$RUN_DIR/restore"
    log "ERROR: Rock port_type=source write was rejected"
    record_failure
    return 0
  fi
  [[ "$(rock_power)" == present ]] || return 1
  if ! printf '%s\n' dual 2>/dev/null >"${PORT_DIR}/port_type"; then
    log "ERROR: Rock port_type=dual write was rejected — retrying restoration"
    [[ "$(rock_power)" == present ]] || return 1
    if ! printf '%s\n' dual 2>/dev/null >"${PORT_DIR}/port_type"; then
      log "ERROR: Rock port_type=dual retry was rejected — restoring recorded port_type=${original_port_type}"
      [[ "$(rock_power)" == present ]] || return 1
      if ! printf '%s\n' "${original_port_type}" 2>/dev/null >"${PORT_DIR}/port_type"; then
        log "ERROR: Rock port_type=${original_port_type} restoration was rejected — interface rejected every restoration"
      elif [[ "$original_port_type" != source ]]; then
        rm -f "$RUN_DIR/restore"
      fi
      record_failure
      restore_failed=1
    fi
  fi
  if (( ! restore_failed )); then rm -f "$RUN_DIR/restore"; fi

  if [[ -e "${RUN_DIR}/irq" ]] || (( tries + 1 >= NOPARTNER_MAX )); then
    # Let the controller restart toggling, then listen again even during
    # the remaining settlement wait.
    sleep 0.5
    irq="$(rock_irq_count)"
    if [[ "$irq" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "$irq" >"${RUN_DIR}/irq" || log "ERROR: cannot record Rock IRQ"
    fi
  fi
  (( restore_failed == 0 )) || return 1

  # The cycle removes and re-adds the partner asynchronously. This wait and its
  # failure receipt also run under the periodic recheck.
  deadline=$((SECONDS + WAIT_SECONDS))
  rock_settle_deadline="${deadline}"
  settled_power="${CERALIVE_TYPEC_SETTLED_POWER_ROLE:-${POWER_ROLE}}"
  while :; do
    if [[ -e "${PARTNER_DIR}" && -r "${settled_power}" ]]; then
      case "$(active_role "${settled_power}")" in
        source)
          rock_settled_source=1
          if (( ! blind )); then printf '%s 0\n' "$now" >"$RUN_DIR/corrected"; fi
          return 0 ;;
        sink)
          # A sink read immediately after the write may still be the old attach.
          if (( SECONDS >= deadline )); then break; fi
          ;;
      esac
    fi
    (( SECONDS < deadline )) || break
    sleep "${POLL_INTERVAL}"
  done
  record_failure
  # Only our own attached cycle may carry a request across re-registration.
  # Preserve the original expiry even if the switch is still unavailable.
  partner="$(generation)"
  if (( pending && ! blind )) && [[ -n "$partner" ]]; then save_request; fi
}

# Check the board before creating state or opening a lock: non-Rock runs retain
# the original behavior, including when the state directory is unwritable.
compat="${CERALIVE_TYPEC_DT_ROOT:-/proc/device-tree}/compatible"
if [[ -r "${compat}" ]] && tr '\0' '\n' <"${compat}" | grep -Fxq 'radxa,rock-5b-plus'; then
  rock=1
  if ! mkdir -p "${RUN_DIR}"; then
    log "ERROR: cannot create Rock Type-C run directory"
    exit 0
  elif { exec {rock_lock}>"${RUN_DIR}/lock"; } 2>/dev/null; then
    if flock -w 20 "${rock_lock}"; then
      rock_clock || exit 0
      # A recorded restoration fault must not reach DR_SWAP or fail media startup.
      rock_back_power_correction || exit 0
    elif [[ "${MODE}" == recheck ]]; then
      log "INFO: Rock correction lock timed out — next tick will recheck"
      exit 0
    else
      log "ERROR: Rock correction lock timed out"
      exit 0
    fi
    # Keep the descriptor open through both host requests, until process exit.
  else
    log "ERROR: cannot open Rock Type-C lock"
    exit 0
  fi
fi
if (( rock_settled_source )); then
  rm -f "$RUN_DIR/request"
  exit 0
fi
[[ "$MODE" != recheck || "$pending" == 1 ]] || exit 0

if [[ ! -d "${CLASS_DIR}" ]]; then
  log "no Type-C connector class at ${CLASS_DIR} — nothing to inspect"
  exit 0
fi

# A port-add event without a partner is not an attachment. Returning immediately
# avoids imposing the settle deadline on ordinary boot while the partner-add rule
# and the enabled boot service still cover live attach and coldplug respectively.
if [[ ! -e "${PARTNER_DIR}" ]]; then
  log "${PORT} has no attached partner — no action"
  exit 0
fi

# Share the post-cycle deadline rather than adding a third settle budget.
deadline="${rock_settle_deadline:-$((SECONDS + WAIT_SECONDS))}"
while :; do
  if [[ -r "${POWER_ROLE}" && -r "${DATA_ROLE}" ]]; then
    power="$(active_role "${POWER_ROLE}")"
    data="$(active_role "${DATA_ROLE}")"

    if [[ "${power}" != "sink" || "${data}" != "device" ]]; then
      if (( rock )); then rm -f "$RUN_DIR/request"; fi
      log "${PORT} settled as power_role=${power:-unknown} data_role=${data:-unknown} — no data-role swap needed"
      exit 0
    fi

    break
  fi

  if (( SECONDS >= deadline )); then
    log "${PORT} role attributes did not settle within ${WAIT_SECONDS}s — no action"
    exit 0
  fi
  sleep "${POLL_INTERVAL}"
done

if (( rock )); then
  rock_quiet "$(rock_irq_count)" || exit 0
fi
for attempt in 1 2; do
  if (( rock )); then
    rock_clock && (( now <= expires )) || exit 0
    [[ "$MODE" != recheck || "$(rock_power)" == present ]] || exit 0
    [[ -n "$partner" && "$(generation)" == "$partner" &&
       "$(active_role "$POWER_ROLE")" == sink && "$(active_role "$DATA_ROLE")" == device ]] &&
      rock_usb_idle || exit 0
    if (( attempt == 1 )); then rm -f "$RUN_DIR/request" || exit 0; fi
  fi
  log "DR_SWAP attempt ${attempt}/2: requesting ${PORT} data_role=host"
  if ! { printf '%s\n' host >"${DATA_ROLE_WRITE}"; } 2>/dev/null; then
    log "WARNING: DR_SWAP attempt ${attempt}/2 write was rejected"
    continue
  fi

  data="$(active_role "${DATA_ROLE}")"
  if [[ "${data}" == "host" ]]; then
    log "DR_SWAP attempt ${attempt}/2 succeeded: ${PORT} data_role=host"
    exit 0
  fi
  log "WARNING: DR_SWAP attempt ${attempt}/2 readback is '${data:-unknown}', expected 'host'"
done

# A partner that cannot swap (a plain charger has no data role) is a clean stop,
# not a unit failure: the port is left unchanged and the journal keeps the warning.
log "WARNING: DR_SWAP failed after 2 attempts; leaving ${PORT} dual-role policy unchanged"
exit 0
