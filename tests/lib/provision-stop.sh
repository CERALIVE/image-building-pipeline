# shellcheck shell=bash

stub_provision_jobs() {
  export INVALID_JOB_LOG="${SANDBOX}/invalid-jobs"
  : >"${INVALID_JOB_LOG}"
  make_stub systemctl \
    'mode=blocking verb= options=1; targets=()' \
    'for arg; do' \
    '  case "$options:$arg" in' \
    '    1:--) options=0; continue ;;' \
    '    1:--quiet|1:-q) continue ;;' \
    '    1:--no-block) mode=async; continue ;;' \
    '    1:-*) printf "%s\n" "$arg" >>"$INVALID_JOB_LOG"; exit 99 ;;' \
    '  esac' \
    '  if [[ -z "$verb" ]]; then verb="$arg"; else targets+=("$arg"); fi' \
    'done' \
    'case "$verb" in' \
    '  is-system-running) printf "%s\n" "${STUB_SYSTEM_STATE-running}"; exit "${STUB_SYSTEM_RC:-0}" ;;' \
    '  start|stop)' \
    '    for target in "${targets[@]}"; do' \
    '      if [[ "$verb:$target" == start:ceralive.service && ! -e "$CERALIVE_DNSMASQ_SHARED_DIR/ceralive-portal.conf" ]]; then' \
    '        echo "portal DNS absent at CeraUI start" >>"$CALL_LOG"' \
    '      fi' \
    '      printf "job %s %s %s\n" "$mode" "$verb" "$target" >>"$CALL_LOG"' \
    '    done ;;' \
    '  *) printf "%s\n" "$verb" >>"$INVALID_JOB_LOG"; exit 99 ;;' \
    'esac' \
    'if [[ "$verb:$mode" == stop:async && "${STUB_REJECT_ASYNC:-0}" == 1 ]]; then' \
    '  echo "job rejected async stop" >>"$CALL_LOG"; exit 98' \
    'fi' \
    'if [[ "${STUB_REJECT_BLOCKING:-0}" == 1 && "$mode" == blocking ]]; then exit 99; fi'
}

both_async_portal_stops_requested() {
  grep -qxF 'job async stop ceralive-portal.socket' "${CALL_LOG}" &&
    grep -qxF 'job async stop ceralive-portal@*.service' "${CALL_LOG}"
}

no_start_requested() {
  ! grep -qE '^job (async|blocking) start ' "${CALL_LOG}"
}

seed_stop_cleanup() {
  mkdir -p "${DNSDIR}"
  touch "${DNSDIR}"/{ceralive-portal,unrelated}.conf
  printf 'portal-active\n' >"$(state_file portal-active)"
  printf 'force-portal\n' >"$(state_file force-portal)"
}

stop_state_retained() {
  [[ -f "$(state_file portal-active)" && -f "$(state_file force-portal)" ]] &&
    [[ "$(<"$(state_file portal-active)")" == portal-active &&
       "$(<"$(state_file force-portal)")" == force-portal ]] &&
    ! grep -qE '^nmcli (.* )?connection (delete|del) (.* )?ceralive-ap( |$)' "${CALL_LOG}"
}

bounded_ap_request() {
  grep -qxF "timeout 5 ${NMCLI} --wait 3 connection down ceralive-ap" "${CALL_LOG}"
}

check_stop_cleanup() {
  local scenario="$1"
  [ ! -e "${DNSDIR}/ceralive-portal.conf" ] && [ -e "${DNSDIR}/unrelated.conf" ] &&
    pass "${scenario} removes only the portal DNS capture" || fail "${scenario} removes only the portal DNS capture"
  grep -qxF "nmcli --wait 3 connection down ceralive-ap" "${CALL_LOG}" &&
    pass "${scenario} attempts AP deactivation" || fail "${scenario} attempts AP deactivation"
}

