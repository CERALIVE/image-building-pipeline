#!/bin/bash
#
# ceralive-provision.sh — first-boot WiFi provisioning portal.
#   Part 1 (Task 11): AP-mode trigger + NM-native hotspot bring-up.
#   Part 2 (Task 14): captive-portal lifecycle, credential handoff, and the
#                     four-condition teardown (MAC6 end-state).
#
# Committed standalone artifact (single source of truth under mkosi/runtime/).
# Installed to /usr/local/sbin/ceralive-provision and run by ceralive-provision.service,
# exactly like setup_boot_healthcheck installs ceralive-healthcheck.sh (Task 6 pattern).
#
# WHY: a freshly-flashed appliance with no WiFi credentials and no wired/modem uplink
# is unreachable — there is no way to hand it network config. This brings up a
# self-hosted WPA2 hotspot AND a captive portal so an operator can join it and
# submit WiFi credentials, WITHOUT a screen/keyboard on the device.
#
# TRIGGER LOGIC (evaluated at runtime; the unit cannot express it as static Conditions):
#   1. RE-TRIGGER (factory-reset hook): if the force flag exists, start the portal
#      unconditionally — even when WiFi profiles already exist.
#   2. DEFAULT TRIGGER: start the portal if no saved profile blocks setup and
#      no connectivity appears within the boot grace window (60-90s).
#
#   EC4: a RAUC A/B update that PRESERVES /data keeps the stored WiFi profiles, so
#        condition (2) is false and the portal correctly does NOT start after an OTA.
#   CONFLICT SAFETY: the AP only comes up when there is ZERO connectivity, so srtla
#        bonding/streaming is impossible anyway and the AP never contends for a live
#        uplink.
#
# AP MODE: NetworkManager-NATIVE AP (802-11-wireless.mode ap + ipv4.method shared).
#   Preferred over hostapd+dnsmasq — fewer moving parts and NO extra packages: NM
#   drives wpa_supplicant in AP mode and runs its internal dnsmasq for DHCP on the
#   shared subnet. Both RK3588 boards passed the hardware AP/teardown drill on
#   2026-09-25; hostapd is no longer explicitly installed. NM-native AP is
#   supported since NM 1.0. AP mode still needs a capable wlan driver; both
#   shipped RK3588 boards passed that hardware check — see
#   docs/agents/add-on-subsystem.md and docs/wifi-provisioning.md for its limits.
#
# CAPTIVE PORTAL (Task 14): served by ceralive-portal.{socket,@.service} (systemd
#   socket activation, Accept=yes) running the bash handler /usr/local/sbin/ceralive-portal
#   on 192.168.42.1:80. The portal is NOT a CeraUI integration (SC2) — it is a plain
#   standalone HTML page. Chosen serving mechanism: systemd socket activation + bash,
#   the lightest viable option ALREADY in the image (no busybox/python3/socat/nc are
#   shipped — socat/netcat were moved to the debug add-on; see manifests/packages/removed.md).
#
#   DNS CAPTURE: an address=/#/192.168.42.1 wildcard dropped into
#   /etc/NetworkManager/dnsmasq-shared.d makes every hostname resolve to the gateway
#   while the AP is up, so the operator's device pops its captive-portal sign-in.
#
#   PORT 80 HANDOFF (the coexistence decision): CeraUI's backend (ceralive.service)
#   binds [80, 8080, 81] in production, trying 80 first (CeraUI rpc/server.ts). On a
#   clean first boot it already owns 0.0.0.0:80 long before the 60-90s grace window
#   elapses, which would shadow the portal's 192.168.42.1:80. So provisioning STOPS
#   ceralive.service before binding the portal (Restart=always does NOT re-fire on an
#   explicit stop), and teardown STARTS it again so CeraUI re-binds 80 on the new
#   uplink IP (MAC6 condition d). The portal owns port 80 only while the AP is up.
#
# CREDENTIAL HANDOFF (the captive-portal handoff problem): the portal POST handler
#   adds an in-memory NM profile (credentials are never written by the scripts), answers
#   the browser with a "connecting…" page, then triggers a DETACHED worker
#   (`ceralive-provision connect <receipt>` via `systemd-run`, so it survives the
#   per-connection portal service being torn down). The worker drops the AP, switches
#   the radio to client mode, and joins the target with a bounded timeout. On success it
#   saves the profile and runs teardown. On failure it removes only the submission,
#   records the retry banner, and either re-arms setup or restores CeraUI.
#
# TEARDOWN CONTRACT (MAC6 end-state — all four conditions):
#   (a) AP mode disabled        — ceralive-ap profile brought down AND deleted.
#   (b) device joined target    — bounded activation on the selected radio + connectivity
#                                 verified (done by the `connect` worker before teardown).
#   (c) portal no longer reachable — ceralive-portal.socket stopped, port 80 freed.
#   (d) CeraUI reachable on new IP — ceralive.service (re)started, re-binds port 80.
#   Exit paths:
#     * `connect` success → bounded portal cleanup without disconnecting the station.
#     * `ceralive-provision teardown` (out-of-band) / stale marker → only the owned
#       setup connection is eligible for cleanup, never the device itself.
#   Plain `systemctl stop` runs ExecStop=`service-stop`, a link-down + portal-down
#   clean stop that RETAINS the AP profile + the factory-reset flags so the next boot
#   re-evaluates the trigger and does NOT silently disarm a pending factory reset.
#
# SETTLEMENT: every exit path ends in one of two states: AP and setup page both
#   serving, or both gone and CeraUI running. A stop, teardown or failure records
#   its intent; close_setup() then takes the AP, listener, residue and CeraUI in that
#   order and drops the ownership records last, so anything still owed stays
#   visible. The post-stop hooks run the same settle step, and when it cannot
#   confirm the end state ceralive-provision-settle.service (OnFailure=, restarted
#   until it succeeds) finishes the job.
#
# This is a standalone DEVICE script: it does NOT source the repo lib/common.sh
# (not present on the device). NOT `set -e`: the trigger probes are EXPECTED to fail
# transiently (NM still settling) and are evaluated explicitly in a grace loop.
#
# shellcheck shell=bash

# The detached worker can inherit tracing independently of the portal.
{ set +x; } >/dev/null 2>&1
export -n SHELLOPTS BASH_XTRACEFD PS4
set -uo pipefail

PROG="ceralive-provision"

log()  { logger -t "${PROG}" -- "$*" 2>/dev/null || true; echo "${PROG}: $*"; }
die()  { log "FATAL: $*"; exit 1; }

# --- config / test seams (overridable for the offline proof harness) ----------
NMCLI="${NMCLI:-nmcli}"
IP_BIN="${IP_BIN:-ip}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
TIMEOUT_BIN="${TIMEOUT_BIN:-timeout}"   # set empty to skip the outer hard-timeout wrapper
MACHINE_ID_FILE="${CERALIVE_MACHINE_ID_FILE:-/etc/machine-id}"

# CeraUI control-plane service that owns port 80 in production (header §PORT 80
# HANDOFF). Stopped while the AP window is up so the portal can take 80; restarted on
# teardown. Override in tests to point at a stub.
CERAUI_SERVICE="${CERALIVE_CERAUI_SERVICE:-ceralive.service}"

# Captive-portal serving units. The socket is started imperatively when the AP comes
# up and stopped on teardown — installed but NOT enabled at boot.
PORTAL_SOCKET="${CERALIVE_PORTAL_SOCKET:-ceralive-portal.socket}"
PORTAL_SERVICE_GLOB="${CERALIVE_PORTAL_SERVICE_GLOB:-ceralive-portal@*.service}"

# Provisioning state lives on /data: survives reboots AND A/B OTA slot swaps, so the
# factory-reset re-trigger flag persists across updates. The portal-active marker names
# a live radio, so it is boot-local under /run.
STATE_DIR="${CERALIVE_PROVISION_STATE_DIR:-/data/ceralive/provision}"
AP_RECEIPT="${STATE_DIR}/setup-ap-uuid"
FORCE_FLAG="${CERALIVE_PROVISION_FORCE_FLAG:-${STATE_DIR}/force-portal}"          # factory-reset re-trigger
ACTIVE_FLAG="${CERALIVE_PROVISION_ACTIVE_FLAG:-/run/ceralive/provision/portal-active}"  # set while AP is up; read by the portal and hostname
BOOT_ID_FILE="${BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
SOCKET_DROPIN="${CERALIVE_PORTAL_SOCKET_DROPIN:-/run/systemd/system/ceralive-portal.socket.d/10-bind.conf}"
WIFI_SELECT="${CERALIVE_WIFI_SELECT:-/usr/local/sbin/ceralive-wifi-select}"
SYSFS_NET="${SYSFS_NET:-/sys/class/net}"
UPTIME_FILE="${CERALIVE_UPTIME_FILE:-/proc/uptime}"
TEARDOWN_FLAG="${CERALIVE_PROVISION_TEARDOWN_FLAG:-${STATE_DIR}/teardown-requested}"
SCAN_CACHE="${CERALIVE_PROVISION_SCAN_CACHE:-${STATE_DIR}/scan.txt}"              # SSID list (single-radio: scanned BEFORE AP up)
ERROR_MARKER="${CERALIVE_PROVISION_ERROR_MARKER:-${STATE_DIR}/last-error}"        # written on a failed join; shown by the portal

