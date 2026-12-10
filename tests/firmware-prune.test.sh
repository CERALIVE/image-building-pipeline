#!/usr/bin/env bash
#
# Firmware prune — the contract that says nothing is deleted without proof that
# no installed module can ask for it.
#
# WHY THIS FILE EXISTS. `armbian-firmware` ships blobs for a great many parts an
# RK3588 streaming appliance does not have, and every one of them is carried in
# both RAUC slots and inside every OTA bundle. Deleting them by family NAME is
# the obvious approach and it is the dangerous one: this repository has already
# lost Wi-Fi once to a symbol nobody noticed was off, and a missing firmware file
# fails exactly the same way — at probe time, on a device, with a build log that
# says nothing.
#
# So the shipped prune does not work from a list of "families we believe are
# unused". It reads every installed module with `modinfo -F firmware`, builds the
# real consumer set, and KEEPS — loudly — any candidate family a module can
# actually request. The list of candidates is an input to that check, not the
# decision itself, which is what makes a wrong entry a caught mistake instead of
# a dead radio.
#
# THE PRESERVED FAMILIES ARE STRUCTURAL, NOT INCIDENTAL. brcm/, rtl_bt/, rtw88/,
# rtw89/ and rockchip/ carry the two shipped boards' own Wi-Fi, Bluetooth and SoC
# blobs. mediatek/ and iwlwifi/ are preserved for a different reason: no
# dual-board module/firmware inventory exists yet to judge them, and this suite
# refuses to let "probably unused" become a deletion.
#
# Hardware-free and root-free: the real shipped sweep is sourced and
# driven against synthetic roots
# with a stubbed `modinfo`, plus one leg against the REAL `modinfo` so the flag
# and invocation cannot silently rot.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
POSTINST="${PIPELINE_DIR}/mkosi/mkosi.images/platform/mkosi.postinst"
SWEEP="${PIPELINE_DIR}/mkosi/customize/firmware-sweep.sh"
eval "$(bash "${PIPELINE_DIR}/lib/resolve.sh" rock-5b-plus)"
export FIRMWARE_SWEEP_PREFIXES FIRMWARE_SWEEP_FILES FIRMWARE_PRESERVED_ROOTS

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

PASS=0
FAIL=0
ok()   { PASS=$(( PASS + 1 )); printf 'ok   %s\n' "$*"; }
bad()  { FAIL=$(( FAIL + 1 )); printf 'FAIL %s\n' "$*"; }
check() { if [[ "$1" == "$2" ]]; then ok "$3"; else bad "$3 (want '$1', got '$2')"; fi; }

# The shipped functions, lifted by TEXT so this suite can never drift into
# testing a copy of them.
FNS="${WORK}/fw-fns.sh"
{
  echo 'log() { printf "[platform] %s\n" "$*" >&2; }'
  printf 'source "%s"\n' "${SWEEP}"
} >"${FNS}"

bash -c 'source "$1"; declare -F firmware_sweep firmware_sweep_module_refs' _ "${FNS}" >/dev/null \
  || { echo "FATAL: shipped firmware functions absent"; exit 1; }
bash -n "${FNS}"

# ---------------------------------------------------------------------------
# Fixture: a rootfs carrying every family this contract cares about, plus a
# stubbed `modinfo` whose answer is whatever the caller writes into REFS_FILE.
# ---------------------------------------------------------------------------
FAMILIES=(
  qcom intel ath10k ath11k ath12k updates microchip nvidia tegra renesas
  brcm rtl_bt rtw88 rtw89 rockchip mediatek iwlwifi
)

seed_root() {
  local root="$1"
  rm -rf "${root}"
  local fam
  for fam in "${FAMILIES[@]}"; do
    mkdir -p "${root}/usr/lib/firmware/${fam}"
    printf 'blob\n' >"${root}/usr/lib/firmware/${fam}/${fam}-fw.bin"
  done
  printf 'blob\n' >"${root}/usr/lib/firmware/r8a779x_usb3_rom.mem"
  mkdir -p "${root}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/drivers/net"
  printf 'elf\n' >"${root}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/drivers/net/fake.ko"
}

make_modinfo_stub() {
  local dir="$1" refs="$2"
  mkdir -p "${dir}"
  cat >"${dir}/modinfo" <<EOF
#!/usr/bin/env bash
# Every invocation answers the same recorded reference set.
cat "${refs}"
EOF
  chmod +x "${dir}/modinfo"
}

