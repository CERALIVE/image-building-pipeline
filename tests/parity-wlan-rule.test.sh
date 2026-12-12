#!/usr/bin/env bash
# Exercise the real parity naming gate and writer without a board or build.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
# shellcheck source=tests/lib/parity-fixture.bash
source "${HERE}/lib/parity-fixture.bash"

expect 'clean rootfs' 0 'PARITY OK' "${gate[@]}"
write_legacy
expect 'reject legacy slot rule' 1 'unexpected naming entry: 10-ceralive-wlan0.link' "${gate[@]}"
write_legacy 'Type=wlan'
expect 'reject legacy fallback' 1 'unexpected naming entry: 10-ceralive-wlan0.link' "${gate[@]}"
mv "${legacy}" "${WORK}/legacy-fallback"
for awkward in $'\n10-ceralive-eth0.link' ' 10-ceralive-eth0.link' \
    $'10-ceralive-eth0.link\n' \
    $'73-usb-net-by-mac.link.d/10-ceralive-keep.conf\n'; do
  cp -- "${WORK}/legacy-fallback" "${network}/${awkward}"
  printf -v escaped '%q' "${awkward}"
  expect "reject extra naming file ${escaped}" 1 'unexpected naming entry:' "${gate[@]}"
  rm -- "${network}/${awkward}"
done
awkward=$'\xff-extra.link\n'
cp -- "${WORK}/legacy-fallback" "${network}/${awkward}"
LC_ALL=C.UTF-8 expect 'reject non-UTF-8 naming file with trailing newline' 1 \
  'unexpected naming entry:' "${gate[@]}"
rm -- "${network}/${awkward}"
cp -- "${WORK}/legacy-fallback" "${eth}"
expect 'reject Wi-Fi rule at the exact allowed Ethernet filename' 1 \
  'missing or changed naming file: 10-ceralive-eth0.link' "${gate[@]}"
write_eth
mv "${network}" "${network}.away"
expect 'require naming directory' 1 'naming directory missing' "${gate[@]}"
mv "${network}.away" "${network}"
expect 'require board manifest' 1 'board manifest' "${gate[0]}" "${root}" "${manifest}.missing"
printf '[Match]\nPath=wrong\n\n[Link]\nName=eth0\n' >"${eth}"
expect 'reject altered Ethernet rule' 1 'missing or changed naming file: 10-ceralive-eth0.link' "${gate[@]}"
write_eth
printf '[Link]\nNamePolicy=mac\n' >"${usb}"
expect 'reject altered USB73 override' 1 'missing or changed naming file: 73-usb-net-by-mac.link.d/10-ceralive-keep.conf' "${gate[@]}"
printf '[Link]\nNamePolicy=keep mac\n' >"${usb}"
ln -s /dev/null "${network}/12-other.link"
expect 'reject an unrelated link mask' 1 'unexpected naming entry: 12-other.link' "${gate[@]}"
rm "${network}/12-other.link"
mkdir "${network}/99-default.link.d"
printf '[Link]\nNamePolicy=path\n' >"${network}/99-default.link.d/rename.conf"
expect 'reject a stock rule override' 1 'unexpected naming entry: 99-default.link.d' "${gate[@]}"
rm -r "${network}/99-default.link.d"

# Test the writer's output as a positive input to parity, so reintroducing the
# fallback fails here as well as in the naming writer's own fixture.
bash -eu -c '
  source "$1/mkosi/customize/postinst-lib.sh"
  log() { :; }
  body="$(declare -f install_interface_naming)"
  eval "${body//\/etc\//$2/etc/}"
  CERALIVE_INTERFACES_eth0=platform-fe190000.pcie-pci-0004:41:00.0
  CERALIVE_INTERFACES_eth1=
  unset CERALIVE_INTERFACES_wlan0
  install_interface_naming
' _ "${PIPELINE_DIR}" "${root}"
expect 'writer produces admissible names' 0 'PARITY OK' "${gate[@]}"

