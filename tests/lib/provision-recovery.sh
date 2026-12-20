# shellcheck shell=bash

OLD_ROW=$'wlP2p33s0\t4\t02:00:00:00:00:04'
export OLD_SOLE_ROW=$'wlP3p1s0\t6\t02:00:00:00:00:06'
USB_ROW=$'wlxUSB\t5\t02:00:00:00:00:05'
USB2_ROW=$'wlxUSB2\t8\t02:00:00:00:00:08'
SIBLING_ROW=$'wlSibling\t7\t02:00:00:00:00:07'
SAVED_WPA3=61552c28-794a-46fb-8a8a-ed0a643abf95
FIXTURE_AP_UUID=2438f9fe-af03-4ef1-b962-442cacfb9357
SAME_NAME_STATION=912675fe-ec74-4c83-bf5b-b25b3f29d444

# Fault injection for convergence checks. STUB_FAULT="action|argv glob|first|last"
# makes matching stub calls first..last fail, or kill the provisioning process
# (FIXTURE_PROCESS) before the call takes effect, or ("run-<verb>") run that
# provisioning command from inside the call, or ("stopjob", "jobfail") have the
# fake manager see a CeraUI stop queued meanwhile or a CeraUI job that is
# accepted and then fails; those three let the call proceed. "empty" answers
# successfully with no output, "partial" with only the loopback device.
stub_fault() {
  local action pattern first last count=0 file="${FIXTURE_JOBS}/fault-count"
  [[ -n "${STUB_FAULT:-}" ]] || return 0
  IFS='|' read -r action pattern first last <<<"${STUB_FAULT}"
  # shellcheck disable=SC2053 # the pattern is a glob on purpose
  [[ "$*" == ${pattern} ]] || return 0
  if [[ -f "${file}" ]]; then count="$(<"${file}")"; fi
  count=$(( count + 1 ))
  printf '%s\n' "${count}" >"${file}"
  (( count >= first && count <= last )) || return 0
  case "${action}" in
    kill) kill -KILL "${FIXTURE_PROCESS}" ;;
    run-*) bash "${CERALIVE_PROVISION_BIN}" "${action#run-}" >/dev/null 2>&1; return 0 ;;
    stopjob|jobfail) : >"${FIXTURE_JOBS}/ceraui-${action}"; return 0 ;;
    empty) exit 0 ;;
    partial) printf 'GENERAL.DEVICE:lo\nGENERAL.CON-UUID:\n\n'; exit 0 ;;
  esac
  return 1
}

unit_setting() {
  awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "${RUNTIME}/$1" 2>/dev/null
}

# The manager's part once the settle unit is started: Restart=on-failure runs it
# again after each failure; three attempts bound the check.
run_settle_service() {
  local unit
  local -a start
  unit="$(unit_setting ceralive-provision.service OnFailure)"
  [[ -n "${unit}" && "$(unit_setting "${unit}" Restart)" == on-failure ]] || return 1
  read -r -a start <<<"$(unit_setting "${unit}" ExecStart)"
  [[ "${start[0]:-}" == /usr/local/sbin/ceralive-provision ]] || return 1
  for _ in 1 2 3; do
    bash "${PROVISION}" "${start[@]:1}" >/dev/null 2>&1 && return 0
  done
  return 1
}

# The manager's part when the provisioning unit's start or stop command ends:
# ExecStopPost always runs; a failed command or hook starts the OnFailure
# unit, and a hook may also queue it.
systemd_stop_hooks() {
  local status="$1" unit
  local -a post
  read -r -a post <<<"$(unit_setting ceralive-provision.service ExecStopPost)"
  [[ "${post[0]:-}" == /usr/local/sbin/ceralive-provision ]] || return 1
  unit="$(unit_setting ceralive-provision.service OnFailure)"
  if [[ -n "${unit}" ]]; then rm -f "${FIXTURE_JOBS}/${unit}"; fi
  bash "${PROVISION}" "${post[@]:1}" >/dev/null 2>&1 || status=1
  [[ "${status}" == 0 && ( -z "${unit}" || ! -e "${FIXTURE_JOBS}/${unit}" ) ]] || run_settle_service
}

# The same for the transient credential worker.
run_worker_hooks() {
  local unit
  unit="$(unit_setting ceralive-provision.service OnFailure)"
  if [[ -n "${unit}" ]]; then rm -f "${FIXTURE_JOBS}/${unit}"; fi
  if run_worker_stop_post >/dev/null 2>&1 && [[ -z "${unit}" || ! -e "${FIXTURE_JOBS}/${unit}" ]]; then
    return 0
  fi
  [[ -n "${unit}" && "$(cat "${FIXTURE_JOBS}/worker-on-failure" 2>/dev/null)" == "${unit}" ]] && run_settle_service
}

# A saved profile and a live station of the user's own, on another radio.
seed_user_wifi() {
  printf 'sae\nwlan0\n' >"${FIXTURE_NM}/${SAVED_WPA3}"
  printf 'HomeNet\n*\nyes\nyes\n' >"${FIXTURE_NM}/${SAME_NAME_STATION}"
  printf '%s\n' "${SAME_NAME_STATION}" >"${FIXTURE_NM}/station-wlxUSB"
  (cd "${FIXTURE_NM}" && cat "${SAVED_WPA3}" "${SAME_NAME_STATION}" station-wlxUSB) >"${SANDBOX}/user-wifi.expected"
}

user_wifi_intact() {
  (cd "${FIXTURE_NM}" && cat "${SAVED_WPA3}" "${SAME_NAME_STATION}" station-wlxUSB 2>/dev/null) |
    cmp -s - "${SANDBOX}/user-wifi.expected"
}

seed_recovery_radios() {
  local phy iface index
  while IFS=$'\t' read -r iface index _; do
    phy=onboard; [[ "${iface}" != wlxUSB* ]] || phy="${iface}"
    mkdir -p "${SYSFS_NET}/${iface}" "${SANDBOX}/phys/${phy}"
    printf '%s\n' "${index}" >"${SYSFS_NET}/${iface}/ifindex"
    ln -s "${SANDBOX}/phys/${phy}" "${SYSFS_NET}/${iface}/phy80211"
  done <<<"${OLD_ROW}"$'\n'"${OLD_SOLE_ROW}"$'\n'"${SIBLING_ROW}"$'\n'"${USB_ROW}"$'\n'"${USB2_ROW}"
}

stub_recovery_radios() {
  export OLD_ROW
  make_stub wifi-select \
    'case "$1" in' \
    '  profile-radios) printf "%s\n" "${STUB_ROSTER-$OLD_ROW}"; exit "${STUB_ROSTER_RC:-0}" ;;' \
    '  wlan0-absent) [[ "${STUB_ROSTER_RC:-0}" == 0 ]] || exit "$STUB_ROSTER_RC"' \
    '    [[ -e "$SYSFS_NET/wlan0" || -L "$SYSFS_NET/wlan0" ]] && exit 3; exit 0 ;;' \
    '  ap-radios) [[ -z "${STUB_NO_RADIO:-}" ]] || exit 3; printf "%s\n" "${STUB_RADIOS-$OLD_ROW}" ;;' \
    '  check-radio)' \
    '    [[ ! -f "$FIXTURE_NM/busy-$2" && -d "$SYSFS_NET/$2" ]] || exit 3' \
    '    if [[ -f "$FIXTURE_NM/unplug-$2" ]]; then rm -r -- "$SYSFS_NET/$2"; exit 3; fi ;;' \
    '  *) exit 99 ;;' \
    'esac'
}

