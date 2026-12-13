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
#   (`ceralive-provision connect <submission-uuid> <ap-uuid>` via `systemd-run`, so it survives the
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
#   Plain `systemctl stop` runs ExecStop=`stop`, a link-down + portal-down clean stop
#   that RETAINS the AP profile + the factory-reset flags so the next boot re-evaluates
#   the trigger and does NOT silently disarm a pending factory reset.
#
# This is a standalone DEVICE script: it does NOT source the repo lib/common.sh
# (not present on the device). NOT `set -e`: the trigger probes are EXPECTED to fail
# transiently (NM still settling) and are evaluated explicitly in a grace loop.
#
# shellcheck shell=bash

set -uo pipefail

PROG="ceralive-provision"

log()  { logger -t "${PROG}" -- "$*" 2>/dev/null || true; echo "${PROG}: $*"; }
die()  { log "FATAL: $*"; exit 1; }

# --- config / test seams (overridable for the offline proof harness) ----------
NMCLI="${NMCLI:-nmcli}"
IP_BIN="${IP_BIN:-ip}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
SYSTEMD_RUN="${SYSTEMD_RUN:-systemd-run}"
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
REVOKED="${ACTIVE_FLAG}.revoked"
PENDING="${ACTIVE_FLAG}.pending"

session_wanted() { [[ ! -e "${REVOKED}" ]]; }

lock_session() {
  local lock_fd
  mkdir -p -- "$(dirname -- "${ACTIVE_FLAG}")" &&
    exec {lock_fd}>"${ACTIVE_FLAG}.lock" &&
    flock -w 1 "${lock_fd}" || { log "setup transition is busy"; return 1; }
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
  if "${NMCLI}" connection modify uuid "${matches[0]}" connection.interface-name ""; then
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

  local admission=0
  profiles_allow_setup || admission=$?
  if (( admission != 0 )); then
    log "stored Wi-Fi profile or incomplete evidence; not starting setup"
    return "${admission}"
  fi

  log "no saved Wi-Fi profile can block setup; waiting up to ${GRACE_SECONDS}s for connectivity"
  local waited=0
  while [ "${waited}" -lt "${GRACE_SECONDS}" ]; do
    session_wanted || return 1
    if have_connectivity; then
      log "connectivity detected after ${waited}s → portal not needed"
      return 1
    fi
    sleep "${POLL_INTERVAL}"
    waited=$(( waited + POLL_INTERVAL ))
  done

  # Recheck at the deadline, including when a profile was saved during grace.
  offline && profiles_allow_setup
}

# --- captive-portal support ----------------------------------------------------

# Single-radio devices cannot scan while in AP mode, so cache the visible SSIDs
# BEFORE switching the radio to AP. The portal renders these as a <datalist> AND still
# offers free-text entry. Best-effort: an empty cache just means manual entry only.
cache_scan() {
  mkdir -p "${STATE_DIR}"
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

start_ceraui() {
  local rc=0
  if [[ -e "${REVOKED}" && "$(<"${REVOKED}")" == shutdown ]]; then return 0; fi
  manager_allows_restore || rc=$?
  if [[ "${rc}" == 1 ]]; then return 0; fi
  [[ "${rc}" == 0 ]] || return 1
  recovery_call 5 "${SYSTEMCTL}" start "${CERAUI_SERVICE}" >/dev/null 2>&1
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
  [[ "${fields}" == $'ap\n'"${iface}" ]] || return 2
  printf '%s\n' "${iface}"
}

owned_active_radio() {
  local iface
  iface="$(setup_radio "$1")" || return "$?"
  joined_on_radio "${iface}" "$1" || return "$?"
  owned_setup_radio "$1"
}

down_setup_ap() {
  local rc=0
  owned_active_radio "$1" >/dev/null || rc=$?
  case "${rc}" in
    0) ;;
    1) ap_inactive "$1" && return 10; return 2 ;;
    *) return 2 ;;
  esac
  if [[ -n "${WORK_UNTIL}" ]]; then
    work_call 5 "${NMCLI}" --wait 3 connection down uuid "$1" >/dev/null 2>&1
    return "$?"
  fi
  "${TIMEOUT_BIN}" --kill-after=1 5 "${NMCLI}" --wait 3 connection down uuid "$1" >/dev/null 2>&1
}

# A missing device match does not prove the same UUID inactive elsewhere.
ap_inactive() {
  local inventory
  [[ "$1" =~ ${UUID_RE} ]] || return 0
  inventory="$(recovery_call 1 "${NMCLI}" -t -f UUID connection show --active 2>/dev/null)" &&
    uuid_absent "$1" "${inventory}"
}

