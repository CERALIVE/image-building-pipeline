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
    '  start|stop) for target in "${targets[@]}"; do printf "job %s %s %s\n" "$mode" "$verb" "$target" >>"$CALL_LOG"; done ;;' \
    '  *) printf "%s\n" "$verb" >>"$INVALID_JOB_LOG"; exit 99 ;;' \
    'esac' \
    'if [[ "$verb:$mode" == stop:async && "${STUB_REJECT_ASYNC:-0}" == 1 ]]; then' \
    '  echo "job rejected async stop" >>"$CALL_LOG"; exit 98' \
    'fi' \
    'if [[ "${STUB_REJECT_BLOCKING:-0}" == 1 && "$mode" == blocking ]]; then exit 99; fi'
}

both_portal_stops_queued() {
  grep -qxF 'job async stop ceralive-portal.socket' "${CALL_LOG}" &&
    grep -qxF 'job async stop ceralive-portal@*.service' "${CALL_LOG}"
}

seed_stop_cleanup() {
  mkdir -p "${DNSDIR}"
  touch "${DNSDIR}"/{ceralive-portal,unrelated}.conf
}

check_stop_cleanup() {
  local scenario="$1"
  [ ! -e "${DNSDIR}/ceralive-portal.conf" ] && [ -e "${DNSDIR}/unrelated.conf" ] &&
    called "dns remove ${DNSDIR}/ceralive-portal.conf" &&
    pass "${scenario} removes only the portal DNS capture" || fail "${scenario} removes only the portal DNS capture"
  called "nmcli --wait 3 connection down ceralive-ap" &&
    pass "${scenario} attempts AP deactivation" || fail "${scenario} attempts AP deactivation"
}

check_provision_stop() {
  local unit_dump exec_start exec_stop stop_verb system_state manual_jobs
  echo "== Scenario I: shutdown and manual stop =="
  reset_state
  printf 'portal-active' >"$(state_file portal-active)"
  : >"$(state_file force-portal)"
  STUB_REJECT_BLOCKING=1 bash "${PROVISION}" shutdown >/dev/null 2>&1
  both_portal_stops_queued && pass "shutdown enqueues portal stops" || fail "shutdown enqueues portal stops"
  ! called 'job blocking start ' && ! called 'job async start ' && pass "shutdown never requests a start" || fail "shutdown never requests a start"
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
  ! called 'job blocking start ' && ! called 'job async start ' && pass "service shutdown never requests a start" || fail "service shutdown never requests a start"
  both_portal_stops_queued && ! called 'job blocking stop ' &&
    pass "service shutdown queues both portal stops without waiting" || fail "service shutdown queues both portal stops without waiting"

  reset_state
  seed_stop_cleanup
  STUB_SYSTEM_STATE=running bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    called 'job blocking start ceralive.service' && pass "manual unit stop requests CeraUI start" || fail "manual unit stop requests CeraUI start"
  manual_jobs="$(grep '^job ' "${CALL_LOG}")"
  [[ "${manual_jobs}" == $'job blocking stop ceralive-portal.socket\njob blocking stop ceralive-portal@*.service\njob blocking start ceralive.service' ]] &&
    pass "manual unit stop requests both portal stops before CeraUI start" || fail "manual unit stop requests both portal stops before CeraUI start"
  check_stop_cleanup "manual unit stop"
  for system_state in degraded starting initializing maintenance offline unknown ''; do
    reset_state
    STUB_SYSTEM_STATE="${system_state}" bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1
    called 'job blocking start ceralive.service' && pass "unit stop requests CeraUI start (state=${system_state:-empty})" || fail "unit stop requests CeraUI start (state=${system_state:-empty})"
  done
  reset_state
  STUB_SYSTEM_STATE='' STUB_SYSTEM_RC=1 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1
  called 'job blocking start ceralive.service' && pass "unit stop requests CeraUI start on empty failed query" || fail "unit stop requests CeraUI start on empty failed query"

  reset_state
  printf 'portal-active' >"$(state_file portal-active)"
  : >"$(state_file force-portal)"
  seed_stop_cleanup
  STUB_SYSTEM_STATE=stopping STUB_SYSTEM_RC=1 STUB_TIMEOUT_RC=124 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    pass "unit stops successfully even if AP deactivation times out" || fail "unit stops successfully even if AP deactivation times out"
  ! called 'job blocking start ' && ! called 'job async start ' && pass "nonzero stopping state never requests a start" || fail "nonzero stopping state never requests a start"
  both_portal_stops_queued && pass "nonzero stopping state queues listener and instances" || fail "nonzero stopping state queues listener and instances"
  ! called 'job blocking stop ' && pass "unit shutdown does not request blocking stops" || fail "unit shutdown does not request blocking stops"
  called "timeout 5 ${NMCLI} --wait 3 connection down ceralive-ap" && pass "unit shutdown bounds AP deactivation" || fail "unit shutdown bounds AP deactivation"
  [ ! -e "${DNSDIR}/ceralive-portal.conf" ] && [ -e "${DNSDIR}/unrelated.conf" ] &&
    pass "unit shutdown removes only the portal DNS capture" || fail "unit shutdown removes only the portal DNS capture"
  [ -e "$(state_file portal-active)" ] && [ -e "$(state_file force-portal)" ] && ! called "nmcli connection delete ceralive-ap" &&
    pass "unit shutdown retains the AP profile and flags" || fail "unit shutdown retains the AP profile and flags"

  reset_state
  seed_stop_cleanup
  STUB_SYSTEM_STATE=stopping STUB_REJECT_ASYNC=1 bash "${PROVISION}" "${stop_verb}" >/dev/null 2>&1 &&
    both_portal_stops_queued && called 'job rejected async stop' &&
    pass "unit shutdown tolerates a rejected stop request" || fail "unit shutdown tolerates a rejected stop request"
  check_stop_cleanup "unit shutdown after a rejected stop request"
  [ ! -s "${INVALID_JOB_LOG}" ] && pass "all systemctl requests were classified" || fail "all systemctl requests were classified"
}

check_provision_stop_mutations() {
  local mutation copy root unit script witness request log dropins
  for mutation in timeout retain quiet_start quiet_stop async_start drop_in stop_post default_dependencies; do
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
    if ( RUNTIME="${root}/runtime"; PROVISION="${script}"; SANDBOX="${copy}"; FAILED=0
         export CALL_LOG="${copy}/calls.log" INVALID_JOB_LOG="${copy}/invalid-jobs"
         STATE="${copy}/state"; DNSDIR="${copy}/dns"
         export CERALIVE_PROVISION_STATE_DIR="${STATE}" CERALIVE_DNSMASQ_SHARED_DIR="${DNSDIR}"
         check_provision_stop
         exit "${FAILED}"
       ) >"${log}" 2>&1 || ! grep -qxF "  FAIL  ${witness}" "${log}"; then
      printf 'See the mismatch for %s: expected "%s"\n' "${mutation}" "${witness}" >&2
      fail "mutation rejected for the expected reason: ${mutation}"
    else
      pass "mutation rejected for the expected reason: ${mutation}"
    fi
  done
}
