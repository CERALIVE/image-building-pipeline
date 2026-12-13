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
  ifname="$(profile_field "$1" connection.interface-name)" || return 1
  [ "${ifname}" = wlan0 ] || return 1   # the common case: nothing to repair, no more lookups
  mac="$(profile_field "$1" 802-11-wireless.mac-address)" || return 1
  [ -z "${mac}" ] || return 1
  bssid="$(profile_field "$1" 802-11-wireless.bssid)" || return 1
  [ -z "${bssid}" ] || return 1
  mode="$(profile_field "$1" 802-11-wireless.mode)" || return 1
  key="$(profile_field "$1" 802-11-wireless-security.key-mgmt)" || return 1
  ssid="$(profile_field "$1" 802-11-wireless.ssid)" || return 1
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
    if legacy_pin_matches "${uuid}"; then matches+=("${uuid}"); fi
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
  local state
  state="$(work_call 3 "${NMCLI}" -t -f CONNECTIVITY general status 2>/dev/null)"
  case "${state}" in
    full|limited|portal) return 0 ;;
  esac
  if work_call 2 "${IP_BIN}" -4 route show default 2>/dev/null | grep -q '^default '; then
    return 0
  fi
  return 1
}

# AP shared mode can make NM's global state positive. After AP-up, inspect
# other interfaces instead. Unknown evidence must not hand port 80 to setup.
no_other_uplink() {
  local iface="$1" routes routes6 devices
  routes="$(work_call 2 "${IP_BIN}" -4 route show default 2>/dev/null)" || return 2
  routes6="$(work_call 2 "${IP_BIN}" -6 route show default 2>/dev/null)" || return 2
  AP_DEVICE="${iface}" awk '$1 == "default" {
    for (i=2; i<NF; i++) if ($i=="dev" && $(i+1)!=ENVIRON["AP_DEVICE"]) exit 1
  }' <<<"${routes}"$'\n'"${routes6}" || return 1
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
    END { if (reject) exit 1; if (invalid || step || !saw_ap) exit 2 }
  ' <<<"${devices}"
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
    if have_connectivity; then
      log "connectivity detected after ${waited}s → portal not needed"
      return 1
    fi
    sleep "${POLL_INTERVAL}"
    waited=$(( waited + POLL_INTERVAL ))
  done

  # Recheck at the deadline, including when a profile was saved during grace.
  ! have_connectivity && profiles_allow_setup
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
stop_ceraui()  { "${SYSTEMCTL}" stop  "${CERAUI_SERVICE}" >/dev/null 2>&1 || true; }
start_ceraui() { "${SYSTEMCTL}" start "${CERAUI_SERVICE}" >/dev/null 2>&1 || true; }

# BindToDevice keeps the portal reachable only through the setup radio. A unit whose
# condition fails still "starts", so only an active socket counts.
start_portal_socket() {
  local rc state
  mkdir -p "$(dirname "${SOCKET_DROPIN}")" \
    && printf '[Socket]\nBindToDevice=%s\n' "${AP_IFACE}" >"${SOCKET_DROPIN}" \
    && work_call 4 "${SYSTEMCTL}" daemon-reload >/dev/null 2>&1 || return 1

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
  "${SYSTEMCTL}" stop "${PORTAL_SOCKET}" >/dev/null 2>&1 || true
  "${SYSTEMCTL}" stop "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1 || true
}

socket_quiet() {
  local state
  state="$(recovery_call 3 "${SYSTEMCTL}" show --all -p ActiveState -p Job "${PORTAL_SOCKET}")" || return 1
  [[ "${state}" == @(ActiveState=inactive|ActiveState=failed)$'\n'@(Job=|Job=0) ||
     "${state}" == @(Job=|Job=0)$'\n'@(ActiveState=inactive|ActiveState=failed) ]]
}

