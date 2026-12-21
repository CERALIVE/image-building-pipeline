#!/usr/bin/env bash
# Exercise the signed-content producer and installed prewrite entry points with real
# boot bytes. Signing and kernel mount/block inventory are fakes. The real RAUC
# contract owns evidence of no slot writes, not this modeled dispatcher.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "${here}/.." && pwd)"
# shellcheck source=lib/assertions.sh
source "${here}/lib/assertions.sh"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
export CERALIVE_RAUC_PKI_DIR="${work}/pki" SOURCE_DATE_EPOCH=1700000000
mkdir -p "${work}"/{pki,bin,media,root,x86,out}
for f in root-ca.pem chain.pem leaf-signing.pem leaf-signing.key; do
  printf 'not a signing key\n' >"${work}/pki/${f}"
done

install_boot="${repo}/mkosi/platform/boot/install-boot.sh"
export BOARD_ID=rock-5b-plus COMPATIBLE_STRING=ceralive-rock-5b-plus \
  DTB_NAME=rockchip/rk3588-rock-5b-plus.dtb SERIAL_CONSOLE=ttyS2:1500000 \
  CERALIVE_BENCH_LABELS=0 SINGLE_SLOT_FALLBACK=false
for layout in ab single; do
  single=false
  [[ "${layout}" == ab ]] || single=true
  ROOT="${work}/${layout}/root" SINGLE_SLOT_FALLBACK="${single}" \
    bash "${install_boot}" rootfs >"${work}/${layout}.log" 2>&1 &&
    SINGLE_SLOT_FALLBACK="${single}" bash "${install_boot}" boot-partition "${work}/${layout}/fat" \
      >>"${work}/${layout}.log" 2>&1 || { cat "${work}/${layout}.log"; exit 1; }
  printf 'PARTLABEL=data /data ext4 defaults,noatime,nofail,x-systemd.growfs 0 2\n' \
    >>"${work}/${layout}/root/etc/fstab"
done

capture_bundle() (
  # shellcheck source=../lib/build-bundle.sh
  source "${repo}/lib/build-bundle.sh"
  # Geometry is not under test here, but the signer must inspect real slot bytes.
  local inode_edit="${4:-}"
  make_slot_image() {
    truncate -s 16M "$2" && mkfs.ext4 -q -d "$1" "$2" || return 1
    if [[ -n "${inode_edit}" ]]; then debugfs -w -R "${inode_edit}" "$2"; fi
  }
  bundle_with_rauc() { cp -a -- "$1" "${work}/${BUNDLE_TS}.content" && : >"$2"; }
  export BUNDLE_TS="$1" BUNDLE_OUT_DIR="${work}/out"
  build-bundle "$2" "$3" >"${work}/$1.build.log" 2>&1
)
capture_bundle rk "${BOARD_ID}" "${work}/ab/root" || { cat "${work}/rk.build.log"; exit 1; }
SINGLE_SLOT_FALLBACK=true capture_bundle rk-single "${BOARD_ID}" "${work}/single/root" \
  && ok 'explicit single-slot bundle with only slot A reaches signing' \
  || bad "single-slot bundle rejected: $(<"${work}/rk-single.build.log")"
COMPATIBLE_STRING=ceralive-x86-minipc capture_bundle x86 x86-minipc "${work}/x86" \
  || { cat "${work}/x86.build.log"; exit 1; }

SINGLE_SLOT_FALLBACK=true COMPATIBLE_STRING=ceralive-x86-minipc capture_bundle x86-single x86-minipc "${work}/x86" \
  || { cat "${work}/x86-single.build.log"; exit 1; }
# shellcheck source=tests/real-rauc-fixture-lib.sh
source "${repo}/tests/real-rauc-fixture-lib.sh"
rauc_fixture_slot_images "$work"
rauc_fixture_device_map "$work" "$work/slot-a.ext4" "$work/slot-b.ext4"
ln -s rootfs_a "$work/partlabels/xrootfs_a"
ln -s rootfs_b "$work/partlabels/xrootfs_b"
export PATH="${work}/bin:${PATH}" TEST_INVENTORY="${work}/disk"
export CERALIVE_BOOT_DIR="${work}/media"