run_prune() {
  local root="$1" refs="$2"
  local stub="${WORK}/bin.$$"
  make_modinfo_stub "${stub}" "${refs}"
  PATH="${stub}:${PATH}" BUILDROOT="${root}" \
    bash -c "set -euo pipefail; source '${FNS}'; firmware_sweep '${root}'" 2>&1
}

present() { [[ -e "$1/usr/lib/firmware/$2" ]] && echo yes || echo no; }

# ---------------------------------------------------------------------------
# 1. With no module referencing anything, every candidate family goes and every
#    preserved family stays.
# ---------------------------------------------------------------------------
ROOT="${WORK}/r1"
seed_root "${ROOT}"
: >"${WORK}/refs-empty"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"

for fam in qcom intel ath10k ath11k ath12k updates microchip nvidia tegra renesas; do
  check "no" "$(present "${ROOT}" "${fam}")" "unreferenced candidate family '${fam}' is pruned"
done
check "no" "$(present "${ROOT}" r8a779x_usb3_rom.mem)" "unreferenced r8a779x USB3 ROM file is pruned"

for fam in brcm rtl_bt rtw88 rtw89 rockchip mediatek iwlwifi; do
  check "yes" "$(present "${ROOT}" "${fam}")" "preserved family '${fam}' is never touched"
done

# ---------------------------------------------------------------------------
# 2. THE REFUSAL. A family a loaded module needs must not be pruned, even though
#    it is on the candidate list — the sweep is the authorisation, not the list.
# ---------------------------------------------------------------------------
ROOT="${WORK}/r2"
seed_root "${ROOT}"
cat >"${WORK}/refs-nvidia" <<'EOF'
nvidia/tegra234/xusb.bin
rtw89/rtw8852b_fw.bin
EOF
OUT="$(run_prune "${ROOT}" "${WORK}/refs-nvidia")"

check "yes" "$(present "${ROOT}" nvidia)" "a REFERENCED candidate family is refused, not pruned"
case "${OUT}" in
  *"KEPT nvidia (referenced by an installed module: 7.1.7-ceralive-rk3588/kernel/drivers/net/fake.ko: nvidia/tegra234/xusb.bin)"*)
    ok "the refusal names the exact module reference that blocked it" ;;
  *) bad "the refusal must name the blocking reference; got: ${OUT}" ;;
esac
check "no" "$(present "${ROOT}" qcom)" "an unreferenced sibling family is still pruned in the same run"

ROOT="${WORK}/r3"
seed_root "${ROOT}"
printf 'r8a779x_usb3_rom.mem\n' >"${WORK}/refs-r8a"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-r8a")"
check "yes" "$(present "${ROOT}" r8a779x_usb3_rom.mem)" "a referenced single FILE is refused too"

ROOT="${WORK}/r8a-pattern"
seed_root "${ROOT}"
mkdir -p "${WORK}/mkosi-src/lib"
cp "${PIPELINE_DIR}/lib/firmware_closure_paths.py" "${WORK}/mkosi-src/lib/"
printf 'r8a779x_usb3_*.mem\n' >"${WORK}/refs-r8a-pattern"
OUT="$(SRCDIR="${WORK}/mkosi-src" run_prune "${ROOT}" "${WORK}/refs-r8a-pattern")"
check "yes" "$(present "${ROOT}" r8a779x_usb3_rom.mem)" "a basename wildcard protects a named file"
check "no" "$(present "${ROOT}" qcom)" "a named-file wildcard does not inhibit unrelated pruning"

seed_root "${ROOT}"
printf 'r8a779x_usb3_**.mem\n' >"${WORK}/refs-invalid"
OUT="$(SRCDIR="${WORK}/mkosi-src" run_prune "${ROOT}" "${WORK}/refs-invalid")"
check "yes" "$(present "${ROOT}" r8a779x_usb3_rom.mem)" "an invalid pattern cannot authorize named-file deletion"
check "yes" "$(present "${ROOT}" qcom)" "a failed declaration proof keeps unrelated candidates too"

# Policy inputs must reach the real sweep, including nested prefixes.
ROOT="${WORK}/policy"
seed_root "${ROOT}"
for fam in amdgpu radeon i915 xe mellanox netronome intel/ipu vendorx/server; do
  mkdir -p "${ROOT}/usr/lib/firmware/${fam}"
  touch "${ROOT}/usr/lib/firmware/${fam}/blob.bin"
