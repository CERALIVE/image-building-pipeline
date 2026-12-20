#!/usr/bin/env bash
# Exercise selected-board STATIC and stub-SSH LIVE parity, including collector failures.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
# shellcheck source=tests/lib/parity-fixture.bash
source "${HERE}/lib/parity-fixture.bash"

prepare_parity_smoke_fixture
write_legacy 'Type=wlan'
mv -- "${legacy}" "${WORK}/legacy-fallback"
smoke=("${smoke_env[@]}" bash "${HERE}/realhw-smoke.sh")
no_success='Stage-1 parity gate satisfied'

expect 'LIVE collects required parity tree and selected Rock manifest' 0 'LIVE parity-check.sh PASSED' "${smoke[@]}"
write_legacy
expect 'LIVE rejects legacy slot rule' 1 'unexpected naming entry: 10-ceralive-wlan0.link' "${smoke[@]}"
write_legacy 'Type=wlan'
expect 'LIVE rejects legacy fallback' 1 'unexpected naming entry: 10-ceralive-wlan0.link' "${smoke[@]}"
rm "${legacy}"
expect 'LIVE must not pick the Rock manifest for Orange' 1 'missing or changed naming file: 10-ceralive-eth0.link' \
  "${smoke_env[@]}" BOARD=orange-pi-5-plus bash "${HERE}/realhw-smoke.sh"
chmod 0644 "${root}/opt/ceralive/app"
expect 'LIVE preserves non-executable mode' 1 'ExecStart target missing/not executable' "${smoke[@]}"
chmod 0755 "${root}/opt/ceralive/app"
cp "${root}/var/lib/dpkg/info/ceralive-modem-support.list" "${root}/var/lib/dpkg/info/second-owner.list"
expect 'LIVE collects modem ownership lists and rule files' 1 'DOUBLE OWNERSHIP' "${smoke[@]}"
rm "${root}/var/lib/dpkg/info/second-owner.list"
mv "${network}" "${network}.away"
expect 'LIVE rejects missing required naming directory' 1 'LIVE parity:' --without "${no_success}" "${smoke[@]}"
mv "${status}" "${status}.away"
expect 'LIVE rejects missing naming directory and dpkg status' 1 'LIVE parity:' --without "${no_success}" "${smoke[@]}"
mv "${status}.away" "${status}"
mv "${network}.away" "${network}"
static=(env BOARD_IP= "BOARD=${board}" "IMAGE_PATH=${root}" bash "${HERE}/realhw-smoke.sh")
expect 'STATIC uses selected board manifest' 0 'parity-check.sh PASSED against the artifact rootfs' "${static[@]}"
mv "${network}" "${network}.away"
expect 'STATIC rejects missing naming directory' 1 'naming directory missing' --without "${no_success}" "${static[@]}"
mv "${status}" "${status}.away"
expect 'STATIC rejects missing naming directory and dpkg status' 1 'dpkg status' --without "${no_success}" "${static[@]}"
mv "${network}.away" "${network}"
expect 'STATIC rejects missing dpkg status alone' 1 'dpkg status' --without "${no_success}" "${static[@]}"
mv "${status}.away" "${status}"

# A schema-valid board without Ethernet roles is not the same as a non-board YAML map.
rm -- "${eth}"
x86="${PIPELINE_DIR}/manifests/boards/x86-minipc.yaml"
cp "${x86}" "${matrix_manifest}"
cp "${x86}" "${layout}/manifests/boards/x86-minipc.yaml"
expect 'no Ethernet roles on a valid board (direct)' 0 'PARITY OK' "${gate[0]}" "${root}" "${x86}"
expect 'selected x86 needs no Ethernet roles (STATIC)' 0 'parity-check.sh PASSED' \
  env BOARD_IP= BOARD=x86-minipc "IMAGE_PATH=${root}" "${matrix_smoke[@]}"
expect 'selected x86 needs no Ethernet roles (LIVE)' 0 'LIVE parity-check.sh PASSED' \
  "${smoke_env[@]}" BOARD=x86-minipc "${matrix_smoke[@]}"
