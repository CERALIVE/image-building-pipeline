#!/usr/bin/env bash
#
# tests/boot-script-sync.test.sh — the boot.scr field-update path: the device script
# (ceralive-boot-script-sync), the build side (install-boot.sh boot-payload) and the
# slot-image injection (inject_boot_payload). Needs no root and no hardware; it does
# need mkimage, mke2fs, debugfs and e2fsck, which the CI job installs.
#
# contract-test profile (docs/shell-profiles.md): `set -uo pipefail`, no `-e`.
#
# shellcheck shell=bash

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
# shellcheck source=lib/assertions.sh
source "${HERE}/lib/assertions.sh"
# shellcheck source=lib/boot-scr-sim.sh
source "${HERE}/lib/boot-scr-sim.sh"

SYNC="${ROOT}/mkosi/runtime/ceralive-boot-script-sync.sh"
UNIT="${ROOT}/mkosi/runtime/ceralive-boot-script-sync.service"
INSTALL_BOOT="${ROOT}/mkosi/platform/boot/install-boot.sh"
BOOT_ABI="${ROOT}/mkosi/platform/boot/boot-script-abi.sh"
STATE_HELPER="${ROOT}/mkosi/platform/boot/ceralive-boot-state.sh"

for tool in mkimage mke2fs debugfs e2fsck; do
  command -v "${tool}" >/dev/null 2>&1 || { printf 'FAIL: %s is required\n' "${tool}" >&2; exit 1; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

hdr() { head -c 64 /dev/zero | tr '\0' "$1"; }
mkscr() { { hdr "$1"; printf '%s\n' "$2"; } >"$3"; }
selector() { printf '# selector %s\nsetenv loadaddr 0x00c00000\n%s\n' "$1" "${2:+setenv cera_state_version $2}"; }
record() { CERALIVE_BOOT_STATE_FILE="${D}/boot/boot_state" bash "${STATE_HELPER}" "$@"; }
compile_selector() {
  printf '%s\n' "$1" >"${D}/selector.cmd"
  mkimage -A arm64 -O linux -T script -C none -n "${3:-Sync fixture}" -d "${D}/selector.cmd" "$2" >/dev/null
}

fixture() {
  D="$(mktemp -d "${WORK}/case.XXXXXX")"
  mkdir -p "${D}/src" "${D}/boot"
  record init >/dev/null || exit 1
  compile_selector "$(selector new 3)" "${D}/src/boot.scr" || exit 1
  (cd "${D}/src" && sha256sum boot.scr >boot.scr.sha256)
  compile_selector "$(selector old 3)" "${D}/boot/boot.scr" || exit 1
  cp "${D}/boot/boot.scr" "${D}/old.scr"
  printf '#!/bin/sh\necho "vfat rw,relatime"\n' >"${D}/findmnt"
  chmod +x "${D}/findmnt"
}

run_sync() {
  env CERALIVE_BOOT_SCRIPT_SRC="${D}/src/boot.scr" CERALIVE_BOOT_DIR="${D}/boot" \
    CERALIVE_ACTIVATION_ARMED="${D}/armed" CERALIVE_FINDMNT_BIN="${D}/findmnt" \
    CERALIVE_ACTIVATION_LOCK="${D}/lock" \
    CERALIVE_BOOT_STATE_BIN="${STATE_HELPER}" CERALIVE_BOOT_SCRIPT_ABI="${BOOT_ABI}" \
    "$@" bash "${SYNC}" >"${D}/out" 2>&1
}

echo "== device script"

fixture
run_sync; rc=$?
{ [[ ${rc} -eq 0 ]] && cmp -s "${D}/src/boot.scr" "${D}/boot/boot.scr" \
  && cmp -s "${D}/old.scr" "${D}/boot/boot.scr.prev" && [[ ! -e "${D}/boot/boot.scr.new" ]]; } \
  && ok "a different selector is replaced byte for byte, the old one kept, no .new left" \
  || bad "replace case (rc=${rc}): $(cat "${D}/out")"

fixture
printf '#!/bin/bash\n[[ "$*" != "-- $CERALIVE_BOOT_DIR/boot.scr" ]] || exit 1\nexec /usr/bin/sync "$@"\n' >"${D}/sync"
chmod +x "${D}/sync"
run_sync PATH="${D}:${PATH}"; rc=$?
[[ $rc == 1 ]] && grep -qF 'cannot flush storage' "${D}/out" && cmp -s "${D}/old.scr" "${D}/boot/boot.scr.prev" \
  && ok "failed storage flush after replacement reports failure and keeps the previous copy" \
  || bad "selector flush failure (rc=${rc}): $(cat "${D}/out")"

fixture
compile_selector "$(selector new 3)" "${D}/boot/boot.scr" 'Different image name'
! cmp -s "${D}/src/boot.scr" "${D}/boot/boot.scr" || exit 1
cp "${D}/boot/boot.scr" "${D}/before.scr"
run_sync; rc=$?
{ [[ ${rc} -eq 0 ]] && cmp -s "${D}/before.scr" "${D}/boot/boot.scr" && [[ ! -e "${D}/boot/boot.scr.prev" ]]; } \
  && ok "the same body under a different mkimage header is current: no write, no backup" \
  || bad "same-body case (rc=${rc}): $(cat "${D}/out")"

fixture
compile_selector "$(selector new 3)" "${D}/boot/boot.scr" 'Different image name'
printf 'junk' >"${D}/boot/boot.scr.new"
run_sync; rc=$?
{ [[ ${rc} -eq 0 ]] && [[ ! -e "${D}/boot/boot.scr.new" ]]; } \
  && ok "a stale boot.scr.new from a power cut is removed" \
  || bad "stale .new case (rc=${rc})"

fixture
printf '%064d  boot.scr\n' 0 >"${D}/src/boot.scr.sha256"
run_sync; rc=$?
{ [[ ${rc} -eq 1 ]] && cmp -s "${D}/old.scr" "${D}/boot/boot.scr"; } \
  && ok "a shipped boot.scr that fails its checksum is refused, the live one untouched" \
  || bad "checksum case (rc=${rc})"

fixture
: >"${D}/armed"
run_sync; rc=$?
{ [[ ${rc} -eq 0 ]] && cmp -s "${D}/old.scr" "${D}/boot/boot.scr"; } \
  && ok "an armed kernel activation defers the sync" \
  || bad "armed case (rc=${rc})"

fixture
rm -f "${D}/boot/boot.scr"
run_sync; rc=$?
{ [[ ${rc} -eq 1 ]] && [[ ! -e "${D}/boot/boot.scr" ]]; } \
  && ok "an absent /boot/boot.scr is never created" \
  || bad "absent target case (rc=${rc})"

for info in "ext4 rw,relatime" "vfat ro,relatime"; do
  fixture
  printf '#!/bin/sh\necho "%s"\n' "${info}" >"${D}/findmnt"
  run_sync; rc=$?
  { [[ ${rc} -eq 1 ]] && cmp -s "${D}/old.scr" "${D}/boot/boot.scr"; } \
    && ok "refuses a boot mount reported as '${info}'" \
    || bad "mount case '${info}' (rc=${rc})"
done

fixture
rm -f "${D}/src/boot.scr"
run_sync; rc=$?
[[ ${rc} -eq 0 ]] && ok "an image that ships no boot.scr is a clean no-op" || bad "no-source case (rc=${rc})"

fixture
printf '#!/bin/bash\ncp "$@" && printf X >>"${@: -1}"\n' >"${D}/cp-corrupt"
chmod +x "${D}/cp-corrupt"
run_sync CERALIVE_BOOT_SCRIPT_CP_BIN="${D}/cp-corrupt"; rc=$?
{ [[ ${rc} -eq 1 ]] && cmp -s "${D}/old.scr" "${D}/boot/boot.scr" && [[ ! -e "${D}/boot/boot.scr.new" ]]; } \
  && ok "a bad readback of the new file leaves the live boot.scr untouched" \
  || bad "cp-corrupt case (rc=${rc}): $(cat "${D}/out")"

fixture
cat >"${D}/mv-corrupt" <<'EOF'
#!/bin/bash
flag="$(dirname "$0")/mv.once"
if [[ ! -e "${flag}" ]]; then : >"${flag}"; mv "$@" && printf X >>"${@: -1}"; else mv "$@"; fi
EOF
chmod +x "${D}/mv-corrupt"
run_sync CERALIVE_BOOT_SCRIPT_MV_BIN="${D}/mv-corrupt"; rc=$?
{ [[ ${rc} -eq 1 ]] && cmp -s "${D}/old.scr" "${D}/boot/boot.scr" && [[ ! -e "${D}/boot/boot.scr.new" ]]; } \
  && ok "a bad readback after the rename restores the previous boot.scr" \
  || bad "mv-corrupt case (rc=${rc}): $(cat "${D}/out")"

fixture
printf '#!/bin/bash\nmv "$@" && printf X >>"${@: -1}"\n' >"${D}/mv-always-corrupt"
chmod +x "${D}/mv-always-corrupt"
run_sync CERALIVE_BOOT_SCRIPT_MV_BIN="${D}/mv-always-corrupt"; rc=$?
{ [[ ${rc} -eq 2 ]] && ! cmp -s "${D}/old.scr" "${D}/boot/boot.scr" && cmp -s "${D}/old.scr" "${D}/boot/boot.scr.prev"; } \
  && ok "a restore that also fails exits 2 and keeps the previous copy" \
  || bad "failed-restore case (rc=${rc}): $(cat "${D}/out")"

fixture
exec {lk}>"${D}/lock"; flock "${lk}"
run_sync CERALIVE_ACTIVATION_LOCK_WAIT=1; rc=$?
exec {lk}>&-
{ [[ ${rc} -eq 0 ]] && cmp -s "${D}/old.scr" "${D}/boot/boot.scr" && [[ ! -e "${D}/boot/boot.scr.prev" ]]; } \
  && ok "while an activation holds the lock the boot partition is not touched" \
  || bad "lock-held case (rc=${rc}): $(cat "${D}/out")"

echo "== record version guard"

live() { mkscr O "$1" "${D}/boot/boot.scr"; cp "${D}/boot/boot.scr" "${D}/old.scr"; }
unchanged() { cmp -s "${D}/old.scr" "${D}/boot/boot.scr" && [[ ! -e "${D}/boot/boot.scr.prev" && ! -e "${D}/boot/boot.scr.new" ]]; }

# A rollback-era or stale payload must never take a checked-record selector back to
# one that rebuilds defaults from a damaged record.
for case in 3:legacy 3:2 4:3; do
  fixture
  compile_selector "$(selector live "${case%%:*}")" "${D}/boot/boot.scr"
  cp "${D}/boot/boot.scr" "${D}/old.scr"
  shipped="${case#*:}"; [[ "${shipped}" != legacy ]] || shipped=""
  compile_selector "$(selector shipped "${shipped}")" "${D}/src/boot.scr"
  (cd "${D}/src" && sha256sum boot.scr >boot.scr.sha256)
  run_sync; rc=$?
  { [[ ${rc} -eq 1 ]] && unchanged && grep -q 'cannot verify both v3 selector images' "${D}/out"; } \
    && ok "a version-${case%%:*} selector is never replaced by a ${case#*:} one" \
    || bad "downgrade ${case} (rc=${rc}): $(cat "${D}/out")"
done

# A v3 record alone is not a freshly flashed v3 selector/record pair.
fixture
compile_selector "$(selector live)" "${D}/boot/boot.scr"
cp "${D}/boot/boot.scr" "${D}/old.scr"
run_sync; rc=$?
{ [[ ${rc} -eq 1 ]] && unchanged; } \
  && ok "a legacy selector stays untouched even when the record reads as version 3" \
  || bad "legacy selector is replaced over a v3 record (rc=${rc}): $(cat "${D}/out")"
compile_selector "$(selector shipped)" "${D}/src/boot.scr"
(cd "${D}/src" && sha256sum boot.scr >boot.scr.sha256)
boot_record_copy "${D}/boot/boot_state" "${D}/record.before"
run_sync; rc=$?
{ [[ ${rc} -eq 1 ]] && unchanged && boot_record_same "${D}/record.before" "${D}/boot/boot_state"; } \
  && ok "two valid legacy selector images cannot bypass v3 record admission" \
  || bad "two legacy selectors bypassed record admission (rc=${rc}): $(cat "${D}/out")"
for state in legacy-text version-2 missing; do
  fixture
  rm "${D}/boot/"boot_state.[12]
  case "${state}" in
    legacy-text) printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=3\nBOOT_B_LEFT=3\n' | tee "${D}/boot/boot_state.1" >"${D}/boot/boot_state.2" ;;
    version-2) boot_record "${D}/boot/boot_state.txt" BOOT_STATE_VERSION=2 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3 ;;
  esac
  run_sync; rc=$?
  { [[ ${rc} -eq 1 ]] && unchanged && grep -q 'would stop automatic boot' "${D}/out"; } \
    && ok "no version-3 selector over a ${state} record" \
    || bad "upgrade over ${state} record (rc=${rc}): $(cat "${D}/out")"
