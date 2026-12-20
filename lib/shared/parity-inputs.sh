# shellcheck shell=bash
# The rootfs input contract for parity and its LIVE collector. A trailing
# slash in the required list marks a directory.

# shellcheck source=lib/shared/modem-support-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/modem-support-lib.sh"

PARITY_NETWORK=/etc/systemd/network
PARITY_STATUS=/var/lib/dpkg/status
PARITY_INFO=/var/lib/dpkg/info
PARITY_UNIT=/etc/systemd/system/ceralive.service
PARITY_WANTS=/etc/systemd/system/multi-user.target.wants
PARITY_UDEV="/${MODEM_SUPPORT_UDEV_ADMIN_DIR}"
PARITY_HARDWARE_RULE="${PARITY_UDEV}/99-ceralive-hardware.rules"
PARITY_APT=/etc/apt/sources.list.d
PARITY_RT_TABLES=/etc/iproute2/rt_tables
PARITY_DHCP_HOOK=/etc/dhcp/dhclient-exit-hooks.d/srtla-source-routing
PARITY_NM_HOOK=/etc/NetworkManager/dispatcher.d/90-srtla-wifi-routing
PARITY_MODEM_LEDGER="${MODEM_SUPPORT_LEDGER:-$(dirname "${BASH_SOURCE[0]}")/../../manifests/modem-support-ownership.txt}"
parity_required_paths() {
  printf '%s\n' /etc/passwd /etc/group /usr/bin/sudo \
    /etc/systemd/system/ /usr/lib/systemd/system/ \
    "${PARITY_NETWORK}/" "${PARITY_UDEV}/" "${PARITY_APT}/" \
    "${PARITY_STATUS}" "${PARITY_INFO}/"
}

parity_has_board_manifest() {
  [[ -f "$1" && -r "$1" ]]
}

parity_has_required_input() {
  local path="$1" entry="${PARITY_INPUT[${1%/}]:-}"
  case "${path}" in
    */) [[ -d "${entry}" && -r "${entry}" && -x "${entry}" ]] ;;
    # Inspect sudo's stored mode; X_OK on a noexec verifier mount is false.
    /usr/bin/sudo) [[ -f "${entry}" ]] ;;
    *) [[ -f "${entry}" && -r "${entry}" ]] ;;
  esac
}

# Each ledger asset may legitimately be absent, but omitting it from the
# probe would also hide a present asset with incorrect ownership.
parity_optional_paths() {
  printf '%s\n' "${PARITY_RT_TABLES}" "${PARITY_DHCP_HOOK}" "${PARITY_NM_HOOK}" \
    "${PARITY_UNIT}" "${PARITY_APT}/armbian.sources" "${MODEM_SUPPORT_UDEV_PACKAGED_DIRS[@]/#//}"
  modem_support_ledger_rows "${PARITY_MODEM_LEDGER}" | cut -f2
}

# Resolve components before consulting their children; lexical normalization
# before following a link would get link/.. wrong. Absolute link targets are
# anchored at the image root, relative ones at the link's physical parent.
# Missing/dangling paths are absent, but loops, attempts to climb above /
# and unreadable traversals fail closed. No host path is ever a link target.
# Record the physical links AND the resolved node for LIVE, without
# recursively following links or changing bytes, basenames or stored modes.
parity_probe_input() {
  local logical="$1" rest="${1#/}" prefix='' part node target links=0
  if [[ "${rest}" == */ ]]; then rest+='.'; fi
  while [[ -n "${rest}" ]]; do
    part="${rest%%/*}"
    if [[ "${rest}" == */* ]]; then rest="${rest#*/}"; else rest=''; fi
    case "${part}" in
      ''|.) continue ;;
      ..)
        if [[ -z "${prefix}" ]]; then
          printf 'parity input escapes rootfs: %q\n' "${logical}" >&2
          return 1
        fi
        prefix="${prefix%/*}"
        continue ;;
    esac
    node="${prefix}/${part}"
    if [[ -L "${PARITY_ROOT}${node}" ]]; then
      PARITY_NODES["${node}"]=1
      if (( ++links > 40 )); then
        printf 'parity input symlink loop or excessive chain: %q\n' "${logical}" >&2
        return 1
      fi
      IFS= read -r -d '' target < <(readlink -z -- "${PARITY_ROOT}${node}") || return 1
      if [[ "${target}" == /* ]]; then prefix=''; fi
      if [[ "${target}" == */ ]]; then target+='.'; fi
      rest="${target}${rest:+/${rest}}"
      continue
    fi
    if [[ ! -e "${PARITY_ROOT}${node}" ]]; then return 0; fi
    if [[ -n "${rest}" ]]; then
      if [[ ! -d "${PARITY_ROOT}${node}" ]]; then return 0; fi
      if [[ ! -x "${PARITY_ROOT}${node}" ]]; then
        printf 'parity input parent not searchable: %q\n' "${node}" >&2
        return 1
      fi
      # Also retain traversed directories that `..` can remove from the result.
      PARITY_NODES["${node}"]=1
    fi
    prefix="${node}"
  done
  PARITY_INPUT["${logical}"]="${PARITY_ROOT}${prefix:-/}"
  if [[ -n "${prefix}" ]]; then PARITY_NODES["${prefix}"]=1; fi
}

parity_read_inventory() {
  local destination="$1" restore=0 rc=0
  shift
  # A fast process substitution can be reaped before Bash registers it for
  # wait. Use a foreground pipeline and keep mapfile in this shell. LIVE's
  # bash -s does not inherit the caller's pipefail setting.
  local -
  set +m
  set -o pipefail
  shopt -q lastpipe || restore=1
  shopt -s lastpipe
  "$@" | mapfile -d '' -t "${destination}" || rc=$?
  if (( restore )); then shopt -u lastpipe; fi
  return "${rc}"
}

