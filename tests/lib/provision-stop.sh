# shellcheck shell=bash

stub_provision_jobs() {
  export INVALID_JOB_LOG="${SANDBOX}/invalid-jobs"
  : >"${INVALID_JOB_LOG}"
  make_stub systemctl \
    '[[ -n "${STUB_BOUNDED:-}" ]] || echo "unbounded systemctl $*" >>"$CALL_LOG"' \
    'source "$RECOVERY_FIXTURE"; stub_fault systemctl "$@" || exit 1' \
    'mode=blocking job_mode=replace verb= options=1; targets=()' \
    'for arg; do' \
    '  case "$options:$arg" in' \
    '    1:--) options=0; continue ;;' \
    '    1:--quiet|1:-q|1:--all|1:-p) continue ;;' \
    '    1:--no-block) mode=async; continue ;;' \
    '    1:--job-mode=fail|1:--job-mode=replace) job_mode="${arg#*=}"; continue ;;' \
    '    1:-*) printf "%s\n" "$arg" >>"$INVALID_JOB_LOG"; exit 99 ;;' \
    '  esac' \
    '  if [[ -z "$verb" ]]; then verb="$arg"; else targets+=("$arg"); fi' \
    'done' \
    'case "$verb" in' \
    '  is-system-running)' \
    '    if [[ "${STUB_SHUTDOWN_DURING_STOP:-0}" == 1 ]] && grep -q "^argv nmcli " "$CALL_LOG"; then' \
    '      echo stopping; exit 1' \
    '    fi' \
    '    printf "%s\n" "${STUB_SYSTEM_STATE-running}"; exit "${STUB_SYSTEM_RC:-0}" ;;' \
    '  daemon-reload) echo daemon-reload >>"$CALL_LOG" ;;' \
    '  show)' \
    '    [[ "${STUB_SOCKET_SHOW_FAIL:-}" != 1 ]] || exit 1' \
    '    for target in "${targets[@]}"; do' \
    '      case "$target" in' \
    '        Job)' \
    '          if [[ "${STUB_SOCKET_JOB_LINGERS:-}" == 1 && -f "$FIXTURE_JOBS/bind-failed" ]]; then' \
    '            echo Job=17; : >"$FIXTURE_JOBS/pending-job-observed"' \
    '          else echo Job=; fi ;;' \
    '        Result) if [[ -e "$FIXTURE_JOBS/bind-failed" ]]; then echo Result=resources; else echo Result=success; fi ;;' \
    '        ActiveState)' \
    '          if [[ -e "$FIXTURE_JOBS/ceralive-portal.socket" ]]; then echo ActiveState=active' \
    '          elif [[ -e "$FIXTURE_JOBS/bind-failed" ]]; then echo ActiveState=failed; else echo ActiveState=inactive; fi ;;' \
    '      esac' \
    '    done; exit 0 ;;' \
    '  is-active)' \
    '    if [[ "${targets[0]}" == ceralive-portal.socket && "${STUB_SOCKET_ACTIVE_RC:-0}" != 0 ]]; then exit "$STUB_SOCKET_ACTIVE_RC"; fi' \
    '    [[ -f "$FIXTURE_JOBS/${targets[0]}" ]]; exit ;;' \
    '  reset-failed) [[ "$*" == "reset-failed ceralive.service" ]] || exit 99' \
    '    echo "$*" >>"$CALL_LOG"; rm -f "$FIXTURE_JOBS/limited"; exit ;;' \
    '  start|restart|stop)' \
    '    for target in "${targets[@]}"; do' \
    '      case "$verb:$target" in' \
    '        stop:ceralive-provision.service)' \
    '          echo "job $mode $verb $target" >>"$CALL_LOG"' \
    '          [[ "${STUB_REFUSE_STOP:-}" != 1 ]] || exit 1' \
    '          : >"$FIXTURE_JOBS/parent-stopped"' \
    '          rm -f "$FIXTURE_JOBS/active" "$FIXTURE_JOBS/queued-worker" "$FIXTURE_JOBS/restart" "$FIXTURE_JOBS/retry"' \
    '          for hook in ExecStop ExecStopPost; do' \
    '            cmd=$(unit_setting "$target" "$hook") || exit 1' \
    '            bash -c '"'"'export FIXTURE_PROCESS=$$; exec bash "$@"'"'"' _ "$CERALIVE_PROVISION_BIN" "${cmd##* }" || echo "failed $hook $?" >>"$CALL_LOG"' \
    '          done; exit 0 ;;' \
    '        start:ceralive-provision-connect.service)' \
    '          echo "job $mode $verb $target" >>"$CALL_LOG"' \
    '          [[ -e "$CERALIVE_PROVISION_ACTIVE_FLAG" && ! -e "$FIXTURE_JOBS/stopping" && ! -e "$FIXTURE_JOBS/parent-stopped" ]] || exit 1' \
    '          if [[ "${STUB_QUEUE_RC:-0}" == 0 ]]; then' \
    '            cp "$RUNTIME/$target" "$FIXTURE_JOBS/manager"' \
    '            : >"$FIXTURE_JOBS/queued-worker"' \
    '          fi' \
    '          if [[ -n "${STUB_QUEUE_SIGNAL:-}" ]]; then' \
    '            kill -"$STUB_QUEUE_SIGNAL" "$FIXTURE_PROCESS" && : >"$FIXTURE_JOBS/signalled"' \
    '          fi' \
    '          [[ "${STUB_QUEUE_RC:-0}" == 0 ]] || exit "$STUB_QUEUE_RC"' \
    '          [[ "${STUB_LOST_QUEUE:-}" != 1 ]]; exit ;;' \
    '        restart:ceralive-provision.service)' \
    '          echo "job $mode $verb $target" >>"$CALL_LOG"' \
    '          [[ "$job_mode" == fail && "$mode" == async && ! -e "$FIXTURE_JOBS/stopping" ]] || exit 1' \
    '          : >"$FIXTURE_JOBS/restart"; exit ;;' \
    '        start:ceralive.service|restart:ceralive.service)' \
    '          [[ ! -e "$FIXTURE_JOBS/limited" ]] || exit 1 ;;' \
    '      esac' \
    '      if [[ "$verb:$target" == "${STUB_REJECT_REQUEST:-}" ]]; then' \
    '        echo "manager rejected $verb $target" >&2; exit 98' \
    '      fi' \
    '      if [[ "$verb:$target" == stop:ceralive-portal.socket && "${STUB_WITHDRAW_DURING_DRAIN:-}" == 1 ]]; then' \
    '        rm "${CERALIVE_PROVISION_ACTIVE_FLAG%/*}/submission" "$FIXTURE_NM/$SUBMISSION" || exit 1' \
    '      fi' \
    '      if [[ "$verb:$target" == stop:ceralive-portal.socket && "${STUB_STOP_UNCERTAIN:-}" == 1 &&' \
    '         -f "$FIXTURE_JOBS/bind-failed" ]]; then' \
    '        : >"$FIXTURE_JOBS/stop-unconfirmed"; exit 1' \
    '      fi' \
    '      if [[ "$verb:$target" == stop:ceralive-portal@\*.service && -n "${STUB_STATION_DURING_DRAIN:-}" ]]; then' \
    '        rm -f "$FIXTURE_NM/ap-active"' \
    '        printf "%s\n" "$STUB_STATION_DURING_DRAIN" >"$FIXTURE_NM/station-wlP2p33s0"' \
    '        : >"$FIXTURE_NM/busy-wlP2p33s0"' \
    '        : >"$FIXTURE_NM/uplink"' \
    '      fi' \
    '      if [[ "$verb:$target" == start:ceralive-portal.socket && -n "${STUB_SOCKET_COST:-}" ]]; then' \
    '        read -r now _ <"$CERALIVE_UPTIME_FILE"' \
    '        printf "%s.00 0.00\n" "$(( ${now%%.*} + STUB_SOCKET_COST ))" >"$CERALIVE_UPTIME_FILE"' \
    '        cp "$CERALIVE_UPTIME_FILE" "$FIXTURE_JOBS/ready-at"' \
    '      fi' \
    '      if [[ "$verb:$target" == start:ceralive-portal.socket && -n "${STUB_BIND_FAIL_ON:-}" ]] &&' \
    '         [[ "$(cat "$FIXTURE_NM/ap-active" 2>/dev/null)" == "$STUB_BIND_FAIL_ON" ]]; then' \
    '        : >"$FIXTURE_JOBS/bind-failed"; exit 1' \
    '      fi' \
    '      if [[ -n "${STUB_JOB_DIR:-}" ]]; then' \
    '        case "$verb:$target" in' \
    '          stop:ceralive-portal.socket)' \
    '            if [[ "$job_mode" == fail && -e "$STUB_JOB_DIR/listener-start-pending" ]]; then' \
    '              echo "pending portal start conflicts with stop" >&2; exit 98' \
    '            fi' \
    '            rm -f "$STUB_JOB_DIR/listener-start-pending" "$STUB_JOB_DIR/listening" ;;' \
    '          stop:ceralive-portal@\*.service)' \
    '            touch "$STUB_JOB_DIR/drain-queued"' \
    '            if [[ "$mode" == blocking ]]; then read -r released <"$STUB_JOB_DIR/release"; fi ;;' \
    '          restart:ceralive.service|start:ceralive.service) touch "$STUB_JOB_DIR/restore-queued" ;;' \
    '        esac' \
    '      fi' \
    '      if [[ "$verb:$target" == @(start|restart):ceralive.service && -e "$FIXTURE_JOBS/ceraui-stopjob" ]]; then' \
    '        if [[ "$job_mode" == fail ]]; then echo "start ceralive.service conflicts with a queued stop" >&2; exit 1; fi' \
    '        rm -f "$FIXTURE_JOBS/ceraui-stopjob"; echo "job replaced queued stop ceralive.service" >>"$CALL_LOG"' \
    '      fi' \
    '      if [[ "$verb:$target" == @(start|restart):ceralive.service && -e "$FIXTURE_JOBS/ceraui-jobfail" ]]; then' \
    '        rm -f "$FIXTURE_JOBS/ceraui-jobfail"; printf "job %s %s %s\n" "$mode" "$verb" "$target" >>"$CALL_LOG"' \
    '        [[ "$mode" == async ]]; exit' \
    '      fi' \
    '      if [[ "$verb:$target" == @(start|restart):ceralive.service && ! -e "$CERALIVE_DNSMASQ_SHARED_DIR/ceralive-portal.conf" ]]; then' \
    '        echo "portal DNS absent at CeraUI start" >>"$CALL_LOG"' \
    '      fi' \
    '      printf "job %s %s %s\n" "$mode" "$verb" "$target" >>"$CALL_LOG"' \
    '    done ;;' \
    '  *) printf "%s\n" "$verb" >>"$INVALID_JOB_LOG"; exit 99 ;;' \
    'esac' \
    'if [[ "$verb:$mode" == stop:async && "${STUB_REJECT_ASYNC:-0}" == 1 ]]; then' \
    '  echo "job rejected async stop" >>"$CALL_LOG"; exit 98' \
    'fi' \
    'if [[ "${STUB_REJECT_BLOCKING:-0}" == 1 && "$mode" == blocking ]]; then exit 99; fi' \
    'if [[ "$verb" == restart || "$verb" == start || "$verb" == stop ]]; then' \
    '  for target in "${targets[@]}"; do' \
    '    if [[ "$verb" == stop ]]; then rm -f -- "$FIXTURE_JOBS/$target"' \
    '    elif [[ "$target" == ceralive.service && -e "$FIXTURE_JOBS/ceralive-portal.socket" ]]; then' \
    '      echo "port occupied" >>"$CALL_LOG"; rm -f "$FIXTURE_JOBS/$target"' \
    '    else : >"$FIXTURE_JOBS/$target"; fi' \
    '  done' \
    'fi'
}