done
fixture
compile_selector "$(selector live 3)" "${D}/boot/boot.scr"
compile_selector "$(selector shipped 3)" "${D}/src/boot.scr"
(cd "${D}/src" && sha256sum boot.scr >boot.scr.sha256)
run_sync; rc=$?
{ [[ ${rc} -eq 0 ]] && cmp -s "${D}/src/boot.scr" "${D}/boot/boot.scr"; } \
  && ok "a changed selector of the same record version is still updated" \
  || bad "same-version update (rc=${rc}): $(cat "${D}/out")"

fixture
live "$(selector corrupt 3)"
run_sync; rc=$?
{ [[ ${rc} -eq 1 ]] && unchanged && grep -q 'cannot verify both v3 selector images' "${D}/out"; } \
  && ok "a marker alone is not a verified v3 selector" || bad "accepted invalid live selector (rc=${rc})"

fixture
compile_selector "$(selector live 3)" "${D}/boot/boot.scr"
cp "${D}/boot/boot.scr" "${D}/valid-live.scr"
compile_selector "$(selector shipped 3)" "${D}/src/boot.scr"
(cd "${D}/src" && sha256sum boot.scr >boot.scr.sha256)
# Change only the descriptive uImage name, not magic, type, lengths or payload.
printf X | dd of="${D}/boot/boot.scr" bs=1 seek=40 conv=notrunc status=none
cmp -s -i 64 "${D}/valid-live.scr" "${D}/boot/boot.scr" &&
  ! cmp -s "${D}/valid-live.scr" "${D}/boot/boot.scr" || exit 1