# Cold startup may clean an inactive saved AP after a crash. No marker or
# display name is sufficient to delete an active or unrecorded profile.
remove_owned_ap() {
  local uuid="$1" inventory mode
  [[ "${uuid}" =~ ${UUID_RE} && "$(owned_ap_uuid)" == "${uuid}" ]] || return 1
  inventory="$(recovery_call 2 "${NMCLI}" -t -f UUID connection show 2>/dev/null)" || return 1
  uuid_absent '' "${inventory}" || return 1
  if ! uuid_absent "${uuid}" "${inventory}"; then
    inventory="$(recovery_call 2 "${NMCLI}" -t -f UUID connection show --active 2>/dev/null)" &&
      uuid_absent '' "${inventory}" || return 1
    if ! uuid_absent "${uuid}" "${inventory}"; then
      [[ "${2:-}" == allow-active ]] && owned_active_radio "${uuid}" >/dev/null || return 1
    else
      mode="$(recovery_call 2 "${NMCLI}" -g 802-11-wireless.mode connection show uuid "${uuid}" 2>/dev/null)" ||
        return 1
      [[ "${mode}" == ap ]] || return 1
    fi
    recovery_call 4 "${NMCLI}" connection delete uuid "${uuid}" >/dev/null 2>&1 || return 1
    inventory="$(recovery_call 1 "${NMCLI}" -t -f UUID connection show 2>/dev/null)" &&
      uuid_absent "${uuid}" "${inventory}" || return 1
  fi
  inventory="$(recovery_call 1 "${NMCLI}" -t -f UUID connection show --active 2>/dev/null)" &&
    uuid_absent "${uuid}" "${inventory}" || return 1
  # Keep the receipt until the caller has also settled the listener.
  [[ "$(owned_ap_uuid)" == "${uuid}" ]]
}

