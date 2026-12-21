#!/bin/bash
# Real flock and archive/copy operations; exact command boundaries are stubbed.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
source "${HERE}/lib/assertions.sh"
source "${HERE}/lib/kernel-stage-fixture.sh"
source "${HERE}/lib/boot-scr-sim.sh"
WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK}"' EXIT

# Execute the real installer with its root destinations redirected, not grepped.
(
  source "${REPO}/mkosi/customize/postinst-lib.sh"
  export CERALIVE_RUNTIME_SRC="${WORK}/install-src/runtime" CERALIVE_BOARD=fixture
  mkdir -p "${CERALIVE_RUNTIME_SRC}" "${WORK}/install-src/.staging/fixture"
  cp "${REPO}/mkosi/runtime/ceralive-slot-sync."{sh,service,exclude} \
    "${REPO}/mkosi/runtime/ceralive-slot-mirror-lib.sh" \
    "${REPO}/mkosi/runtime/ceralive-kernel-state-lib.sh" \
    "${REPO}/mkosi/runtime/ceralive-healthy-state-lib.sh" \
    "${REPO}/mkosi/runtime/ceralive-kernel-stage.sh" "${CERALIVE_RUNTIME_SRC}/"
  cp "${REPO}/lib/shared/slot-reserve.sh" "${WORK}/install-src/.staging/fixture/slot-reserve.sh"
  install() { command install "$1" "$2" "$3" "$4" "${WORK}/payload$5"; }
  setup_slot_sync
  unset -f install
  cp "${REPO}/mkosi/runtime/ceralive-kernel-boot-staging.sh" "${CERALIVE_RUNTIME_SRC}/"
  cp "${REPO}/lib/verify-boot-artifacts.sh" "${WORK}/install-src/.staging/fixture/verify-boot-artifacts.sh"
  eval "$(awk '/^install_kernel_boot_staging\(\) \{/,/^}/' "${REPO}/mkosi/mkosi.images/platform/mkosi.postinst")"
  export BUILDROOT="${WORK}/payload" SRCDIR="${WORK}/install-src"
  export KERNEL_SOURCE_KERNEL_RELEASE=7.2.0-ceralive-rk3588
  export KERNEL_SOURCE_DTB_DEB_DIR=/usr/lib/linux-image-7.2.0-ceralive-rk3588/rockchip
  export KERNEL_SOURCE_DTB_BOOT_DIR=/boot/dtb/rockchip DTB_NAME=rk3588-test.dtb
  install_kernel_boot_staging
) >"${WORK}/installer.out" 2>&1
assert_eq "runtime installer succeeds" 0 "$?"
[[ -x "${WORK}/payload/usr/lib/ceralive/ceralive-kernel-stage" ]] && ok "stager installed executable at contract path" || bad "stager install path/mode"
cmp -s "${REPO}/lib/shared/slot-reserve.sh" "${WORK}/payload/usr/lib/ceralive/slot-reserve.sh" \
  && ok "shipped reserve is the exact build-time shared library" || bad "reserve library drift"
cmp -s "${REPO}/mkosi/runtime/ceralive-healthy-state-lib.sh" "${WORK}/payload/usr/lib/ceralive/ceralive-healthy-state-lib.sh" \
  && ok "the health receipt reader is installed for both consumers" || bad "health receipt reader missing or altered"

stage_fixture_init || exit 1
STATE="${FIXTURE}/state/kernel-state.json"
OVERLAY="${FIXTURE}/state/slot-overlay-B.json"
INTENT="${FIXTURE}/state/kernel-stage-intent.json"

run_refused() {
  local reason="$1"
  stage_run >"${WORK}/out" 2>&1
  assert_eq "${reason}: exit 75" 75 "$?"
  assert_contains "${reason}: exact refusal" "${WORK}/out" "${reason}"
}
overlay_status() { if [[ ! -e "$1" ]]; then printf absent; else jq -r .status "$1" 2>/dev/null || printf damaged; fi; }
journal_state() { if [[ ! -e "${STATE}" ]]; then printf absent; else jq -r .state "${STATE}" 2>/dev/null || printf damaged; fi; }
listing() {
  local order
  order="$(bash "${REAL_BOOT_STATE}" get-order 2>/dev/null)" || { printf unreadable; return; }
  if [[ " ${order} " == *" $(stage_target) "* ]]; then printf listed; else printf unlisted; fi
}
tuple() { printf '%s/%s/%s' "$(journal_state)" "$(overlay_status "${OVERLAY}")" "$(listing)"; }
same_file() { cmp -s "$1" "$2" || [[ ! -e "$1" && ! -e "$2" ]]; }
# Power-ons of the real boot.scr over the fixture's record: the booted slot never
# confirms itself, so its attempts run out and the selector shows what it falls to.
boots() { boot_scr_boots "${FIXTURE}/boot" 4 | tr '\n' ' '; }
selects_target() { [[ " $(boots) " == *" $(stage_target) "* ]]; }

stage_fixture_reset
before="$(stage_tree_hash)"
stage_run >"${WORK}/out" 2>&1
assert_eq "owned parent flock stages" 0 "$?"
assert_eq "commit point persisted" staged "$(jq -r .state "${STATE}")"
assert_eq "pending overlay persisted" pending "$(jq -r .status "${OVERLAY}")"
cp "${STATE}" "${WORK}/staged-state.json"
cp "${OVERLAY}" "${WORK}/pending-overlay.json"
python3 - "${STATE}" "${OVERLAY}" "${FIXTURE}/rauc.json" <<'PY'
import datetime, json, pathlib, sys, uuid
state, overlay, rauc = [json.loads(pathlib.Path(path).read_text()) for path in sys.argv[1:]]
assert set(state) == {"schema", "attempt", "package", "version", "deb_sha256", "target_slot",
                      "booted_slot_at_stage", "boot_id_at_activation", "state", "reason", "timestamps"}
uuid.UUID(state["attempt"])
assert (state["target_slot"], state["booted_slot_at_stage"], state["reason"]) == ("B", "A", None)
assert set(state["timestamps"]) == {"staging", "staged"}
for stamp in state["timestamps"].values():
    assert stamp.endswith("Z")
    datetime.datetime.fromisoformat(stamp)
source = rauc["slots"][0]["rootfs.0"]["slot_status"]
assert overlay["base_bundle_identity"] == {
    "slot": "rootfs.0", "bundleHash": source["bundle"]["hash"], "checksum": source["checksum"]["sha256"],
    "installedAt": source["installed"]["timestamp"], "installedCount": source["installed"]["count"]
}
assert overlay["reason"] is None and overlay["attempt"] == state["attempt"]
assert set(overlay) == {"status", "attempt", "reason", "base_bundle_identity", "kernel"}
assert set(overlay["kernel"]) == {"package", "version", "deb_sha256"}
PY
assert_eq "real state and pending overlay use the adopted consumer encoding" 0 "$?"
assert_eq "booted fixture byte-identical" "${before}" "$(stage_tree_hash)"
[[ ! -s "${FIXTURE}/mounts" ]] && ok "success unmounted every child and slot" || bad "leaked mounts"
[[ ! -e "${INTENT}" ]] && ok "committed attempt leaves no write marker" || bad "write marker left after commit"
assert_eq "staging never lists a trial before activation" bad/unlisted "$(stage_eligibility)/$(listing)"
[[ -s "${FIXTURE}/chroot-script" ]] && ok "bounded chroot worker receives its install script" || bad "chroot stdin lost"
python3 - "${FIXTURE}/events" <<'PY'
import pathlib, sys
events = pathlib.Path(sys.argv[1]).read_text().splitlines()
assert events.index("mirror") > events.index("rauc status mark-bad other")
assert events.index("reserve") > max(i for i,v in enumerate(events) if v.startswith("umount "))
assert events.index("reserve") < next(i for i,v in enumerate(events) if v.startswith("fsck -fn "))
assert "rauc status mark-good other" not in events
assert next(i for i,v in enumerate(events) if v.startswith("fsck -fn ")) < max(i for i,v in enumerate(events) if v=="boot-state get-order")
PY
assert_eq "write-ahead, unmount/reserve/fsck/eligibility ordering" 0 "$?"

# Final grant and lock controls.
stage_fixture_reset
cp -r "${FIXTURE}/state" "${WORK}/before-lock"
exec 7>"${CERALIVE_ACTIVATION_LOCK}"
flock -xn 7 || exit 1
for entry in stage_run stage_recover; do
  "${entry}" >"${WORK}/out" 2>&1
  assert_eq "${entry}: activation lock busy" 75 "$?"
  assert_contains "${entry}: contention diagnostic" "${WORK}/out" activation_lock_busy
  [[ ! -s "${FIXTURE}/events" && ! -s "${FIXTURE}/mounts" ]] &&
    diff -qr "${WORK}/before-lock" "${FIXTURE}/state" >/dev/null &&
    flock -n "${CERALIVE_UPDATE_LOCK_PATH}" true && flock -n "${CERALIVE_DPKG_LOCK_FRONTEND}" true \
    && ok "${entry}: no mutation and earlier locks released" || bad "${entry}: acted or leaked a lock"
done
exec 7>&-
stage_run >"${WORK}/out" 2>&1
assert_eq "activation lock released: stage succeeds" 0/staged/pending/unlisted "$?/$(tuple)"

for fault in late-version late-vt late-base; do
  stage_fixture_reset
  real_selector set-state B bad
  FAIL_TOOL="${fault}" stage_run >"${WORK}/out" 2>&1
  assert_eq "${fault}: damaged staged pair refuses grant" 75 "$?"
  assert_contains "${fault}: identity diagnostic" "${WORK}/out" kernel_identity_mismatch
  cmp -s "${FIXTURE}/damaged" "${OVERLAY}" && [[ "$(listing)" == unlisted && -f "${INTENT}" &&
    "$(journal_state)" == staged ]] && ! grep -q 'mark-good' "${FIXTURE}/events" \
    && ok "${fault}: retained pair and intent without grant" || bad "${fault}: lost evidence or granted OTHER"
done

# A different kernel revision remains inconsistent after recovery.
for path in direct recovered; do
  stage_fixture_reset
  FAIL_TOOL=late-version stage_run >"${WORK}/out" 2>&1
  assert_eq "${path}: late version refused" 75 "$?"
  jq -e '.kernel.version=="7.3.0-ceralive2"' "${OVERLAY}" >/dev/null &&
    jq -e '.version=="7.2.0-ceralive2"' "${STATE}" >/dev/null \
    && ok "${path}: changed version observed" || bad "${path}: missing version fault"
  if [[ "${path}" == recovered ]]; then
    stage_recover >"${WORK}/out" 2>&1
    assert_eq "rejected version settles as failed" 0/failed/invalid/unlisted "$?/$(tuple)"
  fi
  CERALIVE_STREAMING_MARKER="${FIXTURE}/streaming" bash "${REPO}/mkosi/runtime/ceralive-rauc-activate.sh" --arm >"${WORK}/out" 2>&1
  assert_eq "${path}: rejected version cannot arm" 1 "$?"
  [[ "$(listing)" == unlisted && ! -e "${FIXTURE}/state/activation-armed" ]] &&
    ! grep -qE 'mark-good|mark-active' "${FIXTURE}/events" \
    && ok "${path}: no activation or grant" || bad "${path}: rejected version was scheduled"