# DNS-capture drop-in: NM's shared-mode dnsmasq reads dnsmasq-shared.d at activation.
# Wildcard-resolving every name to the gateway is what pops the captive-portal sign-in.
# Provisioning-scoped: written before AP up, removed on teardown (must NOT linger and
# wildcard a later user hotspot).
DNS_CAPTURE_DIR="${CERALIVE_DNSMASQ_SHARED_DIR:-/etc/NetworkManager/dnsmasq-shared.d}"
DNS_CAPTURE_FILE="${DNS_CAPTURE_DIR}/ceralive-portal.conf"

# AP identity / addressing.
AP_CON_NAME="${CERALIVE_AP_CON_NAME:-ceralive-ap}"   # display name, not ownership
AP_IFACE="${CERALIVE_AP_IFACE:-}"   # optional test override; still needs selector evidence
AP_GW="${CERALIVE_AP_GATEWAY:-192.168.42.1}"
AP_PREFIX="${CERALIVE_AP_PREFIX:-24}"
AP_PASSPHRASE="${CERALIVE_AP_PASSPHRASE:-ceralive-setup}"   # WPA2-PSK; documented default (>=8 chars)

# Display name used by the captive form and narrow legacy repair, not ownership.
USER_CON_NAME="${CERALIVE_USER_CON_NAME:-ceralive-wifi}"
UUID_RE='^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'

# Boot grace window (60-90s) + connectivity poll cadence.
GRACE_SECONDS="${CERALIVE_PROVISION_GRACE:-75}"
POLL_INTERVAL="${CERALIVE_PROVISION_POLL:-5}"

# Credential-handoff timing (the `connect` worker).
CONNECT_FLUSH_DELAY="${CERALIVE_CONNECT_FLUSH_DELAY:-2}"     # let the HTTP response flush before dropping the AP
CONNECT_WAIT="${CERALIVE_CONNECT_WAIT:-45}"                  # nmcli --wait: bounds a bad-PSK auth loop
CONNECT_HARD_TIMEOUT="${CERALIVE_CONNECT_HARD_TIMEOUT:-60}"  # outer guard against a wedged nmcli
CONNECT_RUNTIME_MAX="${CERALIVE_CONNECT_RUNTIME_MAX:-120}"  # same cap passed by the handler
WORK_UNTIL=
# Revocation is written before waiting for the lock. The marker/receipt are
# cleanup authority, not permission for a detached worker to retry.
INTENT="${STATE_DIR}/intent/record"
INTENT_LOCK="${ACTIVE_FLAG}.revoked.lock"
PENDING="${ACTIVE_FLAG}.pending"
SETTLE_SERVICE=ceralive-provision-settle.service

session_wanted() { [[ "$(revoked_mode)" == open ]]; }

# Never hold the intent lock while waiting for the session lock.
with_intent() {
  local fd rc=1
  mkdir -p -- "$(dirname -- "${INTENT_LOCK}")" && exec {fd}>"${INTENT_LOCK}" || return 1
  if flock -w 6 "${fd}"; then "$@"; rc=$?; fi
  exec {fd}>&-
  return "${rc}"
}

# The last line binds completion to the exact publication. An incarnation
# distinguishes snapshots even if all local number history is lost.
write_intent() {
  local identity="$1" phase="$2" number
  number="${identity#*$'\n'}"
  atomic_write "${INTENT}" "${identity}"$'\n'"${phase}:${number%%$'\n'*}:${identity##*$'\n'}"
}

# Advance decimal digits without wrapping a recovered counter at the
# machine integer limit. Only validated numeric values reach this helper.
advance_generation() {
  local suffix="${n##*[!9]}"
  n="${n%"${suffix}"}"
  suffix="${suffix//9/0}"
  if [[ -n "${n}" ]]; then n="${n%?}$(( ${n: -1} + 1 ))${suffix}"
  else n="1${suffix}"; fi
}

later_generation() {
  if (( ${#1} != ${#2} )); then (( ${#1} > ${#2} )); else [[ "$1" > "$2" ]]; fi
}

load_intent() {
  local -a fields=()
  local LC_ALL=C fresh=no path value high=0
  [[ ! -L "${STATE_DIR}" && ! -L "${STATE_DIR}/intent" && ! -L "${INTENT}" ]] || return 1
  if [[ ! -d "${STATE_DIR}/intent" ]]; then
    (umask 077; mkdir -p -- "${STATE_DIR}/intent") || return 1
    if [[ ! -e "${ACTIVE_FLAG}" && ! -e "${PENDING}" ]]; then fresh=yes; fi
  fi
  if [[ -f "${INTENT}" ]]; then mapfile -t fields <"${INTENT}" || return 1; fi
  if [[ "${#fields[@]}" == 5 && "${fields[0]}" == @(open|stop|shutdown|unit-stop|teardown|recover) &&
        "${fields[1]}" =~ ^(0|[1-9][0-9]*)$ && "${fields[2]}" =~ ${UUID_RE} &&
        "${fields[3]}" =~ ${UUID_RE} && "${fields[4]}" == @(pending|closed):"${fields[1]}:${fields[3]}" &&
        ( "${fields[0]}" != open || "${fields[4]}" == closed:* ) ]]; then
    n="${fields[1]}"
    phase="${fields[4]%%:*}"
    printf -v current '%s\n%s\n%s\n%s' "${fields[@]:0:4}"
    if [[ "${fields[2]}" == "${boot}" ]]; then return 0; fi
    # A previous boot's shutdown must not suppress CeraUI on this boot.
    if [[ "${phase}" == closed ]]; then fresh=yes; fi
  else
    # Recover from a missing or malformed file, including the old split
    # format. Never trust an orphaned completion as permission to restart.
    for path in "${INTENT}" "${STATE_DIR}/intent-generation" "${ACTIVE_FLAG}.revoked" "${ACTIVE_FLAG}.revoked.closed"; do
      [[ -f "${path}" && ! -L "${path}" ]] || continue
      fresh=no
      while IFS= read -r value || [[ -n "${value}" ]]; do
        value="${value#*:}"; value="${value%%:*}"
        if [[ "${value}" =~ ^[1-9][0-9]*$ ]] && later_generation "${value}" "${high}"; then
          high="${value}"
        fi
      done <"${path}"
    done
    # With no surviving digits use a fresh numeric floor. Snapshot equality
    # also includes a new random ID and never depends on the clock.
    if [[ "${fresh}" == no && "${high}" == 0 ]]; then high="${EPOCHREALTIME/./}"; fi
    n="${high}"
  fi
  if [[ "${fresh}" == yes ]]; then
    current=open phase=closed
  else
    advance_generation
    current=stop phase=pending
  fi
  current+=$'\n'"${n}"$'\n'"${boot}"$'\n'"$(</proc/sys/kernel/random/uuid)"
  write_intent "${current}" "${phase}"
}

# Called only under with_intent. One rename publishes the generation,
# verb and completion together, before the request's external effects.
intent_op() {
  local op="$1" n=0 current phase boot
  boot="$(<"${BOOT_ID_FILE}")" && [[ "${boot}" =~ ${UUID_RE} ]] || return 1
  load_intent || return 1
  if (( $# > 1 )); then
    if [[ "${current}" != "$2" ]]; then
      if [[ "${op}" == teardown ]]; then request_teardown || return 1; fi
      return 2
    fi
  fi
  case "${op}" in
    entry) printf '%s\n%s\n' "${phase}" "${current}"; return ;;
    settled) [[ "${phase}" == closed ]]; return ;;
    admit) [[ "${current}" == open$'\n'* && "${phase}" == closed ]]; return ;;
    snapshot) printf '%s\n' "${current}"; return ;;
    check) return 0 ;;
    clear)
      [[ "${phase}" == closed ]] || return 1
      current=open$'\n'"${current#*$'\n'}"
      write_intent "${current}" closed && printf '%s\n' "${current}"; return ;;
    delete-ap) recovery_call 4 "${NMCLI}" connection delete uuid "$3"; return ;;
    complete)
      case "$3" in
        retry) rm -f -- "${AP_RECEIPT}"; return ;;
        serving) rm -f -- "${PENDING}"; return ;;
        teardown) rm -f -- "${ACTIVE_FLAG}" "${AP_RECEIPT}" "${PENDING}" "${FORCE_FLAG}" "${TEARDOWN_FLAG}" "${ERROR_MARKER}" ;;
        recover) rm -f -- "${ACTIVE_FLAG}" "${AP_RECEIPT}" "${PENDING}" ;;
        *) rm -f -- "${PENDING}" ;;
      esac && write_intent "${current}" closed; return ;;
    upgrade) [[ "${current%%$'\n'*}" == @(unit-stop|recover) ]] || return 2; op=shutdown ;;
    stop|unit-stop|shutdown|teardown|recover) advance_generation ;;
    *) return 1 ;;
  esac
  current="${op}"$'\n'"${n}"$'\n'"${boot}"$'\n'"$(</proc/sys/kernel/random/uuid)"
  write_intent "${current}" pending || return 1
  if [[ "${op}" == teardown ]]; then request_teardown || return 1; fi
  printf '%s\n' "${current}"
}