# File-backed subset of NM used by recovery. "base" is the fallback for legacy
# probes not involved in the new paths; mutations update actual fixture state.
recovery_nm() {
  local iface uuid ssid pin save auto file field key wpa3 ap_uuid=''
  # Simulate raw profile diagnostics on both streams, even on success.
  if [[ -n "${STUB_PROFILE_DIAGNOSTIC:-}" ]]; then
    case "$*" in
      *'connection up uuid '*|'connection modify uuid '*|'connection add type wifi ifname '*)
        printf '%s\n' "${STUB_PROFILE_DIAGNOSTIC}"
        printf '%s\n' "${STUB_PROFILE_DIAGNOSTIC}" >&2 ;;
    esac
  fi
  wpa3="${FIXTURE_NM}/${SAVED_WPA3}"
  if [[ -f "${FIXTURE_NM}/ap-uuid" ]]; then ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"; fi
  case "$*" in
    'connection add type wifi ifname '*)
      [[ "${STUB_AP_ADD_RC:-0}" == 0 ]] || exit "${STUB_AP_ADD_RC}"
      printf '%s\n' "$6" >"${FIXTURE_NM}/ap-profile"
      uuid="${FIXTURE_AP_UUID}"
      if [[ "${*: -2:1}" == connection.uuid ]]; then uuid="${*: -1}"; fi
      printf '%s\n' "${uuid}" >"${FIXTURE_NM}/ap-uuid"; exit ;;
    'connection up ceralive-ap'|'connection up uuid '*)
      if [[ "$*" != 'connection up ceralive-ap' ]] &&
        [[ ! -f "${FIXTURE_NM}/ap-uuid" || "$4" != "$(<"${FIXTURE_NM}/ap-uuid")" ]]; then exit 10; fi
      [[ "${STUB_AP_UP_RC:-0}" == 0 ]] || exit "${STUB_AP_UP_RC}"
      iface="$(<"${FIXTURE_NM}/ap-profile")"
      printf '%s\n' "${iface}" >"${FIXTURE_NM}/attempted-${iface}"
      if [[ "${STUB_AP_UP_SPEND_ON:-}" == "${iface}" ]]; then
        printf '181.00 181.00\n' >"${CERALIVE_UPTIME_FILE}"
      fi
      if [[ "${STUB_AP_UP_FAIL_ON:-}" == "${iface}" ]]; then exit 4; fi
      if [[ -n "${STUB_AP_UP_COST:-}" ]]; then
        read -r field _ <"${CERALIVE_UPTIME_FILE}"
        printf '%s.00 0.00\n' "$(( ${field%%.*} + STUB_AP_UP_COST ))" >"${CERALIVE_UPTIME_FILE}"
      fi
      cp "${FIXTURE_NM}/ap-profile" "${FIXTURE_NM}/ap-active"
      cp "${CERALIVE_UPTIME_FILE}" "${FIXTURE_NM}/up-at"
      if [[ "${STUB_KILL_ON_AP:-}" == "${iface}" ]]; then kill -KILL "${FIXTURE_PROCESS}"; fi
      if [[ "${STUB_AP_UP_UPLINK:-}" == "${iface}" ]]; then : >"${FIXTURE_NM}/uplink"; fi
      exit ;;
    *'connection down ceralive-ap') rm -f "${FIXTURE_NM}/ap-active"; exit ;;
    *"connection down uuid ${ap_uuid}")
      [[ "${STUB_AP_DOWN_RC:-0}" == 0 ]] || exit "${STUB_AP_DOWN_RC}"
      [[ -f "${FIXTURE_NM}/ap-active" ]] || exit 10
      rm -f "${FIXTURE_NM}/ap-active"; exit ;;
    'connection delete ceralive-ap'|"connection delete uuid ${ap_uuid}")
      if [[ "$*" == 'connection delete ceralive-ap' ]]; then
        rm -f "${FIXTURE_NM}/${SAME_NAME_STATION}"
      fi
      if [[ -n "${STUB_AP_DELETE_FAIL_ON:-}" ]] &&
        [[ "$(cat "${FIXTURE_NM}/ap-profile" 2>/dev/null)" == "${STUB_AP_DELETE_FAIL_ON}" ]]; then exit 1; fi
      rm -f "${FIXTURE_NM}"/ap-{profile,active,uuid}; exit ;;
    '-g connection.uuid connection show id ceralive-ap')
      if [[ "${STUB_AP_READ_ERROR:-}" == uuid ]]; then exit 1; fi
      [[ -f "${FIXTURE_NM}/ap-profile" ]] && cat "${FIXTURE_NM}/ap-uuid"; exit ;;
    'device disconnect '*)
      rm -f "${FIXTURE_NM}/station-${*: -1}"; exit ;;
    '-g UUID connection show'|'-t -f UUID connection show')
      if [[ -f "${FIXTURE_NM}/ap-profile" ]]; then cat "${FIXTURE_NM}/ap-uuid"; fi
      for file in "${FIXTURE_NM}"/????????-????-????-????-????????????; do
        if [[ -f "${file}" ]]; then printf '%s\n' "${file##*/}"; fi
      done
      exit 0 ;;
    '-t -f UUID connection show --active')
      if [[ -f "${FIXTURE_NM}/ap-active" ]]; then printf '%s\n' "${ap_uuid}"; fi
      for file in "${FIXTURE_NM}"/station-*; do
        if [[ -f "${file}" ]]; then cat "${file}"; fi
      done
      exit 0 ;;
    "--escape no -g 802-11-wireless.mode,connection.interface-name connection show uuid ${ap_uuid}")
      if [[ "${STUB_AP_REPURPOSED:-}" == 1 ]]; then printf 'infrastructure\n%s\n' "$(<"${FIXTURE_NM}/ap-profile")"; exit 0; fi
      case "${STUB_AP_READ_ERROR:-}" in
        uuid|mode|iface) exit 1 ;;
        partial-mode) printf 'ap\n'; exit 1 ;;
        wrong-iface) printf 'ap\nwlxUSB\n'; exit 0 ;;
      esac
      printf 'ap\n%s\n' "$(<"${FIXTURE_NM}/ap-profile")"; exit ;;
    '--mode multiline --terse --escape no --fields GENERAL.DEVICE,GENERAL.CON-UUID device show')
      [[ "${STUB_ACTIVE_UUID_ERROR:-}" != 1 ]] || exit 1
      # NetworkManager always lists loopback and every radio, connected or not.
      printf 'GENERAL.DEVICE:lo\nGENERAL.CON-UUID:\n\n'
      local -A listed=()
      if [[ -f "${FIXTURE_NM}/ap-active" ]]; then
        listed["$(<"${FIXTURE_NM}/ap-active")"]=1
        printf 'GENERAL.DEVICE:%s\nGENERAL.CON-UUID:%s\n\n' "$(<"${FIXTURE_NM}/ap-active")" "${ap_uuid}"
      fi
      for file in "${FIXTURE_NM}"/station-*; do
        if [[ -f "${file}" ]]; then
          listed["${file##*station-}"]=1
          printf 'GENERAL.DEVICE:%s\nGENERAL.CON-UUID:%s\n\n' "${file##*station-}" "$(<"${file}")"
        fi
      done
      for file in "${SYSFS_NET}"/*; do
        if [[ -e "${file}" && -z "${listed[${file##*/}]+x}" ]]; then
          printf 'GENERAL.DEVICE:%s\nGENERAL.CON-UUID:\n\n' "${file##*/}"
        fi
      done
      exit 0 ;;
    '--escape no -g GENERAL.IP4-CONNECTIVITY,GENERAL.IP6-CONNECTIVITY device show '*)
      [[ -e "${FIXTURE_NM}/station-${*: -1}" ]] || exit 1
      printf '%s\n%s\n' "${STUB_STATION_IP4-4 (full)}" "${STUB_STATION_IP6-1 (none)}"; exit ;;
    '--mode multiline --terse --escape no --fields GENERAL.CON-UUID device show')
      if [[ -f "${FIXTURE_NM}/ap-active" ]]; then printf 'GENERAL.CON-UUID:%s\n' "$(<"${FIXTURE_NM}/ap-uuid")"
      else printf 'GENERAL.CON-UUID:\n'; fi
      exit 0 ;;
    '--mode multiline --terse --escape no --fields GENERAL.DEVICE,GENERAL.TYPE,GENERAL.IP4-CONNECTIVITY,GENERAL.IP6-CONNECTIVITY device show')
      iface="$(<"${FIXTURE_NM}/ap-active")"
      printf 'GENERAL.DEVICE:%s\nGENERAL.TYPE:wifi\nGENERAL.IP4-CONNECTIVITY:3 (limited)\nGENERAL.IP6-CONNECTIVITY:1 (none)\n\n' "${iface}"
      if [[ -f "${FIXTURE_NM}/uplink" ]]; then
        printf 'GENERAL.DEVICE:eth0\nGENERAL.TYPE:ethernet\nGENERAL.IP4-CONNECTIVITY:4 (full)\nGENERAL.IP6-CONNECTIVITY:1 (none)\n'
      fi
      exit 0 ;;
    'connection delete ceralive-wifi') rm -f "${wpa3}"; exit ;;
    'connection add type wifi con-name '*)
      if [[ "${STUB_ADD_RC:-0}" != 0 ]]; then
        echo "Error: failed to modify wifi-sec.psk: ${!#}" >&2
        exit "$STUB_ADD_RC"
      fi
      shift 6
      while (( $# >= 2 )); do
        case "$1" in
          ifname) pin="$2" ;; ssid) ssid="$2" ;; save) save="$2" ;;
          autoconnect) auto="$2" ;; connection.uuid) uuid="$2" ;;
        esac
        shift 2
      done
      file="${FIXTURE_NM}/${uuid:-${SUBMISSION}}"
      (set -o noclobber; printf '%s\n' "${ssid}" "${pin}" "${save:-yes}" "${auto}" >"${file}")
      if [[ "${STUB_ADD_LOST_REPLY:-}" == 1 ]]; then exit 1; fi
      echo "Connection 'ceralive-wifi' (${uuid}) successfully added."
      exit ;;
    *'connection up uuid '*)
      while [[ "$1" != uuid ]]; do shift; done
      uuid="$2"; iface="$4"
      [[ -f "${FIXTURE_NM}/${uuid}" && ! -f "${FIXTURE_NM}/ap-active" &&
         ! -e "${FIXTURE_NM}/busy-${iface}" && -d "${SYSFS_NET}/${iface}" ]] || exit 3
      if [[ "${STUB_STOP_DURING_JOIN:-}" == 1 ]]; then
        bash "${CERALIVE_PROVISION_BIN}" service-stop >/dev/null 2>&1
      fi
      [[ "${STUB_USER_UP_RC:-0}" == 0 ]] || exit "${STUB_USER_UP_RC}"
      if [[ -n "${STUB_SELECTED_STATION:-}" ]]; then
        printf '%s\n' "${STUB_SELECTED_STATION}" >"${FIXTURE_NM}/station-${iface}"
      fi
      printf '%s\n' "${uuid}" >"${FIXTURE_NM}/station-${STUB_WRONG_IFACE:-${iface}}"; exit ;;
    '-g GENERAL.CON-UUID device show '*)
      file="${FIXTURE_NM}/station-$5"; [[ -f "${file}" ]] && cat "${file}"; exit ;;
    'connection delete uuid '*)
      uuid="$4"; rm -f "${FIXTURE_NM}/${uuid}"
      for file in "${FIXTURE_NM}"/station-*; do
        if [[ -f "${file}" && "$(<"${file}")" == "${uuid}" ]]; then rm -f "${file}"; fi
      done
      exit ;;
    'connection modify uuid '*)
      file="${FIXTURE_NM}/$4"
      [[ -f "${file}" ]] || return 0
      case "$5" in
        connection.autoconnect)
          if [[ "${STUB_SAVE:-}" == absent ]]; then
            rm -f "${file}" "${FIXTURE_NM}/station-wlP2p33s0"
            exit 1
          fi
          if [[ -z "${STUB_DISABLED_AUTO:-}" ]]; then
            sed -i '3s/.*/yes/;4s/.*/yes/' "${file}" || exit 1
          fi
          case "${STUB_SAVE:-}" in
            lost) exit 1 ;;
            timeout) exit 137 ;;
            different) sed -i '1s/.*/OtherNetwork/' "${file}"; exit 1 ;;
            switched) printf '%s\n' "${SAME_NAME_STATION}" >"${FIXTURE_NM}/station-wlP2p33s0"; exit 1 ;;
          esac ;;
        connection.interface-name) sed -i '2s/.*//' "${file}" ;;
      esac
      exit ;;
    '-g '*' connection show uuid '*)
      field="$2"; uuid="$6"; file="${FIXTURE_NM}/${uuid}"
      if [[ "${uuid}" == "${SAME_NAME_STATION}" && -f "${file}" ]]; then
        case "${field}" in
          connection.id) echo ceralive-ap ;;
          802-11-wireless.mode) echo infrastructure ;;
        esac
        exit 0
      fi
      if [[ -n "${ap_uuid}" && "${uuid}" == "${ap_uuid}" ]]; then
        case "${field}" in
          802-11-wireless.mode)
            case "${STUB_AP_READ_ERROR:-}" in
              mode) exit 1 ;;
              partial-mode) echo ap; exit 1 ;;
            esac
            if [[ "${STUB_AP_REPURPOSED:-}" == 1 ]]; then echo infrastructure; exit 0; fi
            echo ap ;;
          connection.interface-name)
            case "${STUB_AP_READ_ERROR:-}" in
              iface) exit 1 ;;
              wrong-iface) echo wlxUSB; exit 0 ;;
            esac
            cat "${FIXTURE_NM}/ap-profile" ;;
        esac
        exit 0
      fi
      [[ -f "${file}" ]] || return 0
      if [[ "${file}" == "${wpa3}" ]]; then
        case "${field}" in
          connection.id) echo ceralive-wifi ;;
          connection.interface-name) sed -n '2p' "${file}" ;;
          802-11-wireless.mac-address) sed -n '3p' "${file}" ;;
          802-11-wireless-security.key-mgmt)
            key="$(head -n1 "${file}")"; printf '%s\n' "${key}"; exit "${STUB_KEY_RC:-0}" ;;
          802-11-wireless.mode) echo infrastructure ;;
          802-11-wireless.ssid) echo SavedNet ;;
          *) echo "" ;;
        esac
      elif [[ "${field}" == connection.uuid,connection.autoconnect,802-11-wireless.ssid ]]; then
        printf '%s\n' "${STUB_PROFILE_DIAGNOSTIC:-}" >&2
        printf '%s\n' "${uuid}"
        if [[ "${STUB_DISABLED_AUTO:-}" == padded ]]; then printf '  no \t\n'
        else tail -n1 "${file}"; fi
        head -n1 "${file}"
      elif [[ "${field}" == 802-11-wireless.ssid ]]; then
        [[ "${STUB_SSID_ERROR:-}" != 1 ]] || exit 1
        head -n1 "${file}"
      elif [[ "${field}" == connection.autoconnect ]]; then
        tail -n1 "${file}"
      fi
      exit ;;
    *'dev wifi list '*)
      if [[ -n "${STUB_SCAN_UPLINK:-}" ]]; then
        : >"${FIXTURE_NM}/uplink"
        : >"${FIXTURE_NM}/busy-${*: -1}"
      fi
      if [[ -n "${STUB_SCAN_UNPLUG:-}" && "${*: -1}" == wlxUSB ]]; then
        : >"${FIXTURE_NM}/unplug-wlxUSB"
      fi ;;
    *'CONNECTIVITY general status')
      if [[ "${STUB_CONNECTIVITY_READ_FAIL:-}" == 1 ]]; then echo none; exit 1; fi
      if [[ -f "${FIXTURE_NM}/uplink" ]]; then echo full; exit 0; fi
      if [[ "${STUB_AP_SELF_CONNECTIVITY:-}" == 1 && -f "${FIXTURE_NM}/ap-active" ]]; then echo limited; exit 0; fi ;;
  esac
  return 0
}

