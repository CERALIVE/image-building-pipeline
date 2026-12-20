#!/usr/bin/env bash
#
# provision-portal.test.sh — offline proof harness for the first-boot WiFi provisioning
# captive portal (Task 14). Pure static/offline: it stubs nmcli / ip / systemctl /
# systemd-run / timeout / logger in a throwaway PATH and drives the REAL committed
# scripts (ceralive-provision.sh + ceralive-portal.sh) through every provisioning path,
# asserting on the recorded stub calls and the on-disk state.
#
# It proves, without a radio or a running systemd manager, the four MAC6 end-state conditions and the
# failure/timeout paths the task requires:
#   (a) AP mode disabled            — ceralive-ap profile deleted
#   (b) device joined target        — nmcli connection up <user-con> attempted + verified
#   (c) portal no longer reachable  — ceralive-portal.socket stopped (port 80 freed)
#   (d) CeraUI reachable on new IP   — ceralive.service (re)started
#   + wrong-passphrase retry path returns to AP mode
#   + hard-timeout path returns to AP mode (never headless-dead)
#
# Run: tests/provision-portal.test.sh   (also gated via tests/postinst-wiring.bats)
#
# shellcheck shell=bash

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME="$(cd "${HERE}/../mkosi/runtime" && pwd)"
PROVISION="${RUNTIME}/ceralive-provision.sh"
PORTAL="${RUNTIME}/ceralive-portal.sh"

FAILED=0
pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAILED=1; }

# ---- sandbox + stubs ---------------------------------------------------------
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/provision-portal.XXXXXX")"
trap 'rm -rf "${SANDBOX}"' EXIT
BIN="${SANDBOX}/bin"; STATE="${SANDBOX}/state"; DNSDIR="${SANDBOX}/dnsmasq-shared.d"
CALL_LOG="${SANDBOX}/calls.log"; SCAN_SRC="${SANDBOX}/scan-src.txt"
MACHINE_ID="${SANDBOX}/machine-id"
HOSTNAME_FILE="${SANDBOX}/hostname"; HOST_INDEX_FILE="${SANDBOX}/host-index"
mkdir -p "${BIN}" "${STATE}"
printf 'HomeNet\nCafe Wifi\nNeighbour\n' >"${SCAN_SRC}"
printf 'deadbeefcafef00d\n' >"${MACHINE_ID}"

make_stub() { local p="${BIN}/$1"; shift; printf '%s\n' '#!/usr/bin/env bash' "$@" >"${p}"; chmod +x "${p}"; }

# nmcli: records every call; returns programmed data/exit codes. The AP profile ALWAYS
# comes up (so a re-arm during the failure path succeeds); only the USER connection's
# `connection up` exit code is programmable (STUB_USER_UP_RC).
make_stub nmcli \
  'echo "nmcli $*" >>"$CALL_LOG"' \
  '{ printf "argv nmcli"; printf " %q" "$@"; printf "\n"; } >>"$CALL_LOG"' \
  'source "$RECOVERY_FIXTURE"; stub_fault nmcli "$@" || exit 1; recovery_nm "$@"' \
  'args="$*"' \
  'case "$args" in' \
  '  *"dev wifi list"*) [ -n "${STUB_SCAN_FILE:-}" ] && cat "$STUB_SCAN_FILE"; exit 0 ;;' \
  '  *"-t -f UUID,TYPE,NAME connection show"*) [ -n "${STUB_UUIDS_FILE:-}" ] && cat "$STUB_UUIDS_FILE"; exit 0 ;;' \
  '  *"-t -f UUID,TYPE connection show"*) [ -z "${STUB_PROFILE_ROWS:-}" ] || printf "%s\n" "$STUB_PROFILE_ROWS"; exit "${STUB_PROFILE_RC:-0}" ;;' \
  '  *"-g connection.id connection show uuid"*) printf "ceralive-wifi\n"; exit 0 ;;' \
  '  *"-g connection.interface-name connection show uuid"*) printf "%s\n" "${STUB_PIN-wlan0}"; exit 0 ;;' \
  '  *"-g 802-11-wireless.mac-address connection show uuid"*) printf "%s\n" "${STUB_MAC-}"; exit 0 ;;' \
  '  *"-g 802-11-wireless.mode connection show uuid"*) printf "infrastructure\n"; exit 0 ;;' \
  '  *"-g 802-11-wireless.bssid connection show uuid"*) printf "%s\n" "${STUB_BSSID-}"; exit 0 ;;' \
  '  *"-g 802-11-wireless-security.key-mgmt connection show uuid"*) printf "%s\n" "${STUB_KEY-wpa-psk}"; exit "${STUB_KEY_RC:-0}" ;;' \
  '  *"-f CONNECTIVITY general status"*) printf "%s\n" "${STUB_CONNECTIVITY:-full}"; exit 0 ;;' \
  '  *"802-11-wireless.ssid connection show"*) printf "%s\n" "${STUB_CON_SSID:-HomeNet}"; exit 0 ;;' \
  '  *"-f NAME,TYPE connection show"*) [ -n "${STUB_PROFILES_FILE:-}" ] && cat "$STUB_PROFILES_FILE"; exit 0 ;;' \
  'esac' \
  'exit 0'

make_stub ip \
  'echo "ip $*" >>"$CALL_LOG"' \
  'case "$*" in' \
  '  "-o -4 address show dev "* ) [[ "${STUB_STATION_ADDR4:-yes}" == yes && -f "$FIXTURE_NM/station-$6" ]] && echo "4: $6 inet 10.0.0.2/24 scope global $6"; exit 0 ;;' \
  '  "-o -6 address show dev "* ) [[ "${STUB_STATION_ADDR6:-no}" == yes && -f "$FIXTURE_NM/station-$6" ]] && echo "4: $6 inet6 2001:db8::2/64 scope global"; exit 0 ;;' \
  'esac' \
  '[ -n "${STUB_DEFAULT_ROUTE:-}" ] && echo "default via 10.0.0.1"; exit 0'

# Queue the detached worker without executing it on the request's stdin/stdout.
make_stub systemd-run \
  'echo "systemd-run $*" >>"$CALL_LOG"' \
  '[[ "${STUB_QUEUE_RC:-0}" == 0 ]] || exit "$STUB_QUEUE_RC"' \
  'description=""' \
  'printf "Unit options: %s\n" "$*" >"$FIXTURE_JOBS/manager"' \
  'while [[ "${1:-}" == --* ]]; do' \
  '  case "$1" in' \
  '    --description=*) description="${1#--description=}" ;;' \
  '    --setenv=*) printf "Environment=%s\n" "${1#--setenv=}" >>"$FIXTURE_JOBS/manager" ;;' \
  '    --property=ExecStopPost=*) printf "%s\n" "${1#--property=ExecStopPost=}" >"$FIXTURE_JOBS/worker-stop-post" ;;' \
  '    --property=OnFailure=*) printf "%s\n" "${1#--property=OnFailure=}" >"$FIXTURE_JOBS/worker-on-failure" ;;' \
  '  esac' \
  '  shift' \
  'done' \
  'printf "Started %s.\nExecStart=%s\n" "${description:-$*}" "$*" >>"$FIXTURE_JOBS/manager"' \
  'printf "%s\0" "$@" >"$FIXTURE_JOBS/queued-worker"'