# Every Ethernet value shape a board manifest can carry, delivered as a build
# delivers it: the real resolver flattens the manifest, orchestrate.sh forwards
# INTERFACES_ETH0/1 as CERALIVE_INTERFACES_eth0/1, and the real writer installs
# the rules. Each row pins which roles get a rule, requires parity to accept the
# writer's own output, and shows parity's expectation comes from the manifest:
# the eth0-only tree above passes only when that is what the writer installs.
shapes="${WORK}/shape-boards"
mkdir -p "${shapes}"
shape_base="$(sed '/^interfaces:/,/^$/d' "${manifest}")"
eth0_line='eth0: platform-fe190000.pcie-pci-0004:41:00.0'
shape_case() { # <label> <roles the writer installs> <parity rc> [interfaces lines...]
  local label="$1" roles="$2" want="$3" board="shape-$1" tree="${WORK}/shape-tree" params got out rc cross
  shift 3
  { printf '%s\n' "${shape_base}"; if (( $# )); then printf 'interfaces:\n'; printf '  %s\n' "$@"; fi; } \
    >"${shapes}/${board}.yaml"
  if ! params="$(bash -c 'source "$1/lib/resolve.sh"; BOARDS_DIR="$2"; resolve "$3"' \
      _ "${PIPELINE_DIR}" "${shapes}" "${board}" 2>/dev/null)"; then
    printf 'FAIL shape %s: the resolver refused the manifest\n' "${label}"
    failed=$((failed + 1))
    return
  fi
  rm -rf -- "${tree}"
  cp -a "${root}" "${tree}"
  rm -rf -- "${tree}/etc/systemd/network"
  bash -eu -c '
    eval "$3"
    export CERALIVE_INTERFACES_eth0="${INTERFACES_ETH0:-}" CERALIVE_INTERFACES_eth1="${INTERFACES_ETH1:-}"
    source "$1/mkosi/customize/postinst-lib.sh"
    log() { :; }
    body="$(declare -f install_interface_naming)"
    eval "${body//\/etc\//$2/etc/}"
    install_interface_naming
  ' _ "${PIPELINE_DIR}" "${tree}" "${params}" 2>/dev/null
  got="$(find "${tree}/etc/systemd/network" -maxdepth 1 -name '10-ceralive-*.link' -printf '%f\n' |
    sed 's/^10-ceralive-//; s/\.link$//' | sort | paste -sd ' ')"
  if [[ "${got}" == "${roles}" ]]; then
    printf 'PASS shape %s: writer installs [%s]\n' "${label}" "${roles}"
    passed=$((passed + 1))
  else
    printf 'FAIL shape %s: writer installs [%s], expected [%s]\n' "${label}" "${got}" "${roles}"
    failed=$((failed + 1))
  fi
  rc=0
  out="$("${gate[0]}" "${tree}" "${shapes}/${board}.yaml" 2>&1)" || rc=$?
  if [[ "${want}" == 0 && "${rc}" == 0 && "${out}" == *'PARITY OK'* ]] ||
      [[ "${want}" == 1 && "${rc}" == 1 && "${out}" == *'does not reach the writer unchanged'* &&
         "${out}" != *'PARITY OK'* ]]; then
    printf 'PASS shape %s: parity on the writer output rc=%s\n' "${label}" "${rc}"
    passed=$((passed + 1))
  else
    printf 'FAIL shape %s: parity on the writer output expected rc=%s, got rc=%s\n%s\n' "${label}" "${want}" "${rc}" "${out}"
    failed=$((failed + 1))
  fi
  cross=1
  if [[ "${roles}" == eth0 && "${want}" == 0 ]]; then cross=0; fi
  rc=0
  out="$("${gate[0]}" "${root}" "${shapes}/${board}.yaml" 2>&1)" || rc=$?
  if [[ "${rc}" == "${cross}" ]] && { [[ "${cross}" == 0 ]] || [[ "${out}" != *'PARITY OK'* ]]; }; then
    printf 'PASS shape %s: parity on the eth0-only tree rc=%s\n' "${label}" "${rc}"
    passed=$((passed + 1))
  else
    printf 'FAIL shape %s: parity on the eth0-only tree expected rc=%s, got rc=%s\n%s\n' "${label}" "${cross}" "${rc}" "${out}"
    failed=$((failed + 1))
  fi
}
shape_case second-role 'eth0 eth1' 0 "${eth0_line}" 'eth1: platform-a41000000.pcie-pci-0004:41:00.0'
shape_case fixme-bare eth0 0 "${eth0_line}" 'eth1: FIXME'
shape_case fixme-spaced eth0 0 "${eth0_line}" 'eth1: "FIXME read from hardware"'
shape_case fixme-literal-marker eth0 0 "${eth0_line}" 'eth1: "FIXME verify literal @versions:"'
shape_case unicode-after-marker 'eth0 eth1' 0 "${eth0_line}" 'eth1: "platform-a41000000.pcie-pci-0004:41:00.0 @versions:Ω"'
shape_case punctuation-after-marker 'eth0 eth1' 0 "${eth0_line}" 'eth1: "platform-a41000000.pcie-pci-0004:41:00.0 @versions:/srtla"'
shape_case fixme-hyphenated eth0 0 "${eth0_line}" 'eth1: FIXME-read-from-udevadm-info-on-opi5plus-secondary-port'
shape_case empty eth0 0 "${eth0_line}" "eth1: ''"
shape_case missing-key eth0 0 "${eth0_line}"
shape_case no-map '' 0
shape_case single-quoted 'eth0 eth1' 0 "${eth0_line}" "eth1: 'platform-a41000000.pcie-pci-0004:41:00.0'"
shape_case quoted-commented 'eth0 eth1' 0 "${eth0_line}" 'eth1: "platform-a41000000.pcie-pci-0004:41:00.0"  # read off hardware'
shape_case comment-suffixed 'eth0 eth1' 0 "${eth0_line}" 'eth1: platform-a41000000.pcie-pci-0004:41:00.0 # read off hardware'
shape_case inner-space 'eth0 eth1' 0 "${eth0_line}" 'eth1: "platform-a41000000.pcie-pci-0004:41:00.0 extra"'
shape_case space-before-placeholder 'eth0 eth1' 0 "${eth0_line}" 'eth1: " FIXME"'
shape_case folded-newline 'eth0 eth1' 0 "${eth0_line}" 'eth1: "platform-a41000000.pcie-pci-0004:41:00.0\nsecond"'
shape_case inner-tabs 'eth0 eth1' 0 "${eth0_line}" 'eth1: "platform-a41000000.pcie-pci-0004:41:00.0\t\tsecond"'
# The resolver changes these before the writer sees them; parity fails closed.
shape_case edge-tab 'eth0 eth1' 1 "${eth0_line}" 'eth1: "\tplatform-a41000000.pcie-pci-0004:41:00.0"'
shape_case edge-tab-before-fixme eth0 1 "${eth0_line}" 'eth1: "\tFIXME keep stock"'
shape_case trailing-tab 'eth0 eth1' 1 "${eth0_line}" 'eth1: "platform-a41000000.pcie-pci-0004:41:00.0\t"'
shape_case nul-byte 'eth0 eth1' 1 "${eth0_line}" 'eth1: "platform-a41000000.pcie-pci-0004:41:00.0\0"'
shape_case defer-token 'eth0 eth1' 1 "${eth0_line}" 'eth1: "@versions:srtla"'
shape_case fixme-defer-token eth0 1 "${eth0_line}" 'eth1: "FIXME @versions:srtla"'
rm -rf -- "${WORK}/shape-tree"

parity_test_summary 'parity-wlan-rule'