check_review_recovery() {
  local rows="${OLD_ROW}"$'\n'"${USB_ROW}"$'\n'"${USB2_ROW}" case_name rc reply elapsed
  local -a args
  echo "== Review recovery: unwind, time reserve and late uplink =="
  for case_name in activation bind residue socket-uncertain pending-job exhausted bind-timeout late-uplink self-connectivity; do
    reset_state
    setup_recovery_ap
    rm -f "${FIXTURE_NM}"/attempted-*
    : >"${CALL_LOG}"
    recovery_post >/dev/null
    args=(STUB_RADIOS="${rows}" STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none)
    case "${case_name}" in
      activation) args+=(STUB_AP_UP_FAIL_ON=wlxUSB) ;;
      bind) args+=(STUB_BIND_FAIL_ON=wlxUSB STUB_RADIOS="${OLD_ROW}"$'\n'"${USB_ROW}") ;;
      residue) args+=(STUB_AP_UP_FAIL_ON=wlxUSB STUB_AP_DELETE_FAIL_ON=wlxUSB) ;;
      socket-uncertain) args+=(STUB_BIND_FAIL_ON=wlxUSB STUB_STOP_UNCERTAIN=1) ;;
      pending-job) args+=(STUB_BIND_FAIL_ON=wlxUSB STUB_SOCKET_JOB_LINGERS=1) ;;
      exhausted) args+=(STUB_AP_UP_SPEND_ON=wlxUSB) ;;
      bind-timeout) args+=(STUB_WORKER_CLOCK=1) ;;
      late-uplink) args+=(STUB_AP_UP_UPLINK=wlxUSB STUB_AP_SELF_CONNECTIVITY=1) ;;
      self-connectivity) args+=(STUB_AP_SELF_CONNECTIVITY=1) ;;
    esac
    rc=0
    run_queued_worker "${args[@]}" >/dev/null 2>&1 || rc=$?
    case "${case_name}" in
      activation) [[ "${rc}" == 1 && -f "${FIXTURE_NM}/attempted-wlxUSB" ]] && portal_on wlxUSB2 ;;
      bind) [[ "${rc}" == 1 && -f "${FIXTURE_JOBS}/bind-failed" ]] && portal_on wlP2p33s0 ;;
      residue) [[ "${rc}" == 1 && -f "${FIXTURE_NM}/ap-profile" && -f "${FIXTURE_JOBS}/ceralive.service" &&
                   ! -e "${FIXTURE_NM}/attempted-wlxUSB2" && ! -e "${FIXTURE_NM}/attempted-wlP2p33s0" &&
                   ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] ;;
      socket-uncertain) [[ "${rc}" == 1 && -f "${FIXTURE_JOBS}/stop-unconfirmed" &&
                           ! -e "${FIXTURE_NM}/attempted-wlxUSB2" && ! -e "${FIXTURE_NM}/attempted-wlP2p33s0" ]] &&
                         [[ -e "$(state_file setup-ap-uuid)" && ! -e "${FIXTURE_NM}/ap-active" &&
                            ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && -e "${FIXTURE_JOBS}/ceralive.service" ]] &&
                         run_worker_stop_post >/dev/null 2>&1 && control_plane_on ;;
      pending-job) [[ "${rc}" == 1 && -f "${FIXTURE_JOBS}/pending-job-observed" &&
                      ! -e "${FIXTURE_NM}/attempted-wlxUSB2" && ! -e "${FIXTURE_NM}/attempted-wlP2p33s0" ]] &&
                    [[ -e "$(state_file setup-ap-uuid)" && ! -e "${FIXTURE_NM}/ap-active" &&
                       ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && -e "${FIXTURE_JOBS}/ceralive.service" ]] &&
                    run_worker_stop_post >/dev/null 2>&1 && control_plane_on ;;
      exhausted) [[ "${rc}" == 1 && -f "${FIXTURE_NM}/attempted-wlxUSB" &&
                     ! -e "${FIXTURE_NM}/attempted-wlxUSB2" && ! -e "${FIXTURE_NM}/attempted-wlP2p33s0" ]] &&
                   control_plane_on ;;
      bind-timeout) read -r elapsed _ <"${CERALIVE_UPTIME_FILE}"
                    [[ "${rc}" == 1 && "$(<"${FIXTURE_JOBS}/timed-out-command")" == *" start ceralive-portal.socket" &&
                       "${elapsed%%.*}" -lt 220 &&
                       -f "${FIXTURE_NM}/attempted-wlxUSB" && ! -e "${FIXTURE_NM}/attempted-wlxUSB2" &&
                       ! -e "${FIXTURE_NM}/attempted-wlP2p33s0" ]] &&
                     control_plane_on ;;
      late-uplink) [[ -f "${FIXTURE_NM}/uplink" && ! -e "${FIXTURE_NM}/attempted-wlxUSB2" ]] &&
                   ! called 'job blocking stop ceralive.service' && control_plane_on ;;
      self-connectivity) [[ ! -e "${FIXTURE_NM}/uplink" ]] && portal_on wlxUSB ;;
    esac && pass "review recovery: ${case_name}" || fail "review recovery: ${case_name}"
  done

  reset_state
  STUB_AP_UP_UPLINK=wlP2p33s0 STUB_AP_SELF_CONNECTIVITY=1 setup_recovery_ap
  portal_on wlP2p33s0 && pass "forced cold start keeps its AP handoff policy" || fail "forced cold start keeps its AP handoff policy"
  rm "${FIXTURE_NM}/uplink"
  rm "$(state_file force-portal)"
  STUB_PROFILE_RC=1 STUB_CONNECTIVITY=none bash "${PROVISION}" start >/dev/null 2>&1
  reply="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
  portal_on wlP2p33s0 && [[ "${reply}" == *'<form method="POST"'* ]] &&
    pass "unknown admission leaves a serving current-boot portal intact" ||
    fail "unknown admission leaves a serving current-boot portal intact"
  reset_state
  STUB_PROFILE_RC=1 STUB_CONNECTIVITY=none bash "${PROVISION}" start >/dev/null 2>&1
  control_plane_on && pass "unknown admission cannot start a new portal" || fail "unknown admission cannot start a new portal"

  for case_name in add-reply ssid-query boot-id; do
    reset_state
    setup_recovery_ap
    case "${case_name}" in
      add-reply) STUB_ADD_LOST_REPLY=1 recovery_post >/dev/null ;;
      ssid-query) recovery_post >/dev/null; STUB_SSID_ERROR=1 run_queued_worker >/dev/null 2>&1 ;;
      boot-id) recovery_post >/dev/null; BOOT_ID_FILE="${SANDBOX}/absent" run_queued_worker >/dev/null 2>&1 ;;
    esac
    portal_on wlP2p33s0 && [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
      pass "review residue: ${case_name} removes only the failed submission" ||
      fail "review residue: ${case_name} removes only the failed submission"
  done
}

check_initial_handoff() {
  local reading rc reply outcome file mutations prior before
  local -a ap_state
  echo "== Initial handoff: resolve AP identity before touching setup =="
  for reading in uuid mode iface partial-mode wrong-iface; do
    reset_state
    setup_recovery_ap
    printf 'sae\nwlan0\n' >"${FIXTURE_NM}/${SAVED_WPA3}"
    printf 'ssid=PriorNet\nreason=auth_or_timeout\n' >"$(state_file last-error)"
    recovery_post >/dev/null
    before="${SANDBOX}/before-handoff-${reading}"
    mkdir "${before}"
    ap_state=("${STATE}" "${DNSDIR}" "$(dirname "${DROPIN}")")
    cp -Rp "${ap_state[@]}" "${FIXTURE_NM}"/ap-{active,profile,uuid} \
      "${FIXTURE_NM}/${SAVED_WPA3}" "${before}/"
    : >"${CALL_LOG}"
    rc=0
    STUB_AP_READ_ERROR="${reading}" run_queued_worker >/dev/null 2>&1 || rc=$?
    reply="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
    mutations="$(grep -E '^job |^daemon-reload$|^nmcli .*connection (up|down|add|modify|delete) ' "${CALL_LOG}")"
    if [[ "${rc}" == 1 && ! -e "${FIXTURE_NM}/${SUBMISSION}" && "${reply}" == *'Could not join <b>PriorNet</b>'* ]] &&
      portal_on wlP2p33s0 &&
      [[ "${mutations}" == "nmcli connection delete uuid ${SUBMISSION}" ]] &&
      ( for file in "${ap_state[@]}" "${FIXTURE_NM}"/ap-{active,profile,uuid} "${FIXTURE_NM}/${SAVED_WPA3}"; do
          diff -qr "${before}/${file##*/}" "${file}" || exit 1
        done ); then
      pass "initial AP identity ${reading}: serving setup is unchanged"
    else
      fail "initial AP identity ${reading}: serving setup is unchanged"
    fi
  done

  echo "== Initial handoff: retry clearance after failed AP-down =="
  for outcome in inactive rejected timeout residue; do
    reset_state
    setup_recovery_ap
    prior="$(<"${FIXTURE_NM}/ap-uuid")"
    # For "inactive" and "residue", the settings and socket outlive the AP.
    if [[ "${outcome}" == @(inactive|residue) ]]; then rm -f "${FIXTURE_NM}/ap-active"; fi
    recovery_post >/dev/null
    : >"${CALL_LOG}"
    rc=0
    local down_rc=0
    case "${outcome}" in rejected) down_rc=5 ;; timeout) down_rc=3 ;; esac
    STUB_AP_DOWN_RC="${down_rc}" \
      STUB_AP_DELETE_FAIL_ON="$([[ "${outcome}" == residue ]] && echo wlP2p33s0)" \
      STUB_RADIOS="${OLD_ROW}"$'\n'"${USB_ROW}" STUB_CONNECTIVITY=none \
      run_queued_worker >/dev/null 2>&1 || rc=$?
    if [[ "${rc}" != 1 || -e "${FIXTURE_NM}/${SUBMISSION}" ]] ||
      called "connection up uuid ${SUBMISSION} ifname"; then
      fail "initial AP-down ${outcome}: no station activation and safe retry only"
      continue
    fi
    case "${outcome}" in
      inactive|rejected) portal_on wlxUSB && [[ "$(<"${FIXTURE_NM}/ap-uuid")" != "${prior}" ]] ;;
      timeout) control_plane_on && [[ ! -e "${FIXTURE_NM}/attempted-wlxUSB" ]] ;;
      residue) [[ -f "${FIXTURE_NM}/ap-profile" && "$(<"${FIXTURE_NM}/ap-uuid")" == "${prior}" &&
                   -f "${FIXTURE_JOBS}/ceralive.service" && ! -e "${FIXTURE_NM}/attempted-wlxUSB" &&
                   ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${DROPIN}" &&
                   ! -e "${DNSDIR}/ceralive-portal.conf" ]] ;;
    esac && pass "initial AP-down ${outcome}: no station activation and safe retry only" ||
      fail "initial AP-down ${outcome}: no station activation and safe retry only"
  done
}

setup_recovery_ap() {
  : >"$(state_file force-portal)"
  bash "${PROVISION}" start >/dev/null 2>&1
}

recovery_post() {
  local body='ssid=HomeNet&psk=fixture-only-pass'
  printf 'POST / HTTP/1.1\r\nContent-Length: %s\r\n\r\n%s' "${#body}" "${body}" |
    bash "${PORTAL}" serve 2>/dev/null
}

run_queued_worker() {
  local -a command
  mapfile -d '' -t command <"${FIXTURE_JOBS}/queued-worker" || return 1
  rm -f "${FIXTURE_JOBS}/queued-worker"
  env "$@" bash "${command[@]}"
}

run_worker_stop_post() {
  local -a command
  [[ -f "${FIXTURE_JOBS}/worker-stop-post" ]] || return 1
  read -r -a command <"${FIXTURE_JOBS}/worker-stop-post" || return 1
  SERVICE_RESULT=signal bash "${command[@]}"
}