both_async_portal_stops_requested() {
  grep -qxF 'job async stop ceralive-portal.socket' "${CALL_LOG}" &&
    grep -qxF 'job async stop ceralive-portal@*.service' "${CALL_LOG}"
}

no_start_requested() {
  ! grep -qE '^job (async|blocking) (start|restart) ' "${CALL_LOG}"
}

seed_stop_cleanup() {
  setup_recovery_ap || return 1
  : >"${CALL_LOG}"
  mkdir -p "${DNSDIR}" "$(dirname "${DROPIN}")"
  touch "${DNSDIR}"/{ceralive-portal,unrelated}.conf
  cp "$(state_file portal-active)" "${SANDBOX}/stop-marker.expected"
  printf 'force-portal\n' >"$(state_file force-portal)"
}

stop_markers_retained() {
  [[ -f "$(state_file portal-active)" && -f "$(state_file force-portal)" ]] &&
    cmp -s "$(state_file portal-active)" "${SANDBOX}/stop-marker.expected" &&
    [[ "$(<"$(state_file force-portal)")" == force-portal ]]
}

# Judge ownership, bounded work and the final state. Retuning a probe or
# adding a read within the unit deadline should not change this contract.
check_stop_nm_ledger() {
  local scenario="$1" mode="${2:-manual}" uuid limit
  if [[ "$mode" == unowned ]]; then
    [[ ! -s "$CALL_LOG" ]] && pass "$scenario makes no requests" || fail "$scenario makes no requests"
    return
  fi
  uuid="$(sed -n 's/^ap_uuid=//p' "${SANDBOX}/stop-marker.expected")"
  limit="$(unit_setting ceralive-provision.service TimeoutStopSec)"
  if awk -v uuid="$uuid" -v limit="$limit" -v mode="$mode" '
    /^timeout / {
      if ($2 != "--signal=KILL" || $3 !~ /^[0-9]+([.][0-9]+)?$/ || $3 <= 0) bad=1
      budget += $3
      if ($4 ~ /\/nmcli$/) nm_budget += $3
    }
    /^delete timeout / {timed_out=($3 == uuid)}
    /^unbounded / {bad=1}
    /^nmcli / {
      if (/ connection show$/) { if (deleted) confirmed=1; else inventory=1 }
      else if (/802-11-wireless.mode connection show uuid / && $NF == uuid) owned=inventory
      else if ($0 == "nmcli connection delete uuid " uuid && owned) deleted++
      else bad=1
    }
    /^reset-failed ceralive.service$/ {reset=NR}
    /^job async (re)?start ceralive.service$/ {restore=NR}
    END {
      if (bad || !owned || !nm_budget || nm_budget > 5 || budget > limit) exit 1
      if (mode == "manual" && !(reset && reset < restore)) exit 1
      if (mode != "manual" && (reset || restore)) exit 1
      if (mode == "timed-out") exit !(deleted == 0 && timed_out)
      exit !(deleted == 1 && confirmed)
    }
  ' "$CALL_LOG" && {
    case "$mode" in
      manual) control_plane_on ;;
      shutdown) [[ ! -e "${CERALIVE_PROVISION_ACTIVE_FLAG}" && ! -e "${FIXTURE_NM}/ap-profile" &&
                   ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${FIXTURE_JOBS}/ceralive.service" ]] ;;
      timed-out) stop_markers_retained && [[ -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] ;;
      rejected) stop_markers_retained && [[ ! -e "${FIXTURE_NM}/ap-profile" && ! -e "${FIXTURE_JOBS}/ceralive.service" ]] ;;
    esac
  }; then
    pass "${scenario} has only the bounded AP request"
  else
    fail "${scenario} has only the bounded AP request"
  fi
}