# Resolve the radio first, then release the listener and its ownership records.
# A failed NM observation must not turn an intact pair into a dead hotspot.
# "retry" keeps the old radio identity only as a candidate hint.
cleanup_setup() {
  local mode="$1" uuid rc=0 incomplete=0
  uuid="$(owned_ap_uuid)" || { [[ ! -e "${AP_RECEIPT}" ]] || return 1; }
  if [[ -n "${uuid}" ]]; then
    case "${mode}" in
      unit-stop|shutdown|stop)
        down_setup_ap "${uuid}" || rc=$?
        if [[ "${rc}" != @(0|10) ]]; then
          # A reply can be lost after a completed down. No match is not guessed.
          ap_inactive "${uuid}" || return 1
        fi ;;
      *)
        if ! remove_owned_ap "${uuid}" allow-active; then
          ap_inactive "${uuid}" || return 1
          incomplete=1
        fi ;;
    esac
  fi

  rc=0
  case "${mode}" in
    unit-stop)
      "${SYSTEMCTL}" --no-block --job-mode=replace stop "${PORTAL_SOCKET}" >/dev/null ||
        { log "ERROR: could not queue ${PORTAL_SOCKET} stop"; rc=1; }
      "${SYSTEMCTL}" --no-block --job-mode=replace stop "${PORTAL_SERVICE_GLOB}" >/dev/null ||
        { log "ERROR: could not queue portal handler stops"; rc=1; } ;;
    shutdown)
      "${SYSTEMCTL}" --no-block stop "${PORTAL_SOCKET}" "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1 ||
        rc=1 ;;
    *)
      stop_portal_socket || rc=1
      if ! socket_quiet; then
        # No alternate may use a socket with a pending or unreadable job.
        # The AP is already down; remove the binding and order CeraUI after
        # the stops if the manager accepted them.
        if (( rc == 0 )); then
          rm -f -- "${SOCKET_DROPIN}" "${DNS_CAPTURE_FILE}"
          if manager_allows_restore; then
            "${SYSTEMCTL}" --no-block --job-mode=fail start "${CERAUI_SERVICE}" >/dev/null || true
          fi
        fi
        return 1
      fi
      if (( rc != 0 )); then incomplete=1; rc=0; fi ;;
  esac
  if (( rc != 0 )); then
    # Queue restoration after any accepted stops, without overriding shutdown.
    if [[ "${mode}" == unit-stop ]] && manager_allows_restore; then
      "${SYSTEMCTL}" --no-block --job-mode=fail start "${CERAUI_SERVICE}" >/dev/null || true
    fi
    return 1
  fi
  rm -f -- "${SOCKET_DROPIN}" "${DNS_CAPTURE_FILE}" || return 1
  if (( incomplete != 0 )); then
    # The AP and listener are confirmed down; do not let residue block CeraUI.
    start_ceraui
    return 1
  fi
  case "${mode}" in
    unit-stop)
      if manager_allows_restore; then
        "${SYSTEMCTL}" --no-block --job-mode=fail start "${CERAUI_SERVICE}" >/dev/null ||
          { log "ERROR: could not queue ${CERAUI_SERVICE} restoration"; return 1; }
      elif [[ "$?" == 2 ]]; then
        log "WARN: manager state unknown; CeraUI restoration not requested"
        return 1
      fi ;;
    shutdown) ;;
    retry) rm -f -- "${AP_RECEIPT}" || return 1 ;;
    *)
      if [[ "${mode}" != stop ]]; then rm -f -- "${ACTIVE_FLAG}" "${AP_RECEIPT}" || return 1; fi
      start_ceraui || return 1 ;;
  esac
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
        session_wanted && rm -f -- "${PENDING}" && return 0
        rc=1
      else
        rc=$?
      fi
      if ! cleanup_setup retry; then
        log "WARN: setup attempt cleanup was not confirmed; not switching radios"
        return 1
      fi
      session_wanted || break
      case "${rc}" in
        3) ;;
        *) rm -f -- "${ACTIVE_FLAG}"; start_ceraui && rm -f -- "${PENDING}"; return 1 ;;
      esac
    done <<<"${rows}"$'\n'
  fi
  log "no safe AP radio; setup hotspot not started"
  if [[ -e "${PENDING}" ]]; then
    rm -f "${ACTIVE_FLAG}"
    start_ceraui && rm -f -- "${PENDING}"
  fi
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
  log "starting provisioning AP '${ssid}' on ${iface} (gateway ${AP_GW}/${AP_PREFIX}, WPA2)"

  # NM's shared dnsmasq reads the capture at activation time.
  write_dns_capture || return 1

  # The profile is autoconnect=no; it is never selected automatically on reboot.
  if ! work_call 5 "${NMCLI}" connection add \
      type wifi ifname "${iface}" con-name "${AP_CON_NAME}" \
      autoconnect no ssid "${ssid}" \
      802-11-wireless.mode ap 802-11-wireless.band bg \
      ipv4.method shared ipv4.addresses "${AP_GW}/${AP_PREFIX}" \
      wifi-sec.key-mgmt wpa-psk wifi-sec.psk "${AP_PASSPHRASE}" connection.uuid "${ap_uuid}"; then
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
  work_call 14 "${NMCLI}" connection up uuid "${ap_uuid}" || rc=$?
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

# --- clean link-down only (service ExecStop / shutdown) ------------------------
# The AP profile + the /data flags are RETAINED so the next boot re-evaluates the
# trigger; the factory-reset force flag is NOT cleared here. The portal listener is
# stopped and a manual stop restores CeraUI to port 80.
stop_ap() {
  local mode="$1"
  atomic_write "${REVOKED}" "${mode}" || return 1
  if [[ "${mode}" == unit-stop && "$(recovery_call 1 "${SYSTEMCTL}" is-system-running 2>/dev/null)" == stopping ]]; then
    mode=shutdown
    atomic_write "${REVOKED}" "${mode}" || return 1
  fi
  lock_session || return 1
  log "stopping provisioning AP (mode=${mode})"
  cleanup_setup "${mode}" || { log "WARN: setup cleanup is incomplete; ownership retained"; return 1; }
}

# --- TEARDOWN: full provisioning-mode exit (MAC6 end-state) --------------------
# Out-of-band teardown releases the radio as well as the setup profile.
teardown_ap() {
  cleanup_setup teardown || { log "WARN: setup cleanup is incomplete; ownership retained"; return 1; }
  rm -f -- "${PENDING}" "${FORCE_FLAG}" "${TEARDOWN_FLAG}" "${ERROR_MARKER}" || return 1
  log "provisioning mode cleared; CeraUI restoration requested"
}

# --- credential-handoff worker (detached; runs in its own transient unit) ------
# The detached worker switches the marker radio from AP to client mode.
bounded_connect() {
  work_call "${CONNECT_HARD_TIMEOUT}" "${NMCLI}" --wait "${CONNECT_WAIT}" connection up uuid "$1" ifname "${2//\\/\\\\}"
}