check_session_lifecycle() {
  local when status post
  echo "== Setup session revocation and interrupted transitions =="
  for when in queued running; do
    reset_state
    setup_recovery_ap
    recovery_post >/dev/null
    if [[ "${when}" == queued ]]; then
      bash "${PROVISION}" service-stop >/dev/null 2>&1
      STUB_CONNECTIVITY=none run_queued_worker >/dev/null 2>&1
    else
      run_queued_worker STUB_STOP_DURING_JOIN=1 STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none >/dev/null 2>&1
      if [[ -f "${FIXTURE_JOBS}/worker-stop-post" ]]; then run_worker_stop_post >/dev/null 2>&1; fi
    fi
    [[ -e "${FIXTURE_JOBS}/ceralive.service" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" &&
       ! -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
      pass "session: ${when} handoff cannot undo service-stop" ||
      fail "session: ${when} handoff cannot undo service-stop"
  done

  reset_state
  setup_recovery_ap
  status=0
  STUB_TIMEOUT_RC=124 bash "${PROVISION}" service-stop >/dev/null 2>&1 || status=$?
  [[ "${status}" != 0 && -e "$(state_file setup-ap-uuid)" ]] && portal_on wlP2p33s0 &&
    pass "session: a deactivation timeout reports failure and retains the pair" ||
    fail "session: a deactivation timeout reports failure and retains the pair"
  bash "${PROVISION}" service-stop >/dev/null 2>&1 &&
    [[ ! -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" &&
       -e "${FIXTURE_JOBS}/ceralive.service" ]] &&
    pass "session: responsive stop settles a previously timed-out stop" ||
    fail "session: responsive stop settles a previously timed-out stop"

  reset_state
  setup_recovery_ap
  status=0
  STUB_AP_DELETE_FAIL_ON=wlP2p33s0 bash "${PROVISION}" teardown >/dev/null 2>&1 || status=$?
  [[ "${status}" != 0 && -e "$(state_file setup-ap-uuid)" && -e "${FIXTURE_NM}/ap-profile" ]] && setup_closed &&
    STUB_CONNECTIVITY=full bash "${PROVISION}" start >/dev/null 2>&1 && control_plane_on &&
    pass "session: a failed teardown deletion still closes setup and leaves the profile for the next start" ||
    fail "session: a failed teardown deletion still closes setup and leaves the profile for the next start"

  reset_state
  : >"$(state_file force-portal)"
  status=0
  STUB_KILL_ON_AP=wlP2p33s0 bash -c 'export FIXTURE_PROCESS=$$; exec bash "$@"' _ \
    "${PROVISION}" start >/dev/null 2>&1 || status=$?
  post="$(awk -F= '$1=="ExecStopPost" {sub(/^[^ ]+ /,"",$0); print}' "${RUNTIME}/ceralive-provision.service")"
  [[ "${status}" == 137 && -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" &&
     "${post}" == recover-start ]] && SERVICE_RESULT=signal bash "${PROVISION}" "${post}" >/dev/null 2>&1 &&
    control_plane_on && pass "session: installed startup hook reaps an AP after a killed start" ||
    fail "session: installed startup hook reaps an AP after a killed start"

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  local -a worker
  mapfile -d '' -t worker <"${FIXTURE_JOBS}/queued-worker"
  status=0
  STUB_RADIOS="${OLD_ROW}"$'\n'"${USB_ROW}" STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none STUB_KILL_ON_AP=wlxUSB \
    bash -c 'export FIXTURE_PROCESS=$$; exec bash "$@"' _ "${worker[@]}" >/dev/null 2>&1 || status=$?
  [[ "${status}" == 137 && -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] &&
    run_worker_stop_post >/dev/null 2>&1 && control_plane_on &&
    pass "session: detached unit hook reaps the replacement AP after a killed worker" ||
    fail "session: detached unit hook reaps the replacement AP after a killed worker"
}

# One failing-first case per reviewed gap in how a setup session ends.
check_session_settlement() {
  local status reply lock
  echo "== Settlement: nothing owed is dropped before it is confirmed =="
  # A failed manager read during cleanup keeps CeraUI owed, also over an uplink.
  reset_state
  setup_recovery_ap
  rm "$(state_file force-portal)" "${FIXTURE_JOBS}/ceralive-portal.socket"
  : >"${FIXTURE_NM}/uplink"
  : >"${CALL_LOG}"
  status=0
  STUB_FAULT='fail|systemctl is-system-running|1|1' STUB_CONNECTIVITY=full \
    bash "${PROVISION}" start >/dev/null 2>&1 || status=$?
  [[ "${status}" != 0 ]] && no_start_requested &&
    STUB_CONNECTIVITY=full systemd_stop_hooks "${status}" && control_plane_on && [[ -f "${FIXTURE_NM}/uplink" ]] &&
    pass "settle: a failed manager read keeps CeraUI owed until the unit hooks restore it" ||
    fail "settle: a failed manager read keeps CeraUI owed until the unit hooks restore it"

  # A killed start, then one failed deletion in its post-stop hook.
  reset_state
  : >"$(state_file force-portal)"
  STUB_KILL_ON_AP=wlP2p33s0 bash -c 'export FIXTURE_PROCESS=$$; exec bash "$@"' _ \
    "${PROVISION}" start >/dev/null 2>&1
  seed_user_wifi
  status=0
  STUB_FAULT='fail|nmcli connection delete uuid *|1|1' bash "${PROVISION}" \
    "$(unit_setting ceralive-provision.service ExecStopPost | awk '{print $2}')" >/dev/null 2>&1 || status=$?
  [[ ! -e "${FIXTURE_NM}/ap-active" && -e "${FIXTURE_NM}/ap-profile" ]] && setup_closed &&
    pass "settle: a failed deletion after a killed start still hides the hotspot" ||
    fail "settle: a failed deletion after a killed start still hides the hotspot"
  # The hook either fails (OnFailure starts the service) or queues it itself.
  [[ "${status}" != 0 || -e "${FIXTURE_JOBS}/$(unit_setting ceralive-provision.service OnFailure)" ]] &&
    run_settle_service && control_plane_on && user_wifi_intact &&
    pass "settle: the settle service removes what the hook could not" ||
    fail "settle: the settle service removes what the hook could not"

  # A verified join whose CeraUI restoration meets an unreadable manager.
  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  run_queued_worker STUB_FAULT='fail|systemctl is-system-running|1|3' >/dev/null 2>&1
  if [[ ! -e "${FIXTURE_JOBS}/ceralive.service" ]] &&
    STUB_FAULT='fail|systemctl is-system-running|1|3' run_worker_hooks && control_plane_on &&
    [[ "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${SUBMISSION}" &&
       "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nyes\nyes' && ! -e "$(state_file force-portal)" ]]; then
    pass "settle: CeraUI after a verified join waits out an unreadable manager"
  else
    fail "settle: CeraUI after a verified join waits out an unreadable manager"
  fi

  # A stop issued after a start began, while that start clears an older stop.
  reset_state
  setup_recovery_ap
  bash "${PROVISION}" service-stop >/dev/null 2>&1
  STUB_FAULT='run-service-stop|nmcli -t -f UUID connection show*|1|1' bash "${PROVISION}" start >/dev/null 2>&1
  [[ "$(head -n1 "${INTENT_RECORD}")" != open && -s "${INTENT_RECORD}" ]] && setup_closed &&
    pass "settle: a start never consumes a stop issued after it began" ||
    fail "settle: a start never consumes a stop issued after it began"

  # Deactivation outlasts the stop and its hook, then completes late.
  reset_state
  setup_recovery_ap
  STUB_TIMEOUT_RC=124 bash "${PROVISION}" service-stop >/dev/null 2>&1
  STUB_TIMEOUT_RC=124 bash "${PROVISION}" \
    "$(unit_setting ceralive-provision.service ExecStopPost | awk '{print $2}')" >/dev/null 2>&1
  reply="$(recovery_post)"
  [[ "${reply}" != *Connecting* && ! -e "${FIXTURE_JOBS}/queued-worker" && ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
    pass "settle: a revoked portal refuses credentials" || fail "settle: a revoked portal refuses credentials"
  rm -f "${FIXTURE_NM}/ap-active"
  run_settle_service && setup_closed &&
    pass "settle: a late AP deactivation still ends with the page gone and CeraUI back" ||
    fail "settle: a late AP deactivation still ends with the page gone and CeraUI back"

  # A worker that never took the session lock within its two-second budget.
  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  exec {lock}>"$(state_file portal-active).lock"
  flock "${lock}"
  run_queued_worker CERALIVE_CONNECT_RUNTIME_MAX=40 {lock}>&- >/dev/null 2>&1
  run_worker_stop_post {lock}>&- >/dev/null 2>&1
  exec {lock}>&-
  [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] && portal_on wlP2p33s0 &&
    pass "settle: a worker that never took the lock leaves no unsaved submission" ||
    fail "settle: a worker that never took the lock leaves no unsaved submission"

  check_session_requests
}

# Gate and code review of the settled design: requests are not dropped, newer
# intent is not overwritten, and nothing acts on a connection or a manager
# state it has not just verified.
check_session_requests() {
  local request signal="${SANDBOX}/flock-signal" sig lock pid status verb ap_uuid
  echo "== Settlement: requests wait, newer intent stands, every action is verified =="
  # Holding the lock past the old one-second limit is the behavior under test.
  for request in start join; do
    reset_state
    if [[ "${request}" == start ]]; then
      : >"$(state_file force-portal)"
    else
      setup_recovery_ap
      recovery_post >/dev/null
    fi
    rm -f "${signal}"
    mkfifo "${signal}"
    exec {sig}<>"${signal}"
    exec {lock}>"$(state_file portal-active).lock"
    flock "${lock}"
    # The child must not inherit the holder's descriptor, which keeps the lock.
    if [[ "${request}" == start ]]; then
      STUB_FLOCK_SIGNAL="${signal}" bash "${PROVISION}" start {lock}>&- >/dev/null 2>&1 &
    else
      run_queued_worker STUB_FLOCK_SIGNAL="${signal}" {lock}>&- >/dev/null 2>&1 &
    fi
    pid=$!
    if read -r -t 10 -u "${sig}" _; then /usr/bin/sleep 2; fi
    exec {lock}>&-
    wait "${pid}"
    status=$?
    exec {sig}>&-
    if [[ "${request}" == start ]]; then
      [[ "${status}" == 0 ]] && portal_on wlP2p33s0
    else
      [[ "${status}" == 0 ]] && control_plane_on && [[ "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nyes\nyes' ]]
    fi && pass "request: a ${request} waits out a busy session instead of being dropped" ||
      fail "request: a ${request} waits out a busy session instead of being dropped (exit=${status})"
  done

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  : >"${CALL_LOG}"
  run_queued_worker STUB_FAULT='run-shutdown|nmcli connection modify uuid * connection.autoconnect yes|1|1' >/dev/null 2>&1
  [[ "$(head -n1 "${INTENT_RECORD}" 2>/dev/null)" == shutdown &&
     -e "$(state_file teardown-requested)" && ! -e "${FIXTURE_NM}/ap-active" ]] && ! called 'start ceralive.service' &&
    pass "intent: a join finishing after a shutdown keeps the shutdown and its teardown stays owed" ||
    fail "intent: a join finishing after a shutdown keeps the shutdown and its teardown stays owed"

  reset_state
  : >"$(state_file force-portal)"
  STUB_KILL_ON_AP=wlP2p33s0 bash -c 'export FIXTURE_PROCESS=$$; exec bash "$@"' _ \
    "${PROVISION}" start >/dev/null 2>&1
  : >"${CALL_LOG}"
  STUB_FAULT='stopjob|systemctl*start ceralive.service|1|1' bash "${PROVISION}" recover-start >/dev/null 2>&1
  ! called 'job replaced queued stop' && [[ -e "${FIXTURE_JOBS}/ceraui-stopjob" ]] &&
    pass "intent: a CeraUI stop queued after the manager read is never replaced" ||
    fail "intent: a CeraUI stop queued after the manager read is never replaced"
  # That stop completes.
  rm -f "${FIXTURE_JOBS}/ceraui-stopjob" "${FIXTURE_JOBS}/ceralive.service"
  run_settle_service && control_plane_on &&
    pass "intent: CeraUI is restored once that stop is done" || fail "intent: CeraUI is restored once that stop is done"

  reset_state
  setup_recovery_ap
  status=0
  STUB_FAULT='jobfail|systemctl*start ceralive.service|1|2' bash "${PROVISION}" service-stop >/dev/null 2>&1 || status=$?
  [[ "${status}" == 0 && ! -e "${FIXTURE_JOBS}/ceralive.service" ]] &&
    STUB_FAULT='jobfail|systemctl*start ceralive.service|1|2' systemd_stop_hooks "${status}" && setup_closed &&
    pass "verify: an accepted CeraUI start that fails stays owed until CeraUI is active, without the stop waiting" ||
    fail "verify: an accepted CeraUI start that fails stays owed until CeraUI is active, without the stop waiting"

  for verb in service-stop teardown start; do
    reset_state
    setup_recovery_ap
    seed_user_wifi
    ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
    rm "$(state_file force-portal)"
    : >"${CALL_LOG}"
    status=0
    STUB_AP_REPURPOSED=1 STUB_CONNECTIVITY=full CERALIVE_PROVISION_GRACE=0 \
      bash "${PROVISION}" "${verb}" >/dev/null 2>&1 || status=$?
    case "${verb}" in
      service-stop) STUB_AP_REPURPOSED=1 systemd_stop_hooks "${status}" ;;
      teardown) STUB_AP_REPURPOSED=1 run_settle_service && [[ ! -e "$(state_file setup-ap-uuid)" ]] ;;
      start) [[ "${status}" == 0 && ! -e "$(state_file setup-ap-uuid)" ]] ;;
    esac && [[ -e "${FIXTURE_NM}/ap-active" && -e "${FIXTURE_NM}/ap-profile" &&
               -e "${FIXTURE_JOBS}/ceralive.service" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] &&
      user_wifi_intact && ! grep -qE "connection (down|delete) uuid ${ap_uuid}" "${CALL_LOG}" &&
      pass "verify: ${verb} leaves a repurposed profile and its connection alone and settles" ||
      fail "verify: ${verb} leaves a repurposed profile and its connection alone and settles"
  done

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  run_queued_worker STUB_AP_DOWN_RC=3 STUB_AP_DELETE_FAIL_ON=wlP2p33s0 >/dev/null 2>&1
  portal_on wlP2p33s0 && pass "verify: an AP that will not go down keeps its page after a drained handoff" ||
    fail "verify: an AP that will not go down keeps its page after a drained handoff"
  run_worker_hooks && control_plane_on &&
    pass "verify: that session settles once the AP goes down" || fail "verify: that session settles once the AP goes down"

  check_session_intent
}

# Separate FIFOs choose the order without replacing either real lock.
open_gates() {
  mkfifo "${FIXTURE_JOBS}/ready" && exec {ready}<>"${FIXTURE_JOBS}/ready" || return 1
}

pause_request() {
  local gate
  mkfifo "${FIXTURE_JOBS}/$1.go" && exec {gate}<>"${FIXTURE_JOBS}/$1.go" || return 1
  gates[$1]="${gate}"
  STUB_PAUSE_LOCK="${3:-portal-active.lock}" STUB_HOLD_LOCK="${4:-no}" \
    STUB_READY_FD="${ready}" STUB_RESUME_FD="${gate}" \
    bash "${PROVISION}" "$2" >/dev/null &
  pids[$1]=$!
  read -r -t 10 -u "${ready}" _
}

resume_request() {
  printf 'go\n' >&"${gates[$1]}"
  wait "${pids[$1]}"
}

intent_pair() (
  local first="$1" second="$2" point="$3" ready winner='' hold=no verb winning_record=''
  local barrier=portal-active.lock
  local -A pids=() gates=()
  reset_state
  setup_recovery_ap && open_gates || return 1
  [[ "${point}" != held ]] || hold=yes
  if [[ "${point}" == final ]]; then
    case "${first}" in
      start|settle) barrier=is-active:ceralive-portal.socket ;;
      shutdown) barrier=stop:ceralive-portal.socket ;;
      stop|teardown) barrier=is-active:ceralive.service ;;
    esac
  fi
  pause_request a "${first}" "${barrier}" "${hold}" || return 1
  if [[ "${point}" == intervening ]]; then bash "${PROVISION}" stop >/dev/null || return 1; fi
  pause_request b "${second}" || return 1
  winning_record="$(head -n4 "${INTENT_RECORD}")" || return 1
  if [[ "${point}" == reverse ]]; then
    resume_request b && resume_request a || return 1
  else
    local a_rc=0
    resume_request a || a_rc=$?
    resume_request b || return 1
    if [[ "${first}" == @(start|settle) && "${second}" == @(stop|shutdown|teardown) && "${point}" == final ]]; then
      [[ "${a_rc}" == 1 ]] || return 1
    else [[ "${a_rc}" == 0 ]] || return 1; fi
  fi
  run_settle_service || return 1
  for verb in "${first}" "${second}"; do
    if [[ "${verb}" == @(stop|shutdown|teardown) ]]; then winner="${verb}"; fi
  done
  if [[ -z "${winner}" ]]; then portal_on wlP2p33s0; return; fi
  [[ -f "${INTENT_RECORD}" && "${winning_record%%$'\n'*}" == "${winner}" &&
     "$(head -n4 "${INTENT_RECORD}")" == "${winning_record}" && "$(tail -n1 "${INTENT_RECORD}")" == closed:* &&
     ! -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" &&
     ! -e "${DROPIN}" && ! -e "${DNSDIR}/ceralive-portal.conf" ]] || return 1
  if [[ "${winner}" == teardown ]]; then
    control_plane_on && [[ ! -e "${STATE}/force-portal" && ! -e "${STATE}/teardown-requested" ]]
  else
    [[ -e "${STATE}/force-portal" ]] || return 1
    # A late stop cannot bring back an already deleted AP profile.
    if [[ "${barrier}" == is-active:ceralive.service && "${first}" == teardown ]]; then
      [[ ! -e "${FIXTURE_NM}/ap-profile" ]] || return 1
    else [[ -e "${FIXTURE_NM}/ap-profile" ]] || return 1; fi
    if [[ "${first}" == teardown ]]; then [[ -e "${STATE}/teardown-requested" ]] || return 1
    else [[ ! -e "${STATE}/teardown-requested" ]] || return 1; fi
    # Shutdown never requests a restore, nor stops an already restored UI.
    if [[ "${winner}" == stop || "${barrier}" == is-active:ceralive.service ]]; then setup_closed
    else [[ ! -e "${FIXTURE_JOBS}/ceralive.service" ]]; fi
  fi
)

intent_timeout() (
  local ready verb="$1" status=0 start_status=0
  local -A pids=() gates=()
  reset_state
  setup_recovery_ap && open_gates || return 1
  if [[ "$2" == activation ]]; then
    bash "${PROVISION}" stop >/dev/null && pause_request restart start stop:ceralive.service &&
      pause_request writer "${verb}" || return 1
  else
    pause_request writer "${verb}" && pause_request restart start portal-active.lock yes || return 1
  fi
  resume_request writer || status=$?
  [[ "${status}" == 1 ]] && ! bash "${PROVISION}" settle >/dev/null || return 1
  resume_request restart || start_status=$?
  [[ "${start_status}" == 0 || ( "$2" == activation && "${start_status}" == 1 ) ]] &&
    run_settle_service &&
    [[ -f "${INTENT_RECORD}" && "$(head -n1 "${INTENT_RECORD}")" == "${verb}" &&
       -e "${STATE}/force-portal" && ! -e "${FIXTURE_NM}/ap-active" &&
       ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${DROPIN}" &&
       ! -e "${DNSDIR}/ceralive-portal.conf" ]] || return 1
  if [[ "${verb}" == stop ]]; then setup_closed
  else [[ ! -e "${FIXTURE_JOBS}/ceralive.service" ]]; fi
)

check_pending_reader() (
  local reader="$1" writer="$2" ready rc=0 result=0
  local -A gates=() pids=()
  reset_state
  setup_recovery_ap && open_gates &&
    pause_request reader "${reader}" is-active:ceralive-portal.socket || return 1
  bash "${PROVISION}" "${writer}" >/dev/null || rc=$?
  resume_request reader || result=$?
  printf '  overlap %s/%s writer=%s reader=%s retry=%s\n' "${reader}" "${writer}" "${rc}" "${result}" \
    "$(if [[ -e "${FIXTURE_JOBS}/ceralive-provision-settle.service" ]]; then echo yes; else echo no; fi)"
  [[ "${rc}" == 1 && "${result}" == 1 && -e "${FIXTURE_JOBS}/ceralive-provision-settle.service" ]] &&
    run_settle_service && ! portal_on wlP2p33s0 && [[ ! -e "${FIXTURE_NM}/ap-active" &&
      ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${DROPIN}" && ! -e "${DNSDIR}/ceralive-portal.conf" ]] ||
    return 1
  case "${writer}" in
    shutdown) [[ ! -e "${FIXTURE_JOBS}/ceralive.service" && -e "${STATE}/force-portal" ]] ;;
    stop) setup_closed && [[ -e "${STATE}/force-portal" ]] ;;
    teardown) control_plane_on && [[ ! -e "${STATE}/force-portal" && ! -e "${STATE}/teardown-requested" ]] ;;
  esac
)

lost_counter_overlap() (
  local ready verb="$1" previous rc=0
  local -A gates=() pids=()
  reset_state
  setup_recovery_ap && bash "${PROVISION}" "${verb}" >/dev/null && open_gates || return 1
  previous="$(head -n4 "${INTENT_RECORD}")"
  pause_request stale start && bash "${PROVISION}" start >/dev/null && portal_on wlP2p33s0 || return 1
  rm "${INTENT_RECORD}"
  pause_request writer "${verb}" || return 1
  resume_request stale || rc=$?
  resume_request writer && run_settle_service &&
    [[ "${rc}" == 0 && "$(head -n1 "${INTENT_RECORD}")" == "${verb}" &&
       "$(head -n4 "${INTENT_RECORD}")" != "${previous}" &&
       "$(tail -n1 "${INTENT_RECORD}")" == closed:* &&
       ! -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" &&
       ! -e "${DROPIN}" && ! -e "${DNSDIR}/ceralive-portal.conf" ]] || return 1
  if [[ "${verb}" == stop ]]; then setup_closed
  else [[ ! -e "${FIXTURE_JOBS}/ceralive.service" ]]; fi
)

check_intent_storage() {
  local verb kind target before rc command attempt old_generation
  local record="${STATE}/intent/record"
  for verb in stop shutdown; do
    lost_counter_overlap "${verb}" &&
      pass "stale restart cannot consume reissued ${verb}" || fail "stale restart cannot consume reissued ${verb}"
    reset_state
    setup_recovery_ap && bash "${PROVISION}" "${verb}" >/dev/null || return 1
    target="${record}"
    before="$(<"${target}")"
    rc=0
    STUB_FAIL_INTENT_RENAME="${target}" bash "${PROVISION}" teardown >/dev/null 2>&1 || rc=$?
    [[ "${rc}" == 1 && -e "${FIXTURE_JOBS}/refused" && "$(<"${target}")" == "${before}" &&
       ! -e "${STATE}/teardown-requested" ]] &&
      run_settle_service && bash "${PROVISION}" start >/dev/null && portal_on wlP2p33s0 &&
      pass "failed teardown publication after ${verb} leaves prior state usable" ||
      fail "failed teardown publication after ${verb} leaves prior state usable"
  done
  reset_state
  : >"${STATE}/force-portal"
  if STUB_FAIL_INTENT_RENAME="${record}" bash "${PROVISION}" start >/dev/null 2>&1; then
    fail "failed initialization cannot admit setup"
  elif [[ -e "${FIXTURE_JOBS}/refused" ]] && run_settle_service && setup_closed &&
    bash "${PROVISION}" start >/dev/null && portal_on wlP2p33s0; then
    pass "failed initialization cannot admit setup"
  else fail "failed initialization cannot admit setup"; fi

  # The split format can leave a newer counter, request or completion.
  reset_state
  printf '6\n' >"${STATE}/intent-generation"
  printf 'shutdown\n9\n' >"${STATE}/portal-active.revoked"
  printf 'shutdown\n11\n' >"${STATE}/portal-active.revoked.closed"
  run_settle_service && setup_closed && [[ "$(head -n2 "${record}")" == $'stop\n12' ]] &&
    pass "split records recover above the highest observed generation" ||
    fail "split records recover above the highest observed generation"

  reset_state
  printf '999999999999999999\n' >"${STATE}/intent-generation"
  run_settle_service && setup_closed && [[ "$(head -n2 "${record}")" == $'stop\n1000000000000000000' ]] &&
    pass "counter recovery carries past the former limit" || fail "counter recovery carries past the former limit"

  reset_state
  setup_recovery_ap && bash "${PROVISION}" shutdown >/dev/null &&
    printf '9f4a8e29-2958-4c31-8659-cf73a551d26e\n' >"${BOOT_ID_FILE}" &&
    bash "${PROVISION}" start >/dev/null && portal_on wlP2p33s0 &&
    [[ "$(head -n2 "${record}")" == $'open\n1' ]] &&
    pass "completed shutdown is boot-local, generation persists" ||
    fail "completed shutdown is boot-local, generation persists"
  printf '%s\n' "${BOOT_ID}" >"${BOOT_ID_FILE}"
  for kind in publish complete clear upgrade; do
    reset_state
    setup_recovery_ap || return 1
    attempt=1 command=stop
    case "${kind}" in
      complete) attempt=2 ;;
      clear) bash "${PROVISION}" stop >/dev/null || return 1; command=start ;;
      upgrade) attempt=2 command=service-stop ;;
    esac
    before="$(<"${record}")"
    rc=0
    STUB_SYSTEM_STATE=stopping STUB_FAIL_AT="${attempt}" STUB_FAIL_INTENT_RENAME="${record}" \
      bash "${PROVISION}" "${command}" >/dev/null 2>&1 || rc=$?
    if [[ "${attempt}" == 1 ]]; then
      [[ "$(<"${record}")" == "${before}" ]] || fail "preserved prior state at ${kind}"
    else
      [[ "$(tail -n1 "${record}")" == pending:* ]] || fail "still pending at ${kind}"
    fi
    [[ "${rc}" != 0 && -e "${FIXTURE_JOBS}/refused" ]] && run_settle_service &&
      bash "${PROVISION}" start >/dev/null && portal_on wlP2p33s0 &&
      pass "recovery after failed ${kind} rename" || fail "recovery after failed ${kind} rename"
  done
  for kind in missing empty truncated garbage lower stale-completion; do
    reset_state
    setup_recovery_ap && bash "${PROVISION}" stop >/dev/null && bash "${PROVISION}" start >/dev/null || return 1
    old_generation="$(sed -n '2p' "${record}")"
    case "${kind}" in
      missing) rm "${record}" ;;
      empty) : >"${record}" ;;
      truncated) head -n2 "${record}" >"${SANDBOX}/partial"; cp "${SANDBOX}/partial" "${record}" ;;
      garbage) printf 'bad\n' >"${record}" ;;
      lower) sed -i '2s/.*/0/' "${record}" ;;
      stale-completion) sed -i '$s/.*/closed:0:stale/' "${record}" ;;
    esac
    run_settle_service && setup_closed &&
      [[ "$(head -n1 "${record}")" == stop && "$(sed -n '2p' "${record}")" -gt "${old_generation}" &&
         "$(tail -n1 "${record}")" == closed:* && -e "${STATE}/force-portal" ]] &&
      pass "damaged ${kind} state closes setup with a fresh generation" ||
      fail "damaged ${kind} state closes setup with a fresh generation"
  done
}