done
touch "${ROOT}/usr/lib/firmware/intel/ibt-0040.sfi" "${ROOT}/usr/lib/firmware/vendorx/radio.bin"
printf 'intel/ibt-0040.sfi\nvendorx/radio.bin\nnvidia/gm20b/acr/bl.bin\n' >"${WORK}/refs-policy"
OUT="$(FIRMWARE_SWEEP_PREFIXES='intel intel/ipu vendorx/server amdgpu radeon i915 xe mellanox netronome nvidia' \
  run_prune "${ROOT}" "${WORK}/refs-policy")"
for fam in intel/ipu vendorx/server amdgpu radeon i915 xe mellanox netronome; do
  check no "$(present "${ROOT}" "${fam}")" "policy removes unreferenced prefix '${fam}'"
done
for fam in intel/ibt-0040.sfi vendorx/radio.bin nvidia; do
  check yes "$(present "${ROOT}" "${fam}")" "policy keeps referenced sibling '${fam}'"
done
[[ "${OUT}" == *fake.ko*"nvidia/gm20b/acr/bl.bin"* ]] \
  && ok "kept policy candidate names its referencing module and path" \
  || bad "kept policy candidate lost its module identity: ${OUT}"

ROOT="${WORK}/builtin"
seed_root "${ROOT}"
printf 'switch.firmware=microchip/mscc_vsc8584_revb_int8051_fb48.bin\0switch.alias=fixture\0' \
  >"${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/modules.builtin.modinfo"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" microchip)" "built-in firmware reference blocks deletion"
[[ "${OUT}" == *switch*"microchip/mscc_vsc8584_revb_int8051_fb48.bin"* ]] \
  && ok "kept built-in candidate names its referencing driver" \
  || bad "built-in blocker not named: ${OUT}"

ROOT="${WORK}/x86"
seed_root "${ROOT}"
mkdir -p "${ROOT}/usr/lib/firmware/i915"
touch "${ROOT}/usr/lib/firmware/i915/skl_dmc_ver1_27.bin"
mv "${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/drivers/net/fake.ko" \
  "${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/drivers/net/i915.ko"
printf 'i915/skl_dmc_ver1_27.bin\n' >"${WORK}/refs-i915"
OUT="$(FIRMWARE_SWEEP_PREFIXES=i915 run_prune "${ROOT}" "${WORK}/refs-i915")"
check yes "$(present "${ROOT}" i915)" "x86-shaped i915 consumer keeps integrated-GPU firmware"
[[ "${OUT}" == *i915.ko*"i915/skl_dmc_ver1_27.bin"* ]] \
  && ok "x86 refusal names i915 module and firmware" || bad "x86 refusal missing: ${OUT}"
seed_root "${ROOT}"
OUT="$(FIRMWARE_SWEEP_PREFIXES='' run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" qcom)" "empty policy removes nothing"
check yes "$(present "${ROOT}" r8a779x_usb3_rom.mem)" "empty prefix policy also leaves file candidates intact"
[[ "${OUT}" == *"no sweep candidates for this family"* ]] \
  && ok "empty policy logs the family no-op" || bad "empty policy diagnostic missing: ${OUT}"
OUT="$(FIRMWARE_SWEEP_PREFIXES='' run_prune "${WORK}/absent-root" "${WORK}/refs-empty")"
[[ "${OUT}" == *"no sweep candidates for this family"* ]] \
  && ok "empty policy is checked before firmware directory existence" || bad "empty policy checked too late"

for preserved in brcm rtl_bt rtw88 rtw89 rockchip mediatek iwlwifi; do
  ROOT="${WORK}/preserved-${preserved}"
  seed_root "${ROOT}"
  if OUT="$(FIRMWARE_SWEEP_PREFIXES="qcom ${preserved}" run_prune "${ROOT}" "${WORK}/refs-empty")"; then
    bad "preserved candidate '${preserved}' accepted"
  else
    ok "preserved candidate '${preserved}' is fatal"
  fi
  check yes "$(present "${ROOT}" qcom)" "preserved candidate '${preserved}' refuses before any deletion"
done

# A leading slash is how some modules spell the reference; it must still match.
ROOT="${WORK}/r4"
seed_root "${ROOT}"
printf '/microchip/mscc_vsc8574_revb_int8051_29e8.bin\n' >"${WORK}/refs-slash"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-slash")"
check "yes" "$(present "${ROOT}" microchip)" "an absolute-path reference still blocks the prune"