inventory() {
  printf '179:1 part mmcblk0 1 boot\n179:2 part mmcblk0 2 rootfs_a\n' >"${TEST_INVENTORY}"
  [[ "$1" != ab ]] || printf '179:3 part mmcblk0 3 rootfs_b\n' >>"${TEST_INVENTORY}"
}
field() {
  awk -v section="[$2]" -v key="$3" '
    /^\[/ { inside = $0 == section }
    inside && index($0,key "=") == 1 { print substr($0,length(key)+2) }
  ' "$1"
}
snapshot() {
  ( cd "${work}/media" && find . -type f -print0 | sort -z | xargs -0 sha256sum )
}
waiting() { ( cd "${work}/state" && find . -printf '%P %y %m\n' | sort && find . -type f -print0 | sort -z | xargs -0 sha256sum ); }

# This models RAUC 1.15.2 dispatch: configured pre-install, then install-check
# OR builtin-compatible. The three writes below are model sentinels, not RAUC I/O.
dispatch() {
  local root="$1" content="$2" sys="$3" pre hook rc mf
  mf="$(field "${content}/manifest.raucm" update compatible)"
  pre="$(field "${root}/etc/rauc/system.conf" handlers pre-install)"
  export RAUC_META_CERALIVE_BOOT_STATE_VERSION
  RAUC_META_CERALIVE_BOOT_STATE_VERSION="$(field "${content}/manifest.raucm" meta.ceralive boot-state-version)"
  export RAUC_TARGET_SLOTS='1 2'
  export RAUC_CURRENT_BOOTNAME=A RAUC_SLOT_BOOTNAME_1=B RAUC_SLOT_CLASS_1=rootfs
  export CERALIVE_UPDATE_STATE_DIR="$work/state" CERALIVE_ACTIVATION_LOCK="$work/activation.lock"
  export CERALIVE_KERNEL_STATE_LIB="$repo/mkosi/runtime/ceralive-kernel-state-lib.sh"
  export RAUC_IMAGE_CLASS_1='' RAUC_IMAGE_CLASS_2=''
  if [[ -n "$(field "${content}/manifest.raucm" image.rootfs filename)" ]]; then RAUC_IMAGE_CLASS_1=rootfs; fi
  if [[ -n "$(field "${content}/manifest.raucm" image.certs filename)" ]]; then RAUC_IMAGE_CLASS_2=certs; fi
  export RAUC_SYSTEM_CONFIG="${work}/dispatch.conf" RAUC_BUNDLE_MOUNT_POINT="${content}"
  printf '[system]\ncompatible=%s\n' "${sys}" >"${RAUC_SYSTEM_CONFIG}"
  export RAUC_META_CERALIVE_COMPATIBLE
  RAUC_META_CERALIVE_COMPATIBLE="$(field "${content}/manifest.raucm" meta.ceralive compatible)"
  if [[ -n "${pre}" ]]; then
    "${root}${pre}" || return $?
  fi
  if [[ "$(field "${content}/manifest.raucm" hooks hooks)" == install-check ]]; then
    hook="$(field "${content}/manifest.raucm" hooks filename)"
    RAUC_SYSTEM_COMPATIBLE="${sys}" RAUC_MF_COMPATIBLE="${mf}" \
      "${content}/${hook}" install-check || { rc=$?; return "${rc}"; }
  elif [[ "${sys}" != "${mf}" ]]; then
    return 1
  fi
  printf 'slot wrote\n' >"${CERALIVE_BOOT_DIR}/slot"
  printf 'status wrote\n' >"${CERALIVE_BOOT_DIR}/slot-status"
  printf 'record wrote\n' >"${CERALIVE_BOOT_DIR}/boot_state.1"
}

mkdir -p "${work}/old/etc/rauc" "${work}/old.content" "${work}/cert.content" "${work}/mixed.content"
printf '[system]\ncompatible=ceralive-rock-5b-plus\n' >"${work}/old/etc/rauc/system.conf"
printf '[update]\ncompatible=ceralive-rock-5b-plus\n[image.rootfs]\nfilename=rootfs.ext4\n' \
  >"${work}/old.content/manifest.raucm"
printf '[update]\ncompatible=ceralive-rock-5b-plus\n[image.certs]\nfilename=certs.tar\n' \
  >"${work}/cert.content/manifest.raucm"
cp "${work}/old.content/manifest.raucm" "${work}/mixed.content/manifest.raucm"
printf '[image.certs]\nfilename=certs.tar\n' >>"${work}/mixed.content/manifest.raucm"
printf 'echo legacy selector\n' >"${work}/legacy.cmd"
mkimage -A arm64 -O linux -T script -C none -n 'Legacy fixture' \
  -d "${work}/legacy.cmd" "${work}/legacy.scr" >/dev/null || exit 1

payload="${work}/ab/root/usr/lib/ceralive/boot"
mkdir -p "${payload}"
cp "${work}/ab/fat/boot.scr" "${payload}/"
(cd "${payload}" && sha256sum boot.scr >boot.scr.sha256)
capture_bundle rk-with-selector "${BOARD_ID}" "${work}/ab/root" \
  && ok 'v3 rootfs with a verified selector reaches signing' \
  || bad "valid selector bundle rejected: $(<"${work}/rk-with-selector.build.log")"

refuse_bundle() {
  local name="$1" tree="$2" reason="$3"
  if capture_bundle "${name}" "${5:-${BOARD_ID}}" "${tree}" "${4:-}"; then
    bad "${name}: reached signing"
  elif [[ -e "${work}/${name}.content" ]] || ! grep -Fq "${reason}" "${work}/${name}.build.log"; then
    bad "${name}: refused for the wrong reason: $(<"${work}/${name}.build.log")"
  else
    ok "${name}: refused before signing"
  fi
}
{
  printf 'setenv cera_state_version 3\n'
  if [[ -n "${TEST_LEGACY_SELECTOR_SOURCE:-}" ]]; then
    cat -- "${TEST_LEGACY_SELECTOR_SOURCE}"
  else
    # A valid v3 declaration and fresh checksums do not approve the selector.
    printf 'setenv BOOT_ORDER "A B"\n'
  fi
} >"${work}/wrong-body.cmd"
mkimage -A arm64 -O linux -T script -C none -n 'Wrong selector body' \
  -d "${work}/wrong-body.cmd" "${payload}/boot.scr" >/dev/null || exit 1
bash "${repo}/mkosi/platform/boot/boot-script-abi.sh" "${payload}/boot.scr" || exit 1
(cd "${payload}" && sha256sum boot.scr >boot.scr.sha256)
refuse_bundle rk-wrong-body "${work}/ab/root" 'boot.scr body does not match the approved selector'
refuse_bundle rk-wrong-board-argument "${work}/ab/root" \
  'boot.scr body does not match the approved selector' '' x86-minipc

cp "${work}/ab/fat/boot.scr" "${payload}/"
(cd "${payload}" && sha256sum boot.scr >boot.scr.sha256)
for entry in usr/bin/ceralive-boot-state usr/lib/rauc/ceralive-{pre-install,rauc-boot-adapter,post-install}; do
  chmod 0644 "${work}/ab/root/${entry}" || exit 1
  refuse_bundle "rk-mode-${entry##*/}" "${work}/ab/root" "not executable: /${entry}"
  chmod 0755 "${work}/ab/root/${entry}" || exit 1
done
for entry in usr/lib/ceralive/{boot-state-core,boot-script-abi}.sh; do
  refuse_bundle "rk-unreadable-${entry##*/}" "${work}/ab/root" "not readable: /${entry}" \
    "sif /${entry} mode 0100000"
done

helper="${work}/ab/root/usr/bin/ceralive-boot-state"
mv "${helper}" "${helper}.saved" || exit 1
ln -s ceralive-boot-state.saved "${helper}" || exit 1
refuse_bundle rk-symlink-helper "${work}/ab/root" 'not a regular file: /usr/bin/ceralive-boot-state'
rm "${helper}"; cp -p "${helper}.saved" "${helper}" || exit 1
printf '\n# not the approved entry point\n' >>"${helper}"
refuse_bundle rk-stale-helper "${work}/ab/root" 'lacks the current v3 /usr/bin/ceralive-boot-state'
mv -f "${helper}.saved" "${helper}" || exit 1

conf="${work}/ab/root/etc/rauc/system.conf"
cp "${conf}" "${work}/system.conf" || exit 1
printf '\n[handlers]\nbootloader-custom-backend=/bin/true\n' >>"${conf}"
refuse_bundle rk-shadowed-handler "${work}/ab/root" 'lacks the v3 RAUC handler bindings'
cp "${work}/system.conf" "${conf}" || exit 1

mv "${payload}/boot.scr.sha256" "${work}/selector.sha256" || exit 1
refuse_bundle rk-missing-checksum "${work}/ab/root" 'not a regular file: /usr/lib/ceralive/boot/boot.scr.sha256'
printf '%064d  boot.scr\n' 0 >"${payload}/boot.scr.sha256"
refuse_bundle rk-wrong-checksum "${work}/ab/root" 'with a matching checksum'
cp "${work}/selector.sha256" "${payload}/boot.scr.sha256" || exit 1
mv "${payload}/boot.scr" "${payload}/original.scr" || exit 1
ln -s original.scr "${payload}/boot.scr" || exit 1
refuse_bundle rk-symlink-selector "${work}/ab/root" 'not a regular file: /usr/lib/ceralive/boot/boot.scr'
mv -f "${payload}/original.scr" "${payload}/boot.scr" || exit 1

bench_tree="${work}/bench/root"
bench_payload="${bench_tree}/usr/lib/ceralive/boot"
CERALIVE_BENCH_LABELS=1 ROOT="${bench_tree}" bash "${install_boot}" rootfs >"${work}/bench.log" 2>&1 &&
  CERALIVE_BENCH_LABELS=1 bash "${install_boot}" boot-payload "${bench_payload}" >>"${work}/bench.log" 2>&1 ||
  { cat "${work}/bench.log"; exit 1; }
printf 'PARTLABEL=xdata /data ext4 defaults,noatime,nofail,x-systemd.growfs 0 2\n' >>"${bench_tree}/etc/fstab"
CERALIVE_BENCH_LABELS=1 capture_bundle rk-bench "${BOARD_ID}" "${bench_tree}" \
  && ok 'the installer-rendered bench selector reaches signing for bench labels' \
  || bad "bench selector bundle rejected: $(<"${work}/rk-bench.build.log")"
mv "${bench_payload}" "${work}/bench-selector" || exit 1
CERALIVE_BENCH_LABELS=1 capture_bundle rk-bench-no-selector "${BOARD_ID}" "${bench_tree}" \
  && ok 'a bench rootfs without a selector reaches signing for bench labels' \
  || bad "bench bundle without selector rejected: $(<"${work}/rk-bench-no-selector.build.log")"
mv "${work}/bench-selector" "${bench_payload}" || exit 1

# Keep the selector, if present, correct for the signing policy. Only the
# rootfs configuration comes from the opposite layout.
for direction in prod-selector-bench-root bench-selector-prod-root; do
  policy=0 root="${bench_tree}" selector="${work}/ab/fat/boot.scr"
  if [[ "${direction}" == bench-selector-prod-root ]]; then
    policy=1 root="${work}/ab/root" selector="${bench_payload}/boot.scr"
  fi
  mixed="${work}/${direction}/root"
  mkdir -p "${mixed}"
  cp -a "${root}/." "${mixed}/" || exit 1
  mixed_payload="${mixed}/usr/lib/ceralive/boot"
  mkdir -p "${mixed_payload}"
  cp "${selector}" "${mixed_payload}/boot.scr" || exit 1
  (cd "${mixed_payload}" && sha256sum boot.scr >boot.scr.sha256) || exit 1
  CERALIVE_BENCH_LABELS="${policy}" refuse_bundle "${direction}" "${mixed}" \
    'partition-label policy mismatch in /etc/rauc/system.conf'
  rm "${mixed_payload}/boot.scr" "${mixed_payload}/boot.scr.sha256" || exit 1
  CERALIVE_BENCH_LABELS="${policy}" refuse_bundle "${direction}-no-selector" "${mixed}" \
    'partition-label policy mismatch in /etc/rauc/system.conf'
done

# Exercise each reference on its own so rejection of one bad file cannot hide
# acceptance of another. These fixtures deliberately omit the selector.
for fault in slot-a slot-b slot-device-duplicate slot-device-format slot-bootname slot-third \
  cert-device data-directory boot data boot-duplicate boot-ro boot-wrong-target data-missing; do
  root="${work}/label-${fault}/root"
  mkdir -p "${root}"
  cp -a "${work}/ab/root/." "${root}/" || exit 1
  rm -rf -- "${root}/usr/lib/ceralive/boot"
  conf="${root}/etc/rauc/system.conf"
  fstab="${root}/etc/fstab"
  expected=/etc/rauc/system.conf
  case "${fault}" in
    slot-a) sed -i 's|by-partlabel/rootfs_a$|by-partlabel/xrootfs_a|' "${conf}" ;;
    slot-b) sed -i 's|by-partlabel/rootfs_b$|by-partlabel/rootfs_a|' "${conf}" ;;
    slot-device-duplicate) sed -i '/^device=.*\/rootfs_b$/a device=/dev/disk/by-partlabel/xrootfs_b' "${conf}" ;;
    slot-device-format) sed -i 's|^device=/dev/disk/by-partlabel/rootfs_a$|device = /dev/disk/by-partlabel/rootfs_a|' "${conf}" ;;
    slot-bootname) sed -i 's/^bootname=B$/bootname=A/' "${conf}" ;;
    slot-third) printf '\n[slot.rootfs.2]\ndevice=/dev/disk/by-partlabel/xrootfs_b\ntype=ext4\nbootname=C\n' >>"${conf}" ;;
    cert-device) sed -i 's|^device=/data/ceralive/certs/\.rauc-certs-slot$|device=/dev/disk/by-partlabel/rootfs_a|' "${conf}" ;;
    data-directory) sed -i 's|^data-directory=/data/ceralive/rauc$|data-directory=/boot/rauc|' "${conf}" ;;
    *) expected=/etc/fstab
       case "${fault}" in
         boot) sed -i 's/^PARTLABEL=boot /PARTLABEL=xboot /' "${fstab}" ;;
         data) sed -i 's/^PARTLABEL=data /PARTLABEL=xdata /' "${fstab}" ;;
         boot-duplicate) printf 'UUID=wrong /boot/ vfat rw 0 2\n' >>"${fstab}" ;;
         boot-ro) sed -i 's/ vfat rw,/ vfat ro,/' "${fstab}" ;;
         boot-wrong-target) printf 'PARTLABEL=xboot /mnt/boot vfat rw 0 2\n' >>"${fstab}" ;;
         data-missing) sed -i '/^PARTLABEL=data /d' "${fstab}" ;;
       esac ;;
  esac
  refuse_bundle "rk-label-${fault}" "${root}" "partition-label policy mismatch in ${expected}"