check_reader_retries() {
  local reader writer
  for reader in settle start; do
    for writer in stop shutdown teardown; do
      check_pending_reader "${reader}" "${writer}" &&
        pass "${reader} retries outstanding ${writer}" || fail "${reader} retries outstanding ${writer}"
    done
  done
}

check_intent_pairs() {
  local first second point verb
  local -a actions=(stop shutdown teardown start settle)
  for first in "${actions[@]}"; do
    for second in "${actions[@]}"; do
      for point in waiting reverse held final; do
        intent_pair "${first}" "${second}" "${point}" &&
          pass "intent pair ${first}/${second} ${point}" || fail "intent pair ${first}/${second} ${point}"
      done
    done
  done
  for verb in stop shutdown; do
    intent_pair "${verb}" teardown intervening &&
      pass "teardown after intervening stop/${verb}" || fail "teardown after intervening stop/${verb}"
    for point in before-clear activation; do
      intent_timeout "${verb}" "${point}" &&
        pass "restart respects timed-out ${verb} ${point}" || fail "restart respects timed-out ${verb} ${point}"
    done
  done

  reset_state
  setup_recovery_ap && STUB_SYSTEM_STATE=stopping bash "${PROVISION}" service-stop >/dev/null &&
    [[ "$(head -n2 "${INTENT_RECORD}")" == $'shutdown\n1' && "$(tail -n1 "${INTENT_RECORD}")" == closed:1:* ]] &&
    bash "${PROVISION}" teardown >/dev/null && control_plane_on &&
    [[ "$(head -n2 "${INTENT_RECORD}")" == $'teardown\n2' ]] &&
    bash "${PROVISION}" start >/dev/null && bash "${PROVISION}" stop >/dev/null &&
    [[ "$(head -n2 "${INTENT_RECORD}")" == $'stop\n3' && "$(tail -n1 "${INTENT_RECORD}")" == closed:3:* ]] &&
    pass "shutdown upgrade shares a generation; later teardown and stop advance it across clear" ||
    fail "shutdown upgrade shares a generation; later teardown and stop advance it across clear"
}

