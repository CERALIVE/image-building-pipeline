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
#   Force bypasses admission, but never the radio occupancy check.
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
# PORT 80: CeraUI can exit if the listener still owns the port. Stop it
# before starting the socket. The socket and handlers order their stops
# before CeraUI, including on a failed or interrupted setup attempt.
#
# The form submits an in-memory network to a fixed join unit. The worker
# only joins. Its post-stop hook requests a fresh setup decision. A failed
# request fails that unit so systemd can repeat the handoff.
#
# Only force-portal persists. The marker identifies an attempt, not proof
# of a serving page. Both stop hooks use it to remove the AP by UUID and
# request CeraUI even if deletion fails, except during system shutdown.
# Failed opens retry with backoff. An explicit unit stop cancels retries.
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
NM_RUNTIME_DIR="${CERALIVE_NM_RUNTIME_DIR:-/run/NetworkManager/system-connections}"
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
FORCE_FLAG="${CERALIVE_PROVISION_FORCE_FLAG:-${STATE_DIR}/force-portal}"          # factory-reset re-trigger
ACTIVE_FLAG="${CERALIVE_PROVISION_ACTIVE_FLAG:-/run/ceralive/provision/portal-active}"  # set while AP is up; read by the portal and hostname
BOOT_ID_FILE="${BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
SOCKET_DROPIN="${CERALIVE_PORTAL_SOCKET_DROPIN:-/run/systemd/system/ceralive-portal.socket.d/10-bind.conf}"
WIFI_SELECT="${CERALIVE_WIFI_SELECT:-/usr/local/sbin/ceralive-wifi-select}"
SYSFS_NET="${SYSFS_NET:-/sys/class/net}"
RUN_DIR="${ACTIVE_FLAG%/*}"
SUBMISSION_FILE="${RUN_DIR}/submission"
SCAN_CACHE="${CERALIVE_PROVISION_SCAN_CACHE:-${RUN_DIR}/scan.txt}"              # SSID list (single-radio: scanned BEFORE AP up)
ERROR_MARKER="${CERALIVE_PROVISION_ERROR_MARKER:-${RUN_DIR}/last-error}"        # written on a failed join; shown by the portal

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

bounded() { "${TIMEOUT_BIN}" --signal=KILL "$@"; }

# --- SSID short-id: machine-id derived, mirroring ceralive-set-hostname --------
ap_ssid() {
  local mid
  mid="$(tr -cd 'a-f0-9' <"${MACHINE_ID_FILE}" 2>/dev/null | tail -c 4)"
  [ -n "${mid}" ] || mid="0000"
  printf 'CeraLive-Setup-%s' "${mid}"
}

profile_field() { bounded 2 "${NMCLI}" -g "$2" connection show uuid "$1" 2>/dev/null; }

# Put the variable-width name last. A blank filename or a runtime keyfile
# is not a saved station, regardless of its autoconnect preference.
inventory() {
  bounded 1 "${NMCLI}" -t -f UUID,TYPE,FILENAME,NAME connection show 2>/dev/null
}