expect 'Rock cannot use the valid x86 manifest (STATIC)' 1 'board manifest identity mismatch' \
  --without 'SMOKE OK' "${matrix_static[@]}"
expect 'Rock cannot use the valid x86 manifest (LIVE)' 1 'board manifest identity mismatch' \
  --without 'SMOKE OK' "${matrix_live[@]}"
printf '{}\n' >"${matrix_manifest}"
expect 'empty map cannot certify missing Rock Ethernet rule (direct)' 1 'schema invalid:' \
  --without 'PARITY OK' "${matrix_gate[@]}"
expect 'empty map cannot certify missing Rock Ethernet rule (LIVE)' 1 'schema invalid:' \
  --without 'SMOKE OK' "${matrix_live[@]}"
cp "${manifest}" "${matrix_manifest}"
expect 'real Rock board requires its Ethernet rule' 1 'missing or changed naming file: 10-ceralive-eth0.link' \
  --without 'PARITY OK' "${matrix_gate[@]}"
write_eth
cp "${PIPELINE_DIR}/manifests/boards/orange-pi-5-plus.yaml" "${layout}/manifests/boards/"
make_naming_tree "${root}" orange-pi-5-plus
expect 'selected Orange stem accepts its orangepi5-plus board_id (STATIC)' 0 'parity-check.sh PASSED' \
  env BOARD_IP= BOARD=orange-pi-5-plus "IMAGE_PATH=${root}" "${matrix_smoke[@]}"
expect 'selected Orange stem accepts its orangepi5-plus board_id (LIVE)' 0 'LIVE parity-check.sh PASSED' \
  "${smoke_env[@]}" BOARD=orange-pi-5-plus "${matrix_smoke[@]}"
rm -- "${network}/10-ceralive-eth1.link"
write_eth

# An ordinary checkout has the resolver, gate and selected manifests together.
checkout="${WORK}/checkout"
mkdir -p "${checkout}/tests" "${checkout}/mkosi/build" "${checkout}/mkosi/customize/postinst.d"
cp -a "${PIPELINE_DIR}/lib" "${PIPELINE_DIR}/manifests" "${checkout}/"
cp "${PIPELINE_DIR}/mkosi/customize/postinst.d/networking.sh" "${checkout}/mkosi/customize/postinst.d/"
cp "${HERE}/realhw-smoke.sh" "${checkout}/tests/"
ln -s "${root}" "${checkout}/mkosi/build/runtime"
co_smoke=(env -u PARITY_CHECK_SH bash "${checkout}/tests/realhw-smoke.sh")
co_auto=(env -u BOARD -u BOARD_IP -u IMAGE_PATH "${co_smoke[@]}")
expect 'co-located default Rock auto STATIC passes' 0 'STATIC mode: auto-discovered artifact' "${co_auto[@]}"
cp "${x86}" "${checkout}/manifests/boards/rock-5b-plus.yaml"
rm -- "${eth}"
expect 'co-located manifest-only gate accepts x86 bytes with no Ethernet roles' 0 'PARITY OK' \
  "${checkout}/lib/parity-check.sh" "${root}" "${checkout}/manifests/boards/rock-5b-plus.yaml"
mismatch='board manifest identity mismatch: rock-5b-plus expects rock-5b-plus, got x86-minipc'
expect 'co-located default Rock auto STATIC rejects x86 manifest' 1 "${mismatch}" --without "${no_success}" "${co_auto[@]}"
expect 'co-located explicit Rock STATIC rejects x86 manifest' 1 "${mismatch}" \
  --without "${no_success}" env BOARD_IP= "BOARD=${board}" "IMAGE_PATH=${root}" "${co_smoke[@]}"
expect 'co-located default Rock LIVE rejects x86 manifest' 1 "${mismatch}" \
  --without "${no_success}" "${smoke_env[@]}" env -u BOARD "${co_smoke[@]}"
write_eth