restart_ordering() (
  local order="$1" verb="$2" ready old current expected="$2"
  if [[ "${3:-}" == shutdown && "${4:-}" != original ]]; then expected=shutdown; fi
  local -A pids=() gates=()
  reset_state
  setup_recovery_ap && bash "${PROVISION}" stop >/dev/null || return 1
  old="$(head -n4 "${INTENT_RECORD}")"
  open_gates || return 1

  if [[ "${order}" == published ]]; then
    # A start that observed unfinished closure must not reopen even briefly.
    : >"${CALL_LOG}"
    pause_request later "${verb}" && bash "${PROVISION}" start >/dev/null &&
      ! called 'start ceralive-portal.socket' && ! portal_on wlP2p33s0 && resume_request later || return 1
  elif [[ "${order}" == clear-first ]]; then
    pause_request restart start && pause_request later "${verb}" portal-active.revoked.lock || return 1
    if [[ -n "${3:-}" ]]; then pause_request peer "$3" portal-active.revoked.lock || return 1; fi
    resume_request restart && portal_on wlP2p33s0 || return 1
    # Issuance, not the time either process first tried flock, orders peers.
    if [[ "${3:-}" == shutdown && "${4:-}" != original ]]; then
      resume_request later && resume_request peer || return 1
    else
      if [[ -n "${3:-}" ]]; then resume_request peer || return 1; fi
      resume_request later || return 1
    fi
  else
    pause_request restart start && bash "${PROVISION}" "${verb}" >/dev/null &&
      resume_request restart || return 1
  fi
  run_settle_service || return 1
  [[ -f "${INTENT_RECORD}" ]] || return 1
  current="$(head -n4 "${INTENT_RECORD}")"
  [[ "${current}" != "${old}" && "${current%%$'\n'*}" == "${expected}" &&
     -e "${STATE}/force-portal" && ! -e "${FIXTURE_NM}/ap-active" &&
     ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${DROPIN}" &&
     ! -e "${DNSDIR}/ceralive-portal.conf" ]] || return 1
  [[ "${expected}" == shutdown || -e "${FIXTURE_JOBS}/ceralive.service" ]]
)

check_restart_orderings() {
  local verb order
  for verb in stop shutdown; do
    for order in clear-first stop-first published; do
      restart_ordering "${order}" "${verb}" &&
        pass "restart vs ${verb} (${order})" || fail "restart vs ${verb} (${order})"
    done
  done
  restart_ordering clear-first stop stop &&
    pass "two stops across restart" || fail "two stops across restart"
  restart_ordering clear-first stop shutdown &&
    pass "stop respects concurrent shutdown" || fail "stop respects concurrent shutdown"
  # The earlier-invoked stop issues last, so it owns the higher generation.
  restart_ordering clear-first stop shutdown original &&
    pass "stop issued after shutdown restores CeraUI" || fail "stop issued after shutdown restores CeraUI"
  restart_ordering clear-first shutdown stop &&
    pass "shutdown replaces weaker concurrent stop" || fail "shutdown replaces weaker concurrent stop"
}

check_disabled_autoconnect() {
  local reply format rc
  for reply in lost timeout; do
    for format in plain padded; do
      reset_state
      setup_recovery_ap && recovery_post >/dev/null ||
        { fail "seed disabled autoconnect (${reply}, ${format})"; continue; }
      rc=0
      run_queued_worker STUB_SAVE="${reply}" STUB_DISABLED_AUTO="${format}" STUB_CONNECTIVITY=none \
        >/dev/null 2>&1 || rc=$?
      [[ "${rc}" == 1 && -f "${STATE}/force-portal" && ! -e "${FIXTURE_NM}/${SUBMISSION}" &&
         "$(<"${STATE}/last-error")" == $'ssid=HomeNet\nreason=auth_or_timeout' ]] &&
        called "connection modify uuid ${SUBMISSION} connection.autoconnect yes" &&
        called "connection.uuid,connection.autoconnect,802-11-wireless.ssid connection show uuid ${SUBMISSION}" &&
        portal_on wlP2p33s0 &&
        pass "disabled live autoconnect keeps forced retry (${reply}, ${format})" ||
        fail "disabled live autoconnect keeps forced retry (${reply}, ${format})"
    done
  done
}

check_late_teardown_stop() {
  local verb action fault rc revoked="${INTENT_RECORD}"
  for action in settle teardown start; do
    for verb in stop shutdown; do
      reset_state
      setup_recovery_ap || { fail "seed forced setup for ${action}/${verb}"; continue; }
      fault=''
      case "${action}" in
        settle)
          STUB_FAULT='fail|systemctl is-system-running|1|1' bash "${PROVISION}" teardown >/dev/null 2>&1 &&
            { fail "seed outstanding teardown for ${verb}"; continue; } ;;
        start)
          # Fail the first restore so the startup fallback closes the session.
          : >"$(state_file teardown-requested)"
          fault='fail|systemctl is-system-running|1|1' ;;
      esac
      rc=0
      STUB_STOP_AT_RESTORE="${verb}" STUB_FAULT="${fault}" bash "${PROVISION}" "${action}" >/dev/null 2>&1 || rc=$?
      [[ ( "${action}" == teardown && "${rc}" == 0 ) || ( "${action}" != teardown && "${rc}" == 1 ) ]] &&
        [[ "$(head -n1 "${FIXTURE_JOBS}/late-stop")" == "${verb}" &&
           -e "${STATE}/force-portal" && -e "${STATE}/teardown-requested" ]] &&
        run_settle_service && setup_closed &&
        [[ "$(head -n4 "${FIXTURE_JOBS}/late-stop")" == "$(head -n4 "${revoked}")" &&
           "$(tail -n1 "${revoked}")" == closed:* ]] &&
        [[ -e "${STATE}/force-portal" && -e "${STATE}/teardown-requested" ]] &&
        pass "${action}: late ${verb} preserves both teardown flags" ||
        fail "${action}: late ${verb} preserves both teardown flags"
    done
  done
}