done
TEST_ATTEMPT=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb stage_run >"${WORK}/out" 2>&1
assert_eq "verified restage replaces rejected version" 0/staged/pending/unlisted "$?/$(tuple)"
jq -e '.base_bundle_identity.installedCount==3' "${OVERLAY}" >/dev/null \
  && ok "restage restored verified count" || bad "restage kept damaged count"

# RAUC configuration is the label authority, including explicit bench overlays.
stage_fixture_reset
ln -s "${FIXTURE}/mnt/target" "${FIXTURE}/by-partlabel/xrootfs_b"
jq -c --arg device "${FIXTURE}/by-partlabel/xrootfs_b" '.slots[1]["rootfs.1"].device=$device' \
  "${FIXTURE}/rauc.json" >"${WORK}/bench-status"
cp "${WORK}/bench-status" "${FIXTURE}/rauc.json"
stage_run >"${WORK}/out" 2>&1
assert_eq "explicit bench PARTLABEL stages without a production-label guess" 0 "$?"
assert_eq "configured-label target committed" staged "$(jq -r .state "${STATE}")"

# Manual CLI artifact uses the production argv, with no helper shell in between.
stage_fixture_reset
before="$(stage_tree_hash)"
stage_args
flock -n -E 75 -x "${CERALIVE_UPDATE_LOCK_PATH}" bash "${CERALIVE_STAGE_SCRIPT}" "${STAGE_ARGS[@]}" >"${WORK}/manual" 2>&1
assert_eq "manual CLI exact flock parent" 0 "$?"
if [[ -n "${KERNEL_STAGE_QA_ARTIFACT:-}" ]]; then
  {
    printf 'guarded exit=0 state=%s overlay=%s\n' "$(jq -r .state "${STATE}")" "$(jq -r .status "${OVERLAY}")"
    printf 'booted before=%s\nbooted after=%s\n' "${before}" "$(stage_tree_hash)"
  } >"${KERNEL_STAGE_QA_ARTIFACT}"
fi
for lock_case in free unrelated; do
  stage_fixture_reset
  before="$(stage_tree_hash)"
  stage_args
  if [[ "${lock_case}" == unrelated ]]; then
    exec 7>"${CERALIVE_UPDATE_LOCK_PATH}"; flock -x 7
  fi
  bash "${CERALIVE_STAGE_SCRIPT}" "${STAGE_ARGS[@]}" >"${WORK}/out" 2>&1
  assert_eq "${lock_case} lock: refuses" 75 "$?"
  assert_contains "${lock_case} lock: reason" "${WORK}/out" update_lock_not_owned
  [[ ! -f "${STATE}" && ! -e "${FIXTURE}/events" ]] && ok "${lock_case} lock: zero target writes" || bad "unowned lock performed writes"
  assert_eq "${lock_case} lock: booted bytes preserved" "${before}" "$(stage_tree_hash)"
  if [[ "${lock_case}" == free && -n "${KERNEL_STAGE_QA_ARTIFACT:-}" ]]; then
    printf 'unguarded exit=75 reason=update_lock_not_owned target_writes=0\n' >>"${KERNEL_STAGE_QA_ARTIFACT}"
  fi
  if [[ "${lock_case}" == unrelated ]]; then flock -u 7; exec 7>&-; fi
done

for gate in root capability primary selected target-state target-device nested-device same-device armed pending partlabel audit operation hawkbit healthy boot-id dpkg-sha build-id healthy-slot active-state board; do
  stage_fixture_reset
  case "${gate}" in
    root) export UID_FIXTURE=1000; reason=root_required ;;
    capability) printf '{"features":[]}\n' >"${CERALIVE_UPDATE_CAPABILITIES}"; reason=capability_missing ;;
    primary|selected) jq -c '.boot_primary="rootfs.1"' "${FIXTURE}/rauc.json" >"${WORK}/json"; cp "${WORK}/json" "${FIXTURE}/rauc.json"; reason=boot_primary_mismatch ;;
    target-state) jq -c '.slots[1]["rootfs.1"].state="active"' "${FIXTURE}/rauc.json" >"${WORK}/json"; cp "${WORK}/json" "${FIXTURE}/rauc.json"; reason=target_not_inactive ;;
    target-device) jq -c '.slots[1]["rootfs.1"].device="/dev/invalid"' "${FIXTURE}/rauc.json" >"${WORK}/json"; cp "${WORK}/json" "${FIXTURE}/rauc.json"; reason=target_partlabel_invalid ;;
    nested-device)
      mkdir "${FIXTURE}/by-partlabel/nested"
      ln -s "${FIXTURE}/mnt/target" "${FIXTURE}/by-partlabel/nested/rootfs_b"
      jq -c --arg device "${FIXTURE}/by-partlabel/nested/rootfs_b" '.slots[1]["rootfs.1"].device=$device' "${FIXTURE}/rauc.json" >"${WORK}/json"
      cp "${WORK}/json" "${FIXTURE}/rauc.json"
      reason=target_partlabel_invalid ;;
    same-device) ln -sfn "${FIXTURE}/booted" "${FIXTURE}/by-partlabel/rootfs_b"; reason=target_is_booted ;;
    armed) touch "${FIXTURE}/state/activation-armed"; reason=activation_armed ;;
    pending) jq -c 'del(.slots[1]["rootfs.1"].slot_status.activated)' "${FIXTURE}/rauc.json" >"${WORK}/json"; cp "${WORK}/json" "${FIXTURE}/rauc.json"; reason="other-slot-pending-activation" ;;
    partlabel) touch "${CERALIVE_PARTLABEL_FAILURE}"; reason=partlabel-guard-failed ;;
    audit) export AUDIT_OUTPUT=broken; reason=dpkg-audit-nonempty ;;
    operation) export TEST_RAUC_OPERATION=installing; reason=rauc-operation-busy ;;
    hawkbit) export HAWKBIT_ACTIVE=1; reason=hawkbit-updater-active ;;
    healthy) rm "${CERALIVE_HEALTHY_STATE_FILE}"; reason=healthy-state-missing ;;
    boot-id) printf 'changed\n' >"${CERALIVE_HEALTHCHECK_BOOT_ID_FILE}"; reason=healthy-state-mismatch ;;
    dpkg-sha) printf 'changed\n' >>"${CERALIVE_DPKG_STATUS_FILE}"; reason=healthy-state-mismatch ;;
    build-id) printf 'BUILD_ID=changed\n' >"${CERALIVE_OS_RELEASE_FILE}"; reason=healthy-state-mismatch ;;
    healthy-slot) jq -c '.slot="B"' "${CERALIVE_HEALTHY_STATE_FILE}" >"${WORK}/json"; cp "${WORK}/json" "${CERALIVE_HEALTHY_STATE_FILE}"; reason=healthy_slot_mismatch ;;
    active-state) jq '.state="armed"' "${WORK}/staged-state.json" >"${STATE}"; cp "${WORK}/pending-overlay.json" "${OVERLAY}"
      real_selector set-state B bad
      reason=kernel_staged_pending ;;
    board) printf '{}\n' >"${CERALIVE_BOARD_BOOT}"; reason=board_identity_invalid ;;
  esac
  run_refused "${reason}"
  [[ ! -s "${FIXTURE}/mounts" ]] && ! grep -q 'mark-bad' "${FIXTURE}/events" 2>/dev/null && ok "${gate}: no mutation" || bad "${gate}: gate mutated target"
done

for identity_case in missing-status missing-hash missing-checksum missing-installed invalid-count invalid-time; do
  stage_fixture_reset
  case "${identity_case}" in
    missing-status) expression='del(.slots[0]["rootfs.0"].slot_status)' ;;
    missing-hash) expression='del(.slots[0]["rootfs.0"].slot_status.bundle.hash)' ;;
    missing-checksum) expression='del(.slots[0]["rootfs.0"].slot_status.checksum)' ;;
    missing-installed) expression='del(.slots[0]["rootfs.0"].slot_status.installed)' ;;
    invalid-count) expression='.slots[0]["rootfs.0"].slot_status.installed.count=0' ;;
    invalid-time) expression='.slots[0]["rootfs.0"].slot_status.installed.timestamp="not-a-date"' ;;
  esac
  jq -c "${expression}" "${FIXTURE}/rauc.json" >"${WORK}/json"
  cp "${WORK}/json" "${FIXTURE}/rauc.json"
  run_refused kernel_identity_mismatch
  [[ ! -e "${STATE}" && "$(stage_eligibility)" == good ]] \
    && ok "${identity_case}: no write-ahead or eligibility mutation" || bad "${identity_case}: mutated without byte identity"
  assert_eq "${identity_case}: never publishes pending overlay" confirmed "$(jq -r .status "${OVERLAY}")"
done

OVERLAY_A="${FIXTURE}/state/slot-overlay-A.json"
base_hash="$(printf 'c%.0s' {1..64})" base_sum="$(printf 'd%.0s' {1..64})"
booted_overlay() {
  printf '{"base_bundle_identity":{"slot":"rootfs.1","bundleHash":"%s","checksum":"%s","installedAt":"2026-10-31T19:12:59Z","installedCount":3},"kernel":{"package":"%s","version":"7.2.0-ceralive2","deb_sha256":"%s"},"attempt":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","status":"%s","reason":null}\n' \
    "${2:-${base_hash}}" "${base_sum}" linux-image-7.2.0-ceralive-rk3588 "$(printf 'e%.0s' {1..64})" "$1" >"${OVERLAY_A}"
}
expected_base() {
  jq -nc --arg hash "${base_hash}" --arg sum "${base_sum}" \
    '{slot:"rootfs.0",bundleHash:$hash,checksum:$sum,installedAt:"2026-10-31T19:12:59Z",installedCount:3}'
}

stage_fixture_reset
jq -c 'del(.slots[0]["rootfs.0"].slot_status)' "${FIXTURE}/rauc.json" >"${WORK}/json"
cp "${WORK}/json" "${FIXTURE}/rauc.json"
booted_overlay confirmed
stage_run >"${WORK}/out" 2>&1
assert_eq "booted slot without a RAUC record stages from its confirmed overlay" 0 "$?"
assert_eq "overlay base identity is carried to the target" "$(expected_base)" "$(jq -c .base_bundle_identity "${OVERLAY}")"
rm -f "${OVERLAY_A}"