cp "${D}/boot/boot.scr" "${D}/old.scr"
run_sync; rc=$?
{ [[ ${rc} -eq 1 ]] && unchanged && grep -q 'cannot verify both v3 selector images' "${D}/out"; } \
  && ok "bad uImage header CRC refuses despite intact selector payload" \
  || bad "accepted bad uImage header CRC (rc=${rc})"

echo "== build side: install-boot.sh boot-payload"

BOARD_ENV=(SERIAL_CONSOLE=ttyS2:1500000 DTB_NAME=rockchip/rk3588-rock-5b-plus.dtb
  BOARD_ID=rock-5b-plus COMPATIBLE_STRING=ceralive-rock-5b-plus SINGLE_SLOT_FALLBACK=false)
PAYLOAD="${WORK}/payload"
PARTITION="${WORK}/partition"
env "${BOARD_ENV[@]}" bash "${INSTALL_BOOT}" boot-payload "${PAYLOAD}" >"${WORK}/payload.log" 2>&1; rc=$?
{ [[ ${rc} -eq 0 ]] && [[ -f "${PAYLOAD}/boot.scr" ]] && (cd "${PAYLOAD}" && sha256sum -c boot.scr.sha256 >/dev/null 2>&1) \
  && mkimage -l "${PAYLOAD}/boot.scr" 2>/dev/null | grep -q 'Script'; } \
  && ok "boot-payload writes a compiled script image and a matching SHA-256 line" \
  || bad "boot-payload (rc=${rc}): $(tail -3 "${WORK}/payload.log")"