# Reuse the setup listener only after the previous job, binding and AP UUID
# are gone. Local deletion alone cannot resolve a pending manager operation.
unwind_worker_ap() {
  local uuid="$1" rc=0
  [[ "$(owned_ap_uuid)" == "${uuid}" ]] || return 1
  recovery_call 4 "${SYSTEMCTL}" stop "${PORTAL_SOCKET}" || rc=1
  recovery_call 4 "${SYSTEMCTL}" stop "${PORTAL_SERVICE_GLOB}" || rc=1
  socket_quiet || rc=1
  [[ "$(owned_ap_uuid)" == "${uuid}" ]] || return 1
  rm -f "${SOCKET_DROPIN}" "${DNS_CAPTURE_FILE}" || rc=1
  recovery_call 3 "${SYSTEMCTL}" daemon-reload || rc=1
  remove_owned_ap "${uuid}" allow-active || rc=1
  if [[ "${2:-}" != keep-marker ]]; then rm -f "${ACTIVE_FLAG}" || rc=1; fi
  return "${rc}"
}

uuid_absent() {
  local row
  while IFS= read -r row; do
    [[ -z "${row}" ]] && continue
    [[ "${row}" =~ ${UUID_RE} && "${row}" != "$1" ]] || return 1
  done <<<"$2"
}

restore_worker_ceraui() {
  recovery_call 5 "${SYSTEMCTL}" start "${CERAUI_SERVICE}" >/dev/null 2>&1 ||
    log "WARN: could not confirm ${CERAUI_SERVICE} startup"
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
  local uuid="$1" snapshot iface boot phy index
  [[ "${uuid}" =~ ${UUID_RE} && "$(owned_ap_uuid)" == "${uuid}" ]] || return 1
  snapshot="$(cat "${ACTIVE_FLAG}" 2>/dev/null)" || return 1
  [[ "$(sed -n 's/^ap_uuid=//p' <<<"${snapshot}")" == "${uuid}" ]] || return 1
  boot="$(sed -n 's/^boot_id=//p' <<<"${snapshot}")"
  [[ -n "${boot}" && "${boot}" == "$(cat "${BOOT_ID_FILE}" 2>/dev/null)" ]] || return 1
  iface="$(sed -n 's/^iface=//p' <<<"${snapshot}")"
  [[ "${iface}" =~ ^[^/:[:space:][:cntrl:]]{1,15}$ && "${iface}" != @(.|..) ]] || return 1
  phy="$(sed -n 's/^phy=//p' <<<"${snapshot}")"
  [[ -n "${phy}" && "$(radio_phy "${iface}")" == "${phy}" ]] || return 1
  index="$(sed -n 's/^ifindex=//p' <<<"${snapshot}")"
  [[ "${index}" =~ ^[1-9][0-9]*$ && "${index}" == "$(cat "${SYSFS_NET}/${iface}/ifindex" 2>/dev/null)" ]] || return 1
  printf '%s\n' "${iface}"
}

owned_setup_radio() {
  local iface fields
  iface="$(setup_radio "$1")" || return 1
  fields="$(recovery_call 2 "${NMCLI}" --escape no -g 802-11-wireless.mode,connection.interface-name \
    connection show uuid "$1" 2>/dev/null)" &&
    [[ "${fields}" == $'ap\n'"${iface}" ]] &&
    printf '%s\n' "${iface}"
}

owned_active_radio() {
  local iface
  iface="$(owned_setup_radio "$1")" && joined_on_radio "${iface}" "$1" &&
    [[ "$(marker_value ap_uuid)" == "$1" ]] && printf '%s\n' "${iface}"
}

down_setup_ap() {
  owned_active_radio "$1" >/dev/null || return 10
  if [[ -n "${WORK_UNTIL}" ]]; then
    work_call 5 "${NMCLI}" --wait 3 connection down uuid "$1" >/dev/null 2>&1
    return "$?"
  fi
  "${TIMEOUT_BIN}" --kill-after=1 5 "${NMCLI}" --wait 3 connection down uuid "$1" >/dev/null 2>&1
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
  [[ "$(owned_ap_uuid)" == "${uuid}" ]] && rm -f -- "${AP_RECEIPT}"
}