done
refuse_bundle rk-missing-slot-b "${work}/single/root" 'partition-label policy mismatch in /etc/rauc/system.conf'
SINGLE_SLOT_FALLBACK=true refuse_bundle rk-unexpected-slot-b "${work}/ab/root" \
  'partition-label policy mismatch in /etc/rauc/system.conf'
cp "${bench_payload}/boot.scr" "${bench_payload}/boot.scr.sha256" "${payload}/" || exit 1
refuse_bundle rk-bench-in-production "${work}/ab/root" 'boot.scr body does not match the approved selector'
cp "${work}/ab/fat/boot.scr" "${bench_payload}/" || exit 1
(cd "${bench_payload}" && sha256sum boot.scr >boot.scr.sha256)
CERALIVE_BENCH_LABELS=1 refuse_bundle rk-production-on-bench "${bench_tree}" 'boot.scr body does not match the approved selector'

cp "${work}/legacy.scr" "${payload}/boot.scr"
(cd "${payload}" && sha256sum boot.scr >boot.scr.sha256)
if ! capture_bundle rk-legacy-selector "${BOARD_ID}" "${work}/ab/root" &&
   [[ ! -e "${work}/rk-legacy-selector.content" ]] &&
   grep -q 'payload is not a verified v3 selector' "${work}/rk-legacy-selector.build.log"; then
  ok 'legacy selector with a matching checksum is refused before signing'