check_provision_stop() {
  local unit_dump exec_start exec_stop stop_verb system_state manual_jobs cleanup_order
  echo "== Scenario I: shutdown and manual stop =="
  reset_state
  printf 'portal-active' >"$(state_file portal-active)"
  : >"$(state_file force-portal)"
  STUB_REJECT_BLOCKING=1 bash "${PROVISION}" shutdown >/dev/null 2>&1
  both_async_portal_stops_requested && pass "shutdown requests both portal stops" || fail "shutdown requests both portal stops"
  no_start_requested && pass "shutdown never requests a start" || fail "shutdown never requests a start"
  ! called 'job blocking stop ' && pass "shutdown has no blocking stop" || fail "shutdown has no blocking stop"
  called "timeout 5" && pass "shutdown bounds NM cleanup" || fail "shutdown bounds NM cleanup"
  [ -e "$(state_file portal-active)" ] && pass "shutdown retains portal marker" || fail "shutdown retains portal marker"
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
  both_async_portal_stops_requested && ! called 'job blocking stop ' &&
    pass "service shutdown requests both portal stops without waiting" || fail "service shutdown requests both portal stops without waiting"

  reset_state
  seed_stop_cleanup
  STUB_SYSTEM_STATE=running bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    called 'job blocking start ceralive.service' && pass "manual unit stop requests CeraUI start" || fail "manual unit stop requests CeraUI start"
  manual_jobs="$(grep '^job ' "${CALL_LOG}")"
  [[ "${manual_jobs}" == $'job blocking stop ceralive-portal.socket\njob blocking stop ceralive-portal@*.service\njob blocking start ceralive.service' ]] &&
    pass "manual unit stop requests both portal stops before CeraUI start" || fail "manual unit stop requests both portal stops before CeraUI start"
  check_stop_cleanup "manual unit stop"
  cleanup_order="$(grep -E '^(job blocking stop |nmcli .*connection down ceralive-ap$|portal DNS absent at CeraUI start$|job blocking start ceralive\.service$)' "${CALL_LOG}")"
  [[ "${cleanup_order}" == $'job blocking stop ceralive-portal.socket\njob blocking stop ceralive-portal@*.service\nnmcli --wait 3 connection down ceralive-ap\nportal DNS absent at CeraUI start\njob blocking start ceralive.service' ]] &&
    pass "manual DNS cleanup and AP request precede CeraUI start" || fail "manual DNS cleanup and AP request precede CeraUI start"
  bounded_ap_request && pass "manual unit stop bounds AP deactivation" || fail "manual unit stop bounds AP deactivation"
  stop_state_retained && pass "manual unit stop retains the AP profile and flags" || fail "manual unit stop retains the AP profile and flags"
  for system_state in degraded starting initializing maintenance offline unknown ''; do
    reset_state
    STUB_SYSTEM_STATE="${system_state}" bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1
    called 'job blocking start ceralive.service' && pass "unit stop requests CeraUI start (state=${system_state:-empty})" || fail "unit stop requests CeraUI start (state=${system_state:-empty})"
  done
  reset_state
  STUB_SYSTEM_STATE='' STUB_SYSTEM_RC=1 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1
  called 'job blocking start ceralive.service' && pass "unit stop requests CeraUI start on empty failed query" || fail "unit stop requests CeraUI start on empty failed query"

  reset_state
  seed_stop_cleanup
  STUB_SYSTEM_STATE=stopping STUB_SYSTEM_RC=1 STUB_TIMEOUT_RC=124 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    pass "unit stops successfully even if AP deactivation times out" || fail "unit stops successfully even if AP deactivation times out"
  no_start_requested && pass "nonzero stopping state never requests a start" || fail "nonzero stopping state never requests a start"
  both_async_portal_stops_requested && pass "nonzero stopping state requests listener and instance stops" || fail "nonzero stopping state requests listener and instance stops"
  ! called 'job blocking stop ' && pass "unit shutdown does not request blocking stops" || fail "unit shutdown does not request blocking stops"
  bounded_ap_request && pass "unit shutdown bounds AP deactivation" || fail "unit shutdown bounds AP deactivation"
  [ ! -e "${DNSDIR}/ceralive-portal.conf" ] && [ -e "${DNSDIR}/unrelated.conf" ] &&
    pass "unit shutdown removes only the portal DNS capture" || fail "unit shutdown removes only the portal DNS capture"
  stop_state_retained &&
    pass "unit shutdown retains the AP profile and flags" || fail "unit shutdown retains the AP profile and flags"

  reset_state
  seed_stop_cleanup
  STUB_SYSTEM_STATE=stopping STUB_REJECT_ASYNC=1 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    both_async_portal_stops_requested && called 'job rejected async stop' &&
    pass "unit shutdown tolerates a rejected stop request" || fail "unit shutdown tolerates a rejected stop request"
  no_start_requested &&
    pass "unit shutdown never requests a start after rejection" || fail "unit shutdown never requests a start after rejection"
  ! called 'job blocking stop ' &&
    pass "unit shutdown never requests a blocking stop after rejection" || fail "unit shutdown never requests a blocking stop after rejection"
  check_stop_cleanup "unit shutdown after a rejected stop request"
  bounded_ap_request && pass "unit shutdown after rejection bounds AP deactivation" || fail "unit shutdown after rejection bounds AP deactivation"
  stop_state_retained && pass "unit shutdown after rejection retains the AP profile and flags" || fail "unit shutdown after rejection retains the AP profile and flags"
  [ ! -s "${INVALID_JOB_LOG}" ] && pass "all systemctl requests were classified" || fail "all systemctl requests were classified"
}