# A failed bring-up must never leave neither the portal nor CeraUI.
abort_ap() {
  stop_portal_socket
  rm -f "${SOCKET_DROPIN}"
  remove_dns_capture
  remove_owned_ap "$1" allow-active || true
  rm -f "${ACTIVE_FLAG}"
  "${SYSTEMCTL}" start "${CERAUI_SERVICE}" >/dev/null 2>&1 || log "WARN: could not start ${CERAUI_SERVICE}"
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
      if [[ -n "${protect_uplink}" ]] && have_connectivity; then break; fi
      if [[ -n "${retry}" ]] && ! worker_can_attempt; then break; fi
      work_call 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" || continue
      cache_scan "${iface}"
      if [[ -n "${protect_uplink}" ]] && have_connectivity; then break; fi
      IFS= read -r ap_uuid </proc/sys/kernel/random/uuid && [[ "${ap_uuid}" =~ ${UUID_RE} ]] || break
      if [[ -n "${retry}" ]]; then
        worker_can_attempt || break
        attempted_phys["${phy}"]=1
      fi
      if activate_ap "${row:-${fallback}}" "${phy}" "${protect_uplink}"; then return 0; else rc=$?; fi
      if [[ -n "${retry}" ]] && ! unwind_worker_ap "${ap_uuid}"; then
        log "WARN: setup attempt cleanup was not confirmed; not switching radios"
        break
      fi
      case "${rc}" in
        3) ;;
        *) break ;;
      esac
    done <<<"${rows}"$'\n'
  fi
  log "no safe AP radio; setup hotspot not started"
  if [[ -n "${retry}" ]]; then
    rm -f "${ACTIVE_FLAG}"
    restore_worker_ceraui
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
  [[ ! -e "${AP_RECEIPT}" ]] && atomic_write "${AP_RECEIPT}" "${ap_uuid}" || return 1
  ssid="$(ap_ssid)"
  log "starting provisioning AP '${ssid}' on ${iface} (gateway ${AP_GW}/${AP_PREFIX}, WPA2)"

  # NM's shared dnsmasq reads the capture at activation time.
  write_dns_capture || { remove_owned_ap "${ap_uuid}" || true; rm -f "${DNS_CAPTURE_FILE}"; return 1; }

  # The profile is autoconnect=no; it is never selected automatically on reboot.
  if ! work_call 5 "${NMCLI}" connection add \
      type wifi ifname "${iface}" con-name "${AP_CON_NAME}" \
      autoconnect no ssid "${ssid}" \
      802-11-wireless.mode ap 802-11-wireless.band bg \
      ipv4.method shared ipv4.addresses "${AP_GW}/${AP_PREFIX}" \
      wifi-sec.key-mgmt wpa-psk wifi-sec.psk "${AP_PASSPHRASE}" connection.uuid "${ap_uuid}"; then
    if [[ -z "${WORK_UNTIL}" ]]; then abort_ap "${ap_uuid}"; die "failed to create setup AP profile"; fi
    return 1
  fi

  # Profile creation does not use the radio. Recheck immediately before up.
  rc=0
  if [[ -n "${protect_uplink}" ]] && have_connectivity; then
    rc=1
  elif [[ "$(radio_phy "${iface}")" != "${phy}" ]]; then
    rc=3
  else
    work_call 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" || rc=$?
  fi
  if (( rc != 0 )); then
    if [[ -n "${WORK_UNTIL}" ]]; then return "${rc}"; fi
    remove_owned_ap "${ap_uuid}" || { abort_ap "${ap_uuid}"; die "could not remove unactivated setup profile"; }
    remove_dns_capture
    return 3
  fi

  # Publish the complete instance before activation so a lost activation reply
  # can still be unwound using the same ownership rule.
  printf -v marker 'ssid=%s\ngateway=%s\niface=%s\nboot_id=%s\ncon=%s\nuser_con=%s\nphy=%s\nifindex=%s\nperm_mac=%s\nap_uuid=%s' \
    "${ssid}" "${AP_GW}" "${iface}" "${boot}" "${AP_CON_NAME}" "${USER_CON_NAME}" "${phy}" "${index}" "${mac}" "${ap_uuid}"
  if ! atomic_write "${ACTIVE_FLAG}" "${marker}"; then
    if [[ -z "${WORK_UNTIL}" ]]; then abort_ap "${ap_uuid}"; die "could not publish setup marker"; fi
    return 1
  fi
  rc=0
  work_call 14 "${NMCLI}" connection up uuid "${ap_uuid}" || rc=$?
  if (( rc != 0 )); then
    if [[ -z "${WORK_UNTIL}" ]]; then abort_ap "${ap_uuid}"; die "failed to activate setup AP on ${iface}"; fi
    if (( rc == 4 )); then return 3; fi
    return 1
  fi

  if [[ -n "${protect_uplink}" ]] && ! no_other_uplink "${iface}"; then
    if [[ -z "${WORK_UNTIL}" ]]; then abort_ap "${ap_uuid}"; fi
    return 1
  fi

  # Hand port 80 from CeraUI to the captive portal.
  AP_IFACE="${iface}"
  if [[ -z "${WORK_UNTIL}" ]]; then
    stop_ceraui
    start_portal_socket || { abort_ap "${ap_uuid}"; die "portal socket did not start; setup hotspot removed"; }
  else
    worker_can_attempt && work_call 4 "${SYSTEMCTL}" stop "${CERAUI_SERVICE}" >/dev/null 2>&1 || return 1
    start_portal_socket || return "$?"
  fi
  log "provisioning AP active — captive portal on ${AP_GW}:80 (marker ${ACTIVE_FLAG})"
}