else
  bad 'legacy selector payload was not refused before signing'
fi
rm -rf -- "${payload}"
mkdir -p "${payload}" || exit 1
capture_bundle rk-empty-selector-dir "${BOARD_ID}" "${work}/ab/root" \
  && ok 'an empty selector directory still permits an update that leaves the live selector in place' \
  || bad "empty selector directory rejected: $(<"${work}/rk-empty-selector-dir.build.log")"
rmdir "${payload}" || exit 1
ln -s /boot "${payload}" || exit 1
refuse_bundle rk-symlink-selector-dir "${work}/ab/root" 'selector lookup failed or is not a directory'
rm "${payload}" || exit 1
if ! capture_bundle rk-legacy-root "${BOARD_ID}" "${work}/old" &&
   [[ ! -e "${work}/rk-legacy-root.content" ]] &&
   grep -q 'rootfs lacks the current v3' "${work}/rk-legacy-root.build.log"; then
  ok 'pre-v3 rootfs is refused before signing'
else
  bad 'pre-v3 rootfs was not refused before signing'
fi

pre_journal() { # <state> <target slot> <running slot>
  local kernel=linux-image-7.2.0-ceralive-rk3588 id=11111111-1111-4111-8111-111111111111
  rm -rf -- "${pre_state}"; mkdir "${pre_state}"
  printf '{"schema":1,"attempt":"%s","package":"%s","version":"7.2.0-ceralive2","deb_sha256":"%064d","target_slot":"%s","booted_slot_at_stage":"%s","boot_id_at_activation":"%s","state":"%s","reason":null,"timestamps":{"staging":"2026-10-01T00:00:00Z","staged":"2026-10-01T00:00:01Z"}}\n' \
    "${id}" "${kernel}" 0 "$2" "$3" "${id}" "$1" >"${pre_state}/kernel-state.json"
}