# ---------------------------------------------------------------------------
# 3. FAIL SAFE. Without modinfo there is no proof, so nothing may be deleted.
# ---------------------------------------------------------------------------
ROOT="${WORK}/r5"
seed_root "${ROOT}"
OUT="$(PATH=/nonexistent BUILDROOT="${ROOT}" \
  "${BASH}" -c "set -euo pipefail; source '${FNS}'; firmware_sweep '${ROOT}'" 2>&1 || true)"
check "yes" "$(present "${ROOT}" qcom)" "with no modinfo available NOTHING is pruned"
case "${OUT}" in
  *"cannot prove"*) ok "the no-modinfo path says why it declined" ;;
  *) bad "the no-modinfo path must explain itself; got: ${OUT}" ;;
esac

# ---------------------------------------------------------------------------
# 3b. A COMPLETE, fully readable inventory is the precondition. A run in which
#     ANY discovered module cannot be read has an unknown consumer set: pruning
#     then would be a guess. The same holds for built-in inventory without
#     usable metadata and for discovery that could not traverse the whole tree.
# ---------------------------------------------------------------------------
ROOT="${WORK}/r5b"
seed_root "${ROOT}"
printf 'not-an-elf\n' >"${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/drivers/net/broken.ko"
STUB="${WORK}/bin-partial"
mkdir -p "${STUB}"
cat >"${STUB}/modinfo" <<'STUBEOF'
#!/usr/bin/env bash
status=0
for arg in "$@"; do
  case "${arg}" in
    -F|firmware) continue ;;
    *broken.ko) status=1 ;;
    *) echo "nvidia/tegra234/xusb.bin" ;;
  esac
done
exit "${status}"
STUBEOF
chmod +x "${STUB}/modinfo"
OUT="$(PATH="${STUB}:${PATH}" BUILDROOT="${ROOT}" \
  bash -c "set -euo pipefail; source '${FNS}'; firmware_sweep '${ROOT}'" 2>&1)"
check "yes" "$(present "${ROOT}" nvidia)" "an unreadable module keeps its referenced firmware"
check "yes" "$(present "${ROOT}" qcom)" "one unreadable module makes the consumer set unprovable, so NO candidate is pruned"
case "${OUT}" in
  *"unprovable"*) ok "the incomplete scan says why it declined" ;;
  *) bad "the incomplete scan must explain itself; got: ${OUT}" ;;
esac

ROOT="${WORK}/builtin-missing"
seed_root "${ROOT}"
printf 'blob\n' >"${ROOT}/usr/lib/firmware/microchip/blob.bin"
printf 'kernel/drivers/net/switch.ko\n' >"${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/modules.builtin"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" microchip)" "a built-in inventory that lists a driver without metadata authorises nothing"
check yes "$(present "${ROOT}" qcom)" "the unprovable built-in inventory keeps unrelated candidates too"
[[ "${OUT}" == *unprovable* ]] && ok "the missing built-in metadata explains itself" || bad "missing built-in metadata diagnostic absent"

ROOT="${WORK}/builtin-empty-failed"
seed_root "${ROOT}"
: >"${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/modules.builtin.modinfo"
STUB="${WORK}/bin-builtin-empty"
mkdir -p "${STUB}"
printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB}/modinfo"
chmod +x "${STUB}/modinfo"
OUT="$(PATH="${STUB}:${PATH}" BUILDROOT="${ROOT}" \
  bash -c "set -euo pipefail; source '${FNS}'; firmware_sweep '${ROOT}'" 2>&1)"
check yes "$(present "${ROOT}" nvidia)" "an empty built-in metadata file cannot mask failed module reads"
[[ "${OUT}" == *unprovable* ]] && ok "the empty built-in metadata explains itself" || bad "empty built-in metadata diagnostic absent"

ROOT="${WORK}/empty-modules"
seed_root "${ROOT}"
rm -f "${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/drivers/net/fake.ko"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" qcom)" "an empty module tree without inventory facts is not proof of no consumer"
[[ "${OUT}" == *unprovable* ]] && ok "the empty module tree explains itself" || bad "empty module tree diagnostic absent"

ROOT="${WORK}/unreadable-tree"
seed_root "${ROOT}"
mkdir -p "${ROOT}/usr/lib/firmware/nvidia/tegra234" "${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/unreadable"
printf 'blob\n' >"${ROOT}/usr/lib/firmware/nvidia/tegra234/xusb.bin"
printf 'nvidia/tegra234/xusb.bin\n' \
  >"${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/unreadable/nouveau.ko"
chmod 000 "${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/unreadable"
if (( EUID == 0 )); then
  ok "SKIP unreadable-tree: root traverses mode-000 directories"