# --- clean link-down only (service ExecStop / shutdown) ------------------------
# The AP profile + the /data flags are RETAINED so the next boot re-evaluates the
# trigger; the factory-reset force flag is NOT cleared here. The portal listener is
# stopped and a manual stop restores CeraUI to port 80.
stop_ap() {
  local mode="${1:-direct}" result=0 uuid
  uuid="$(marker_value ap_uuid)"
  log "stopping provisioning AP link (profile + flags retained; mode=${mode})"
  case "${mode}" in
    shutdown)
      "${SYSTEMCTL}" --no-block stop "${PORTAL_SOCKET}" "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1 || true ;;
    unit-stop)
      # Replace pending portal starts; queue the listener stop before listing handlers.
      "${SYSTEMCTL}" --no-block --job-mode=replace stop "${PORTAL_SOCKET}" >/dev/null \
        || { result=1; log "ERROR: could not queue ${PORTAL_SOCKET} stop"; }
      "${SYSTEMCTL}" --no-block --job-mode=replace stop "${PORTAL_SERVICE_GLOB}" >/dev/null \
        || { result=1; log "ERROR: could not queue portal handler stops"; } ;;
    direct) stop_portal_socket ;;
  esac
  # A blocking drain can outlive the session that requested it.
  [[ "$(marker_value ap_uuid)" == "${uuid}" ]] || return "${result}"
  if ! rm -f "${SOCKET_DROPIN}"; then
    result=1
    log "ERROR: could not remove the portal socket binding"
  fi
  remove_dns_capture
  down_setup_ap "${uuid}" || true
  case "${mode}" in
    unit-stop)
      # PID 1 orders the portal stop jobs before the start, even after ExecStop exits.
      # Recheck after AP cleanup and don't replace a concurrently queued shutdown job.
      if [[ "$("${SYSTEMCTL}" is-system-running 2>/dev/null || true)" != stopping ]]; then
        "${SYSTEMCTL}" --no-block --job-mode=fail start "${CERAUI_SERVICE}" >/dev/null \
          || { result=1; log "ERROR: could not queue ${CERAUI_SERVICE} restoration"; }
      fi ;;
    direct) start_ceraui ;;
  esac
  return "${result}"
}