# With a fourth argument the case runs on a v3 root, where an armed kernel and its
# records already wait on slot B. A refused bundle must leave all of them alone.
run_case() {
  local name="$1" layout="$2" expected="$3" pending="${4:-}" root="${work}/old" content="${work}/rk.content"
  local before after rc sys="${COMPATIBLE_STRING}"
  if [[ -n "${pending}" ]]; then root="${work}/${layout}/root"; fi
  rm -f -- "${CERALIVE_BOOT_DIR}/"*
  cp -a -- "${work}/${layout}/fat/." "${CERALIVE_BOOT_DIR}/"
  export TEST_FAT='179:1 vfat /' TEST_ROOT='179:2'
  unset TEST_NO_PARTN
  inventory "${layout}"
  local -x FIXTURE_PREFIX='' FIXTURE_SLOT=a FIXTURE_PARENT_B=fixture
  if [[ "${layout}" == single ]]; then content="${work}/rk-single.content"; fi
  case "${name}" in
    wrong-geometry) FIXTURE_PARENT_B=other ;;
    legacy-record) rm "${CERALIVE_BOOT_DIR}/"boot_state.[12]
      printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=3\nBOOT_B_LEFT=3\n' >"${CERALIVE_BOOT_DIR}/boot_state.txt" ;;
    version-2-record) rm "${CERALIVE_BOOT_DIR}/"boot_state.[12]
      python3 -I "${repo}/tests/lib/uboot-env-c.py" export 1000 "${CERALIVE_BOOT_DIR}/boot_state.txt" \
        BOOT_STATE_VERSION=2 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3 ;;
    legacy-selector) cp "${work}/legacy.scr" "${CERALIVE_BOOT_DIR}/boot.scr" ;;
    missing-record) rm "${CERALIVE_BOOT_DIR}/"boot_state.[12] ;;
    one-record-copy) rm "${CERALIVE_BOOT_DIR}/boot_state.1" ;;
    bad-record-crc)
      for n in 1 2; do printf 2 | dd of="${CERALIVE_BOOT_DIR}/boot_state.${n}" bs=1 seek=16 conv=notrunc status=none; done ;;
    bad-script-crc) printf X | dd of="${CERALIVE_BOOT_DIR}/boot.scr" bs=1 seek=75 conv=notrunc status=none ;;
    no-mount) TEST_FAT='' ;;
    bind-subdir) TEST_FAT='179:1 vfat /subdir' ;;
    other-disk) TEST_FAT='179:9 vfat /'; printf '179:9 part mmcblk1 1 boot\n' >>"${TEST_INVENTORY}" ;;
    ambiguous-slot) printf '179:10 part mmcblk1 2 rootfs_a\n' >>"${TEST_INVENTORY}" ;;
    partn-unavailable) export TEST_NO_PARTN=1 ;;
    production-bundle-on-bench)
      FIXTURE_PREFIX=x; sed -i -E 's/(boot|rootfs_[ab])$/x\1/' "${TEST_INVENTORY}" ;;
    bench-bundle-on-production) content="${work}/rk-bench.content" ;;
    undeclared-labels) content="${work}/undeclared.content" ;;
    unlisted-a|unlisted-b|listed-b|bench-b)
      local order=B unlisted=A
      case "${name}" in
        unlisted-b) TEST_ROOT='179:3'; order=A; unlisted=B ;;
        listed-b) TEST_ROOT='179:3'; FIXTURE_SLOT=b ;;
        bench-b) TEST_ROOT='179:3'; FIXTURE_SLOT=b; FIXTURE_PREFIX=x; content="${work}/rk-bench.content"
          sed -i -E 's/(boot|rootfs_[ab])$/x\1/' "${TEST_INVENTORY}" ;;
      esac
      # A slot can only be dropped once the other one is confirmed.
      local step
      for step in "set-primary ${order}" "mark-good ${order}" "set-state ${unlisted} bad"; do
        # shellcheck disable=SC2086
        CERALIVE_BOOT_STATE_FILE="${CERALIVE_BOOT_DIR}/boot_state" \
          bash "${repo}/mkosi/platform/boot/ceralive-boot-state.sh" ${step} >/dev/null || exit 1
      done ;;
    wrong-board) sys=ceralive-orangepi5-plus ;;
    old-bundle) root="${work}/${layout}/root"; content="${work}/old.content" ;;
    cert-rotation) root="${work}/${layout}/root"; content="${work}/cert.content" ;;
    mixed-bundle) root="${work}/${layout}/root"; content="${work}/mixed.content" ;;
    fresh) root="${work}/${layout}/root" ;;
  esac
  before="$(snapshot)"
  if [[ -n "${pending}" ]]; then
    pre_state="${work}/state" pre_journal armed B A
    : >"${work}/state/activation-armed"
    printf '{"status":"pending"}\n' >"${work}/state/slot-overlay-B.json"
    before+="$(waiting)"
  fi
  dispatch "${root}" "${content}" "${sys}" >"${work}/verdict" 2>&1; rc=$?
  unset TEST_NO_PARTN
  after="$(snapshot)"
  if [[ -n "${pending}" ]]; then after+="$(waiting)"; name="waiting update, ${name}"; fi
  if [[ -z "${expected}" ]]; then
    [[ "${rc}" == 0 && "${before}" != "${after}" && -f "${CERALIVE_BOOT_DIR}/slot" ]] \
      && ok "${name}/${layout}: passes admission" || bad "${name}/${layout}: rc=${rc} $(cat "${work}/verdict")"
  else
    [[ "${rc}" != 0 && "${before}" == "${after}" ]] && grep -Fq "${expected}" "${work}/verdict" \
      && ok "${name}/${layout}: ${expected}, modeled write path not reached" \
      || bad "${name}/${layout}: wanted ${expected} before modeled writes, rc=${rc} $(cat "${work}/verdict")"
  fi
}