admin_rules="${root}/etc/udev/rules.d"
duplicate=42-fixture-shadow.rules
: >"${admin_rules}/${duplicate}"
: >"${root}/usr/lib/udev/rules.d/${duplicate}"
expect 'complete udev inventory detects duplicate basename (direct)' 1 "shadowed udev rule basename(s): ${duplicate}" \
  --without 'PARITY OK' "${gate[@]}"
expect 'complete udev inventory detects duplicate basename (LIVE)' 1 "shadowed udev rule basename(s): ${duplicate}" \
  --without 'SMOKE OK' "${smoke[@]}"
cat >"${WORK}/bin/find" <<'SH'
#!/bin/bash
if [[ "$1" == */etc/udev/rules.d && "$2" == -maxdepth && "${*: -1}" == -print0 ]]; then
  printf '%s\0' "$1/99-ceralive-hardware.rules"
  printf 'fixture: partial admin-rule listing\n' >&2
  exit 7
fi
exec "${REAL_FIND}" "$@"
SH
chmod +x "${WORK}/bin/find"
real_find="$(command -v find)"
expect 'partial udev inventory refuses certification (direct)' 1 'cannot enumerate admin udev rules' \
  --without 'PARITY OK' env "PATH=${WORK}/bin:${PATH}" "REAL_FIND=${real_find}" "${gate[@]}"
expect 'partial udev inventory aborts collection (LIVE)' 1 'LIVE parity: could not resolve parity inputs on the board' \
  --without 'SMOKE OK' env "REAL_FIND=${real_find}" "${smoke[@]}"
rm -- "${WORK}/bin/find" "${admin_rules}/${duplicate}" "${root}/usr/lib/udev/rules.d/${duplicate}"

second_list="${root}/var/lib/dpkg/info/second-owner.list"
printf '/unrelated\n' >"${second_list}"
expect 'readable dpkg nonmatch preserves the known owner (direct)' 0 'PARITY OK' "${gate[@]}"
expect 'readable dpkg nonmatch preserves the known owner (LIVE)' 0 'LIVE parity-check.sh PASSED' "${smoke[@]}"
cp "${root}/var/lib/dpkg/info/ceralive-modem-support.list" "${second_list}"
cat >"${WORK}/bin/grep" <<'SH'
#!/bin/bash
if [[ "${*: -1}" == */var/lib/dpkg/info/second-owner.list ]]; then
  printf 'fixture: dpkg list read failed\n' >&2
  exit 2
fi
exec "${REAL_GREP}" "$@"
SH
chmod +x "${WORK}/bin/grep"
real_grep="$(command -v grep)"
expect 'incomplete dpkg ownership scan refuses a known owner (direct)' 1 'cannot verify modem-support ownership inventory' \
  --without 'PARITY OK' env "PATH=${WORK}/bin:${PATH}" "REAL_GREP=${real_grep}" "${gate[@]}"
expect 'incomplete dpkg ownership scan refuses a known owner (LIVE)' 1 'cannot verify modem-support ownership inventory' \
  --without 'SMOKE OK' env "REAL_GREP=${real_grep}" "${smoke[@]}"
rm -- "${WORK}/bin/grep" "${second_list}"

