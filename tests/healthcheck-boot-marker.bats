#!/usr/bin/env bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export CERALIVE_HEALTHCHECK_CONF="$BATS_TEST_TMPDIR/update.conf"
  export CERALIVE_ACTIVATION_LOCK="$BATS_TEST_TMPDIR/activation.lock"
  export CERALIVE_HEALTHCHECK_MARKER="$BATS_TEST_TMPDIR/.slot-marked-good"
  export CERALIVE_HEALTHCHECK_BOOT_ID_FILE="$BATS_TEST_TMPDIR/boot_id"
  export CERALIVE_BOOT_STATE_FILE="$BATS_TEST_TMPDIR/boot_state"
  export TEST_STATE_HELPER="$ROOT/mkosi/platform/boot/ceralive-boot-state.sh"
  export TEST_SLOT=B
  export TEST_CALLS="$BATS_TEST_TMPDIR/calls"
  export RAUC_BIN="$BATS_TEST_TMPDIR/rauc"
  export SYSTEMCTL_BIN="$BATS_TEST_TMPDIR/systemctl"
  export CERASTREAM_BIN="$BATS_TEST_TMPDIR/encoder"
  export SRTLA_SEND_BIN="$BATS_TEST_TMPDIR/sender"
  export CURL_BIN=true
  export DPKG_BIN="$BATS_TEST_TMPDIR/dpkg"
  export CERALIVE_DPKG_STATUS_FILE="$BATS_TEST_TMPDIR/status"
  export CERALIVE_DPKG_UPDATES_DIR="$BATS_TEST_TMPDIR/updates"
  export CERALIVE_DPKG_RECOVERED="$BATS_TEST_TMPDIR/dpkg-recovered"
  export CERALIVE_PARTLABEL_FAILURE="$BATS_TEST_TMPDIR/partlabel-guard.failed"
  export CERALIVE_HEALTHY_STATE_FILE="$BATS_TEST_TMPDIR/healthy-state.json"
  export CERALIVE_OS_RELEASE_FILE="$BATS_TEST_TMPDIR/os-release"
  export CERALIVE_HEALTHCHECK_CMDLINE_FILE="$BATS_TEST_TMPDIR/cmdline"
  export CERALIVE_DEBUG_MARKER="$BATS_TEST_TMPDIR/debug-image"
  export CERALIVE_FORCE_HEALTHCHECK_FAIL="$BATS_TEST_TMPDIR/force-healthcheck-fail"
  printf 'BUILD_ID="image-27"\n' > "$CERALIVE_OS_RELEASE_FILE"
  printf 'root=PARTLABEL=rootfs_b cera_slot=B\n' > "$CERALIVE_HEALTHCHECK_CMDLINE_FILE"
  printf 'Package: ceralive-device\nStatus: install ok installed\n' > "$CERALIVE_DPKG_STATUS_FILE"
  mkdir -p "$CERALIVE_DPKG_UPDATES_DIR"
  printf 'HEALTHCHECK_TIMEOUT=0\n' > "$CERALIVE_HEALTHCHECK_CONF"
  printf '847ee4ac-0b00-4043-8d1b-5a5e1eb5b930\n' > "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  printf 'marked-good 2026-07-19T17:06:10Z\n' > "$CERALIVE_HEALTHCHECK_MARKER"
  : > "$TEST_CALLS"
  cat > "$RAUC_BIN" <<'SH'
#!/bin/bash
[[ "$*" == 'status mark-good' ]] || exit 90
printf 'mark-good %s\n' "$TEST_SLOT" >> "$TEST_CALLS"
[[ ${TEST_RAUC_FAIL:-0} == 0 ]] || exit 1
bash "$TEST_STATE_HELPER" set-state "$TEST_SLOT" good
SH
  cat > "$SYSTEMCTL_BIN" <<'SH'
#!/bin/bash
printf 'check-service\n' >> "$TEST_CALLS"
exit "${TEST_SERVICE_FAIL:-0}"
SH
  cat > "$DPKG_BIN" <<'SH'
