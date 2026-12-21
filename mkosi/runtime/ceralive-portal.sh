#!/bin/bash
#
# ceralive-portal.sh — captive-portal HTTP handler for first-boot WiFi provisioning
# (Task 14, part 2). One instance per TCP connection: systemd's ceralive-portal.socket
# (Accept=yes) passes the connected socket as this process's stdin+stdout (the classic
# inetd model), so the request is read from stdin and the response written to stdout.
#
# WHY this mechanism: the image ships NO busybox httpd / python3 / socat / nc (socat and
# netcat were moved to the debug add-on — see manifests/packages/removed.md), so a
# socket-activated bash handler is the lightest viable HTTP server already present
# (systemd + bash only, zero extra packages). SC2: this is a STANDALONE plain-HTML page,
# NOT a CeraUI frontend integration — no build step, no JS framework.
#
# FLOW:
#   GET  <any path>  → serve the provisioning form. The SSID <datalist> is populated
#                      from the pre-AP scan cache (single radio can't scan in AP mode)
#                      and free-text entry is always allowed. A prior failed attempt is
#                      shown as an error banner (read from the last-error marker).
#   POST /           → validate ssid/passphrase, load an in-memory NM profile from a
#                      root-only runtime keyfile, publish the submission, then
#                      request the fixed join unit.
#                      The worker drains handlers before switching radio modes.
#
# Credentials never become process arguments, which any local process can read.
# The SSID is written as a keyfile byte list and the password with keyfile
# escapes, so neither can add a line or a setting to the profile.
#
# shellcheck shell=bash

# Keep traces off the socket and journal. Unsetting BASH_XTRACEFD can close stdout.
{ set +x; } >/dev/null 2>&1
export -n SHELLOPTS BASH_XTRACEFD PS4
set -uo pipefail

PROG="ceralive-portal"
log() { logger -t "${PROG}" -- "$*" 2>/dev/null || true; }

# --- config / test seams (overridable for the offline proof harness) ----------
NMCLI="${NMCLI:-nmcli}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
USER_CON_NAME="${CERALIVE_USER_CON_NAME:-ceralive-wifi}"
UUID_FILE="${CERALIVE_UUID_FILE:-/proc/sys/kernel/random/uuid}"
# NM keeps profiles in its runtime directory in memory only, as for `save no`.
NM_RUNTIME_DIR="${CERALIVE_NM_RUNTIME_DIR:-/run/NetworkManager/system-connections}"

ACTIVE_FLAG="${CERALIVE_PROVISION_ACTIVE_FLAG:-/run/ceralive/provision/portal-active}"
RUN_DIR="${ACTIVE_FLAG%/*}"
SUBMISSION_FILE="${RUN_DIR}/submission"
SCAN_CACHE="${CERALIVE_PROVISION_SCAN_CACHE:-${RUN_DIR}/scan.txt}"
ERROR_MARKER="${CERALIVE_PROVISION_ERROR_MARKER:-${RUN_DIR}/last-error}"
SOCKET_DROPIN="${CERALIVE_PORTAL_SOCKET_DROPIN:-/run/systemd/system/ceralive-portal.socket.d/10-bind.conf}"
HOSTNAME_FILE="${CERALIVE_HOSTNAME_FILE:-/etc/hostname}"
HOST_INDEX_FILE="${CERALIVE_HOSTNAME_INDEX_FILE:-/etc/ceralive/host_index}"
HOSTNAME_BIN="${CERALIVE_HOSTNAME_BIN:-hostname}"
BUSCTL="${CERALIVE_BUSCTL:-busctl}"
TIMEOUT="${CERALIVE_TIMEOUT:-timeout}"

READ_TIMEOUT="${CERALIVE_PORTAL_READ_TIMEOUT:-5}"     # bound a slow/hung client
MAX_BODY="${CERALIVE_PORTAL_MAX_BODY:-4096}"          # cap the POST body read
PORTAL_MARK_SVG="${CERALIVE_PORTAL_MARK_SVG:-/usr/share/ceralive/brand/ceralive-mark-small-dark.svg}"
PORTAL_MARK_MAX_BYTES=65536

