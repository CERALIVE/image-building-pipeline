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
# (FIXTURE_PROCESS) before the call takes effect, or ("stopjob", "jobfail") have the
# fake manager see a CeraUI stop queued meanwhile or a CeraUI job that is
# accepted and then fails; those two let the call proceed. "empty" answers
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
    stopjob|jobfail) : >"${FIXTURE_JOBS}/ceraui-${action}"; return 0 ;;
    empty) exit 0 ;;
    partial) printf 'GENERAL.DEVICE:lo\nGENERAL.CON-UUID:\n\n'; exit 0 ;;
  esac
  return 1
}

unit_setting() {
  awk -F= -v key="$2" '$1 == key {sub(/^[^=]*=/, ""); print; exit}' "${RUNTIME}/$1" 2>/dev/null
}

# Read the commands from the installed unit definitions, not an assumed
# worker argv. Only an accepted restart drives the parent again.
run_hook() {
  local command
  command="$(unit_setting "$1" "$2")" || return 1
  [[ "${command}" == '/usr/local/sbin/ceralive-provision '* ]] || return 1
  shift 2
  env "$@" bash -c 'export FIXTURE_PROCESS=$$; exec bash "$@"' _ "${PROVISION}" "${command##* }"
}

run_restart() {
  [[ -e "${FIXTURE_JOBS}/restart" ]] || return 1
  rm "${FIXTURE_JOBS}/restart"
  run_hook ceralive-provision.service ExecStop "$@" || echo 'stop failed' >>"${CALL_LOG}"
  run_hook ceralive-provision.service ExecStopPost "$@" || return 1
  run_hook ceralive-provision.service ExecStart "$@" || {
    run_hook ceralive-provision.service ExecStopPost "$@" || return 1
    [[ "$(unit_setting ceralive-provision.service Restart)" == on-failure ]] || return 1
    : >"${FIXTURE_JOBS}/retry"
  }
}

run_queued_worker() {
  local result=0
  mv "${FIXTURE_JOBS}/queued-worker" "${FIXTURE_JOBS}/joining" || return 99
  run_hook ceralive-provision-connect.service ExecStart "$@" || result=$?
  printf '%s\n' "${result}" >"${FIXTURE_JOBS}/worker-status"
  mv "${FIXTURE_JOBS}/joining" "${FIXTURE_JOBS}/post-stop" || return 99
  run_hook ceralive-provision-connect.service ExecStopPost || return 99
  rm "${FIXTURE_JOBS}/post-stop"
  if [[ -f "${FIXTURE_JOBS}/restart" ]]; then
    local arg args=()
    for arg; do
      case "${arg}" in STUB_AP_READ_ERROR=*|STUB_ACTIVE_UUID_ERROR=*|BOOT_ID_FILE=*|STUB_SSID_ERROR=*) continue ;; esac
      args+=("${arg}")
    done
    run_restart "${args[@]}" || return 98
  elif [[ -f "$(state_file submission)" ]]; then return 99; fi
  return "${result}"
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