revoked_mode() {
  local mode=''
  if [[ -f "${INTENT}" ]]; then read -r mode <"${INTENT}"; fi
  printf '%s\n' "${mode:-stop}"
}

# Run under with_intent: runs the command unless the recorded intent matches $1.
unless_intent() { [[ "$(revoked_mode)" != @($1) ]] && "${@:2}"; }

# Stops and hooks try briefly; the settle service retries them. A start or a
# submitted join has nobody to retry it and waits: lock_session <seconds>.
lock_session() {
  local lock_fd
  mkdir -p -- "$(dirname -- "${ACTIVE_FLAG}")" &&
    exec {lock_fd}>"${ACTIVE_FLAG}.lock" &&
    flock -w "${1:-1}" "${lock_fd}" || { log "setup transition is busy"; return 1; }
}

uptime_seconds() {
  local elapsed
  read -r elapsed _ <"${UPTIME_FILE}" && [[ "${elapsed}" =~ ^[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s\n' "${elapsed%%.*}"
}

work_time_left() {
  local now
  now="$(uptime_seconds)" || return 1
  printf '%s\n' "$(( WORK_UNTIL - now - 1 ))"
}

# Only the detached worker has a work cutoff; cold and service-stop are unchanged.
work_call() {
  local cap="$1" left
  shift
  if [[ -n "${WORK_UNTIL}" ]]; then
    left="$(work_time_left)" && (( left > 0 )) || return 124
    (( cap <= left )) || cap="${left}"
    "${TIMEOUT_BIN}" --signal=KILL "${cap}" "$@"
  else
    "$@"
  fi
}

recovery_call() { "${TIMEOUT_BIN}" --signal=KILL "$@"; }

# --- SSID short-id: machine-id derived, mirroring ceralive-set-hostname --------
ap_ssid() {
  local mid
  mid="$(tr -cd 'a-f0-9' <"${MACHINE_ID_FILE}" 2>/dev/null | tail -c 4)"
  [ -n "${mid}" ] || mid="0000"
  printf 'CeraLive-Setup-%s' "${mid}"
}

profile_field() { "${NMCLI}" -g "$2" connection show uuid "$1" 2>/dev/null; }

# Only a confirmed absent legacy wlan0 pin on an SAE station is exempt. It
# remains saved. Other profiles and incomplete evidence suppress setup.
profiles_allow_setup() {
  local profiles row uuid type name pin key mode checked='' rc
  local -A seen=()
  profiles="$("${NMCLI}" -t -f UUID,TYPE connection show 2>/dev/null)" || return 2
  [[ -n "${profiles}" ]] || return 0
  while IFS= read -r row; do
    uuid="${row%%:*}" type="${row#*:}"
    [[ "${uuid}" =~ ${UUID_RE} && "${type}" =~ ^[a-z0-9_-]+$ ]] || return 2
    [[ -z "${seen[$uuid]+x}" ]] || return 2
    seen["${uuid}"]=1
    [[ "${type}" == 802-11-wireless ]] || continue
    name="$(profile_field "${uuid}" connection.id)" && [[ -n "${name}" ]] || return 2
    if [[ "${name}" == "${AP_CON_NAME}" ]]; then
      mode="$(profile_field "${uuid}" 802-11-wireless.mode)" || return 2
      [[ "${mode}" == ap ]] || return 1
      continue
    fi
    pin="$(profile_field "${uuid}" connection.interface-name)" || return 2
    [[ "${pin}" == wlan0 ]] || return 1
    key="$(profile_field "${uuid}" 802-11-wireless-security.key-mgmt)" || return 2
    [[ "${key}" == sae ]] || return 1
    mode="$(profile_field "${uuid}" 802-11-wireless.mode)" || return 2
    [[ -z "${mode}" || "${mode}" == infrastructure ]] || return 1
    [[ -z "${checked}" ]] || continue
    rc=0
    "${WIFI_SELECT}" wlan0-absent || rc=$?
    case "${rc}" in 0) ;; 3) return 1 ;; *) return 2 ;; esac
    checked=yes
  done <<<"${profiles}"
}

# --- legacy portal profile ----------------------------------------------------
# Matches only what the earlier portal wrote: its name, a wlan0 pin, no MAC pin, an
# infrastructure open or wpa-psk network whose SSID is not the profile name itself,
# with no BSSID restriction (the portal never set one).
legacy_pin_matches() {
  local ifname mac mode key ssid bssid
  ifname="$(profile_field "$1" connection.interface-name)" || return 2
  [ "${ifname}" = wlan0 ] || return 1   # the common case: nothing to repair, no more lookups
  mac="$(profile_field "$1" 802-11-wireless.mac-address)" || return 2
  [ -z "${mac}" ] || return 1
  bssid="$(profile_field "$1" 802-11-wireless.bssid)" || return 2
  [ -z "${bssid}" ] || return 1
  mode="$(profile_field "$1" 802-11-wireless.mode)" || return 2
  key="$(profile_field "$1" 802-11-wireless-security.key-mgmt)" || return 2
  ssid="$(profile_field "$1" 802-11-wireless.ssid)" || return 2
  { [ -z "${mode}" ] || [ "${mode}" = infrastructure ]; } \
    && { [ -z "${key}" ] || [ "${key}" = wpa-psk ]; } \
    && [ -n "${ssid}" ] && [ "${ssid}" != "${USER_CON_NAME}" ]
}

# Images before the naming change tied the portal's saved network to wlan0, which a
# device updated in place may no longer have.
normalize_legacy_portal_profile() {
  local uuid type name profiles matches=()
  profiles="$("${NMCLI}" -t -f UUID,TYPE,NAME connection show 2>/dev/null)" || return 0
  while IFS=: read -r uuid type name; do
    [ "${type}" = 802-11-wireless ] && [ "${name}" = "${USER_CON_NAME}" ] || continue
    if legacy_pin_matches "${uuid}"; then
      matches+=("${uuid}")
    elif [[ "$?" != 1 ]]; then
      return 0   # Cannot establish uniqueness if another candidate was unreadable.
    fi
  done <<<"${profiles}"
  [ "${#matches[@]}" -eq 1 ] || return 0
  if "${NMCLI}" connection modify uuid "${matches[0]}" connection.interface-name "" >/dev/null 2>&1; then
    log "removed the wlan0 pin from the saved setup network"
  else
    log "WARN: could not remove the wlan0 pin from the saved setup network"
  fi
}

# --- connectivity probe --------------------------------------------------------
# "link-up connectivity" = NM reports a connected state (full/limited/portal) OR a
# default route exists. Either means an uplink (wired / modem / known WiFi) is
# carrying IP, so streaming is possible and the AP must not contend for the radio.
# Errs toward NOT starting the AP (the conservative, conflict-safe choice).
have_connectivity() {
  local state family routes unknown=0
  if state="$(work_call 3 "${NMCLI}" -t -f CONNECTIVITY general status 2>/dev/null)"; then
    case "${state}" in full|limited|portal) return 0 ;; none) ;; *) unknown=1 ;; esac
  else
    unknown=1
  fi
  for family in 4 6; do
    if routes="$(work_call 2 "${IP_BIN}" "-${family}" route show default 2>/dev/null)"; then
      if grep -q '^default ' <<<"${routes}"; then return 0; fi
      [[ -z "${routes}" ]] || unknown=1
    else
      unknown=1
    fi
  done
  (( unknown == 0 )) && return 1
  return 2
}

# Only a confirmed negative permits starting an automatic AP.
offline() {
  local rc=0
  have_connectivity || rc=$?
  [[ "${rc}" == 1 ]]
}

