# shellcheck shell=bash
# Fixture builder and real CLI assertions for wifi-select.test.sh.
SELECT="${HERE}/../mkosi/runtime/ceralive-wifi-select.sh"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/wifi-select.XXXXXX")" || exit 1
trap 'rm -rf "${SANDBOX}"' EXIT
export FIXTURE="${SANDBOX}/fixture" SYSFS_NET="${SANDBOX}/net"
export NMCLI="${SANDBOX}/nmcli" UDEVADM="${SANDBOX}/udevadm" BUSCTL="${SANDBOX}/busctl"
export UNEXPECTED="${SANDBOX}/unexpected"

cp "${HERE}/lib/wifi-select-cli.sh" "${SANDBOX}/stub" && chmod +x "${SANDBOX}/stub" || exit 1
for tool in "${NMCLI}" "${UDEVADM}" "${BUSCTL}"; do ln -s stub "${tool}" || exit 1; done
# An ignored seam cannot reach a live host utility.
for tool in bash cat cut ln mkdir readlink rm sort timeout; do
  ln -s "$(command -v "${tool}")" "${SANDBOX}/${tool}" || exit 1
done

new_case() {
  rm -rf "${FIXTURE}" "${SYSFS_NET}" "${SANDBOX}/phy" &&
    mkdir -p "${FIXTURE}" "${SYSFS_NET}" "${SANDBOX}/phy" &&
    : >"${FIXTURE}/devices" || exit 1
}

nm_device() {
  local name="$1" index="$2" type="$3"
  mkdir -p "${FIXTURE}/${name}"
  printf '%s:%s\n' "${name}" "${type}" >>"${FIXTURE}/devices"
  prop "${name}" object "o \"/org/freedesktop/NetworkManager/Devices/${index}\""
  printf '%s\n' "${name}" >"${FIXTURE}/name.${index}"
  prop "${name}" GENERAL.CON-UUID --
}

kernel_netdev() {
  local name="$1" index="$2" assign="$3" phy="$4"
  mkdir -p "${SYSFS_NET}/${name}"
  printf '%s\n' "${index}" >"${SYSFS_NET}/${name}/ifindex"
  printf '%s\n' "${assign}" >"${SYSFS_NET}/${name}/name_assign_type"
  if [[ "${phy}" != - ]]; then
    mkdir -p "${SANDBOX}/phy/${phy}"
    ln -s "${SANDBOX}/phy/${phy}" "${SYSFS_NET}/${name}/phy80211"
    printf '00:00:00:00:10:00\n' >"${SANDBOX}/phy/${phy}/macaddress"
  fi
  printf '00:00:00:00:20:00\n' >"${SYSFS_NET}/${name}/address"
}

netdev() {
  local name="$1" index="$2" mac
  kernel_netdev "$@"
  nm_device "${name}" "${index}" wifi
  printf -v mac '02:AB:00:00:00:%02X' "${index}"
  printf 's "%s"\n' "${mac}" >"${FIXTURE}/mac.${index}"
  prop "${name}" GENERAL.NM-MANAGED yes
  prop "${name}" WIFI-PROPERTIES.AP yes
  prop "${name}" WIFI-PROPERTIES.2GHZ yes
  prop "${name}" udev "ID_PATH=platform-${name}"
}

prop() { printf '%s\n' "$3" >"${FIXTURE}/${1}/${2}"; }

expect() {
  local label="$1" status="$2" rows="$3" diagnostic="$4" actual rc=0
  shift 4
  : >"${UNEXPECTED}" || exit 1
  actual="$(PATH="${SANDBOX}" bash "${SELECT}" "$@" 2>"${SANDBOX}/stderr")" || rc=$?
  if [[ "${rc}" != "${status}" || "${actual}" != "${rows}" || -s "${UNEXPECTED}" ]] ||
      { [[ -n "${diagnostic}" && "${diagnostic}" != - ]] && ! grep -Fq -- "${diagnostic}" "${SANDBOX}/stderr"; } ||
      [[ -z "${diagnostic}" && -s "${SANDBOX}/stderr" ]]; then
    bad "${label}: expected status ${status}, got ${rc}"
    diff -u <(printf '%s\n' "${rows}") <(printf '%s\n' "${actual}") >&2 || true
    printf 'Expected stderr to contain %q; observed:\n' "${diagnostic}" >&2
    cat "${SANDBOX}/stderr" "${UNEXPECTED}" >&2
  else
    ok "${label} (rc=${rc})"
    if [[ -n "${diagnostic}" ]]; then cat "${SANDBOX}/stderr"; fi
  fi
}