# --- TEARDOWN: full provisioning-mode exit (MAC6 end-state) --------------------
# Out-of-band teardown releases the radio as well as the setup profile.
teardown_ap() {
  local uuid
  uuid="$(marker_value ap_uuid)"
  log "tearing down provisioning AP (exit provisioning mode)"

  # (c) portal no longer reachable — stop listener + drain instances, freeing port 80.
  stop_portal_socket
  [[ "$(marker_value ap_uuid)" == "${uuid}" ]] || return 0
  rm -f "${SOCKET_DROPIN}"
  remove_dns_capture

  # (a) AP mode disabled — bring the AP down and DELETE the profile.
  remove_owned_ap "${uuid}" allow-active || true

  rm -f "${ACTIVE_FLAG}" "${FORCE_FLAG}" "${TEARDOWN_FLAG}" "${ERROR_MARKER}"

  # (d) CeraUI reachable on the new IP — restart so it re-binds port 80.
  start_ceraui
  log "provisioning mode cleared; CeraUI restoration requested"
}

# --- credential-handoff worker (detached; runs in its own transient unit) ------
# The detached worker switches the marker radio from AP to client mode.
bounded_connect() {
  work_call "${CONNECT_HARD_TIMEOUT}" "${NMCLI}" --wait "${CONNECT_WAIT}" connection up uuid "$1" ifname "${2//\\/\\\\}"
}

discard_submission() {
  if recovery_call 4 "${NMCLI}" connection delete uuid "$1" >/dev/null 2>&1; then return 0; fi
  log "WARN: could not remove failed setup profile ($1)"
  return 1
}

joined_on_radio() {
  local devices
  devices="$(recovery_call 2 env LC_ALL=C.UTF-8 "${NMCLI}" --mode multiline --terse --escape no \
    --fields GENERAL.DEVICE,GENERAL.CON-UUID device show 2>/dev/null)" || return 1
  JOIN_DEVICE="GENERAL.DEVICE:${1//\\/\\\\}" awk -v uuid="$2" \
    'prev==ENVIRON["JOIN_DEVICE"] && $0=="GENERAL.CON-UUID:" uuid {found=1} {prev=$0} END{exit !found}' \
    <<<"${devices}"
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
  local con="$1" ap_uuid="$2" iface index mac phy attempt_ssid now
  local down_rc=1 submission_removed=yes
  [[ "${con}" =~ ${UUID_RE} ]] || die "connect requires a submission UUID"
  command -v "${TIMEOUT_BIN}" >/dev/null 2>&1 || return 1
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
  log "credential handoff: attempting to join '${attempt_ssid:-${con}}' (profile ${con})"

  # Let the browser receive the "connecting…" page before we drop the AP that is
  # carrying its connection.
  if ! work_call 3 sleep "${CONNECT_FLUSH_DELAY}" || ! iface="$(owned_setup_radio "${ap_uuid}")"; then
    log "could not verify the setup AP identity; leaving the portal untouched"
    discard_submission "${con}"
    return 1
  fi
  index="$(marker_value ifindex)"
  mac="$(marker_value perm_mac)"
  phy="$(marker_value phy)"
  # Deactivate only the verified AP profile, never the device used for the join.
  if work_call 5 "${SYSTEMCTL}" stop "${PORTAL_SOCKET}" >/dev/null 2>&1 &&
    work_call 5 "${SYSTEMCTL}" stop "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1; then
    if [[ "$(marker_value ap_uuid)" != "${ap_uuid}" ]]; then
      discard_submission "${con}"
      return 1
    fi
    rm -f "${SOCKET_DROPIN}"
    down_rc=0
    down_setup_ap "${ap_uuid}" || down_rc=$?
  fi

  if [[ "${down_rc}" == 0 && -n "${phy}" && "$(radio_phy "${iface}")" == "${phy}" ]] &&
    work_call 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" &&
    [[ "$(marker_value ap_uuid)" == "${ap_uuid}" ]] &&
    bounded_connect "${con}" "${iface}" &&
    [[ "$(radio_phy "${iface}")" == "${phy}" ]] &&
    station_has_connectivity "${iface}" &&
    joined_on_radio "${iface}" "${con}" &&
    [[ "$(marker_value ap_uuid)" == "${ap_uuid}" ]] &&
    work_call 4 "${NMCLI}" connection modify uuid "${con}" connection.autoconnect yes; then
    log "joined target network (${con}) — finalising provisioning teardown"
    unwind_worker_ap "${ap_uuid}" || log "WARN: could not confirm setup cleanup after join"
    rm -f "${FORCE_FLAG}" "${TEARDOWN_FLAG}" "${ERROR_MARKER}"
    restore_worker_ceraui
    return 0
  fi

  # FAILURE / TIMEOUT — wrong passphrase, no DHCP, or a wedged join. Delete the bad
  # profile (so it neither lingers nor suppresses a re-trigger), record the reason,
  # and re-arm the AP for a retry. Never leave the device headless-dead.
  log "join FAILED for '${attempt_ssid:-${con}}' — checking for a safe retry radio"
  discard_submission "${con}" || submission_removed=''
  [[ "$(marker_value ap_uuid)" == "${ap_uuid}" ]] || return 1
  mkdir -p "${STATE_DIR}"
  printf 'ssid=%s\nreason=auth_or_timeout\n' "${attempt_ssid}" >"${ERROR_MARKER}"
  # A completed deactivation error (5) or no active match (10) blocks the
  # join but can be superseded by the independent unwind. A timeout cannot.
  if unwind_worker_ap "${ap_uuid}" keep-marker &&
    [[ -n "${submission_removed}" && "${down_rc}" == @(0|5|10) ]]; then
    bring_up_ap retry
  else
    log "WARN: initial handoff or cleanup was not confirmed; not retrying"
    rm -f "${ACTIVE_FLAG}"
    restore_worker_ceraui
  fi
  exit 1
}