# AP shared mode can make NM's global state positive. After AP-up, inspect
# other interfaces instead. Unknown evidence must not hand port 80 to setup.
no_other_uplink() {
  local iface="$1" family routes devices unknown=0 rc=0
  for family in 4 6; do
    if ! routes="$(work_call 2 "${IP_BIN}" "-${family}" route show default 2>/dev/null)"; then
      unknown=1
      continue
    fi
    rc=0
    AP_DEVICE="${iface}" awk '
      NF && $1 != "default" { invalid=1 }
      $1 == "default" {
        found=0
        for (i=2; i<NF; i++) if ($i=="dev") {
          found=1
          if ($(i+1)!=ENVIRON["AP_DEVICE"]) other=1
        }
        if (!found) invalid=1
      }
      END { if (other) exit 1; if (invalid) exit 2 }
    ' <<<"${routes}" || rc=$?
    case "${rc}" in 0) ;; 1) return 1 ;; *) unknown=1 ;; esac
  done
  devices="$(work_call 3 env LC_ALL=C.UTF-8 "${NMCLI}" --mode multiline --terse --escape no \
    --fields GENERAL.DEVICE,GENERAL.TYPE,GENERAL.IP4-CONNECTIVITY,GENERAL.IP6-CONNECTIVITY device show 2>/dev/null)" ||
    return 2
  AP_DEVICE="${iface//\\/\\\\}" awk '
    /^$/ && step==0 { next }
    /^GENERAL.DEVICE:.+/ && step==0 {
      dev=substr($0,index($0,":")+1); own=(dev==ENVIRON["AP_DEVICE"]); step=1; next
    }
    /^GENERAL.TYPE:[a-z0-9_-]+$/ && step==1 {
      type=substr($0,index($0,":")+1); step=2; next
    }
    /^GENERAL.IP4-CONNECTIVITY:[0-4]( |$)/ && step==2 {
      connected=($0 ~ /:[234]( |$)/); step=3; next
    }
    /^GENERAL.IP6-CONNECTIVITY:[0-4]( |$)/ && step==3 {
      if (own) saw_ap=1
      else if (type !~ /^(loopback|wifi-p2p)$/ && (connected || $0 ~ /:[234]( |$)/)) reject=1
      step=0; next
    }
    { invalid=1 }
    END { if (invalid || step) exit 2; if (reject) exit 1; if (!saw_ap) exit 2 }
  ' <<<"${devices}" && { (( unknown == 0 )) || return 2; }
}

# --- decision: should the provisioning portal start this boot? -----------------
should_start_portal() {
  if [ -e "${FORCE_FLAG}" ]; then
    log "force-portal flag present (${FORCE_FLAG}) → starting portal regardless of profiles/connectivity"
    return 0
  fi

  # Only a confirmed saved profile ends the decision now; unreadable evidence is
  # read again at the deadline, so one refused request does not skip setup.
  local admission=0
  profiles_allow_setup || admission=$?
  if (( admission == 1 )); then
    log "stored Wi-Fi profile; not starting setup"
    return 1
  fi

  log "no confirmed Wi-Fi profile blocks setup; waiting up to ${GRACE_SECONDS}s for connectivity"
  # Grace runs from when this start began, so a wait for the session counts.
  local waited=0 now
  if [[ -n "$1" ]] && now="$(uptime_seconds)"; then waited=$(( now - $1 )); fi
  while [ "${waited}" -lt "${GRACE_SECONDS}" ]; do
    session_wanted || return 1
    if have_connectivity; then
      log "connectivity detected after ${waited}s → portal not needed"
      return 1
    fi
    sleep "${POLL_INTERVAL}"
    waited=$(( waited + POLL_INTERVAL ))
  done

  # Recheck at the deadline, including when a profile was saved during grace. An
  # unreadable recheck keeps an earlier successful answer, as the released single
  # read would; unreadable evidence on both reads never admits setup.
  offline && { profiles_allow_setup || (( $? == 2 && admission == 0 )); }
}

# --- captive-portal support ----------------------------------------------------

secure_portal_state() {
  local path
  [[ ! -L "${STATE_DIR}" ]] && (umask 077; mkdir -p -- "${STATE_DIR}") &&
    chmod 700 -- "${STATE_DIR}" || return 1
  # Older slots kept portal-active on /data. Protect it without using it as live state.
  for path in "${SCAN_CACHE}" "${ERROR_MARKER}" "${STATE_DIR}/portal-active" "${ACTIVE_FLAG}" "${AP_RECEIPT}"; do
    [[ ! -L "${path}" && -f "${path}" ]] || continue
    chmod 600 -- "${path}" || [[ ! -e "${path}" ]] || return 1
  done
}

# Single-radio devices cannot scan while in AP mode, so cache the visible SSIDs
# BEFORE switching the radio to AP. The portal renders these as a <datalist> AND still
# offers free-text entry. Best-effort: an empty cache just means manual entry only.
cache_scan() {
  install -m 600 /dev/null "${SCAN_CACHE}" || return 1
  work_call 6 "${NMCLI}" -g SSID dev wifi list --rescan yes ifname "${1//\\/\\\\}" 2>/dev/null \
    | sed 's/\\:/:/g' \
    | awk 'NF' \
    | sort -u \
    | head -n 50 >"${SCAN_CACHE}" 2>/dev/null || : >"${SCAN_CACHE}"
  log "cached $(wc -l <"${SCAN_CACHE}" 2>/dev/null || echo 0) visible SSID(s) for the portal"
}

write_dns_capture() {
  mkdir -p "${DNS_CAPTURE_DIR}" &&
    printf 'address=/#/%s\n' "${AP_GW}" >"${DNS_CAPTURE_FILE}" || return 1
  log "installed DNS capture (${DNS_CAPTURE_FILE} → ${AP_GW})"
}

remove_dns_capture() { rm -f "${DNS_CAPTURE_FILE}"; }

# Stopping CeraUI frees 0.0.0.0:80 for the portal's 192.168.42.1:80; an explicit stop
# is not reversed by ceralive.service's Restart=always.
# A failed manager-state read is not permission to start a service during shutdown.
# systemctl prints valid states such as "stopping" even with nonzero exit status.
manager_allows_restore() {
  local state rc=0
  state="$(recovery_call 1 "${SYSTEMCTL}" is-system-running 2>/dev/null)" || rc=$?
  case "${state}" in
    stopping) return 1 ;;
    running|degraded|starting|initializing|maintenance) [[ "${rc}" == @(0|1) ]] && return 0 ;;
  esac
  return 2
}

# CeraUI stays owed until it is active, and nothing starts during shutdown; a
# recorded one leaves it owed. Job mode "fail" never replaces a stop queued after
# these reads. ExecStop only queues it (after the portal stops, by Before=); the
# post-stop settle observes.
restore_ceraui() {
  local rc=0
  manager_allows_restore || rc=$?
  case "${rc}" in
    1) return 0 ;;
    2) log "WARN: manager state unknown; CeraUI restoration is still owed"; return 1 ;;
  esac
  if [[ "$1" == unit-stop ]]; then
    with_intent unless_intent shutdown "${SYSTEMCTL}" --no-block --job-mode=fail start "${CERAUI_SERVICE}" >/dev/null ||
      { log "ERROR: could not queue ${CERAUI_SERVICE} restoration"; return 1; }
    return
  fi
  with_intent unless_intent shutdown recovery_call 5 "${SYSTEMCTL}" --job-mode=fail start "${CERAUI_SERVICE}" >/dev/null 2>&1 &&
    recovery_call 2 "${SYSTEMCTL}" is-active --quiet "${CERAUI_SERVICE}" ||
    { log "WARN: ${CERAUI_SERVICE} is not active yet; restoration is still owed"; return 1; }
}

# BindToDevice keeps the portal reachable only through the setup radio. A unit whose
# condition fails still "starts", so only an active socket counts.
start_portal_socket() {
  local rc state
  mkdir -p "$(dirname "${SOCKET_DROPIN}")" \
    && printf '[Socket]\nBindToDevice=%s\n' "${AP_IFACE}" >"${SOCKET_DROPIN}" \
    && work_call 4 "${SYSTEMCTL}" daemon-reload >/dev/null 2>&1 || return 1
  session_wanted || return 1

  if work_call 6 "${SYSTEMCTL}" start "${PORTAL_SOCKET}" >/dev/null 2>&1; then
    work_call 2 "${SYSTEMCTL}" is-active --quiet "${PORTAL_SOCKET}" && return 0
    return 1
  else
    rc=$?
  fi
  # Only a completed start failure with a socket resource error can fall through.
  [[ -n "${WORK_UNTIL}" && "${rc}" == 1 ]] || return 1
  state="$(work_call 3 "${SYSTEMCTL}" show -p ActiveState -p Result "${PORTAL_SOCKET}")" || return 1
  [[ "${state}" == @($'ActiveState=failed\nResult=resources'|$'Result=resources\nActiveState=failed') ]] || return 1
  return 3
}

# Stop the listener (frees port 80) AND any in-flight per-connection instances.
stop_portal_socket() {
  local rc=0
  recovery_call 4 "${SYSTEMCTL}" stop "${PORTAL_SOCKET}" >/dev/null 2>&1 || rc=1
  recovery_call 4 "${SYSTEMCTL}" stop "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1 || rc=1
  return "${rc}"
}