run_case legacy-record ab is13_boot_record_requires_reflash
run_case legacy-selector ab is13_boot_selector_requires_reflash
run_case missing-record ab is13_boot_record_requires_reflash
run_case version-2-record ab is13_boot_record_requires_reflash
run_case one-record-copy ab ''
run_case bad-record-crc ab is13_boot_record_requires_reflash
run_case bad-script-crc ab is13_boot_selector_requires_reflash
for name in no-mount bind-subdir other-disk ambiguous-slot partn-unavailable; do
  run_case "${name}" ab is13_boot_media_unverified
done
run_case wrong-board ab is13_bundle_incompatible
run_case old-bundle ab is13_bundle_generation_refused
run_case old-bundle single is13_bundle_generation_refused
run_case mixed-bundle ab is13_bundle_generation_refused
run_case cert-rotation ab ''
run_case fresh ab ''
run_case wrong-geometry ab 'Unsupported root partition geometry'
run_case fresh single ''
run_case unlisted-a ab is13_booted_slot_not_admitted
run_case unlisted-b ab is13_booted_slot_not_admitted
run_case listed-b ab ''
run_case bench-b ab ''
# The label set of the bundle and of the device must be the same one.
cp -a -- "${work}/rk.content" "${work}/undeclared.content" || exit 1
rm -f -- "${work}/undeclared.content/boot-partlabel"
for name in production-bundle-on-bench bench-bundle-on-production undeclared-labels; do
  run_case "${name}" ab is13_bundle_partition_labels_mismatch
  [[ "$(wc -l <"${work}/verdict")" == 1 ]] && ok "${name}: one reason line" || bad "${name}: $(<"${work}/verdict")"