else
  OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
  check yes "$(present "${ROOT}" nvidia)" "an unreadable subtree keeps firmware even when a sibling module is readable"
  check yes "$(present "${ROOT}" qcom)" "partial discovery authorises no deletion at all"
  [[ "${OUT}" == *unprovable* ]] && ok "partial discovery explains itself" || bad "partial discovery diagnostic absent"
fi
chmod 700 "${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/unreadable"

ROOT="${WORK}/r5c"
seed_root "${ROOT}"
STUB="${WORK}/bin-allfail"
mkdir -p "${STUB}"
printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB}/modinfo"
chmod +x "${STUB}/modinfo"
OUT="$(PATH="${STUB}:${PATH}" BUILDROOT="${ROOT}" \
  bash -c "set -euo pipefail; source '${FNS}'; firmware_sweep '${ROOT}'" 2>&1)"
check "yes" "$(present "${ROOT}" qcom)" "a modinfo that reads NOTHING must not authorise deleting everything"
case "${OUT}" in
  *"unprovable"*) ok "the unprovable-consumer-set path says why it declined" ;;
  *) bad "the unprovable path must explain itself; got: ${OUT}" ;;
esac

# No installed driver metadata is not proof of zero firmware consumers.
ROOT="${WORK}/no-modules"
seed_root "${ROOT}"
rm -rf "${ROOT}/usr/lib/modules"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" qcom)" "missing module metadata declines the sweep"
[[ "${OUT}" == *unprovable* ]] && ok "missing metadata explains the refusal" || bad "missing metadata diagnostic absent"

ROOT="${WORK}/policy-file"
seed_root "${ROOT}"
touch "${ROOT}/usr/lib/firmware/custom.bin"
OUT="$(FIRMWARE_SWEEP_FILES=custom.bin run_prune "${ROOT}" "${WORK}/refs-empty")"
check no "$(present "${ROOT}" custom.bin)" "file candidates come from family policy"
check yes "$(present "${ROOT}" r8a779x_usb3_rom.mem)" "a file outside the family policy survives"

# modules.builtin.modinfo records are NUL-terminated module.key=value entries;
# readable bytes that do not form complete records are not proof.
ROOT="${WORK}/builtin-malformed"
seed_root "${ROOT}"
MODS="${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588"
printf 'kernel/switch.ko\n' >"${MODS}/modules.builtin"
printf 'switch.firmwa' >"${MODS}/modules.builtin.modinfo"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" microchip)" "a malformed built-in record authorises no deletion"
check yes "$(present "${ROOT}" qcom)" "a malformed built-in record keeps unrelated candidates"
[[ "${OUT}" == *unprovable* ]] && ok "malformed built-in metadata explains itself" || bad "malformed built-in diagnostic absent"

ROOT="${WORK}/builtin-truncated"
seed_root "${ROOT}"
MODS="${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588"
printf 'kernel/switch.ko\nkernel/nouveau.ko\n' >"${MODS}/modules.builtin"
printf 'switch.firmware=microchip/mscc_vsc8584_revb_int8051_fb48.bin\0nouveau.firmwa' \
  >"${MODS}/modules.builtin.modinfo"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" microchip)" "a truncated metadata tail keeps the earlier referenced family"
check yes "$(present "${ROOT}" qcom)" "a truncated metadata tail keeps unrelated candidates"
check yes "$(present "${ROOT}" nvidia)" "a listed driver missing its records keeps its candidate"
[[ "${OUT}" == *unprovable* ]] && ok "truncated built-in metadata explains itself" || bad "truncated built-in diagnostic absent"

ROOT="${WORK}/builtin-empty-orphan"
seed_root "${ROOT}"
MODS="${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588"
rm -f "${MODS}/kernel/drivers/net/fake.ko"
: >"${MODS}/modules.builtin.modinfo"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" qcom)" "an empty orphan metadata file is not an inventory"
check yes "$(present "${ROOT}" r8a779x_usb3_rom.mem)" "an empty orphan metadata file keeps the file candidate too"
[[ "${OUT}" == *unprovable* ]] && ok "empty orphan metadata explains itself" || bad "empty orphan diagnostic absent"

ROOT="${WORK}/builtin-valid-license"
seed_root "${ROOT}"
MODS="${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588"
printf 'kernel/switch.ko\n' >"${MODS}/modules.builtin"
printf 'switch.license=GPL\0' >"${MODS}/modules.builtin.modinfo"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check no "$(present "${ROOT}" qcom)" "valid non-firmware records still permit a proven removal"
check no "$(present "${ROOT}" microchip)" "a listed built-in without firmware references is prunable"

