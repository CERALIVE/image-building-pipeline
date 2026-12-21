#!/bin/bash
#
# ceralive-healthcheck.sh — gate RAUC `mark-good` on REAL streaming health.
#
# THE HIGHEST-SEVERITY OPERATIONAL TRAP (decisions.md / task 29): a bad bundle
# that merely BOOTS but cannot ENCODE must NOT confirm itself. A naive "kernel
# booted → mark-good" healthcheck would permanently brick every device that
# received that update (recovery = physical reflash). So this script proves the
# streaming stack actually works before calling `rauc mark-good`; if it does not,
# the slot is left UNCONFIRMED and the bootcount adapter rolls it back on the next
# reboot (see platform/boot/ceralive-rauc-boot-adapter.sh + ceralive-boot-state).
#
# HEALTH CHECKS, IN ORDER (ALL must pass within HEALTHCHECK_TIMEOUT):
#   1. ceralive.service is `active`        — the Bun/CeraUI binary that drives
#                                            cerastream/srtla is up (primary signal).
#   2. cerastream binary present + LOADS   — runs under a hard timeout; a dynamic
#   3. srtla_send binary present + LOADS      loader failure (missing libsrt / wrong
#                                            arch) is the canonical can't-encode
#                                            signature → hard fail.
#   4. SRT/SRTLA port reachable            — TCP connect to IRL_SERVER_HOST:PORT;
#                                            NON-FATAL on a fresh offline device.
#
# "REACHABLE" = a TCP connection to the SRT port succeeds. SRT/SRTLA itself is
# UDP; this is deliberately NOT a full SRT handshake (inherited wisdom + brief):
# a successful TCP connect proves the network path + that the cloud edge is
# listening, which is sufficient to confirm reach. The reach check is SKIPPED
# (non-fatal) on a fresh OFFLINE device — when IRL_SERVER_HOST is unset (not yet
# provisioned) OR no non-loopback network interface is up (no link, so no path to
# any receiver). In BOTH cases the local stack checks (service active + binaries
# load) still gate mark-good, so a can't-encode image is still caught and still
# rolls back; a healthy device with no SRT receiver can confirm itself and avoid a
# first-boot rollback loop (the highest brick risk on a single-slot image). Reach
# only HARD-FAILS when the device is BOTH provisioned AND online but the configured
# cloud edge does not answer.
#
# CONFIG (all overridable from /data/ceralive/update.conf; never hardcoded):
#   IRL_SERVER_HOST            irl-srt-server host (empty/offline → skip reach)
#   IRL_SERVER_SRT_PORT        SRT/SRTLA port                       (default 9000)
#   HEALTHCHECK_TIMEOUT        overall seconds to reach health      (default 60)
#   HEALTHCHECK_RETRY_INTERVAL seconds between attempts             (default 5)
#
# IDEMPOTENCY is per BOOT, not per install: the bootloader spends an attempt on
# every boot, including an ordinary reboot of the same slot. /data is shared,
# so only a marker carrying this kernel boot_id can suppress repeated checks.
#
# This is a standalone DEVICE script: it does NOT source the repo lib/common.sh
# (not present on the device). DUAL-TRACK: an inline twin lives in
# mkosi.images/runtime/mkosi.postinst.chroot — keep the two in sync.
#
# NOTE: not `set -e` — the checks are EXPECTED to fail transiently and are retried;
# each is evaluated explicitly so a failing probe never aborts the retry loop.
# shellcheck shell=bash

set -uo pipefail

PROG="ceralive-healthcheck"

state_lib="$(dirname "${BASH_SOURCE[0]}")/ceralive-kernel-state-lib.sh"
[[ -f "${state_lib}" ]] || state_lib=/usr/lib/ceralive/ceralive-kernel-state-lib.sh
# shellcheck source=mkosi/runtime/ceralive-kernel-state-lib.sh
source "${CERALIVE_KERNEL_STATE_LIB:-${state_lib}}"
healthy_state_lib="$(dirname "${state_lib}")/ceralive-healthy-state-lib.sh"
# shellcheck source=mkosi/runtime/ceralive-healthy-state-lib.sh
source "${healthy_state_lib}"