socket_quiet() {
  local state
  state="$(recovery_call 3 "${SYSTEMCTL}" show --all -p ActiveState -p Job "${PORTAL_SOCKET}")" || return 1
  [[ "${state}" == @(ActiveState=inactive|ActiveState=failed)$'\n'@(Job=|Job=0) ||
     "${state}" == @(Job=|Job=0)$'\n'@(ActiveState=inactive|ActiveState=failed) ]]
}

# is-active's nonzero status is not proof that the socket is stopped.
portal_socket_state() {
  if recovery_call 2 "${SYSTEMCTL}" is-active --quiet "${PORTAL_SOCKET}"; then return 0; fi
  if socket_quiet; then return 1; fi
  return 2
}

# Reuse the setup listener only after the previous job, binding and AP UUID
# are gone. Local deletion alone cannot resolve a pending manager operation.
uuid_absent() {
  local row
  while IFS= read -r row; do
    [[ -z "${row}" ]] && continue
    [[ "${row}" =~ ${UUID_RE} && "${row}" != "$1" ]] || return 1
  done <<<"$2"
}

marker_value() { sed -n "s/^$1=//p" "${ACTIVE_FLAG}" 2>/dev/null; }
radio_phy() { readlink -e -- "${SYSFS_NET}/$1/phy80211"; }

atomic_write() {
  local dest="$1" temp
  mkdir -p -- "$(dirname -- "${dest}")" && temp="$(mktemp -- "${dest}.XXXXXX")" || return 1
  if ! printf '%s\n' "$2" >"${temp}" || ! mv -fT -- "${temp}" "${dest}"; then
    rm -f -- "${temp}"
    return 1
  fi
}

# A recorded UUID authorizes only our AP profile. The boot-local marker and the
# live UUID on that radio are additionally required to deactivate it.
owned_ap_uuid() {
  local uuid
  [[ -f "${AP_RECEIPT}" ]] && uuid="$(<"${AP_RECEIPT}")" &&
    [[ "${uuid}" =~ ${UUID_RE} ]] && printf '%s\n' "${uuid}"
}

setup_radio() {
  local uuid="$1" snapshot iface boot current_boot phy live_phy index live_index receipt
  [[ -e "${ACTIVE_FLAG}" || -L "${ACTIVE_FLAG}" ]] || return 1
  snapshot="$(cat "${ACTIVE_FLAG}" 2>/dev/null)" || return 2
  boot="$(sed -n 's/^boot_id=//p' <<<"${snapshot}")"
  current_boot="$(cat "${BOOT_ID_FILE}" 2>/dev/null)" && [[ "${current_boot}" =~ ${UUID_RE} ]] || return 2
  [[ "${boot}" =~ ${UUID_RE} ]] || return 2
  [[ "${boot}" == "${current_boot}" ]] || return 1
  [[ "${uuid}" =~ ${UUID_RE} ]] || return 2
  receipt="$(owned_ap_uuid)" || return 2
  [[ "${receipt}" == "${uuid}" && "$(sed -n 's/^ap_uuid=//p' <<<"${snapshot}")" == "${uuid}" ]] || return 2
  iface="$(sed -n 's/^iface=//p' <<<"${snapshot}")"
  [[ "${iface}" =~ ^[^/:[:space:][:cntrl:]]{1,15}$ && "${iface}" != @(.|..) ]] || return 2
  [[ -d "${SYSFS_NET}" && -r "${SYSFS_NET}" && -x "${SYSFS_NET}" ]] || return 2
  [[ -e "${SYSFS_NET}/${iface}" || -L "${SYSFS_NET}/${iface}" ]] || return 1
  phy="$(sed -n 's/^phy=//p' <<<"${snapshot}")"
  live_phy="$(radio_phy "${iface}")" && [[ -n "${phy}" ]] || return 2
  index="$(sed -n 's/^ifindex=//p' <<<"${snapshot}")"
  live_index="$(cat "${SYSFS_NET}/${iface}/ifindex" 2>/dev/null)" || return 2
  [[ "${index}" =~ ^[1-9][0-9]*$ && "${live_index}" =~ ^[1-9][0-9]*$ ]] || return 2
  [[ "${phy}" == "${live_phy}" && "${index}" == "${live_index}" ]] || return 1
  printf '%s\n' "${iface}"
}

owned_setup_radio() {
  local iface fields
  iface="$(setup_radio "$1")" || return "$?"
  fields="$(recovery_call 2 "${NMCLI}" --escape no -g 802-11-wireless.mode,connection.interface-name \
    connection show uuid "$1" 2>/dev/null)" || return 2
  # A profile now in another known mode is not our hotspot; a blank is unknown.
  [[ "${fields%%$'\n'*}" != @(infrastructure|adhoc|mesh) ]] || return 1
  [[ "${fields}" == $'ap\n'"${iface}" ]] || return 2
  printf '%s\n' "${iface}"
}

owned_active_radio() {
  local iface
  iface="$(setup_radio "$1")" || return "$?"
  joined_on_radio "${iface}" "$1" || return "$?"
  owned_setup_radio "$1"
}

# The worker takes its AP down only on the radio it is about to reuse.
down_setup_ap() {
  local rc=0
  owned_active_radio "$1" >/dev/null || rc=$?
  case "${rc}" in
    0) work_call 5 "${NMCLI}" --wait 3 connection down uuid "$1" >/dev/null 2>&1 ;;
    1) ap_inactive "$1" && return 10; return 2 ;;
    *) return 2 ;;
  esac
}

# A missing device match does not prove the same UUID inactive elsewhere.
ap_inactive() {
  local inventory
  [[ "$1" =~ ${UUID_RE} ]] || return 0
  inventory="$(recovery_call 1 "${NMCLI}" -t -f UUID connection show --active 2>/dev/null)" &&
    uuid_absent "$1" "${inventory}"
}

# The recorded UUID is our hotspot only while it is an AP-mode profile; each
# action proves that right before it and leaves a repurposed profile alone.
# Only a known mode is an answer; an empty or unrecognised reply proves nothing.
ap_mode() {
  local mode
  mode="$(recovery_call 2 "${NMCLI}" -g 802-11-wireless.mode connection show uuid "$1" 2>/dev/null)" &&
    [[ "${mode}" == @(ap|infrastructure|adhoc|mesh) ]] && printf '%s\n' "${mode}"
}

# Only a confirmed inactive (or repurposed) AP counts as down.
ap_down() {
  local mode
  ap_inactive "$1" && return 0
  mode="$(ap_mode "$1")" || return 1
  [[ "${mode}" == ap ]] || return 0
  "${TIMEOUT_BIN}" --kill-after=1 5 "${NMCLI}" --wait 3 connection down uuid "$1" >/dev/null 2>&1
  ap_inactive "$1"
}

# NM deactivates a deleted profile if it is still up. A stop or shutdown
# recorded before the delete keeps the profile, as the stop modes do.
delete_ap() {
  local inventory mode
  inventory="$(recovery_call 2 "${NMCLI}" -t -f UUID connection show 2>/dev/null)" &&
    uuid_absent '' "${inventory}" || return 1
  uuid_absent "$1" "${inventory}" && return 0
  mode="$(ap_mode "$1")" || return 1
  [[ "${mode}" == ap ]] || return 0
  with_intent intent_op delete-ap "$2" "$1" >/dev/null 2>&1 &&
    inventory="$(recovery_call 1 "${NMCLI}" -t -f UUID connection show 2>/dev/null)" &&
    uuid_absent "$1" "${inventory}"
}

# The one closing routine. Its steps are idempotent and ordered so a hotspot is
# never left without its page: the AP goes first (while that is unconfirmed the
# pair stays intact), then the listener, residue and CeraUI. Ownership records
# go last, so whatever is still owed stays visible to the next settle; 0 means
# the mode's end state is confirmed. The stop modes keep the AP profile and
# the records for the next start; retry keeps the marker as a radio hint.
close_setup() {
  local mode="$1" intent="${2:-${session_intent}}" uuid owed=0 rc=0
  uuid="$(owned_ap_uuid)" || { [[ ! -e "${AP_RECEIPT}" ]] || return 1; }
  if [[ -n "${uuid}" ]]; then
    if [[ "${mode}" == @(retry|recover|teardown) ]] && ! delete_ap "${uuid}" "${intent}"; then owed=1; fi
    if ! ap_down "${uuid}"; then
      # While the AP may be up its page must be too: reopen one a handoff
      # drained, unless shutting down.
      if [[ -e "${SOCKET_DROPIN}" ]] && ! recovery_call 2 "${SYSTEMCTL}" is-active --quiet "${PORTAL_SOCKET}" &&
        ! with_intent unless_intent shutdown recovery_call 4 "${SYSTEMCTL}" --job-mode=fail start "${PORTAL_SOCKET}" >/dev/null 2>&1; then
        log "WARN: could not reopen the setup page"
      fi
      return 1
    fi
  fi

  case "${mode}" in
    unit-stop)
      "${SYSTEMCTL}" --no-block --job-mode=replace stop "${PORTAL_SOCKET}" >/dev/null ||
        { log "ERROR: could not queue ${PORTAL_SOCKET} stop"; rc=1; }
      "${SYSTEMCTL}" --no-block --job-mode=replace stop "${PORTAL_SERVICE_GLOB}" >/dev/null ||
        { log "ERROR: could not queue portal handler stops"; rc=1; } ;;
    shutdown)
      "${SYSTEMCTL}" --no-block stop "${PORTAL_SOCKET}" "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1 ||
        rc=1 ;;
    *) stop_portal_socket && socket_quiet || rc=1 ;;
  esac
  # The binding goes only with a listener that is confirmed to be going away.
  if (( rc == 0 )); then rm -f -- "${SOCKET_DROPIN}" "${DNS_CAPTURE_FILE}" || return 1; else owed=1; fi
  if [[ "${mode}" != @(shutdown|retry) ]]; then restore_ceraui "${mode}" || owed=1; fi
  (( owed == 0 )) || return 1

  with_intent intent_op complete "${intent}" "${mode}" || [[ "$?" == 2 ]]
}