mkdir -p "${root}/parity-lists/wrong-type"
printf '/unrelated\n' >"${root}/parity-lists/nonmatch"
cp "${root}/var/lib/dpkg/info/ceralive-modem-support.list" "${root}/parity-lists/claim"
for list_kind in linked-nonmatch linked-owner dangling linked-directory directory; do
  case "${list_kind}" in
    linked-nonmatch) ln -s /parity-lists/nonmatch "${second_list}" ;;
    linked-owner) ln -s /parity-lists/claim "${second_list}" ;;
    dangling) ln -s /parity-lists/missing "${second_list}" ;;
    linked-directory) ln -s /parity-lists/wrong-type "${second_list}" ;;
    directory) mkdir "${second_list}" ;;
  esac
  case "${list_kind}" in
    linked-nonmatch)
      expect "${list_kind} (direct)" 0 'PARITY OK' "${gate[@]}"
      expect "${list_kind} (LIVE)" 0 'LIVE parity-check.sh PASSED' "${smoke[@]}" ;;
    linked-owner)
      expect "${list_kind} (direct)" 1 'DOUBLE OWNERSHIP' --without 'PARITY OK' "${gate[@]}"
      expect "${list_kind} (LIVE)" 1 'DOUBLE OWNERSHIP' --without 'SMOKE OK' "${smoke[@]}" ;;
    *)
      expect "${list_kind} (direct)" 1 'dpkg list is not a readable regular file:' \
        --without 'PARITY OK' "${gate[@]}"
      expect "${list_kind} (LIVE)" 1 'dpkg list is not a readable regular file:' \
        --without 'SMOKE OK' "${smoke[@]}" ;;
  esac
  rm -r -- "${second_list}"
done
rm -r -- "${root}/parity-lists"

# A matched list cannot disappear or split when its basename is decoded.
image_rule=/etc/udev/rules.d/99-ceralive-hardware.rules
for basename in :arm64.list .list $'first\nsecond.list'; do
  ownership_list="${root}/var/lib/dpkg/info/${basename}"
  printf -v logical '%q' "/var/lib/dpkg/info/${basename}"
  printf '/unrelated\n' >"${ownership_list}"
  expect "nonmatching ${logical} (direct)" 0 'PARITY OK' "${gate[@]}"
  expect "nonmatching ${logical} (LIVE)" 0 'LIVE parity-check.sh PASSED' "${smoke[@]}"
  printf '%s\n' "${image_rule}" >"${ownership_list}"
  rejection="cannot represent dpkg owner from list: ${logical}"
  expect "matching ${logical} is unrepresentable (direct)" 1 "${rejection}" --without 'PARITY OK' "${gate[@]}"
  expect "matching ${logical} is unrepresentable (LIVE)" 1 "${rejection}" --without "${no_success}" "${smoke[@]}"
  rm -- "${ownership_list}"
done
for basename in fixture-owner.list fixture-owner:arm64.list; do
  ownership_list="${root}/var/lib/dpkg/info/${basename}"
  printf '%s\n' "${image_rule}" >"${ownership_list}"
  rejection="DOUBLE OWNERSHIP — image-generated ${image_rule} is also claimed by: fixture-owner ;"$'\n'
  expect "matching ${basename} reports one intact owner (direct)" 1 "${rejection}" --without 'PARITY OK' "${gate[@]}"
  expect "matching ${basename} reports one intact owner (LIVE)" 1 "${rejection}" --without "${no_success}" "${smoke[@]}"
  rm -- "${ownership_list}"
done
owner_dir="${root}/var/lib/dpkg/info"
mv -- "${owner_dir}/ceralive-modem-support.list" "${owner_dir}/ceralive-modem-support:arm64.list"
expect 'legitimate multiarch package owner (direct)' 0 'PARITY OK' "${gate[@]}"
expect 'legitimate multiarch package owner (LIVE)' 0 'LIVE parity-check.sh PASSED' "${smoke[@]}"
mv -- "${owner_dir}/ceralive-modem-support:arm64.list" "${owner_dir}/ceralive-modem-support.list"

# An exact claim must count once even when the owner bytes are not UTF-8.
raw_owner=$'\xff'
ownership_list="${owner_dir}/${raw_owner}:arm64.list"
printf '/unrelated\n' >"${ownership_list}"
expect 'raw-byte owner nonmatch in C.UTF-8 (direct)' 0 'PARITY OK' env LC_ALL=C.UTF-8 "${gate[@]}"
expect 'raw-byte owner nonmatch in C.UTF-8 (LIVE)' 0 'LIVE parity-check.sh PASSED' env LC_ALL=C.UTF-8 "${smoke[@]}"
printf '%s\n' "${image_rule}" >"${ownership_list}"
rejection="DOUBLE OWNERSHIP — image-generated ${image_rule} is also claimed by: ${raw_owner} ;"$'\n'
for fixture_locale in C.UTF-8 C; do
  expect "raw-byte match counts once in ${fixture_locale} (direct)" 1 "${rejection}" \
    --without 'PARITY OK' env "LC_ALL=${fixture_locale}" "${gate[@]}"
  expect "raw-byte match counts once in ${fixture_locale} (LIVE)" 1 "${rejection}" \
    --without "${no_success}" env "LC_ALL=${fixture_locale}" "${smoke[@]}"