stage_fixture_reset
booted_overlay confirmed
stage_run >"${WORK}/out" 2>&1
assert_eq "a confirmed overlay wins over the stale RAUC record" 0 "$?"
assert_eq "stale RAUC record is not recorded as the base" "$(expected_base)" "$(jq -c .base_bundle_identity "${OVERLAY}")"
rm -f "${OVERLAY_A}"

for overlay_case in unconfirmed malformed short-hash mismatched-release; do
  stage_fixture_reset
  case "${overlay_case}" in
    unconfirmed) booted_overlay pending ;;
    malformed) printf '{not json' >"${OVERLAY_A}" ;;
    short-hash) booted_overlay confirmed abc ;;
    mismatched-release)
      real_selector set-state B bad
      booted_overlay confirmed
      sed -i 's/7.2.0-ceralive2/7.3.0-ceralive2/' "${OVERLAY_A}" ;;
  esac
  run_refused kernel_identity_mismatch
  if [[ "${overlay_case}" == mismatched-release ]]; then
    assert_eq "contradictory booted identity never grants OTHER" A "$(real_selector get-order)"
  fi
  [[ ! -e "${STATE}" && ! -s "${FIXTURE}/mounts" ]] \
    && ok "${overlay_case} booted overlay: no mutation" || bad "${overlay_case} booted overlay: mutated"
  rm -f "${OVERLAY_A}"
done

stage_fixture_reset
printf '{' >"${STATE}"
sed -i 's/7.2.0-ceralive1/7.3.0-ceralive1/' "${OVERLAY}"
cp "${OVERLAY}" "${WORK}/contradictory"
stage_recover >"${WORK}/out" 2>&1
assert_eq "contradictory rollback identity: refuses unreadable journal" 75 "$?"
assert_eq "contradictory rollback identity cannot vouch for B" A "$(real_selector get-order)"
cmp -s "${WORK}/contradictory" "${OVERLAY}" && [[ "$(<"${STATE}")" == '{' ]] \
  && ok "recovery retains contradictory records" || bad "recovery replaced contradictory records"

for state in staged armed activating activated; do
  stage_fixture_reset
  jq --arg state "${state}" '.state=$state | if ($state=="activating" or $state=="activated")
    then .boot_id_at_activation="cccccccc-cccc-4ccc-8ccc-cccccccccccc" else . end' \
    "${WORK}/staged-state.json" >"${STATE}"
  cp "${WORK}/pending-overlay.json" "${OVERLAY}"
  run_refused kernel_staged_pending
done

stage_fixture_reset
exec 7>"${CERALIVE_DPKG_LOCK_FRONTEND}"; flock -x 7
run_refused dpkg_lock_busy
flock -u 7; exec 7>&-

for dimension in sha package version attempt corrupt control-package control-version arch; do
  stage_fixture_reset
  stage_args
  case "${dimension}" in
    sha) STAGE_ARGS[9]="$(printf '0%.0s' {1..64})" ;;
    package) STAGE_ARGS[5]=linux-headers-7.2.0-ceralive-rk3588 ;;
    version) STAGE_ARGS[7]='7.2.0-ceralive2;echo' ;;
    attempt) STAGE_ARGS[1]='../escape' ;;
    corrupt) printf broken >"${WORK}/corrupt.deb"; STAGE_ARGS[3]="${WORK}/corrupt.deb"; STAGE_ARGS[9]="$(sha256sum "${WORK}/corrupt.deb" | cut -d' ' -f1)" ;;
    control-package) STAGE_ARGS[5]=linux-image-7.3.0-ceralive-rk3588; STAGE_ARGS[7]=7.3.0-ceralive1 ;;
    control-version) STAGE_ARGS[7]=7.2.0-ceralive3 ;;
    arch)
      mkdir -p "${WORK}/wrong-arch"
      dpkg-deb -R "${TEST_DEB}" "${WORK}/wrong-arch"
      sed -i 's/Architecture: arm64/Architecture: amd64/' "${WORK}/wrong-arch/DEBIAN/control"
      dpkg-deb --build --root-owner-group "${WORK}/wrong-arch" "${WORK}/wrong-arch.deb" >/dev/null
      STAGE_ARGS[3]="${WORK}/wrong-arch.deb"
      STAGE_ARGS[9]="$(sha256sum "${WORK}/wrong-arch.deb" | cut -d' ' -f1)"
      ;;
  esac
  flock -n -E 75 -x "${CERALIVE_UPDATE_LOCK_PATH}" bash "${CERALIVE_STAGE_SCRIPT}" "${STAGE_ARGS[@]}" >"${WORK}/out" 2>&1
  assert_eq "${dimension} malformed input refused" 75 "$?"
  [[ ! -e "${STATE}" ]] && ok "${dimension}: no staging record or target writes" || bad "${dimension}: mutated"
done

# Keep both readers beside installed slot-sync, but leave the mirror injectable.
sync_dir="${WORK}/payload/usr/libexec/ceralive"
cp "${WORK}/payload/usr/lib/ceralive/ceralive-"{kernel,healthy}-state-lib.sh "${sync_dir}/"
: >"${WORK}/empty-lib"
printf 'slot_mirror_copy_verify() { return 42; }\n' >"${WORK}/failed-call"
printf 'slot_mirror_copy_verify() { return 0; }\nreturn 42\n' >"${WORK}/failed-load"
for failure in missing-lib empty-lib failed-load failed-call; do
  stage_fixture_reset
  rm -f "${CERALIVE_SYNC_RECEIPT_FILE}"
  CERALIVE_SLOT_SYNC_LIB="${sync_dir}/ceralive-slot-sync" \
    CERALIVE_SLOT_MIRROR_LIB="${WORK}/${failure}" stage_run >"${WORK}/out" 2>&1
  assert_eq "${failure}: staging aborts" 75 "$?"
  case "${failure}" in
    missing-lib|failed-load) reason="cannot load slot mirror library: ${WORK}/${failure}" ;;
    empty-lib) reason="slot_mirror_copy_verify missing from ${WORK}/${failure}" ;;
    failed-call) reason="slot mirror failed (rc=42)" ;;
  esac
  assert_contains "${failure}: mirror refusal" "${WORK}/out" "ceralive-kernel-stage: ${reason}"
  grep -qxF 'rauc status mark-good other' "${FIXTURE}/events" \
    && bad "${failure}: marked other good" || ok "${failure}: no mark-good"
  [[ ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" ]] \
    && ok "${failure}: no receipt" || bad "${failure}: published receipt"
  [[ ! -e "${FIXTURE}/installed" ]] && ok "${failure}: no install" || bad "${failure}: installed kernel"
done

stage_fixture_reset
rm -f "${CERALIVE_SYNC_RECEIPT_FILE}"
CERALIVE_SLOT_SYNC_LIB="${sync_dir}/ceralive-slot-sync" \
  CERALIVE_SLOT_MIRROR_LIB="${WORK}/payload/usr/lib/ceralive/ceralive-slot-mirror-lib.sh" stage_run >"${WORK}/out" 2>&1
assert_eq "installed mirror: staging succeeds" 0 "$?"
grep -qxF mirror "${FIXTURE}/events" && ok "installed mirror: copied slot" || bad "installed mirror: no copy"
[[ -e "${FIXTURE}/installed" ]] && ok "installed mirror: installed kernel" || bad "installed mirror: no install"

# A killed attempt's dirty slot is always replaced, never resumed in place.
stage_fixture_reset
printf 'untrusted previous attempt\n' >"${CERALIVE_KERNEL_STAGE_TARGET}/leftover"
stage_run >"${WORK}/out" 2>&1
assert_eq "dirty target overwritten by verified mirror" 0 "$?"
[[ ! -e "${CERALIVE_KERNEL_STAGE_TARGET}/leftover" ]] && ok "dirty leftover removed" || bad "dirty target survived mirror"

mkfifo "${WORK}/hang"
export HANG_FIFO="${WORK}/hang"
for boundary in mount e2fsck chroot; do
  stage_fixture_reset
  export HANG_TOOL="${boundary}" CERALIVE_KERNEL_STAGE_COMMAND_TIMEOUT=1
  stage_run >"${WORK}/out" 2>&1
  assert_eq "hung ${boundary}: bounded refusal" 75 "$?"
  assert_eq "hung ${boundary}: failed state" failed "$(jq -r .state "${STATE}")"
  assert_eq "hung ${boundary}: remains bad" bad "$(stage_eligibility)"
  flock -n "${CERALIVE_UPDATE_LOCK_PATH}" true \
    && ok "hung ${boundary}: lock released" || bad "hung ${boundary}: leaked child"
done

for failure in bavail inodes mirror verify mount cache-hash dpkg boot-staging boot-verify firmware firmware-usage final-fsck reserve pending-sync staged-sync unmount mounted; do
  stage_fixture_reset
  rm -f "${FIXTURE}/installed"
  case "${failure}" in
    bavail) export CAPACITY_AVAILABLE=131072; reason=insufficient_bavail ;;
    inodes) export CAPACITY_FREE=15000; reason=insufficient_inodes ;;
    verify) export VERIFY_MISMATCH=1; reason='dpkg --verify mismatch' ;;
    cache-hash) export TAMPER_CACHED_DEB=1; reason=kernel_origin_mismatch ;;
    firmware) export FIRMWARE_RC=1; reason=firmware_missing ;;
    firmware-usage) export FIRMWARE_RC=2; reason=firmware_missing ;;
    reserve) export CAPACITY_FINAL_FREE=19999; reason=slot_reserve_failed ;;
    unmount) export FAIL_TOOL=umount; reason=unmount_failed ;;
    mounted) export FINAL_MOUNT_LEAK=1; reason=target_still_mounted ;;
    *) export FAIL_TOOL="${failure}"; reason="" ;;
  esac
  stage_run >"${WORK}/out" 2>&1
  assert_eq "${failure}: exit 75" 75 "$?"
  assert_eq "${failure}: durable failed state" failed "$(jq -r .state "${STATE}")"
  assert_eq "${failure}: target bad" bad "$(stage_eligibility)"
  assert_eq "${failure}: invalid overlay" invalid "$(jq -r .status "${OVERLAY}")"
  jq -e 'keys==["attempt","reason","status"] and .reason=="kernel_staging"' "${OVERLAY}" >/dev/null
  assert_eq "${failure}: lean invalid envelope" 0 "$?"
  if [[ "${failure}" == cache-hash ]]; then expected_reason=kernel_origin_mismatch; else expected_reason=kernel_staging_failed; fi
  assert_eq "${failure}: adopted shared reason" "${expected_reason}" "$(jq -r .reason "${STATE}")"
  [[ -z "${reason}" ]] || assert_contains "${failure}: reason" "${WORK}/out" "${reason}"
  unset CAPACITY_FINAL_FREE