interrupt_writer() {
  [[ "$(<"$1")" == *$'\npsk=fixture-only-pass\n'* ]] || exit 1
  : >"${FIXTURE_JOBS}/interrupted"
  kill -"${STUB_SIGNAL}" "${PPID}"
  exit 1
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
    '-t -f UUID,TYPE,FILENAME,NAME connection show')
      if [[ -n "${ap_uuid}" ]]; then printf '%s:802-11-wireless:/run/NetworkManager/ap:ceralive-ap\n' "${ap_uuid}"; fi
      if [[ -n "${STUB_PROFILE_ROWS:-}" ]]; then
        while IFS= read -r field; do printf '%s:/etc/NetworkManager/saved:ceralive-wifi\n' "${field}"; done <<<"${STUB_PROFILE_ROWS}"
      fi
      for file in "${FIXTURE_NM}"/????????-????-????-????-????????????; do
        [[ -f "${file}" ]] || continue
        uuid="${file##*/}"
        [[ "${STUB_PROFILE_ROWS:-}" != *"${uuid}"* ]] || continue
        save=/etc/NetworkManager/saved
        if [[ "$(sed -n '3p' "${file}")" == no ]]; then save=/run/NetworkManager/temp; fi
        field=ceralive-wifi
        if [[ "${uuid}" == "${SAME_NAME_STATION}" ]]; then field=ceralive-ap; fi
        printf '%s:802-11-wireless:%s:%s\n' "${uuid}" "${save}" "${field}"
      done
      exit "${STUB_PROFILE_RC:-0}" ;;
    'connection add type wifi ifname '*)
      [[ "${STUB_AP_ADD_RC:-0}" == 0 ]] || exit "${STUB_AP_ADD_RC}"
      [[ "$*" == *' save no autoconnect no '* && -f "${CERALIVE_PROVISION_ACTIVE_FLAG}" &&
         "$(sed -n 's/^ap_uuid=//p' "${CERALIVE_PROVISION_ACTIVE_FLAG}")" == "${!#}" ]] || exit 90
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
    'connection load '*)
      # Only the path is an argument. Record the mode and owner NM sees, then
      # model the runtime (unsaved) profile the keyfile describes.
      local byte
      local -a bytes
      [[ $# == 3 && -f "$3" ]] || exit 0
      if [[ "${STUB_INTERRUPT:-}" == load ]]; then interrupt_writer "$3"; fi
      stat -c '%a %u' -- "$3" >"${FIXTURE_NM}/keyfile-mode"
      if [[ "${STUB_ADD_RC:-0}" != 0 ]]; then
        echo "Error: failed to modify wifi-sec.psk: $(sed -n 's/^psk=//p' "$3")" >&2
        exit "$STUB_ADD_RC"
      fi
      # Like nmcli, exit 0 although NM rejected the file.
      if [[ "${STUB_LOAD_REJECTED:-}" == 1 ]]; then echo "Could not load file '$3'" >&2; exit 0; fi
      uuid="$(sed -n 's/^uuid=//p' "$3")" pin="$(sed -n 's/^interface-name=//p' "$3")"
      auto="$(sed -n 's/^autoconnect=//p' "$3")" ssid=''
      IFS=';' read -ra bytes <<<"$(sed -n 's/^ssid=//p' "$3")"
      for byte in "${bytes[@]}"; do printf -v byte '%02x' "${byte}"; printf -v byte '%b' "\\x${byte}"; ssid+="${byte}"; done
      if [[ -n "${STUB_JOIN_CASE:-}" && "${STUB_JOIN_CASE}" != plain ]]; then
        # These seven forms use plain ASCII. Check the actual settings at load,
        # not the display name or a copy of the password in the call log.
        [[ "${ssid}" == "PrivateNet-333-${STUB_JOIN_CASE}" &&
           "$(sed -n '/^\[wifi-security\]$/,/^$/s/^psk=//p' "$3")" == "PrivateKey-333-${STUB_JOIN_CASE}" ]] || exit 1
        : >"${FIXTURE_NM}/credentials-verified"
      fi
      (set -o noclobber; printf '%s\n' "${ssid}" "${pin:-*}" no "${auto/false/no}" >"${FIXTURE_NM}/${uuid}")
      if [[ "${STUB_ADD_LOST_REPLY:-}" == 1 ]]; then exit 1; fi
      # Stand-in output: the socket tests check that nmcli stdout never leaks.
      echo "Connection 'ceralive-wifi' (${uuid}) successfully added."
      exit ;;
    *'connection up uuid '*)
      while [[ "$1" != uuid ]]; do shift; done
      uuid="$2"; iface="$4"
      [[ -f "${FIXTURE_NM}/${uuid}" && ! -f "${FIXTURE_NM}/ap-active" &&
         ! -e "${FIXTURE_NM}/busy-${iface}" && -d "${SYSFS_NET}/${iface}" ]] || exit 3
      if [[ "${STUB_HANG_JOIN:-}" == 1 ]]; then
        : >"${FIXTURE_JOBS}/hung"
        mkfifo "${FIXTURE_JOBS}/join-blocked" || exit 1
        read -r _ <"${FIXTURE_JOBS}/join-blocked"
        exit 1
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
      elif [[ "${field}" == connection.id ]]; then echo ceralive-wifi
      elif [[ "${field}" == connection.interface-name ]]; then echo ''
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
  local case_name rc reply
  local -a args
  for case_name in activation bind residue socket-uncertain pending-job exhausted bind-timeout late-uplink self-connectivity; do
    reset_state
    setup_recovery_ap || return 1
    rm -f "${FIXTURE_NM}"/attempted-* "$(state_file force-portal)"
    recovery_post >/dev/null
    : >"${CALL_LOG}"
    args=(STUB_RADIOS="${USB_ROW}"$'\n'"${USB2_ROW}" STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none)
    case "${case_name}" in
      activation) args+=(STUB_AP_UP_FAIL_ON=wlxUSB) ;;
      bind) args+=(STUB_BIND_FAIL_ON=wlxUSB STUB_RADIOS="${USB_ROW}"$'\n'"${OLD_ROW}") ;;
      residue) args+=(STUB_AP_UP_FAIL_ON=wlxUSB STUB_AP_DELETE_FAIL_ON=wlxUSB) ;;
      socket-uncertain) args+=(STUB_BIND_FAIL_ON=wlxUSB STUB_STOP_UNCERTAIN=1) ;;
      pending-job) args+=(STUB_BIND_FAIL_ON=wlxUSB STUB_SOCKET_JOB_LINGERS=1) ;;
      exhausted) args+=(STUB_AP_UP_RC=4) ;;
      bind-timeout) args+=(STUB_SOCKET_TIMEOUT=1) ;;
      late-uplink) args+=(STUB_AP_UP_UPLINK=wlxUSB STUB_AP_SELF_CONNECTIVITY=1) ;;
      self-connectivity) args+=(STUB_AP_SELF_CONNECTIVITY=1) ;;
    esac
    rc=0
    run_queued_worker "${args[@]}" >/dev/null 2>&1 || rc=$?
    case "${case_name}" in
      activation) [[ "${rc}" == 1 && -f "${FIXTURE_NM}/attempted-wlxUSB" ]] && portal_on wlxUSB2 ;;
      bind) [[ "${rc}" == 1 && -f "${FIXTURE_JOBS}/bind-failed" ]] && portal_on wlP2p33s0 ;;
      residue) [[ -e "${FIXTURE_NM}/ap-profile" && -e "${FIXTURE_JOBS}/ceralive.service" &&
                   -e "$(state_file portal-active)" && ! -e "${FIXTURE_NM}/attempted-wlxUSB2" &&
                   ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] ;;
      socket-uncertain|pending-job)
        [[ ! -e "${FIXTURE_NM}/attempted-wlxUSB2" && ! -e "${FIXTURE_NM}/ap-active" &&
           -e "${FIXTURE_JOBS}/ceralive.service" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] &&
          { if [[ "${case_name}" == pending-job ]]; then [[ -e "${FIXTURE_JOBS}/pending-job-observed" ]]
            else [[ -e "${FIXTURE_JOBS}/stop-unconfirmed" ]]; fi; } ;;
      exhausted) [[ -e "${FIXTURE_JOBS}/retry" ]] && control_plane_on ;;
      bind-timeout) [[ -e "${FIXTURE_JOBS}/timed-out-command" && ! -e "${FIXTURE_NM}/attempted-wlxUSB2" &&
                      -e "${FIXTURE_JOBS}/retry" ]] && control_plane_on ;;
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
  : >"${CALL_LOG}"
  manager_start >/dev/null 2>&1 && [[ ! -s "${CALL_LOG}" ]] || return 1
  reply="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
  portal_on wlP2p33s0 && [[ "${reply}" == *'<form method="POST"'* ]] &&
    pass "active oneshot keeps the portal without repeating admission" ||
    fail "active oneshot keeps the portal without repeating admission"
  reset_state
  : >"${STATE}/force-portal"
  ! STUB_PROFILE_RC=1 STUB_CONNECTIVITY=none manager_start >/dev/null 2>&1 &&
    called 'nmcli -t -f UUID,TYPE,FILENAME,NAME connection show' && [[ -e "${FIXTURE_JOBS}/retry" ]] && control_plane_on && pass "unknown admission cannot start a new portal" || fail "unknown admission cannot start a new portal"

  for case_name in add-reply ssid-query boot-id; do
    reset_state
    setup_recovery_ap
    case "${case_name}" in
      add-reply) STUB_ADD_LOST_REPLY=1 recovery_post >/dev/null ;;
      ssid-query) recovery_post >/dev/null; run_queued_worker STUB_SSID_ERROR=1 >/dev/null 2>&1 ;;
      boot-id) recovery_post >/dev/null; run_queued_worker BOOT_ID_FILE="${SANDBOX}/absent" >/dev/null 2>&1 ;;
    esac
    portal_on wlP2p33s0 && [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
      pass "review residue: ${case_name} removes only the failed submission" ||
      fail "review residue: ${case_name} removes only the failed submission"
  done
}