profile_storage() {
  local rows uuid type path name
  rows="$(inventory)" || return 1
  while IFS=: read -r uuid type path name; do
    [[ -n "${uuid}" ]] || continue
    [[ "${uuid}" =~ ${UUID_RE} && -n "${type}" && -n "${name}" ]] || return 1
    [[ "${uuid}" == "$1" ]] || continue
    [[ "${type}" == 802-11-wireless ]] || return 1
    case "${path}" in
      /run/*|'') echo temporary ;;
      /*) echo saved ;;
      *) return 1 ;;
    esac
    return
  done <<<"${rows}"
  echo absent
}

remove_leftovers() {
  local rows uuid type path name mode header
  # A killed handler may never have reached NM. Only the portal's temporary
  # names and marked UUID files belong to us, not every runtime connection.
  rm -f -- "${NM_RUNTIME_DIR}"/.portal.?????? || return 1
  rows="$(inventory)" || return 1
  for path in "${NM_RUNTIME_DIR}"/*.nmconnection; do
    [[ -f "${path}" && ! -L "${path}" ]] || continue
    uuid="${path##*/}"
    uuid="${uuid%.nmconnection}"
    [[ "${uuid}" =~ ${UUID_RE} && $'\n'"${rows}" != *$'\n'"${uuid}:"* ]] || continue
    IFS= read -r header <"${path}" && [[ "${header}" == "# ceralive-portal ${uuid}" ]] || continue
    rm -f -- "${path}" || return 1
  done
  while IFS=: read -r uuid type path name; do
    [[ "${type}" == 802-11-wireless && "${uuid}" =~ ${UUID_RE} &&
       ( -z "${path}" || "${path}" == /run/* ) ]] || continue
    case "${name}" in
      "${AP_CON_NAME}")
        mode="$(profile_field "${uuid}" 802-11-wireless.mode)" || return 1
        [[ "${mode}" == ap ]] || continue ;;
      "${USER_CON_NAME}") ;;
      *) continue ;;
    esac
    bounded 4 "${NMCLI}" connection delete uuid "${uuid}" >/dev/null 2>&1 || return 1
  done <<<"${rows}"
}

# Only a confirmed absent legacy wlan0 pin on an SAE station is exempt. It
# remains saved. Other profiles and incomplete evidence suppress setup.
profiles_allow_setup() {
  local profiles uuid type path name pin key mode checked='' rc
  local -A seen=()
  profiles="$(inventory)" || return 2
  [[ -n "${profiles}" ]] || return 0
  while IFS=: read -r uuid type path name; do
    [[ "${uuid}" =~ ${UUID_RE} && "${type}" =~ ^[a-z0-9_-]+$ && -n "${name}" ]] || return 2
    [[ -z "${seen[$uuid]+x}" ]] || return 2
    seen["${uuid}"]=1
    [[ "${type}" == 802-11-wireless ]] || continue
    [[ -n "${path}" && "${path}" != /run/* ]] || continue
    [[ "${path}" == /* ]] || return 2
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
    bounded 4 "${WIFI_SELECT}" wlan0-absent || rc=$?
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
  profiles="$(bounded 3 "${NMCLI}" -t -f UUID,TYPE,NAME connection show 2>/dev/null)" || return 0
  while IFS=: read -r uuid type name; do
    [ "${type}" = 802-11-wireless ] && [ "${name}" = "${USER_CON_NAME}" ] || continue
    if legacy_pin_matches "${uuid}"; then
      matches+=("${uuid}")
    elif [[ "$?" != 1 ]]; then
      return 0   # Cannot establish uniqueness if another candidate was unreadable.
    fi
  done <<<"${profiles}"
  [ "${#matches[@]}" -eq 1 ] || return 0
  if bounded 4 "${NMCLI}" connection modify uuid "${matches[0]}" connection.interface-name "" >/dev/null 2>&1; then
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
  if state="$(bounded 3 "${NMCLI}" -t -f CONNECTIVITY general status 2>/dev/null)"; then
    case "${state}" in full|limited|portal) return 0 ;; none) ;; *) unknown=1 ;; esac
  else
    unknown=1
  fi
  for family in 4 6; do
    if routes="$(bounded 2 "${IP_BIN}" "-${family}" route show default 2>/dev/null)"; then
      if grep -q '^default ' <<<"${routes}"; then return 0; fi
      [[ -z "${routes}" ]] || unknown=1
    else
      unknown=1
    fi
  done
  (( unknown == 0 )) && return 1
  return 2
}


# 0: open, 1: confirmed unnecessary, 2: retry.
should_start_portal() {
  local waited=0 rc=0
  [[ ! -e "${FORCE_FLAG}" ]] || return 0
  profiles_allow_setup || rc=$?
  (( rc != 1 )) || return 1
  while [[ ! -e "${ERROR_MARKER}" ]] && (( waited < GRACE_SECONDS )); do
    if have_connectivity; then return 1; fi
    sleep "${POLL_INTERVAL}" || return 2
    (( waited += POLL_INTERVAL ))
  done
  rc=0
  have_connectivity || rc=$?
  case "${rc}" in 0) return 1 ;; 1) profiles_allow_setup ;; *) return 2 ;; esac
}

prepare_state() {
  [[ ! -L "${RUN_DIR}" && ! -L "${STATE_DIR}" ]] || return 1
  (umask 077; mkdir -p -- "${RUN_DIR}" "${STATE_DIR}") &&
    chmod 700 -- "${RUN_DIR}" "${STATE_DIR}" || return 1
  # Never interpret an earlier slot's requests. Do not follow old symlinks.
  rm -f -- "${STATE_DIR}"/{portal-active,scan.txt,last-error,setup-ap-uuid,teardown-requested,intent-generation,handoff.??????????} || return 1
  if [[ -d "${STATE_DIR}/intent" && ! -L "${STATE_DIR}/intent" ]]; then
    rm -f -- "${STATE_DIR}/intent"/record{,.??????} || return 1
    rmdir --ignore-fail-on-non-empty "${STATE_DIR}/intent" || return 1
  fi
}

# Single-radio devices cannot scan while in AP mode, so cache the visible SSIDs
# BEFORE switching the radio to AP. The portal renders these as a <datalist> AND still
# offers free-text entry. Best-effort: an empty cache just means manual entry only.
cache_scan() {
  install -m 600 /dev/null "${SCAN_CACHE}" || return 1
  bounded 6 "${NMCLI}" -g SSID dev wifi list --rescan yes ifname "${1//\\/\\\\}" 2>/dev/null \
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

# BindToDevice keeps the portal reachable only through the setup radio. A unit whose
# condition fails still "starts", so only an active socket counts.
start_portal_socket() {
  local rc state
  mkdir -p "$(dirname "${SOCKET_DROPIN}")" \
    && printf '[Socket]\nBindToDevice=%s\n' "${AP_IFACE}" >"${SOCKET_DROPIN}" \
    && bounded 4 "${SYSTEMCTL}" daemon-reload >/dev/null 2>&1 || return 1
  bounded 4 "${SYSTEMCTL}" stop "${CERAUI_SERVICE}" >/dev/null 2>&1 || return 1

  if bounded 6 "${SYSTEMCTL}" start "${PORTAL_SOCKET}" >/dev/null 2>&1; then
    bounded 2 "${SYSTEMCTL}" is-active --quiet "${PORTAL_SOCKET}" && return 0
    return 1
  else
    rc=$?
  fi
  # Only a completed start failure with a socket resource error can fall through.
  [[ "${rc}" == 1 ]] || return 1
  state="$(bounded 3 "${SYSTEMCTL}" show -p ActiveState -p Result "${PORTAL_SOCKET}")" || return 1
  [[ "${state}" == @($'ActiveState=failed\nResult=resources'|$'Result=resources\nActiveState=failed') ]] || return 1
  return 3
}

# Stop the listener (frees port 80) AND any in-flight per-connection instances.
stop_portal_socket() {
  local rc=0
  bounded 4 "${SYSTEMCTL}" stop "${PORTAL_SOCKET}" >/dev/null 2>&1 || rc=1
  bounded 4 "${SYSTEMCTL}" stop "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1 || rc=1
  return "${rc}"
}

socket_quiet() {
  local state
  state="$(bounded 3 "${SYSTEMCTL}" show --all -p ActiveState -p Job "${PORTAL_SOCKET}")" || return 1
  [[ "${state}" == @(ActiveState=inactive|ActiveState=failed)$'\n'@(Job=|Job=0) ||
     "${state}" == @(Job=|Job=0)$'\n'@(ActiveState=inactive|ActiveState=failed) ]]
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

setup_radio() {
  local uuid="$1" snapshot iface boot current_boot phy live_phy index live_index
  [[ -e "${ACTIVE_FLAG}" || -L "${ACTIVE_FLAG}" ]] || return 1
  snapshot="$(cat "${ACTIVE_FLAG}" 2>/dev/null)" || return 2
  boot="$(sed -n 's/^boot_id=//p' <<<"${snapshot}")"
  current_boot="$(cat "${BOOT_ID_FILE}" 2>/dev/null)" && [[ "${current_boot}" =~ ${UUID_RE} ]] || return 2
  [[ "${boot}" =~ ${UUID_RE} ]] || return 2
  [[ "${boot}" == "${current_boot}" ]] || return 1
  [[ "${uuid}" =~ ${UUID_RE} ]] || return 2
  [[ "$(sed -n 's/^ap_uuid=//p' <<<"${snapshot}")" == "${uuid}" ]] || return 2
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
  fields="$(bounded 2 "${NMCLI}" --escape no -g 802-11-wireless.mode,connection.interface-name \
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

# Verify ownership and absence around deletion. A replacement station is
# never disconnected, even if it reused the recorded UUID.
delete_ap() {
  local uuid mode storage
  uuid="$(marker_value ap_uuid)" && [[ "${uuid}" =~ ${UUID_RE} ]] || return 1
  storage="$(profile_storage "${uuid}")" || return 1
  [[ "${storage}" != absent ]] || return 0
  mode="$(bounded 1 "${NMCLI}" -g 802-11-wireless.mode connection show uuid "${uuid}" 2>/dev/null)" || return 1
  case "${mode}" in
    infrastructure|mesh|adhoc) return 0 ;;
    ap) [[ "${storage}" == temporary ]] || return 1 ;;
    *) return 1 ;;
  esac
  bounded 2 "${NMCLI}" connection delete uuid "${uuid}" >/dev/null 2>&1 || return 1
  [[ "$(profile_storage "${uuid}")" == absent ]]
}

read_submission() {
  read -r con ap_uuid <"${SUBMISSION_FILE}" &&
    [[ "${con}" =~ ${UUID_RE} && "${ap_uuid}" =~ ${UUID_RE} && "${con}" != "${ap_uuid}" ]]
}

# Re-read NM after the worker exits, including after a signal or lost reply.
# Write the banner before deleting so a failed delete can be retried safely.
finish_submission() {
  local con ap_uuid storage ssid=''
  [[ -f "${SUBMISSION_FILE}" ]] || return 0
  read_submission && storage="$(profile_storage "${con}")" || return 1
  if [[ "${storage}" == saved ]]; then
    rm -f -- "${FORCE_FLAG}" "${ERROR_MARKER}" || return 1
  else
    if [[ "${storage}" == temporary ]]; then
      ssid="$(bounded 1 "${NMCLI}" -g 802-11-wireless.ssid connection show uuid "${con}" 2>/dev/null)" || return 1
    fi
    atomic_write "${ERROR_MARKER}" "ssid=${ssid}"$'\nreason=auth_or_timeout' || return 1
    if [[ "${storage}" == temporary ]]; then
      bounded 1 "${NMCLI}" connection delete uuid "${con}" >/dev/null 2>&1 || return 1
    fi
  fi
  rm -f -- "${SUBMISSION_FILE}"
}

service_stop() {
  local rc=0 action=start state
  [[ -e "${ACTIVE_FLAG}" || -e "${SOCKET_DROPIN}" ]] || return 0
  # A propagated stop may already have closed the socket. The binding
  # still tells us that the page could have occupied port 80.
  [[ ! -e "${SOCKET_DROPIN}" ]] || action=restart
  bounded 0.4 "${SYSTEMCTL}" --no-block stop "${PORTAL_SOCKET}" || rc=1
  bounded 0.4 "${SYSTEMCTL}" --no-block stop "${PORTAL_SERVICE_GLOB}" || rc=1
  rm -f -- "${SOCKET_DROPIN}" "${DNS_CAPTURE_FILE}" || rc=1
  if [[ -e "${ACTIVE_FLAG}" ]]; then delete_ap || rc=1; fi
  state="$(bounded 0.4 "${SYSTEMCTL}" is-system-running 2>/dev/null)"
  if [[ "${state}" != stopping ]]; then
    bounded 0.4 "${SYSTEMCTL}" reset-failed "${CERAUI_SERVICE}" || rc=1
    bounded 0.4 "${SYSTEMCTL}" --no-block "${action}" "${CERAUI_SERVICE}" || rc=1
  fi
  # This is best effort during stop. A fresh start retries before admission.
  finish_submission || log "WARN: could not finish the submitted network during stop"
  if (( rc )); then log "WARN: setup cleanup incomplete"; return 1; fi
  rm -f -- "${ACTIVE_FLAG}"
}

# Shared mode itself can report limited connectivity. After AP activation
# only a default route is evidence of another uplink.
check_routes() {
  local family routes
  for family in 4 6; do
    routes="$(bounded 2 "${IP_BIN}" "-${family}" route show default)" || return 1
    if [[ "${routes}" == 'default '* ]]; then return 2; fi
    [[ -z "${routes}" ]] || return 1
  done
}

bring_up_ap() {
  local rows row iface index mac phy rc override="${AP_IFACE}"
  rows="$(bounded 6 "${WIFI_SELECT}" ap-radios)" || return 1
  while IFS= read -r row; do
    IFS=$'\t' read -r iface index mac <<<"${row}"
    [[ -n "${iface}" && ( -z "${override}" || "${iface}" == "${override}" ) ]] || continue
    [[ "${iface}" != '*' && "${iface}" != *\\ ]] || continue
    phy="$(radio_phy "${iface}")" || continue
    bounded 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" || continue
    cache_scan "${iface}" || return 1
    rc=0
    activate_ap "${row}" "${phy}" || rc=$?
    case "${rc}" in
      0) return 0 ;;
      2) service_stop; return ;;
      3)
        # Never reuse a socket with an outstanding bind or uncertain stop.
        if [[ -e "${SOCKET_DROPIN}" ]]; then
          stop_portal_socket && socket_quiet || return 1
        fi
        service_stop || return 1 ;;
      *) return 1 ;;
    esac
  done <<<"${rows}"
  log "no usable setup radio; retrying later"
  return 1
}

activate_ap() {
  local iface index mac phy="$2" ssid rc=0 boot marker ap_uuid
  IFS=$'\t' read -r iface index mac <<<"$1"
  boot="$(<"${BOOT_ID_FILE}")" && [[ "${boot}" =~ ${UUID_RE} ]] || return 1
  IFS= read -r ap_uuid </proc/sys/kernel/random/uuid && [[ "${ap_uuid}" =~ ${UUID_RE} ]] || return 1
  ssid="$(ap_ssid)"
  log "starting provisioning AP on ${iface} (gateway ${AP_GW}/${AP_PREFIX}, WPA2)"

  printf -v marker 'ssid=%s\ngateway=%s\niface=%s\nboot_id=%s\ncon=%s\nuser_con=%s\nphy=%s\nifindex=%s\nperm_mac=%s\nap_uuid=%s' \
    "${ssid}" "${AP_GW}" "${iface}" "${boot}" "${AP_CON_NAME}" "${USER_CON_NAME}" "${phy}" "${index}" "${mac}" "${ap_uuid}"
  atomic_write "${ACTIVE_FLAG}" "${marker}" || return 1
  # NM's shared dnsmasq reads the capture at activation time.
  write_dns_capture || return 1

  # The profile is autoconnect=no; it is never selected automatically on reboot.
  # Both worker streams reach the journal. nmcli diagnostics can echo profile values.
  if ! bounded 5 "${NMCLI}" connection add \
      type wifi ifname "${iface}" con-name "${AP_CON_NAME}" \
      save no autoconnect no ssid "${ssid}" \
      802-11-wireless.mode ap 802-11-wireless.band bg \
      ipv4.method shared ipv4.addresses "${AP_GW}/${AP_PREFIX}" \
      wifi-sec.key-mgmt wpa-psk wifi-sec.psk "${AP_PASSPHRASE}" connection.uuid "${ap_uuid}" >/dev/null 2>&1; then
    return 3
  fi


  if [[ ! -e "${FORCE_FLAG}" ]]; then
    have_connectivity || rc=$?
    case "${rc}" in 0) return 2 ;; 1) ;; *) return 1 ;; esac
  fi
  [[ "$(radio_phy "${iface}")" == "${phy}" ]] || return 3
  bounded 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" || return 3
  bounded 14 "${NMCLI}" connection up uuid "${ap_uuid}" >/dev/null 2>&1 || return 3
  if [[ ! -e "${FORCE_FLAG}" ]]; then check_routes || return "$?"; fi
  AP_IFACE="${iface}"
  start_portal_socket || return "$?"
  owned_active_radio "${ap_uuid}" >/dev/null || return 1
  log "setup page listening on ${AP_GW}:80"
}

# The detached worker switches the marker radio from AP to client mode.
bounded_connect() {
  bounded "${CONNECT_HARD_TIMEOUT}" "${NMCLI}" --wait "${CONNECT_WAIT}" connection up uuid "$1" ifname "${2//\\/\\\\}" >/dev/null 2>&1
}

# A reply without the radio's own row proves nothing about it.
joined_on_radio() {
  local devices
  devices="$(bounded 2 env LC_ALL=C.UTF-8 "${NMCLI}" --mode multiline --terse --escape no \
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
  states="$(bounded 3 env LC_ALL=C.UTF-8 "${NMCLI}" --escape no \
    -g GENERAL.IP4-CONNECTIVITY,GENERAL.IP6-CONNECTIVITY device show "${iface//\\/\\\\}" 2>/dev/null)" ||
    return 1
  [[ "${states}" == *$'\n'* ]] || return 1
  v4="${states%%$'\n'*}" v6="${states#*$'\n'}"
  for family in 4 6; do
    if [[ "${family}" == 4 ]]; then state="${v4}"; else state="${v6}"; fi
    [[ "${state}" =~ ^[0-4](\ |$) && "${state}" != *$'\n'* ]] || continue
    bounded 2 "${IP_BIN}" -o "-${family}" address show dev "${iface}" scope global |
      awk '$3 ~ /^inet6?$/ && $0 !~ / (tentative|dadfailed|deprecated)( |$)/ {found=1} END {exit !found}' ||
      continue
    if [[ "${state:0:1}" == [234] ]] ||
      bounded 2 "${IP_BIN}" "-${family}" route show default dev "${iface}" | grep -q '^default '; then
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
  profile="$(bounded 2 "${NMCLI}" -g connection.uuid,connection.autoconnect,802-11-wireless.ssid \
    connection show uuid "$1" 2>/dev/null)" || return 1
  [[ -n "$2" && "${profile}" == "$1"$'\nyes\n'"$2" ]]
}

# A failed launch reply can withdraw the pair while connect is running.
# No pair is a safe no-op only outside setup or with a working AP and page.
setup_idle() {
  [[ ! -f "${ACTIVE_FLAG}" ]] || {
    [[ -f "${SOCKET_DROPIN}" ]] &&
      bounded 2 "${SYSTEMCTL}" is-active --quiet "${PORTAL_SOCKET}" &&
      owned_active_radio "$(marker_value ap_uuid)" >/dev/null
  }
}

connect_target() {
  local con ap_uuid iface phy index mac attempt_ssid storage
  [[ -f "${ACTIVE_FLAG}" ]] || return 0
  if [[ ! -f "${SUBMISSION_FILE}" ]]; then setup_idle; return; fi
  # Drain accepted handlers before reading the last complete submission.
  sleep "${CONNECT_FLUSH_DELAY}" || return 1
  if [[ ! -f "${SUBMISSION_FILE}" ]]; then setup_idle; return; fi
  stop_portal_socket || return 1
  read_submission && storage="$(profile_storage "${con}")" || return 1
  [[ "${storage}" != saved ]] || return 0
  [[ "${storage}" == temporary ]] || return 1
  iface="$(owned_active_radio "${ap_uuid}")" || return 1
  phy="$(marker_value phy)"
  index="$(marker_value ifindex)"
  mac="$(marker_value perm_mac)"
  attempt_ssid="$(profile_field "${con}" 802-11-wireless.ssid)" || return 1
  log "attempting to join the submitted network"
  bounded 5 "${NMCLI}" --wait 3 connection down uuid "${ap_uuid}" >/dev/null 2>&1 &&
    [[ "$(radio_phy "${iface}")" == "${phy}" ]] &&
    bounded 4 "${WIFI_SELECT}" check-radio "${iface}" "${index}" "${mac}" &&
    bounded_connect "${con}" "${iface}" && verified_join "${iface}" "${phy}" "${con}" || return 1
  bounded 4 "${NMCLI}" connection modify uuid "${con}" connection.autoconnect yes >/dev/null 2>&1 ||
    { submission_saved "${con}" "${attempt_ssid}" && verified_join "${iface}" "${phy}" "${con}"; }
}

start() {
  local rc=0
  service_stop || return 1
  prepare_state && remove_dns_capture && finish_submission && remove_leftovers || return 1
  normalize_legacy_portal_profile
  should_start_portal || rc=$?
  case "${rc}" in
    0) bring_up_ap ;;
    1) log "saved Wi-Fi or connectivity detected; setup not needed" ;;
    *) log "could not determine network state"; return 1 ;;
  esac
}

case "${1:-start}" in
  start) start ;;
  service-stop) service_stop ;;
  stop|teardown)
    if [[ "$1" == teardown ]]; then
      rm -f -- "${FORCE_FLAG}" "${STATE_DIR}/teardown-requested" || exit 1
    fi
    "${SYSTEMCTL}" stop ceralive-provision.service && [[ ! -e "${ACTIVE_FLAG}" ]] ;;
  connect) connect_target ;;
  connect-done)
    if [[ -f "${SUBMISSION_FILE}" ]] || ! setup_idle; then
      "${SYSTEMCTL}" --no-block --job-mode=fail restart ceralive-provision.service
    fi ;;
  *) die "use systemctl for setup, or ceralive-provision stop | teardown" ;;
esac