done

# Each checkpoint sends SIGKILL synchronously from the real command boundary.
# No sleeps or polling: flock waits for the killed child before recovery starts.
for point in mirror dpkg after_overlay before_staged; do
  stage_fixture_reset
  export KILL_AT="${point}"
  stage_run >"${WORK}/out" 2>&1
  assert_eq "${point}: SIGKILL reached" 137 "$?"
  assert_eq "${point}: commit not published" staging "$(jq -r .state "${STATE}")"
  assert_eq "${point}: uncommitted target unlisted" unlisted "$(listing)"
  selects_target && bad "${point}: the selector can boot the uncommitted replacement ($(boots))" \
    || ok "${point}: the selector cannot boot the uncommitted replacement"
  # CeraUI parses kernel-state.json strictly: an interrupted record keeps the published keys.
  jq -e 'keys == ["attempt","boot_id_at_activation","booted_slot_at_stage","deb_sha256","package","reason","schema","state","target_slot","timestamps","version"]' "${STATE}" >/dev/null
  assert_eq "${point}: published record shape" 0 "$?"
  unset KILL_AT
  stage_recover >"${WORK}/out" 2>&1
  assert_eq "${point}: recovery settles and exits 0" 0 "$?"
  assert_eq "${point}: failed/interrupted" kernel_interrupted "$(jq -r .reason "${STATE}")"
  assert_eq "${point}: target bad" bad "$(stage_eligibility)"
  assert_eq "${point}: overlay invalid" invalid "$(jq -r .status "${OVERLAY}")"
  jq '.acknowledged=true' "${STATE}" >"${WORK}/ack"; cp "${WORK}/ack" "${STATE}"
  stage_recover >"${WORK}/out" 2>&1
  assert_eq "${point}: restart after ack settles" 0 "$?"
  assert_eq "${point}: ack retains invalid identity" invalid "$(jq -r .status "${OVERLAY}")"
  # The activation predicate from todo 10 cannot accept any intermediate state.
  jq -e '.state=="staged" or .state=="armed"' "${STATE}" >/dev/null \
    && bad "${point}: activation could proceed" || ok "${point}: activation refused"
done

# ---------------------------------------------------------------------------
# The selector pair and connectivity admit a new attempt before any write.
# ---------------------------------------------------------------------------
for gate in legacy-selector bad-script-crc unreadable-record booted-unlisted offline; do
  stage_fixture_reset
  case "${gate}" in
    legacy-selector) cp "${FIXTURE}/boot-legacy.scr" "${FIXTURE}/boot/boot.scr"; reason="selector-not-qualified" ;;
    bad-script-crc)
      printf X | dd of="${FIXTURE}/boot/boot.scr" bs=1 seek=75 conv=notrunc status=none
      reason="selector-not-qualified" ;;
    unreadable-record) truncate -s 100 "${CERALIVE_BOOT_STATE_FILE}".[12]; reason="selector-state-invalid" ;;
    booted-unlisted) boot_record_state "${CERALIVE_BOOT_STATE_FILE}" B 0 3; reason="booted-slot-not-admitted" ;;
    offline) export RECOVERY_NETWORK=offline; reason="network-not-connected" ;;
  esac
  boot_record_copy "${CERALIVE_BOOT_STATE_FILE}" "${WORK}/record-before"
  run_refused "${reason}"
  [[ ! -e "${STATE}" && ! -e "${INTENT}" ]] && boot_record_same "${WORK}/record-before" "${CERALIVE_BOOT_STATE_FILE}" &&
    ! grep -qE 'mark-|set-state|^fsck |^mount |^mirror$' "${FIXTURE}/events" \
    && ok "${gate}: no journal, marker, selector or target write" || bad "${gate}: refused after writing"
done

# A rejected first revocation stops before any target write and settles through the
# selector record directly. When both writes are rejected, or a write claims success
# without changing the record, nothing settles and the next pass repeats it.
for fault in mark-bad revocation selector-lie; do
  stage_fixture_reset
  printf 'original rollback\n' >"${CERALIVE_KERNEL_STAGE_TARGET}/rollback"
  out="$(FAIL_TOOL="${fault}" stage_run 2>&1)"; rc=$?
  assert_eq "forward ${fault}: exit 75" 75 "${rc}"
  [[ "$(<"${CERALIVE_KERNEL_STAGE_TARGET}/rollback")" == 'original rollback' ]] &&
    ! grep -qE '^fsck |^mount |^mirror$|mark-good' "${FIXTURE}/events" \
    && ok "forward ${fault}: no target write" || bad "forward ${fault}: target written"
  if [[ "${fault}" == mark-bad ]]; then
    assert_eq "forward mark-bad: settled through the selector record" failed/kernel_staging_failed/invalid/unlisted \
      "$(jq -r '.state + "/" + .reason' "${STATE}")/$(overlay_status "${OVERLAY}")/$(listing)"
    continue
  fi
  assert_eq "forward ${fault}: loud refusal" 'ceralive-kernel-stage: eligibility_revocation_failed slot=B' \
    "$(grep -F 'eligibility_revocation_failed slot=' <<<"${out}" | tail -1)"
  assert_eq "forward ${fault}: record stays unsettled, slot listed" staging/pristine/confirmed/listed \
    "$(jq -r .state "${STATE}")/$(jq -r .target_write "${INTENT}")/$(overlay_status "${OVERLAY}")/$(listing)"
  cp "${STATE}" "${WORK}/pre-state"
  out="$(RECOVERY_NETWORK=offline TEST_ATTEMPT=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb stage_run 2>&1)"; rc=$?
  [[ "${rc}" == 75 && "${out}" == 'ceralive-kernel-stage: network-not-connected' && "$(listing)" == listed ]] &&
    cmp -s "${WORK}/pre-state" "${STATE}" \
    && ok "forward ${fault}: offline later pass keeps the untouched slot" \
    || bad "forward ${fault}: offline later pass exit=${rc}: ${out}"
  out="$(RECOVERY_NETWORK=online stage_recover 2>&1)"; rc=$?
  assert_eq "forward ${fault}: online later pass quarantines" 0/failed/kernel_interrupted/invalid/unlisted \
    "${rc}/$(jq -r '.state + "/" + .reason' "${STATE}")/$(overlay_status "${OVERLAY}")/$(listing)"
done

# Recovery must not confuse a visible write with a successful flush. The
# target has uncommitted bytes and an independent writer has readmitted it.
for fault in spare-write spare-sync used-sync; do
  stage_fixture_reset
  KILL_AT=before_staged stage_run >"${WORK}/cut.out" 2>&1
  assert_eq "revocation ${fault}: interrupted staging" 137 "$?"
  stage_readmit
  cp "${STATE}" "${WORK}/pre-state"
  cp "${OVERLAY}" "${WORK}/pre-overlay"
  for retry in initial still-failing; do
    : >"${FIXTURE}/events"
    FAIL_TOOL=mark-bad FAIL_RECORD_IO="${fault}" stage_recover >"${WORK}/out" 2>&1
    assert_eq "revocation ${fault}/${retry}: remains unresolved" 75 "$?"
    assert_eq "revocation ${fault}/${retry}: exact reason" 'ceralive-kernel-stage: eligibility_revocation_failed' \
      "$(tail -n1 "${WORK}/out")"
    cmp -s "${WORK}/pre-state" "${STATE}" && cmp -s "${WORK}/pre-overlay" "${OVERLAY}" && [[ -f "${INTENT}" ]] \
      && ok "revocation ${fault}/${retry}: keeps unsettled evidence" || bad "revocation ${fault}/${retry}: wrongly settled"
    if [[ "${retry}" == initial && "${fault}" == used-sync ]]; then
      [[ "$(listing)" == unlisted ]] && grep -Fxq 'rauc status mark-bad other' "${FIXTURE}/events" &&
        grep -Fxq 'boot-state set-state B bad' "${FIXTURE}/events" &&
        grep -Fxq "sync -f ${CERALIVE_BOOT_STATE_FILE}.1" "${FIXTURE}/events" \
        && ok "both revocations attempted and failed despite a visible write" || bad "did not reach the failed flush after RAUC refusal"
    fi
  done
  stage_recover >"${WORK}/out" 2>&1
  assert_eq "revocation ${fault}: recovery after I/O repair" '0/failed/invalid/unlisted' "$?/$(tuple)"
done

# Nest the full record, not just the status, under an unrelated key. It cannot
# vouch for OTHER when the journal is unreadable.
stage_fixture_reset
printf '{"unexpected":%s,"reason":null}\n' "$(<"${OVERLAY}")" >"${WORK}/nested"
cp "${WORK}/nested" "${OVERLAY}"
printf '{' >"${STATE}"
stage_recover >"${WORK}/out" 2>&1
assert_eq "fully nested confirmed: refuses, preserves evidence and revokes" '75/damaged/null/unlisted' "$?/$(tuple)"
cmp -s "${WORK}/nested" "${OVERLAY}" && [[ "$(<"${STATE}")" == '{' ]] \
  && ok "fully nested confirmed: evidence retained" || bad "fully nested confirmed: evidence replaced"

# Cross both recovery entrances with both network states at each persistent
# boundary. The online interruption and the retry use different attempt IDs.
# Each cut is produced once; every retry starts from its exact snapshot. Where
# recovery must revoke, RAUC also rejects mark-bad (`mark-bad`), or RAUC and the
# selector write behind it both reject it (`revocation`).
CUT_PATHS=(state boot mounts rauc-data mnt booted rauc.json by-partlabel)
cut_save() { tar -C "${FIXTURE}" -cf "${WORK}/cut.tar" "${CUT_PATHS[@]}"; }
cut_restore() {
  local path
  for path in "${CUT_PATHS[@]}"; do rm -rf -- "${FIXTURE:?}/${path}"; done
  tar -C "${FIXTURE}" -xpf "${WORK}/cut.tar"
}
FOREIGN_ATTEMPT=cccccccc-cccc-4ccc-8ccc-cccccccccccc
target_hash() { tar -cf - -C "${CERALIVE_KERNEL_STAGE_TARGET}" . | sha256sum; }
untouched() { [[ "$(target_hash)" == "${retry_before}" ]]; }
evidence_kept() { same_file "${WORK}/pre-state" "${STATE}" && same_file "${WORK}/pre-overlay" "${OVERLAY}"; }
no_writes() { ! grep -qE 'mark-|^boot-state set-|^umount |^mount |^fsck |^mirror$' "${FIXTURE}/events"; }
# The outcome oracle: nothing but a committed attempt or untouched bytes may be
# reachable through the real selector.
boot_safe() {
  local outcome
  [[ "$(target_hash)" == "${pristine_hash}" ]] && return 0
  outcome="$(boots)" || return 1
  [[ "${outcome}" =~ ^([AB][[:space:]])*(ABORTED[[:space:]]?|[AB][[:space:]])$ ]] &&
    [[ " ${outcome}" != *" $(stage_target) "* ]]
}
settled_ok() {
  local want="$1"
  [[ "${rc}" == "${expected_rc}" && "${after}" == "${want}" ]] && untouched && boot_safe &&
    [[ ! -e "${INTENT}" && ! -s "${FIXTURE}/mounts" ]] &&
    ! grep -qE 'mark-good|^mount |^fsck |^mirror$' "${FIXTURE}/events" &&
    { [[ "${fault}" != mark-bad || "${cut_listing}" != listed ]] ||
      { grep -qx 'rauc status mark-bad other' "${FIXTURE}/events" && grep -qx 'boot-state set-state B bad' "${FIXTURE}/events"; }; }
}