ROOT="${WORK}/builtin-explicit-empty"
seed_root "${ROOT}"
MODS="${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588"
rm -f "${MODS}/kernel/drivers/net/fake.ko"
: >"${MODS}/modules.builtin"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check no "$(present "${ROOT}" qcom)" "an explicit empty built-in inventory permits a proven removal"

ROOT="${WORK}/builtin-only"
seed_root "${ROOT}"
MODS="${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588"
rm -f "${MODS}/kernel/drivers/net/fake.ko"
printf 'switch.firmware=microchip/mscc_vsc8584_revb_int8051_fb48.bin\0switch.license=GPL\0' \
  >"${MODS}/modules.builtin.modinfo"
OUT="$(run_prune "${ROOT}" "${WORK}/refs-empty")"
check yes "$(present "${ROOT}" microchip)" "a built-in-only inventory still protects its firmware"
check no "$(present "${ROOT}" qcom)" "a valid built-in-only metadata file proves unreferenced removals"
[[ "${OUT}" == *"switch (built-in)"* ]] && ok "the kept built-in candidate names its driver" || bad "built-in driver identity lost: ${OUT}"

# The pinned producer joins owning names with ":" and their .file paths with
# spaces. Supplied paths must agree in both directions, even for equal basenames.
for scenario in ordinary separate normalized group group-consumer group-license-only \
  contradictory missing-path extra-path mismatched-group invalid-group; do
  ROOT="${WORK}/producer-${scenario}"
  seed_root "${ROOT}"
  MODS="${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588"
  rm -f "${MODS}/kernel/drivers/net/fake.ko"
  mkdir -p "${ROOT}/usr/lib/firmware/vendorx/server" "${ROOT}/usr/lib/firmware/vendorx/server2"
  for object in vendorx/server/blob vendorx/server2/sibling intel/ibt-0040.sfi custom.bin; do
    printf 'firmware %s\n' "${object}" >"${ROOT}/usr/lib/firmware/${object}"
  done
  case "${scenario}" in
    ordinary)
      printf '%s\0' 'ordinary.file=drivers/test/ordinary' 'ordinary.license=Dual BSD/GPL' \
        'ordinary.author=Example <example@example.invalid>' \
        $'ordinary.description=first line\nsecond line: value=a=b' \
        'ordinary.alias=usb:v0ABCDp*d*dc*dsc*dp*ic*isc*ip*in*' \
        'ordinary.parm=debug:Enable debug output (0=off)' 'ordinary.parmtype=debug:bool' \
        'ordinary.softdep=' 'ordinary.import_ns=VFS_internal' >"${MODS}/modules.builtin.modinfo"
      ;;
    separate)
      printf '%s\0' 'beta.license=GPL' 'alpha.file=drivers/test/alpha' \
        'beta.file=drivers/test/beta' 'alpha.license=GPL v2' >"${MODS}/modules.builtin.modinfo"
      ;;
    normalized)
      printf '%s\0' 'other_driver:some_driver.file=drivers/test/other,driver drivers/test/some-driver' \
        'other_driver:some_driver.license=GPL' >"${MODS}/modules.builtin.modinfo"
      ;;
    contradictory)
      printf '%s\0' 'same.file=drivers/net/same' 'same.license=GPL' >"${MODS}/modules.builtin.modinfo"
      ;;
    invalid-group)
      printf '%s\0' 'alpha::beta.file=drivers/test/alpha drivers/test/beta' \
        'alpha::beta.license=GPL' >"${MODS}/modules.builtin.modinfo"
      ;;
    *)
      printf '%s\0' 'alpha:beta.file=drivers/test/alpha drivers/test/beta' \
        'alpha:beta.license=GPL' >"${MODS}/modules.builtin.modinfo"
      ;;
  esac
  # Exact modules.builtin transformation from the pinned Makefile.vmlinux.
  tr '\0' '\n' <"${MODS}/modules.builtin.modinfo" |
    sed -n 's/^[[:alnum:]:_]*\.file=//p' | tr ' ' '\n' | uniq |
    sed -e 's:^:kernel/:' -e 's/$/.ko/' >"${MODS}/modules.builtin"
  case "${scenario}" in
    contradictory) printf 'kernel/drivers/gpu/same.ko\n' >"${MODS}/modules.builtin" ;;
    missing-path) printf 'kernel/drivers/test/alpha.ko\n' >"${MODS}/modules.builtin" ;;
    extra-path) printf 'kernel/drivers/test/gamma.ko\n' >>"${MODS}/modules.builtin" ;;
    mismatched-group)
      printf '%s\0' 'alpha:gamma.file=drivers/test/alpha drivers/test/beta' \
        'alpha:gamma.license=GPL' >"${MODS}/modules.builtin.modinfo"
      ;;
    group-license-only)
      # Preserve supported name-only metadata when no .file relation is supplied.
      printf 'alpha:beta.license=GPL\0' >"${MODS}/modules.builtin.modinfo"
      ;;
    group-consumer)
      printf 'alpha:beta.firmware=/nvidia/gm20b/acr/bl.bin\0' >>"${MODS}/modules.builtin.modinfo"
      ;;
  esac
  find "${ROOT}/usr/lib/firmware" -type f -exec sha256sum {} + | sort >"${WORK}/producer-before"
  OUT="$(FIRMWARE_SWEEP_PREFIXES='qcom nvidia microchip vendorx/server' FIRMWARE_SWEEP_FILES=custom.bin \
    run_prune "${ROOT}" "${WORK}/refs-empty")"
  case "${scenario}" in
    contradictory|missing-path|extra-path|mismatched-group|invalid-group)
      find "${ROOT}/usr/lib/firmware" -type f -exec sha256sum {} + | sort >"${WORK}/producer-after"
      if cmp -s "${WORK}/producer-before" "${WORK}/producer-after"; then
        ok "${scenario}: inconsistent producer inventory retains every firmware byte"
      else
        bad "${scenario}: inconsistent producer inventory changed firmware"
      fi
      [[ "${OUT}" == *unprovable* ]] && ok "${scenario}: explains the refusal" || bad "${scenario}: refusal diagnostic absent"
      ;;
    *)
      for object in qcom nvidia microchip vendorx/server custom.bin; do
        EXPECT=no
        [[ "${scenario}" != group-consumer || "${object}" != nvidia ]] || EXPECT=yes
        check "${EXPECT}" "$(present "${ROOT}" "${object}")" "${scenario}: candidate '${object}' follows its references"
      done
      for object in vendorx/server2/sibling intel/ibt-0040.sfi; do
        check yes "$(present "${ROOT}" "${object}")" "${scenario}: noncandidate sibling '${object}' survives"
      done
      if [[ "${scenario}" == group-consumer ]]; then
        [[ "${OUT}" == *"alpha:beta (built-in)"*"nvidia/gm20b/acr/bl.bin"* ]] \
          && ok "grouped firmware reference names its owning modules" || bad "grouped firmware reference lost its identity"
      fi
      ;;
  esac