main() {
  local cmd="${1:-start}"
  case "${cmd}" in
    service-stop)
      # A manual unit stop restores the control plane; a shutdown transaction
      # must never start jobs it is trying to stop.
      case "$("${SYSTEMCTL}" is-system-running 2>/dev/null || true)" in
        stopping) stop_ap shutdown ;;
        *) stop_ap unit-stop ;;
      esac
      exit $? ;;
    shutdown) stop_ap shutdown; exit 0 ;;
    stop)     stop_ap;       exit 0 ;;
    teardown) teardown_ap;   exit 0 ;;
    connect)  connect_target "${2:-}" "${3:-}"; exit "$?" ;;
    start)    ;;
    *)        die "unknown command: ${cmd} (use: start | stop | teardown | connect <submission-uuid> <ap-uuid>)" ;;
  esac

  # Out-of-band teardown request (alt exit path): honor it and exit.
  if [ -e "${TEARDOWN_FLAG}" ]; then
    log "teardown-requested flag present (${TEARDOWN_FLAG}) → exiting provisioning mode"
    teardown_ap
    exit 0
  fi

  normalize_legacy_portal_profile

  local uuid iface uplink=0
  uuid="$(marker_value ap_uuid)"
  if iface="$(owned_active_radio "${uuid}")" &&
    "${SYSTEMCTL}" is-active --quiet "${PORTAL_SOCKET}"; then
    # The AP may account for NM's entire global connectivity reading. Unknown
    # evidence must not close an already-serving setup, either.
    no_other_uplink "${iface}" || uplink=$?
    if [[ "${uplink}" == 1 && ! -e "${FORCE_FLAG}" ]]; then
      teardown_ap
    else
      log "setup already serving on ${iface}"
    fi
    exit 0
  fi

  if [[ -e "${ACTIVE_FLAG}" ]]; then
    stop_portal_socket
    [[ "$(marker_value ap_uuid)" == "${uuid}" ]] || exit 0
    rm -f "${SOCKET_DROPIN}"
    down_setup_ap "${uuid}" || true
    rm -f "${ACTIVE_FLAG}"
    start_ceraui
  fi
  remove_dns_capture
  if uuid="$(owned_ap_uuid)" && ! remove_owned_ap "${uuid}"; then
    log "could not confirm previous setup profile cleanup; not starting another AP"
    exit 0
  fi

  if should_start_portal; then
    bring_up_ap
  else
    log "provisioning portal not started"
  fi
  exit 0
}

main "$@"