check_stop_dns() {
  local scenario="$1"
  [ ! -e "${DNSDIR}/ceralive-portal.conf" ] && [ -e "${DNSDIR}/unrelated.conf" ] &&
    pass "${scenario} removes only the portal DNS capture" || fail "${scenario} removes only the portal DNS capture"
}

manual_cleanup_precedes_start() {
  awk '
    /^job async stop / {last_stop = NR}
    /^argv nmcli connection delete uuid / {ap = NR}
    /^portal DNS absent at CeraUI start$/ {dns = NR}
    /^job async restart ceralive\.service$/ {start = NR}
    END {exit !(ap && last_stop && last_stop < ap && ap < start && dns && dns < start)}
  ' "${CALL_LOG}"
}

settle_portal_jobs() {
  local jobs="$1"
  if [[ -e "${jobs}/listener-start-pending" ]]; then
    mv "${jobs}/listener-start-pending" "${jobs}/listening"
  fi
  if [[ -e "${jobs}/drain-queued" ]]; then rm -f "${jobs}/handler-active"; fi
  if [[ ! -e "${jobs}/listening" && ! -e "${jobs}/handler-active" &&
        -e "${jobs}/restore-queued" ]]; then
    touch "${jobs}/ceraui-active"
  fi
}

check_pending_portal_jobs() {
  local stop_verb="$1" jobs="${SANDBOX}/pending-stop-jobs" rc=0 request output
  reset_state
  seed_stop_cleanup
  mkdir -p "${jobs}"
  touch "${jobs}/listener-start-pending"
  STUB_JOB_DIR="${jobs}" STUB_SYSTEM_STATE=running \
    bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 || rc=$?
  settle_portal_jobs "${jobs}"
  [[ "${rc}" == 0 && ! -e "${jobs}/listening" && -e "${jobs}/ceraui-active" ]] &&
    pass "manual stop wins over a pending portal start and restores CeraUI" ||
    fail "manual stop wins over a pending portal start and restores CeraUI (exit=${rc})"

  for request in 'stop:ceralive-portal.socket' 'stop:ceralive-portal@*.service' 'restart:ceralive.service'; do
    reset_state
    seed_stop_cleanup
    rc=0
    output="$(STUB_REJECT_REQUEST="${request}" STUB_SYSTEM_STATE=running \
      bash "${PROVISION}" "${stop_verb}" 2>&1)" || rc=$?
    [[ "${rc}" != 0 && "${output}" == *"manager rejected ${request/:/ }"* ]] &&
      pass "manual stop surfaces manager rejection of ${request}" ||
      fail "manual stop surfaces manager rejection of ${request} (exit=${rc})"
    if [[ "${request}" == stop:* ]]; then
      called 'job async restart ceralive.service' &&
        pass "manual stop still queues restoration after ${request} is rejected" ||
        fail "manual stop still queues restoration after ${request} is rejected"
    fi
  done
}