done

# ---------------------------------------------------------------------------
# 4. The real modinfo, so the flag and the invocation cannot rot silently.
# ---------------------------------------------------------------------------
if command -v modinfo >/dev/null 2>&1; then
  # Materialise the candidate list into a FILE before scanning it. A `break`
  # inside a `find | head | while` closes the pipe, `head` and `find` die of
  # SIGPIPE, and `set -o pipefail` turns a correct early exit into a failure —
  # the exact trap `deb_lists_path` already shipped once in this repo.
  find /usr/lib/modules /lib/modules -type f -name '*.ko*' 2>/dev/null >"${WORK}/host-modules" || true
  REAL_KO=""
  while IFS= read -r ko; do
    if [[ -n "$(modinfo -F firmware "${ko}" 2>/dev/null)" ]]; then REAL_KO="${ko}"; break; fi
  done < <(head -300 "${WORK}/host-modules")
  if [[ -n "${REAL_KO}" ]]; then
    ROOT="${WORK}/r6"
    seed_root "${ROOT}"
    rm -f "${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/drivers/net/fake.ko"
    cp "${REAL_KO}" "${ROOT}/usr/lib/modules/7.1.7-ceralive-rk3588/kernel/drivers/net/real.ko"
    EXPECT="$(modinfo -F firmware "${REAL_KO}" | sed 's#^/*##' | awk 'NF' | sort -u)"
    GOT="$(BUILDROOT="${ROOT}" bash -c "set -euo pipefail; source '${FNS}'; firmware_sweep_module_refs '${ROOT}' | cut -f1")"
    if [[ -n "${EXPECT}" ]] && grep -qxF -- "$(head -1 <<<"${EXPECT}")" <<<"${GOT}"; then
      ok "the real modinfo sweep reads a real module's firmware references"
    else
      bad "the real modinfo sweep lost a reference (expected '${EXPECT}', got '${GOT}')"
    fi
  else
    ok "SKIP real-modinfo leg: no host module on this box declares firmware"
  fi