# --- helpers ------------------------------------------------------------------
# HTML-escape untrusted text (scanned SSIDs, submitted values) before echoing it back.
html_escape() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  s="${s//\"/&quot;}"
  printf '%s' "${s}"
}

# Decode application/x-www-form-urlencoded: '+' → space, then %XX → byte.
urldecode() {
  local data="${1//+/ }"
  printf '%b' "${data//%/\\x}"
}

# Pull one field's raw (still-encoded) value out of an &-joined body.
form_field() {
  local body="$1" key="$2" pair
  local IFS='&'
  for pair in ${body}; do
    case "${pair}" in
      "${key}="*) printf '%s' "${pair#*=}"; return 0 ;;
    esac
  done
  return 0
}

# HTTP/1.0 + Connection: close — no keep-alive ambiguity for a one-shot handler.
send_response() {
  local status="$1" body="$2" len
  len="$(printf '%s' "${body}" | wc -c)"
  printf 'HTTP/1.0 %s\r\n' "${status}"
  printf 'Content-Type: text/html; charset=utf-8\r\n'
  printf 'Content-Length: %s\r\n' "${len}"
  printf 'Cache-Control: no-store\r\n'
  printf 'Connection: close\r\n'
  printf '\r\n'
  printf '%s' "${body}"
}

device_ssid() {
  local s=""
  [ -f "${ACTIVE_FLAG}" ] && s="$(sed -n 's/^ssid=//p' "${ACTIVE_FLAG}" | head -n1)"
  printf '%s' "${s:-CeraLive-Setup}"
}