check_initial_handoff() {
  local reading rc reply outcome prior
  echo "== Initial handoff: verify AP identity before changing mode =="
  for reading in uuid mode iface partial-mode wrong-iface; do
    reset_state
    setup_recovery_ap
    printf 'sae\nwlan0\n' >"${FIXTURE_NM}/${SAVED_WPA3}"
    printf 'ssid=PriorNet\nreason=auth_or_timeout\n' >"$(state_file last-error)"
    recovery_post >/dev/null
    : >"${CALL_LOG}"
    rc=0
    run_queued_worker STUB_AP_READ_ERROR="${reading}" >/dev/null 2>&1 || rc=$?
    reply="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
    [[ "${rc}" == 1 && ! -e "${FIXTURE_NM}/${SUBMISSION}" && "${reply}" == *'Could not join <b>HomeNet</b>'* &&
       "$(<"${FIXTURE_NM}/${SAVED_WPA3}")" == $'sae\nwlan0' ]] && portal_on wlP2p33s0 &&
       ! called 'connection down uuid' && ! called "connection up uuid ${SUBMISSION}" &&
       pass "initial AP identity ${reading}: no switch and fresh page" || fail "initial AP identity ${reading}"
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
    local expected=1
    # The worker fails in all four cases. Persistent deletion failure also
    # fails the parent's post-stop hook, reported separately by the driver.
    if [[ "${outcome}" == residue ]]; then expected=98; fi
    if [[ "${rc}" != "${expected}" || "$(<"${FIXTURE_JOBS}/worker-status")" != 1 || -e "${FIXTURE_NM}/${SUBMISSION}" ]] ||
      called "connection up uuid ${SUBMISSION} ifname"; then
      fail "initial AP-down ${outcome}: no station activation and safe retry only"
      continue
    fi
    case "${outcome}" in
      inactive|rejected|timeout) portal_on wlP2p33s0 && [[ "$(<"${FIXTURE_NM}/ap-uuid")" != "${prior}" ]] ;;
      residue) [[ -f "${RUN}/portal-active" && -f "${FIXTURE_NM}/ap-profile" && "$(<"${FIXTURE_NM}/ap-uuid")" == "${prior}" &&
                   -f "${FIXTURE_JOBS}/ceralive.service" && ! -e "${FIXTURE_NM}/attempted-wlxUSB" &&
                   ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${DROPIN}" &&
                   ! -e "${DNSDIR}/ceralive-portal.conf" ]] ;;
    esac && pass "initial AP-down ${outcome}: no station activation and safe retry only" ||
      fail "initial AP-down ${outcome}: no station activation and safe retry only"
  done
}

setup_recovery_ap() {
  : >"$(state_file force-portal)"
  manager_start >/dev/null 2>&1
}

recovery_post() {
  local body='ssid=HomeNet&psk=fixture-only-pass'
  printf 'POST / HTTP/1.1\r\nContent-Length: %s\r\n\r\n%s' "${#body}" "${body}" |
    bash "${PORTAL}" serve 2>/dev/null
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
         "$(<"${RUN}/last-error")" == $'ssid=HomeNet\nreason=auth_or_timeout' ]] &&
        called "connection modify uuid ${SUBMISSION} connection.autoconnect yes" &&
        called "connection.uuid,connection.autoconnect,802-11-wireless.ssid connection show uuid ${SUBMISSION}" &&
        portal_on wlP2p33s0 &&
        pass "disabled live autoconnect keeps forced retry (${reply}, ${format})" ||
        fail "disabled live autoconnect keeps forced retry (${reply}, ${format})"
    done
  done
}


manager_start() {
  if [[ -e "${FIXTURE_JOBS}/active" ]]; then return 0; fi
  run_hook ceralive-provision.service ExecStart || {
    run_hook ceralive-provision.service ExecStopPost || echo 'post-stop failed' >>"${CALL_LOG}"
    [[ "$(unit_setting ceralive-provision.service Restart)" == on-failure ]] && : >"${FIXTURE_JOBS}/retry"
    return 1
  }
  rm -f "${FIXTURE_JOBS}/parent-stopped"
  : >"${FIXTURE_JOBS}/active"
}

retry_open() {
  rm "${FIXTURE_JOBS}/retry" && STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 manager_start
}