# Both direct and LIVE use this inventory, including content inputs selected
# by a directory listing and the target selected by ceralive.service.
parity_prepare_inputs() {
  local path dir entry
  local -a dpkg_entries=()
  PARITY_ROOT="${1%/}"
  declare -gA PARITY_INPUT=() PARITY_NODES=()
  PARITY_UDEV_ADMIN_FILES=()
  PARITY_DPKG_LISTS=()
  PARITY_EXECSTART=''
  while IFS= read -r path; do
    [[ -n "${path}" ]] || continue
    if [[ "${path}" != /* ]]; then
      printf 'parity input is not absolute: %q\n' "${path}" >&2
      return 1
    fi
    parity_probe_input "${path%/}" || return 1
  done <<<"${PARITY_PROBES}"

  for path in "${PARITY_NETWORK}" /etc/systemd/system /usr/lib/systemd/system "${PARITY_UDEV}"; do
    if [[ "${PARITY_INPUT[${path}]:-}" == "${PARITY_ROOT}/" ]]; then
      printf 'parity directory cannot alias the entire rootfs: %q\n' "${path}" >&2
      return 1
    fi
  done
  dir="${PARITY_INPUT[${PARITY_INFO}]:-}"
  if [[ -d "${dir}" && -r "${dir}" && -x "${dir}" ]]; then
    if ! parity_read_inventory dpkg_entries find "${dir}" -mindepth 1 -maxdepth 1 -name '*.list' -print0; then
      printf 'cannot enumerate dpkg file lists: %q\n' "${dir}" >&2
      return 1
    fi
    for entry in "${dpkg_entries[@]}"; do
      path="${PARITY_INFO}/${entry##*/}"
      parity_probe_input "${path}" || return 1
      if [[ ! -f "${PARITY_INPUT[${path}]:-}" || ! -r "${PARITY_INPUT[${path}]}" ]]; then
        printf 'dpkg list is not a readable regular file: %q\n' "${path}" >&2
        return 1
      fi
      PARITY_DPKG_LISTS+=("${path}")
    done
  fi
  dir="${PARITY_INPUT[${PARITY_UDEV}]:-}"
  if [[ -d "${dir}" && -r "${dir}" && -x "${dir}" ]]; then
    if ! parity_read_inventory PARITY_UDEV_ADMIN_FILES udev_shadow_admin_files "${dir}"; then
      printf 'cannot enumerate admin udev rules: %q\n' "${dir}" >&2
      return 1
    fi
    for entry in "${PARITY_UDEV_ADMIN_FILES[@]}"; do
      for path in "${MODEM_SUPPORT_UDEV_PACKAGED_DIRS[@]}"; do
        parity_probe_input "/${path}/${entry##*/}" || return 1
      done
    done
  fi
  entry="${PARITY_INPUT[${PARITY_UNIT}]:-}"
  if [[ -n "${entry}" ]]; then
    if [[ ! -f "${entry}" || ! -r "${entry}" ]]; then
      printf 'ceralive.service is not a readable regular file\n' >&2
      return 1
    fi
    PARITY_EXECSTART="$(awk '/^ExecStart=/ { sub(/^ExecStart=/, ""); print $1; exit }' "${entry}")" || return 1
    if [[ "${PARITY_EXECSTART}" == /* ]]; then
      parity_probe_input "${PARITY_EXECSTART}" || return 1
    fi
    parity_probe_input "${PARITY_WANTS}" || return 1
    dir="${PARITY_INPUT[${PARITY_WANTS}]:-}"
    if [[ -n "${dir}" && -L "${dir}/ceralive.service" ]]; then
      PARITY_NODES["${dir#"${PARITY_ROOT}"}/ceralive.service"]=1
    fi
  fi
}

parity_probe_list() {
  parity_required_paths
  printf '%s\n' "${PARITY_HARDWARE_RULE}" "${PARITY_APT}/debian.sources" "${PARITY_APT}/ceralive.sources"
  parity_optional_paths
}

# The scanners keep the logical ledger/list/rule name but read its backing path.
parity_input_path() {
  resolved="${PARITY_INPUT[$1]:-}"
}

parity_transfer_list() (
  local logical path
  for path in "${!PARITY_NODES[@]}"; do printf '%s\0' "${path#/}"; done
  # Raw directory inventories are needed for naming, enablement and STATIC's
  # udev quirk scan. find -P never follows links found inside these directories.
  cd -- "${PARITY_ROOT:-/}" || return 1
  for logical in "${PARITY_NETWORK}" /etc/systemd/system /usr/lib/systemd/system "${PARITY_UDEV}"; do
    path="${PARITY_INPUT[${logical}]:-}"
    if [[ -d "${path}" ]]; then
      find ".${path#"${PARITY_ROOT}"}" -mindepth 1 -print0 || return 1
    fi
  done
)

# Send the same resolver and NUL-delimited path plan over SSH. This uses the
# image's existing Bash/coreutils and does not require Python on the device.
parity_remote_plan() {
  declare -p PARITY_PROBES PARITY_INFO PARITY_UNIT PARITY_WANTS PARITY_UDEV PARITY_NETWORK MODEM_SUPPORT_UDEV_PACKAGED_DIRS
  declare -f udev_shadow_admin_files parity_probe_input parity_read_inventory parity_prepare_inputs parity_transfer_list
  printf '%s\n' 'parity_prepare_inputs "${1:-/}" && parity_transfer_list'
}