avahi_publishes() {
  local expected="$1" output signature value extra name line_count
  command -v "${BUSCTL}" >/dev/null 2>&1 || return 1
  command -v "${TIMEOUT}" >/dev/null 2>&1 || return 1
  output="$("${TIMEOUT}" --foreground 3 "${BUSCTL}" --system call \
    org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetState 2>/dev/null)" || return 1
  line_count="$(printf '%s\n' "${output}" | wc -l)" || return 1
  [ "${line_count}" = 1 ] || return 1
  read -r signature value extra <<<"${output}"
  [ "${signature}" = i ] && [ "${value}" = 2 ] && [ -z "${extra:-}" ] || return 1
  output="$("${TIMEOUT}" --foreground 3 "${BUSCTL}" --system call \
    org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostName 2>/dev/null)" || return 1
  line_count="$(printf '%s\n' "${output}" | wc -l)" || return 1
  [ "${line_count}" = 1 ] || return 1
  read -r signature value extra <<<"${output}"
  [[ "${signature}" = s && "${value}" = \"*\" && -z "${extra:-}" ]] || return 1
  name="${value#\"}"
  name="${name%\"}"
  [ "${name}" = "${expected}" ]
}

# Return a name only after the persisted claim, hostname file, and runtime
# hostname agree. During an in-flight first-boot claim the portal must not
# advertise the factory seed as though it were the final reachable address.
committed_mdns_name() {
  local index static_name runtime_name expected
  [ -r "${HOST_INDEX_FILE}" ] && [ -r "${HOSTNAME_FILE}" ] || return 1
  index="$(cat -- "${HOST_INDEX_FILE}")" || return 1
  static_name="$(cat -- "${HOSTNAME_FILE}")" || return 1
  runtime_name="$("${HOSTNAME_BIN}" 2>/dev/null)" || return 1
  [[ "${index}" =~ ^[1-9][0-9]*$ ]] && (( index <= 9999 )) || return 1
  if [ "${index}" = 1 ]; then
    expected="ceralive"
  else
    expected="ceralive${index}"
  fi
  [ "${static_name}" = "${expected}" ] && [ "${runtime_name}" = "${expected}" ] || return 1
  avahi_publishes "${expected}" || return 1
  printf '%s.local' "${expected}"
}

# Build <option> rows from the cached scan, HTML-escaped, deduped by the cache writer.
scan_options() {
  local ssid
  [ -f "${SCAN_CACHE}" ] || return 0
  while IFS= read -r ssid; do
    [ -n "${ssid}" ] || continue
    printf '      <option value="%s"></option>\n' "$(html_escape "${ssid}")"
  done <"${SCAN_CACHE}"
}

# Render the error banner from the last-error marker (only after a failed attempt).
error_banner() {
  [ -f "${ERROR_MARKER}" ] || return 0
  local ssid
  ssid="$(sed -n 's/^ssid=//p' "${ERROR_MARKER}" | head -n1)"
  printf '    <div class="err" role="alert">Could not join <b>%s</b>. Check the password and try again.</div>\n' \
    "$(html_escape "${ssid}")"
}

brand_mark_img() {
  local size encoded
  if [[ ! -f "${PORTAL_MARK_SVG}" || ! -r "${PORTAL_MARK_SVG}" ]]; then
    log "skipping portal brand mark: not a readable regular file: ${PORTAL_MARK_SVG}"
    return 0
  fi
  if ! size="$(stat -c %s -- "${PORTAL_MARK_SVG}" 2>/dev/null)"; then
    log "skipping portal brand mark: stat failed: ${PORTAL_MARK_SVG}"
    return 0
  fi
  if [[ "${size}" -gt "${PORTAL_MARK_MAX_BYTES}" ]]; then
    log "skipping portal brand mark: exceeds ${PORTAL_MARK_MAX_BYTES} bytes: ${PORTAL_MARK_SVG}"
    return 0
  fi
  if ! command -v base64 >/dev/null 2>&1; then
    log "skipping portal brand mark: base64 unavailable"
    return 0
  fi
  if ! encoded="$(base64 -w0 -- "${PORTAL_MARK_SVG}" 2>/dev/null)"; then
    log "skipping portal brand mark: base64 failed: ${PORTAL_MARK_SVG}"
    return 0
  fi
  printf '  <img class="mark" src="data:image/svg+xml;base64,%s" alt="" width="40" height="40">\n' "${encoded}"
  return 0
}

page_head() {
  local title="$1"
  cat <<HTML
<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${title}</title>
<style>
  :root{color-scheme:dark}
  body{font-family:system-ui,-apple-system,sans-serif;margin:0;background:#080D09;color:#EBF0EC;
       display:flex;min-height:100vh;align-items:center;justify-content:center}
  .card{width:min(92vw,26rem);background:#0F130F;border:1px solid #252B26;border-radius:14px;
        padding:1.5rem 1.4rem;box-shadow:0 10px 40px rgba(0,0,0,.4)}
  h1{font-size:1.15rem;margin:.1rem 0 1rem}
  label{display:block;font-size:.85rem;margin:.9rem 0 .3rem;color:#808981}
  input{width:100%;box-sizing:border-box;padding:.7rem .8rem;border-radius:9px;border:1px solid #252B26;
        background:#1C211D;color:#EBF0EC;font-size:1rem}
  button{margin-top:1.2rem;width:100%;padding:.8rem;border:0;border-radius:9px;background:#ABE841;
         color:#010502;font-size:1rem;font-weight:600;cursor:pointer}
  .muted{color:#808981;font-size:.78rem;margin-top:1rem;line-height:1.4}
  .mark{display:block;margin:0 0 .75rem}
  .err{background:#0F130F;border:1px solid #D81327;color:#EBF0EC;padding:.6rem .75rem;border-radius:9px;
       font-size:.85rem;margin-bottom:.4rem}
</style></head><body><div class="card">
HTML
  brand_mark_img
}

render_form() {
  local dev_ssid; dev_ssid="$(device_ssid)"
  { page_head "Connect CeraLive to WiFi"
    printf '  <h1>Connect %s to WiFi</h1>\n' "$(html_escape "${dev_ssid}")"
    error_banner
    cat <<'HTML'
  <form method="POST" action="/">
    <label for="ssid">Network name (SSID)</label>
    <input id="ssid" name="ssid" list="ssids" autocomplete="off" autocapitalize="off"
           spellcheck="false" required maxlength="32" placeholder="Pick or type a network">
    <datalist id="ssids">
HTML
    scan_options
    cat <<'HTML'
    </datalist>
    <label for="psk">Password</label>
    <input id="psk" name="psk" type="password" autocomplete="off" minlength="8" maxlength="63"
           placeholder="Leave empty for an open network">
    <button type="submit">Connect</button>
  </form>
  <p class="muted">The setup hotspot may disappear while the device tries to join.
     If it returns, reconnect to it and check your network details.</p>
</div></body></html>
HTML
  }
}

render_connecting() {
  local ssid mdns_name destination
  ssid="$(html_escape "$1")"
  mdns_name="$(committed_mdns_name 2>/dev/null || true)"
  if [ -n "${mdns_name}" ]; then
    destination="at <b>$(html_escape "${mdns_name}")</b>"
  else
    destination='using its selected deterministic address: <b>ceralive.local</b>, then <b>ceralive2.local</b>, <b>ceralive3.local</b>, and so on'
  fi
  { page_head "Connecting…"
    printf '  <h1>Connecting to %s…</h1>\n' "${ssid}"
    cat <<'HTML'
  <p class="muted">The device will try to join your network. If the setup hotspot
     returns, reconnect to it and try again. Once connected, look for
HTML
    printf '     CeraUI on your network %s.</p>\n' "${destination}"
    cat <<'HTML'
</div></body></html>
HTML
  }
}

render_invalid() {
  local msg; msg="$(html_escape "$1")"
  { page_head "Check your entry"
    printf '    <div class="err" role="alert">%s</div>\n' "${msg}"
    cat <<'HTML'
  <form method="POST" action="/">
    <label for="ssid">Network name (SSID)</label>
    <input id="ssid" name="ssid" list="ssids" autocomplete="off" autocapitalize="off"
           spellcheck="false" required maxlength="32" placeholder="Pick or type a network">
    <datalist id="ssids">
HTML
    scan_options
    cat <<'HTML'
    </datalist>
    <label for="psk">Password</label>
    <input id="psk" name="psk" type="password" autocomplete="off" minlength="8" maxlength="63"
           placeholder="Leave empty for an open network">
    <button type="submit">Connect</button>
  </form>
</div></body></html>
HTML
  }
}

# --- credential handoff -------------------------------------------------------
arm_profile_cleanup() {
  trap 'rm -f -- "${PROFILE_TEMP}" "${PROFILE_FILE}"' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
}

# The display name is not ownership. Load a fresh, in-memory NM profile and hand
# its UUID and the serving AP identity to the worker.
# Builtins write the network name and password into a 0600 keyfile, named by
# UUID, in NM's runtime directory; only the path reaches nmcli. The settings
# match `nmcli connection add type wifi ifname '*' save no autoconnect no`.
# The handler owns the file until the join is queued. nmcli can exit 0 on rejection,
# so only a listed UUID counts as loaded; otherwise the file is removed.
# stdout is the client socket. Discard stderr too: diagnostics can echo form values.
write_user_profile() {
  local uuid="$1" ssid="$2" psk="$3" bytes byte list='' profiles rc=0
  bytes="$(printf '%s' "${ssid}" | od -An -v -tu1)" || return 1
  for byte in ${bytes}; do list+="${byte};"; done
  psk="${psk//\\/\\\\}"
  psk="${psk//$'\n'/\\n}"
  psk="${psk//$'\r'/\\r}"
  psk="${psk//$'\t'/\\t}"
  [[ "${psk}" != ' '* ]] || psk="\\s${psk:1}"
  # One request per process. Keep both paths in scope until EXIT, including
  # while rendering the response and asking systemd to queue the join.
  PROFILE_FILE="${NM_RUNTIME_DIR}/${uuid}.nmconnection"
  [[ ! -e "${PROFILE_FILE}" && ! -L "${PROFILE_FILE}" ]] || return 1
  mkdir -p -- "${NM_RUNTIME_DIR}" && PROFILE_TEMP="$(mktemp "${NM_RUNTIME_DIR}/.portal.XXXXXX")" || return 1
  arm_profile_cleanup
  if ! {
      printf '# ceralive-portal %s\n' "${uuid}"
      printf '[connection]\nid=%s\nuuid=%s\ntype=wifi\nautoconnect=false\n\n' "${USER_CON_NAME}" "${uuid}"
      printf '[wifi]\nmode=infrastructure\nssid=%s\n\n' "${list}"
      if [[ -n "${psk}" ]]; then printf '[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n\n' "${psk}"; fi
      printf '[ipv4]\nmethod=auto\n\n[ipv6]\naddr-gen-mode=default\nmethod=auto\n\n[proxy]\n'
    } >"${PROFILE_TEMP}" || ! mv -fT -- "${PROFILE_TEMP}" "${PROFILE_FILE}"; then
    return 1
  fi
  "${NMCLI}" connection load "${PROFILE_FILE}" >/dev/null 2>&1 || rc=$?
  if (( rc == 0 )); then
    profiles="$("${NMCLI}" -g UUID connection show 2>/dev/null)" && grep -qxF -- "${uuid}" <<<"${profiles}" || rc=1
  fi
  return "${rc}"
}

# Publish a complete pair before asking the manager. Serialize only competing
# form writes, never a lifecycle job. A refused second POST leaves the first
# accepted submission in place. The worker drains handlers before reading.
trigger_connect() {
  local temp previous='' interrupted=0 published=0
  flock -w 2 9 || return 1
  [[ -f "${SOCKET_DROPIN}" && "$(sed -n 's/^ap_uuid=//p' "${ACTIVE_FLAG}")" == "$2" ]] || return 1
  if [[ -f "${SUBMISSION_FILE}" ]]; then previous="$(<"${SUBMISSION_FILE}")"; fi
  temp="$(mktemp "${SUBMISSION_FILE}.XXXXXX")" || return 1
  # A previous join may already be queued. If interrupted, let mv finish
  # and undo a successful rename under the lock before that worker reads it.
  trap 'interrupted=143' TERM
  trap 'interrupted=130' INT
  printf '%s %s\n' "$1" "$2" >"${temp}" && mv -fT -- "${temp}" "${SUBMISSION_FILE}" && published=1
  # Remove the keyfile iff the join was not accepted. A signal can arrive
  # after systemd queues the job but before systemctl returns. Ignore it
  # until this same shell has disarmed cleanup or rolled back the pair.
  trap '' TERM INT
  if (( published && interrupted == 0 )) &&
    "${SYSTEMCTL}" --no-block --job-mode=fail start ceralive-provision-connect.service >/dev/null 2>&1; then
    trap - EXIT TERM INT
    return 0
  fi
  # mv itself can be stopped after the rename but before reporting success.
  if [[ -e "${temp}" ]]; then rm -f -- "${temp}"
  elif [[ -n "${previous}" ]]; then printf '%s\n' "${previous}" >"${SUBMISSION_FILE}"
  else rm -f -- "${SUBMISSION_FILE}"; fi
  arm_profile_cleanup
  (( interrupted == 0 )) || exit "${interrupted}"
  return 1
} 9<"${RUN_DIR}"

handle_post() {
  local body="$1" ssid psk uuid profiles ap_uuid response
  ssid="$(urldecode "$(form_field "${body}" ssid)")"
  psk="$(urldecode "$(form_field "${body}" psk)")"

  if [ -z "${ssid}" ] || [ "${#ssid}" -gt 32 ]; then
    send_response "200 OK" "$(render_invalid "Enter a network name (1–32 characters).")"
    return 0
  fi
  if [ -n "${psk}" ] && { [ "${#psk}" -lt 8 ] || [ "${#psk}" -gt 63 ]; }; then
    send_response "200 OK" "$(render_invalid "A WPA2 password must be 8–63 characters (or leave it empty for an open network).")"
    return 0
  fi

  # A stopped or ending setup session takes no more credentials.
  if [[ ! -f "${ACTIVE_FLAG}" || ! -f "${SOCKET_DROPIN}" ]]; then
    send_response "200 OK" "$(render_invalid "Setup is closing on this device, so the network was not saved.")"
    return 0
  fi
  ap_uuid="$(sed -n 's/^ap_uuid=//p' "${ACTIVE_FLAG}" 2>/dev/null)"
  if [[ ! "${ap_uuid}" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] ||
    ! IFS= read -r uuid <"${UUID_FILE}" ||
    [[ ! "${uuid}" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] ||
    ! profiles="$("${NMCLI}" -g UUID connection show 2>/dev/null)" ||
    grep -qxF -- "${uuid}" <<<"${profiles}"; then
    send_response "200 OK" "$(render_invalid "Could not save the network profile. Please try again.")"
    return 0
  fi
  write_user_profile "${uuid}" "${ssid}" "${psk}" || {
    log "nmcli connection add failed (rc=$?)"
    # An error can arrive after NM accepted the add. This UUID was absent
    # before the request; only remove it if the profile is now visible.
    if profiles="$("${NMCLI}" -g UUID connection show 2>/dev/null)" &&
      grep -qxF -- "${uuid}" <<<"${profiles}"; then
      "${NMCLI}" connection delete uuid "${uuid}" >/dev/null 2>&1 ||
        log "could not remove the failed setup profile"
    fi
    send_response "200 OK" "$(render_invalid "Could not save the network profile. Please try again.")"
    return 0
  }

  response="$(render_connecting "${ssid}")"
  if trigger_connect "${uuid}" "${ap_uuid}"; then
    send_response "200 OK" "${response}"
  else
    "${NMCLI}" connection delete uuid "${uuid}" >/dev/null 2>&1 ||
      log "could not remove the unscheduled setup profile"
    log "could not queue setup handoff"
    send_response "200 OK" "$(render_invalid "Could not start the connection. Please try again.")"
  fi
}

# --- request loop (single request per connection) -----------------------------
main() {
  local request_line method rest path line content_length=0 body=""

  IFS= read -r -t "${READ_TIMEOUT}" request_line || return 0
  request_line="${request_line%$'\r'}"
  method="${request_line%% *}"
  rest="${request_line#* }"
  path="${rest%% *}"
  : "${path}"   # parsed for completeness; routing is by method (any path serves the form)

  while IFS= read -r -t "${READ_TIMEOUT}" line; do
    line="${line%$'\r'}"
    [ -z "${line}" ] && break
    case "${line}" in
      [Cc]ontent-[Ll]ength:*)
        content_length="${line#*:}"
        content_length="${content_length// /}"
        ;;
    esac
  done
  [[ "${content_length}" =~ ^[0-9]+$ ]] || content_length=0
  if [ "${content_length}" -gt "${MAX_BODY}" ]; then content_length="${MAX_BODY}"; fi

  if [ "${method}" = "POST" ] && [ "${content_length}" -gt 0 ]; then
    IFS= read -r -t "${READ_TIMEOUT}" -N "${content_length}" body || true
  fi

  case "${method}" in
    POST) handle_post "${body}" ;;
    *)    send_response "200 OK" "$(render_form)" ;;   # GET/probe on any path → the form
  esac
  return 0
}

main "$@"
