# shellcheck shell=bash
COMMON_SH="${PIPELINE_DIR}/lib/common.sh"
# shellcheck source=tests/manifest-helpers.bash
source "${HERE}/manifest-helpers.bash"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

root="${WORK}/root"
network="${root}/etc/systemd/network"
board=rock-5b-plus
manifest="${PIPELINE_DIR}/manifests/boards/${board}.yaml"
legacy="${network}/10-ceralive-wlan0.link"
usb="${network}/73-usb-net-by-mac.link.d/10-ceralive-keep.conf"
eth="${network}/10-ceralive-eth0.link"
make_parity_rootfs "${root}"
printf 'Package: libsrt1.5-ceralive\nStatus: install ok installed\n\n' >>"${root}/var/lib/dpkg/status"
rm -f "${legacy}" # Clean-tree case must be clean even on the old writer/fixture.
mkdir -p "$(dirname "${usb}")"
printf '[Link]\nNamePolicy=keep mac\n' >"${usb}"
write_eth() {
  printf '[Match]\nPath=platform-fe190000.pcie-pci-0004:41:00.0 platform-*.pcie-pci-0004:41:00.0\n\n[Link]\nName=eth0\n' >"${eth}"
}
write_eth

gate=("${PIPELINE_DIR}/lib/parity-check.sh" "${root}" "${manifest}")
passed=0 failed=0
expect() {
  local label="$1" wanted="$2" message="$3" out rc=0 forbidden=''
  shift 3
  if [[ "$1" == --without ]]; then
    forbidden="$2"
    shift 2
  fi
  out="$("$@" 2>&1)" || rc=$?
  if [[ "${rc}" == "${wanted}" && "${out}" == *"${message}"* &&
      ( -z "${forbidden}" || "${out}" != *"${forbidden}"* ) ]]; then
    printf 'PASS %s (rc=%s): %s\n' "${label}" "${rc}" "${message}"
    passed=$((passed + 1))
  else
    printf 'FAIL %s: expected rc=%s and %s, got rc=%s\n%s\n' "${label}" "${wanted}" "${message}" "${rc}" "${out}"
    failed=$((failed + 1))
  fi
}

write_legacy() {
  local slot_match='Path=platform-fe170000.pcie-pci-0002:21:00.0 platform-*.pcie-pci-0002:21:00.0'
  printf '[Match]\n%s\n\n[Link]\nNamePolicy=keep\nName=wlan0\n' "${1:-${slot_match}}" >"${legacy}"
}
status="${root}/var/lib/dpkg/status"

parity_test_summary() {
  printf '%s: %s pass / %s fail\n' "$1" "${passed}" "${failed}"
  (( failed == 0 ))
}

prepare_parity_smoke_fixture() {
  rm -f "${legacy}"
  mkdir -p "${WORK}/bin" "${root}/opt/ceralive" "${root}/etc/systemd/system/multi-user.target.wants" \
    "${root}/usr/lib/udev/rules.d" "${root}/usr/lib/systemd/system" "${root}/var/lib/dpkg/info"
  printf '[Service]\nExecStart=/opt/ceralive/app\n' >"${root}/etc/systemd/system/ceralive.service"
  ln -s ../ceralive.service "${root}/etc/systemd/system/multi-user.target.wants/ceralive.service"
  printf '#!/bin/sh\n' >"${root}/opt/ceralive/app"
  chmod 0755 "${root}/opt/ceralive/app"
  modem_rule="$(awk '$1=="ceralive-modem-support" && $2 ~ /^\/usr\/lib\/udev\/rules.d\// {print $2; exit}' \
    "${PIPELINE_DIR}/manifests/modem-support-ownership.txt")"
  [[ -n "${modem_rule}" ]]
  : >"${root}${modem_rule}"
  printf '%s\n' "${modem_rule}" >"${root}/var/lib/dpkg/info/ceralive-modem-support.list"
  printf 'SUBSYSTEM=="video4linux"\n# QUIRK m2_modem_sim_workaround\n' >"${root}/etc/udev/rules.d/99-ceralive-hardware.rules"
  # Optional retired-hook directories may not exist on the board.
  rmdir "${root}/etc/dhcp/dhclient-exit-hooks.d" "${root}/etc/NetworkManager/dispatcher.d"

  cat >"${WORK}/bin/ssh" <<'SH'
#!/bin/bash
set -euo pipefail
while (( $# )); do
  case "$1" in
    -o|-p|-l|-i) shift 2 ;;
    fixture|root@fixture) shift; break ;;
    *) exit 9 ;;
  esac