# 0 (radio printed): our AP is up on its recorded radio and the listener is
# active; 1: not serving; 2: unknown.
setup_serving() {
  local iface
  [[ -e "${ACTIVE_FLAG}" ]] || return 1
  iface="$(owned_active_radio "$(marker_value ap_uuid)")" || return "$?"
  portal_socket_state || return "$?"
  printf '%s\n' "${iface}"
}

# A handler can die between writing a receipt and queueing its worker.
# Exclude launches through the manager snapshot and deletion. If the fixed
# unit is still loaded (including its post-stop hook), defer to the next pass.
sweep_handoffs() (
  local fd loaded cutoff
  [[ "${CONNECT_RUNTIME_MAX}" =~ ^[1-9][0-9]*$ ]] || return
  exec {fd}<"${STATE_DIR}" && flock -n "${fd}" || return
  loaded="$(recovery_call 2 "${SYSTEMCTL}" list-units --all --plain --no-legend \
    ceralive-provision-connect.service)" || return
  [[ -z "${loaded}" ]] || return
  cutoff=$(( EPOCHSECONDS - CONNECT_RUNTIME_MAX - 1 ))
  recovery_call 2 find -P "${STATE_DIR}" -maxdepth 1 -regextype posix-extended \
    -regex '.*/handoff\.[a-zA-Z0-9]{10}' -type f ! -newermt "@${cutoff}" -delete
) >/dev/null 2>&1

# The reconcile step of the post-stop hooks and the settle service: keep a
# wanted, serving session, change nothing on unknown evidence, and close any
# other session by its recorded intent; a requested teardown stays owed on
# /data while a stop or shutdown is recorded. Callers hold the lock, so a
# pending transition has lost its process. Unlike ExecStop this may wait, so it
# finishes a manual stop in blocking mode.
settle_session() {
  local pending='' rc=0 mode intent
  # Derive the mode and the final comparison from the same atomic record.
  intent="$(with_intent intent_op snapshot)" || return 1
  mode="${intent%%$'\n'*}"
  if [[ "${mode}" == open ]]; then mode=recover; fi
  if [[ -e "${TEARDOWN_FLAG}" && "${mode}" == recover ]]; then mode=teardown; fi
  if [[ "${mode}" == unit-stop ]]; then mode=stop; fi
  if [[ -f "${PENDING}" ]]; then pending="$(<"${PENDING}")"; fi
  if [[ "${pending}" == worker:* ]]; then discard_submission "${pending#worker:}" || true; fi
  # A completed teardown no longer owns a subsequently armed force flag.
  if [[ ! -e "${TEARDOWN_FLAG}" && ! -e "${ACTIVE_FLAG}" && ! -e "${AP_RECEIPT}" && ! -e "${PENDING}" ]] &&
    with_intent intent_op settled "${intent}"; then
    remove_dns_capture
    return
  fi
  if [[ "${mode}" != teardown ]] && session_wanted && [[ ! -e "${PENDING}" ]]; then
    setup_serving >/dev/null || rc=$?
    case "${rc}" in 0) return 0 ;; 2) return 1 ;; esac
  fi
  close_setup "${mode}" "${intent}"
}

# Hands what is still owed to the retrying unit. Job mode "fail" never
# displaces a pending shutdown.
queue_settle() {
  "${SYSTEMCTL}" --no-block --job-mode=fail start "${SETTLE_SERVICE}" >/dev/null 2>&1 && return
  log "WARN: could not queue ${SETTLE_SERVICE}"
  return 1
}

# Mark teardown owed without overwriting an outstanding request. If this
# fails, the published pending teardown still tells settlement what to do.
request_teardown() {
  if [[ ! -e "${TEARDOWN_FLAG}" && ! -L "${TEARDOWN_FLAG}" ]]; then
    (set -C; : >"${TEARDOWN_FLAG}") && return 0
  fi
  [[ -f "${TEARDOWN_FLAG}" && ! -L "${TEARDOWN_FLAG}" ]]
}

# Ends setup by teardown, which stays owed on /data until it completes. A
# recorded stop or shutdown is newer than the caller and rules this close.
finish_teardown() {
  with_intent intent_op teardown "${session_intent}" >/dev/null || [[ "$?" == 2 ]] || return 1
  settle_session
}

# --- AP bring-up (NetworkManager native AP mode) + portal -----------------------
bring_up_ap() {
  local retry="${1:-}" previous previous_phy previous_index previous_mac rows row fallback=''
  local iface index mac phy protect_uplink=yes rc ap_uuid
  local override="${AP_IFACE}"
  local -A attempted_phys=()
  previous="$(marker_value iface)"
  previous_phy="$(marker_value phy)"
  previous_index="$(marker_value ifindex)"
  previous_mac="$(marker_value perm_mac)"
  # Force bypasses boot connectivity, not PHY occupancy or retry protection.
  if [[ -z "${retry}" && -e "${FORCE_FLAG}" ]]; then protect_uplink=''; fi
  if rows="$(work_call 6 "${WIFI_SELECT}" ap-radios)" && [[ -n "${rows}" && ( -z "${retry}" || -n "${previous_phy}" ) ]]; then
    # A blank final row is a sentinel for the verified previous radio, if listed.
    while IFS= read -r row; do
      IFS=$'\t' read -r iface index mac <<<"${row:-${fallback}}"
      [[ -n "${iface}" && ( -z "${override}" || "${iface}" == "${override}" ) ]] || continue
      # Neither value can be written as a literal systemd BindToDevice assignment.
      [[ "${iface}" != '*' && "${iface}" != *\\ ]] || continue
      [[ -n "${retry}" || -z "${previous}" || "${iface}" == "${previous}" ]] || continue
      phy="$(radio_phy "${iface}")" || continue
      if [[ -n "${retry}" && -n "${row}" ]]; then
        if [[ "${iface}" == "${previous}" ]]; then
          if [[ "${phy}" == "${previous_phy}" && "${index}" == "${previous_index}" && "${mac}" == "${previous_mac}" ]]; then
            fallback="${row}"
          fi
          continue
        fi
        [[ "${phy}" != "${previous_phy}" ]] || continue
      fi
      [[ -n "${row}" || "${phy}" == "${previous_phy}" ]] || continue
      [[ -z "${attempted_phys[$phy]+x}" ]] || continue
      session_wanted || break
      if [[ -n "${protect_uplink}" ]] && ! offline; then break; fi
      if [[ -n "${retry}" ]] && ! worker_can_attempt; then break; fi
      work_call 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" || continue
      cache_scan "${iface}"
      if [[ -n "${protect_uplink}" ]] && ! offline; then break; fi
      IFS= read -r ap_uuid </proc/sys/kernel/random/uuid && [[ "${ap_uuid}" =~ ${UUID_RE} ]] || break
      if [[ -n "${retry}" ]]; then
        worker_can_attempt || break
        attempted_phys["${phy}"]=1
      fi
      if activate_ap "${row:-${fallback}}" "${phy}" "${protect_uplink}"; then
        with_intent intent_op complete "${session_intent}" serving && return 0
        rc=1
      else
        rc=$?
      fi
      # Only a radio-specific failure moves on to another radio.
      [[ "${rc}" == 3 ]] && session_wanted && close_setup retry || break
    done <<<"${rows}"$'\n'
  fi
  log "no safe AP radio; setup hotspot not started"
  # A transition that already touched setup ends settled.
  if [[ -e "${PENDING}" ]]; then settle_session; return 1; fi
}

worker_can_attempt() {
  local left
  left="$(work_time_left)" && (( left >= 8 ))
}

