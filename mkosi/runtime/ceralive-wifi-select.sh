#!/bin/bash
# Read-only first-boot Wi-Fi selection. Lists emit ifname<TAB>ifindex<TAB>perm_mac.
# 0 = success (profile-radios may be empty); 3 = no AP candidate or unusable
# recheck or wlan0 still present; 1 = incomplete evidence or bad arguments.
set -uo pipefail
export LC_ALL=C
shopt -s nullglob dotglob

SYSFS_NET="${SYSFS_NET:-/sys/class/net}"
NMCLI="${NMCLI:-nmcli}"
UDEVADM="${UDEVADM:-udevadm}"
BUSCTL="${BUSCTL:-busctl}"
NM_SERVICE=org.freedesktop.NetworkManager
DEVICE_PATH_RE='^/org/freedesktop/NetworkManager/Devices/[0-9]+$'
MAC_RE='^([0-9a-f]{2}:){5}[0-9a-f]{2}$'
INDEX_RE='^[1-9][0-9]*$'
UUID_RE='^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'

declare -A nm_devices=() phys=()
owned_radio=''

error() { printf 'ceralive-wifi-select: %s\n' "$*" >&2; return 1; }
reject() { error "$*"; return 3; }
valid_ifname() { [[ "$1" =~ ^[^/:[:space:][:cntrl:]]{1,15}$ && "$1" != . && "$1" != .. ]]; }
radio_read_failure() {
  if [[ -d "${SYSFS_NET}" && -x "${SYSFS_NET}" && ! -e "${SYSFS_NET}/$1" && ! -L "${SYSFS_NET}/$1" ]]; then reject "$1: vanished"; return 3; fi
  error "$1: $2"
}

# Same representation for the initial roster and both sides of the late sample.
read_phys() {
  local -n snapshot="$1"
  local entry phy index
  [[ -d "${SYSFS_NET}" && -r "${SYSFS_NET}" && -x "${SYSFS_NET}" ]] || error "cannot read sysfs net inventory" || return 1
  snapshot=()
  for entry in "${SYSFS_NET}"/*; do
    [[ -e "${entry}/phy80211" || -L "${entry}/phy80211" ]] || continue
    phy="$(readlink -e -- "${entry}/phy80211" 2>/dev/null)" || error "${entry##*/}: cannot resolve PHY" || return 1
    if ! IFS= read -r index 2>/dev/null <"${entry}/ifindex" || [[ ! "${index}" =~ ${INDEX_RE} ]]; then index=''; fi
    snapshot+=(["${entry##*/}"]="${index}:${phy}")
  done
}