# timeout: records, then either simulates a hard timeout (STUB_TIMEOUT_RC) or execs the
# wrapped command (dropping the duration arg) so the nmcli stub decides success/failure.
make_stub timeout \
  'echo "timeout $*" >>"$CALL_LOG"' \
  '{ printf "argv timeout"; printf " %q" "$@"; printf "\n"; } >>"$CALL_LOG"' \
  'if [[ -n "${STUB_TIMEOUT_RC:-}" && ( "$1" == 5 || ( "$1" == --kill-after=1 && "$2" == 5 ) ||' \
  '    " $* " == *" connection up uuid "*" ifname "* ) && " $* " != *" connection delete uuid "* ]]; then exit "$STUB_TIMEOUT_RC"; fi' \
  'if [[ "${STUB_WORKER_CLOCK:-}" == 1 && "$1" == --signal=KILL ]]; then' \
  '  limit="$2"; read -r time _ <"$CERALIVE_UPTIME_FILE"; now="${time%%.*}"' \
  '  cost=0' \
  '  case "${*:3}" in' \
  '    *"connection up uuid "*" ifname "*) cost=60 ;;' \
  '    *"connection up uuid "*) cost=12 ;;' \
  '    *" start ceralive-portal.socket")' \
  '      if [[ "$(<"$FIXTURE_NM/ap-active")" == wlxUSB ]]; then cost=7; fi ;;' \
  '  esac' \
  '  if (( now >= 178 )); then cost="$limit"; fi' \
  '  if (( cost > limit )); then' \
  '    printf "%s.00 0.00\n" "$((now+limit))" >"$CERALIVE_UPTIME_FILE"' \
  '    printf "%s\n" "${*:3}" >"$FIXTURE_JOBS/timed-out-command"; exit 137' \
  '  fi' \
  '  printf "%s.00 0.00\n" "$((now+cost))" >"$CERALIVE_UPTIME_FILE"' \
  'fi' \
  'while [ "${1#-}" != "$1" ]; do shift; done' \
  'shift; exec "$@"'

make_stub logger 'printf "%s\n" "$*" >>"${STUB_LOG_FILE:-/dev/null}"; exit 0'
make_stub mv \
  'if [[ -n "${STUB_FAIL_INTENT_RENAME:-}" && "${!#}" == "$STUB_FAIL_INTENT_RENAME" ]]; then' \
  '  count=0; if [[ -f "$FIXTURE_JOBS/renames" ]]; then count="$(<"$FIXTURE_JOBS/renames")"; fi' \
  '  printf "%s\n" "$((++count))" >"$FIXTURE_JOBS/renames"' \
  '  if [[ "$count" == "${STUB_FAIL_AT:-1}" ]]; then : >"$FIXTURE_JOBS/refused"; exit 1; fi' \
  'fi' \
  'exec /usr/bin/mv "$@"'