check_provision_stop_mutations() {
  local mutation copy root unit script witness request log dropins rc
  for mutation in timeout retain quiet_start quiet_stop async_start rejected_start drop_in stop_post default_dependencies; do
    copy="${SANDBOX}/mutation-${mutation}"
    root="${copy}/mkosi"
    unit="${root}/runtime/ceralive-provision.service"
    script="${root}/runtime/ceralive-provision.sh"
    log="${copy}/result.log"
    mkdir -p "${root}/runtime"
    cp "${RUNTIME}/ceralive-provision.service" "${PROVISION}" "${RUNTIME}"/ceralive-portal* "${root}/runtime/" || {
      fail "stage mutation ${mutation}"
      continue
    }
    case "${mutation}" in
      timeout)
        printf '\n[Service]\nTimeoutStopSec=90\n' >>"${unit}"
        witness="effective unit stop deadline is 10 seconds" ;;
      retain)
        printf '\n[Service]\nRemainAfterExit=no\n' >>"${unit}"
        witness="effective unit remains active after start" ;;
      quiet_start|async_start|quiet_stop)
        case "${mutation}" in
          quiet_start) request='--quiet start ceralive.service'; witness="service shutdown never requests a start" ;;
          async_start) request='--no-block start ceralive.service'; witness="service shutdown never requests a start" ;;
          quiet_stop) request='--quiet stop ceralive-portal.socket'; witness="unit shutdown does not request blocking stops" ;;
        esac
        sed -i '/"${SYSTEMCTL}" --no-block stop/a\    "${SYSTEMCTL}" '"${request}"' || true' "${script}" ;;
      rejected_start)
        sed -i '/"${SYSTEMCTL}" --no-block stop/s/|| true$/|| "${SYSTEMCTL}" start ceralive.service/' "${script}"
        witness="unit shutdown never requests a start after rejection" ;;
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
    esac
    rc=0
    ( RUNTIME="${root}/runtime"; PROVISION="${script}"; SANDBOX="${copy}"; FAILED=0
         export CALL_LOG="${copy}/calls.log" INVALID_JOB_LOG="${copy}/invalid-jobs"
         STATE="${copy}/state"; DNSDIR="${copy}/dns"
         export CERALIVE_PROVISION_STATE_DIR="${STATE}" CERALIVE_DNSMASQ_SHARED_DIR="${DNSDIR}"
         check_provision_stop
         exit "${FAILED}"
    ) >"${log}" 2>&1 || rc=$?
    if [[ "${rc}" != 1 ]] || ! grep -qxF "  FAIL  ${witness}" "${log}"; then
      printf 'Mutation %s exited %s; expected failure: %s\n' "${mutation}" "${rc}" "${witness}" >&2
      tail -n 60 "${log}" | awk '{print "    | " $0}' >&2
      fail "mutation rejected for the expected reason: ${mutation}"
    else
      pass "mutation rejected for the expected reason: ${mutation}"
    fi
  done
}