check_provision_stop() {
  local unit_dump exec_start exec_stop stop_verb system_state manual_jobs
  echo "== Scenario I: shutdown and manual stop =="
  reset_state
  seed_stop_cleanup
  STUB_SYSTEM_STATE=stopping STUB_REJECT_BLOCKING=1 bash "${PROVISION}" service-stop >/dev/null 2>&1
  both_async_portal_stops_requested && pass "shutdown requests both portal stops" || fail "shutdown requests both portal stops"
  no_start_requested && pass "shutdown never requests a start" || fail "shutdown never requests a start"
  ! called 'job blocking stop ' && pass "shutdown has no blocking stop" || fail "shutdown has no blocking stop"
  check_stop_nm_ledger "shutdown" shutdown
  [[ ! -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_NM}/ap-profile" ]] &&
    pass "shutdown removes its AP" || fail "shutdown removes its AP"
  [ ! -e "$(state_file portal-active)" ] && pass "shutdown clears portal marker" || fail "shutdown clears portal marker"
  [ -e "$(state_file force-portal)" ] && pass "shutdown retains force flag" || fail "shutdown retains force flag"

  if ! unit_dump="$(check_provision_unit_contracts)"; then
    fail "offline systemd verification of provisioning unit"
    [[ -n "${unit_dump}" ]] || return
  else
    pass "portal units preserve shutdown scheduling and command boundaries"
  fi
  grep -qxE '[[:space:]]*Type: oneshot' <<<"${unit_dump}" && pass "effective unit type is oneshot" || fail "effective unit type is oneshot"
  grep -qxE '[[:space:]]*RemainAfterExit: yes' <<<"${unit_dump}" && pass "effective unit remains active after start" || fail "effective unit remains active after start"
  grep -qxE '[[:space:]]*TimeoutStopSec: 10s' <<<"${unit_dump}" && pass "effective unit stop deadline is 10 seconds" || fail "effective unit stop deadline is 10 seconds"
  exec_start="$(provision_unit_command ExecStart <<<"${unit_dump}")"
  exec_stop="$(provision_unit_command ExecStop <<<"${unit_dump}")"
  if [[ "${exec_start}" != '/usr/local/sbin/ceralive-provision start' ||
        ! "${exec_stop}" =~ ^/usr/local/sbin/ceralive-provision\ ([a-z-]+)$ ]]; then
    fail "expected one ExecStart and one ExecStop invoking the installed provisioning script"
    return
  fi
  stop_verb="${BASH_REMATCH[1]}"

  reset_state
  STUB_CONNECTIVITY=full STUB_PROFILES_FILE=/dev/null CERALIVE_PROVISION_GRACE=1 bash "${PROVISION}" start >/dev/null 2>&1 &&
    ! called 'start ceralive-portal.socket' &&
    [ ! -e "$(state_file portal-active)" ] && pass "uplink boot skips the portal" || fail "uplink boot skips the portal"
  : >"${CALL_LOG}"
  STUB_SYSTEM_STATE=stopping bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    pass "unit stops successfully after skipping the portal" || fail "unit stops successfully after skipping the portal"
  no_start_requested && pass "service shutdown never requests a start" || fail "service shutdown never requests a start"
  [[ ! -s "${CALL_LOG}" ]] && pass "no work after a skipped start" || fail "no work after a skipped start"
  check_stop_nm_ledger "service shutdown after skipping the portal" unowned

  reset_state
  seed_stop_cleanup
  STUB_SYSTEM_STATE=running bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    called 'job async restart ceralive.service' && pass "manual unit stop queues CeraUI start" || fail "manual unit stop queues CeraUI start"
  # Stop accepting connections before enumerating the handlers to drain.
  manual_jobs="$(grep '^job ' "${CALL_LOG}")"
  [[ "${manual_jobs}" == $'job async stop ceralive-portal.socket\njob async stop ceralive-portal@*.service\njob async restart ceralive.service' ]] &&
    pass "manual unit stop requests socket stop, handler stop, then CeraUI restart" ||
    fail "manual unit stop requests socket stop, handler stop, then CeraUI restart"
  check_stop_dns "manual unit stop"
  [ ! -e "${DROPIN}" ] && pass "manual unit stop removes the socket binding" || fail "manual unit stop removes the socket binding"
  manual_cleanup_precedes_start &&
    pass "manual DNS cleanup and AP request precede CeraUI start" || fail "manual DNS cleanup and AP request precede CeraUI start"
  check_stop_nm_ledger "manual unit stop"
  [[ ! -e "$(state_file portal-active)" && "$(<"$(state_file force-portal)")" == force-portal ]] &&
    pass "manual unit stop clears marker and retains force" || fail "manual unit stop clears marker and retains force"
  for system_state in degraded starting initializing maintenance offline unknown ''; do
    reset_state
    seed_stop_cleanup
    STUB_SYSTEM_STATE="${system_state}" bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1
    called 'job async restart ceralive.service' && pass "unit stop requests CeraUI start (state=${system_state:-empty})" || fail "unit stop requests CeraUI start (state=${system_state:-empty})"
    check_stop_nm_ledger "unit stop (state=${system_state:-empty})"
  done
  reset_state
  seed_stop_cleanup
  STUB_SYSTEM_STATE='' STUB_SYSTEM_RC=1 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    called 'job async restart ceralive.service' && control_plane_on &&
    pass "unit stop requests CeraUI start on empty failed query" || fail "unit stop requests CeraUI start on empty failed query"
  check_stop_nm_ledger "unit stop on empty failed query"

  reset_state
  seed_stop_cleanup
  STUB_SHUTDOWN_DURING_STOP=1 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1
  no_start_requested && pass "shutdown during manual stop does not queue CeraUI" || fail "shutdown during manual stop does not queue CeraUI"

  reset_state
  seed_stop_cleanup
  if STUB_SYSTEM_STATE=stopping STUB_SYSTEM_RC=1 STUB_TIMEOUT_RC=124 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1; then
    fail "unit reports a deactivation timeout"
  else
    pass "unit reports a deactivation timeout"
  fi
  no_start_requested && pass "nonzero stopping state never requests a start" || fail "nonzero stopping state never requests a start"
  both_async_portal_stops_requested && [[ -e "${FIXTURE_NM}/ap-active" ]] &&
    pass "shutdown closes page despite delete timeout" || fail "shutdown closes page despite delete timeout"
  ! called 'job blocking stop ' && pass "unit shutdown does not request blocking stops" || fail "unit shutdown does not request blocking stops"
  check_stop_nm_ledger "unit shutdown after AP timeout" timed-out
  check_stop_dns "shutdown timeout"
  [[ ! -e "${DROPIN}" ]] && pass "timeout removes binding" || fail "timeout removes binding"
  stop_markers_retained &&
    pass "unit shutdown retains provisioning flags" || fail "unit shutdown retains provisioning flags"

  reset_state
  seed_stop_cleanup
  if STUB_SYSTEM_STATE=stopping STUB_REJECT_ASYNC=1 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1; then
    fail "unit shutdown reports a rejected stop request"
  elif both_async_portal_stops_requested && called 'job rejected async stop'; then
    pass "unit shutdown reports a rejected stop request"
  else
    fail "unit shutdown reports a rejected stop request"
  fi
  no_start_requested &&
    pass "unit shutdown never requests a start after rejection" || fail "unit shutdown never requests a start after rejection"
  ! called 'job blocking stop ' &&
    pass "unit shutdown never requests a blocking stop after rejection" || fail "unit shutdown never requests a blocking stop after rejection"
  check_stop_dns "shutdown rejection"
  [[ ! -e "${FIXTURE_NM}/ap-active" && ! -e "${DROPIN}" ]] &&
    pass "shutdown removes binding and AP after rejection" || fail "shutdown removes binding and AP after rejection"
  check_stop_nm_ledger "unit shutdown after rejection" rejected
  stop_markers_retained && pass "unit shutdown after rejection retains provisioning flags" || fail "unit shutdown after rejection retains provisioning flags"
  check_pending_portal_jobs "${stop_verb}"
  [ ! -s "${INVALID_JOB_LOG}" ] && pass "all systemctl requests were classified" || fail "all systemctl requests were classified"
}

check_provision_stop_deadline() {
  local unit_dump exec_stop deadline jobs rc=0
  unit_dump="$(check_provision_unit_contracts)" || return 1
  exec_stop="$(provision_unit_command ExecStop <<<"${unit_dump}")"
  deadline="$(awk '$1 == "TimeoutStopSec:" && $2 ~ /^[0-9]+s$/ {print $2}' <<<"${unit_dump}")"
  [[ -n "${deadline}" && "${exec_stop}" =~ ^/usr/local/sbin/ceralive-provision\ ([a-z-]+)$ ]] || return 1

  reset_state
  seed_stop_cleanup
  jobs="${SANDBOX}/slow-stop-jobs"
  mkdir -p "${jobs}"
  touch "${jobs}/listening" "${jobs}/handler-active"
  # The handler remains active until the test explicitly completes the drain.
  # A blocking stop cannot pass the deadline by waiting for the test to sleep.
  mkfifo "${jobs}/release" || return 1
  STUB_SYSTEM_STATE=running STUB_JOB_DIR="${jobs}" \
    /usr/bin/timeout "${deadline}" bash "${PROVISION}" "${BASH_REMATCH[1]}" >/dev/null 2>&1 || rc=$?
  STUB_JOB_DIR="${jobs}" /usr/bin/timeout "${deadline}" bash "${PROVISION}" service-stop || rc=$?
  [[ "${rc}" == 0 && -e "${jobs}/drain-queued" && -e "${jobs}/restore-queued" &&
     -e "${jobs}/handler-active" && ! -e "${jobs}/ceraui-active" ]] &&
    pass "manual ExecStop returns before the stop deadline with the handler still draining" ||
    fail "manual ExecStop returns before the stop deadline with the handler still draining (exit=${rc})"
  settle_portal_jobs "${jobs}"
  [[ -e "${jobs}/ceraui-active" ]] &&
    pass "CeraUI becomes active after the slow portal drain" ||
    fail "CeraUI becomes active after the slow portal drain"
}

check_provision_stop_mutations() {
  local mutation copy root unit script witness request log dropins rc native_field diagnostic
  for mutation in timeout retain quiet_start quiet_stop async_start rejected_start \
      rejected_ap_fallback shorthand_delete reload drop_in stop_post default_dependencies exec_search dns_readonly \
      listener_order handler_order rate_limit join_limit requisite propagate; do
    copy="${SANDBOX}/mutation-${mutation}"
    root="${copy}/mkosi"
    unit="${root}/runtime/ceralive-provision.service"
    script="${root}/runtime/ceralive-provision.sh"
    log="${copy}/result.log"
    native_field='' diagnostic=''
    mkdir -p "${root}/runtime"
    cp "${RUNTIME}"/ceralive-provision*.service "${PROVISION}" "${RUNTIME}"/ceralive-portal* "${root}/runtime/" || {
      fail "stage mutation ${mutation}"
      continue
    }
    case "${mutation}" in
      rate_limit|join_limit|requisite|propagate)
        case "${mutation}" in
          rate_limit) sed -i 's/^StartLimitIntervalSec=0/StartLimitIntervalSec=90/' "${unit}" ;;
          join_limit) sed -i 's/^StartLimitIntervalSec=0/StartLimitIntervalSec=90/' "${unit%.service}-connect.service" ;;
          requisite) sed -i '/^Requisite=/d' "${unit%.service}-connect.service" ;;
          propagate) sed -i '/^PropagatesStopTo=/d' "${unit}" ;;
        esac
        witness="offline systemd verification of provisioning unit" ;;
      timeout)
        printf '\n[Service]\nTimeoutStopSec=90\n' >>"${unit}"
        witness="effective unit stop deadline is 10 seconds" ;;
      retain)
        printf '\n[Service]\nRemainAfterExit=no\n' >>"${unit}"
        witness="effective unit remains active after start" ;;
      quiet_start|async_start|quiet_stop)
        case "${mutation}" in
          quiet_start) request='--quiet start ceralive.service'; witness="shutdown never requests a start" ;;
          async_start) request='--no-block start ceralive.service'; witness="shutdown never requests a start" ;;
          quiet_stop) request='--quiet stop ceralive-portal.socket'; witness="shutdown has no blocking stop" ;;
        esac
        sed -i '/"${SYSTEMCTL}" --no-block stop/i\    "${SYSTEMCTL}" '"${request}"' || true' "${script}" ;;
      rejected_start)
        sed -i '/"${SYSTEMCTL}" --no-block stop .*PORTAL_SERVICE_GLOB/s/rc=1/{ "${SYSTEMCTL}" start ceralive.service; rc=1; }/' "${script}"
        witness="unit shutdown never requests a start after rejection" ;;
      rejected_ap_fallback)
        sed -i '/"${SYSTEMCTL}" --no-block stop .*PORTAL_SERVICE_GLOB/s/rc=1/{ "${NMCLI}" --wait 30 connection down "${AP_CON_NAME}"; rc=1; }/' "${script}"
        witness="unit shutdown after rejection has only the bounded AP request" ;;
      shorthand_delete)
        sed -i '/bounded 2 "${NMCLI}" connection delete/a\  "${NMCLI}" con del "${AP_CON_NAME}"' "${script}"
        witness="manual unit stop has only the bounded AP request" ;;
      reload)
        sed -i '/bounded 2 "${NMCLI}" connection delete/a\  "${NMCLI}" connection reload' "${script}"
        witness="manual unit stop has only the bounded AP request" ;;
      drop_in)
        dropins="${root}/mkosi.images/base/mkosi.skeleton/etc/systemd/system.control/ceralive-provision.service.d"
        mkdir -p "${dropins}"
        printf '[Service]\nTimeoutStopSec=10\n' >"${dropins}/10-budget.conf"
        printf '[Service]\nTimeoutStopSec=90\n' >"${dropins}/90-budget.conf"
        witness="effective unit stop deadline is 10 seconds" ;;
      stop_post)
        printf '\n[Service]\nExecStopPost=/usr/local/sbin/ceralive-provision stop\n' >>"${unit}"
        witness="offline systemd verification of provisioning unit" ;;
      default_dependencies)
        printf '\n[Unit]\nDefaultDependencies=no\n' >>"${unit}"
        witness="offline systemd verification of provisioning unit" ;;
      listener_order|handler_order)
        case "${mutation}" in
          listener_order) request=ceralive-portal.socket ;;
          handler_order) request=ceralive-portal@.service ;;
        esac
        sed -i '/^Before=ceralive\.service$/d' "${root}/runtime/${request}"
        witness="offline systemd verification of provisioning unit" ;;
      exec_search|dns_readonly)
        dropins="${root}/mkosi.images/base/mkosi.skeleton/etc/systemd/system/ceralive-provision.service.d"
        mkdir -p "${dropins}"
        case "${mutation}" in
          exec_search) native_field=ExecSearchPath; request=/usr/local/sbin ;;
          dns_readonly) native_field=ReadOnlyPaths; request=/etc/NetworkManager/dnsmasq-shared.d ;;
        esac
        printf '[Service]\n%s=%s\n' "${native_field}" "${request}" >"${dropins}/90-context.conf"
        witness="${native_field}: ${request}" ;;
    esac
    case "$mutation" in
      rate_limit) diagnostic='Unexpected start limit: ceralive-provision.service' ;;
      join_limit) diagnostic='Unexpected start limit: ceralive-provision-connect.service' ;;
      requisite) diagnostic='-ceralive-provision-connect.service Requisite: ceralive-provision.service' ;;
      propagate) diagnostic='-ceralive-provision.service PropagatesStopTo: ceralive-portal.socket' ;;
      stop_post) diagnostic='Command Line: /usr/local/sbin/ceralive-provision stop' ;;
      default_dependencies) diagnostic='+ceralive-provision.service DefaultDependencies: no' ;;
      listener_order) diagnostic='-ceralive-portal.socket Before: ceralive.service' ;;
      handler_order) diagnostic="-${PROVISION_HANDLER} Before: ceralive.service" ;;
    esac
    rc=0
    ( RUNTIME="${root}/runtime"; PROVISION="${script}"; SANDBOX="${copy}"; FAILED=0
         export CALL_LOG="${copy}/calls.log" INVALID_JOB_LOG="${copy}/invalid-jobs"
         STATE="${copy}/state"; DNSDIR="${copy}/dns"
         export CERALIVE_PROVISION_STATE_DIR="${STATE}" CERALIVE_DNSMASQ_SHARED_DIR="${DNSDIR}"
         export CERALIVE_PROVISION_ACTIVE_FLAG="${copy}/run/portal-active"
         if [[ -n "${native_field}" ]]; then
           check_provision_unit_contracts >/dev/null
         elif [[ "${witness}" == 'offline systemd verification of provisioning unit' ]]; then
           if check_provision_unit_contracts >/dev/null; then exit 0; fi
           fail "${witness}"
           exit "${FAILED}"
         else
           check_provision_stop
           exit "${FAILED}"
         fi
    ) >"${log}" 2>&1 || rc=$?
    if [[ "${rc}" == 1 ]] && {
      if [[ -n "${native_field}" ]]; then
        awk -v expected="${witness}" '
          $1 == "+ceralive-provision.service" && $2 ~ /^[0-9]+$/ {
            sub(/^[^ ]+ [0-9]+ /, "")
            if ($0 == expected) found = 1
          }
          END {exit !found}
        ' "${log}"
      else
        grep -qxF "  FAIL  ${witness}" "${log}" &&
          { [[ -z "$diagnostic" ]] || grep -qF -- "$diagnostic" "$log"; }
      fi
    }; then
      pass "mutation rejected for the expected reason: ${mutation}"
    else
      printf 'Mutation %s exited %s; expected failure: %s\n' "${mutation}" "${rc}" "${witness}" >&2
      tail -n 60 "${log}" | awk '{print "    | " $0}' >&2
      fail "mutation rejected for the expected reason: ${mutation}"
    fi
  done
}