activate_ap() {
  local iface index mac phy="$2" protect_uplink="$3" ssid rc boot marker
  IFS=$'\t' read -r iface index mac <<<"$1"
  boot="$(cat "${BOOT_ID_FILE}" 2>/dev/null)" && [[ -n "${boot}" ]] || return 1
  session_wanted || return 1
  if [[ ! -e "${PENDING}" ]]; then atomic_write "${PENDING}" start || return 1; fi
  [[ ! -e "${AP_RECEIPT}" ]] && atomic_write "${AP_RECEIPT}" "${ap_uuid}" || return 1
  ssid="$(ap_ssid)"
  log "starting provisioning AP on ${iface} (gateway ${AP_GW}/${AP_PREFIX}, WPA2)"

  # NM's shared dnsmasq reads the capture at activation time.
  write_dns_capture || return 1

  # The profile is autoconnect=no; it is never selected automatically on reboot.
  # Both worker streams reach the journal. nmcli diagnostics can echo profile values.
  if ! work_call 5 "${NMCLI}" connection add \
      type wifi ifname "${iface}" con-name "${AP_CON_NAME}" \
      autoconnect no ssid "${ssid}" \
      802-11-wireless.mode ap 802-11-wireless.band bg \
      ipv4.method shared ipv4.addresses "${AP_GW}/${AP_PREFIX}" \
      wifi-sec.key-mgmt wpa-psk wifi-sec.psk "${AP_PASSPHRASE}" connection.uuid "${ap_uuid}" >/dev/null 2>&1; then
    return 1
  fi

  # Profile creation does not use the radio. Recheck immediately before up.
  rc=0
  if ! session_wanted || { [[ -n "${protect_uplink}" ]] && ! offline; }; then
    rc=1
  elif [[ "$(radio_phy "${iface}")" != "${phy}" ]]; then
    rc=3
  else
    work_call 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" || rc=$?
  fi
  (( rc == 0 )) || return "${rc}"

  # Publish the complete instance before activation so a lost activation reply
  # can still be unwound using the same ownership rule.
  printf -v marker 'ssid=%s\ngateway=%s\niface=%s\nboot_id=%s\ncon=%s\nuser_con=%s\nphy=%s\nifindex=%s\nperm_mac=%s\nap_uuid=%s' \
    "${ssid}" "${AP_GW}" "${iface}" "${boot}" "${AP_CON_NAME}" "${USER_CON_NAME}" "${phy}" "${index}" "${mac}" "${ap_uuid}"
  atomic_write "${ACTIVE_FLAG}" "${marker}" && session_wanted || return 1
  rc=0
  work_call 14 "${NMCLI}" connection up uuid "${ap_uuid}" >/dev/null 2>&1 || rc=$?
  if (( rc != 0 )); then
    if [[ -n "${WORK_UNTIL}" && "${rc}" == 4 ]]; then return 3; fi
    return 1
  fi

  if [[ -n "${protect_uplink}" ]] && ! no_other_uplink "${iface}"; then return 1; fi

  # Hand port 80 from CeraUI to the captive portal.
  AP_IFACE="${iface}"
  if [[ -n "${WORK_UNTIL}" ]]; then worker_can_attempt || return 1; fi
  session_wanted && work_call 4 "${SYSTEMCTL}" stop "${CERAUI_SERVICE}" >/dev/null 2>&1 &&
    session_wanted || return 1
  start_portal_socket || return "$?"
  log "provisioning AP active — captive portal on ${AP_GW}:80 (marker ${ACTIVE_FLAG})"
}

# --- stop / shutdown / teardown: record the intent, then close ----------------
# The stop modes RETAIN the AP profile + the /data flags so the next boot
# re-evaluates the trigger; the factory-reset force flag is NOT cleared here.
# Teardown (MAC6 end-state) also deletes the setup profile and clears the flags.
stop_ap() {
  local mode="$1" intent="$2"
  # A stop while the manager is shutting down never restores CeraUI.
  if [[ "${mode}" == @(unit-stop|recover) &&
        "$(recovery_call 1 "${SYSTEMCTL}" is-system-running 2>/dev/null)" == stopping ]]; then
    mode=shutdown
    intent="$(with_intent intent_op upgrade "${intent}")" || { [[ "$?" == 2 ]]; return; }
  fi
  # A command run from a shell has no unit to retry it.
  if [[ "${mode}" == @(stop|teardown) ]]; then queue_settle; fi
  if ! lock_session; then
    queue_settle
    return 1
  fi
  with_intent intent_op check "${intent}" || { [[ "$?" == 2 ]]; return; }
  log "stopping provisioning AP (mode=${mode})"
  if [[ "${mode}" == teardown ]]; then settle_session; return; fi
  close_setup "${mode}" "${intent}" || { log "WARN: setup cleanup is incomplete; ownership retained"; return 1; }
}

# --- credential-handoff worker (detached; runs in its own transient unit) ------
# The detached worker switches the marker radio from AP to client mode.
bounded_connect() {
  work_call "${CONNECT_HARD_TIMEOUT}" "${NMCLI}" --wait "${CONNECT_WAIT}" connection up uuid "$1" ifname "${2//\\/\\\\}" >/dev/null 2>&1
}

discard_submission() {
  local autoconnect
  # A late invocation or a lost modify reply must not delete a saved station.
  autoconnect="$(recovery_call 2 "${NMCLI}" -g connection.autoconnect connection show uuid "$1" 2>/dev/null)" ||
    return 1
  [[ "${autoconnect}" == no ]] || return 1
  if recovery_call 4 "${NMCLI}" connection delete uuid "$1" >/dev/null 2>&1; then return 0; fi
  log "WARN: could not remove failed setup profile"
  return 1
}

# A reply without the radio's own row proves nothing about it.
joined_on_radio() {
  local devices
  devices="$(recovery_call 2 env LC_ALL=C.UTF-8 "${NMCLI}" --mode multiline --terse --escape no \
    --fields GENERAL.DEVICE,GENERAL.CON-UUID device show 2>/dev/null)" || return 2
  JOIN_DEVICE="GENERAL.DEVICE:${1//\\/\\\\}" awk -v uuid="$2" -v uuid_re="${UUID_RE}" '
    /^$/ && !pending { next }
    /^GENERAL.DEVICE:.+/ && !pending {
      dev=$0
      if (seen[dev]++) invalid=1
      pending=1; next
    }
    /^GENERAL.CON-UUID:/ && pending {
      value=substr($0,18)
      if (value!="" && value !~ uuid_re) invalid=1
      if (dev==ENVIRON["JOIN_DEVICE"]) { listed=1; found=(value==uuid) }
      pending=0; next
    }
    { invalid=1 }
    END { if (invalid || pending || !listed) exit 2; exit !found }
    ' <<<"${devices}"
}