# One retry from the saved cut. Globals: point, snapshot, cut_listing, cut_reason.
matrix_retry() {
  local entry="$1" network="$2" cell="$3" fault="$4" out rc after reason escaped expected_rc last
  local label="crash matrix ${point}/${entry}/${network}"
  [[ "${fault}" == none ]] || label+="/${fault}"
  cut_restore
  rm -f "${WORK}/pre-state" "${WORK}/pre-overlay" "${WORK}/pre-intent"
  [[ ! -f "${STATE}" ]] || cp "${STATE}" "${WORK}/pre-state"
  [[ ! -f "${OVERLAY}" ]] || cp "${OVERLAY}" "${WORK}/pre-overlay"
  [[ ! -f "${INTENT}" ]] || cp "${INTENT}" "${WORK}/pre-intent"
  retry_before="$(target_hash)"
  : >"${FIXTURE}/events"
  if [[ "${entry}" == new ]]; then
    out="$(RECOVERY_NETWORK="${network}" FAIL_TOOL="${fault/none/}" \
      TEST_ATTEMPT=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb stage_run 2>&1)"
  else
    out="$(RECOVERY_NETWORK="${network}" FAIL_TOOL="${fault/none/}" stage_recover 2>&1)"
  fi
  rc=$?
  last="${out##*$'\n'}"
  after="$(tuple)"
  if [[ "${point}" == nested_terminal ]] && ! cmp -s "${WORK}/pre-intent" "${INTENT}"; then
    bad "${label}: write intent lost or changed: rc=${rc} result=${after}"
    return
  fi
  reason="$(jq -r .reason "${STATE}" 2>/dev/null || true)"
  if [[ "${cell}" == preserve ]]; then
    if [[ "${network}" == online ]]; then cell=quarantine; fi
  fi
  if [[ "${entry}" == new ]]; then expected_rc=75; else expected_rc=0; fi
  case "${cell}" in
    fresh)
      if [[ "${entry}/${network}" == new/online ]]; then
        [[ "${rc}/${after}" == 0/staged/pending/unlisted && "$(jq -r .attempt "${STATE}")" == bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb ]] \
          && { ok "${label}: new request staged"; return; }
      elif [[ "${entry}" == new ]]; then
        [[ "${rc}" == 75 && "${last}" == 'ceralive-kernel-stage: network-not-connected' && "${after}" == "${snapshot}" ]] &&
          evidence_kept && untouched && no_writes && { ok "${label}: offline request refused, nothing written"; return; }
      else
        [[ "${rc}" == 0 && "${after}" == "${snapshot}" && ! -e "${INTENT}" ]] && evidence_kept && untouched && no_writes &&
          { ok "${label}: settled, nothing to do"; return; }
      fi ;;
    preserve)
      [[ "${rc}" == 75 && "${last}" == 'ceralive-kernel-stage: network-not-connected' && "${after}" == "${snapshot}" ]] &&
        evidence_kept && untouched && no_writes && { ok "${label}: offline keeps the untouched ${cut_listing} slot"; return; } ;;
    committed)
      if [[ "${entry}" == new ]]; then
        [[ "${rc}" == 75 && "${last}" == 'ceralive-kernel-stage: kernel_staged_pending' ]]
      else
        [[ "${rc}" == 0 && ! -e "${INTENT}" ]]
      fi && [[ "${after}" == "${snapshot}" ]] && evidence_kept && untouched && no_writes &&
        { ok "${label}: committed attempt kept for activation"; return; } ;;
    kept)
      [[ "${rc}" == 75 && "${last}" == 'ceralive-kernel-stage: kernel_identity_mismatch' && "${after}" == "${snapshot}" ]] &&
        evidence_kept && untouched && no_writes && { ok "${label}: kept the untouched slot and its evidence"; return; } ;;
    refused|quarantine|orphan)
      if [[ "${fault}" == revocation ]]; then
        if [[ "${rc}" == 75 && "${out}" == *'eligibility_revocation_failed slot=B'* && "${after##*/}" == "${cut_listing}" ]] &&
          evidence_kept && untouched && ! grep -qE 'mark-good|^mount |^fsck |^mirror$' "${FIXTURE}/events"; then
          out="$(RECOVERY_NETWORK="${network}" stage_recover 2>&1)"; rc=$?
          after="$(tuple)"
          case "${cell}" in
            refused) [[ "${rc}" == 75 && "${after##*/}" == unlisted ]] && evidence_kept ;;
            quarantine) [[ "${rc}/${after}" == 0/failed/invalid/unlisted ]] ;;
            orphan) [[ "${rc}/${after}" == 0/absent/invalid/unlisted ]] ;;
          esac && { ok "${label}: refused loudly, kept the record, next pass settled"; return; }
        fi
      else
        case "${cell}" in
          refused)
            [[ "${rc}" == 75 && "${last}" == 'ceralive-kernel-stage: kernel_identity_mismatch' && "${after##*/}" == unlisted ]] &&
              evidence_kept && untouched && boot_safe && { ok "${label}: revoked without inventing records (${after})"; return; } ;;
          quarantine)
            [[ "${entry}" == --recover || "${last}" == 'ceralive-kernel-stage: kernel_interrupted' ]] &&
              [[ "${reason}" == "${cut_reason}" && "$(jq -r .attempt "${STATE}")" == "${TEST_ATTEMPT}" ]] &&
              settled_ok failed/invalid/unlisted && { ok "${label}: quarantined failed/invalid/unlisted"; return; } ;;
          orphan)
            [[ "${entry}" == --recover || "${last}" == 'ceralive-kernel-stage: kernel_interrupted' ]] &&
              settled_ok absent/invalid/unlisted && { ok "${label}: orphaned marker quarantined"; return; } ;;
        esac
      fi ;;
    unrevocable)
      [[ "${rc}" == 75 && "${out}" == *eligibility_revocation_failed* ]] && evidence_kept && untouched &&
        boot_record_same "${WORK}/cut-record" "${CERALIVE_BOOT_STATE_FILE}" && ! grep -q 'mark-' "${FIXTURE}/events" &&
        { ok "${label}: unresolved, nothing written (${after})"; return; } ;;
  esac
  printf -v escaped '%q' "${out}"
  bad "${label}: wanted ${cell}; retry=${rc} log=${escaped} result=${after} reason=${reason}"
}