# A recorded shutdown and a newer stop keep their behavior, not just their
# token, and an empty or unrecognised reply proves nothing.
check_session_intent() {
  local read revoked="${INTENT_RECORD}" signal="${SANDBOX}/flock-signal" sig lock pid status up ap_uuid
  echo "== Settlement: recorded intent keeps its behavior; empty replies prove nothing =="
  check_disabled_autoconnect
  check_late_teardown_stop
  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  : >"${CALL_LOG}"
  run_queued_worker STUB_AP_DOWN_RC=3 STUB_AP_DELETE_FAIL_ON=wlP2p33s0 \
    STUB_FAULT='run-shutdown|nmcli --wait 3 connection down uuid *|1|1' >/dev/null 2>&1
  STUB_AP_DOWN_RC=3 STUB_AP_DELETE_FAIL_ON=wlP2p33s0 run_worker_hooks
  [[ "$(head -n1 "${revoked}")" == shutdown && -e "${FIXTURE_NM}/ap-active" &&
     ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] &&
    ! called 'start ceralive-portal.socket' && ! called 'start ceralive.service' &&
    pass "intent: a shutdown recorded during the handoff never reopens the page or starts CeraUI" ||
    fail "intent: a shutdown recorded during the handoff never reopens the page or starts CeraUI"

  reset_state
  setup_recovery_ap
  STUB_FAULT='fail|systemctl is-system-running|1|1' bash "${PROVISION}" teardown >/dev/null 2>&1
  rm -f "${FIXTURE_JOBS}/fault-count"
  : >"${CALL_LOG}"
  STUB_FAULT='run-shutdown|systemctl is-system-running|1|1' bash "${PROVISION}" settle >/dev/null 2>&1
  [[ "$(head -n1 "${revoked}")" == shutdown && -e "$(state_file teardown-requested)" &&
     -e "$(state_file force-portal)" ]] && ! called 'start ceralive.service' &&
    pass "intent: a shutdown recorded during the manager read keeps CeraUI stopped and the teardown owed" ||
    fail "intent: a shutdown recorded during the manager read keeps CeraUI stopped and the teardown owed"

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  run_queued_worker STUB_FAULT='run-service-stop|nmcli connection modify uuid * connection.autoconnect yes|1|1' >/dev/null 2>&1
  [[ "$(head -n1 "${revoked}")" == unit-stop && -e "${FIXTURE_NM}/ap-profile" && -e "$(state_file force-portal)" &&
     -e "$(state_file teardown-requested)" && "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nyes\nyes' ]] &&
    setup_closed &&
    pass "intent: a stop during the final save keeps the setup profile and force-portal, teardown owed" ||
    fail "intent: a stop during the final save keeps the setup profile and force-portal, teardown owed"

  reset_state
  setup_recovery_ap
  : >"${CALL_LOG}"
  STUB_FAULT='empty|nmcli -g 802-11-wireless.mode connection show uuid *|1|99' bash "${PROVISION}" stop >/dev/null 2>&1
  portal_on wlP2p33s0 && ! called 'start ceralive.service' &&
    pass "empty: an empty AP-mode reply leaves the serving pair alone" ||
    fail "empty: an empty AP-mode reply leaves the serving pair alone"
  run_settle_service && setup_closed &&
    pass "empty: the settle service closes it once the read answers" ||
    fail "empty: the settle service closes it once the read answers"

  reset_state
  setup_recovery_ap
  STUB_FAULT='empty|nmcli -g 802-11-wireless.mode connection show uuid *|1|1' bash "${PROVISION}" teardown >/dev/null 2>&1
  [[ -e "$(state_file setup-ap-uuid)" ]] && run_settle_service && control_plane_on &&
    pass "empty: an empty reply during teardown keeps the receipt until the profile is gone" ||
    fail "empty: an empty reply during teardown keeps the receipt until the profile is gone"

  for read in 'device list|nmcli --mode multiline --terse --escape no --fields GENERAL.DEVICE,GENERAL.CON-UUID device show' \
      'profile mode|nmcli --escape no -g 802-11-wireless.mode,connection.interface-name connection show uuid *'; do
    reset_state
    setup_recovery_ap
    rm "$(state_file force-portal)"
    STUB_FAULT="empty|${read#*|}|1|99" CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1
    portal_on wlP2p33s0 && pass "empty: a repeat start keeps a serving setup on an empty ${read%%|*} reply" ||
      fail "empty: a repeat start keeps a serving setup on an empty ${read%%|*} reply"
  done

  # A start that waited 110 s for the session still has to be up before the
  # unit's 180 s start deadline; the fake clock moves only when told to.
  reset_state
  rm -f "${signal}"
  mkfifo "${signal}"
  exec {sig}<>"${signal}"
  exec {lock}>"$(state_file portal-active).lock"
  flock "${lock}"
  STUB_FLOCK_SIGNAL="${signal}" STUB_SLEEP_CLOCK=1 STUB_CONNECTIVITY=none \
    bash "${PROVISION}" start {lock}>&- >/dev/null 2>&1 &
  pid=$!
  if read -r -t 10 -u "${sig}" _; then printf '210.00 210.00\n' >"${CERALIVE_UPTIME_FILE}"; fi
  exec {lock}>&-
  wait "${pid}"
  status=$?
  exec {sig}>&-
  up=999
  if [[ -f "${FIXTURE_NM}/up-at" ]]; then read -r up _ <"${FIXTURE_NM}/up-at"; fi
  [[ "${status}" == 0 ]] && portal_on wlP2p33s0 && (( ${up%%.*} <= 280 )) &&
    pass "request: a start that waited for the session still brings setup up before its deadline" ||
    fail "request: a start that waited for the session still brings setup up before its deadline (AP up at ${up})"

  # A teardown owed from before a reboot is finished; the offline boot still gets setup.
  reset_state
  setup_recovery_ap
  ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
  rm "$(state_file force-portal)"
  : >"$(state_file teardown-requested)"
  rm -f "$(state_file portal-active)" "$(state_file portal-active.pending)" \
    "${FIXTURE_NM}/ap-active" "${FIXTURE_JOBS}/ceralive-portal.socket" "${DROPIN}"
  : >"${FIXTURE_JOBS}/ceralive.service"
  STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1
  [[ ! -e "$(state_file teardown-requested)" && "$(<"${FIXTURE_NM}/ap-uuid")" != "${ap_uuid}" ]] &&
    portal_on wlP2p33s0 &&
    pass "request: a teardown owed from before a reboot is finished and the offline boot still gets setup" ||
    fail "request: a teardown owed from before a reboot is finished and the offline boot still gets setup"

  check_session_resume
}

# Startup still ends with a listening page, and newer intent still rules, when
# the lock wait, a cleanup refusal, a partial reply or a stop gets in the way.
check_session_resume() {
  local revoked="${INTENT_RECORD}" signal="${SANDBOX}/flock-signal" sig lock pid status
  local limit ready ap_uuid case_name
  local -a args
  # A previous boot's AP profile and receipt with its teardown still owed.
  seed_owed_teardown() {
    reset_state
    setup_recovery_ap
    ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
    rm "$(state_file force-portal)"
    : >"$(state_file teardown-requested)"
    rm -f "$(state_file portal-active)" "$(state_file portal-active.pending)" \
      "${FIXTURE_NM}/ap-active" "${FIXTURE_JOBS}/ceralive-portal.socket" "${DROPIN}"
    : >"${FIXTURE_JOBS}/ceralive.service"
    : >"${CALL_LOG}"
  }
  echo "== Startup and stop intent under contention and partial replies =="
  # A start that waited 110 s for the session, then met a 64 s AP and an 8 s
  # listener, has its page listening before the unit's start limit.
  reset_state
  rm -f "${signal}"
  mkfifo "${signal}"
  exec {sig}<>"${signal}"
  exec {lock}>"$(state_file portal-active).lock"
  flock "${lock}"
  STUB_FLOCK_SIGNAL="${signal}" STUB_SLEEP_CLOCK=1 STUB_AP_UP_COST=64 STUB_SOCKET_COST=8 STUB_CONNECTIVITY=none \
    bash "${PROVISION}" start {lock}>&- >/dev/null 2>&1 &
  pid=$!
  if read -r -t 10 -u "${sig}" _; then printf '210.00 210.00\n' >"${CERALIVE_UPTIME_FILE}"; fi
  exec {lock}>&-
  wait "${pid}"
  status=$?
  exec {sig}>&-
  limit="$(unit_setting ceralive-provision.service TimeoutStartSec)"
  ready=999
  if [[ -f "${FIXTURE_JOBS}/ready-at" ]]; then read -r ready _ <"${FIXTURE_JOBS}/ready-at"; fi
  [[ "${status}" == 0 && "${limit}" =~ ^[0-9]+$ ]] && portal_on wlP2p33s0 && (( ${ready%%.*} <= 100 + limit )) &&
    pass "resume: after a long wait for the session the page listens before the unit's start limit" ||
    fail "resume: after a long wait for the session the page listens before the unit's start limit (ready at ${ready}, limit ${limit}s)"

  # A teardown owed from before a reboot whose first delete is refused: like the
  # released portal the start goes on, and its own next cleanup clears the way.
  seed_owed_teardown
  status=0
  STUB_FAULT='fail|nmcli connection delete uuid *|1|1' STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 \
    bash "${PROVISION}" start >/dev/null 2>&1 || status=$?
  [[ "${status}" == 0 && ! -e "$(state_file teardown-requested)" && "$(<"${FIXTURE_NM}/ap-uuid")" != "${ap_uuid}" ]] &&
    portal_on wlP2p33s0 && ! called 'start ceralive-provision.service' &&
    pass "resume: a refused delete of owed teardown still ends with setup on an offline boot" ||
    fail "resume: a refused delete of owed teardown still ends with setup on an offline boot"

  # After that, a stop stays a stop, even once the manager has run any
  # provisioning start that was still queued.
  seed_owed_teardown
  status=0
  STUB_FAULT='fail|nmcli connection delete uuid *|1|1' STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 \
    bash "${PROVISION}" start >/dev/null 2>&1 || status=$?
  if [[ "${status}" != 0 ]]; then systemd_stop_hooks "${status}"; fi
  bash "${PROVISION}" stop >/dev/null 2>&1
  if grep -qxF 'job async start ceralive-provision.service' "${CALL_LOG}"; then
    STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1
  fi
  [[ "$(head -n1 "${revoked}" 2>/dev/null)" == stop ]] && setup_closed &&
    pass "resume: a stop after recovering from a refused delete stays stopped" ||
    fail "resume: a stop after recovering from a refused delete stays stopped"

  # One refused profile list at startup does not skip setup for the whole boot.
  reset_state
  STUB_FAULT='fail|nmcli -t -f UUID,TYPE connection show|1|1' STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 \
    bash "${PROVISION}" start >/dev/null 2>&1
  portal_on wlP2p33s0 &&
    pass "resume: one refused profile list still ends with setup on an offline boot" ||
    fail "resume: one refused profile list still ends with setup on an offline boot"

  # The same refusal at the end of a real grace window keeps the earlier
  # successful answer, as the released portal's single read does.
  reset_state
  STUB_FAULT='fail|nmcli -t -f UUID,TYPE connection show|2|2' STUB_SLEEP_CLOCK=1 STUB_CONNECTIVITY=none \
    CERALIVE_PROVISION_GRACE=10 bash "${PROVISION}" start >/dev/null 2>&1
  portal_on wlP2p33s0 &&
    pass "resume: one refused profile list at the grace deadline still ends with setup" ||
    fail "resume: one refused profile list at the grace deadline still ends with setup"

  # An interrupted teardown of a serving session whose next cleanup is refused
  # still ends with that session closed and CeraUI back, as the released portal.
  for case_name in mode-reads delete-down; do
    reset_state
    setup_recovery_ap
    rm "$(state_file force-portal)"
    : >"$(state_file teardown-requested)"
    args=(STUB_CONNECTIVITY=full CERALIVE_PROVISION_GRACE=0)
    case "${case_name}" in
      mode-reads) args+=('STUB_FAULT=fail|nmcli -g 802-11-wireless.mode connection show uuid *|1|2') ;;
      delete-down) args+=('STUB_FAULT=fail|nmcli connection delete uuid *|1|1' STUB_AP_DOWN_RC=3) ;;
    esac
    env "${args[@]}" bash "${PROVISION}" start >/dev/null 2>&1
    control_plane_on && [[ ! -e "$(state_file teardown-requested)" ]] &&
      pass "resume: an interrupted teardown with refused ${case_name} still closes the old session" ||
      fail "resume: an interrupted teardown with refused ${case_name} still closes the old session"
  done

  # A device list that answers but omits the serving radio proves nothing.
  reset_state
  setup_recovery_ap
  rm "$(state_file force-portal)"
  ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
  : >"${CALL_LOG}"
  STUB_FAULT='partial|nmcli --mode multiline --terse --escape no --fields GENERAL.DEVICE,GENERAL.CON-UUID device show|1|1' \
    CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1
  [[ "$(<"${FIXTURE_NM}/ap-uuid")" == "${ap_uuid}" ]] && portal_on wlP2p33s0 &&
    ! called "connection delete uuid ${ap_uuid}" &&
    pass "resume: a repeat start keeps a working portal when the device list omits its radio" ||
    fail "resume: a repeat start keeps a working portal when the device list omits its radio"

  # A stop recorded after settlement chose teardown, before the delete.
  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  run_queued_worker STUB_FAULT='run-service-stop|nmcli -t -f UUID connection show|1|1' >/dev/null 2>&1
  run_worker_hooks
  [[ "$(head -n1 "${revoked}")" == unit-stop && -e "${FIXTURE_NM}/ap-profile" && -e "$(state_file force-portal)" &&
     -e "$(state_file teardown-requested)" && "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nyes\nyes' ]] &&
    setup_closed &&
    pass "resume: a stop before the teardown's delete keeps the setup profile and force-portal" ||
    fail "resume: a stop before the teardown's delete keeps the setup profile and force-portal"
}

# One failed or killed call at each cleanup step must still end settled, with
# the user's own profile and station untouched.
check_cleanup_convergence() {
  local verb step pattern nth action status
  local -a steps
  echo "== Convergence: one failed or killed call at each cleanup step =="
  for verb in teardown service-stop; do
    case "${verb}" in
      teardown) steps=(
        'nmcli -t -f UUID connection show#1' 'nmcli -g 802-11-wireless.mode connection show uuid *#1'
        'nmcli connection delete uuid *#1' 'nmcli -t -f UUID connection show#2'
        'nmcli -t -f UUID connection show --active#1' 'systemctl stop ceralive-portal.socket#1'
        'systemctl stop ceralive-portal@[*].service#1' 'systemctl show --all *#1'
        'systemctl is-system-running#1' 'systemctl*start ceralive.service#1'
        'systemctl is-active --quiet ceralive.service#1') ;;
      service-stop) steps=(
        'systemctl is-system-running#1' 'nmcli -t -f UUID connection show --active#1'
        'nmcli -g 802-11-wireless.mode connection show uuid *#1'
        'nmcli --wait 3 connection down uuid *#1' 'nmcli -t -f UUID connection show --active#2'
        'systemctl * stop ceralive-portal.socket#1' 'systemctl * stop ceralive-portal@[*].service#1'
        'systemctl is-system-running#2' 'systemctl*start ceralive.service#1') ;;
    esac
    for step in "${steps[@]}"; do
      pattern="${step%#*}" nth="${step##*#}"
      for action in fail kill; do
        reset_state
        setup_recovery_ap
        seed_user_wifi
        : >"${CALL_LOG}"
        status=0
        STUB_FAULT="${action}|${pattern}|${nth}|${nth}" bash -c 'export FIXTURE_PROCESS=$$; exec bash "$@"' _ \
          "${PROVISION}" "${verb}" >/dev/null 2>&1 || status=$?
        if [[ "${verb}" == teardown ]]; then
          called 'job async start ceralive-provision-settle.service' &&
            { [[ "${status}" == 0 ]] || run_settle_service; } && control_plane_on
        else
          systemd_stop_hooks "${status}" && setup_closed
        fi && user_wifi_intact && (( $(cat "${FIXTURE_JOBS}/fault-count" 2>/dev/null || echo 0) >= nth )) &&
          pass "converges after ${action} at ${verb}: ${pattern} #${nth}" ||
          fail "converges after ${action} at ${verb}: ${pattern} #${nth}"
      done
    done
  done
}

check_uncertain_queries() {
  local fault
  echo "== Unavailable external observations do not authorize a transition =="
  for fault in settings sysfs socket; do
    reset_state
    setup_recovery_ap
    rm "$(state_file force-portal)"
    case "${fault}" in
      settings) STUB_AP_READ_ERROR=partial-mode bash "${PROVISION}" start >/dev/null 2>&1 ;;
      sysfs) rm "${SYSFS_NET}/wlP2p33s0/ifindex"; bash "${PROVISION}" start >/dev/null 2>&1 ;;
      socket) STUB_SOCKET_ACTIVE_RC=1 STUB_SOCKET_SHOW_FAIL=1 bash "${PROVISION}" start >/dev/null 2>&1 ;;
    esac
    portal_on wlP2p33s0 && pass "query: unavailable ${fault} leaves the serving pair intact" ||
      fail "query: unavailable ${fault} leaves the serving pair intact"
  done

  reset_state
  setup_recovery_ap
  rm "$(state_file force-portal)" "${FIXTURE_NM}/ap-active"
  STUB_CONNECTIVITY=full CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1 &&
    control_plane_on && pass "query: confirmed absent AP still closes the stale listener" ||
    fail "query: confirmed absent AP still closes the stale listener"

  reset_state
  STUB_CONNECTIVITY_READ_FAIL=1 CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1 &&
    control_plane_on && pass "query: unknown cold connectivity does not authorize an AP" ||
    fail "query: unknown cold connectivity does not authorize an AP"

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  if run_queued_worker STUB_ACTIVE_UUID_ERROR=1 >/dev/null 2>&1; then
    fail "query: unreadable active AP prevents handoff without closing the portal"
  elif portal_on wlP2p33s0 && [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]]; then
    pass "query: unreadable active AP prevents handoff without closing the portal"
  else
    fail "query: unreadable active AP prevents handoff without closing the portal"
  fi
}

portal_on() {
  [[ -f "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${FIXTURE_JOBS}/ceralive.service" &&
     -f "${FIXTURE_NM}/ap-active" && "$(<"${FIXTURE_NM}/ap-active")" == "$1" &&
     -f "${DNSDIR}/ceralive-portal.conf" ]] &&
    grep -qxF "iface=$1" "$(state_file portal-active)" &&
    grep -qxF "BindToDevice=$1" "${DROPIN}"
}

# Settled end state (b): the AP is down, the page is gone and CeraUI was started.
setup_closed() {
  [[ -f "${FIXTURE_JOBS}/ceralive.service" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" &&
     ! -e "${FIXTURE_NM}/ap-active" && ! -e "${DROPIN}" && ! -e "${DNSDIR}/ceralive-portal.conf" ]]
}

control_plane_on() {
  setup_closed && [[ ! -e "${FIXTURE_NM}/ap-profile" && ! -e "$(state_file portal-active)" ]]
}