# Passes through; STUB_FLOCK_SIGNAL announces a wait for the session lock.
make_stub flock \
  'if [[ -n "${STUB_PAUSE_LOCK:-}" && "$(readlink "/proc/$$/fd/${!#}")" == */"$STUB_PAUSE_LOCK" ]] &&
      mkdir "$FIXTURE_JOBS/paused-$STUB_RESUME_FD" 2>/dev/null; then' \
  '  if [[ "${STUB_HOLD_LOCK:-}" == yes ]]; then /usr/bin/flock "$@" || exit 1; fi' \
  '  printf "ready\n" >&"$STUB_READY_FD"' \
  '  read -r -t 15 -u "$STUB_RESUME_FD" _ || exit 1' \
  '  if [[ "${STUB_HOLD_LOCK:-}" == yes ]]; then exit 0; fi' \
  'fi' \
  'if [[ -n "${STUB_STOP_BEFORE_SESSION:-}" && -f "$CERALIVE_PROVISION_STATE_DIR/teardown-requested" &&
        "$(readlink "/proc/$$/fd/${!#}")" == */portal-active.lock && ! -e "$FIXTURE_JOBS/early-stop" ]]; then' \
  '  verb="$STUB_STOP_BEFORE_SESSION"; unset STUB_STOP_BEFORE_SESSION' \
  '  bash "$CERALIVE_PROVISION_BIN" "$verb" >/dev/null || exit 1' \
  '  cp "$INTENT_RECORD" "$FIXTURE_JOBS/early-stop" || exit 1' \
  '  cp "$CALL_LOG" "$FIXTURE_JOBS/after-stop" || exit 1' \
  'fi' \
  'if [[ -n "${STUB_FLOCK_SIGNAL:-}" && "$(readlink "/proc/$$/fd/${!#}")" == */portal-active.lock ]]; then' \
  '  printf "waiting\n" >"$STUB_FLOCK_SIGNAL"' \
  'fi' \
  'exec /usr/bin/flock "$@"'
make_stub sleep \
  'if [[ "${STUB_UPLINK_AT_DEADLINE:-}" == 1 && "$1" == 1 ]]; then : >"$FIXTURE_NM/uplink"; fi' \
  'if [[ -n "${STUB_SLEEP_CLOCK:-}" ]]; then' \
  '  read -r t _ <"$CERALIVE_UPTIME_FILE"; printf "%s.00 0.00\n" "$(( ${t%%.*} + $1 ))" >"$CERALIVE_UPTIME_FILE"' \
  'fi' \
  'exit 0'
make_stub hostname 'printf "%s\n" "${STUB_RUNTIME_HOSTNAME:-factory-seed}"'
make_stub busctl \
  'case "$*" in' \
  '  *GetState) printf '"'"'i %s\n'"'"' "${STUB_AVAHI_STATE:-2}" ;;' \
  '  *GetHostName) printf '"'"'s "%s"\n'"'"' "${STUB_AVAHI_HOSTNAME:-factory-seed}" ;;' \
  '  *) exit 2 ;;' \
  'esac'

# The selected radio is deliberately not wlan0: nothing may depend on that name.
BOOT_ID="11345553-0976-4a3d-98a4-d97731060018"
SUBMISSION=81299ffe-2308-433f-8eda-96926cf5e97a
export SUBMISSION
printf '%s\n' "${BOOT_ID}" >"${SANDBOX}/boot-id"
printf '%s\n' "${SUBMISSION}" >"${SANDBOX}/submission-id"
DROPIN="${SANDBOX}/socket.d/10-bind.conf"

export PATH="${BIN}:${PATH}"
export CERALIVE_WIFI_SELECT="${BIN}/wifi-select" BOOT_ID_FILE="${SANDBOX}/boot-id"
export CERALIVE_UUID_FILE="${SANDBOX}/submission-id" SYSFS_NET="${SANDBOX}/net"
export CERALIVE_PORTAL_SOCKET_DROPIN="${DROPIN}"
export CERALIVE_PROVISION_ACTIVE_FLAG="${STATE}/portal-active"
export NMCLI="${BIN}/nmcli" IP_BIN="${BIN}/ip" SYSTEMCTL="${BIN}/systemctl"
export SYSTEMD_RUN="${BIN}/systemd-run" TIMEOUT_BIN="${BIN}/timeout"
export CERALIVE_BUSCTL="${BIN}/busctl" CERALIVE_TIMEOUT="${BIN}/timeout"
export CERALIVE_MACHINE_ID_FILE="${MACHINE_ID}"
export CERALIVE_PROVISION_STATE_DIR="${STATE}"
export INTENT_RECORD="${STATE}/intent/record"
export CERALIVE_DNSMASQ_SHARED_DIR="${DNSDIR}"
export CERALIVE_PROVISION_BIN="${PROVISION}"
export CERALIVE_HOSTNAME_FILE="${HOSTNAME_FILE}"
export CERALIVE_HOSTNAME_INDEX_FILE="${HOST_INDEX_FILE}"
export CERALIVE_HOSTNAME_BIN="${BIN}/hostname"
export CERALIVE_CONNECT_FLUSH_DELAY=0
export CALL_LOG STUB_SCAN_FILE="${SCAN_SRC}" FIXTURE_NM="${SANDBOX}/nm" FIXTURE_JOBS="${SANDBOX}/jobs"
export RECOVERY_FIXTURE="${HERE}/lib/provision-recovery.sh"
export CERALIVE_UPTIME_FILE="${SANDBOX}/uptime"

reset_state() {
  rm -rf "${STATE}" "${DNSDIR}" "${FIXTURE_NM}" "${FIXTURE_JOBS}" "${SYSFS_NET}"
  rm -f "${DROPIN}"
  mkdir -p "${STATE}" "${FIXTURE_NM}" "${FIXTURE_JOBS}" "${SYSFS_NET}" "${SANDBOX}/phys"
  : >"${CALL_LOG}"
  : >"${FIXTURE_JOBS}/ceralive.service"
  printf '100.00 100.00\n' >"${CERALIVE_UPTIME_FILE}"
  seed_recovery_radios
}
called()     { grep -qF -- "$1" "${CALL_LOG}"; }
state_file() { printf '%s/%s' "${STATE}" "$1"; }

# shellcheck source=tests/lib/provision-stop.sh
source "${HERE}/lib/provision-stop.sh" || exit 1
# shellcheck source=tests/lib/provision-units.sh
source "${HERE}/lib/provision-units.sh" || exit 1
# shellcheck source=tests/lib/provision-recovery.sh
source "${HERE}/lib/provision-recovery.sh" || exit 1
stub_recovery_radios
stub_provision_jobs

# ===========================================================================
echo "== Scenario A: portal bring-up (port-80 handoff START side) =="
reset_state
: >"$(state_file force-portal)"          # force trigger → skip the 75s grace wait
env STUB_PROFILES_FILE=/dev/null bash "${PROVISION}" start >/dev/null 2>&1
called "nmcli -g SSID dev wifi list"              && pass "scan performed before AP up" || fail "scan performed before AP up"
[ -s "$(state_file scan.txt)" ]                   && pass "scan cached for the portal"   || fail "scan cached for the portal"
[ -f "${DNSDIR}/ceralive-portal.conf" ]           && pass "DNS capture written"          || fail "DNS capture written"
grep -qF 'address=/#/192.168.42.1' "${DNSDIR}/ceralive-portal.conf" && pass "DNS wildcard to gateway" || fail "DNS wildcard to gateway"
portal_on wlP2p33s0                              && pass "AP profile activated"         || fail "AP profile activated"
called "job blocking stop ceralive.service"       && pass "CeraUI stopped (frees port 80)" || fail "CeraUI stopped (frees port 80)"
called "job blocking start ceralive-portal.socket" && pass "portal socket started on 80"  || fail "portal socket started on 80"
[ -f "$(state_file portal-active)" ]              && pass "portal-active marker written" || fail "portal-active marker written"

# ===========================================================================
echo "== Scenario B: GET serves the form with scanned SSIDs =="
reset_state
printf 'HomeNet\nCafe Wifi\nNeighbour\n' >"$(state_file scan.txt)"
printf 'ssid=CeraLive-Setup-f00d\ngateway=192.168.42.1\n' >"$(state_file portal-active)"
GET_OUT="$(printf 'GET / HTTP/1.1\r\nHost: x\r\n\r\n' | CERALIVE_PORTAL_MARK_SVG="${RUNTIME}/brand/ceralive-mark-small-dark.svg" bash "${PORTAL}" serve 2>/dev/null)"
grep -qF '<form method="POST"' <<<"${GET_OUT}"   && pass "serves an HTML form"          || fail "serves an HTML form"
grep -qF 'name="ssid"'         <<<"${GET_OUT}"   && pass "form has an SSID field"        || fail "form has an SSID field"
grep -qF 'name="psk"'          <<<"${GET_OUT}"   && pass "form has a passphrase field"   || fail "form has a passphrase field"
grep -qF '<option value="HomeNet">' <<<"${GET_OUT}" && pass "SSID list populated from scan" || fail "SSID list populated from scan"
grep -qF 'Cafe Wifi'           <<<"${GET_OUT}"   && pass "SSID with a space rendered"    || fail "SSID with a space rendered"
grep -qiF '200 OK'             <<<"${GET_OUT}"   && pass "responds 200 OK"               || fail "responds 200 OK"
grep -qF 'data:image/svg+xml;base64,' <<<"${GET_OUT}" && pass "embeds the brand mark" || fail "embeds the brand mark"
MARK_PAYLOAD="$(sed -n 's/.*src="data:image\/svg+xml;base64,\([^"]*\)".*/\1/p' <<<"${GET_OUT}")"
MARK_SHA="$(sha256sum "${RUNTIME}/brand/ceralive-mark-small-dark.svg")"
DECODED_SHA="$(printf '%s' "${MARK_PAYLOAD}" | base64 --decode | sha256sum)"
[ "${MARK_SHA%% *}" = "${DECODED_SHA%% *}" ] && pass "embedded mark matches the vendored sha256" || fail "embedded mark matches the vendored sha256"
for old_hex in '#0b1220' '#121a2b' '#243049' '#3b82f6' '#0d1526' '#2b3a57' '#9fb0c8' '#7c8aa3'; do
  ! grep -qiF "${old_hex}" <<<"${GET_OUT}" && pass "retired color ${old_hex} absent" || fail "retired color ${old_hex} absent"
done

# ===========================================================================
echo "== Scenario B2: missing artwork still serves the setup form =="
MISSING_OUT="$(printf 'GET / HTTP/1.1\r\nHost: x\r\n\r\n' | CERALIVE_PORTAL_MARK_SVG=/nonexistent bash "${PORTAL}" serve 2>/dev/null)"
grep -qF '<form method="POST"' <<<"${MISSING_OUT}" && pass "missing mark keeps the form" || fail "missing mark keeps the form"
grep -qF '200 OK' <<<"${MISSING_OUT}" && pass "missing mark keeps HTTP 200" || fail "missing mark keeps HTTP 200"
! grep -qF '<img' <<<"${MISSING_OUT}" && pass "missing mark emits no image" || fail "missing mark emits no image"

# ===========================================================================
echo "== Scenario C: POST writes the NM profile + triggers the detached handoff =="
reset_state
setup_recovery_ap
printf '2\n' >"${HOST_INDEX_FILE}"
printf 'ceralive2\n' >"${HOSTNAME_FILE}"
export STUB_RUNTIME_HOSTNAME=ceralive2
export STUB_AVAHI_HOSTNAME=ceralive2
POST_OUT="$(printf 'POST / HTTP/1.1\r\nContent-Length: 28\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nssid=HomeNet&psk=hunter2pass' | bash "${PORTAL}" serve 2>/dev/null)"
called "nmcli connection add type wifi con-name ceralive-wifi" && pass "writes NM profile for the user network" || fail "writes NM profile for the user network"
called "con-name ceralive-wifi ifname * ssid HomeNet"  && pass "user network is not tied to a radio name" || fail "user network is not tied to a radio name"
called "wifi-sec.psk hunter2pass"                && pass "passphrase handed to NM only (not a file)" || fail "passphrase handed to NM only"
called "systemd-run"                             && pass "detached worker launched"     || fail "detached worker launched"
mapfile -d '' -t queued <"${FIXTURE_JOBS}/queued-worker"
handoff="${STATE}/${queued[2]}"
[[ "${queued[0]}" == "${PROVISION}" && "${queued[1]}" == connect && "${#queued[@]}" == 3 &&
   -f "${handoff}" && "$(stat -c %a "${handoff}")" == 600 &&
   "$(<"${handoff}")" == "${SUBMISSION} $(<"${FIXTURE_NM}/ap-uuid")" ]] &&
  pass "handoff identifies both submission and setup instance" || fail "handoff identifies both submission and setup instance"
grep -qxF 'Started CeraLive Wi-Fi setup.' "${FIXTURE_JOBS}/manager" &&
  pass "fixed manager description" || fail "fixed manager description"
printf '%s\n' 69303e4c-1f04-4bfb-9355-fc3817aad90c >"${CERALIVE_UUID_FILE}"
STUB_QUEUE_RC=1 recovery_post >/dev/null
receipts=("${STATE}"/handoff.*)
[[ "${#receipts[@]}" == 1 && "${receipts[0]}" == "${handoff}" && -f "${handoff}" ]] &&
  pass "queue rejection preserves only the first receipt" || fail "queue rejection preserves only the first receipt"
run_worker_stop_post >/dev/null && [[ ! -e "${handoff}" && ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
  pass "hook removes unstarted submission and handoff" || fail "hook removes unstarted submission and handoff"
SETTLE_UNIT="$(unit_setting ceralive-provision.service OnFailure)"
[[ -n "${SETTLE_UNIT}" && "$(cat "${FIXTURE_JOBS}/worker-on-failure" 2>/dev/null)" == "${SETTLE_UNIT}" ]] &&
  called "--property=OnFailureJobMode=fail" &&
  pass "a failed worker starts the settle service without displacing shutdown" ||
  fail "a failed worker starts the settle service without displacing shutdown"
grep -qiF 'Connecting' <<<"${POST_OUT}"          && pass "browser gets a connecting page" || fail "browser gets a connecting page"
grep -qF '<b>ceralive2.local</b>' <<<"${POST_OUT}" && pass "connecting page uses the committed collision name" || fail "connecting page uses the committed collision name"
! grep -qF 'selected deterministic address' <<<"${POST_OUT}" && pass "committed collision name does not fall back to deterministic guidance" || fail "committed collision name does not fall back to deterministic guidance"
export STUB_RUNTIME_HOSTNAME=ceralive2
export STUB_AVAHI_HOSTNAME=ceralive-2
printf '%s\n' 8fddbbed-f917-4877-bbb0-1e4488bf66ad >"${CERALIVE_UUID_FILE}"
STALE_AVAHI_OUT="$(printf 'POST / HTTP/1.1\r\nContent-Length: 28\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nssid=HomeNet&psk=hunter2pass' | bash "${PORTAL}" serve 2>/dev/null)"
grep -qF 'selected deterministic address' <<<"${STALE_AVAHI_OUT}" && pass "stale Avahi publication gets deterministic fallback guidance" || fail "stale Avahi publication gets deterministic fallback guidance"
export STUB_AVAHI_HOSTNAME=ceralive2
export STUB_AVAHI_STATE=1
printf '%s\n' 8732583e-c6cb-476f-95ca-6b315dba3c16 >"${CERALIVE_UUID_FILE}"
REGISTERING_AVAHI_OUT="$(printf 'POST / HTTP/1.1\r\nContent-Length: 28\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nssid=HomeNet&psk=hunter2pass' | bash "${PORTAL}" serve 2>/dev/null)"
grep -qF 'selected deterministic address' <<<"${REGISTERING_AVAHI_OUT}" && pass "registering Avahi publication gets deterministic fallback guidance" || fail "registering Avahi publication gets deterministic fallback guidance"
export STUB_AVAHI_STATE=2
export STUB_RUNTIME_HOSTNAME=factory-seed
export STUB_AVAHI_HOSTNAME=ceralive2
printf '%s\n' 30bd2ea3-5ceb-4030-a977-24c112333075 >"${CERALIVE_UUID_FILE}"
UNCOMMITTED_OUT="$(printf 'POST / HTTP/1.1\r\nContent-Length: 28\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nssid=HomeNet&psk=hunter2pass' | bash "${PORTAL}" serve 2>/dev/null)"
grep -qF 'selected deterministic address' <<<"${UNCOMMITTED_OUT}" && pass "in-flight identity gets deterministic fallback guidance" || fail "in-flight identity gets deterministic fallback guidance"
# credentials must NOT be persisted anywhere but NM (no temp/state file holds the psk)
! grep -rqF 'hunter2pass' "${STATE}" 2>/dev/null && pass "no credential written to /data state" || fail "no credential written to /data state"
printf '%s\n' "${SUBMISSION}" >"${CERALIVE_UUID_FILE}"

# ===========================================================================
echo "== Scenario C2: nmcli output never reaches the client socket =="
# stdout is the client socket under Accept=yes; nmcli prints a success line on add.
NM_LOG="${SANDBOX}/portal-log.txt"
for form in 'ssid=HomeNet&psk=hunter2pass' 'ssid=OpenCafe'; do
  reset_state
  setup_recovery_ap
  : >"${CALL_LOG}"
  : >"${NM_LOG}"
  OUT="$(printf 'POST / HTTP/1.1\r\nContent-Length: %s\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n%s' "${#form}" "${form}" | STUB_LOG_FILE="${NM_LOG}" bash "${PORTAL}" serve 2>>"${NM_LOG}")"
  ! grep -qE 'HomeNet|OpenCafe|hunter2pass' "${NM_LOG}" && ! grep -qF 'hunter2pass' <<<"${OUT}" &&
    pass "private save diagnostics (${form%%&*})" || fail "private save diagnostics (${form%%&*})"
  [[ "${OUT}" == $'HTTP/1.0 200 OK\r\n'* ]]      && pass "response starts with HTTP/ (${form%%&*})" || fail "response starts with HTTP/ (${form%%&*})"
  grep -qF '<h1>Connecting to ' <<<"${OUT}" && called "systemd-run" && pass "connecting page and handoff (${form%%&*})" || fail "connecting page and handoff (${form%%&*})"
  ! grep -qF 'successfully added' <<<"${OUT}"    && pass "nmcli stdout kept out of the response (${form%%&*})" || fail "nmcli stdout kept out of the response (${form%%&*})"
done
reset_state
setup_recovery_ap
: >"${NM_LOG}"; : >"${CALL_LOG}"
OUT="$(printf 'POST / HTTP/1.1\r\nContent-Length: 28\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nssid=HomeNet&psk=hunter2pass' | env STUB_ADD_RC=2 STUB_LOG_FILE="${NM_LOG}" bash "${PORTAL}" serve 2>>"${NM_LOG}")"
[[ "${OUT}" == $'HTTP/1.0 200 OK\r\n'* ]]        && pass "failed add still answers with HTTP/" || fail "failed add still answers with HTTP/"
grep -qF 'Could not save' <<<"${OUT}"            && pass "failed add shows the retry page" || fail "failed add shows the retry page"
! grep -qF 'Error:' <<<"${OUT}"                  && pass "nmcli error kept out of the response" || fail "nmcli error kept out of the response"
grep -qxF -- '-t ceralive-portal -- nmcli connection add failed (rc=2)' "${NM_LOG}" && pass "nmcli failure status logged" || fail "nmcli failure status logged"
! grep -qE 'HomeNet|hunter2pass|Error: failed to modify' "${NM_LOG}" && ! grep -qF 'hunter2pass' <<<"${OUT}" &&
  pass "no password or raw error in diagnostics or response" || fail "no password or raw error in diagnostics or response"
! called "systemd-run"                           && pass "no handoff after a failed add" || fail "no handoff after a failed add"

echo "== Scenario C3: detached join diagnostics stay private =="
seed_legacy_state() {
  reset_state
  chmod 0755 "${STATE}"
  printf 'Neighbour\n' >"${STATE}/scan.txt"
  printf 'ssid=OldTarget\n' >"${STATE}/last-error"
  printf 'ssid=OldSetup\n' >"${STATE}/portal-active"
  chmod 0644 "${STATE}"/{scan.txt,last-error,portal-active}
}

check_private_state() {
  local path mode expected
  for path in "${STATE}" "${STATE}"/{scan.txt,last-error,portal-active} "${@:2}"; do
    expected=600
    if [[ "${path}" == "${STATE}" ]]; then expected=700; fi
    mode="$(stat -c %a "${path}")"
    [[ "${mode}" == "${expected}" ]] && pass "$1: private ${path#"${SANDBOX}/"}" ||
      fail "$1: ${path#"${SANDBOX}/"} mode ${mode}, expected ${expected}"
  done
}

seed_legacy_state
CERALIVE_PROVISION_ACTIVE_FLAG="${SANDBOX}/connected/portal-active" STUB_CONNECTIVITY=full \
  bash "${PROVISION}" start >/dev/null && called 'CONNECTIVITY general status' &&
  ! called 'dev wifi list' && ! called 'start ceralive-portal.socket' &&
  pass "connected upgrade skips setup" || fail "connected upgrade skips setup"
check_private_state connected

reset_state
install -m 0644 "${SCAN_SRC}" "${SANDBOX}/unrelated"
ln -s "${SANDBOX}/unrelated" "${STATE}/last-error"
setup_recovery_ap && [[ "$(stat -c %a "${SANDBOX}/unrelated")" == 644 ]] &&
  pass "repair does not chmod a symlink target" || fail "repair does not chmod a symlink target"

for outcome in success failure lost timeout absent different switched; do
  seed_legacy_state
  export CERALIVE_PROVISION_ACTIVE_FLAG="${SANDBOX}/run-${outcome}/portal-active"
  ssid="PrivateNet-333-${outcome}"
  psk="PrivateKey-333-${outcome}"
  form="ssid=${ssid}&psk=${psk}"
  : >"$(state_file force-portal)"
  : >"${NM_LOG}"
  STUB_LOG_FILE="${NM_LOG}" bash "${PROVISION}" start >>"${NM_LOG}" 2>&1
  check_private_state "portal start (${outcome})" "${CERALIVE_PROVISION_ACTIVE_FLAG}"
  ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
  OUT="$(printf 'POST / HTTP/1.1\r\nContent-Length: %s\r\n\r\n%s' "${#form}" "${form}" |
    env SHELLOPTS=xtrace CERALIVE_USER_CON_NAME="${ssid}" STUB_LOG_FILE="${NM_LOG}" bash "${PORTAL}" serve 2>>"${NM_LOG}")"
  up_rc=0 expected=0
  if [[ "${outcome}" == failure ]]; then up_rc=4 expected=1; fi
  if [[ "${outcome}" == @(absent|different|switched) ]]; then expected=1; fi
  : >"${SANDBOX}/worker-journal"
  run_queued_worker SHELLOPTS=xtrace STUB_USER_UP_RC="${up_rc}" STUB_CONNECTIVITY=none STUB_SAVE="${outcome}" \
    STUB_PROFILE_DIAGNOSTIC="${ssid} ${psk} ${SUBMISSION}" STUB_LOG_FILE="${SANDBOX}/worker-journal" \
    >"${SANDBOX}/worker-out" 2>"${SANDBOX}/worker-err"
  rc=$?
  if [[ "${rc}" != "${expected}" || "${OUT}" != *"Connecting to ${ssid}"* || "${OUT}" == *"${psk}"* ||
        ! -s "${SANDBOX}/worker-journal" || ! -s "${SANDBOX}/worker-out" ]] ||
    ! called "wifi-sec.psk ${psk}" || ! called "connection up uuid ${SUBMISSION} ifname"; then
    fail "exercise detached join (${outcome})"
  fi
  if [[ "${outcome}" == @(absent|different|switched) ]]; then
    called "connection modify uuid ${SUBMISSION} connection.autoconnect yes" &&
      [[ -f "${STATE}/force-portal" && "$(<"${STATE}/last-error")" == "ssid=${ssid}"$'\nreason=auth_or_timeout' ]] &&
      setup_closed && pass "unconfirmed save keeps forced setup (${outcome})" ||
      fail "unconfirmed save keeps forced setup (${outcome})"
  elif [[ "${outcome}" == @(lost|timeout) ]]; then
    [[ ! -e "${STATE}/force-portal" && ! -e "${STATE}/last-error" &&
       ! -e "${CERALIVE_PROVISION_ACTIVE_FLAG}" &&
       "$(<"${FIXTURE_NM}/${SUBMISSION}")" == "${ssid}"$'\n*\nyes\nyes' &&
       "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${SUBMISSION}" ]] && setup_closed &&
      pass "saved join clears forced setup (${outcome})" || fail "saved join clears forced setup (${outcome})"
    STUB_LOG_FILE="${NM_LOG}" run_worker_hooks && STUB_LOG_FILE="${NM_LOG}" run_settle_service ||
      fail "settle saved join (${outcome})"
    : >"${CALL_LOG}"
    STUB_LOG_FILE="${NM_LOG}" STUB_RADIOS="${USB_ROW}" STUB_CONNECTIVITY=full \
      bash "${PROVISION}" start >>"${NM_LOG}" 2>&1 && setup_closed &&
      ! called 'stop ceralive.service' && ! called 'start ceralive-portal.socket' &&
      ! called 'connection add type wifi' &&
      pass "connected restart keeps CeraUI without setup (${outcome})" ||
      fail "connected restart keeps CeraUI without setup (${outcome})"
  fi
  # The socket response intentionally names the target once in the heading.
  printf '%s\n' "${OUT/Connecting to "${ssid}"/}" >"${SANDBOX}/response"
  for sink in "${NM_LOG}" "${SANDBOX}"/worker-{out,err,journal} "${SANDBOX}/response" "${FIXTURE_JOBS}/manager"; do
    grep -qF -e "${ssid}" -e "${psk}" -e 'CeraLive-Setup-f00d' -e 'ceralive-setup' \
      -e "${SUBMISSION}" -e "${ap_uuid}" -e "${SAME_NAME_STATION}" -e OtherNetwork "${sink}"
    [[ $? == 1 ]] && pass "private ${sink##*/} (${outcome})" || fail "private ${sink##*/} (${outcome})"
  done
  [[ "$(stat -c %a "${STATE}/scan.txt")" == 600 ]] &&
    pass "private scan cache (${outcome})" || fail "private scan cache (${outcome})"
  if [[ "${outcome}" == failure ]]; then
    check_private_state "failed join" "${CERALIVE_PROVISION_ACTIVE_FLAG}"
    [[ "$(stat -c %a "${STATE}/last-error")" == 600 ]] && grep -qxF "ssid=${ssid}" "${STATE}/last-error" &&
      pass "private retry banner" || fail "private retry banner"
  fi
done
export CERALIVE_PROVISION_ACTIVE_FLAG="${STATE}/portal-active"

echo "== Direct teardown: a newer stop owns the session =="
check_restart_orderings
check_reader_retries
check_intent_storage
check_intent_pairs
for verb in stop shutdown; do
  reset_state
  setup_recovery_ap
  : >"${CALL_LOG}"
  STUB_STOP_BEFORE_SESSION="${verb}" bash "${PROVISION}" teardown >/dev/null &&
    [[ "$(head -n1 "${FIXTURE_JOBS}/early-stop")" == "${verb}" &&
       -e "${STATE}/force-portal" && -e "${STATE}/teardown-requested" &&
       -f "${FIXTURE_NM}/ap-profile" && ! -e "${FIXTURE_NM}/ap-active" &&
       ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] &&
    cmp -s "${FIXTURE_JOBS}/early-stop" "${INTENT_RECORD}" &&
    cmp -s "${FIXTURE_JOBS}/after-stop" "${CALL_LOG}" &&
    pass "completed ${verb} supersedes a pending teardown" ||
    fail "completed ${verb} supersedes a pending teardown"

  reset_state
  setup_recovery_ap && bash "${PROVISION}" "${verb}" >/dev/null &&
    bash "${PROVISION}" teardown >/dev/null && control_plane_on &&
    [[ ! -e "${STATE}/force-portal" && ! -e "${STATE}/teardown-requested" ]] &&
    pass "deliberately later teardown supersedes ${verb}" ||
    fail "deliberately later teardown supersedes ${verb}"
done

# A manager reply belongs to the service stop that asked, not a later stop.
reset_state
setup_recovery_ap &&
  STUB_SYSTEM_STATE=stopping STUB_FAULT='run-stop|systemctl is-system-running|1|1' \
    bash "${PROVISION}" service-stop >/dev/null &&
  [[ "$(head -n1 "${INTENT_RECORD}")" == stop &&
     -e "${STATE}/force-portal" && -f "${FIXTURE_NM}/ap-profile" && ! -e "${FIXTURE_NM}/ap-active" ]] &&
  pass "shutdown upgrade preserves a newer stop" || fail "shutdown upgrade preserves a newer stop"

echo "== Interrupted launch: expire only unreferenced handoffs =="
for verb in stop shutdown; do
  reset_state
  # The manager stub holds the sweep until the later command has returned.
  STUB_STOP_IN_SWEEP="${verb}" STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 \
    bash "${PROVISION}" start >/dev/null &&
    run_settle_service && control_plane_on && ! called 'stop ceralive.service' &&
    [[ "$(head -n1 "${FIXTURE_JOBS}/sweep-stop")" == "${verb}" ]] &&
    cmp -s "${FIXTURE_JOBS}/sweep-stop" "${INTENT_RECORD}" &&
    pass "${verb} during receipt sweep keeps setup stopped" ||
    fail "${verb} during receipt sweep keeps setup stopped"
done
for verb in start settle; do
  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  mapfile -d '' -t queued <"${FIXTURE_JOBS}/queued-worker"
  handoff="${STATE}/${queued[2]}"
  recent="${STATE}/handoff.Recent1234"
  link="${STATE}/handoff.Symlink123"
  cp -p "${handoff}" "${recent}"
  ln -s "${handoff}" "${link}"
  touch -d '4 minutes ago' "${handoff}"
  touch -h -d '4 minutes ago' "${link}"
  bash "${PROVISION}" "${verb}" >/dev/null && [[ -f "${handoff}" ]] &&
    pass "${verb} preserves live receipt" || fail "${verb} preserves live receipt"
  # Recreate a handler death after writing the receipt but before acceptance.
  rm "${FIXTURE_JOBS}"/{queued-worker,worker-stop-post,worker-on-failure}
  STUB_UNIT_UNKNOWN=1 bash "${PROVISION}" "${verb}" >/dev/null && [[ -f "${handoff}" ]] &&
    pass "${verb} preserves receipt on unknown unit state" || fail "${verb} preserves receipt on unknown unit state"
  CERALIVE_CONNECT_RUNTIME_MAX=300 bash "${PROVISION}" "${verb}" >/dev/null && [[ -f "${handoff}" ]] &&
    pass "${verb} respects extended join limit" || fail "${verb} respects extended join limit"
  exec {launch_fd}<"${STATE}"
  flock -s "${launch_fd}" && bash "${PROVISION}" "${verb}" {launch_fd}<&- >/dev/null && [[ -f "${handoff}" ]] &&
    pass "${verb} preserves in-flight launch" || fail "${verb} preserves in-flight launch"
  exec {launch_fd}<&-
  STUB_LOG_FILE="${NM_LOG}" bash "${PROVISION}" "${verb}" >>"${NM_LOG}" 2>&1 &&
    [[ ! -e "${handoff}" && -f "${recent}" && -L "${link}" ]] && ! grep -qF "${queued[2]}" "${NM_LOG}" &&
    pass "${verb} removes only expired orphan" || fail "${verb} removes only expired orphan"
done

# ===========================================================================
echo "== Scenario D: connect SUCCESS -> all four MAC6 conditions =="
reset_state
setup_recovery_ap
ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
recovery_post >/dev/null
: >"$(state_file force-portal)"
STUB_USER_UP_RC=0 STUB_CONNECTIVITY=full STUB_CON_SSID=HomeNet \
    run_queued_worker >/dev/null 2>&1
rc=$?
[ "${rc}" -eq 0 ]                                && pass "connect worker exits 0 on success" || fail "connect worker exits 0 on success"
called "connection up uuid ${SUBMISSION} ifname wlP2p33s0" && pass "(b) joined target network" || fail "(b) joined target network"
[[ "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nyes\nyes' ]] &&
  pass "(b) verified join saved" || fail "(b) verified join saved"
called "nmcli connection delete uuid ${ap_uuid}" && [ ! -e "${FIXTURE_NM}/ap-profile" ] &&
  pass "(a) AP profile deleted" || fail "(a) AP profile deleted"
called "job blocking stop ceralive-portal.socket" && pass "(c) portal socket stopped (port 80 freed)" || fail "(c) portal socket stopped"
called "job blocking start ceralive.service"     && pass "(d) CeraUI restarted on new IP" || fail "(d) CeraUI restarted on new IP"
! called "nmcli device disconnect"               && pass "(b) radio NOT dropped (keep_link)" || fail "(b) radio NOT dropped (keep_link)"
[ ! -e "$(state_file portal-active)" ]           && pass "portal-active marker cleared"  || fail "portal-active marker cleared"
[ ! -e "$(state_file force-portal)" ]            && pass "factory-reset flag cleared"    || fail "factory-reset flag cleared"
[ ! -e "${DNSDIR}/ceralive-portal.conf" ]        && pass "DNS capture removed"           || fail "DNS capture removed"

# ===========================================================================
echo "== Scenario E: connect FAILURE (wrong passphrase) -> back to AP mode =="
reset_state
STUB_RADIOS="${OLD_SOLE_ROW}" setup_recovery_ap
recovery_post >/dev/null
STUB_RADIOS="${OLD_SOLE_ROW}" STUB_USER_UP_RC=4 STUB_CON_SSID=HomeNet STUB_CONNECTIVITY=none \
    run_queued_worker >/dev/null 2>&1
rc=$?
[ "${rc}" -ne 0 ]                                && pass "connect worker exits non-zero on failure" || fail "connect worker exits non-zero on failure"
called "nmcli connection delete uuid ${SUBMISSION}" && pass "bad profile deleted" || fail "bad profile deleted"
[ -f "$(state_file last-error)" ]                && pass "error marker written for the portal" || fail "error marker written for the portal"
grep -qF 'reason=auth_or_timeout' "$(state_file last-error)" && pass "error reason recorded" || fail "error reason recorded"
portal_on wlP3p1s0                              && pass "AP re-armed for retry"         || fail "AP re-armed for retry"
called "ifname wlP3p1s0 con-name ceralive-ap"    && pass "retry keeps the marker's radio" || fail "retry keeps the marker's radio"
called "job blocking start ceralive-portal.socket" && pass "portal restarted for retry"    || fail "portal restarted for retry"
[ -f "${DNSDIR}/ceralive-portal.conf" ]          && pass "DNS capture re-installed"      || fail "DNS capture re-installed"

# ===========================================================================
echo "== Scenario F: form shows the error banner after a failed attempt =="
# (state from Scenario E is intentionally preserved: last-error present)
printf 'HomeNet\n' >"$(state_file scan.txt)"
ERR_OUT="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
grep -qiF 'Could not join' <<<"${ERR_OUT}"       && pass "error banner shown on retry"   || fail "error banner shown on retry"
grep -qF 'HomeNet'         <<<"${ERR_OUT}"       && pass "failed SSID named in the banner" || fail "failed SSID named in the banner"

# ===========================================================================
echo "== Scenario G: hard timeout during join -> back to AP mode (not headless-dead) =="
reset_state
STUB_RADIOS="${OLD_SOLE_ROW}" setup_recovery_ap
recovery_post >/dev/null
STUB_RADIOS="${OLD_SOLE_ROW}" STUB_TIMEOUT_RC=124 STUB_CON_SSID=HomeNet STUB_CONNECTIVITY=none \
    run_queued_worker >/dev/null 2>&1
rc=$?
[ "${rc}" -ne 0 ]                                && pass "timeout -> connect worker fails closed" || fail "timeout -> connect worker fails closed"
called "timeout"                                 && pass "outer hard-timeout guard engaged" || fail "outer hard-timeout guard engaged"
portal_on wlP3p1s0                              && pass "AP re-armed after timeout"     || fail "AP re-armed after timeout"
called "ifname wlP3p1s0 con-name ceralive-ap"    && pass "timeout retry keeps the marker's radio" || fail "timeout retry keeps the marker's radio"
called "job blocking start ceralive-portal.socket" && pass "portal restarted after timeout" || fail "portal restarted after timeout"

# ===========================================================================
echo "== Scenario H: out-of-band teardown verb releases everything =="
reset_state
setup_recovery_ap
: >"$(state_file teardown-requested)"
bash "${PROVISION}" teardown >/dev/null 2>&1
control_plane_on                                && pass "(a) owned AP removed, listener closed and CeraUI restored" ||
  fail "(a) owned AP removed, listener closed and CeraUI restored"
! called "nmcli device disconnect"              && pass "no device-wide disconnect" || fail "no device-wide disconnect"
called "job blocking stop ceralive-portal.socket" && pass "(c) portal stopped"            || fail "(c) portal stopped"
called "job blocking start ceralive.service"     && pass "(d) CeraUI restored"           || fail "(d) CeraUI restored"
[ ! -e "$(state_file portal-active)" ]           && pass "portal-active cleared"         || fail "portal-active cleared"
[ ! -e "$(state_file teardown-requested)" ]      && pass "teardown-requested flag cleared" || fail "teardown-requested flag cleared"

check_provision_stop
check_provision_stop_deadline || fail "exercise delayed cleanup under the installed stop deadline"
check_provision_stop_mutations

# ===========================================================================
echo "== Scenario J: bring-up uses the selected radio, whatever its name =="
reset_state; rm -f "${DROPIN}"
: >"$(state_file force-portal)"
env STUB_PROFILES_FILE=/dev/null bash "${PROVISION}" start >/dev/null 2>&1
called "ifname wlP2p33s0 con-name ceralive-ap"   && pass "AP created on the selected radio" || fail "AP created on the selected radio"
grep -qx 'iface=wlP2p33s0' "$(state_file portal-active)" && grep -qx "boot_id=${BOOT_ID}" "$(state_file portal-active)" &&
  pass "marker names the radio and this boot" || fail "marker names the radio and this boot"
[ "$(cat "${DROPIN}" 2>/dev/null)" = $'[Socket]\nBindToDevice=wlP2p33s0' ] && pass "portal socket bound to that radio" || fail "portal socket bound to that radio"
awk '/^daemon-reload$/ {r = NR} /^job blocking start ceralive-portal.socket$/ {s = NR} END {exit !(r && s && r < s)}' "${CALL_LOG}" &&
  pass "binding is loaded before the socket starts" || fail "binding is loaded before the socket starts"

echo "== Scenario K: no eligible radio leaves CeraUI running =="
reset_state
: >"$(state_file force-portal)"
env STUB_NO_RADIO=1 STUB_PROFILES_FILE=/dev/null bash "${PROVISION}" start >/dev/null 2>&1
rc=$?
[ "${rc}" -eq 0 ]                                && pass "no radio is not a failure" || fail "no radio is not a failure"
! called "job blocking stop ceralive.service"    && pass "CeraUI is not stopped" || fail "CeraUI is not stopped"
! called "con-name ceralive-ap"                  && pass "no AP is created" || fail "no AP is created"

echo "== Scenario L: a portal that cannot start requests cleanup and CeraUI start =="
reset_state; rm -f "${DROPIN}"
: >"$(state_file force-portal)"
env STUB_SOCKET_ACTIVE_RC=3 STUB_PROFILES_FILE=/dev/null bash "${PROVISION}" start >/dev/null 2>&1
rc=$?
[ "${rc}" -ne 0 ]                                && pass "the failure is reported" || fail "the failure is reported"
called "job blocking start ceralive.service"     && pass "CeraUI start requested" || fail "CeraUI start requested"
[ ! -e "$(state_file portal-active)" ] && [ ! -e "${DROPIN}" ] && [ ! -e "${DNSDIR}/ceralive-portal.conf" ] &&
  pass "marker, binding and DNS capture removed" || fail "marker, binding and DNS capture removed"
awk '/^job blocking start ceralive-portal.socket$/ {s = NR} /^nmcli connection delete uuid / {d = NR} /^job blocking start ceralive.service$/ {c = NR} END {exit !(s && d > s && c > d)}' "${CALL_LOG}" &&
  pass "AP delete requested before CeraUI start request" || fail "AP delete requested before CeraUI start request"
for failing in STUB_AP_ADD_RC STUB_AP_UP_RC; do
  reset_state
  : >"$(state_file force-portal)"
  env "${failing}=4" STUB_PROFILES_FILE=/dev/null bash "${PROVISION}" start >/dev/null 2>&1
  rc=$?
  [ "${rc}" -ne 0 ] && called "job blocking start ceralive.service" && ! called "job blocking stop ceralive.service" &&
    awk '/^nmcli connection (add type wifi ifname|up uuid )/ {f = NR} /^job blocking start ceralive.service$/ {c = NR} END {exit !(f && c > f)}' "${CALL_LOG}" &&
    control_plane_on && [ ! -e "$(state_file setup-ap-uuid)" ] &&
    [ ! -e "${DNSDIR}/ceralive-portal.conf" ] &&
    pass "AP failure (${failing}) requests AP delete and CeraUI start" || fail "AP failure (${failing}) requests AP delete and CeraUI start"
done

echo "== Scenario N: leftovers of an unclean shutdown are removed when setup is skipped =="
reset_state
setup_recovery_ap
rm -f "$(state_file portal-active)" "$(state_file force-portal)" "${DROPIN}" \
  "${FIXTURE_NM}/ap-active" "${FIXTURE_JOBS}/ceralive-portal.socket"
touch "${FIXTURE_JOBS}/ceralive.service"
: >"${CALL_LOG}"
mkdir -p "${DNSDIR}"; : >"${DNSDIR}/ceralive-portal.conf"; : >"${DNSDIR}/unrelated.conf"
env STUB_CONNECTIVITY=full STUB_PROFILES_FILE=/dev/null CERALIVE_PROVISION_GRACE=1 bash "${PROVISION}" start >/dev/null 2>&1
[ ! -e "${DNSDIR}/ceralive-portal.conf" ] && [ -e "${DNSDIR}/unrelated.conf" ] &&
  pass "leftover DNS capture removed, other drop-ins kept" || fail "leftover DNS capture removed, other drop-ins kept"
control_plane_on && [ ! -e "$(state_file setup-ap-uuid)" ] &&
  pass "inactive recorded setup profile removed without a marker" || fail "inactive recorded setup profile removed without a marker"
! called "job blocking stop ceralive.service"    && pass "CeraUI stop not requested" || fail "CeraUI stop not requested"
reset_state
env STUB_CONNECTIVITY=full STUB_PROFILES_FILE=/dev/null CERALIVE_PROVISION_GRACE=1 bash "${PROVISION}" start >/dev/null 2>&1
! called "connection delete"                     && pass "a clean boot deletes nothing" || fail "a clean boot deletes nothing"

echo "== Scenario M: only the old portal's wlan0 pin is removed =="
UUIDS="${SANDBOX}/uuids"
legacy_case() {
  local label="$1" expect="$2"; shift 2
  reset_state
  env "$@" STUB_UUIDS_FILE="${UUIDS}" STUB_CONNECTIVITY=full STUB_PROFILES_FILE=/dev/null \
    CERALIVE_PROVISION_GRACE=1 bash "${PROVISION}" start >/dev/null 2>&1
  # The whole write ledger: one empty-value write to the matching profile, or none.
  got="$(grep '^nmcli connection modify ' "${CALL_LOG}")"
  local want=''
  [ "${expect}" = kept ] || want='nmcli connection modify uuid aaaa connection.interface-name '
  [ "${got}" = "${want}" ] && pass "${label}" || fail "${label}"
}
printf 'aaaa:802-11-wireless:ceralive-wifi\nbbbb:802-11-wireless:HomeNet\n' >"${UUIDS}"
legacy_case "portal-written wlan0 pin is removed" unpinned
legacy_case "another pin is kept" kept STUB_PIN=wlan1
legacy_case "a MAC-pinned profile is kept" kept STUB_MAC=02:00:00:00:00:01
legacy_case "a BSSID-restricted profile is kept" kept STUB_BSSID=02:00:00:00:00:02
reset_state
legacy_case "BSSID-restricted open network is also kept" kept STUB_BSSID=02:00:00:00:00:02 STUB_KEY=''
legacy_case "an SAE profile is kept" kept STUB_KEY=sae
legacy_case "a network literally named like the profile is kept" kept STUB_CON_SSID=ceralive-wifi
printf 'aaaa:802-11-wireless:ceralive-wifi\ncccc:802-11-wireless:ceralive-wifi\n' >"${UUIDS}"
legacy_case "two matching profiles are both left alone" kept

check_gate_regressions
check_session_lifecycle
check_session_settlement
check_cleanup_convergence
check_uncertain_queries
check_connection_ownership
check_station_connectivity
check_provision_recovery
check_review_recovery
check_initial_handoff

echo
if [ "${FAILED}" -eq 0 ]; then
  echo "RESULT: ALL PASS — captive portal + handoff + 4-condition teardown verified offline"
  exit 0
fi
echo "RESULT: FAILURES above"
exit 1