discard_submission() {
  local autoconnect
  # A late invocation or a lost modify reply must not delete a saved station.
  autoconnect="$(recovery_call 2 "${NMCLI}" -g connection.autoconnect connection show uuid "$1" 2>/dev/null)" ||
    return 1
  [[ "${autoconnect}" == no ]] || return 1
  if recovery_call 4 "${NMCLI}" connection delete uuid "$1" >/dev/null 2>&1; then return 0; fi
  log "WARN: could not remove failed setup profile ($1)"
  return 1
}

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
      if (dev==ENVIRON["JOIN_DEVICE"] && value==uuid) found=1
      pending=0; next
    }
    { invalid=1 }
    END { if (invalid || pending) exit 2; exit !found }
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

connect_target() {
  local con="$1" ap_uuid="$2" iface index mac phy attempt_ssid now autoconnect active_rc=0
  local down_rc=1 submission_removed=yes
  [[ "${con}" =~ ${UUID_RE} && "${ap_uuid}" =~ ${UUID_RE} && "${con}" != "${ap_uuid}" ]] ||
    die "connect requires distinct submission and AP UUIDs"
  command -v "${TIMEOUT_BIN}" >/dev/null 2>&1 || return 1
  lock_session || return 1
  if ! session_wanted || [[ -e "${PENDING}" ]]; then
    discard_submission "${con}"
    return 1
  fi
  if ! now="$(uptime_seconds)"; then
    discard_submission "${con}"
    return 1
  fi
  # 28s unwind + 4s submitted-profile removal + 5s CeraUI + 1s margin.
  WORK_UNTIL=$(( now + CONNECT_RUNTIME_MAX - 38 ))
  if ! attempt_ssid="$(work_call 3 "${NMCLI}" -g 802-11-wireless.ssid connection show uuid "${con}" 2>/dev/null)"; then
    discard_submission "${con}"
    return 1
  fi
  autoconnect="$(work_call 2 "${NMCLI}" -g connection.autoconnect connection show uuid "${con}" 2>/dev/null)" ||
    return 1
  [[ "${autoconnect}" == no ]] || return 1
  log "credential handoff: attempting to join '${attempt_ssid:-${con}}' (profile ${con})"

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
  # Drain accepted requests before the radio changes mode. Keep the binding
  # so an unconfirmed deactivation can put the still-serving AP back on HTTP.
  if stop_portal_socket && session_wanted; then
    down_rc=0
    down_setup_ap "${ap_uuid}" || down_rc=$?
  fi

  if [[ "${down_rc}" == 0 && -n "${phy}" && "$(radio_phy "${iface}")" == "${phy}" ]] &&
    work_call 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" &&
    session_wanted &&
    bounded_connect "${con}" "${iface}" &&
    [[ "$(radio_phy "${iface}")" == "${phy}" ]] &&
    station_has_connectivity "${iface}" &&
    joined_on_radio "${iface}" "${con}" &&
    session_wanted &&
    work_call 4 "${NMCLI}" connection modify uuid "${con}" connection.autoconnect yes; then
    log "joined target network (${con}) — finalising provisioning teardown"
    teardown_ap
    return "$?"
  fi

  # FAILURE / TIMEOUT — wrong passphrase, no DHCP, or a wedged join. Delete the bad
  # profile (so it neither lingers nor suppresses a re-trigger), record the reason,
  # and re-arm the AP for a retry. Never leave the device headless-dead.
  log "join FAILED for '${attempt_ssid:-${con}}' — checking for a safe retry radio"
  discard_submission "${con}" || submission_removed=''
  if ! session_wanted; then
    recover_transition "worker:${con}"
    return 1
  fi
  mkdir -p "${STATE_DIR}"
  printf 'ssid=%s\nreason=auth_or_timeout\n' "${attempt_ssid}" >"${ERROR_MARKER}"
  # A completed deactivation error (5) or no active match (10) blocks the
  # join but can be superseded by the independent unwind. A timeout cannot.
  if cleanup_setup retry; then
    if [[ -n "${submission_removed}" && "${down_rc}" == @(0|5|10) ]] && session_wanted; then
      bring_up_ap retry
    else
      rm -f -- "${ACTIVE_FLAG}"
      start_ceraui && rm -f -- "${PENDING}"
    fi
  else
    log "WARN: initial handoff or cleanup was not confirmed; not retrying"
    if session_wanted && ! ap_inactive "${ap_uuid}" && [[ -f "${SOCKET_DROPIN}" ]]; then
      recovery_call 4 "${SYSTEMCTL}" start "${PORTAL_SOCKET}" >/dev/null 2>&1 || true
    fi
  fi
  exit 1
}