check_uncertain_queries() {
  local fault
  echo "== Unavailable external observations do not authorize a transition =="
  local -a args
  for fault in settings sysfs socket; do
    reset_state; setup_recovery_ap || return 1
    rm "$(state_file force-portal)"
    : >"${CALL_LOG}"
    args=()
    case "${fault}" in
      settings) args+=(STUB_AP_READ_ERROR=partial-mode) ;;
      sysfs) rm "${SYSFS_NET}/wlP2p33s0/ifindex" || return 1 ;;
      socket) args+=(STUB_SOCKET_ACTIVE_RC=1) ;;
    esac
    manager_start && [[ ! -s "${CALL_LOG}" ]] && portal_on wlP2p33s0 &&
      pass "active unit start leaves page intact (${fault})" || fail "active unit start (${fault})"
    # Unlike a start of an already active oneshot, the join retry really
    # reads the listener and radio. Refuse success on unknown evidence.
    ! run_hook ceralive-provision-connect.service ExecStart "${args[@]}" 2>/dev/null &&
      called 'is-active --quiet ceralive-portal.socket' &&
      run_hook ceralive-provision-connect.service ExecStopPost "${args[@]}" 2>/dev/null &&
      [[ -e "${FIXTURE_JOBS}/restart" ]] && portal_on wlP2p33s0 &&
      pass "unreadable ${fault} schedules recovery" || fail "query: ${fault}"
    if [[ "$fault" == settings ]]; then called '802-11-wireless.mode,connection.interface-name' || fail 'settings probe not reached'; fi
  done

  reset_state
  setup_recovery_ap
  rm "$(state_file force-portal)" "${FIXTURE_NM}/ap-active"
  STUB_CONNECTIVITY=full CERALIVE_PROVISION_GRACE=0 bash "${PROVISION}" start >/dev/null 2>&1 &&
    control_plane_on && pass "query: confirmed absent AP still closes the stale listener" ||
    fail "query: confirmed absent AP still closes the stale listener"

  reset_state
  ! STUB_CONNECTIVITY_READ_FAIL=1 CERALIVE_PROVISION_GRACE=0 manager_start >/dev/null 2>&1 &&
    control_plane_on && pass "query: unknown cold connectivity does not authorize an AP" ||
    fail "query: unknown cold connectivity does not authorize an AP"

  reset_state
  setup_recovery_ap
  recovery_post >/dev/null
  if run_queued_worker STUB_ACTIVE_UUID_ERROR=1 >/dev/null 2>&1; then
    fail "query: unreadable active AP prevents handoff and setup returns"
  elif portal_on wlP2p33s0 && [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]]; then
    pass "query: unreadable active AP prevents handoff and setup returns"
  else
    fail "query: unreadable active AP prevents handoff and setup returns"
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
        rm "$(state_file force-portal)"; verb=start ;;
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
  : >"${CALL_LOG}"
  manager_start && [[ ! -s "${CALL_LOG}" ]] &&
    STUB_AP_SELF_CONNECTIVITY=1 run_hook ceralive-provision-connect.service ExecStart >/dev/null &&
    portal_on wlP2p33s0 && [[ "$(<"${FIXTURE_NM}/ap-uuid")" == "${old_uuid}" ]] &&
    pass "gate: repeat start with AP-only limited connectivity keeps listener and AP" ||
    fail "gate: repeat start with AP-only limited connectivity keeps listener and AP"

  reset_state
  setup_recovery_ap
  old_uuid="$(<"${FIXTURE_NM}/ap-uuid")"
  rm "$(state_file force-portal)"
  : >"${CALL_LOG}"
  manager_start && [[ ! -s "${CALL_LOG}" ]] || return 1
  ! STUB_ACTIVE_UUID_ERROR=1 run_hook ceralive-provision-connect.service ExecStart >/dev/null 2>&1 &&
    called 'GENERAL.DEVICE,GENERAL.CON-UUID device show' || return 1
  reply=''
  if portal_on wlP2p33s0; then
    reply="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
  fi
  if [[ "${reply}" == *'<form method="POST"'* && "$(<"${FIXTURE_NM}/ap-uuid")" == "${old_uuid}" ]]; then
    pass "gate: failed NM active UUID read rejects idle success without closing the page"
  else
    fail "gate: failed NM active UUID read rejects idle success without closing the page (AP=$([[ -e "${FIXTURE_NM}/ap-active" ]] && echo up || echo down), listener=$([[ -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] && echo up || echo down))"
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
    if [[ "${verb}" == shutdown ]]; then STUB_SYSTEM_STATE=stopping bash "${PROVISION}" service-stop
    else bash "${PROVISION}" "${verb}"; fi >/dev/null 2>&1 &&
      [[ ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${FIXTURE_NM}/ap-uuid" ]] &&
      called "connection delete uuid ${ap_uuid}" && [[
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
  rm "$(state_file force-portal)"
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
  if ! run_queued_worker >/dev/null 2>&1; then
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
  rm "$(state_file force-portal)"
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
  portal_on wlP2p33s0 && ! [[ -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
    pass "failed join reopens on first eligible radio" || fail "failed join reopens on first eligible radio"
  printf '%s\n' "${next}" >"${CERALIVE_UUID_FILE}"
  recovery_post >/dev/null
  run_queued_worker >/dev/null 2>&1 &&
    control_plane_on && [[ "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${next}" &&
    "$(<"${FIXTURE_NM}/${next}")" == $'HomeNet\n*\nyes\nyes' && ! -e "$(state_file last-error)" ]] &&
    pass "retry joins and saves the unpinned network on the selected radio" ||
    fail "retry joins and saves the unpinned network on the selected radio"
  printf '%s\n' "${SUBMISSION}" >"${CERALIVE_UUID_FILE}"

  for case_name in unavailable busy unplug uplink wrong-radio; do
    reset_state
    setup_recovery_ap
    recovery_post >/dev/null
    rm "$(state_file force-portal)"
    args=(STUB_RADIOS="${USB_ROW}"$'\n'"${OLD_ROW}" STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none)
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
      partial-list) args+=(STUB_PROFILE_RC=1) ;;
      forced) args+=(STUB_KEY_RC=1) ;;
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
  out="$(STUB_QUEUE_RC=1 recovery_post)"
  [[ "${out}" == *"Could not start"* ]] && called "job async start ceralive-provision-connect.service" && portal_on wlP2p33s0 && [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
    cmp -s "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected" &&
    pass "queue failure leaves setup and the prior profile intact" ||
    fail "queue failure leaves setup and the prior profile intact"
  out="$(recovery_post)"
  [[ "${out}" == *'Connecting to HomeNet'* && "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nno\nno' ]] &&
    cmp -s "${FIXTURE_NM}/${SAVED_WPA3}" "${SANDBOX}/saved-wpa3.expected" &&
    pass "actual POST keeps the prior same-ID profile" || fail "actual POST keeps the prior same-ID profile"
  STUB_USER_UP_RC=4 STUB_CONNECTIVITY=none run_queued_worker >/dev/null 2>&1
  out="$(printf 'GET / HTTP/1.1\r\n\r\n' | bash "${PORTAL}" serve 2>/dev/null)"
  portal_on wlP2p33s0 && [[ "${out}" == *'Could not join <b>HomeNet</b>'* && ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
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
  ! grep -rqF 'fixture-only-pass' "${RUN}" "${STATE}" "${DNSDIR}" "$(dirname "${DROPIN}")" 2>/dev/null &&
    ! grep -E '^nmcli .*--show-secrets|^job .*fixture-only-pass' "${CALL_LOG}" >/dev/null &&
    pass "handoff does not request or persist secrets outside NM" || fail "handoff does not request or persist secrets outside NM"
}

check_session_lifecycle() {
  local verb rc reply prior phase
  for verb in stop teardown; do
    reset_state; setup_recovery_ap || return 1
    rc=0
    STUB_REFUSE_STOP=1 bash "${PROVISION}" "${verb}" >/dev/null || rc=$?
    [[ "${rc}" == 1 ]] && portal_on wlP2p33s0 &&
      { if [[ "${verb}" == stop ]]; then [[ -f "${STATE}/force-portal" ]]; else [[ ! -e "${STATE}/force-portal" ]]; fi; } &&
      pass "${verb}: refusal and force timing" || fail "${verb}: refusal and force timing"
    rc=0
    STUB_AP_DELETE_FAIL_ON=wlP2p33s0 bash "${PROVISION}" "${verb}" >/dev/null || rc=$?
    reply="$(recovery_post)"
    [[ "${rc}" == 1 && -f "${FIXTURE_NM}/ap-active" && -f "${FIXTURE_JOBS}/ceralive.service" &&
       ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && "${reply}" == *'Setup is closing'* &&
       ! -e "${FIXTURE_NM}/${SUBMISSION}" && -e "$(state_file portal-active)" ]] &&
      pass "${verb}: stuck AP still returns UI, marker prevents false success" || fail "${verb}: stuck AP"
    [[ ! -e "${FIXTURE_JOBS}/active" && -e "${FIXTURE_JOBS}/parent-stopped" ]] || return 1
    ! "$SYSTEMCTL" --no-block --job-mode=fail start ceralive-provision-connect.service &&
      [[ ! -e "${FIXTURE_JOBS}/queued-worker" ]] && pass "late join refused after ${verb}" || fail "late join after ${verb}"
    STUB_CONNECTIVITY=full bash "${PROVISION}" start >/dev/null &&
      { if [[ "${verb}" == stop ]]; then portal_on wlP2p33s0; else control_plane_on; fi; } &&
      pass "${verb}: later start finishes cleanup and honors force" || fail "${verb}: later start"
  done
  for verb in shutdown settle; do
    reset_state; setup_recovery_ap || return 1
    : >"${CALL_LOG}"
    ! bash "${PROVISION}" "${verb}" >/dev/null && [[ ! -s "${CALL_LOG}" ]] && portal_on wlP2p33s0 &&
      pass "unsupported ${verb} has no side effects" || fail "unsupported ${verb}"
  done
  for phase in pending closed damaged shutdown; do
    reset_state; setup_recovery_ap || return 1
    prior="$(<"${FIXTURE_NM}/ap-uuid")"
    rm "${STATE}/force-portal"
    mkdir -p "${STATE}/intent"
    if [[ "$phase" == shutdown ]]; then
      printf 'shutdown\n1\n%s\n%s\nclosed:1:%s\n' "$BOOT_ID" "$prior" "$prior"
    else
      printf 'teardown\n1\n%s\n%s\n%s:1:%s\n' "$BOOT_ID" "$prior" "$phase" "$prior"
    fi >"${STATE}/intent/record"
    touch "${STATE}"/{teardown-requested,setup-ap-uuid,handoff.abcdefghij}
    rm -rf "${RUN}" "${FIXTURE_JOBS}" "${FIXTURE_NM}"
    mkdir "${FIXTURE_JOBS}" "${FIXTURE_NM}"
    rm "${DROPIN}"
    : >"${FIXTURE_JOBS}/ceralive.service"
    printf '%s\n' "${SUBMISSION}" >"${BOOT_ID_FILE}"
    STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 manager_start >/dev/null && portal_on wlP2p33s0 &&
      [[ "$(<"${FIXTURE_NM}/ap-uuid")" != "${prior}" && ! -e "${STATE}/teardown-requested" && ! -e "${STATE}/intent" ]] &&
      pass "first offline boot ignores ${phase} request" || fail "first offline boot ${phase}"
    printf '%s\n' "${BOOT_ID}" >"${BOOT_ID_FILE}"
  done
  for verb in service-stop teardown start; do
    reset_state; setup_recovery_ap || return 1
    seed_user_wifi
    prior="$(<"${FIXTURE_NM}/ap-uuid")"
    rm "$(state_file force-portal)"
    : >"${CALL_LOG}"
    STUB_AP_REPURPOSED=1 STUB_CONNECTIVITY=full bash "${PROVISION}" "${verb}" >/dev/null &&
      [[ "$(<"${FIXTURE_NM}/ap-active")" == wlP2p33s0 && "$(<"${FIXTURE_NM}/ap-profile")" == wlP2p33s0 &&
         "$(<"${FIXTURE_NM}/ap-uuid")" == "$prior" && -e "${FIXTURE_JOBS}/ceralive.service" &&
         ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] &&
      user_wifi_intact && ! grep -qE "connection (down|delete) uuid ${prior}" "${CALL_LOG}" &&
      pass "${verb} preserves repurposed station" || fail "${verb} repurposed station"
  done
}

check_cleanup_convergence() {
  local verb action step nth pattern status count=0
  local -a steps=(
    'systemctl --no-block stop ceralive-portal.socket#1' 'systemctl --no-block stop ceralive-portal@[*].service#1'
    'nmcli -t -f UUID,TYPE,FILENAME,NAME connection show#1' 'nmcli -g 802-11-wireless.mode connection show uuid *#1'
    'nmcli connection delete uuid *#1' 'nmcli -t -f UUID,TYPE,FILENAME,NAME connection show#2'
    'systemctl is-system-running#1' 'systemctl reset-failed ceralive.service#1' 'systemctl --no-block restart ceralive.service#1')
  for verb in service-stop teardown; do
    for step in "${steps[@]}"; do
      pattern="${step%#*}" nth="${step##*#}"
      for action in fail kill; do
        reset_state; setup_recovery_ap || return 1
        seed_user_wifi
        : >"${CALL_LOG}"
        status=0
        if [[ "${verb}" == teardown ]]; then
          STUB_FAULT="${action}|${pattern}|${nth}|${nth}" bash "${PROVISION}" teardown >/dev/null 2>&1 || status=$?
          [[ "${status}" == 0 && ! -e "${STATE}/force-portal" ]] || fail "teardown hook ${step}"
          if [[ "${action}" == kill ]]; then called 'failed ExecStop 137' || fail "teardown kill ${step}"; fi
        else
          STUB_FAULT="${action}|${pattern}|${nth}|${nth}" run_hook ceralive-provision.service ExecStop >/dev/null 2>&1 || status=$?
          if [[ "${action}" == kill && "${status}" != 137 ]]; then fail "kill missed ${step}"; fi
          run_hook ceralive-provision.service ExecStopPost >/dev/null || fail "post-stop ${step}"
        fi
        control_plane_on && user_wifi_intact && [[ -e "${FIXTURE_JOBS}/fault-count" ]] &&
          (( $(<"${FIXTURE_JOBS}/fault-count") >= nth )) &&
          pass "${verb} ${action} ${step}" || fail "${verb} ${action} ${step}"
        (( ++count ))
      done
    done
  done
  [[ "${count}" == 36 ]]
}

check_manager_schedules() {
  local phase state rc pattern action n old reply
  for state in running stopping; do
    for phase in wait opening open queued join save saved restart retry; do
      reset_state
      rc=0
      case "${phase}" in
        wait|opening)
          pattern='sleep 5'
          if [[ "${phase}" == opening ]]; then pattern='systemctl start ceralive-portal.socket'; fi
          STUB_FAULT="kill|${pattern}|1|1" STUB_CONNECTIVITY=none run_hook ceralive-provision.service ExecStart >/dev/null 2>&1 || rc=$?
          [[ "${rc}" == 137 ]] || return 1 ;;
        retry)
          STUB_NO_RADIO=1 STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 manager_start >/dev/null && return 1
          [[ -e "${FIXTURE_JOBS}/retry" ]] || return 1 ;;
        open) setup_recovery_ap || return 1 ;;
        *)
          setup_recovery_ap && recovery_post >/dev/null || return 1
          [[ -e "${FIXTURE_JOBS}/queued-worker" ]] || return 1
          case "${phase}" in
            join|save)
              pattern='nmcli --wait 45 connection up uuid *'
              if [[ "${phase}" == save ]]; then pattern='nmcli connection modify uuid *'; fi
              STUB_FAULT="kill|${pattern}|1|1" run_hook ceralive-provision-connect.service ExecStart >/dev/null 2>&1 || rc=$?
              [[ "${rc}" == 137 ]] || return 1 ;;
            saved|restart)
              run_hook ceralive-provision-connect.service ExecStart >/dev/null || return 1
              if [[ "${phase}" == restart ]]; then
                run_hook ceralive-provision-connect.service ExecStopPost && [[ -e "${FIXTURE_JOBS}/restart" ]] || return 1
              fi ;;
          esac ;;
      esac
      : >"${CALL_LOG}"
      : >"${FIXTURE_JOBS}/stopping"
      if [[ "${phase}" == @(join|save|saved) ]]; then
        run_hook ceralive-provision-connect.service ExecStopPost && return 1
        [[ ! -e "${FIXTURE_JOBS}/restart" ]] || return 1
      fi
      STUB_SYSTEM_STATE="${state}" bash "${PROVISION}" stop >/dev/null || return 1
      [[ ! -e "${FIXTURE_JOBS}/queued-worker" && ! -e "${FIXTURE_JOBS}/restart" && ! -e "${FIXTURE_JOBS}/retry" &&
         ! -e "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" && ! -e "${RUN}/submission" ]] || return 1
      if [[ "${phase}" == @(saved|restart) ]]; then
        [[ -f "${FIXTURE_NM}/${SUBMISSION}" && ! -e "${STATE}/force-portal" ]] || return 1
      else [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] || return 1; fi
      if [[ "${state}" == stopping ]]; then ! called 'start ceralive.service' || return 1
      else control_plane_on || return 1; fi
      pass "${state}: stop during ${phase} cancels older work"
    done
  done

  for action in fail kill; do
    reset_state; setup_recovery_ap && recovery_post >/dev/null || return 1
    run_hook ceralive-provision-connect.service ExecStart >/dev/null || return 1
    rc=0
    STUB_FAULT="${action}|systemctl * restart ceralive-provision.service|1|1" run_hook ceralive-provision-connect.service ExecStopPost >/dev/null 2>&1 || rc=$?
    [[ ( "${action}:${rc}" == kill:137 || "${action}:${rc}" == fail:1 ) && ! -e "${FIXTURE_JOBS}/restart" &&
       "$(unit_setting ceralive-provision-connect.service Restart)" == on-failure ]] &&
      run_queued_worker >/dev/null && control_plane_on && [[ ! -e "${STATE}/force-portal" ]] &&
      [[ "$(grep -c '^nmcli connection modify .*connection.autoconnect yes' "${CALL_LOG}")" == 1 ]] &&
      pass "${action} at connect-done retries without another save" || fail "${action} connect-done"
  done
  reset_state; setup_recovery_ap || return 1
  : >"${FIXTURE_JOBS}/limited"; : >"${CALL_LOG}"
  ! STUB_REJECT_REQUEST=restart:ceralive.service run_hook ceralive-provision.service ExecStop >/dev/null 2>&1 &&
    [[ -f "$(state_file portal-active)" && ! -f "${FIXTURE_JOBS}/limited" ]] &&
    run_hook ceralive-provision.service ExecStopPost >/dev/null && control_plane_on &&
    pass "refused restart leaves marker for second hook" || fail "refused restart"

  for phase in radio connectivity add up listener first final both; do
    reset_state
    local -a args=(STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0)
    case "${phase}" in
      radio) args+=(STUB_NO_RADIO=1) ;;
      connectivity) args+=(STUB_CONNECTIVITY_READ_FAIL=1) ;;
      add) args+=(STUB_AP_ADD_RC=4) ;;
      up) args+=(STUB_AP_UP_RC=4) ;;
      listener) args+=(STUB_SOCKET_ACTIVE_RC=3) ;;
      first|final|both)
        case "${phase}" in first) n='2|2' ;; final) n='3|3' ;; both) n='2|3' ;; esac
        args+=("STUB_FAULT=fail|nmcli -t -f UUID,TYPE,FILENAME,NAME connection show|${n}") ;;
    esac
    rc=0
    run_hook ceralive-provision.service ExecStart "${args[@]}" >/dev/null || rc=$?
    if [[ "${phase}" == first ]]; then [[ "${rc}" == 0 ]] || return 1
    else
      [[ "${rc}" == 1 && "$(unit_setting ceralive-provision.service Restart)" == on-failure ]] || return 1
      run_hook ceralive-provision.service ExecStopPost >/dev/null && control_plane_on || return 1
      : >"${FIXTURE_JOBS}/retry"
      retry_open >/dev/null || return 1
    fi
    portal_on wlP2p33s0 && pass "offline setup recovers: ${phase}" || fail "offline setup: ${phase}"
  done
  reset_state
  printf 'HomeNet\n*\nno\nno\n' >"${FIXTURE_NM}/${SUBMISSION}"
  STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 manager_start >/dev/null && portal_on wlP2p33s0 &&
    [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] && pass "unsaved leftover does not block setup" || fail "temporary leftover"
  reset_state
  printf 'HomeNet\n*\nyes\nno\n' >"${FIXTURE_NM}/${SUBMISSION}"
  STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 manager_start >/dev/null && control_plane_on &&
    [[ -f "${FIXTURE_NM}/${SUBMISSION}" ]] && ! called 'connection delete' && pass "saved disabled station survives" || fail "saved disabled station"
  reset_state; setup_recovery_ap && recovery_post >/dev/null || return 1
  old="$(<"${FIXTURE_NM}/ap-uuid")"
  printf '%s\n' "${FIXTURE_AP_UUID}" >"${CERALIVE_UUID_FILE}"
  reply="$(recovery_post)"
  printf '%s\n' "${SUBMISSION}" >"${CERALIVE_UUID_FILE}"
  [[ "${reply}" == *'Connecting to HomeNet'* && "$(<"${RUN}/submission")" == "${FIXTURE_AP_UUID} ${old}" ]] &&
    run_queued_worker >/dev/null && control_plane_on && [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" &&
      "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${FIXTURE_AP_UUID}" ]] &&
    pass "two completed forms use the last published pair" || fail "overlapping submissions"
}