done
rm -- "${ownership_list}"

matrix_case clean 0 ''
mv "${network}" "${WORK}/network-away"
matrix_case missing-naming 1 'naming directory'
mv "${status}" "${WORK}/status-away"
matrix_case both-missing 1 'dpkg status'
mv "${WORK}/network-away" "${network}"
matrix_case missing-status 1 'dpkg status'
mv "${WORK}/status-away" "${status}"
write_legacy 'Type=wlan'
matrix_case legacy-fallback 1 'unexpected naming entry: 10-ceralive-wlan0.link'
mv "${legacy}" "${network}/"$'10-ceralive-eth0.link\n'
matrix_case newline-lookalike 1 'unexpected naming entry:'
rm -- "${network}/"$'10-ceralive-eth0.link\n'

modem_asset=/usr/share/usb_modeswitch/12d1:1f01
mkdir -p "${root}${modem_asset%/*}"
: >"${root}${modem_asset}"
printf '%s\n' "${modem_asset}" >>"${root}/var/lib/dpkg/info/ceralive-modem-support.list"
printf '%s\n' "${modem_asset}" >"${root}/var/lib/dpkg/info/second-owner.list"
matrix_case double-owned-modem-asset 1 "DOUBLE OWNERSHIP — ${modem_asset}"
rm -- "${root}${modem_asset}"
printf '%s\n' "${modem_rule}" >"${root}/var/lib/dpkg/info/second-owner.list"
matrix_case double-owned-udev-rule 1 "DOUBLE OWNERSHIP — ${modem_rule}"
rm -- "${root}/var/lib/dpkg/info/second-owner.list"
mv "${matrix_manifest}" "${WORK}/manifest-away"
matrix_case missing-board-manifest 1 'board manifest'
mv "${WORK}/manifest-away" "${matrix_manifest}"

# Other categories in the parity contract should not diverge either.
chmod 0644 "${root}/opt/ceralive/app"
matrix_case non-executable-service-target 1 'ExecStart target missing/not executable'
chmod 0755 "${root}/opt/ceralive/app"
enabled="${root}/etc/systemd/system/multi-user.target.wants/ceralive.service"
mv "${enabled}" "${WORK}/enabled-away"
matrix_case missing-service-enablement 1 'ceralive.service is not enabled'
mv "${WORK}/enabled-away" "${enabled}"
mv "${root}/var/lib/dpkg/info" "${WORK}/info-away"
matrix_case missing-ownership-lists 1 '/var/lib/dpkg/info'
mv "${WORK}/info-away" "${root}/var/lib/dpkg/info"
mv "${root}/usr/lib/systemd/system" "${WORK}/system-away"
matrix_case missing-vendor-units 1 '/usr/lib/systemd/system'
mv "${WORK}/system-away" "${root}/usr/lib/systemd/system"
printf '[Match]\nPath=wrong\n\n[Link]\nName=eth0\n' >"${eth}"
matrix_case altered-ethernet 1 'missing or changed naming file: 10-ceralive-eth0.link'
write_eth
printf '[Link]\nNamePolicy=mac\n' >"${usb}"
matrix_case altered-usb73 1 'missing or changed naming file: 73-usb-net-by-mac.link.d/10-ceralive-keep.conf'
printf '[Link]\nNamePolicy=keep mac\n' >"${usb}"
expect 'STATIC autodiscovery rejects no artifact' 1 'nothing to validate' --without "${no_success}" "${matrix_auto[@]}"

parity_test_summary 'parity-smoke'