# nmcli --escape no still gets Device.Interface escaped by NetworkManager:
# '\\' represents one backslash and '\ooo' one control or invalid UTF-8 byte.
decode_ifname() {
  local wire="$1" octal byte
  REPLY=''
  while [[ "${wire}" == *\\* ]]; do
    REPLY+="${wire%%\\*}"
    wire="${wire#*\\}"
    if [[ "${wire}" == \\* ]]; then
      REPLY+="\\"
      wire="${wire:1}"
    else
      octal="${wire:0:3}"
      [[ "${octal}" =~ ^[0-3][0-7]{2}$ ]] &&
        (( 8#${octal} > 0 && (8#${octal} < 32 || 8#${octal} >= 127) )) || return 1
      printf -v byte '%b' "\\0${octal}"
      REPLY+="${byte}"
      wire="${wire:3}"
    fi
  done
  REPLY+="${wire}"
  [[ -n "${REPLY}" ]]
}

# One GENERAL record per device from the same libnm snapshot. Terse multiline
# has no outer escaping, and an unset scalar has an empty value, not "--".
read_nm() {
  local mode="$1" devices line key name path type ip REPLY uuid state fields
  local -a order=(DEVICE TYPE DBUS-PATH) record
  local -n inventory="$2"
  local -A seen_paths=()
  [[ "${mode}" == profile-radios ]] || order+=(IP-IFACE)
  [[ "${mode}" != late ]] || order+=(CON-UUID STATE)
  printf -v fields 'GENERAL.%s,' "${order[@]}"
  devices="$(LC_ALL=C.UTF-8 timeout -k 1s 2s "${NMCLI}" --mode multiline --terse --escape no \
    --fields "${fields%,}" device show 2>/dev/null)" || error "cannot read NetworkManager device inventory" || return 1
  [[ -n "${devices}" ]] || return 0
  while IFS= read -r line; do
    record=()
    for key in "${order[@]}"; do
      [[ "${line}" == "GENERAL.${key}:"* ]] || error "invalid NM ${mode} record (${key})" || return 1
      record+=("${line#*:}")
      IFS= read -r line || return 1
    done
    [[ -z "${line}" ]] || error "missing NM device record separator" || return 1
    type="${record[1]}" path="${record[2]}" ip='' uuid="${record[4]-}" state="${record[5]-0}"
    [[ "${type}" =~ ^[a-z0-9_-]+$ && "${path}" =~ ${DEVICE_PATH_RE} ]] &&
      decode_ifname "${record[0]}" || error "invalid NM device identity" || return 1
    name="${REPLY}"
    [[ -z "${inventory[$name]+x}${seen_paths[$path]+x}" ]] || error "ambiguous NM device identity" || return 1
    if [[ -n "${record[3]-}" ]]; then
      decode_ifname "${record[3]}" && valid_ifname "${REPLY}" || error "${name}: invalid IP interface" || return 1
      ip="${REPLY}"
    fi
    [[ "${state}" =~ ^(0|[1-9]0|1[012]0)(\ |$) && ( -z "${uuid}" || "${uuid,,}" =~ ${UUID_RE} ) ]] ||
      error "${name}: invalid active connection evidence" || return 1
    inventory["${name}"]="${path}:${type}:${ip}:${uuid,,}:${state%% *}"
    seen_paths["${path}"]=1
  done <<<"${devices}"$'\n'
}

device_property() {
  "${BUSCTL}" get-property "${NM_SERVICE}" "${nm_devices[$1]%%:*}" "${NM_SERVICE}.Device$2" "$3" 2>/dev/null
}

# The profile roster and the AP list have exactly the same physical admission.
physical_radio() {
  local iface="$1" device="${nm_devices[$1]-}" value mac_re='^s "([0-9A-Fa-f:]+)"$'
  valid_ifname "${iface}" &&
    [[ "${iface}" != clap-* && "${device#*:}" == wifi:* && -n "${phys[$iface]-}" ]] || return 3
  value="$(device_property "${iface}" '' Managed)" ||
    { radio_read_failure "${iface}" "cannot read managed state"; return "$?"; }
  [[ "${value}" != 'b false' ]] || return 3
  [[ "${value}" == 'b true' ]] || error "${iface}: invalid managed state" || return 1
  IFS= read -r radio_assign 2>/dev/null <"${SYSFS_NET}/${iface}/name_assign_type" ||
    { radio_read_failure "${iface}" "cannot read name assignment"; return "$?"; }
  [[ "${radio_assign}" =~ ^[0-4]$ ]] || error "${iface}: invalid name assignment" || return 1
  [[ "${radio_assign}" != [03] ]] || return 3
  radio_index="${phys[$iface]%%:*}"
  [[ -n "${radio_index}" ]] || error "${iface}: cannot read ifindex" || return 1
  if ! value="$(device_property "${iface}" .Wireless PermHwAddress)" || [[ ! "${value}" =~ ${mac_re} ]]; then
    radio_read_failure "${iface}" "cannot read permanent MAC"; return "$?"
  fi
  radio_mac="${BASH_REMATCH[1],,}"
  [[ "${radio_mac}" =~ ${MAC_RE} && "${radio_mac}" != 00:00:00:00:00:00 ]] ||
    error "${iface}: invalid permanent MAC"
}

verify_radio() {
  local iface="$1" assign sibling phy="${phys[$1]#*:}" earlier
  local -n kernel="$2"
  local observed="${kernel[$iface]-}"
  [[ -n "${observed}" && "${observed}" != :* ]] || { radio_read_failure "${iface}" "cannot reread kernel identity"; return "$?"; }
  IFS= read -r assign 2>/dev/null <"${SYSFS_NET}/${iface}/name_assign_type" ||
    { radio_read_failure "${iface}" "cannot reread radio identity"; return "$?"; }
  [[ "${assign}" =~ ^[0-4]$ ]] || error "${iface}: invalid name assignment" || return 1
  [[ "${observed}:${assign}" == "${phys[$iface]}:${radio_assign}" ]] ||
    { reject "${iface}: identity changed"; return 3; }
  if [[ $# == 3 ]]; then
    local -n prior="$3"
    for sibling in "${!prior[@]}" "${!kernel[@]}"; do
      earlier="${prior[$sibling]-}" observed="${kernel[$sibling]-}"
      [[ "${earlier#*:}" == "${phy}" || "${observed#*:}" == "${phy}" ]] || continue
      [[ "${earlier}" == "${observed}" && "${observed}" != :* ]] ||
        error "${iface}: PHY membership changed or unreadable" || return 1
    done
  fi
  [[ "${radio_assign}" == 4 ]] || return 0
  for sibling in "${!kernel[@]}"; do
    [[ "${sibling}" != clap-* && "${kernel[$sibling]#*:}" == "${phy}" ]] || continue
    [[ "${kernel[$sibling]}" != :* ]] || error "${sibling}: cannot read ifindex" || return 1
    (( ${kernel[$sibling]%%:*} >= radio_index )) || return 3
  done
}

phy_idle() {
  local iface="$1" target="${phys[$1]#*:}" name path type ip uuid state old nominal backing
  local -A before=() after=() occupancy=()
  read_phys before && verify_radio "${iface}" before || return "$?"
  read_nm late occupancy || { radio_read_failure "${iface}" "cannot read active connections"; return "$?"; }
  read_phys after || { radio_read_failure "${iface}" "cannot reread PHY membership"; return "$?"; }
  verify_radio "${iface}" after before || return "$?"
  for name in "${!nm_devices[@]}"; do
    old="${nm_devices[$name]#*:}"
    case "${old}" in wifi:?*::0|wifi-p2p:?*::0) ;; *) [[ -n "${before[$name]-}" ]] || continue ;; esac
    [[ -n "${occupancy[$name]-}" ]] || error "${name}: cannot read active connection from occupancy snapshot" || return 1
  done
  for name in "${!occupancy[@]}"; do
    IFS=: read -r path type ip uuid state <<<"${occupancy[$name]}"
    old="${nm_devices[$name]-}"
    nominal="${before[$name]-}" backing=''
    if [[ "${nominal#*:}" == "${target}" || -n "${uuid}" || "${old#*:}" == @(wifi|wifi-p2p):?*::0 ]]; then
      [[ -z "${old}" || "${old}" == "${path}:${type}:"* ]] || error "${name}: NetworkManager object changed" || return 1
    fi
    [[ -n "${uuid}" || "${type}" == @(wifi|wifi-p2p) ]] || continue
    [[ -n "${uuid}" ]] || (( state == 0 || (state >= 40 && state <= 110) )) || continue
    [[ "${nominal}" == "${after[$name]-}" && "${nominal}" != :* ]] ||
      error "${name}: unresolved or changed nominal identity" || return 1
    if [[ -n "${ip}" ]]; then
      backing="${before[$ip]-}"
      [[ "${backing}" == "${after[$ip]-}" && "${backing}" != :* ]] ||
        error "${name}: unresolved or changed backing identity" || return 1
    fi
    if [[ "${type}" == wifi && -z "${ip}" ]] && (( state >= 40 && state <= 70 )); then
      # NM intentionally hides IpInterface during association. Never substitute it for ownership.
      [[ -n "${nominal}" && "${nominal}" == "${phys[$name]-}" &&
         ( "${old}" == "${path}:wifi:::0" || "${old}" == "${path}:wifi:${name}::0" ) ]] ||
        error "${name}: unresolved or changed associating Wi-Fi identity" || return 1
    elif [[ "${type}" == @(wifi|wifi-p2p) ]]; then
      [[ -n "${backing}" && ( "${old}" == "${path}:${type}:${ip}::0" ||
         ( "${type}:${ip}" == "wifi:${name}" && "${old}" == "${path}:wifi:::0" ) ) ]] ||
        error "${name}: unresolved or changed active IP interface" || return 1
    fi
    [[ -z "${uuid}" || "${name}" != "${iface}" || "${ip}" != "${iface}" ||
       "${iface}:${radio_index}:${radio_mac}:${uuid}" != "${owned_radio}" ]] || continue
    if [[ "${backing#*:}" == "${target}" ]]; then reject "${iface}: busy on ${ip}"; return 3; fi
    if [[ "${nominal#*:}" == "${target}" ]]; then reject "${iface}: busy on ${name}"; return 3; fi
  done
}

ap_capable() {
  local iface="$1" value caps
  value="$(device_property "${iface}" .Wireless WirelessCapabilities)" ||
    { radio_read_failure "${iface}" "cannot read AP capability"; return "$?"; }
  if [[ ! "${value}" =~ ^u\ (0|[1-9][0-9]{0,9})$ ]] || (( BASH_REMATCH[1] > 4294967295 )); then
    error "${iface}: invalid wireless capabilities"; return 1
  fi
  caps="${BASH_REMATCH[1]}"
  # NMDeviceWifiCapabilities: AP, FREQ_VALID, FREQ_2GHZ.
  (( caps & 0x40 && (!(caps & 0x100) || caps & 0x200) )) || return 3
}

ap_order_key() {
  local properties property bus='' path='' usb=0
  properties="$("${UDEVADM}" info --query=property --path="${SYSFS_NET}/$1" 2>/dev/null)" ||
    { radio_read_failure "$1" "cannot read udev properties"; return "$?"; }
  while IFS= read -r property; do
    case "${property}" in
      ID_BUS=*) bus="${property#ID_BUS=}" ;;
      ID_PATH=*) path="${property#ID_PATH=}" ;;
    esac
  done <<<"${properties}"
  [[ "${bus}" == usb || "${path}" == *-usb-* || "${path}" == usb-* ]] && usb=1
  [[ "${path}" != *$'\t'* ]] || { error "$1: invalid ID_PATH"; return 1; }
  printf '%s\t%s' "${usb}" "${path}"
}