done
case "$1" in
  rsync)
    shift
    args=()
    for arg; do
      case "${arg}" in
        /) args+=("${LIVE_ROOT}/") ;;
        /*) args+=("${LIVE_ROOT}/.${arg}") ;;
        *) args+=("${arg}") ;;
      esac
    done
    exec "${REAL_RSYNC}" "${args[@]}" ;;
  'bash -s') exec bash -s -- "${LIVE_ROOT}" ;;
esac
case "$*" in
  true|'id ceralive'|'test -x '*|'test -f '*|'ls /dev/video'*|'command -v mmcli'*) exit 0 ;;
  'systemctl is-active ceralive.service') echo active ;;
  *' --version '*) echo fixture ;;
  *) exit 1 ;;
esac
SH
  real_rsync="$(command -v rsync)"
  chmod +x "${WORK}/bin/ssh"
  smoke_env=(env "PATH=${WORK}/bin:${PATH}" "REAL_RSYNC=${real_rsync}" "LIVE_ROOT=${root}" \
    BOARD_IP=fixture "BOARD=${board}" IMAGE_PATH=)
  # The same tree and board manifest must give the same verdict at every entry
  # point. Keep discovery inside a private checkout-shaped directory and use the
  # real rsync behind the existing LIVE seam.
  layout="${WORK}/discovery"
  mkdir -p "${layout}/tests" "${layout}/manifests/boards" "${layout}/mkosi/build"
  ln -s "${PIPELINE_DIR}/lib" "${layout}/lib"
  ln -s "${PIPELINE_DIR}/manifests/modem-support-ownership.txt" "${layout}/manifests/"
  cp "${HERE}/realhw-smoke.sh" "${layout}/tests/"
  cp "${manifest}" "${layout}/manifests/boards/"
  matrix_manifest="${layout}/manifests/boards/${board}.yaml"
  matrix_gate=("${gate[0]}" "${root}" "${matrix_manifest}")
  matrix_smoke=(env "PARITY_CHECK_SH=${gate[0]}" bash "${layout}/tests/realhw-smoke.sh")
  matrix_static=(env BOARD_IP= "BOARD=${board}" "IMAGE_PATH=${root}" "${matrix_smoke[@]}")
  matrix_auto=(env BOARD_IP= "BOARD=${board}" IMAGE_PATH= "${matrix_smoke[@]}")
  matrix_live=("${smoke_env[@]}" "${matrix_smoke[@]}")
}

matrix_case() {
  local label="$1" want="$2" diagnostic="$3" lane output rc expected
  local -a command
  for lane in direct explicit auto-runtime auto-platform live; do
    expected="${diagnostic}"
    case "${lane}" in
      direct) command=("${matrix_gate[@]}") ;;
      explicit) command=("${matrix_static[@]}") ;;
      auto-*)
        ln -s "${root}" "${layout}/mkosi/build/${lane#auto-}"
        command=("${matrix_auto[@]}") ;;
      live)
        command=("${matrix_live[@]}")
        # Required sources missing on the device fail at transfer, before parity.
        case "${label}" in missing-naming|missing-status|both-missing|missing-ownership-lists|missing-vendor-units) expected='LIVE parity:' ;; esac ;;
    esac
    if [[ "${want}" == 0 ]]; then
      case "${lane}" in direct) expected='PARITY OK' ;; live) expected='LIVE parity-check.sh PASSED' ;; *) expected='parity-check.sh PASSED against the artifact rootfs' ;; esac
    fi
    rc=0
    output="$(timeout 20s "${command[@]}" 2>&1)" || rc=$?
    if [[ "${lane}" == auto-* ]]; then rm -- "${layout}/mkosi/build/${lane#auto-}"; fi
    if [[ "${rc}" == "${want}" && "${output}" == *"${expected}"* ]] &&
        { [[ "${want}" == 0 ]] || ! grep -Eq 'PARITY OK|parity-check\.sh PASSED|Stage-1 parity gate satisfied|SMOKE OK' <<<"${output}"; }; then
      printf 'PASS differential %s/%s rc=%s\n' "${label}" "${lane}" "${rc}"
      passed=$((passed + 1))
    else
      printf 'FAIL differential %s/%s expected rc=%s (%s), got rc=%s\n%s\n' \
        "${label}" "${lane}" "${want}" "${expected}" "${rc}" "${output}"
      failed=$((failed + 1))
    fi
  done
}