for point in before_staging before_mark_bad after_mark_bad index_retired after_invalid \
  before_write_intent after_write_intent during_repair after_target_mount after_source_mount \
  mirror during_mirror after_mirror after_package_copy after_child_mounts dpkg after_dpkg \
  boot_artifacts boot_verify firmware after_unmount reserve final_fsck before_overlay \
  after_overlay before_staged after_staged after_settlement before_failed after_failed \
  corrupt_state nested_terminal missing_state orphan_dirty_intent corrupt_stamps legacy_staging corrupt_intent \
  contradictory_intent intent_directory swapped_identity failed_mark_bad legacy_prewrite \
  legacy_prewrite_absent legacy_mid truncated_prewrite truncated_prewrite_confirmed \
  malformed_confirmed nested_confirmed nested_kernel nested_base empty_prewrite attempt_prewrite foreign_invalid \
  foreign_pending foreign_intent staged_invalid staged_missing_overlay staged_foreign_confirmed staged_unknown_overlay_key \
  exhausted_listed sole_admitted unreadable_record legacy_selector; do
  label="crash matrix ${point}"
  stage_fixture_reset
  target="${CERALIVE_KERNEL_STAGE_TARGET}"
  printf 'original rollback\n' >"${target}/rollback"
  pristine_hash="$(target_hash)"
  crash="${point}" failure="" want_snapshot='staging/invalid/unlisted' want=quarantine point_fault="" readmit=0
  cut_reason=kernel_interrupted
  case "${point}" in
    before_staging) want_snapshot='absent/confirmed/listed'; want=fresh ;;
    before_mark_bad) want_snapshot='staging/confirmed/listed'; want=preserve ;;
    after_mark_bad|index_retired) want_snapshot='staging/confirmed/unlisted' ;;
    after_overlay|before_staged) want_snapshot='staging/pending/unlisted' ;;
    after_staged) want_snapshot='staged/pending/unlisted'; want=committed ;;
    after_settlement) want_snapshot='staged/pending/unlisted'; want=committed ;;
    before_failed) failure=final-fsck ;;
    after_failed) failure=final-fsck; want_snapshot='failed/invalid/unlisted'; want=fresh ;;
    # Pre-write cuts carry the original confirmed overlay, or none at all.
    legacy_prewrite|truncated_prewrite_confirmed|malformed_confirmed|nested_confirmed|nested_kernel|nested_base|foreign_invalid|foreign_pending|intent_directory)
      crash=before_mark_bad; want_snapshot='staging/confirmed/listed' ;;
    legacy_prewrite_absent|truncated_prewrite|empty_prewrite|attempt_prewrite|foreign_intent)
      crash=before_mark_bad; want_snapshot='staging/absent/listed'; rm -f "${OVERLAY}" ;;
    legacy_mid|orphan_dirty_intent) crash=during_mirror ;;
    staged_*) crash=after_staged; want_snapshot='staged/pending/unlisted'; cut_reason=kernel_staging_failed ;;
    corrupt_state|nested_terminal|missing_state|corrupt_stamps|legacy_staging|corrupt_intent|contradictory_intent|\
    swapped_identity|failed_mark_bad|exhausted_listed|sole_admitted|unreadable_record|legacy_selector)
      crash=before_staged; want_snapshot='staging/pending/unlisted' ;;
  esac
  case "${point}" in
    # A valid marker-free journal from the base writer, before its first revocation.
    legacy_prewrite|legacy_prewrite_absent) want=preserve ;;
    # Something outside the writers re-admitted OTHER: recovery must revoke it again.
    corrupt_state|nested_terminal|missing_state|orphan_dirty_intent|corrupt_stamps|legacy_staging|corrupt_intent|contradictory_intent|swapped_identity|failed_mark_bad)
      readmit=1 ;;
  esac
  RECOVERY_NETWORK=online FAIL_TOOL="${failure}" KILL_AT="${crash}" stage_run >"${WORK}/crash.out" 2>&1
  rc=$?
  snapshot="$(tuple)"
  case "${point}" in
    after_invalid|before_write_intent|after_write_intent|during_repair|after_target_mount|after_source_mount|\
    mirror|during_mirror|after_mirror|after_package_copy|after_child_mounts|dpkg|after_dpkg|boot_artifacts|\
    boot_verify|firmware|after_unmount|reserve|final_fsck|before_overlay)
      assert_contains "${label}: reached named cut" "${FIXTURE}/events" "interrupted ${point}" ;;
  esac
  if [[ "${rc}" != 137 || "${snapshot}" != "${want_snapshot}" ]]; then
    bad "${label}: crash setup expected 137 ${want_snapshot}, got ${rc} ${snapshot}"
    continue
  fi
  boot_safe || { bad "${label}: the selector can boot an uncommitted replacement at the cut ($(boots))"; continue; }
  case "${crash}" in
    during_repair)
      if [[ ! -f "${target}/repair-write" || -e "${FIXTURE}/installed" || "$(jq -r .target_write "${INTENT}")" != possible ]]; then
        bad "${label}: first target write lacked durable write intent"; continue
      fi
      ok "${label}: possible intent precedes partial repair and installation" ;;
    during_mirror) [[ "$(<"${target}/rollback")" == 'partially copied' ]] || { bad "${label}: partial mirror did not write"; continue; } ;;
    after_mirror|after_package_copy|after_child_mounts|dpkg|after_dpkg|boot_artifacts|boot_verify|firmware|after_unmount|\
    reserve|final_fsck|before_overlay|after_overlay|before_staged|after_staged|after_settlement|before_failed|after_failed)
      [[ ! -e "${target}/rollback" ]] || { bad "${label}: mirror did not replace rollback bytes"; continue; } ;;
    *) [[ "$(<"${target}/rollback")" == 'original rollback' ]] || { bad "${label}: original bytes not intact"; continue; } ;;
  esac
  if (( readmit )); then stage_readmit; snapshot="${snapshot%/*}/listed"; fi
  case "${point}" in
    corrupt_state) printf '{"damaged":' >"${STATE}"; want=refused ;;
    nested_terminal)
      if [[ "$(jq -r .target_write "${INTENT}")" != possible || "$(listing)" != listed ]]; then
        bad "${label}: fixture lacks possible write and external readmission"; continue
      fi
      jq '{unexpected: (.state="failed")}' "${STATE}" >"${WORK}/edit"; mv "${WORK}/edit" "${STATE}"
      want=refused ;;
    missing_state|orphan_dirty_intent) rm "${STATE}"; want=orphan ;;
    corrupt_stamps) jq '.timestamps.staging="invalid"' "${STATE}" >"${WORK}/edit"; mv "${WORK}/edit" "${STATE}"; want=refused ;;
    legacy_staging|legacy_mid|legacy_prewrite|legacy_prewrite_absent)
      # The base writer's state: the same journal without the write marker.
      rm "${INTENT}" ;;
    corrupt_intent) printf '{"attempt":"%s","target_write":"unknown"}\n' "${TEST_ATTEMPT}" >"${INTENT}" ;;
    contradictory_intent) printf '{"attempt":"%s","target_write":"pristine"}\n' "${TEST_ATTEMPT}" >"${INTENT}" ;;
    intent_directory) rm "${INTENT}"; mkdir "${INTENT}" ;;
    # A marker bound to another attempt is not evidence about this journal.
    foreign_intent) printf '{"attempt":"%s","target_write":"pristine"}\n' "${FOREIGN_ATTEMPT}" >"${INTENT}" ;;
    swapped_identity) jq '.target_slot="A" | .booted_slot_at_stage="B"' "${STATE}" >"${WORK}/edit"; mv "${WORK}/edit" "${STATE}"; want=refused ;;
    failed_mark_bad) point_fault=mark-bad ;;
    truncated_prewrite|truncated_prewrite_confirmed|malformed_confirmed|nested_confirmed|nested_kernel|nested_base)
      head -c 48 "${STATE}" >"${WORK}/edit"; mv "${WORK}/edit" "${STATE}"; want=refused
      case "${point}" in
        truncated_prewrite_confirmed) want=kept ;;
        # Only a complete record vouches for the slot: neither of these does.
        malformed_confirmed) printf '{"status":"confirmed"}\n' >"${OVERLAY}" ;;
        nested_confirmed) printf '{"unexpected":{"status":"confirmed"}}\n' >"${OVERLAY}" ;;
        nested_kernel) jq '.kernel |= {unexpected: .}' "${OVERLAY}" >"${WORK}/edit"; mv "${WORK}/edit" "${OVERLAY}" ;;
        nested_base) jq '.base_bundle_identity |= {unexpected: .}' "${OVERLAY}" >"${WORK}/edit"; mv "${WORK}/edit" "${OVERLAY}" ;;
      esac ;;
    empty_prewrite) : >"${STATE}"; want=refused ;;
    attempt_prewrite) jq '.attempt="not-a-uuid"' "${STATE}" >"${WORK}/edit"; mv "${WORK}/edit" "${STATE}"; want=refused ;;
    # Records of another attempt beside a pristine journal: an earlier writer may have run.
    foreign_invalid) printf '{"status":"invalid","attempt":"%s","reason":"kernel_staging"}\n' "${FOREIGN_ATTEMPT}" >"${OVERLAY}" ;;
    foreign_pending) jq --arg attempt "${FOREIGN_ATTEMPT}" '.attempt=$attempt' "${WORK}/pending-overlay.json" >"${OVERLAY}" ;;
    # A committed journal whose overlay does not match is no commit: settle it.
    staged_invalid) printf '{"status":"invalid","attempt":"%s","reason":"kernel_staging"}\n' "${TEST_ATTEMPT}" >"${OVERLAY}" ;;
    staged_missing_overlay) rm "${OVERLAY}" ;;
    staged_unknown_overlay_key) jq '.unexpected=true' "${OVERLAY}" >"${WORK}/edit"; mv "${WORK}/edit" "${OVERLAY}" ;;
    staged_foreign_confirmed) jq --arg attempt "${FOREIGN_ATTEMPT}" '.attempt=$attempt | .status="confirmed"' \
      "${WORK}/pending-overlay.json" >"${OVERLAY}" ;;
    # `bad` is not exclusion: an exhausted head slot is still the last resort.
    exhausted_listed) boot_record_state "${CERALIVE_BOOT_STATE_FILE}" 'B A' 3 0 ;;
    # Revoking OTHER here would leave no slot to boot; the record is not readable; or
    # the active selector would not honour the record: nothing can settle this.
    sole_admitted) boot_record_state "${CERALIVE_BOOT_STATE_FILE}" B 0 3; want=unrevocable ;;
    unreadable_record) truncate -s 10 "${CERALIVE_BOOT_STATE_FILE}".[12]; want=unrevocable ;;
    legacy_selector) cp "${FIXTURE}/boot-legacy.scr" "${FIXTURE}/boot/boot.scr"; want=unrevocable ;;
  esac
  snapshot="$(tuple)"
  cut_save
  boot_record_copy "${CERALIVE_BOOT_STATE_FILE}" "${WORK}/cut-record"
  cut_listing="${snapshot##*/}"
  for entry in new --recover; do
    for network in offline online; do
      faults=none
      if [[ -n "${point_fault}" ]]; then
        faults="${point_fault}"
      elif [[ "${want}" == quarantine || "${want}" == refused || "${want}" == orphan ||
              ( "${want}" == preserve && "${network}" == online ) ]]; then
        if [[ "${cut_listing}" == listed ]]; then faults="none mark-bad revocation"; else faults="none revocation"; fi
      fi
      for fault in ${faults}; do
        matrix_retry "${entry}" "${network}" "${want}" "${fault}"
      done
    done
  done
done

# A valid journal of a previous run whose target is now the booted slot names the
# current inactive slot only as its read-only source: never revoke that slot.
OVERLAY_A="${FIXTURE}/state/slot-overlay-A.json"
for other_overlay in absent confirmed; do
  stage_fixture_reset
  printf 'original rollback\n' >"${CERALIVE_KERNEL_STAGE_TARGET}/rollback"
  RECOVERY_NETWORK=online KILL_AT=before_mark_bad stage_run >"${WORK}/crash.out" 2>&1
  assert_eq "stale journal ${other_overlay}: interrupted before its first revocation" 137 "$?"
  stage_fixture_boot_b
  [[ "${other_overlay}" == confirmed ]] || rm "${OVERLAY_A}"
  cut_save
  for entry in new --recover; do
    for network in offline online; do
      label="stale journal B->A ${other_overlay}/${entry}/${network}"
      cut_restore
      cp "${STATE}" "${WORK}/pre-state"
      rm -f "${WORK}/pre-overlay"
      [[ ! -f "${OVERLAY_A}" ]] || cp "${OVERLAY_A}" "${WORK}/pre-overlay"
      retry_before="$(target_hash)"
      : >"${FIXTURE}/events"
      if [[ "${entry}" == new ]]; then
        out="$(RECOVERY_NETWORK="${network}" TEST_ATTEMPT=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb stage_run 2>&1)"
      else
        out="$(RECOVERY_NETWORK="${network}" stage_recover 2>&1)"
      fi
      rc=$?
      if [[ "${rc}" == 75 && "${out##*$'\n'}" == 'ceralive-kernel-stage: kernel_identity_mismatch' &&
            "$(listing)" == listed ]] && untouched &&
        cmp -s "${WORK}/pre-state" "${STATE}" && same_file "${WORK}/pre-overlay" "${OVERLAY_A}" && no_writes; then
        ok "${label}: inactive A kept listed, stale record preserved"
      else
        printf -v escaped '%q' "${out}"
        bad "${label}: retry=${rc} log=${escaped} listing=$(listing)"
      fi
    done
  done
done