env "${BOARD_ENV[@]}" bash "${INSTALL_BOOT}" boot-partition "${PARTITION}" >/dev/null 2>&1
cmp -s -i 64 "${PAYLOAD}/boot.scr" "${PARTITION}/boot.scr" \
  && ok "the shipped script has the same body as the one the boot partition gets" \
  || bad "payload body differs from the boot-partition boot.scr"
bash "${BOOT_ABI}" "${PAYLOAD}/boot.scr" \
  && ok "the installed ABI verifier admits the compiled selector as v2" \
  || bad "the compiled boot.scr is not admitted by the ABI verifier"

env "${BOARD_ENV[@]}" bash "${INSTALL_BOOT}" boot-payload >/dev/null 2>&1 \
  && bad "boot-payload accepted a missing destination" \
  || ok "boot-payload requires a destination directory"

mkdir "${WORK}/badbin"
printf '#!/bin/bash\nfor a; do last="$a"; done\nprintf partial >"$last"\nexit 1\n' >"${WORK}/badbin/mkimage"
chmod +x "${WORK}/badbin/mkimage"
env PATH="${WORK}/badbin:${PATH}" "${BOARD_ENV[@]}" bash "${INSTALL_BOOT}" boot-payload "${WORK}/bad-payload" >/dev/null 2>&1; rc=$?
{ [[ ${rc} -ne 0 ]] && [[ ! -e "${WORK}/bad-payload/boot.scr" ]]; } \
  && ok "a failing mkimage fails boot-payload and ships no boot.scr" \
  || bad "boot-payload shipped output after a mkimage failure (rc=${rc})"