list_radios() {
  local mode="$1" iface rc key=''
  local -a rows=()
  local -A current=()
  # Buffer until all reads succeed: a failed inventory is not a partial roster.
  for iface in "${!phys[@]}"; do
    rc=0
    physical_radio "${iface}" || rc=$?
    if (( rc == 3 )); then continue; elif (( rc != 0 )); then return "${rc}"; fi
    if [[ "${mode}" == ap-radios ]]; then
      ap_capable "${iface}" && phy_idle "${iface}" && key="$(ap_order_key "${iface}")" || rc=$?
    elif ! read_phys current; then return 1
    elif [[ -n "${current[$iface]-}" ]]; then verify_radio "${iface}" current || rc=$?
    else rc=3; fi
    if (( rc == 3 )); then continue; elif (( rc != 0 )); then return "${rc}"; fi
    rows+=("${key:+${key}$'\t'}${iface}"$'\t'"${radio_index}"$'\t'"${radio_mac}")
  done
  if (( ${#rows[@]} == 0 )); then [[ "${mode}" == profile-radios ]] || reject "no AP-capable Wi-Fi radio"; return "$?"; fi
  if [[ "${mode}" == profile-radios ]]; then printf '%s\n' "${rows[@]}" | sort -t $'\t' -k1,1; return "$?"; fi
  printf '%s\n' "${rows[@]}" | sort -t $'\t' -k1,1 -k2,2 -k3,3 | cut -f3-
}

main() {
  local mode="${1:-}" rc=0
  (( $# )) && shift
  case "${mode}:$#" in
    profile-radios:0|ap-radios:0) ;;
    wlan0-absent:0)
      read_phys phys && read_nm profile-radios nm_devices && list_radios profile-radios >/dev/null || return 1
      [[ -d "${SYSFS_NET}" && -r "${SYSFS_NET}" && -x "${SYSFS_NET}" ]] || return 1
      [[ ! -e "${SYSFS_NET}/wlan0" && ! -L "${SYSFS_NET}/wlan0" ]] && return 0
      return 3 ;;
    ap-radios:4|check-radio:3|check-radio:4)
      if ! valid_ifname "$1" || [[ ! "$2" =~ ${INDEX_RE} || ! "${3,,}" =~ ${MAC_RE} ]]; then
        error "invalid radio identity"; return 1
      fi
      if (( $# == 4 )); then
        [[ "${4,,}" =~ ${UUID_RE} ]] || { error "invalid owned AP UUID"; return 1; }
        # The caller vouches for current-boot ownership; the selector verifies
        # that this exact ifname, ifindex, MAC and active UUID still coincide.
        owned_radio="$1:$2:${3,,}:${4,,}"
      fi ;;
    *) error "usage: ceralive-wifi-select profile-radios | wlan0-absent | ap-radios [iface ifindex perm_mac ap_uuid] | check-radio iface ifindex perm_mac [ap_uuid]"
       return 1 ;;
  esac
  read_phys phys && read_nm "${mode}" nm_devices || return 1
  [[ "${mode}" == check-radio ]] || { list_radios "${mode}"; return "$?"; }
  physical_radio "$1" || rc=$?
  if (( rc == 3 )); then reject "$1: no eligible radio"; return 3; fi
  (( rc == 0 )) || return "${rc}"
  [[ "${radio_index}" == "$2" && "${radio_mac}" == "${3,,}" ]] || { reject "$1: identity changed"; return 3; }
  # The coherent occupancy sample is the final NM read, not a reservation.
  phy_idle "$1"
}

main "$@"