done

# The same refusals on a v3 root, with an update already waiting there.
while read -r name code; do
  run_case "${name}" ab "${code}" pending
  [[ "$(grep -c '^<< error ' "${work}/verdict")/$(wc -l <"${work}/verdict")" == 1/1 ]] \
    && ok "waiting update, ${name}: one reason line" || bad "waiting update, ${name}: $(<"${work}/verdict")"
done <<'EOF'
production-bundle-on-bench is13_bundle_partition_labels_mismatch
bench-bundle-on-production is13_bundle_partition_labels_mismatch
undeclared-labels is13_bundle_partition_labels_mismatch
wrong-board is13_bundle_incompatible
legacy-selector is13_boot_selector_requires_reflash
missing-record is13_boot_record_requires_reflash
no-mount is13_boot_media_unverified
unlisted-a is13_booted_slot_not_admitted
wrong-geometry Unsupported
old-bundle is13_bundle_generation_refused
EOF
run_case fresh ab '' pending
[[ ! -e "${work}/state/activation-armed" && ! -e "${work}/state/slot-overlay-B.json" ]] &&
  grep -q '"state":"failed"' "${work}/state/kernel-state.json" \
  && ok 'an accepted bundle retires the waiting update' || bad 'the waiting update outlived an accepted bundle'