# Commit/abort conformance. CeraUI arms any `staged` record beside a matching pending
# overlay whatever the stage unit's exit, so every kill or failure from the pending
# overlay through the final exclusion check, and every fault in the abort, must leave either no
# `staged` record or a commit the real activation helper arms. Recovery (twice, to
# prove a rerun is safe) never produces one and never undoes one.
arm() {
  CERALIVE_ACTIVATION_STATE_DIR="${FIXTURE}/state" CERALIVE_ACTIVATION_LOCK="${FIXTURE}/activation.lock" \
    CERALIVE_STREAMING_MARKER="${FIXTURE}/streaming" bash "${REPO}/mkosi/runtime/ceralive-rauc-activate.sh" --arm
}
# <boundary>=<outcome>: the required outcome is fixed per boundary. Once `staged` is
# durable (even when its directory sync failed) nothing may undo it.
for case in kill:before_overlay=abort kill:after_overlay=abort kill:before_staged=abort \
  kill:after_staged=commit kill:after_settlement=commit fail:pending-sync=abort fail:staged-sync=abort \
  fail:staged-dir-sync=commit fail:final-order=commit fail:final-order-after=commit \
  abort:final-fsck:revocation=abort abort:staged-sync:revocation=abort abort:staged-sync:overlay=abort \
  abort:staged-sync:state=abort; do
  label="commit conformance ${case}"
  stage_fixture_reset
  required="${case#*=}"
  IFS=: read -r kind cut abort_fault <<<"${case%=*}"
  if [[ "${kind}" == kill ]]; then
    RECOVERY_NETWORK=online KILL_AT="${cut}" stage_run >"${WORK}/out" 2>&1
  else
    RECOVERY_NETWORK=online FAIL_TOOL="${cut}" FAIL_ABORT="${abort_fault:-}" stage_run >"${WORK}/out" 2>&1
  fi
  rc=$?
  if [[ "${kind}" == kill ]]; then
    [[ "${rc}" == 137 ]] || { bad "${label}: SIGKILL did not fire (rc=${rc})"; continue; }
  else
    [[ "${rc}" == 75 ]] && grep -Fxq "fault ${cut}" "${FIXTURE}/events" ||
      { bad "${label}: ${cut} did not fire (rc=${rc})"; continue; }
  fi
  if [[ "${kind}" == abort ]]; then
    case "${abort_fault}:${cut}" in
      overlay:*|revocation:staged-sync) immediate=staging/pending/unlisted ;;
      revocation:*|state:*) immediate=staging/invalid/unlisted ;;
    esac
    grep -Fxq "fault abort-${abort_fault}" "${FIXTURE}/events" &&
      [[ "$(tuple)" == "${immediate}" && -f "${INTENT}" ]] ||
      { bad "${label}: abort fault did not leave ${immediate} plus intent ($(tuple))"; continue; }
  fi
  first="$(journal_state)"
  if [[ "${first}" == staged ]]; then outcome=commit; else outcome=abort; fi
  [[ "${outcome}" == "${required}" ]] || { bad "${label}: ${outcome}, required ${required} ($(tuple))"; continue; }
  if [[ "${first}" == staged ]]; then
    committed=1
    jq -e --slurpfile state "${STATE}" '.status=="pending" and .attempt==$state[0].attempt' "${OVERLAY}" >/dev/null \
      || { bad "${label}: staged without its matching pending overlay"; continue; }
  else
    committed=0
    [[ "${first}" == staging || "${first}" == failed ]] || { bad "${label}: unexpected journal ${first}"; continue; }
  fi
  [[ "${rc}" != 0 ]] || { bad "${label}: a cut or failure reported success"; continue; }
  boot_safe || { bad "${label}: the selector can boot an uncommitted replacement ($(boots))"; continue; }
  case "${case}" in
    kill:after_staged=commit|fail:staged-dir-sync=commit)
      # CeraUI can arm the commit directly before a later stager clears intent.
      cut_save
      [[ "$(jq -r .target_write "${INTENT}")" == possible ]] &&
        arm >"${WORK}/direct-arm.out" 2>&1 &&
        [[ "$(journal_state)" == armed && "$(jq -r .target_write "${INTENT}")" == possible ]] \
        && ok "${label}: direct --arm accepts commit with possible intent" \
        || bad "${label}: direct --arm did not accept commit with possible intent"
      cut_restore ;;
  esac
  sequence="${first}"
  for pass in 1 2; do
    RECOVERY_NETWORK=online stage_recover >"${WORK}/recover-${pass}.out" 2>&1
    recover_rc=$?
    sequence+=" -> $(journal_state)/${recover_rc}"
  done
  if (( committed )); then
    [[ "${sequence}" == 'staged -> staged/0 -> staged/0' ]] && arm >"${WORK}/arm.out" 2>&1 &&
      [[ "$(journal_state)" == armed ]] \
      && ok "${label}: committed (${sequence}); --arm accepts it" \
      || bad "${label}: commit not kept or not armable (${sequence}): $(cat "${WORK}/arm.out")"
  else
    [[ "${sequence}" == "${first} -> failed/0 -> failed/0" && "$(overlay_status "${OVERLAY}")/$(listing)" == invalid/unlisted ]] &&
      ! arm >"${WORK}/arm.out" 2>&1 \
      && ok "${label}: never staged (${sequence}); --arm refuses" \
      || bad "${label}: abort settled wrongly (${sequence}, $(tuple)): $(cat "${WORK}/recover-1.out")"
  fi
done

# A marker that cannot be persisted refuses before any journal, selector or target write.
stage_fixture_reset
printf 'original rollback\n' >"${CERALIVE_KERNEL_STAGE_TARGET}/rollback"
FAIL_TOOL=intent-sync run_refused intent_persistence_failed
[[ ! -e "${STATE}" && ! -e "${INTENT}" && "$(listing)" == listed && "$(overlay_status "${OVERLAY}")" == confirmed &&
   "$(<"${CERALIVE_KERNEL_STAGE_TARGET}/rollback")" == 'original rollback' ]] &&
  ! compgen -G "${INTENT}.tmp.*" >/dev/null \
  && ok "marker write failure: refused before any journal, selector or target write" || bad "marker write failure: $(tuple)"

# A directory at the marker path is not a persisted marker but damaged evidence:
# recovery revokes OTHER (proven), invalidates its overlay, removes the directory and
# refuses the request; the next request stages.
stage_fixture_reset
mkdir "${INTENT}"
printf 'original rollback\n' >"${CERALIVE_KERNEL_STAGE_TARGET}/rollback"
RECOVERY_NETWORK=online run_refused kernel_interrupted
[[ "$(tuple)" == absent/invalid/unlisted && ! -e "${INTENT}" &&
   "$(<"${CERALIVE_KERNEL_STAGE_TARGET}/rollback")" == 'original rollback' ]] \
  && ok "marker directory: settled as damaged evidence, nothing written to the target" || bad "marker directory: $(tuple)"
RECOVERY_NETWORK=online stage_run >"${WORK}/out" 2>&1
assert_eq "marker directory: the next request stages" 0/staged/pending/unlisted "$?/$(tuple)"

for damaged in kernel-state slot-overlay-B kernel-quarantine; do
  stage_fixture_reset
  cp "${WORK}/staged-state.json" "${STATE}"
  cp "${WORK}/pending-overlay.json" "${OVERLAY}"
  jq '[.kernel]' "${OVERLAY}" >"${FIXTURE}/state/kernel-quarantine.json"
  file="${FIXTURE}/state/${damaged}.json"
  truncate -s -1 "${file}"
  printf '\0' >>"${file}"
  cp -r "${FIXTURE}/state" "${WORK}/before-${damaged}"
  stage_recover >"${WORK}/out" 2>&1
  assert_eq "${damaged} NUL: recovery refuses" 75 "$?"
  assert_eq "${damaged} NUL: selector excludes OTHER" unlisted "$(listing)"
  arm >"${WORK}/out" 2>&1
  assert_eq "${damaged} NUL: activation refuses" 1 "$?"
  diff -qr "${WORK}/before-${damaged}" "${FIXTURE}/state" >/dev/null \
    && ok "${damaged} NUL: evidence unchanged, no activation marker" || bad "${damaged} NUL: records changed"
done

stage_fixture_reset
FAIL_TOOL=changed-journal stage_run >"${WORK}/out" 2>&1
assert_eq "changed journal: stage refuses stale commit" 75 "$?"
assert_contains "changed journal: settlement diagnostic" "${WORK}/out" state_settlement_failed
cmp -s "${FIXTURE}/replacement" "${STATE}" && [[ -f "${INTENT}" && "$(listing)" == unlisted ]] \
  && ok "changed journal: neither commit nor abort overwrites the replacement" \
  || bad "changed journal: lost replacement or intent, or granted OTHER"

for fault in nul-readback truncated-readback; do
  stage_fixture_reset
  KILL_AT=during_mirror stage_run >"${WORK}/out" 2>&1
  assert_eq "${fault}: interrupted during mirror" 137 "$?"
  cp "${INTENT}" "${WORK}/original-intent"
  FAIL_TOOL="${fault}" stage_recover >"${WORK}/out" 2>&1
  assert_eq "${fault}: recovery refuses" 75 "$?"
  assert_contains "${fault}: settlement failure" "${WORK}/out" state_settlement_failed
  cmp -s "${INTENT}" "${WORK}/original-intent" && [[ "$(listing)" == unlisted ]] \
    && ok "${fault}: intent retained" || bad "${fault}: lost intent or admitted OTHER"
done

# Recovery must settle the same interrupted transaction regardless of JSON layout.
for layout in compact multiline indented reordered truncated stale-readback; do
  stage_fixture_reset
  KILL_AT=during_mirror stage_run >"${WORK}/out" 2>&1
  assert_eq "${layout}: interrupted during mirror" 137 "$?"
  cp "${STATE}" "${WORK}/original-state"
  case "${layout}" in
    multiline) sed 's/"state":/"state":\n/' "${WORK}/original-state" >"${STATE}" ;;
    indented) jq --indent 4 . "${WORK}/original-state" >"${STATE}" ;;
    reordered) jq -S . "${WORK}/original-state" | sed 's/"reason": /"reason" :\n  /' >"${STATE}" ;;
    truncated) head -c -2 "${WORK}/original-state" >"${STATE}" ;;
  esac
  if [[ "${layout}" == truncated || "${layout}" == stale-readback ]]; then
    cp "${STATE}" "${WORK}/unsettled"
    reason=kernel_identity_mismatch
    [[ "${layout}" != stale-readback ]] || reason=state_settlement_failed
    FAIL_TOOL="${layout}" stage_recover >"${WORK}/out" 2>&1
    assert_eq "${layout}: recovery refuses" 75 "$?"
    assert_contains "${layout}: refusal reason" "${WORK}/out" "${reason}"
    cmp -s "${WORK}/unsettled" "${STATE}" && [[ -f "${INTENT}" && "$(listing)" == unlisted ]] \
      && ok "${layout}: evidence retained" || bad "${layout}: lost evidence or admitted OTHER"
    continue
  fi
  jq -es '.[0] == .[1]' "${WORK}/original-state" "${STATE}" >/dev/null
  assert_eq "${layout}: unchanged journal contents" 0 "$?"
  for pass in 1 2; do
    stage_recover >"${WORK}/out" 2>&1
    assert_eq "${layout}: recovery ${pass}" 0/failed/invalid/unlisted "$?/$(tuple)"
    [[ ! -e "${INTENT}" && "$(stat -c %a "${STATE}")" == 600 ]] &&
      jq -e '.reason == "kernel_interrupted" and (.timestamps.failed | endswith("Z"))' "${STATE}" >/dev/null \
      && ok "${layout}: settled journal ${pass}" || bad "${layout}: incomplete settlement ${pass}"
  done
  TEST_ATTEMPT=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb stage_run >"${WORK}/out" 2>&1
  assert_eq "${layout}: fresh staging succeeds" 0/staged/pending/unlisted "$?/$(tuple)"