env PATH="${WORK}/badbin:${PATH}" "${BOARD_ENV[@]}" bash "${INSTALL_BOOT}" boot-partition "${WORK}/bad-partition" >/dev/null 2>&1 \
  && bad "boot-partition succeeded although mkimage failed" \
  || ok "a failing mkimage fails boot-partition"

echo "== slot image: inject_boot_payload"

TREE="${WORK}/tree"
mkdir -p "${TREE}/usr/lib/ceralive"
printf 'x\n' >"${TREE}/usr/lib/ceralive/marker"
BASE="${WORK}/base.ext4"
truncate -s 16M "${BASE}"
E2FSPROGS_FAKE_TIME=0 mke2fs -q -F -t ext4 -d "${TREE}" "${BASE}" >/dev/null 2>&1

inject() {
  bash -c 'source "$1/lib/common.sh"; source "$1/lib/disk/slot-image.sh"; inject_boot_payload "$2" "$3"' _ "${ROOT}" "$1" "$2"
}

cp "${BASE}" "${WORK}/a.ext4"
SOURCE_DATE_EPOCH=1700000000 inject "${WORK}/a.ext4" "${PAYLOAD}" >"${WORK}/inject.log" 2>&1; rc=$?
stat_out="$(debugfs -R 'stat /usr/lib/ceralive/boot/boot.scr' "${WORK}/a.ext4" 2>/dev/null)"
{ [[ ${rc} -eq 0 ]] \
  && debugfs -R 'cat /usr/lib/ceralive/boot/boot.scr' "${WORK}/a.ext4" 2>/dev/null | cmp -s - "${PAYLOAD}/boot.scr" \
  && debugfs -R 'cat /usr/lib/ceralive/boot/boot.scr.sha256' "${WORK}/a.ext4" 2>/dev/null | cmp -s - "${PAYLOAD}/boot.scr.sha256" \
  && grep -q 'Mode:  0644' <<<"${stat_out}" && grep -qE 'User: +0 +Group: +0' <<<"${stat_out}" \
  && e2fsck -fn "${WORK}/a.ext4" >/dev/null 2>&1; } \
  && ok "the payload lands root-owned 0644 under /usr/lib/ceralive/boot and the filesystem stays clean" \
  || bad "inject (rc=${rc}): $(tail -3 "${WORK}/inject.log")"

cp "${BASE}" "${WORK}/b.ext4"
SOURCE_DATE_EPOCH=1700000000 inject "${WORK}/b.ext4" "${PAYLOAD}" >/dev/null 2>&1
[[ "$(sha256sum <"${WORK}/a.ext4")" == "$(sha256sum <"${WORK}/b.ext4")" ]] \
  && ok "two injections of the same payload give a byte-identical image" \
  || bad "injection is not reproducible"

mkdir -p "${WORK}/partial"
cp "${PAYLOAD}/boot.scr" "${WORK}/partial/"
cp "${BASE}" "${WORK}/c.ext4"
inject "${WORK}/c.ext4" "${WORK}/partial" >/dev/null 2>&1 \
  && bad "an incomplete payload was accepted" \
  || ok "an incomplete payload is refused"

echo "== wiring"

grep -qF 'setup_boot_script_sync() {' "${ROOT}/mkosi/customize/postinst.d/persistence.sh" \
  && grep -qE '^  setup_boot_script_sync$' "${ROOT}/mkosi/customize/postinst.d/services.sh" \
  && ok "setup_boot_script_sync is defined and called from configure_services" \
  || bad "setup_boot_script_sync is not wired"

{ grep -qxF 'Requires=ceralive-healthcheck.service' "${UNIT}" && grep -qxF 'After=ceralive-healthcheck.service' "${UNIT}" \
  && grep -qxF 'ConditionPathExists=/usr/lib/ceralive/boot/boot.scr' "${UNIT}" && grep -qxF 'WantedBy=multi-user.target' "${UNIT}"; } \
  && ok "the unit needs a successful healthcheck, is inert without a payload and is enabled at boot" \
  || bad "unit gating is wrong"

[[ "$(grep -c 'CERALIVE_BOOT_PAYLOAD_DIR=' "${ROOT}/lib/stages/assemble.sh")" -eq 2 ]] \
  && grep -qF 'inject_boot_payload "${out}" "${CERALIVE_BOOT_PAYLOAD_DIR}"' "${ROOT}/lib/disk/slot-image.sh" \
  && ok "the disk assembly and the bundle build both receive the payload" \
  || bad "payload is not handed to both the disk and the bundle"

printf '\nRESULT: %d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