#!/bin/bash
case "$*" in
  '--audit')
    printf 'audit\n' >> "$TEST_CALLS"
    [[ ${TEST_DPKG_BAD:-0} == 0 ]] || { printf 'broken package\n'; exit 1; }
    ;;
  '--configure -a')
    printf 'configure\n' >> "$TEST_CALLS"
    [[ ${TEST_CONFIGURE_FAIL:-0} == 0 ]] || exit 1
    rm -f "$CERALIVE_DPKG_UPDATES_DIR"/*
    ;;
  *) exit 90 ;;
esac
SH
  cat > "$CERASTREAM_BIN" <<'SH'
#!/bin/bash
printf 'check-encoder\n' >> "$TEST_CALLS"
if [[ ${TEST_ENCODER_FAIL:-0} == 1 ]]; then
  echo 'error while loading shared libraries: libsrt.so.1.5: cannot open shared object file'
  exit 127
fi
SH
  printf '#!/bin/bash\nexit 0\n' > "$SRTLA_SEND_BIN"
  chmod +x "$RAUC_BIN" "$SYSTEMCTL_BIN" "$CERASTREAM_BIN" "$SRTLA_SEND_BIN" "$DPKG_BIN"
  bash "$TEST_STATE_HELPER" init
  bash "$TEST_STATE_HELPER" set-state B bad
}

teardown() {
  if [[ -n "${DPKG_HOLDER_PID:-}" ]]; then
    kill "$DPKG_HOLDER_PID" 2>/dev/null || true
    wait "$DPKG_HOLDER_PID" 2>/dev/null || true
  fi
}

assert_no_match() {
  local rc=0
  grep "$@" || rc=$?
  [ "$rc" -eq 1 ]
}

@test "a forward wall clock step cannot consume the health retry budget" {
  export PATH="$BATS_TEST_TMPDIR:$PATH"
  printf 'HEALTHCHECK_TIMEOUT=60\nHEALTHCHECK_RETRY_INTERVAL=0\n' >"$CERALIVE_HEALTHCHECK_CONF"
  cat >"$BATS_TEST_TMPDIR/date" <<'SH'
#!/bin/bash
if [[ $1 == +%s ]]; then
  if grep -qx check-service "$TEST_CALLS"; then echo 1100; else echo 1000; fi
else
  exec /usr/bin/date "$@"
fi
SH
  cat >"$SYSTEMCTL_BIN" <<'SH'
#!/bin/bash
if ! grep -qx check-service "$TEST_CALLS"; then echo check-service >>"$TEST_CALLS"; exit 1; fi
echo retry >>"$TEST_CALLS"
SH
  chmod +x "$BATS_TEST_TMPDIR/date"
  bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  grep -Fxq retry "$TEST_CALLS"
  grep -Fxq 'mark-good B' "$TEST_CALLS"
}

@test "broken dpkg refuses mark-good even when the current boot marker exists" {
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$CERALIVE_HEALTHCHECK_MARKER"
  export TEST_DPKG_BAD=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  assert_no_match -q mark-good "$TEST_CALLS"
}

@test "pending dpkg updates or an unreadable audit refuses confirmation" {
  printf 'pending\n' > "$CERALIVE_DPKG_UPDATES_DIR/0000"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
  rm "$CERALIVE_DPKG_UPDATES_DIR/0000" "$DPKG_BIN"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
}

@test "an app restart during a live dpkg transaction cannot requeue the boot healthcheck" {
  local unit="$ROOT/mkosi/runtime/ceralive-healthcheck.service"
  local lock="$BATS_TEST_TMPDIR/lock-frontend"
  printf 'pending\n' > "$CERALIVE_DPKG_UPDATES_DIR/0000"
  flock -x "$lock" sleep 10 &
  DPKG_HOLDER_PID=$!
  local busy=0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! flock -n "$lock" true; then busy=1; break; fi
    sleep 0.01
  done
  [ "$busy" -eq 1 ]

  # This is the exact dpkg state seen on the Orange Pi. An explicit check must
  # still refuse it; the unit must not be stopped/restarted by ceralive's restart.
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *'dpkg updates directory is not empty'* ]]
  assert_no_match -q mark-good "$TEST_CALLS"
  grep -Fxq 'Wants=ceralive.service' "$unit"
  grep -Eq '^After=.*ceralive\.service' "$unit"
  assert_no_match -Eq '^(Requires|BindsTo|PartOf|Requisite)=.*ceralive\.service' "$unit"
}

@test "an interrupted dpkg with no live transaction still fails closed" {
  printf 'pending\n' > "$CERALIVE_DPKG_UPDATES_DIR/0000"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *'dpkg updates directory is not empty'* ]]
  assert_no_match -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "dpkg audit reporting a broken package refuses mark-good and triggers recovery" {
  export TEST_DPKG_BAD=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
  run bash "$ROOT/mkosi/runtime/ceralive-dpkg-recover.sh"
  [ "$status" -ne 0 ]
  grep -Fxq configure "$TEST_CALLS"
  grep -Fxq 'result=failure' "$CERALIVE_DPKG_RECOVERED"
}

@test "partlabel marker refuses confirmation even on the boot marker fast path" {
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$CERALIVE_HEALTHCHECK_MARKER"
  touch "$CERALIVE_PARTLABEL_FAILURE"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
}

@test "healthy record follows mark-good with boot slot build and status hash" {
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  python3 - "$CERALIVE_HEALTHY_STATE_FILE" "$CERALIVE_DPKG_STATUS_FILE" "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE" <<'PY'
import hashlib, json, pathlib, sys
record = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert set(record) == {'boot_id', 'slot', 'build_id', 'dpkg_status_sha256', 'recorded_at'}
assert record['boot_id'] == pathlib.Path(sys.argv[3]).read_text().strip()
assert record['slot'] == 'B' and record['build_id'] == 'image-27'
assert record['dpkg_status_sha256'] == hashlib.sha256(pathlib.Path(sys.argv[2]).read_bytes()).hexdigest()
assert record['recorded_at'].endswith('Z')
PY
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE.tmp" ]
}

@test "record falls back to the image's baked build commit when os-release lacks BUILD_ID" {
  printf 'VERSION_ID=13\n' > "$CERALIVE_OS_RELEASE_FILE"
  export CERALIVE_IMAGE_VERSION_FILE="$BATS_TEST_TMPDIR/image-build-commit"
  printf 'd92a84b8284541bc34bf0118662fad769bd80466\n' > "$CERALIVE_IMAGE_VERSION_FILE"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  grep -Fq '"build_id":"d92a84b8284541bc34bf0118662fad769bd80466"' "$CERALIVE_HEALTHY_STATE_FILE"
  grep -Fq '/etc/ceralive/image-build-commit' "$ROOT/mkosi/runtime/ceralive-slot-sync.sh"
}

@test "nested health fields do not authorize the already-confirmed fast path" {
  local status_sha
  status_sha="$(sha256sum "$CERALIVE_DPKG_STATUS_FILE" | cut -d' ' -f1)"
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" >"$CERALIVE_HEALTHCHECK_MARKER"
  printf '{"unexpected":{"boot_id":"%s","build_id":"image-27","dpkg_status_sha256":"%s"}}\n' \
    "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" "$status_sha" >"$CERALIVE_HEALTHY_STATE_FILE"
  export TEST_SERVICE_FAIL=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  grep -Fxq check-service "$TEST_CALLS"
  assert_no_match -q mark-good "$TEST_CALLS"
}

@test "conflicting duplicate health fields do not authorize the already-confirmed fast path" {
  local boot_id status_sha
  boot_id="$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")"
  status_sha="$(sha256sum "$CERALIVE_DPKG_STATUS_FILE" | cut -d' ' -f1)"
  printf 'boot-id %s\n' "$boot_id" >"$CERALIVE_HEALTHCHECK_MARKER"
  printf '{"boot_id":"%s","slot":"B","build_id":"image-27","dpkg_status_sha256":"%s","boot_id":"other-boot"}\n' \
    "$boot_id" "$status_sha" >"$CERALIVE_HEALTHY_STATE_FILE"
  export TEST_SERVICE_FAIL=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  grep -Fxq check-service "$TEST_CALLS"
  assert_no_match -q mark-good "$TEST_CALLS"
}

@test "vertical tab and form feed cannot authorize the same-boot fast path" {
  bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  cp "$CERALIVE_HEALTHY_STATE_FILE" "$BATS_TEST_TMPDIR/original"
  export TEST_SERVICE_FAIL=1
  for byte in '\v' '\f'; do
    : >"$TEST_CALLS"
    head -c -1 "$BATS_TEST_TMPDIR/original" >"$CERALIVE_HEALTHY_STATE_FILE"
    printf '%b' "$byte" >>"$CERALIVE_HEALTHY_STATE_FILE"
    run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
    echo "receipt suffix $byte: health=$status"
    [ "$status" -eq 1 ]
    grep -Fxq check-service "$TEST_CALLS"
    assert_no_match -q mark-good "$TEST_CALLS"
  done
}

@test "failed mark-good never writes healthy state" {
  export TEST_RAUC_FAIL=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "debug force-fail requires BOTH markers; either marker alone is inert" {
  touch "$CERALIVE_FORCE_HEALTHCHECK_FAIL"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  rm "$CERALIVE_FORCE_HEALTHCHECK_FAIL" "$CERALIVE_HEALTHCHECK_MARKER"
  touch "$CERALIVE_DEBUG_MARKER"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  rm "$CERALIVE_HEALTHCHECK_MARKER"
  touch "$CERALIVE_FORCE_HEALTHCHECK_FAIL"
  : > "$TEST_CALLS"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
}

@test "debug marker honors the /etc testing hook before an already-good fast path" {
  touch "$CERALIVE_DEBUG_MARKER" "$CERALIVE_FORCE_HEALTHCHECK_FAIL"
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$CERALIVE_HEALTHCHECK_MARKER"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *'debug-image healthcheck failure injection armed'* ]]
  assert_no_match -q mark-good "$TEST_CALLS"
}

@test "without debug marker the same /etc testing hook is inert" {
  touch "$CERALIVE_FORCE_HEALTHCHECK_FAIL"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *'healthcheck failure injection armed'* ]]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  grep -Fq '/etc/ceralive/testing/force-healthcheck-fail' "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
}

@test "dpkg recovery skips clean state, repairs pending state, and records failure" {
  local recover="$ROOT/mkosi/runtime/ceralive-dpkg-recover.sh"
  run bash "$recover"
  [ "$status" -eq 0 ]
  assert_no_match -q configure "$TEST_CALLS"
  touch "$CERALIVE_DPKG_UPDATES_DIR/0000"
  run bash "$recover"
  [ "$status" -eq 0 ]
  grep -Fxq configure "$TEST_CALLS"
  grep -Fxq 'result=success' "$CERALIVE_DPKG_RECOVERED"
  export TEST_CONFIGURE_FAIL=1
  touch "$CERALIVE_DPKG_UPDATES_DIR/0000"
  run bash "$recover"
  [ "$status" -ne 0 ]
  grep -Fxq 'result=failure' "$CERALIVE_DPKG_RECOVERED"
}

@test "recovery times out dpkg --configure -a at exactly 600 seconds" {
  grep -Fq 'timeout 600s' "$ROOT/mkosi/runtime/ceralive-dpkg-recover.sh"
  grep -Fxq 'TimeoutStartSec=610s' "$ROOT/mkosi/runtime/ceralive-dpkg-recover.service"
}

@test "dpkg recovery installer installs and enables the committed unit from configure_services" {
  local install_root="$BATS_TEST_TMPDIR/install"
  run bash -c '
    source "$1/mkosi/customize/postinst-lib.sh"
    setup_dpkg_recovery
  ' _ "$ROOT"
  [ "$status" -ne 0 ]
  run env CERALIVE_RUNTIME_SRC="$ROOT/mkosi/runtime" \
    CERALIVE_DPKG_RECOVER_UNIT_DIR="$install_root/units" \
    CERALIVE_DPKG_RECOVER_HELPER_DIR="$install_root/helpers" \
    TEST_ENABLE_LOG="$install_root/enabled" bash -c '
      source "$1/mkosi/customize/postinst-lib.sh"
      enable_service() { printf "%s\n" "$1" >"$TEST_ENABLE_LOG"; }
      setup_dpkg_recovery
    ' _ "$ROOT"
  [ "$status" -eq 0 ]
  cmp "$ROOT/mkosi/runtime/ceralive-dpkg-recover.service" "$install_root/units/ceralive-dpkg-recover.service"
  cmp "$ROOT/mkosi/runtime/ceralive-dpkg-recover.sh" "$install_root/helpers/ceralive-dpkg-recover"
  [ -x "$install_root/helpers/ceralive-dpkg-recover" ]
  grep -Fxq ceralive-dpkg-recover.service "$install_root/enabled"
  grep -Fq '  setup_dpkg_recovery' "$ROOT/mkosi/customize/postinst.d/services.sh"
}

@test "stale Rock marker cannot skip checks or leave current B budget exhausted" {
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  grep -Fxq check-service "$TEST_CALLS"
  grep -Fxq check-encoder "$TEST_CALLS"
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  [ "$(bash "$TEST_STATE_HELPER" get-left B)" = 3 ]
  grep -Fxq "boot-id $(cat "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" "$CERALIVE_HEALTHCHECK_MARKER"
}

@test "stale marker cannot confirm a dead encoder" {
  export TEST_ENCODER_FAIL=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
  [ "$(bash "$TEST_STATE_HELPER" get-left B)" = 0 ]
}

@test "stale marker cannot confirm an inactive control service" {
  export TEST_SERVICE_FAIL=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
}

@test "same boot is idempotent but a later boot of the same slot verifies again" {
  bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  : > "$TEST_CALLS"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  assert_no_match -qE 'check-service|mark-good' "$TEST_CALLS"
  printf '2d7b1750-d034-4d34-91e3-a1d4c7a71257\n' > "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  bash "$TEST_STATE_HELPER" set-state B bad
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  grep -Fxq check-encoder "$TEST_CALLS"
  [ "$(bash "$TEST_STATE_HELPER" get-left B)" = 3 ]
}

@test "a previous B boot cannot confirm a later A boot" {
  bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  export TEST_SLOT=A
  printf '2d7b1750-d034-4d34-91e3-a1d4c7a71257\n' > "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  bash "$TEST_STATE_HELPER" set-state A bad
  : > "$TEST_CALLS"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good A' "$TEST_CALLS"
  [ "$(bash "$TEST_STATE_HELPER" get-left A)" = 3 ]
}

@test "a refused RAUC mark-good never refreshes the old marker" {
  export TEST_RAUC_FAIL=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  [ "$(cat "$CERALIVE_HEALTHCHECK_MARKER")" = 'marked-good 2026-07-19T17:06:10Z' ]
}

@test "unreadable boot identity cannot treat a persistent marker as current" {
  rm "$CERALIVE_HEALTHCHECK_BOOT_ID_FILE"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  run grep -q mark-good "$TEST_CALLS"
  [ "$status" -eq 1 ]
}

@test "systemd must dispatch the boot-aware predicate even with a persistent marker" {
  run grep -Eq '^ConditionPathExists=.*slot-marked-good' "$ROOT/mkosi/runtime/ceralive-healthcheck.service"
  [ "$status" -eq 1 ]
  grep -Fxq Wants=ceralive.service "$ROOT/mkosi/runtime/ceralive-healthcheck.service"
}

@test "dormant hawkBit has no legacy path watcher that loops on an existing bundle" {
  local postinst="$ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  # PathExistsGlob is level-triggered. A retained bundle retriggers its oneshot
  # forever when that oneshot removes only the marker, not the bundle.
  run grep -E '^[[:space:]]*(cat >|enable_service ).*ceralive-hawkbit-marker-clear' "$postinst"
  [ "$status" -eq 1 ]
  run grep -F 'PathExistsGlob=/data/ceralive/rauc-downloads/*.raucb' "$postinst"
  [ "$status" -eq 1 ]
  [ ! -e "$ROOT/mkosi/runtime/ceralive-hawkbit-marker-clear.path" ]
  [ ! -e "$ROOT/mkosi/runtime/ceralive-hawkbit-marker-clear.service" ]
  grep -Fxq '    disable_service rauc-hawkbit-updater.service' "$postinst"
  grep -Fxq '    mask_service rauc-hawkbit-updater.service' "$postinst"
  run grep -F 'enable_service rauc-hawkbit-updater.service' "$postinst"
  [ "$status" -eq 1 ]
}


@test "data growth failure refuses mark-good" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  printf '#!/bin/sh\nexit 1\n' > "$CERALIVE_DATA_READY_BIN"
  chmod +x "$CERALIVE_DATA_READY_BIN"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "data growth pending refuses mark-good even with a current boot marker" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  printf '#!/bin/sh\nexit 75\n' > "$CERALIVE_DATA_READY_BIN"
  chmod +x "$CERALIVE_DATA_READY_BIN"
  printf 'boot-id %s\n' "$(<"$CERALIVE_HEALTHCHECK_BOOT_ID_FILE")" > "$CERALIVE_HEALTHCHECK_MARKER"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "completed data growth allows healthy boot confirmation" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  printf '#!/bin/sh\nexit 0\n' > "$CERALIVE_DATA_READY_BIN"
  chmod +x "$CERALIVE_DATA_READY_BIN"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -eq 0 ]
  grep -q 'mark-good B' "$TEST_CALLS"
  [ -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "a readiness change after startup still prevents mark-good" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  cat >"$CERALIVE_DATA_READY_BIN" <<'SH'
#!/bin/bash
echo readiness >>"$TEST_CALLS"
[[ $(grep -cx readiness "$TEST_CALLS") == 1 ]]
SH
  chmod +x "$CERALIVE_DATA_READY_BIN"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  [ "$(grep -cx readiness "$TEST_CALLS")" = 2 ]
  assert_no_match -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}


@test "terminal capacity refusal cannot confirm health or refresh boot attempts" {
  export CERALIVE_DATA_READY_BIN="$BATS_TEST_TMPDIR/data-ready"
  printf '#!/bin/sh\nexit 78\n' > "$CERALIVE_DATA_READY_BIN"
  chmod +x "$CERALIVE_DATA_READY_BIN"
  source "$ROOT/tests/lib/boot-scr-sim.sh"
  boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$BATS_TEST_TMPDIR/old-boot-state"
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  boot_record_same "$CERALIVE_BOOT_STATE_FILE" "$BATS_TEST_TMPDIR/old-boot-state"
}

replay_hostname_retry() {
  export TEST_HEALTH_SYSTEMCTL="$SYSTEMCTL_BIN" TEST_HEALTH_SCRIPT="$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  local ctl="$BATS_TEST_TMPDIR/hostname-systemctl"
  cat > "$ctl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$TEST_CALLS"
# Run the queued health check inline so the test sees its result.
[[ $1 == --no-block && $2 == restart ]] || exit 90
[[ " $* " == *" ceralive-healthcheck.service "* ]] || exit 91
SYSTEMCTL_BIN="$TEST_HEALTH_SYSTEMCTL" bash "$TEST_HEALTH_SCRIPT"
SH
  chmod +x "$ctl"
  source <(sed -n '/^CONSUMER_UNITS=(/,/^)/p; /^restart_identity_consumers() {/,/^}/p' \
    "$ROOT/mkosi/customize/postinst.d/hostname.sh")
  SYSTEMCTL_BIN="$ctl" restart_identity_consumers
}

@test "hostname retry confirms a slot when the failed first check recovers" {
  TEST_SERVICE_FAIL=1 run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  assert_no_match -q mark-good "$TEST_CALLS"
  run replay_hostname_retry
  [ "$status" -eq 0 ]
  grep -Fxq 'mark-good B' "$TEST_CALLS"
  [ "$(bash "$TEST_STATE_HELPER" get-left B)" = 3 ]
  assert_no_match -E 'ceralive-(slot-sync|boot-script-sync)' "$TEST_CALLS"
}

@test "hostname retry leaves the slot unconfirmed when the check fails again" {
  export TEST_SERVICE_FAIL=1
  run bash "$ROOT/mkosi/runtime/ceralive-healthcheck.sh"
  [ "$status" -ne 0 ]
  run replay_hostname_retry
  [ "$status" -eq 1 ]
  [ "$(grep -cx check-service "$TEST_CALLS")" = 2 ]
  assert_no_match -q mark-good "$TEST_CALLS"
  [ "$(bash "$TEST_STATE_HELPER" get-left B)" = 0 ]
}