done

# Recovery must resolve ownership before interpreting today's OTHER.
for loss in missing truncated; do
  stage_fixture_reset
  KILL_AT=after_staged stage_run >"$WORK/cut" 2>&1
  assert_eq "$loss: staged before reboot" 137 "$?"
  stage_fixture_boot_b
  mv "$OVERLAY_A" "$OVERLAY"
  real_selector set-primary B
  if [[ "$loss" == missing ]]; then rm "$STATE"; else truncate -s -2 "$STATE"; fi
  stage_recover >"$WORK/out" 2>&1; rc=$?
  assert_eq "$loss: recovery on B protects A" 75/A/3/0 "$rc/$(real_selector get-order)/$(real_selector get-left A)/$(real_selector get-left B)"
  [[ ! -e "$OVERLAY_A" && -f "$INTENT" ]] && ok "$loss: retained intent, untouched A" || bad "$loss: wrong recovery owner"
done
stage_fixture_reset
KILL_AT=during_mirror stage_run >"$WORK/cut" 2>&1
assert_eq 'terminal conflict: cut during copy' 137 "$?"
jq '.state="failed" | .reason="kernel_staging_failed"' "$STATE" >"$WORK/terminal"
jq '.target_slot="A" | .booted_slot_at_stage="B"' "$WORK/terminal" >"$STATE"
stage_readmit
stage_recover >"$WORK/out" 2>&1; rc=$?
assert_eq 'opposite terminal journal: excludes dirty B' 0/A/3/0 "$rc/$(real_selector get-order)/$(real_selector get-left A)/$(real_selector get-left B)"
[[ ! -e "$INTENT" ]] && ok 'opposite terminal journal: conflict settled' || bad 'conflicting intent blocks recovery'
mv "$WORK/terminal" "$STATE"
stage_readmit
stage_recover >"$WORK/out" 2>&1; rc=$?
assert_eq 'terminal conflict: excludes dirty target before settlement' 0/A/3/0 "$rc/$(real_selector get-order)/$(real_selector get-left A)/$(real_selector get-left B)"
[[ ! -e "$INTENT" ]] && ok 'terminal conflict: settled after exclusion' || bad 'terminal conflict: unsettled'

for bootname in A B; do
  stage_fixture_reset
  if [[ "${bootname}" == A ]]; then target=B; else stage_fixture_boot_b; target=A; fi
  if [[ "${bootname}" == B ]]; then
    stage_run >"${WORK}/out" 2>&1
    assert_eq "B->A: full staging succeeds" 0 "$?"
    jq -e '.target_slot=="A" and .booted_slot_at_stage=="B" and .reason==null' "${STATE}" >/dev/null
    assert_eq "B->A: successful writer keeps bootname encoding" 0 "$?"
    jq -e '.status=="pending" and .base_bundle_identity.slot=="rootfs.1"' "${FIXTURE}/state/slot-overlay-A.json" >/dev/null
    assert_eq "B->A: pending base retains the actual booted RAUC name" 0 "$?"
    stage_fixture_reset
    stage_fixture_boot_b
  fi
  jq --arg target "${target}" --arg booted "${bootname}" \
    '.state="staging" | .target_slot=$target | .booted_slot_at_stage=$booted | .reason=null |
     .timestamps={staging:"2026-10-01T00:00:00Z",staged:"2026-10-02T00:00:00.123Z"}' \
    "${WORK}/staged-state.json" >"${STATE}"
  jq '.status="confirmed"' "${WORK}/pending-overlay.json" >"${FIXTURE}/state/slot-overlay-${target}.json"
  stage_recover >"${WORK}/out" 2>&1
  assert_eq "${bootname}->${target}: conformant A/B recovery settles interrupted attempt" 0 "$?"
  assert_eq "${bootname}->${target}: recovered target is a bootname" "${target}" "$(jq -r .target_slot "${STATE}")"
  assert_eq "${bootname}->${target}: recovered booted slot is a bootname" "${bootname}" "$(jq -r .booted_slot_at_stage "${STATE}")"
  assert_eq "${bootname}->${target}: interruption uses adopted token" kernel_interrupted "$(jq -r .reason "${STATE}")"
  assert_eq "${bootname}->${target}: recovery marks target bad" bad "$(stage_eligibility)"
  jq -e 'keys==["attempt","reason","status"] and .status=="invalid"' "${FIXTURE}/state/slot-overlay-${target}.json" >/dev/null
  assert_eq "${bootname}->${target}: recovery invalidates lean overlay" 0 "$?"
  jq -e '.state=="failed" and .timestamps.staging=="2026-10-01T00:00:00Z" and
    .timestamps.staged=="2026-10-02T00:00:00.123Z" and (.timestamps.failed | endswith("Z"))' "${STATE}" >/dev/null
  assert_eq "${bootname}->${target}: state entry anchors retained during recovery" 0 "$?"
  jq '.acknowledged=true' "${STATE}" >"${WORK}/ack"
  cp "${WORK}/ack" "${STATE}"
  stage_recover >"${WORK}/out" 2>&1
  assert_eq "${bootname}->${target}: acknowledged restart is settled" 0 "$?"
  cmp -s "${WORK}/ack" "${STATE}" && ok "${bootname}->${target}: acknowledgement retains exact anchors" \
    || bad "${bootname}->${target}: restart rewrote acknowledged record"
done

for malformed in foreign-key non-utc invalid-calendar duplicate; do
  stage_fixture_reset
  python3 - "${WORK}/staged-state.json" "${STATE}" "${malformed}" <<'PY'
import json, pathlib, sys
record = json.loads(pathlib.Path(sys.argv[1]).read_text())
record["state"] = "staging"
kind = sys.argv[3]
record["timestamps"] = {
    "foreign-key": {"updated_at": "2026-10-01T00:00:00Z"},
    "non-utc": {"staging": "2026-10-01T00:00:00+02:00"},
    "invalid-calendar": {"staging": "2026-02-30T00:00:00Z"},
    "duplicate": None,
}[kind]
text = json.dumps(record, separators=(",", ":"))
if kind == "duplicate":
    text = text.replace('"timestamps":null', '"timestamps":{"staging":"2026-10-01T00:00:00Z","staging":"2026-10-02T00:00:00Z"}')
pathlib.Path(sys.argv[2]).write_text(text + "\n")
PY
  cp "${STATE}" "${WORK}/malformed-state"
  stage_recover >"${WORK}/out" 2>&1
  assert_eq "${malformed}: malformed entry map refused" 75 "$?"
  assert_contains "${malformed}: identified invalid authority" "${WORK}/out" kernel_identity_mismatch
  cmp -s "${WORK}/malformed-state" "${STATE}" && [[ "$(stage_eligibility)" == good ]] \
    && ok "${malformed}: no invented replacement anchors" || bad "${malformed}: malformed authority rewritten"
done

# A later verified mirror is the only local repair that replaces invalid identity.
stage_fixture_reset
printf '{"status":"invalid","attempt":"failed"}\n' >"${OVERLAY}"
printf '{"status":"confirmed","attempt":"booted","kernel":{"package":"fixture"}}\n' >"${FIXTURE}/state/slot-overlay-A.json"
cp "${OVERLAY}" "${WORK}/invalid-before-mirror"
# Drive the real shared overlay writer after the real copy/verify primitive.
verified_mirror() (
  # shellcheck source=mkosi/runtime/ceralive-slot-sync.sh
  source "${CERALIVE_SLOT_SYNC_LIB}"
  require_slot_mirror || exit 1
  OTHER_SLOT_OBJECT='{"bootname":"B"}'
  mkdir -p "${SOURCE_MNT}" "${TARGET_MNT}"
  export RSYNC_BIN=/usr/bin/rsync
  slot_mirror_copy_verify -a --checksum --delete || exit 1
  mirror_slot_overlay
)
verified_mirror >"${WORK}/out" 2>&1
assert_eq "incomplete confirmed overlay cannot certify a mirror" 1 "$?"
assert_contains "mirror rejects the incomplete source" "${WORK}/out" "invalid booted kernel overlay"
cmp -s "${OVERLAY}" "${WORK}/invalid-before-mirror" \
  && ok "rejected mirror retains invalid identity" || bad "rejected mirror changed the target identity"
booted_overlay confirmed
verified_mirror >"${WORK}/out" 2>&1
assert_eq "verified mirror replaces invalid overlay" 0 "$?"
cmp -s "${OVERLAY}" "${FIXTURE}/state/slot-overlay-A.json" \
  && ok "target reports booted overlay, never retained bundle" || bad "overlay not mirrored"

bash "${HERE}/kernel-stage-contract-fixtures.sh" "${WORK}/contract" >"${WORK}/contract.log" 2>&1
assert_eq "contract emitter runs actual successful and failing producer paths" 0 "$?"
python3 - "${WORK}/contract" "${HERE}/fixtures/kernel-stage-contract" <<'PY'
import datetime, json, pathlib, sys, uuid
for directory in sys.argv[1:]:
    root = pathlib.Path(directory)
    records = {name: json.loads((root / f"{name}.json").read_text())
               for name in ("staged-state", "failed-state", "pending-overlay", "invalid-overlay")}
    for name in ("staged-state", "failed-state"):
        record = records[name]
        uuid.UUID(record["attempt"])
        assert (record["target_slot"], record["booted_slot_at_stage"]) == ("B", "A")
        for stamp in record["timestamps"].values():
            assert stamp.endswith("Z")
            datetime.datetime.fromisoformat(stamp)
    assert records["staged-state"]["reason"] is None
    assert set(records["staged-state"]["timestamps"]) == {"staging", "staged"}
    assert records["failed-state"]["reason"] == "kernel_staging_failed"
    assert set(records["failed-state"]["timestamps"]) == {"staging", "failed"}
    assert set(records["invalid-overlay"]) == {"status", "attempt", "reason"}
    assert records["invalid-overlay"]["status"] == "invalid"
    assert records["pending-overlay"]["base_bundle_identity"]["slot"] == "rootfs.0"
PY
assert_eq "emitted records retain consumer slot, reason, envelope and timestamp contracts" 0 "$?"

printf '\nRESULT: %d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