# Every pre-install refusal prints exactly one line on RAUC's handler channel: why.
pre_state="${work}/pre-state"
pre_install() {
  env RAUC_META_CERALIVE_BOOT_STATE_VERSION=3 RAUC_TARGET_SLOTS=1 RAUC_SLOT_CLASS_1=rootfs \
    RAUC_IMAGE_CLASS_1=rootfs RAUC_SLOT_BOOTNAME_1=B RAUC_CURRENT_BOOTNAME=A \
    CERALIVE_UPDATE_STATE_DIR="${pre_state}" CERALIVE_ACTIVATION_LOCK="${work}/pre.lock" \
    CERALIVE_KERNEL_STATE_LIB="${repo}/mkosi/runtime/ceralive-kernel-state-lib.sh" \
    RAUC_SYSTEM_CONFIG="${work}/dispatch.conf" RAUC_BUNDLE_MOUNT_POINT="${work}/accept" "$@" \
    bash "${repo}/mkosi/platform/boot/rauc-pre-install"
}
pre_refusal() {
  local name="$1" reason="$2" out rc; shift 2
  out="$(pre_install "$@" 2>"${work}/pre.err")"; rc=$?
  [[ "${rc}" == 1 && "${out}" == "<< error ${reason}"* && "${out}" != *$'\n'* ]] \
    && ok "pre-install ${name}: one reason line" || bad "pre-install ${name}: rc=${rc} ${out} $(<"${work}/pre.err")"
}
mkdir "${work}/accept"
printf '#!/bin/sh\n' >"${work}/accept/install-check.sh"; chmod +x "${work}/accept/install-check.sh"
pre_refusal wrong-target 'The bundle targets are not the slots of this device.' RAUC_SLOT_BOOTNAME_1=A
pre_refusal no-bundle-check '' RAUC_BUNDLE_MOUNT_POINT="${work}/nothing"
pre_refusal no-system-config 'The RAUC system configuration cannot be read.' RAUC_SYSTEM_CONFIG="${work}/nothing"
pre_refusal older-bundle is13_bundle_generation_refused RAUC_META_CERALIVE_BOOT_STATE_VERSION=2
ln -s "${work}" "${pre_state}"
pre_refusal state-directory 'The update state directory on /data is not available.'
rm "${pre_state}"; mkdir "${pre_state}"
exec 8>"${work}/pre.lock"
flock 8
pre_refusal busy-lock 'Another process holds the activation lock.'
exec 8>&-
printf '{' >"${pre_state}/kernel-state.json"
pre_refusal damaged-journal 'The kernel journal cannot be read.'
pre_journal activated A B
pre_refusal running-trial 'The running slot is an unconfirmed kernel trial.'
pre_journal staged B A
pre_refusal unflushed-kernel 'The waiting kernel update could not be retired.' SYNC_BIN=false
rm "${pre_state}/kernel-state.json"
# An OS update waits on B. A refusal at the last flush must leave it armed.
printf '"B"\n' >"${pre_state}/activation-armed"
printf '{"status":"confirmed"}\n' >"${pre_state}/slot-overlay-B.json"
before="$(cd "${pre_state}" && find . -printf '%P %y %m\n' | sort && sha256sum activation-armed slot-overlay-B.json)"
pre_refusal unflushed-records 'The records of the target slot could not be retired.' SYNC_BIN=false
[[ "$(cd "${pre_state}" && find . -printf '%P %y %m\n' | sort && sha256sum activation-armed slot-overlay-B.json)" == "${before}" ]] \
  && ok 'pre-install unflushed-records: the waiting update stays armed' || bad "pre-install unflushed-records: $(ls -la "${pre_state}")"
out="$(pre_install 2>&1)" && [[ -z "${out}" && ! -e "${pre_state}/activation-armed" && ! -e "${pre_state}/slot-overlay-B.json" &&
  ! -e "${pre_state}/.retiring" ]] && ok 'pre-install admission retires a waiting OS update' || bad "pre-install retirement: ${out}"
# After the flush the retirement is durable: failing to delete what was set aside is no refusal.
mkdir "${work}/rm-fails"
printf '%s\n' '#!/bin/bash' '[[ $* != *.retiring || ! -d ${*: -1} ]] || exit 1' 'exec /usr/bin/rm "$@"' >"${work}/rm-fails/rm"
chmod +x "${work}/rm-fails/rm"
printf '"B"\n' >"${pre_state}/activation-armed"
out="$(pre_install PATH="${work}/rm-fails:${PATH}" 2>&1)" && [[ -z "${out}" && ! -e "${pre_state}/activation-armed" &&
  -d "${pre_state}/.retiring" ]] && out="$(pre_install 2>&1)" && [[ ! -e "${pre_state}/.retiring" ]] \
  && ok 'pre-install: a leftover set-aside folder admits, and the next run removes it' || bad "pre-install leftover: ${out}"
pre_journal staged B A
out="$(pre_install 2>&1)" && [[ -z "${out}" ]] && grep -q '"state":"failed"' "${pre_state}/kernel-state.json" \
  && ok 'pre-install admission prints nothing and retires the waiting kernel' || bad "pre-install admission: ${out}"

manifest="${work}/x86.content/manifest.raucm"
[[ "$(field "${manifest}" hooks hooks)" == install-check &&
   "$(field "${manifest}" hooks filename)" == layout-check &&
   -z "$(field "${manifest}" meta.ceralive boot-state-version)" ]] &&
  cmp "${work}/x86.content/layout-check" "${repo}/mkosi/runtime/ceralive-layout-install-check.sh" \
  && ok 'factory x86 runs only the layout check' || bad 'unexpected factory x86 admission'
manifest="${work}/x86-single.content/manifest.raucm"
[[ -z "$(field "${manifest}" hooks hooks)" &&
   -z "$(field "${manifest}" meta.ceralive boot-state-version)" ]] \
  && ok 'x86 has no RK3588 admission hook or generation metadata' || bad 'x86 entered the RK3588 lane'
printf 'RESULT: %d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" == 0 ]]