station_has_connectivity() {
  local iface="$1" states v4 v6 family state
  states="$(work_call 3 env LC_ALL=C.UTF-8 "${NMCLI}" --escape no \
    -g GENERAL.IP4-CONNECTIVITY,GENERAL.IP6-CONNECTIVITY device show "${iface//\\/\\\\}" 2>/dev/null)" ||
    return 1
  [[ "${states}" == *$'\n'* ]] || return 1
  v4="${states%%$'\n'*}" v6="${states#*$'\n'}"
  for family in 4 6; do
    if [[ "${family}" == 4 ]]; then state="${v4}"; else state="${v6}"; fi
    [[ "${state}" =~ ^[0-4](\ |$) && "${state}" != *$'\n'* ]] || continue
    work_call 2 "${IP_BIN}" -o "-${family}" address show dev "${iface}" scope global |
      awk '$3 ~ /^inet6?$/ && $0 !~ / (tentative|dadfailed|deprecated)( |$)/ {found=1} END {exit !found}' ||
      continue
    if [[ "${state:0:1}" == [234] ]] ||
      work_call 2 "${IP_BIN}" "-${family}" route show default dev "${iface}" | grep -q '^default '; then
      return 0
    fi
  done
  return 1
}

verified_join() {
  [[ "$(radio_phy "$1")" == "$2" ]] &&
    station_has_connectivity "$1" &&
    joined_on_radio "$1" "$3"
}

# A failed reply can follow a completed save. Read back live state once,
# without retrying the write. This cannot prove persistence across reboot.
submission_saved() {
  local profile
  profile="$(work_call 2 "${NMCLI}" -g connection.uuid,connection.autoconnect,802-11-wireless.ssid \
    connection show uuid "$1" 2>/dev/null)" || return 1
  [[ -n "$2" && "${profile}" == "$1"$'\nyes\n'"$2" ]]
}

connect_target() {
  local con="$1" ap_uuid="$2" iface index mac phy attempt_ssid now autoconnect active_rc=0
  local down_rc=1 submission_removed=yes
  command -v "${TIMEOUT_BIN}" >/dev/null 2>&1 || return 1
  if ! now="$(uptime_seconds)"; then
    discard_submission "${con}"
    return 1
  fi
  # 28s unwind + 4s submitted-profile removal + 5s CeraUI + 1s margin.
  WORK_UNTIL=$(( now + CONNECT_RUNTIME_MAX - 38 ))
  lock_session "$(( WORK_UNTIL - now ))" || return 1
  if ! session_wanted || [[ -e "${PENDING}" ]]; then
    discard_submission "${con}"
    return 1
  fi
  if ! attempt_ssid="$(work_call 3 "${NMCLI}" -g 802-11-wireless.ssid connection show uuid "${con}" 2>/dev/null)"; then
    discard_submission "${con}"
    return 1
  fi
  autoconnect="$(work_call 2 "${NMCLI}" -g connection.autoconnect connection show uuid "${con}" 2>/dev/null)" ||
    return 1
  [[ "${autoconnect}" == no ]] || return 1
  log "credential handoff: attempting to join the target network"

  # Let the browser receive the "connecting…" page before we drop the AP that is
  # carrying its connection.
  if ! work_call 3 sleep "${CONNECT_FLUSH_DELAY}" || ! iface="$(owned_setup_radio "${ap_uuid}")"; then
    log "could not verify the setup AP identity; leaving the portal untouched"
    discard_submission "${con}"
    return 1
  fi
  joined_on_radio "${iface}" "${ap_uuid}" || active_rc=$?
  if [[ "${active_rc}" == 2 ]]; then
    discard_submission "${con}"
    return 1
  fi
  index="$(marker_value ifindex)"
  mac="$(marker_value perm_mac)"
  phy="$(marker_value phy)"
  # A pending record outlives a killed process, including an interrupted retry
  # with a different AP UUID. Normal completion clears it under the same lock.
  if ! session_wanted || ! atomic_write "${PENDING}" "worker:${con}"; then
    discard_submission "${con}"
    return 1
  fi
  # Drain accepted requests before the radio changes mode.
  if stop_portal_socket && session_wanted; then
    down_rc=0
    down_setup_ap "${ap_uuid}" || down_rc=$?
  fi

  if [[ "${down_rc}" == 0 && -n "${phy}" && "$(radio_phy "${iface}")" == "${phy}" ]] &&
    work_call 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" &&
    session_wanted &&
    bounded_connect "${con}" "${iface}" &&
    verified_join "${iface}" "${phy}" "${con}" &&
    session_wanted &&
    { work_call 4 "${NMCLI}" connection modify uuid "${con}" connection.autoconnect yes >/dev/null 2>&1 ||
      { submission_saved "${con}" "${attempt_ssid}" && verified_join "${iface}" "${phy}" "${con}"; }; }; then
    log "joined target network on ${iface}; finalising provisioning teardown"
    finish_teardown
    return "$?"
  fi

  # FAILURE / TIMEOUT — wrong passphrase, no DHCP, or a wedged join. Delete the bad
  # profile (so it neither lingers nor suppresses a re-trigger), record the reason,
  # and re-arm the AP for a retry. Never leave the device headless-dead.
  log "join FAILED on ${iface}; checking for a safe retry radio"
  discard_submission "${con}" || submission_removed=''
  if session_wanted; then
    atomic_write "${ERROR_MARKER}" "ssid=${attempt_ssid}"$'\nreason=auth_or_timeout'
    # A completed deactivation error (5) or no active match (10) blocks the
    # join but can be superseded by the independent unwind. A timeout cannot.
    if [[ -n "${submission_removed}" && "${down_rc}" == @(0|5|10) ]] && close_setup retry; then
      bring_up_ap retry
      exit 1
    fi
  fi
  settle_session
  exit 1
}

main() {
  local cmd="${1:-start}" receipt submission ap_uuid session_intent started phase
  if [[ "${cmd}" == service-stop ]]; then cmd=unit-stop; fi
  case "${cmd}" in
    admit) with_intent intent_op admit; exit "$?" ;;
    start|recover-start)
      session_intent="$(with_intent intent_op entry)" || exit 1
      phase="${session_intent%%$'\n'*}"
      session_intent="${session_intent#*$'\n'}"
      if [[ "${cmd}" == start ]]; then started="$(uptime_seconds)"; fi ;;
    stop|shutdown|unit-stop|teardown)
      [[ ! -L "${STATE_DIR}" ]] && (umask 077; mkdir -p -- "${STATE_DIR}") || exit 1
      session_intent="$(with_intent intent_op "${cmd}")" || exit 1 ;;
  esac
  secure_portal_state || die "could not secure setup state"
  if [[ "${cmd}" == @(start|settle) ]]; then sweep_handoffs; fi
  # ExecStopPost needs the same receipt even if connect dies before taking
  # the session lock. Only that hook consumes it.
  if [[ "${cmd}" == @(connect|recover-worker) ]]; then
    [[ "${2:-}" =~ ^handoff\.[a-zA-Z0-9]{10}$ ]] || exit 1
    receipt="${STATE_DIR}/$2"
    [[ -f "${receipt}" && ! -L "${receipt}" ]] || exit 1
    IFS=' ' read -r submission ap_uuid <"${receipt}" || exit 1
    [[ "${submission}" =~ ${UUID_RE} && "${ap_uuid}" =~ ${UUID_RE} && "${submission}" != "${ap_uuid}" ]] ||
      die "connect requires distinct submission and AP UUIDs"
  fi
  case "${cmd}" in
    shutdown|stop|unit-stop|teardown) stop_ap "${cmd}" "${session_intent}"; exit "$?" ;;
    # Post-stop hook of ceralive-provision.service: the unit is down, so its
    # session is not wanted. What it cannot settle goes to the settle service.
    recover-start)
      if ! session_wanted; then lock_session && settle_session && with_intent intent_op settled && exit 0
      elif session_intent="$(with_intent intent_op recover "${session_intent}")"; then
        stop_ap recover "${session_intent}" && exit 0
      fi
      queue_settle; exit "$?" ;;
    # Post-stop hook of the credential worker. Even a worker that never took
    # the lock leaves no unsaved submission behind.
    recover-worker)
      rm -f -- "${receipt}" || exit 1
      discard_submission "${submission}" || true
      lock_session && settle_session && with_intent intent_op settled && exit 0
      queue_settle; exit "$?" ;;
    settle) lock_session && settle_session && with_intent intent_op settled; exit "$?" ;;
    connect)
      # If the boot ID or state cannot be read, we still know which
      # unsaved submission to discard from the validated receipt.
      if ! session_intent="$(with_intent intent_op snapshot)"; then
        discard_submission "${submission}"
        exit 1
      fi
      connect_target "${submission}" "${ap_uuid}"; exit "$?" ;;
    start)    ;;
    *)        die "unknown command: ${cmd} (use: start | stop | teardown | settle | connect <receipt>)" ;;
  esac
  # Nobody retries a start, so it waits out the longest holder, a join.
  lock_session "${CONNECT_RUNTIME_MAX}" || exit 1

  if ! session_wanted || [[ -e "${PENDING}" ]]; then settle_session || exit 1; fi
  # An unfinished request at entry is a closure to finish, not permission
  # to restart. A later explicit start may consume its completed generation.
  if [[ "${phase}" == pending ]]; then return 0; fi
  session_intent="$(with_intent intent_op clear "${session_intent}")" || { [[ "$?" == 2 ]]; return; }
  # Teardown still owed, even from before a reboot, ends the last session. If it
  # fails, the owned session is closed once more, serving or not, as the released
  # portal would; its flags go only then. A second failure is left to recovery.
  if [[ -e "${TEARDOWN_FLAG}" ]] && ! settle_session; then
    close_setup teardown "${session_intent}" || exit 1
    session_wanted || return 0
  fi

  local iface rc=0 uplink=0
  iface="$(setup_serving)" || rc=$?
  case "${rc}" in
    0)
      # The AP may account for NM's entire global connectivity reading. Unknown
      # evidence must not close an already-serving setup, either.
      no_other_uplink "${iface}" || uplink=$?
      if [[ "${uplink}" == 1 && ! -e "${FORCE_FLAG}" ]]; then
        finish_teardown
        return "$?"
      fi
      log "setup already serving on ${iface}"
      return 0 ;;
    2)
      log "setup state unknown; leaving the current session to the settle service"
      queue_settle
      return 0 ;;
  esac
  if [[ -e "${ACTIVE_FLAG}" || -e "${AP_RECEIPT}" ]]; then
    close_setup recover || exit 1
  else
    remove_dns_capture
  fi

  normalize_legacy_portal_profile
  if should_start_portal "${started}"; then
    bring_up_ap
    return "$?"
  fi
  log "provisioning portal not started"
  return 0
}

# A slow successful manager read may have overlapped a writer which timed
# out on our session lock. Never acknowledge its unfinished work.
main "$@" || exit "$?"
if [[ "${1:-start}" == start ]]; then with_intent intent_op settled; fi