# --- config: defaults first, then /data/ceralive/update.conf overrides them ----
CONF="${CERALIVE_HEALTHCHECK_CONF:-/data/ceralive/update.conf}"
MARKER="${CERALIVE_HEALTHCHECK_MARKER:-/data/ceralive/.slot-marked-good}"
BOOT_ID_FILE="${CERALIVE_HEALTHCHECK_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
PARTLABEL_FAILURE="${CERALIVE_PARTLABEL_FAILURE:-/run/ceralive/partlabel-guard.failed}"
UPDATES_DIR="${CERALIVE_DPKG_UPDATES_DIR:-/var/lib/dpkg/updates}"
DPKG_STATUS_FILE="${CERALIVE_DPKG_STATUS_FILE:-/var/lib/dpkg/status}"
HEALTHY_STATE_FILE="${CERALIVE_HEALTHY_STATE_FILE:-${CERALIVE_UPDATE_STATE_DIR:-/data/ceralive/update-state}/healthy-state.json}"
OS_RELEASE_FILE="${CERALIVE_OS_RELEASE_FILE:-/etc/os-release}"
IMAGE_VERSION_FILE="${CERALIVE_IMAGE_VERSION_FILE:-/etc/ceralive/image-build-commit}"
CMDLINE_FILE="${CERALIVE_HEALTHCHECK_CMDLINE_FILE:-/proc/cmdline}"
DEBUG_MARKER="${CERALIVE_DEBUG_MARKER:-/etc/ceralive/debug-image}"
FORCE_FAIL_MARKER="${CERALIVE_FORCE_HEALTHCHECK_FAIL:-/etc/ceralive/testing/force-healthcheck-fail}"
BOOT_ID=""

CERALIVE_SERVICE="${CERALIVE_SERVICE:-ceralive.service}"
IRL_SERVER_HOST=""
IRL_SERVER_SRT_PORT="9000"
HEALTHCHECK_TIMEOUT="60"
HEALTHCHECK_RETRY_INTERVAL="5"

# Per-probe guards (kept short so a misbehaving binary/port can never hang boot).
BIN_PROBE_TIMEOUT="${BIN_PROBE_TIMEOUT:-5}"
SRT_CONNECT_TIMEOUT="${SRT_CONNECT_TIMEOUT:-5}"

# Test seams: stubbed in the offline proof harness; the real tools on device.
RAUC_BIN="${RAUC_BIN:-rauc}"
DPKG_BIN="${DPKG_BIN:-dpkg}"
SYSTEMCTL_BIN="${SYSTEMCTL_BIN:-systemctl}"
# Streaming binaries to probe (resolved via PATH; /usr/bin on device).
# cerastream replaced ceracoder as the sole streaming engine (retired 2026-06-11).
CERASTREAM_BIN="${CERASTREAM_BIN:-cerastream}"
SRTLA_SEND_BIN="${SRTLA_SEND_BIN:-srtla_send}"
# Link-state probe (iproute2); stubbed in the offline proof harness.
IP_BIN="${IP_BIN:-ip}"
# HTTP(S) control-plane probe (task 15): curl hits the CeraUI backend on :80 and
# the nginx TLS front on :443; stubbed in the offline proof harness.
CURL_BIN="${CURL_BIN:-curl}"
HTTP_PROBE_TIMEOUT="${HTTP_PROBE_TIMEOUT:-5}"
HTTP_STATUS_PATH="${HTTP_STATUS_PATH:-/status}"

ts()   { date -u +%H:%M:%SZ; }
log()  { printf '%s %s: %s\n' "$(ts)" "${PROG}" "$*"; }
fail() { printf '%s %s: FAIL: %s\n' "$(ts)" "${PROG}" "$*" >&2; }

guard_violation() {
  fail "PARTLABEL guard: $*"
  mkdir -p "$(dirname "${PARTLABEL_FAILURE}")" &&
    printf '%s\n' "$*" >>"${PARTLABEL_FAILURE}"
  return 0
}