check_gate_regressions() {
  local boot verb old_uuid reply
  echo "== Merge gate: keep live stations and serving setup =="
  for boot in stale current absent; do
    reset_state
    setup_recovery_ap
    rm -f "${FIXTURE_NM}/ap-active" "${FIXTURE_NM}/ap-profile" "${FIXTURE_NM}/ap-uuid"
    printf 'HomeNet\n*\nyes\nyes\n' >"${FIXTURE_NM}/${SUBMISSION}"
    printf '%s\n' "${SUBMISSION}" >"${FIXTURE_NM}/station-wlP2p33s0"
    verb=teardown
    case "${boot}" in
      stale)
        sed -i 's/^boot_id=.*/boot_id=5f739870-2ef4-4066-8f53-de397ad8fca5/' "$(state_file portal-active)"
        : >"$(state_file teardown-requested)"
        verb=start ;;
      absent) rm "$(state_file portal-active)" ;;
    esac
    bash "${PROVISION}" "${verb}" >/dev/null 2>&1 &&
      control_plane_on && [[ "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${SUBMISSION}" &&
                            "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nyes\nyes' ]] &&
      pass "gate: ${boot} marker teardown preserves station and closes listener" ||
      fail "gate: ${boot} marker teardown preserves station and closes listener"
  done

  reset_state
  setup_recovery_ap
  old_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
  rm "$(state_file force-portal)"
  STUB_AP_SELF_CONNECTIVITY=1 CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1 &&
    portal_on wlP2p33s0 && [[ "$(<"${FIXTURE_NM}/ap-uuid")" == "${old_uuid}" ]] &&
    pass "gate: repeat start with AP-only limited connectivity keeps listener and AP" ||
    fail "gate: repeat start with AP-only limited connectivity keeps listener and AP"

  reset_state
  setup_recovery_ap
  old_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
  rm "$(state_file force-portal)"
  STUB_ACTIVE_UUID_ERROR=1 STUB_AP_SELF_CONNECTIVITY=1 CERALIVE_PROVISION_GRACE=0 \
    bash "${PROVISION}" start >/dev/null 2>&1
  reply=''
  if portal_on wlP2p33s0; then
    reply="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
  fi
  if [[ "${reply}" == *'<form method="POST"'* && "$(<"${FIXTURE_NM}/ap-uuid")" == "${old_uuid}" ]]; then
    pass "gate: repeat start with a failed NM active UUID read keeps the setup page"
  else
    fail "gate: repeat start with a failed NM active UUID read keeps the setup page (AP=$([[ -e "${FIXTURE_NM}/ap-active" ]] && echo up || echo down), listener=$([[ -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] && echo up || echo down))"
  fi

  reset_state
  setup_recovery_ap
  rm "$(state_file force-portal)"
  : >"${FIXTURE_NM}/uplink"
  STUB_AP_SELF_CONNECTIVITY=1 CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1 &&
    control_plane_on && [[ -f "${FIXTURE_NM}/uplink" ]] &&
    pass "gate: a genuine other uplink wins over the serving AP" ||
    fail "gate: a genuine other uplink wins over the serving AP"

  reset_state
  mkdir -p "${DNSDIR}"
  : >"${DNSDIR}/ceralive-portal.conf"
  printf 'HomeNet\n*\nyes\nyes\n' >"${FIXTURE_NM}/${SAME_NAME_STATION}"
  STUB_PROFILE_ROWS="${SAME_NAME_STATION}:802-11-wireless" STUB_CONNECTIVITY=none \
    CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1 &&
    control_plane_on && [[ "$(<"${FIXTURE_NM}/${SAME_NAME_STATION}")" == $'HomeNet\n*\nyes\nyes' ]] &&
    pass "gate: unclean shutdown keeps the saved ceralive-ap station and CeraUI" ||
    fail "gate: unclean shutdown keeps the saved ceralive-ap station and CeraUI"
}

check_connection_ownership() {
  local verb ap_uuid saved="${SANDBOX}/saved-station" queued="${SANDBOX}/prior-worker"
  printf 'HomeNet\n*\nyes\nyes\n' >"${saved}"
  echo "== Ownership: unit stops, slow handoff and later setup =="
  for verb in stop service-stop shutdown; do
    reset_state
    setup_recovery_ap
    ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
    rm -f "${FIXTURE_NM}/ap-active"
    cp "${saved}" "${FIXTURE_NM}/${SAME_NAME_STATION}"
    printf '%s\n' "${SAME_NAME_STATION}" >"${FIXTURE_NM}/station-wlP2p33s0"
    : >"${CALL_LOG}"
    bash "${PROVISION}" "${verb}" >/dev/null 2>&1 &&
      [[ ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && "$(<"${FIXTURE_NM}/ap-uuid")" == "${ap_uuid}" &&
         "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${SAME_NAME_STATION}" ]] &&
      cmp -s "${saved}" "${FIXTURE_NM}/${SAME_NAME_STATION}" &&
      ! called 'connection down' && ! called 'device disconnect' &&
      pass "${verb}: closes listener without stopping a replacement station" ||
      fail "${verb}: closes listener without stopping a replacement station"
  done

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  cp "${saved}" "${FIXTURE_NM}/${SAME_NAME_STATION}"
  : >"${CALL_LOG}"
  if STUB_STATION_DURING_DRAIN="${SAME_NAME_STATION}" run_queued_worker >/dev/null 2>&1; then
    fail "handoff drain sees replacement station and never starts the submission"
  elif control_plane_on && [[ "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${SAME_NAME_STATION}" ]] &&
    cmp -s "${saved}" "${FIXTURE_NM}/${SAME_NAME_STATION}" &&
    [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] && ! called 'connection down'; then
    pass "handoff drain sees replacement station and never starts the submission"
  else
    fail "handoff drain sees replacement station and never starts the submission"
  fi

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  mv "${FIXTURE_JOBS}/queued-worker" "${queued}"
  bash "${PROVISION}" teardown >/dev/null 2>&1
  STUB_RADIOS="${USB_ROW}" setup_recovery_ap
  ap_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
  mv "${queued}" "${FIXTURE_JOBS}/queued-worker"
  if run_queued_worker >/dev/null 2>&1; then
    fail "the previous session's queued POST cannot stop a new radio's AP"
  elif portal_on wlxUSB && [[ "$(<"${FIXTURE_NM}/ap-uuid")" == "${ap_uuid}" &&
                            ! -e "${FIXTURE_NM}/${SUBMISSION}" ]]; then
    pass "the previous session's queued POST cannot stop a new radio's AP"
  else
    fail "the previous session's queued POST cannot stop a new radio's AP"
  fi
}

check_station_connectivity() {
  local rc=0
  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  : >"${FIXTURE_NM}/uplink"
  STUB_STATION_IP4='1 (none)' STUB_STATION_ADDR4=no run_queued_worker >/dev/null 2>&1 || rc=$?
  if [[ "${rc}" == 1 && -e "${FIXTURE_NM}/uplink" && ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
    control_plane_on; then
    pass "another uplink cannot verify a selected-radio station without an address"
  else
    fail "another uplink cannot verify a selected-radio station without an address"
  fi

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  STUB_STATION_IP4='1 (none)' STUB_STATION_ADDR4=no STUB_STATION_ADDR6=yes STUB_STATION_IP6='3 (limited)' \
    run_queued_worker >/dev/null 2>&1 &&
    control_plane_on && [[ "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${SUBMISSION}" &&
                         "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nyes\nyes' ]] &&
    pass "usable IPv6 on the submitted radio is sufficient without IPv4" ||
    fail "usable IPv6 on the submitted radio is sufficient without IPv4"
}

check_provision_recovery() {
  local rows="${OLD_ROW}"$'\n'"${SIBLING_ROW}"$'\n'"${USB_ROW}" out next=1ab4f54a-d531-444a-b832-628e6d09f7da case_name rc
  local -a args
  echo "== Recovery: cold choice, failed-join reselection and next actual POST =="
  reset_state
  STUB_RADIOS="${rows}" setup_recovery_ap
  portal_on wlP2p33s0 && pass "cold setup keeps the first radio" || fail "cold setup keeps the first radio"
  recovery_post >/dev/null
  STUB_RADIOS="${rows}" STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none run_queued_worker >/dev/null 2>&1
  portal_on wlxUSB && ! [[ -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
    pass "failed join reopens setup on alternate PHY" || fail "failed join reopens setup on alternate PHY"
  printf '%s\n' "${next}" >"${CERALIVE_UUID_FILE}"
  recovery_post >/dev/null
  run_queued_worker >/dev/null 2>&1 &&
    control_plane_on && [[ "$(<"${FIXTURE_NM}/station-wlxUSB")" == "${next}" &&
    "$(<"${FIXTURE_NM}/${next}")" == $'HomeNet\n*\nyes\nyes' && ! -e "$(state_file last-error)" ]] &&
    pass "retry joins and saves the unpinned network on the selected radio" ||
    fail "retry joins and saves the unpinned network on the selected radio"
  printf '%s\n' "${SUBMISSION}" >"${CERALIVE_UUID_FILE}"

  for case_name in unavailable busy unplug uplink wrong-radio; do
    reset_state
    setup_recovery_ap
    recovery_post >/dev/null
    args=(STUB_RADIOS="${rows}" STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none)
    case "${case_name}" in
      unavailable) args+=(STUB_NO_RADIO=1) ;;
      busy) : >"${FIXTURE_NM}/busy-wlxUSB" ;;
      unplug) args+=(STUB_SCAN_UNPLUG=1) ;;
      uplink) args+=(STUB_SCAN_UPLINK=1) ;;
      wrong-radio) args+=(STUB_WRONG_IFACE=wlxUSB STUB_SELECTED_STATION="${SAME_NAME_STATION}"
                          STUB_USER_UP_RC=0 STUB_CONNECTIVITY=full) ;;
    esac
    rc=0
    run_queued_worker "${args[@]}" >/dev/null 2>&1 || rc=$?
    if [[ "${case_name}" == busy || "${case_name}" == unplug ]]; then
      [[ "${rc}" == 1 ]] && portal_on wlP2p33s0 &&
        pass "retry uses eligible old radio when alternate is ${case_name}" ||
        fail "retry uses eligible old radio when alternate is ${case_name}"
    else
      [[ "${rc}" == 1 && -f "$(state_file last-error)" && ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
        control_plane_on && pass "${case_name} recovers CeraUI without an AP or a false join" ||
        fail "${case_name} recovers CeraUI without an AP or a false join"
    fi
  done

  echo "== Recovery: confirmed stale WPA3 vs matching and unknown evidence =="
  printf '%s:802-11-wireless:ceralive-wifi\n' "${SAVED_WPA3}" >"${SANDBOX}/wpa3-roster"
  for case_name in stale matching unpinned mac-only other-profile roster-error profile-error partial-list bad-list uplink deadline forced; do
    reset_state
    printf 'sae\nwlan0\n' >"${FIXTURE_NM}/${SAVED_WPA3}"
    args=(STUB_UUIDS_FILE="${SANDBOX}/wpa3-roster" STUB_PROFILE_ROWS="${SAVED_WPA3}:802-11-wireless"
          STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0)
    case "${case_name}" in
      matching) mkdir "${SYSFS_NET}/wlan0" ;;
      unpinned) printf 'sae\n\n' >"${FIXTURE_NM}/${SAVED_WPA3}" ;;
      mac-only) printf 'sae\n\n02:00:00:00:00:04\n' >"${FIXTURE_NM}/${SAVED_WPA3}" ;;
      other-profile) args+=(STUB_PROFILE_ROWS="${SAVED_WPA3}:802-11-wireless"$'\n'"${SUBMISSION}:802-11-wireless") ;;
      roster-error) args+=(STUB_ROSTER_RC=1) ;;
      profile-error) args+=(STUB_KEY_RC=1) ;;
      partial-list|forced) args+=(STUB_PROFILE_RC=1) ;;
      bad-list) args+=(STUB_PROFILE_ROWS=broken) ;;
      uplink) args+=(STUB_DEFAULT_ROUTE=1) ;;
      deadline) args+=(CERALIVE_PROVISION_GRACE=1 CERALIVE_PROVISION_POLL=1 STUB_UPLINK_AT_DEADLINE=1) ;;
    esac
    [[ "${case_name}" != forced ]] || : >"$(state_file force-portal)"
    cp "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected"
    env "${args[@]}" bash "${PROVISION}" start >/dev/null 2>&1
    if [[ "${case_name}" == stale || "${case_name}" == forced ]]; then
      portal_on wlP2p33s0 && pass "${case_name} WPA3 evidence permits setup" ||
        fail "${case_name} WPA3 evidence permits setup"
    else
      control_plane_on && pass "${case_name} evidence keeps the portal down" ||
        fail "${case_name} evidence keeps the portal down"
    fi
    cmp -s "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected" &&
      pass "${case_name} boot keeps WPA3 unchanged" || fail "${case_name} boot keeps WPA3 unchanged"
  done

  echo "== Recovery: GET then actual POST with a prior same-ID WPA3 profile =="
  reset_state
  printf 'sae\nwlan0\n' >"${FIXTURE_NM}/${SAVED_WPA3}"
  cp "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected"
  STUB_PROFILE_ROWS="${SAVED_WPA3}:802-11-wireless" STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 \
    bash "${PROVISION}" start >/dev/null 2>&1
  out="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
  portal_on wlP2p33s0 && [[ "${out}" == *'<form method="POST"'* ]] &&
    cmp -s "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected" &&
    pass "GET leaves the same-ID profile intact" || fail "GET leaves the same-ID profile intact"
  STUB_QUEUE_RC=1 recovery_post >/dev/null
  portal_on wlP2p33s0 && [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
    cmp -s "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected" &&
    pass "queue failure leaves setup and the prior profile intact" ||
    fail "queue failure leaves setup and the prior profile intact"
  out="$(recovery_post)"
  [[ "${out}" == *'Connecting to HomeNet'* && "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nno\nno' ]] &&
    cmp -s "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected" &&
    pass "actual POST keeps the prior same-ID profile" || fail "actual POST keeps the prior same-ID profile"
  STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none run_queued_worker >/dev/null 2>&1
  out="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
  portal_on wlP2p33s0 && [[ "${out}" == *'Could not join'* && ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
    cmp -s "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected" &&
    pass "failed POST removes only its own profile and shows the retry banner" ||
    fail "failed POST removes only its own profile and shows the retry banner"
  printf '%s\n' "${next}" >"${CERALIVE_UUID_FILE}"
  recovery_post >/dev/null
  run_queued_worker >/dev/null 2>&1 &&
    control_plane_on && [[ "$(<"${FIXTURE_NM}/${next}")" == $'HomeNet\n*\nyes\nyes' ]] &&
    cmp -s "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected" &&
    pass "retry saves independently of the same-ID WPA3 profile" || fail "retry saves independently of the same-ID WPA3 profile"
  printf '%s\n' "${SUBMISSION}" >"${CERALIVE_UUID_FILE}"
  ! grep -rqF 'fixture-only-pass' "${STATE}" "${DNSDIR}" "$(dirname "${DROPIN}")" 2>/dev/null &&
    ! grep -E '^nmcli .*--show-secrets|^systemd-run .*fixture-only-pass' "${CALL_LOG}" >/dev/null &&
    pass "handoff does not request or persist secrets outside NM" || fail "handoff does not request or persist secrets outside NM"
}
