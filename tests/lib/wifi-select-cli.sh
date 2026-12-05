#!/usr/bin/env bash
# NetworkManager/udev facade for the selector fixture and predecessor control.
set -eu
tool="${0##*/}"

unexpected() {
  { printf '%s' "${tool}"; printf ' <%s>' "$@"; printf '\n'; } >>"${UNEXPECTED}"
  exit 90
}

hotplug() {
  mkdir -p "${SYSFS_NET}/$1"
  ln -sfn "../../phy/${3:-shared}" "${SYSFS_NET}/$1/phy80211"
  printf '%s\n' "$2" >"${SYSFS_NET}/$1/ifindex"
}

managed_effects() {
  [[ ! -e "${FIXTURE}/$1/insert-lower" ]] || hotplug lower 5
  if [[ -e "${FIXTURE}/$1/vanish" ]]; then
    rm -rf "${SYSFS_NET:?}/$1"
    exit 1
  fi
}

busctl_stub() {
  if [[ "${1:-}" == -- ]]; then
    shift
  else
    for arg; do [[ "${arg}" != -* ]] || exit 64; done
  fi
  if [[ "$1" == call && "${5:-}" == GetDeviceByIpIface && "${6:-}" == s && $# == 7 ]]; then
    cat "${FIXTURE}/${7}/object"; exit
  fi
  [[ "$1" == get-property && $# == 5 && "$3" == /org/freedesktop/NetworkManager/Devices/* ]] || unexpected "$@"
  local index="${3##*/}" name ap band cap=0 managed
  case "$4:$5" in
    org.freedesktop.NetworkManager.Device.Wireless:PermHwAddress)
      name="$(<"${FIXTURE}/name.${index}")"
      printf '%s\n' "${name}" >"${FIXTURE}/sample-candidate"
      cat "${FIXTURE}/mac.${index}"; exit ;;
    org.freedesktop.NetworkManager.Device:Managed)
      name="$(<"${FIXTURE}/name.${index}")"
      managed_effects "${name}"
      managed="$(cat "${FIXTURE}/${name}/GENERAL.NM-MANAGED")"
      case "${managed}" in
        yes) echo 'b true' ;; no) echo 'b false' ;; *) echo 's "yes"' ;;
      esac ;;
    org.freedesktop.NetworkManager.Device.Wireless:WirelessCapabilities)
      name="$(<"${FIXTURE}/name.${index}")"
      if [[ -f "${FIXTURE}/${name}/wire-capability" ]]; then cat "${FIXTURE}/${name}/wire-capability"; exit; fi
      ap="$(cat "${FIXTURE}/${name}/WIFI-PROPERTIES.AP")"
      band="$(cat "${FIXTURE}/${name}/WIFI-PROPERTIES.2GHZ")"
      [[ "${ap}" != yes ]] || (( cap |= 0x40 ))
      case "${band}" in yes) (( cap |= 0x300 )) ;; no) (( cap |= 0x500 )) ;; esac
      printf 'u %s\n' "${cap}" ;;
    *) unexpected "$@" ;;
  esac
  exit
}

sample_candidate_effect() {
  [[ -f "${FIXTURE}/sample-candidate" ]] || return 0
  local candidate effect
  candidate="$(<"${FIXTURE}/sample-candidate")"
  rm "${FIXTURE}/sample-candidate"
  [[ -f "${FIXTURE}/${candidate}/sample-effect" ]] || return 0
  effect="$(<"${FIXTURE}/${candidate}/sample-effect")"
  case "${effect}" in
    unplug) rm -r "${SYSFS_NET:?}/${candidate:?}" ;;
    replace) printf '22\n' >"${SYSFS_NET}/${candidate}/ifindex" ;;
    no-phy) rm "${SYSFS_NET}/${candidate}/phy80211" ;;
    broken-phy) ln -sfn ../../phy/not-present "${SYSFS_NET}/${candidate}/phy80211" ;;
    ifindex|name_assign_type) rm "${SYSFS_NET}/${candidate}/${effect}" ;;
    bad-assignment) printf 'invalid\n' >"${SYSFS_NET}/${candidate}/name_assign_type" ;;
    *) unexpected "${effect}" ;;
  esac
}