# Called under the session lock by the manager's bounded post-stop hook (or
# by a cooperative cancelled worker). An unrelated post-stop is a no-op.
recover_transition() {
  local expected="$1" mode=recover
  [[ -f "${PENDING}" && "$(<"${PENDING}")" == "${expected}" ]] || return 0
  if [[ "${expected}" == worker:* ]]; then discard_submission "${expected#worker:}" || true; fi
  if [[ -f "${REVOKED}" ]]; then mode="$(<"${REVOKED}")"; fi
  if [[ "${mode}" != @(unit-stop|stop|shutdown|teardown) ]]; then mode=recover; fi
  if [[ "${mode}" == teardown ]]; then
    teardown_ap
  else
    cleanup_setup "${mode}" && rm -f -- "${PENDING}"
  fi
}

main() {
  local cmd="${1:-start}"
  case "${cmd}" in
    service-stop) stop_ap unit-stop; exit "$?" ;;
    shutdown|stop) stop_ap "${cmd}"; exit "$?" ;;
    teardown) atomic_write "${REVOKED}" teardown && lock_session && teardown_ap; exit "$?" ;;
    recover-start)
      lock_session || exit 1
      if [[ -f "${PENDING}" && "$(<"${PENDING}")" == start ]]; then recover_transition start; exit "$?"; fi
      if [[ -f "${REVOKED}" && "${SERVICE_RESULT:-success}" != success ]]; then
        cleanup_setup "$(<"${REVOKED}")"
        exit "$?"
      fi
      exit 0 ;;
    recover-worker)
      [[ -f "${PENDING}" && "$(<"${PENDING}")" == "worker:${2:-}" ]] || exit 0
      lock_session && recover_transition "worker:${2:-}"
      exit "$?" ;;
    connect)  connect_target "${2:-}" "${3:-}"; exit "$?" ;;
    start)    ;;
    *)        die "unknown command: ${cmd} (use: start | stop | teardown | connect <submission-uuid> <ap-uuid>)" ;;
  esac
  lock_session || exit 1

  # Out-of-band teardown request (alt exit path): honor it and exit.
  if [ -e "${TEARDOWN_FLAG}" ]; then
    atomic_write "${REVOKED}" teardown && teardown_ap
    exit "$?"
  fi

  if [[ -f "${REVOKED}" ]]; then
    if [[ -e "${ACTIVE_FLAG}" || -e "${AP_RECEIPT}" || -e "${PENDING}" ]]; then
      if [[ "$(<"${REVOKED}")" == teardown ]]; then teardown_ap || exit 1
      else cleanup_setup recover || exit 1; fi
    fi
    rm -f -- "${REVOKED}" "${PENDING}" || exit 1
  elif [[ -f "${PENDING}" ]]; then
    recover_transition "$(<"${PENDING}")" || exit 1
  fi

  local uuid iface uplink=0 radio_state=0 socket_state=0
  uuid="$(marker_value ap_uuid)"
  if [[ -e "${ACTIVE_FLAG}" ]]; then
    iface="$(owned_active_radio "${uuid}")" || radio_state=$?
    if [[ "${radio_state}" == 0 ]]; then portal_socket_state || socket_state=$?; fi
    if [[ "${radio_state}" == 2 || "${socket_state}" == 2 ]]; then
      log "setup state unknown; leaving the current session intact"
      exit 0
    fi
  else
    radio_state=1
  fi
  if [[ "${radio_state}:${socket_state}" == 0:0 ]]; then
    # The AP may account for NM's entire global connectivity reading. Unknown
    # evidence must not close an already-serving setup, either.
    no_other_uplink "${iface}" || uplink=$?
    if [[ "${uplink}" == 1 && ! -e "${FORCE_FLAG}" ]]; then
      atomic_write "${REVOKED}" teardown && teardown_ap
      exit "$?"
    else
      log "setup already serving on ${iface}"
    fi
    exit 0
  fi

  if [[ -e "${ACTIVE_FLAG}" || -e "${AP_RECEIPT}" ]]; then
    cleanup_setup recover || exit 1
  else
    remove_dns_capture
  fi

  normalize_legacy_portal_profile
  if should_start_portal; then
    bring_up_ap
    exit "$?"
  else
    log "provisioning portal not started"
  fi
  exit 0
}

main "$@"