check_recovery_boundaries() {
  local status action pattern output ready
  reset_state
  STUB_SLEEP_CLOCK=1 STUB_AP_UP_COST=12 STUB_SOCKET_COST=5 STUB_CONNECTIVITY=none manager_start >/dev/null || return 1
  read -r ready _ <"${FIXTURE_JOBS}/ready-at" || return 1
  [[ "${ready}" == 192.00 && "$(unit_setting ceralive-provision.service TimeoutStartSec)" == 180 ]] &&
    portal_on wlP2p33s0 && pass "75 seconds plus activation and bind fit the start budget" || fail "start budget"

  for action in kill hang; do
    reset_state; setup_recovery_ap && recovery_post >/dev/null || return 1
    status=0
    if [[ "${action}" == kill ]]; then
      run_queued_worker 'STUB_FAULT=kill|nmcli --wait 45 connection up uuid *|1|1' >/dev/null 2>&1 || status=$?
      [[ "${status}" == 137 ]] || return 1
    else
      run_queued_worker STUB_HANG_JOIN=1 TIMEOUT_BIN=/usr/bin/timeout CERALIVE_CONNECT_HARD_TIMEOUT=1 >/dev/null 2>&1 || status=$?
      [[ "${status}" == 1 && -e "${FIXTURE_JOBS}/hung" ]] || return 1
    fi
    portal_on wlP2p33s0 && [[ ! -e "${FIXTURE_NM}/${SUBMISSION}" && -f "${RUN}/last-error" ]] &&
      pass "join ${action} leads to a new page" || fail "join ${action} recovery"
  done

  for action in cold reopen; do
    reset_state
    if [[ "${action}" == reopen ]]; then
      setup_recovery_ap && recovery_post >/dev/null || return 1
      STUB_USER_UP_RC=4 run_hook ceralive-provision-connect.service ExecStart >/dev/null && return 1
      run_hook ceralive-provision-connect.service ExecStopPost && rm "${FIXTURE_JOBS}/restart" || return 1
      run_hook ceralive-provision.service ExecStop >/dev/null || return 1
      run_hook ceralive-provision.service ExecStopPost || return 1
    fi
    status=0
    STUB_CONNECTIVITY=none CERALIVE_PROVISION_GRACE=0 STUB_KILL_ON_AP=wlP2p33s0 run_hook ceralive-provision.service ExecStart >/dev/null 2>&1 || status=$?
    [[ "${status}" == 137 && -f "${FIXTURE_NM}/ap-active" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" ]] || return 1
    seed_user_wifi
    ! STUB_AP_DELETE_FAIL_ON=wlP2p33s0 run_hook ceralive-provision.service ExecStopPost >/dev/null &&
      [[ -f "${FIXTURE_JOBS}/ceralive.service" && -e "${RUN}/portal-active" ]] &&
      STUB_CONNECTIVITY=full run_hook ceralive-provision.service ExecStart >/dev/null && user_wifi_intact &&
      { if [[ "${action}" == cold ]]; then control_plane_on; else portal_on wlP2p33s0; fi; } &&
      pass "killed ${action} with one failed cleanup recovers" || fail "killed ${action}"
  done

  for action in empty partial; do
    reset_state; setup_recovery_ap && recovery_post >/dev/null || return 1
    pattern='nmcli --mode multiline --terse --escape no --fields GENERAL.DEVICE,GENERAL.CON-UUID device show'
    ! run_queued_worker "STUB_FAULT=${action}|${pattern}|1|1" >/dev/null 2>&1 &&
      [[ -e "${FIXTURE_JOBS}/fault-count" ]] && ! called "connection up uuid ${SUBMISSION}" && portal_on wlP2p33s0 &&
      pass "${action} device inventory prevents station activation" || fail "${action} device inventory"
  done
  for action in stop teardown; do
    reset_state; setup_recovery_ap || return 1
    ! STUB_FAULT='empty|nmcli -g 802-11-wireless.mode connection show uuid *|1|2' bash "${PROVISION}" "${action}" >/dev/null &&
      ! called 'connection delete uuid' && [[ -e "${RUN}/portal-active" && -e "${FIXTURE_JOBS}/ceralive.service" ]] &&
      STUB_CONNECTIVITY=full run_hook ceralive-provision.service ExecStart >/dev/null &&
      { if [[ "${action}" == stop ]]; then portal_on wlP2p33s0; else control_plane_on; fi; } &&
      pass "${action} keeps ambiguous AP identity until readable" || fail "${action} with empty AP mode"
  done
  reset_state; setup_recovery_ap || return 1
  output="$(STUB_LOST_QUEUE=1 recovery_post)"
  [[ "${output}" == *'Could not start'* && -e "${FIXTURE_JOBS}/queued-worker" ]] &&
    run_queued_worker >/dev/null && portal_on wlP2p33s0 && ! called "connection up uuid ${SUBMISSION}" &&
    pass "lost queue reply leaves no actionable submission" || fail "lost queue reply"

  for action in stopjob jobfail; do
    reset_state; setup_recovery_ap || return 1
    STUB_FAULT="${action}|systemctl --no-block restart ceralive.service|1|1" run_hook ceralive-provision.service ExecStop >/dev/null || return 1
    if [[ "${action}" == stopjob ]]; then
      called 'job replaced queued stop' && control_plane_on
    else
      [[ ! -e "${FIXTURE_JOBS}/ceralive.service" && ! -e "${RUN}/portal-active" ]] && called 'job async restart ceralive.service'
    fi && pass "${action}: distinguish queue acceptance from UI readiness" || fail "${action}"
  done
  reset_state; setup_recovery_ap && recovery_post >/dev/null || return 1
  STUB_FAULT='fail|systemctl is-system-running|1|1' run_queued_worker >/dev/null && control_plane_on &&
    [[ -s "${FIXTURE_JOBS}/fault-count" && ! -e "${STATE}/force-portal" &&
       "$(<"${FIXTURE_NM}/station-wlP2p33s0")" == "${SUBMISSION}" &&
       "$(<"${FIXTURE_NM}/${SUBMISSION}")" == $'HomeNet\n*\nyes\nyes' ]] &&
    pass "saved join restores UI despite manager query failure" || fail "saved manager query"
}

# A fresh parent start owns reconciliation when no join is running. During
# a join, exercise both worker exit and its installed post-stop command.
check_handoff_states() {
  local ap page pair joining ui prior status label count=0
  for ap in 0 1; do for page in 0 1; do for pair in 0 1; do
    for joining in 0 1; do for ui in 0 1; do
      label="AP=$ap page=$page pair=$pair joining=$joining UI=$ui"
      reset_state; setup_recovery_ap || return 1
      prior="$(<"${FIXTURE_NM}/ap-uuid")"
      if (( pair )); then
        recovery_post >/dev/null && [[ -s "${RUN}/submission" ]] || return 1
        rm "${FIXTURE_JOBS}/queued-worker" || return 1
      fi
      if (( ! ap )); then rm "${FIXTURE_NM}/ap-active" || return 1; fi
      if (( ! page )); then rm "${FIXTURE_JOBS}/ceralive-portal.socket" || return 1; fi
      if (( ui )); then : >"${FIXTURE_JOBS}/ceralive.service"; fi
      : >"${CALL_LOG}"
      if (( joining )); then
        status=0
        run_hook ceralive-provision-connect.service ExecStart STUB_USER_UP_RC=4 >/dev/null || status=$?
        run_hook ceralive-provision-connect.service ExecStopPost || return 1
        if (( ! pair && ap && page )); then
          [[ "$status" == 0 && ! -e "${FIXTURE_JOBS}/restart" && -e "${FIXTURE_JOBS}/ceralive-portal.socket" &&
             "$(<"${FIXTURE_NM}/ap-uuid")" == "$prior" ]] && ! called 'connection down' &&
            pass "keep serving: $label" || fail "keep serving: $label"
          (( ++count )); continue
        fi
        [[ "$status" != 0 && -f "${FIXTURE_JOBS}/restart" ]] || { fail "missing retry: $label"; return 1; }
        run_restart >/dev/null || return 1
      else
        run_hook ceralive-provision.service ExecStart >/dev/null || return 1
      fi
      portal_on wlP2p33s0 && [[ "$(<"${FIXTURE_NM}/ap-uuid")" != "$prior" &&
        ! -e "${RUN}/submission" && ! -e "${FIXTURE_NM}/${SUBMISSION}" ]] &&
        pass "fresh page: $label" || fail "fresh page: $label"
      if (( ! pair || ! joining || ! ap )); then
        ! called "connection up uuid ${SUBMISSION} ifname" || fail "unexpected association: $label"
      else called "connection up uuid ${SUBMISSION} ifname" || fail "missing association: $label"; fi
      (( ++count ))
    done; done
  done; done; done
  [[ "$count" == 32 ]]
}

check_withdrawal() {
  local action status
  for action in retry stop; do
    reset_state; setup_recovery_ap && recovery_post >/dev/null || return 1
    status=0
    # Withdrawal after the last pre-drain check, before the socket stop returns.
    run_hook ceralive-provision-connect.service ExecStart STUB_WITHDRAW_DURING_DRAIN=1 >/dev/null 2>&1 || status=$?
    [[ "$status" == 1 && ! -e "${RUN}/submission" && ! -e "${FIXTURE_JOBS}/ceralive-portal.socket" &&
       -e "${FIXTURE_NM}/ap-active" ]] && ! called "connection up uuid ${SUBMISSION} ifname" || return 1
    if [[ "$action" == stop ]]; then
      : >"${FIXTURE_JOBS}/stopping"
      ! run_hook ceralive-provision-connect.service ExecStopPost &&
        bash "${PROVISION}" stop >/dev/null && control_plane_on && [[ ! -e "${FIXTURE_JOBS}/restart" ]] &&
        pass 'withdrawal during drain cannot override stop' || fail 'withdrawal during stop'
    else
      ! run_hook ceralive-provision-connect.service ExecStopPost 'STUB_FAULT=fail|systemctl * restart ceralive-provision.service|1|1' &&
        [[ ! -e "${FIXTURE_JOBS}/restart" && -s "${FIXTURE_JOBS}/fault-count" ]] &&
        ! run_hook ceralive-provision-connect.service ExecStart &&
        run_hook ceralive-provision-connect.service ExecStopPost && run_restart >/dev/null && portal_on wlP2p33s0 &&
        pass 'withdrawal during drain survives refused recovery' || fail 'withdrawal during drain'
    fi
  done
}