device_dump() {
  local fields="$1" escape="$2" mode="$3" row dev type wire object value col target active ip uuid state late=no printed=no
  local -a cols out
  fields="${fields//GENERAL./}"
  [[ ",${fields}," != *,CON-UUID,* ]] || late=yes
  if [[ "${late}" == no ]]; then
    [[ ! -e "${FIXTURE}/insert-during-inventory" ]] || hotplug clap-late 33
  else
    [[ ! -e "${FIXTURE}/occupancy.fail" ]] || exit 1
    sample_candidate_effect
    if [[ -e "${FIXTURE}/activate-at-sample" ]]; then
      IFS=: read -r target active <"${FIXTURE}/activate-at-sample"
      printf '%s\n' "${active}" >"${FIXTURE}/${target}/GENERAL.CON-UUID"
    fi
    [[ ! -e "${FIXTURE}/insert-during-sample" ]] || hotplug clap-late 33
    if [[ -f "${FIXTURE}/netdev-at-sample" ]]; then
      read -r target ip value <"${FIXTURE}/netdev-at-sample"
      hotplug "${target}" "${ip}" "${value}"
    fi
  fi
  IFS=, read -ra cols <<<"${fields}"
  while IFS= read -r row; do
    dev="${row%:*}" type="${row##*:}" out=()
    wire="${dev//\\/\\\\}"
    [[ ! -f "${FIXTURE}/${dev}/wire" ]] || wire="$(<"${FIXTURE}/${dev}/wire")"
    if [[ "${late}" == yes && ! -f "${FIXTURE}/${dev}/GENERAL.CON-UUID" ]]; then continue; fi
    if [[ "${mode}" == multiline && "${printed}" == yes ]]; then printf '\n'; fi
    printed=yes
    uuid=''
    [[ ! -f "${FIXTURE}/${dev}/GENERAL.CON-UUID" ]] || uuid="$(<"${FIXTURE}/${dev}/GENERAL.CON-UUID")"
    state='30 (disconnected)'
    [[ -z "${uuid}" || "${uuid}" == -- ]] || state='100 (connected)'
    [[ ! -f "${FIXTURE}/${dev}/STATE" ]] || state="$(<"${FIXTURE}/${dev}/STATE")"
    for col in "${cols[@]}"; do
      case "${col}" in
        DEVICE) value="${wire}" ;;
        TYPE) value="${type}" ;;
        DBUS-PATH)
          object="$(<"${FIXTURE}/${dev}/object")"; value="${object#o \"}"; value="${value%\"}"
          if [[ "${late}" == yes && -f "${FIXTURE}/${dev}/replacement" ]]; then
            value="$(<"${FIXTURE}/${dev}/replacement")"
          fi ;;
        CON-UUID) value="${uuid}"; [[ "${mode}:${uuid}" != multiline:-- ]] || value='' ;;
        IP-IFACE)
          [[ ! -e "${FIXTURE}/${dev}/omit-ip-iface" ]] || continue
          ip=''
          # NM only publishes IpInterface for unmanaged (10) and states 80–110.
          case "${state%% *}" in
            10|80|90|100|110)
              [[ "${type}" == wifi-p2p || ! -d "${SYSFS_NET}/${dev}" ]] || ip="${dev}"
              [[ ! -f "${FIXTURE}/${dev}/IP-IFACE" ]] || ip="$(<"${FIXTURE}/${dev}/IP-IFACE")" ;;
          esac
          if [[ "${late}" == yes && -f "${FIXTURE}/${dev}/late-ip-iface" ]]; then
            ip="$(<"${FIXTURE}/${dev}/late-ip-iface")"
          fi
          value="${ip//\\/\\\\}"
          [[ -n "${ip}" && "${ip}" == "${dev}" ]] && value="${wire}"
          [[ ! -f "${FIXTURE}/${dev}/wire-ip-iface" ]] || value="$(<"${FIXTURE}/${dev}/wire-ip-iface")" ;;
        STATE) value="${state}" ;;
        *) unexpected "${fields}" ;;
      esac
      if [[ "${mode}" == multiline ]]; then
        printf 'GENERAL.%s:%s\n' "${col}" "${value}"
      else
        if [[ "${escape}" == yes ]]; then value="${value//\\/\\\\}"; value="${value//:/\\:}"; fi
        out+=("${value}")
      fi
    done
    if [[ "${mode}" != multiline ]]; then (IFS=:; printf '%s\n' "${out[*]}"); fi
  done <"${FIXTURE}/devices"
  [[ ! -e "${FIXTURE}/devices.fail" ]]; exit
}

nmcli_stub() {
  local fields='' escape=yes mode=tabular
  while (( $# )); do
    case "$1" in
      -t|--terse) shift ;;
      --escape|-e) escape="$2"; shift 2 ;;
      --mode|-m) mode="$2"; shift 2 ;;
      -f|--fields|-g|--get-values) fields="$2"; shift 2 ;;
      *) break ;;
    esac
  done
  if [[ "${1:-}" == device && $# == 2 &&
      ( "$2" == status || ( "$2" == show && "${mode}" == multiline ) ) ]]; then
    device_dump "${fields}" "${escape}" "${mode}"
  fi
  [[ "${1:-}" == device && "${2:-}" == show && $# == 3 ]] || unexpected "$@"
  # The dispatcher recognizes help before get_device compares the escaped name.
  case "$3" in help|hel|he|h|-help|--help) echo 'Usage: nmcli device show [ifname]'; exit 0 ;; esac
  [[ "$3" != *\\* ]] || exit 10
  [[ "${fields}" != GENERAL.NM-MANAGED ]] || managed_effects "$3"
  cat "${FIXTURE}/${3}/${fields}"; exit
}

case "${tool}" in
  busctl) busctl_stub "$@" ;;
  nmcli) nmcli_stub "$@" ;;
  udevadm)
    if [[ "${1:-}" == info && "$2" == --query=property && "$3" == --path=* && $# == 3 ]]; then
      cat "${FIXTURE}/${3##*/}/udev"; exit
    fi ;;
esac
unexpected "$@"