else
  ok "SKIP real-modinfo leg: modinfo not installed"
fi

# ---------------------------------------------------------------------------
# 5. Static contract. These are the properties a synthetic-tree run cannot see.
# ---------------------------------------------------------------------------
CAND_BLOCK="$(<"${SWEEP}")"

for fam in brcm rtl_bt rtw88 rtw89 rockchip mediatek iwlwifi; do
  if [[ " ${FIRMWARE_SWEEP_PREFIXES} " == *" ${fam} "* ]]; then
    bad "preserved family '${fam}' must never appear in the prune candidate list"
  else
    ok "preserved family '${fam}' is absent from the candidate list"
  fi
done

if grep -q 'modinfo' <<<"${CAND_BLOCK}"; then
  ok "the prune is gated on modinfo, not on a static family list alone"
else
  bad "the prune must consult modinfo"
fi

if grep -q 'armbian-firmware\|libmali\|hostapd' <<<"${CAND_BLOCK}"; then
  bad "no package removal belongs in the firmware prune"
else
  ok "the firmware prune removes FILES only, never packages"
fi

if grep -q '^  firmware_sweep "\${BUILDROOT}"$' "${POSTINST}"; then
  ok "the prune is wired into the boot-BSP branch"
else
  bad "the prune is defined but never called"
fi

# Every platform firmware-install transaction must precede the sweep. Drive the
# same contract against a scratch ordering mutation to prove it can fail.
check_firmware_order() {
  python3 - "$1" <<'PY'
import pathlib
import sys

text = pathlib.Path(sys.argv[1]).read_text()
lines = text.splitlines()
installs = [i for i, line in enumerate(lines)
            if line.strip().startswith("mkosi-install ")
            and any(token in line for token in ("boot_bsp[@]", "FIRMWARE_PACKAGES", "_f[@]"))]
sweeps = [i for i, line in enumerate(lines)
          if line.strip() == 'firmware_sweep "${BUILDROOT}"']
assert installs and sweeps, "firmware install or sweep is not wired"
for install in installs:
    assert any(sweep > install for sweep in sweeps), "firmware_sweep precedes firmware install"
PY
}
if check_firmware_order "${POSTINST}"; then ok "every firmware install precedes its sweep"; else bad "firmware install ordering broken"; fi
awk '
  /^  mkosi-install .*boot_bsp/ { print "  firmware_sweep \"${BUILDROOT}\"" }
  /^  firmware_sweep / { next }
  { print }
' "${POSTINST}" >"${WORK}/postinst-before-install"
if check_firmware_order "${WORK}/postinst-before-install" >"${WORK}/ordering-error" 2>&1; then
  bad "firmware ordering mutation accepted"
else
  ok "firmware ordering contract rejects sweep-before-install mutation"
fi

# ---------------------------------------------------------------------------
# 6. The BUILDER IMAGE must actually provide modinfo.
#
# Everything above proves the sweep is correct WHEN modinfo is present, including
# the fail-safe that declines when it is not — so a builder without `kmod` takes
# the decline branch on every real build and the whole prune is a no-op that no
# synthetic-tree case can see. Same shape as the call-site check above: a
# capability the function depends on, asserted where it is provisioned.
#
# mkosi.postinst is a NON-chroot script, so `modinfo` resolves from the builder
# image, never from the rootfs being built — kmod does not belong in the device
# package set.
# ---------------------------------------------------------------------------
BUILDER_DOCKERFILE="${PIPELINE_DIR}/ci/Dockerfile"
if [[ -f "${BUILDER_DOCKERFILE}" ]]; then
  if grep -qE '^ +kmod \\$' "${BUILDER_DOCKERFILE}"; then
    ok "the canonical builder image installs kmod, so modinfo is available to the prune"
  else
    bad "ci/Dockerfile must install kmod — without modinfo the firmware prune declines on every build"
  fi
  if grep -q 'command -v modinfo' "${BUILDER_DOCKERFILE}"; then
    ok "the builder image build FAILS if modinfo is missing"
  else
    bad "ci/Dockerfile must assert modinfo is present, like its mkosi/pefile pin checks"
  fi
else
  bad "canonical builder Dockerfile not found at ${BUILDER_DOCKERFILE}"
fi

printf '\n%d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