partlabel_guard() {
  local fstab="${CERALIVE_PARTLABEL_FSTAB:-/etc/fstab}"
  local conf="${CERALIVE_PARTLABEL_RAUC_CONF:-/etc/rauc/system.conf}"
  local lsblk_bin="${CERALIVE_PARTLABEL_LSBLK:-lsblk}"
  local findmnt_bin="${CERALIVE_PARTLABEL_FINDMNT:-findmnt}"
  local rows path parent label type line mount source disk="" expected actual
  local -A parents=() labels=() devices=()
  local -a refs=()
  rm -f -- "${PARTLABEL_FAILURE}" || return 1
  if ! rows="$("${lsblk_bin}" -P -o PATH,PKNAME,PARTLABEL,TYPE)"; then
    guard_violation 'lsblk partition inventory unavailable'; return
  fi
  while IFS= read -r line; do
    [[ "${line}" =~ ^PATH=\"([^\"]*)\"[[:space:]]PKNAME=\"([^\"]*)\"[[:space:]]PARTLABEL=\"([^\"]*)\"[[:space:]]TYPE=\"([^\"]*)\"$ ]] || {
      guard_violation "malformed lsblk row: ${line}"; return;
    }
    path="${BASH_REMATCH[1]}"; parent="${BASH_REMATCH[2]##*/}"
    label="${BASH_REMATCH[3]}"; type="${BASH_REMATCH[4]}"
    [[ "${type}" == part ]] || continue
    if [[ -z "${path}" || -z "${parent}" ]]; then
      guard_violation "partition has no device or parent disk: ${line}"; return
    fi
    parents["${path}"]="${parent}"
    devices["${path}"]="${label}"
    if [[ -n "${label}" ]]; then
      if [[ -n "${labels[${label}]:-}" && "${labels[${label}]}" != "${parent}" ]]; then
        labels["${label}"]+=" ${parent}"
      else
        labels["${label}"]="${parent}"
      fi
    fi
  done <<<"${rows}"
  if [[ ! -r "${fstab}" || ! -r "${conf}" ]]; then
    guard_violation "fstab or RAUC system.conf unavailable: ${fstab} ${conf}"; return
  fi
  local boot_mount=/boot
  if grep -qx 'bootloader=grub' "$conf"; then boot_mount=/boot/efi; fi
  for mount in "$boot_mount" /data; do
    expected="$(awk -v mount="${mount}" '$1 ~ /^PARTLABEL=/ && $2 == mount {sub(/^PARTLABEL=/,"",$1); print $1}' "${fstab}")"
    [[ -n "${expected}" && "${expected}" != *$'\n'* ]] || {
      guard_violation "fstab ${mount} PARTLABEL missing or ambiguous: ${expected}"; return;
    }
    refs+=("${expected}")
  done
  for mount in 0 1; do
    expected="$(awk -v section="[slot.rootfs.${mount}]" '$0 == section {inside=1; next} /^\[/ {inside=0} inside && /^device=\/dev\/disk\/by-partlabel\// {sub(/^device=\/dev\/disk\/by-partlabel\//, ""); print}' "${conf}")"
    [[ -n "${expected}" && "${expected}" != *$'\n'* ]] || {
      guard_violation "RAUC rootfs.${mount} PARTLABEL missing or ambiguous: ${expected}"; return;
    }
    refs+=("${expected}")
  done
  for label in "${refs[@]}"; do
    if [[ -z "${labels[${label}]:-}" ]]; then
      guard_violation "referenced PARTLABEL=${label} absent on all disks"; return
    fi
    if [[ "${labels[${label}]}" == *' '* ]]; then
      guard_violation "duplicate PARTLABEL=${label} across disks ${labels[${label}]}"; return
    fi
  done
  for mount in / "$boot_mount" /data; do
    source="$("${findmnt_bin}" -n -o SOURCE "${mount}")" || {
      guard_violation "${mount} mount source unavailable"; return;
    }
    source="$(readlink -f -- "${source}")" || {
      guard_violation "${mount} source cannot be resolved: ${source}"; return;
    }
    parent="${parents[${source}]:-}"
    [[ -n "${parent}" ]] || { guard_violation "${mount} source ${source} is not an inventoried partition"; return; }
    if [[ -n "${disk}" && "${parent}" != "${disk}" ]]; then
      guard_violation "cross-disk mount: / on ${disk}, ${mount} on ${parent} (${source})"; return
    fi
    disk="${parent}"
    if [[ "${mount}" != / ]]; then
      if [[ "${mount}" == "$boot_mount" ]]; then expected="${refs[0]}"; else expected="${refs[1]}"; fi
      actual="${devices[${source}]:-}"
      [[ "${actual}" == "${expected}" ]] || {
        guard_violation "${mount} source ${source} has PARTLABEL=${actual}, fstab expects ${expected}"; return;
      }
    else
      actual="${devices[${source}]:-}"
      [[ "${actual}" == "${refs[2]}" || "${actual}" == "${refs[3]}" ]] || {
        guard_violation "/ source ${source} has PARTLABEL=${actual}, RAUC expects ${refs[2]} or ${refs[3]}"; return;
      }
    fi
  done
  log "PARTLABEL guard: /, $boot_mount and /data on ${disk}; referenced labels unique"
}

partlabel_guard_ok() {
  if [[ -e "${PARTLABEL_FAILURE}" ]]; then
    fail "PARTLABEL guard refused mark-good: $(<"${PARTLABEL_FAILURE}")"
    return 1
  fi
}

dpkg_integrity_ok() {
  local audit
  local -a entries
  [[ -d "${UPDATES_DIR}" && -r "${DPKG_STATUS_FILE}" ]] || { fail 'dpkg database unavailable'; return 1; }
  shopt -s nullglob dotglob
  entries=("${UPDATES_DIR}"/*)
  shopt -u nullglob dotglob
  if ((${#entries[@]} > 0)); then
    fail 'dpkg updates directory is not empty'
    return 1
  fi
  if ! audit="$("${DPKG_BIN}" --audit 2>&1)" || [[ -n "${audit}" ]]; then
    fail "dpkg audit failed: ${audit}"
    return 1
  fi
}

drill_guard_ok() {
  if [[ -e "${DEBUG_MARKER}" && -e "${FORCE_FAIL_MARKER}" ]]; then
    fail 'debug-image healthcheck failure injection armed'
    return 1
  fi
}

current_build_id() {
  local id=""
  if [[ -r "${OS_RELEASE_FILE}" ]]; then
    id="$(sed -n 's/^BUILD_ID=//p' "${OS_RELEASE_FILE}" | head -n1 | tr -d '"')"
  fi
  if [[ -z "${id}" && -r "${IMAGE_VERSION_FILE}" ]]; then
    id="$(tr -d '\n' <"${IMAGE_VERSION_FILE}")"
  fi
  kernel_build_valid "${id}" || return 1
  printf '%s' "${id}"
}

boot_slot() {
  local cmdline token slot=""
  [[ -r "${CMDLINE_FILE}" ]] || return 1
  cmdline="$(<"${CMDLINE_FILE}")" || return 1
  for token in ${cmdline}; do
    case "${token}" in
      cera_slot=*) slot="${token#cera_slot=}" ;;
      rauc.slot=*)
        [[ -z "${slot}" || "${slot}" == "${token#rauc.slot=}" ]] || return 1
        slot="${token#rauc.slot=}"
        ;;
    esac
  done
  kernel_slot_valid "${slot}" || return 1
  printf '%s' "${slot}"
}

record_healthy_state() {
  local slot="$1" build_id="$2" status_sha="$3" recorded_at record
  recorded_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  kernel_health_valid "${BOOT_ID}" "${slot}" "${build_id}" "${status_sha}" "${recorded_at}" || return 1
  mkdir -p "$(dirname "${HEALTHY_STATE_FILE}")" || return 1
  printf -v record '{"boot_id":"%s","slot":"%s","build_id":"%s","dpkg_status_sha256":"%s","recorded_at":"%s"}' \
    "${BOOT_ID}" "${slot}" "${build_id}" "${status_sha}" "${recorded_at}"
  kernel_atomic_write "${HEALTHY_STATE_FILE}" "${record}"
}

# Is this root the one last confirmed healthy, or an exact copy of it?
healthy_state_matches_root() {
  local build_id status_sha
  local -A health=()
  read_healthy_state "${HEALTHY_STATE_FILE}" health || return 1
  build_id="$(current_build_id)" || return 1
  status_sha="$(sha256sum "${DPKG_STATUS_FILE}" | cut -d' ' -f1)" || return 1
  [[ "${health[build_id]}" == "${build_id}" && "${health[dpkg_status_sha256]}" == "${status_sha}" ]] &&
    [[ -z "${1:-}" || "${health[slot]}" == "$(boot_slot)" ]] &&
    [[ "${1:-}" != boot || "${health[boot_id]}" == "${BOOT_ID}" ]]
}

healthy_state_matches_boot() {
  healthy_state_matches_root boot
}

# An unreadable journal authorizes no trial, but it cannot strand the confirmed root.
load_kernel_state() {
  local overlay="$1/slot-overlay-$2.json"
  if kernel_load_state "$1"; then
    # A full OS has no overlay. Only its own receipt can settle an older trial.
    if [[ "${3:-}" == recover && "${KERNEL_TARGET}" == "$2" && "${KERNEL_STATE}" =~ ^(staging|staged|armed|activating|activated)$ &&
          ! -e "$overlay" && ! -L "$overlay" ]] && healthy_state_matches_root slot; then
      kernel_transition failed kernel_interrupted || return 1
    fi
    return 0
  fi
  KERNEL_STATE="" KERNEL_RECORD="" KERNEL_TARGET="" KERNEL_ATTEMPT=""
  kernel_admit_booted "$2" "${BOOT_ID}" && healthy_state_matches_root || return 1
  # On the first pass only, let a known source recover even with a pending
  # target. A change during the unlocked probes must still fail comparison.
  if [[ "${3:-}" == recover ]] && healthy_state_matches_root slot; then
    ( kernel_retire_inconsistent "$1" "$2" ) && kernel_load_state "$1"
  fi
  return 0
}

load_conf() {
  if [ -r "${CONF}" ]; then
    log "reading config from ${CONF}"
    # shellcheck disable=SC1090
    . "${CONF}"
  else
    log "no readable ${CONF} — using built-in defaults (reach check skipped if IRL_SERVER_HOST unset)"
  fi
}

# Step 1 — the primary health signal: the app that loads the streaming stack.
check_service_active() {
  if "${SYSTEMCTL_BIN}" is-active --quiet "${CERALIVE_SERVICE}"; then
    log "OK: ${CERALIVE_SERVICE} is active"
    return 0
  fi
  fail "${CERALIVE_SERVICE} is NOT active"
  return 1
}

# Steps 2 & 3 — a streaming binary exists, is executable, and its shared libs
# resolve. We do NOT require a specific exit code (srtla_send has no --version and
# prints usage to stderr); we DO fail on a loader error, which
# is the real "boots but can't encode" signature.
check_binary() {
  local bin="$1"
  local path out rc
  path="$(command -v "${bin}" 2>/dev/null || true)"
  if [ -z "${path}" ] || [ ! -x "${path}" ]; then
    fail "streaming binary '${bin}' is missing or not executable"
    return 1
  fi
  out="$(timeout "${BIN_PROBE_TIMEOUT}" "${path}" --version </dev/null 2>&1)"
  rc=$?
  if [ "${rc}" -eq 124 ]; then
    fail "streaming binary '${path}' hung on probe (timed out after ${BIN_PROBE_TIMEOUT}s)"
    return 1
  fi
  if printf '%s' "${out}" | grep -qiE 'error while loading shared libraries|cannot open shared object'; then
    fail "streaming binary '${path}' cannot load its shared libraries (broken encode stack): ${out}"
    return 1
  fi
  log "OK: streaming binary '${path}' present and loads"
  return 0
}

# True when at least one non-loopback link is administratively up — i.e. there is
# some interface on which an SRT receiver could be reached. A fresh OFFLINE device
# has only `lo`, so this is false and the reach probe is skipped (see below). If
# `ip` is unavailable we conservatively report "no network" and skip rather than
# fail, because the local stack checks still gate mark-good.
network_is_up() {
  command -v "${IP_BIN}" >/dev/null 2>&1 || return 1
  "${IP_BIN}" -o link show up 2>/dev/null | grep -v ' lo:' | grep -q 'state UP'
}

# Step 4 — TCP reach to the SRT/SRTLA port (NOT a full SRT handshake; see header).
check_srt_reach() {
   if [ -z "${IRL_SERVER_HOST:-}" ]; then
     log "SKIP: IRL_SERVER_HOST unset in ${CONF} — cannot test SRT reach; relying on local stack checks"
     return 0
   fi
   if ! network_is_up; then
     log "SKIP: no non-loopback interface up (offline device) — SRT reach not testable; relying on local stack checks"
     return 0
   fi
   local host="${IRL_SERVER_HOST}"
   local port="${IRL_SERVER_SRT_PORT:-9000}"
   if command -v nc >/dev/null 2>&1; then
     if nc -z -w"${SRT_CONNECT_TIMEOUT}" "${host}" "${port}" >/dev/null 2>&1; then
       log "OK: SRT port reachable (tcp ${host}:${port})"
       return 0
     fi
   elif timeout "${SRT_CONNECT_TIMEOUT}" bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
     log "OK: SRT port reachable (tcp ${host}:${port} via /dev/tcp)"
     return 0
   fi
   fail "SRT port NOT reachable (tcp ${host}:${port}) — cloud edge unreachable"
   return 1
}

# Step 5 — mDNS self-resolution (non-fatal; warns on failure but does not block mark-good).
# The ceralive-hostname.service establishes Avahi ownership before ceralive.service, so
# by the time this healthcheck runs the system and published hostnames agree. This probe
# verifies that the device can resolve its own .local hostname via mDNS, which is the
# primary discovery mechanism on the LAN. Failure is logged as a WARNING with IP-fallback
# guidance; it does NOT trigger a rollback (mDNS absence on a multicast-blocking network
# must not brick the device).
check_mdns_resolution() {
   local hostname fqdn out rc
   hostname="$(hostname 2>/dev/null || true)"
   if [ -z "${hostname}" ]; then
     printf '%s %s: WARN: cannot read hostname — skipping mDNS check\n' "$(ts)" "${PROG}" >&2
     return 0
   fi
   fqdn="${hostname}.local"
   if ! command -v avahi-resolve-host-name >/dev/null 2>&1; then
     printf '%s %s: WARN: avahi-resolve-host-name not found — mDNS resolution not testable\n' "$(ts)" "${PROG}" >&2
     return 0
   fi
   out="$(timeout 5 avahi-resolve-host-name "${fqdn}" 2>&1)"
   rc=$?
   if [ "${rc}" -eq 0 ]; then
     log "OK: mDNS self-resolution works (${fqdn})"
     return 0
   fi
   printf '%s %s: WARN: mDNS self-resolution failed for %s (rc=%d) — device may not be discoverable by .local hostname on the LAN; if the network blocks multicast, find the device by IP address instead\n' "$(ts)" "${PROG}" "${fqdn}" "${rc}" >&2
   return 0
}

# Step 6 — control-plane reachability over BOTH serving paths (task 15, SC3):
#   :80  — the CeraUI backend, which binds port 80 directly.
#   :443 — the nginx TLS front that terminates HTTPS and proxies to :80.
# NON-FATAL by design, exactly like the mDNS probe: check_service_active already
# gates mark-good on the app being up, and the file header is emphatic that a
# can't-encode slot — not a UI/TLS hiccup — is what must roll a slot back. An nginx
# or cert transient must NOT brick a device whose port-80 backend is otherwise
# healthy (port 80 keeps serving regardless), so a failure here WARNs with guidance
# and returns 0. -k on the 443 probe accepts the per-device self-signed cert (SC3).
check_tls_endpoints() {
   if ! command -v "${CURL_BIN}" >/dev/null 2>&1; then
     printf '%s %s: WARN: %s not found — HTTP(S) control-plane probe skipped\n' "$(ts)" "${PROG}" "${CURL_BIN}" >&2
     return 0
   fi
   local code80 code443
   code80="$("${CURL_BIN}" -s -o /dev/null -w '%{http_code}' --max-time "${HTTP_PROBE_TIMEOUT}" \
              "http://127.0.0.1${HTTP_STATUS_PATH}" 2>/dev/null || echo 000)"
   code443="$("${CURL_BIN}" -ks -o /dev/null -w '%{http_code}' --max-time "${HTTP_PROBE_TIMEOUT}" \
               "https://127.0.0.1${HTTP_STATUS_PATH}" 2>/dev/null || echo 000)"
   if [ "${code80}" = "200" ] && [ "${code443}" = "200" ]; then
     log "OK: control plane reachable on :80 (backend) and :443 (nginx TLS) — both 200"
     return 0
   fi
   printf '%s %s: WARN: control-plane probe non-200 (http :80=%s, https :443=%s) — UI may be degraded; port 80 still serves the backend directly, so this does NOT block mark-good. Check ceralive.service, nginx.service and ceralive-tls-firstboot.service\n' \
     "$(ts)" "${PROG}" "${code80}" "${code443}" >&2
   return 0
}

run_checks() {
   check_service_active   || return 1
   check_binary "${CERASTREAM_BIN}" || return 1
   check_binary "${SRTLA_SEND_BIN}" || return 1
   check_srt_reach        || return 1
   check_mdns_resolution  || return 1
   check_tls_endpoints    || return 1
   return 0
}

marker_matches_boot() {
  [ -n "${BOOT_ID}" ] && [ -f "${MARKER}" ] &&
    grep -Fxq "boot-id ${BOOT_ID}" "${MARKER}"
}

data_ready_ok() {
  local helper="${CERALIVE_DATA_READY_BIN:-/usr/libexec/ceralive/ceralive-data-ready}"
  if [[ -e /etc/systemd/system/ceralive-data-ready.service && ! -x "$helper" ]]; then
    fail 'data readiness helper missing; slot left unconfirmed'
    return 1
  fi
  if [[ -x "$helper" ]]; then
    "$helper" || { fail 'persistent data is not ready; slot left unconfirmed'; return 1; }
  fi
}

# A direct reinstall can remove the last selector evidence before either
# writer runs. Save it on the healthy boot, including the first fallback.
remember_os_selections() (
  local status idx
  command -v "${BOOT_STATE_BIN:-ceralive-boot-state}" >/dev/null || return 0
  status="$("$RAUC_BIN" status --detailed --output-format=shell)" || return 1
  os_read_status "$status" && [[ $booted == "$1" ]] || return 1
  for idx in "$booted_idx" "$other_idx"; do
    [[ -n ${counts[$idx]:-} ]] || continue
    os_slot_decision "${KERNEL_STATE_FILE%/*}" "$idx" save || return 1
  done
)

mark_good() {
   data_ready_ok || return 1
   partlabel_guard_ok && dpkg_integrity_ok && drill_guard_ok || return 1
   local slot build_id status_sha
   if ! slot="$(boot_slot)" || ! build_id="$(current_build_id)" ||
      ! status_sha="$(sha256sum "${DPKG_STATUS_FILE}" | cut -d' ' -f1)"; then
     fail 'cannot establish slot, image build or dpkg status digest'
     return 1
   fi
  if ! command -v "${RAUC_BIN}" >/dev/null 2>&1; then
    fail "rauc ('${RAUC_BIN}') not found — cannot mark the slot good"
    return 1
  fi
  [[ "${slot}" == "$1" ]] && kernel_snapshot_matches "${KERNEL_STATE_FILE%/*}/slot-overlay-${slot}.json" "$2" ||
    { fail 'kernel identity mismatch'; return 1; }
  log "all health checks passed — calling '${RAUC_BIN} status mark-good'"
  if "${RAUC_BIN}" status mark-good; then
    remember_os_selections "$slot" || log 'OS selection status unavailable; keeping the existing evidence'
    local temporary="${MARKER}.tmp.$$"
    if ! { mkdir -p "$(dirname "${MARKER}")" &&
      printf 'marked-good %s\nboot-id %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${BOOT_ID}" >"${temporary}" &&
      mv -fT "${temporary}" "${MARKER}"; }; then
      rm -f "${temporary}"
      fail "slot marked good but boot marker could not be written"
      return 1
    fi
    if ! record_healthy_state "${slot}" "${build_id}" "${status_sha}"; then
      fail "slot marked good but healthy-state record could not be written"
      return 1
    fi
    kernel_confirm_boot || { fail 'kernel confirmation persistence failed'; return 1; }
    log "slot marked good; wrote idempotency marker ${MARKER} and ${HEALTHY_STATE_FILE}"
    return 0
  fi
  fail "'${RAUC_BIN} status mark-good' failed — slot left unconfirmed (will roll back)"
  return 1
}

main() {
   data_ready_ok || exit 1
   partlabel_guard_ok && dpkg_integrity_ok && drill_guard_ok || exit 1
  load_conf

  if ! BOOT_ID="$(cat "${BOOT_ID_FILE}")" ||
    ! kernel_uuid_valid "${BOOT_ID}"; then
    fail "cannot establish current boot identity — slot left unconfirmed"
    exit 1
  fi
  local state_dir="${CERALIVE_UPDATE_STATE_DIR:-${HEALTHY_STATE_FILE%/*}}" expected
  kernel_lock_activation 0 || { fail 'activation lock unavailable; slot left unconfirmed'; exit 1; }
  local kernel_slot
  kernel_slot="$(boot_slot)" || { fail 'cannot establish slot, image build or dpkg status digest'; exit 1; }
  load_kernel_state "${state_dir}" "${kernel_slot}" recover || { fail 'invalid kernel state'; exit 1; }
  kernel_reconcile_boot "${kernel_slot}" "${BOOT_ID}" || {
    fail 'kernel identity or reconciliation failed; slot left unconfirmed'
    exit 1
  }
  if marker_matches_boot && healthy_state_matches_boot; then
    kernel_confirm_boot || { fail 'kernel confirmation persistence failed'; exit 1; }
    log "marker ${MARKER} matches this boot — already confirmed good; no-op"
    exit 0
  fi
  # Do not hold up activation during service retries. A decision made on the
  # earlier snapshot cannot authorize mark-good after a concurrent transition.
  local overlay="${state_dir}/slot-overlay-${kernel_slot}.json" expected_overlay=""
  [[ ! -e "${overlay}" ]] || kernel_read_document "${overlay}" expected_overlay || { fail 'invalid booted overlay'; exit 1; }
  expected="${KERNEL_RECORD}"
  exec {KERNEL_LOCK_FD}>&-
  if [ -e "${MARKER}" ]; then
    log "marker ${MARKER} belongs to an earlier boot — re-verifying current slot"
  fi

  # NTP can step the wall clock while the service is starting.
  local now deadline attempt
  read -r now _ </proc/uptime || { fail 'cannot read uptime'; exit 1; }
  deadline=$(( ${now%%.*} + HEALTHCHECK_TIMEOUT ))
  attempt=0

  while :; do
    attempt=$(( attempt + 1 ))
    read -r now _ </proc/uptime || { fail 'cannot read uptime'; exit 1; }
    log "streaming healthcheck attempt #${attempt} (deadline in $(( deadline - ${now%%.*} ))s)"
   if run_checks; then
        partlabel_guard_ok && dpkg_integrity_ok && drill_guard_ok || exit 1
      kernel_lock_activation 0 || { fail 'activation lock unavailable; slot left unconfirmed'; exit 1; }
      if ! load_kernel_state "${state_dir}" "${kernel_slot}" || [[ "${KERNEL_RECORD}" != "${expected}" ]]; then
        kernel_admit_booted "${kernel_slot}" "${BOOT_ID}"
        fail 'kernel state changed during health checks; slot left unconfirmed'
        exit 1
      fi
      # Same decision again, on what is on disk now.
      kernel_reconcile_boot "${kernel_slot}" "${BOOT_ID}" || { fail 'kernel identity mismatch'; exit 1; }
      mark_good "${kernel_slot}" "${expected_overlay}"
      exit $?
    fi
    read -r now _ </proc/uptime || { fail 'cannot read uptime'; exit 1; }
    if (( ${now%%.*} >= deadline )); then
      fail "streaming health NOT reached within ${HEALTHCHECK_TIMEOUT}s — NOT calling mark-good; this slot rolls back on the next reboot"
      exit 1
    fi
    log "retrying in ${HEALTHCHECK_RETRY_INTERVAL}s..."
    sleep "${HEALTHCHECK_RETRY_INTERVAL}"
  done
}

if [[ "${1:-}" == --partlabel-guard ]]; then
  partlabel_guard
else
  main "$@"
fi
