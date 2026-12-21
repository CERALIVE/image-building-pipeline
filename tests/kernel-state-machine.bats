#!/usr/bin/env bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  source "$ROOT/tests/lib/boot-scr-sim.sh"
  export FIXTURE="$BATS_TEST_TMPDIR"
  export CERALIVE_UPDATE_STATE_DIR="$FIXTURE/state"
  export CERALIVE_ACTIVATION_STATE_DIR="$FIXTURE/state"
  export CERALIVE_ACTIVATION_LOCK="$FIXTURE/activation.lock"
  export CERALIVE_STREAMING_MARKER="$FIXTURE/streaming"
  export CERALIVE_KERNEL_STATE_LIB="${KERNEL_STATE_LIB_OVERRIDE:-$ROOT/mkosi/runtime/ceralive-kernel-state-lib.sh}"
  export CERALIVE_BOOT_STATE_FILE="$FIXTURE/boot-state"
  export BOOT_STATE_BIN="$ROOT/mkosi/platform/boot/ceralive-boot-state.sh"
  export CERALIVE_HEALTHCHECK_BOOT_ID_FILE="$FIXTURE/boot-id"
  export CERALIVE_HEALTHCHECK_CMDLINE_FILE="$FIXTURE/cmdline"
  export CERALIVE_HEALTHCHECK_CONF="$FIXTURE/update.conf"
  export CERALIVE_HEALTHCHECK_MARKER="$FIXTURE/marker"
  export CERALIVE_HEALTHY_STATE_FILE="$FIXTURE/state/healthy-state.json"
  export CERALIVE_DPKG_STATUS_FILE="$FIXTURE/status"
  export CERALIVE_DPKG_UPDATES_DIR="$FIXTURE/updates"
  export CERALIVE_OS_RELEASE_FILE="$FIXTURE/os-release"
  export CERALIVE_PARTLABEL_FAILURE="$FIXTURE/partlabel-failed"
  export CERALIVE_DEBUG_MARKER="$FIXTURE/debug"
  export CERALIVE_FORCE_HEALTHCHECK_FAIL="$FIXTURE/force-fail"
  export RAUC_BIN="$FIXTURE/bin/rauc"
  export SYSTEMCTL_BIN=true CERASTREAM_BIN=/usr/bin/true SRTLA_SEND_BIN=/usr/bin/true CURL_BIN=true
  export DPKG_BIN="$FIXTURE/bin/dpkg" DPKG_QUERY_BIN="$FIXTURE/bin/dpkg-query"
  export UNAME_BIN="$FIXTURE/bin/uname"
  export SYNC_BIN="$FIXTURE/bin/sync"
  export REAL_SYNC
  REAL_SYNC="$(command -v sync)"
  mkdir -p "$FIXTURE/bin" "$FIXTURE/state" "$FIXTURE/updates"
  export PATH="$FIXTURE/bin:$PATH"
  export ACTIVATE_SCRIPT="${ACTIVATE_SCRIPT_OVERRIDE:-$ROOT/mkosi/runtime/ceralive-rauc-activate.sh}"
  export HEALTH_SCRIPT="${HEALTH_SCRIPT_OVERRIDE:-$ROOT/mkosi/runtime/ceralive-healthcheck.sh}"
  export EXPECTED_PACKAGE=linux-image-7.2.0-ceralive-rk3588
  export EXPECTED_VERSION=7.2.0-ceralive2
  export EXPECTED_SHA
  EXPECTED_SHA="$(printf 'a%.0s' {1..64})"
  export ATTEMPT=11111111-1111-4111-8111-111111111111
  printf 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa\n' >"$FIXTURE/boot-id"
  printf 'rauc.slot=A\n' >"$FIXTURE/cmdline"
  printf 'BUILD_ID="image-10"\n' >"$FIXTURE/os-release"
  printf 'HEALTHCHECK_TIMEOUT=0\n' >"$FIXTURE/update.conf"
  printf 'fixture package database\n' >"$FIXTURE/status"
  : >"$FIXTURE/calls"
  cat >"$FIXTURE/bin/id" <<'SH'
#!/bin/sh
printf '0\n'
SH
  cat >"$RAUC_BIN" <<'SH'
#!/bin/bash
case "$*" in
  'status --detailed --output-format=shell')
    booted="$(sed -n 's/rauc.slot=//p' "$FIXTURE/cmdline")"
    primary="$("$BOOT_STATE_BIN" get-primary)"
    if [[ "$primary" == A ]]; then index=0; else index=1; fi
    printf "RAUC_SYSTEM_BOOTED_BOOTNAME='%s'\nRAUC_BOOT_PRIMARY='rootfs.%s'\n" "$booted" "$index"
    printf "RAUC_SYSTEM_SLOTS='rootfs.0 rootfs.1'\nRAUC_SLOTS='1 2'\n"
    printf "RAUC_SLOT_BOOTNAME_1='A'\nRAUC_SLOT_BOOTNAME_2='B'\n"
    if [[ "$booted" == A ]]; then a=booted; b=inactive; else a=inactive; b=booted; fi
    printf "RAUC_SLOT_STATE_1='%s'\nRAUC_SLOT_STATE_2='%s'\n" "$a" "$b"
    # Deliberately equal: retained bundle timestamps cannot authorize activation.
    printf "RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_2='2026-10-01T00:00:00Z'\n"
    printf "RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_2='2026-10-01T00:00:00Z'\n"
    ;;
  'status mark-active other')
    [[ "${CRASH_BOUNDARY:-}" != before-mark-active ]] || { kill -KILL "$PPID"; exit 99; }
    if [[ "${CRASH_BOUNDARY:-}" == overlap ]]; then
      SYSTEMCTL_BIN=true bash "$HEALTH_SCRIPT" >"$FIXTURE/inner.log" 2>&1
      echo "inner=$? mid=$(jq -r .state "$FIXTURE/state/kernel-state.json")" >"$FIXTURE/inner"
    fi
    printf 'mark-active B\n' >>"$FIXTURE/calls"
    "$BOOT_STATE_BIN" set-primary B || exit
    [[ "${CRASH_BOUNDARY:-}" != after-selection ]] || { kill -KILL "$PPID"; exit 99; } ;;
  'status mark-good')
    slot="$(sed -n 's/rauc.slot=//p' "$FIXTURE/cmdline")"
    printf 'mark-good %s\n' "$slot" >>"$FIXTURE/calls"
    "$BOOT_STATE_BIN" set-state "$slot" good || exit
    if [[ "${CRASH_BOUNDARY:-}" == damage-before-confirmation ]]; then
      printf '\0' >>"$FIXTURE/state/kernel-state.json"
      cp "$FIXTURE/state/kernel-state.json" "$FIXTURE/damaged"
    fi
    [[ "${CRASH_BOUNDARY:-}" != after-mark-good-before-marker ]] || { kill -KILL "$PPID"; exit 99; } ;;
  *) exit 90 ;;
esac
SH
  cat >"$DPKG_BIN" <<'SH'
#!/bin/sh
[ "$*" = --audit ]
SH
  cat >"$DPKG_QUERY_BIN" <<'SH'
#!/bin/bash
[[ "${@: -1}" == "$EXPECTED_PACKAGE" ]] || exit 90
printf '%s\t%s\n' "${INSTALLED_STATUS:-install ok installed}" "${INSTALLED_VERSION:-$EXPECTED_VERSION}"
SH
  cat >"$UNAME_BIN" <<'SH'
#!/bin/sh
printf '%s\n' "${RUNNING_RELEASE:-7.2.0-ceralive-rk3588}"
SH
  cat >"$SYNC_BIN" <<'SH'
#!/bin/bash
case "${CRASH_BOUNDARY:-}:$1" in
  armed-cut:*/state)
    if grep -q '"state":"armed"' "$FIXTURE/state/kernel-state.json"; then kill -KILL "$PPID"; exit 99; fi ;;
  confirmed-cut:*/state)
    if jq -e '.status=="confirmed"' "$FIXTURE/state/slot-overlay-B.json" >/dev/null; then
      kill -KILL "$PPID"; exit 99
    fi ;;
  late-activation:*kernel-state.json.tmp.*)
    if grep -q '"state":"activating"' "$1"; then
      sed -i 's/7\.2\.0-ceralive2/7.3.0-ceralive2/' "$FIXTURE/state/slot-overlay-B.json"
    fi ;;
  before-activated-write:*kernel-state.json.tmp.*)
    grep -q '"state":"activated"' "$1" && { kill -KILL "$PPID"; exit 99; } ;;
  after-mark-good:*kernel-state.json.tmp.*)
    grep -q '"state":"succeeded"' "$1" && { kill -KILL "$PPID"; exit 99; } ;;
  after-terminal-succeeded:*/state)
    grep -q '"state":"succeeded"' "$FIXTURE/state/kernel-state.json" && { kill -KILL "$PPID"; exit 99; } ;;
  after-terminal-rolled-back:*/state)
    grep -q '"state":"rolled_back"' "$FIXTURE/state/kernel-state.json" && { kill -KILL "$PPID"; exit 99; } ;;
  stale-confirmation:*/state)
    if jq -e '.status=="confirmed"' "$FIXTURE/state/slot-overlay-B.json" >/dev/null; then
      cp "$FIXTURE/pending" "$FIXTURE/state/slot-overlay-B.json"
    fi ;;
esac
exec "$REAL_SYNC" "$@"
SH
  chmod +x "$FIXTURE/bin/"*
  "$BOOT_STATE_BIN" init
  write_state staged
}

write_state() {
  printf '{"schema":1,"attempt":"%s","package":"%s","version":"%s","deb_sha256":"%s","target_slot":"B","booted_slot_at_stage":"A","boot_id_at_activation":%s,"state":"%s","reason":null,"timestamps":{"staging":"2026-10-01T00:00:00Z","staged":"2026-10-01T00:00:01Z"}}\n' \
    "$ATTEMPT" "$EXPECTED_PACKAGE" "$EXPECTED_VERSION" "$EXPECTED_SHA" \
    "${2:-null}" "$1" >"$FIXTURE/state/kernel-state.json"
  printf '{"base_bundle_identity":{"slot":"rootfs.0","bundleHash":"%s","checksum":"%s","installedAt":"2026-10-01T00:00:00Z","installedCount":1},"kernel":{"package":"%s","version":"%s","deb_sha256":"%s"},"attempt":"%s","status":"pending","reason":null}\n' \
    "$EXPECTED_SHA" "$EXPECTED_SHA" "$EXPECTED_PACKAGE" "$EXPECTED_VERSION" "$EXPECTED_SHA" "$ATTEMPT" \
    >"$FIXTURE/state/slot-overlay-B.json"
}

boot_target() {
  printf 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb\n' >"$FIXTURE/boot-id"
  printf 'rauc.slot=B\n' >"$FIXTURE/cmdline"
  "$BOOT_STATE_BIN" boot-select
}

snapshot() {
  [[ -n "${T10_QA_DIR:-}" ]] || return 0
  local directory="$T10_QA_DIR/$BATS_TEST_NUMBER-$1"
  mkdir -p "$directory"
  cp "$FIXTURE/state/"* "$FIXTURE/calls" "$FIXTURE/"boot-state.[12] "$directory/"
  cp "$FIXTURE"/{boot-id,status,os-release} "$directory/"
}

assert_state() {
  jq -e --arg state "$1" '.state == $state' "$FIXTURE/state/kernel-state.json"
}

@test "kernel staged arm activation reboot and health confirmation use real CLIs" {
  snapshot staged
  run bash "$ACTIVATE_SCRIPT" --arm
  [ "$status" -eq 0 ]
  assert_state armed
  [ -f "$FIXTURE/state/activation-armed" ]
  snapshot armed
  run bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -eq 0 ]
  assert_state activated
  jq -e '.boot_id_at_activation == "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" and .timestamps.staged == "2026-10-01T00:00:01Z"' "$FIXTURE/state/kernel-state.json"
  snapshot activated
  boot_target
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state succeeded
  jq -e '.status == "confirmed"' "$FIXTURE/state/slot-overlay-B.json"
  grep -Fxq 'mark-good B' "$FIXTURE/calls"
  [ -s "$CERALIVE_HEALTHY_STATE_FILE" ]
  snapshot succeeded
}

damaged_record() {
  local file="$FIXTURE/state/$1.json"
  jq '[.kernel]' "$FIXTURE/state/slot-overlay-B.json" >"$FIXTURE/state/kernel-quarantine.json"
  truncate -s -1 "$file"
  printf '\0' >>"$file"
  cp -r "$FIXTURE/state" "$FIXTURE/before"
  run bash "$HEALTH_SCRIPT"
  echo "$1: healthcheck=$status"
  [ "$status" -eq 1 ]
  [[ "$output" == *"invalid kernel state"* || "$output" == *"kernel identity or reconciliation failed"* ]]
  [ ! -s "$FIXTURE/calls" ]
  diff -qr "$FIXTURE/before" "$FIXTURE/state"
}

@test "NUL in staged journal prevents mark-good" { damaged_record kernel-state; }
@test "NUL in pending overlay prevents mark-good" { damaged_record slot-overlay-B; }
@test "NUL in quarantine prevents mark-good" { damaged_record kernel-quarantine; }

@test "damage between health admission and journal edit is not overwritten" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  run env CRASH_BOUNDARY=damage-before-confirmation bash "$HEALTH_SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"kernel confirmation persistence failed"* ]]
  cmp "$FIXTURE/damaged" "$FIXTURE/state/kernel-state.json"
  jq -e '.status=="pending"' "$FIXTURE/state/slot-overlay-B.json"
}

@test "quarantine validates every identity and keeps whitespace inside values significant" {
  local file="$FIXTURE/state/kernel-quarantine.json"
  for mutation in 'del(.version)' '.extra=1' '.package |= .+" "' '.deb_sha256="short"'; do
    jq -S "[.kernel, (.kernel | $mutation)]" "$FIXTURE/state/slot-overlay-B.json" >"$file"
    run bash "$ACTIVATE_SCRIPT" --arm
    [ "$status" -eq 1 ]
    [ ! -e "$FIXTURE/state/activation-armed" ]
  done
  jq -S '[.kernel, (.kernel | .version="7.2.0-ceralive1")]' "$FIXTURE/state/slot-overlay-B.json" >"$file"
  bash "$ACTIVATE_SCRIPT" --arm
  assert_state armed
}

@test "non-JSON control bytes cannot act as journal whitespace" {
  local file="$FIXTURE/state/kernel-state.json"
  for byte in 001 013 014 036 177; do
    write_state staged
    printf '%b' "\\0$byte" >>"$file"
    run bash "$ACTIVATE_SCRIPT" --arm
    [ "$status" -eq 1 ]
    [ ! -e "$FIXTURE/state/activation-armed" ]
  done
}

@test "stale overlay read-back fails confirmation and a healthy retry finishes it" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  cp "$FIXTURE/state/slot-overlay-B.json" "$FIXTURE/pending"
  CRASH_BOUNDARY=stale-confirmation run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"kernel confirmation persistence failed"* ]]
  cmp "$FIXTURE/pending" "$FIXTURE/state/slot-overlay-B.json"
  bash "$HEALTH_SCRIPT"
  jq -e '.status=="confirmed"' "$FIXTURE/state/slot-overlay-B.json"
  [ "$(grep -c 'mark-good B' "$FIXTURE/calls")" -eq 1 ]
}

next_stage() (
  umask 022
  local previous="$FIXTURE/state" WORK="$FIXTURE/next" REPO="$ROOT"
  PATH="${PATH#"$FIXTURE/bin:"}"
  source "$ROOT/tests/lib/kernel-stage-fixture.sh"
  stage_fixture_init || exit 1
  stage_fixture_reset
  stage_fixture_boot_b
  cp "$previous"/{kernel-state,slot-overlay-B}.json "$FIXTURE/state/"
  if [[ "${1:-}" == mirror ]]; then
    RSYNC_BIN=/usr/bin/rsync bash "$CERALIVE_SLOT_SYNC_LIB" run
    exit $?
  fi
  stage_run || exit $?
  jq -e '.state=="staged" and .target_slot=="A"' "$FIXTURE/state/kernel-state.json"
)

confirm_layout() {
  local overlay="$FIXTURE/state/slot-overlay-B.json"
  cp "$overlay" "$FIXTURE/input"
  case "$1" in
    compact) jq -c . "$FIXTURE/input" >"$overlay" ;;
    multiline) sed 's/"status":/"status":\n/' "$FIXTURE/input" >"$overlay" ;;
    indented) jq --indent 4 . "$FIXTURE/input" >"$overlay" ;;
    reordered) jq -S . "$FIXTURE/input" >"$overlay" ;;
  esac
  jq -es '.[0]==.[1] and .[1].status=="pending"' "$FIXTURE/input" "$overlay"
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  bash "$HEALTH_SCRIPT"
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
  run next_stage
  echo "$1: overlay=$(jq -r .status "$overlay") next=$status $output"
  [ "$status" -eq 0 ]
  jq -es '(.[0] | .status="confirmed")==.[1]' "$FIXTURE/input" "$overlay"
}

@test "compact overlay confirms and permits the next update" { confirm_layout compact; }
@test "multiline overlay confirms and permits the next update" { confirm_layout multiline; }
@test "indented overlay confirms and permits the next update" { confirm_layout indented; }
@test "reordered overlay confirms and permits the next update" { confirm_layout reordered; }

@test "activation and the next update agree on the installedCount limit" {
  local file="$FIXTURE/state/slot-overlay-B.json"
  cp "$file" "$FIXTURE/original"
  jq '.base_bundle_identity.installedCount=1000000000000000' "$FIXTURE/original" >"$file"
  run bash "$ACTIVATE_SCRIPT" --arm
  echo "16-digit count: arm=$status"
  [ "$status" -eq 1 ]
  assert_state staged
  [ ! -e "$FIXTURE/state/activation-armed" ]
  jq '.base_bundle_identity.installedCount=999999999999999' "$FIXTURE/original" >"$file"
  confirm_layout compact
}

@test "disarm preserves staged overlay and allows a later rearm" {
  bash "$ACTIVATE_SCRIPT" --arm
  run bash "$ACTIVATE_SCRIPT" --disarm
  [ "$status" -eq 0 ]
  assert_state staged
  jq -e '.timestamps.staged == "2026-10-01T00:00:01Z"' "$FIXTURE/state/kernel-state.json"
  jq -e '.status == "pending"' "$FIXTURE/state/slot-overlay-B.json"
  [ ! -e "$FIXTURE/state/activation-armed" ]
  bash "$ACTIVATE_SCRIPT" --arm
  assert_state armed
}

@test "idle shutdown selects an armed kernel without requesting a reboot" {
  bash "$ACTIVATE_SCRIPT" --arm
  run bash "$ACTIVATE_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state activated
  [ "$("$BOOT_STATE_BIN" get-primary)" = B ]
  [ "$(<"$FIXTURE/calls")" = 'mark-active B' ]
}

@test "late activation overlay damage cannot select an excluded slot" {
  "$BOOT_STATE_BIN" set-state B bad
  bash "$ACTIVATE_SCRIPT" --arm
  # Activation proves the exclusion by repeating it, which raises the generation once.
  boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$FIXTURE/excluded"
  CERALIVE_BOOT_STATE_FILE="$FIXTURE/excluded" "$BOOT_STATE_BIN" set-state B bad
  run env CRASH_BOUNDARY=late-activation bash "$ACTIVATE_SCRIPT" --now
  echo "activation=$status order=$("$BOOT_STATE_BIN" get-order) calls=$(<"$FIXTURE/calls")"
  jq -e '.kernel.version=="7.3.0-ceralive2"' "$FIXTURE/state/slot-overlay-B.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"kernel overlay"* ]]
  boot_record_same "$FIXTURE/excluded" "$CERALIVE_BOOT_STATE_FILE"
  [ ! -s "$FIXTURE/calls" ]
  [ -f "$FIXTURE/state/activation-armed" ]
  assert_state activating
}

refused_switch_boots() {
  local original="$FIXTURE" i selected history="" left
  (
    local WORK="$original/staging" REPO="$ROOT"
    PATH="${PATH#"$original/bin:"}"
    source "$ROOT/tests/lib/kernel-stage-fixture.sh"
    # A private parent may already have created this directory as 0700.
    install -d -m 0700 "$WORK/fixture/package/DEBIAN"
    stage_fixture_init
    stage_fixture_reset
    stage_run
    cp -a "$FIXTURE/state/." "$original/state/"
    boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$original/boot-state"
  )
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  [ "$("$BOOT_STATE_BIN" boot-select)" = "A rootfs_a" ]
  bash "$ACTIVATE_SCRIPT" --arm
  left="$("$BOOT_STATE_BIN" get-left A)"
  [ "$left" = 2 ]
  if [[ "$1" == before-switch ]]; then
    sed -i 's/7\.2\.0-ceralive2/7.3.0-ceralive2/' "$FIXTURE/state/slot-overlay-B.json"
  fi
  run env CRASH_BOUNDARY="$1" bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -eq 1 ]
  [[ "$output" == *"kernel overlay"* ]]
  echo "source budget before=$left after=$("$BOOT_STATE_BIN" get-left A)"
  [ "$("$BOOT_STATE_BIN" get-left A)" = "$left" ]
  [ ! -s "$FIXTURE/calls" ]
  local initial
  initial="$("$BOOT_STATE_BIN" get-order)"
  for i in 1 2 3 4; do
    selected="$("$BOOT_STATE_BIN" boot-select)"
    printf 'rauc.slot=%s\n' "${selected%% *}" >"$FIXTURE/cmdline"
    printf 'cccccccc-cccc-4ccc-8ccc-ccccccccccc%d\n' "$i" >"$FIXTURE/boot-id"
    run bash "$HEALTH_SCRIPT"
    history+="${selected%% *}:$status:$("$BOOT_STATE_BIN" get-left A) "
  done
  echo "$1: after refusal=$initial boots=$history"
  [ "$initial" = A ]
  [ "$history" = 'A:0:3 A:0:3 A:0:3 A:0:3 ' ]
  [ "$(grep -cx 'mark-good A' "$FIXTURE/calls")" = 4 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
  assert_state failed
  [ ! -e "$FIXTURE/state/activation-armed" ]
  run bash "$ACTIVATE_SCRIPT" --arm
  [ "$status" -eq 1 ]
}

@test "refused switch protects four healthy source boots" { refused_switch_boots late-activation; }
@test "refused switch protects the source when damage predates activation" { refused_switch_boots before-switch; }

@test "healthy rollback accepts the older confirmed source on same-boot retry" {
  jq '.status="confirmed" | .attempt="22222222-2222-4222-8222-222222222222" | .kernel.version="7.2.0-ceralive1"' \
    "$FIXTURE/state/slot-overlay-B.json" >"$FIXTURE/state/slot-overlay-A.json"
  bash "$ACTIVATE_SCRIPT" --arm
  INSTALLED_VERSION=7.2.0-ceralive1 bash "$ACTIVATE_SCRIPT" --now
  for _ in 1 2 3; do
    boot_target
    run env INSTALLED_VERSION=7.2.0-ceralive9 bash "$HEALTH_SCRIPT"
    [ "$status" -eq 1 ]
  done
  [ "$("$BOOT_STATE_BIN" boot-select)" = 'A rootfs_a' ]
  printf 'rauc.slot=A\n' >"$FIXTURE/cmdline"
  printf 'cccccccc-cccc-4ccc-8ccc-cccccccccccc\n' >"$FIXTURE/boot-id"
  INSTALLED_VERSION=7.2.0-ceralive1 bash "$HEALTH_SCRIPT"
  INSTALLED_VERSION=7.2.0-ceralive1 bash "$HEALTH_SCRIPT"
  assert_state rolled_back
  [ "$(grep -cx 'mark-good A' "$FIXTURE/calls")" = 1 ]
  [ "$("$BOOT_STATE_BIN" get-left A)" = 3 ]
}

@test "immediate kernel activation refuses an unarmed staged attempt" {
  run bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -ne 0 ]
  assert_state staged
  [ ! -s "$FIXTURE/calls" ]
  [ "$("$BOOT_STATE_BIN" get-primary)" = A ]
}

@test "a stale arm marker cannot move a staged journal directly to activating" {
  touch "$FIXTURE/state/activation-armed"
  cp "$FIXTURE/state/kernel-state.json" "$FIXTURE/before"
  run bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected armed kernel state"* ]]
  cmp "$FIXTURE/before" "$FIXTURE/state/kernel-state.json"
  [ ! -s "$FIXTURE/calls" ]
  [ -f "$FIXTURE/state/activation-armed" ]
}

@test "streaming prevents both immediate and shutdown activation" {
  bash "$ACTIVATE_SCRIPT" --arm
  touch "$CERALIVE_STREAMING_MARKER"
  run bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -ne 0 ]
  run bash "$ACTIVATE_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state armed
  [ ! -s "$FIXTURE/calls" ]
  [ "$("$BOOT_STATE_BIN" get-primary)" = A ]
}

@test "activation refuses each inconsistent or absent pending overlay" {
  cp "$FIXTURE/state/slot-overlay-B.json" "$FIXTURE/valid-overlay"
  for mutation in \
    '.attempt = "22222222-2222-4222-8222-222222222222"' \
    '.kernel.package = "linux-image-7.3.0-ceralive-rk3588"' \
    '.kernel.version = "7.2.0-ceralive3"' \
    '.kernel.deb_sha256 = ("b" * 64)' \
    'del(.reason)' \
    '.status = "invalid"'; do
    jq "$mutation" "$FIXTURE/valid-overlay" >"$FIXTURE/state/slot-overlay-B.json"
    run bash "$ACTIVATE_SCRIPT" --arm
    [ "$status" -ne 0 ]
    [ ! -s "$FIXTURE/calls" ]
  done
  rm "$FIXTURE/state/slot-overlay-B.json"
  run bash "$ACTIVATE_SCRIPT" --arm
  [ "$status" -ne 0 ]
}

@test "partial corrupt and duplicate kernel state cannot activate or confirm" {
  cp "$FIXTURE/state/kernel-state.json" "$FIXTURE/valid-state"
  for document in '{"state":"staged"' '{}' '[]'; do
    printf '%s\n' "$document" >"$FIXTURE/state/kernel-state.json"
    run bash "$ACTIVATE_SCRIPT" --arm
    [ "$status" -ne 0 ]
    run bash "$HEALTH_SCRIPT"
    [ "$status" -ne 0 ]
    [ ! -s "$FIXTURE/calls" ]
  done
  sed 's/"schema":1/"schema":1,"schema":1/' "$FIXTURE/valid-state" >"$FIXTURE/state/kernel-state.json"
  run bash "$ACTIVATE_SCRIPT" --arm
  [ "$status" -ne 0 ]
}

@test "overlapping health and activation cannot rearm or confirm a mismatched target" {
  bash "$ACTIVATE_SCRIPT" --arm
  # The first healthcheck is paused in its service probe after reading armed.
  # Activation pauses in RAUC before switching primary for a second healthcheck.
  cat >"$FIXTURE/bin/probe" <<'SH'
#!/bin/bash
CRASH_BOUNDARY=overlap bash "$ACTIVATE_SCRIPT" --now >"$FIXTURE/activate.log" 2>&1
echo "$?" >"$FIXTURE/activate.rc"
SH
  chmod +x "$FIXTURE/bin/probe"
  run env SYSTEMCTL_BIN="$FIXTURE/bin/probe" bash "$HEALTH_SCRIPT"
  local outer="$status" diagnostic="$output"
  boot_target
  run env INSTALLED_VERSION=7.2.0-ceralive9 bash "$HEALTH_SCRIPT"
  echo "outer=$outer $(<"$FIXTURE/inner") activation=$(<"$FIXTURE/activate.rc") target=$status"
  echo "state=$(jq -r .state "$FIXTURE/state/kernel-state.json") calls=$(<"$FIXTURE/calls")"
  [ "$status" -eq 1 ]
  [[ "$output" == *'kernel identity or reconciliation failed'* ]]
  [ "$outer" -eq 1 ]
  [[ "$diagnostic" == *'kernel state changed during health checks'* ]]
  [ "$(<"$FIXTURE/inner")" = 'inner=1 mid=activating' ]
  grep -Fq 'activation lock unavailable' "$FIXTURE/inner.log"
  [ "$(<"$FIXTURE/activate.rc")" = 0 ]
  [ "$(<"$FIXTURE/calls")" = 'mark-active B' ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  assert_state activated
  jq -e '.status=="pending"' "$FIXTURE/state/slot-overlay-B.json"
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  # A corrected target must be explicitly admitted again, never silently renewed.
  "$BOOT_STATE_BIN" set-primary B
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
  next_stage stage
}

@test "unexpected armed target cannot bypass kernel verification" {
  bash "$ACTIVATE_SCRIPT" --arm
  "$BOOT_STATE_BIN" set-primary B
  boot_target
  run env INSTALLED_VERSION=7.2.0-ceralive9 bash "$HEALTH_SCRIPT"
  echo "armed target: health=$status calls=$(<"$FIXTURE/calls")"
  [ "$status" -eq 1 ]
  [ ! -s "$FIXTURE/calls" ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  assert_state armed
}

@test "crash before mark active returns activating to armed on the same boot" {
  bash "$ACTIVATE_SCRIPT" --arm
  run env CRASH_BOUNDARY=before-mark-active bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -eq 137 ]
  assert_state activating
  [ "$("$BOOT_STATE_BIN" get-primary)" = A ]
  snapshot activating-before-selector
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state armed
  snapshot armed-after-recovery
  bash "$ACTIVATE_SCRIPT" --now
  assert_state activated
}

@test "crash after mark active before activated settles succeeded on target boot" {
  bash "$ACTIVATE_SCRIPT" --arm
  run env CRASH_BOUNDARY=before-activated-write bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -eq 137 ]
  assert_state activating
  [ "$("$BOOT_STATE_BIN" get-primary)" = B ]
  snapshot activating-after-selector
  boot_target
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state succeeded
  [ ! -e "$FIXTURE/state/activation-armed" ]
  jq -e '.status == "confirmed"' "$FIXTURE/state/slot-overlay-B.json"
}

@test "after mark active elsewhere waits while selector still has target attempts" {
  bash "$ACTIVATE_SCRIPT" --arm
  run env CRASH_BOUNDARY=before-activated-write bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -eq 137 ]
  printf 'cccccccc-cccc-4ccc-8ccc-cccccccccccc\n' >"$FIXTURE/boot-id"
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state activating
  [ ! -e "$FIXTURE/state/kernel-quarantine.json" ]
}

@test "after mark active elsewhere with target bad rolls back without rearming" {
  bash "$ACTIVATE_SCRIPT" --arm
  run env CRASH_BOUNDARY=before-activated-write bash "$ACTIVATE_SCRIPT" --now
  [ "$status" -eq 137 ]
  "$BOOT_STATE_BIN" set-state B bad
  printf 'cccccccc-cccc-4ccc-8ccc-cccccccccccc\n' >"$FIXTURE/boot-id"
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state rolled_back
  [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
  jq -e --arg sha "$EXPECTED_SHA" 'length == 1 and .[0].deb_sha256 == $sha' "$FIXTURE/state/kernel-quarantine.json"
}

@test "crash after health mark good settles through the already confirmed fast path" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  run env CRASH_BOUNDARY=after-mark-good bash "$HEALTH_SCRIPT"
  [ "$status" -eq 137 ]
  assert_state activated
  [ -s "$CERALIVE_HEALTHY_STATE_FILE" ]
  snapshot after-mark-good
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state succeeded
  [ "$(grep -c 'mark-good B' "$FIXTURE/calls")" = 1 ]
  jq -e '.status == "confirmed"' "$FIXTURE/state/slot-overlay-B.json"
}

@test "crash immediately after mark good retries normal checks before confirming" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  run env CRASH_BOUNDARY=after-mark-good-before-marker bash "$HEALTH_SCRIPT"
  [ "$status" -eq 137 ]
  assert_state activated
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  [ ! -e "$CERALIVE_HEALTHCHECK_MARKER" ]
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state succeeded
  [ "$(grep -c 'mark-good B' "$FIXTURE/calls")" = 2 ]
  jq -e '.status == "confirmed"' "$FIXTURE/state/slot-overlay-B.json"
}

@test "wrong running release cannot mark good or publish healthy state" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  : >"$FIXTURE/calls"
  run env RUNNING_RELEASE=7.3.0-ceralive-rk3588 bash "$HEALTH_SCRIPT"
  [ "$status" -ne 0 ]
  [ ! -s "$FIXTURE/calls" ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  assert_state activated
  snapshot wrong-release
}

@test "wrong installed package version cannot mark good or publish healthy state" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  : >"$FIXTURE/calls"
  run env INSTALLED_VERSION=7.2.0-ceralive1 bash "$HEALTH_SCRIPT"
  [ "$status" -ne 0 ]
  [ ! -s "$FIXTURE/calls" ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "held kernel package, as the stager leaves it, still confirms the boot" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  run env INSTALLED_STATUS='hold ok installed' bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state succeeded
  jq -e '.status == "confirmed"' "$FIXTURE/state/slot-overlay-B.json"
}

@test "kernel package in any other dpkg state cannot mark good or publish healthy state" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  : >"$FIXTURE/calls"
  run env INSTALLED_STATUS='deinstall ok config-files' bash "$HEALTH_SCRIPT"
  [ "$status" -ne 0 ]
  [ ! -s "$FIXTURE/calls" ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
  assert_state activated
}

@test "identity prerequisite also runs before an already confirmed marker exit" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  run env CRASH_BOUNDARY=after-mark-good bash "$HEALTH_SCRIPT"
  [ "$status" -eq 137 ]
  cp "$CERALIVE_HEALTHY_STATE_FILE" "$FIXTURE/healthy-before"
  : >"$FIXTURE/calls"
  run env RUNNING_RELEASE=wrong bash "$HEALTH_SCRIPT"
  [ "$status" -ne 0 ]
  assert_state activated
  [ ! -s "$FIXTURE/calls" ]
  cmp "$FIXTURE/healthy-before" "$CERALIVE_HEALTHY_STATE_FILE"
}

refuse_booted_target() {
  boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$FIXTURE/order-before"
  if [[ "${2:-}" == exclude ]]; then
    # Require exactly the selector change that removes B, not a refreshed A. When B is
    # already out, the health check still proves it by writing the record once more.
    CERALIVE_BOOT_STATE_FILE="$FIXTURE/order-before" "$BOOT_STATE_BIN" set-state B bad
  fi
  cp -r "$FIXTURE/state" "$FIXTURE/before-health"
  cp "$FIXTURE/calls" "$FIXTURE/calls-before"
  run env INSTALLED_VERSION="${1:-7.2.0-ceralive9}" bash "$HEALTH_SCRIPT"
  echo "health=$status order=$("$BOOT_STATE_BIN" get-order) left=$("$BOOT_STATE_BIN" get-left B) calls=$(<"$FIXTURE/calls")"
  [ "$status" -eq 1 ]
  [[ "$output" == *"kernel identity"* ]]
  cmp "$FIXTURE/calls-before" "$FIXTURE/calls"
  boot_record_same "$FIXTURE/order-before" "$CERALIVE_BOOT_STATE_FILE"
  diff -qr "$FIXTURE/before-health" "$FIXTURE/state"
}

@test "last resort after rollback cannot refresh a quarantined target" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  local i slot
  for i in 1 2 3 4 5 6 7; do
    slot="$("$BOOT_STATE_BIN" boot-select)"
    printf 'rauc.slot=%s\n' "${slot%% *}" >"$FIXTURE/cmdline"
    printf 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb%d\n' "$i" >"$FIXTURE/boot-id"
    if [[ "$i" == 7 ]]; then break; fi
    if (( i == 1 )); then
      [ "$slot" = "B rootfs_b" ]
      run env INSTALLED_VERSION=7.2.0-ceralive9 bash "$HEALTH_SCRIPT"
    else
      [ "$slot" = "A rootfs_a" ]
      run env SYSTEMCTL_BIN=false bash "$HEALTH_SCRIPT"
    fi
    [ "$status" -eq 1 ]
  done
  [ "$slot" = "A rootfs_a" ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  # Even a manual B boot must not renew the failed target.
  echo rauc.slot=B >"$FIXTURE/cmdline"
  assert_state rolled_back
  jq -e 'length==1' "$FIXTURE/state/kernel-quarantine.json"
  [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
  refuse_booted_target 7.2.0-ceralive9 exclude
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "lost journal cannot authorize the final pending boot" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  boot_target
  boot_target
  [ "$("$BOOT_STATE_BIN" get-primary)" = A ]
  rm "$FIXTURE/state/kernel-state.json"
  refuse_booted_target 7.2.0-ceralive9 exclude
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "manual recovery boot cannot certify an interrupted mirror" {
  local original="$FIXTURE"
  (
    umask 022
    local WORK="$original/staging" REPO="$ROOT" rc=0
    PATH="${PATH#"$original/bin:"}"
    source "$ROOT/tests/lib/kernel-stage-fixture.sh"
    stage_fixture_init
    stage_fixture_reset
    KILL_AT=during_mirror stage_run || rc=$?
    [ "$rc" -eq 137 ]
    cp "$FIXTURE/state/"{kernel-state,kernel-stage-intent,slot-overlay-B}.json "$original/state/"
    boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$original/boot-state"
  )
  printf 'rauc.slot=B\n' >"$FIXTURE/cmdline"
  assert_state staging
  jq -e '.status=="invalid"' "$FIXTURE/state/slot-overlay-B.json"
  jq -e '.target_write=="possible"' "$FIXTURE/state/kernel-stage-intent.json"
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  refuse_booted_target "$EXPECTED_VERSION" exclude
  [ ! -e "$CERALIVE_HEALTHY_STATE_FILE" ]
}

@test "confirmed boot checks the installed version even on a same-boot retry" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
  refuse_booted_target
}

@test "confirmed overlay lost during service checks cannot become a no-overlay grant" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  bash "$HEALTH_SCRIPT"
  printf 'cccccccc-cccc-4ccc-8ccc-cccccccccccc\n' >"$FIXTURE/boot-id"
  "$BOOT_STATE_BIN" boot-select
  boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$FIXTURE/order-before"
  cp "$CERALIVE_HEALTHY_STATE_FILE" "$FIXTURE/receipt-before"
  cat >"$FIXTURE/bin/probe" <<'SH'
#!/bin/bash
mv "$FIXTURE/state/slot-overlay-B.json" "$FIXTURE/removed"
SH
  chmod +x "$FIXTURE/bin/probe"
  run env SYSTEMCTL_BIN="$FIXTURE/bin/probe" bash "$HEALTH_SCRIPT"
  echo "overlay disappeared: health=$status left=$("$BOOT_STATE_BIN" get-left B)"
  [ -f "$FIXTURE/removed" ]
  [ "$status" -eq 1 ]
  [[ "$output" == *"kernel identity mismatch"* ]]
  [ "$(grep -cx 'mark-good B' "$FIXTURE/calls")" = 1 ]
  boot_record_same "$FIXTURE/order-before" "$CERALIVE_BOOT_STATE_FILE"
  cmp "$FIXTURE/receipt-before" "$CERALIVE_HEALTHY_STATE_FILE"
}

@test "verified repair may replace a rolled-back overlay or retire it" {
  write_state rolled_back '"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"'
  boot_target
  jq '.status="confirmed" | .attempt="22222222-2222-4222-8222-222222222222" | .kernel.version="7.2.0-ceralive1"' \
    "$FIXTURE/state/slot-overlay-B.json" >"$FIXTURE/repaired"
  mv "$FIXTURE/repaired" "$FIXTURE/state/slot-overlay-B.json"
  INSTALLED_VERSION=7.2.0-ceralive1 bash "$HEALTH_SCRIPT"
  cat >"$FIXTURE/bin/lsblk" <<'SH'
#!/bin/sh
echo rootfs_b
SH
  chmod +x "$FIXTURE/bin/lsblk"
  cat >"$FIXTURE/bin/e2label" <<'SH'
#!/bin/bash
[[ "$1" == "$FIXTURE/device" && "$2" == rootfs_b ]]
SH
  chmod +x "$FIXTURE/bin/e2label"
  touch "$FIXTURE/device"
  RAUC_TARGET_SLOTS=1 RAUC_SLOT_CLASS_1=rootfs RAUC_IMAGE_CLASS_1=rootfs RAUC_SLOT_DEVICE_1="$FIXTURE/device" \
    PATH="$FIXTURE/bin:$PATH" bash "$ROOT/mkosi/runtime/rauc/ceralive-post-install"
  [ ! -e "$FIXTURE/state/slot-overlay-B.json" ]
  printf 'cccccccc-cccc-4ccc-8ccc-cccccccccccc\n' >"$FIXTURE/boot-id"
  bash "$HEALTH_SCRIPT"
  [ "$(grep -cx 'mark-good B' "$FIXTURE/calls")" = 2 ]
}

@test "three failed selector boots quarantine without resetting the target budget" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  for left in 2 1 0; do
    run "$BOOT_STATE_BIN" boot-select
    [ "$status" -eq 0 ]
    [[ "$output" == B* ]]
    [ "$("$BOOT_STATE_BIN" get-left B)" = "$left" ]
  done
  run "$BOOT_STATE_BIN" boot-select
  [[ "$output" == A* ]]
  printf 'dddddddd-dddd-4ddd-8ddd-dddddddddddd\n' >"$FIXTURE/boot-id"
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  assert_state rolled_back
  [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
  [ "$("$BOOT_STATE_BIN" get-primary)" = A ]
  jq -e 'length == 1' "$FIXTURE/state/kernel-quarantine.json"
  run bash -c 'source "$1"; gate_kernel_pending' _ "$ROOT/mkosi/runtime/ceralive-slot-sync.sh"
  [ "$status" -eq 0 ]
  snapshot rolled-back
}

@test "terminal succeeded crash repairs pending overlay after acknowledgement and restart" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  run env CRASH_BOUNDARY=after-terminal-succeeded bash "$HEALTH_SCRIPT"
  [ "$status" -eq 137 ]
  assert_state succeeded
  jq -e '.status == "pending"' "$FIXTURE/state/slot-overlay-B.json"
  jq '.acknowledged = true' "$FIXTURE/state/kernel-state.json" >"$FIXTURE/ack"
  mv "$FIXTURE/ack" "$FIXTURE/state/kernel-state.json"
  run bash "$HEALTH_SCRIPT"
  [ "$status" -eq 0 ]
  jq -e '.status == "confirmed"' "$FIXTURE/state/slot-overlay-B.json"
  jq -e '.acknowledged and .package and .timestamps.staged' "$FIXTURE/state/kernel-state.json"
  [ "$(grep -c 'mark-good B' "$FIXTURE/calls")" = 1 ]
}

@test "terminal retry never confirms a changed version after mark-good" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  run env CRASH_BOUNDARY=after-terminal-succeeded bash "$HEALTH_SCRIPT"
  [ "$status" -eq 137 ]
  assert_state succeeded
  HANDOFF_FAULT=version handoff_fault
  run bash "$HEALTH_SCRIPT"
  echo "retry=$status order=$("$BOOT_STATE_BIN" get-order)"
  [ "$status" = 1 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  jq -e '.status=="pending"' "$FIXTURE/state/slot-overlay-B.json"
  [ "$(grep -cx 'mark-good B' "$FIXTURE/calls")" = 1 ]
  [ "$("$BOOT_STATE_BIN" boot-select)" = 'A rootfs_a' ]
  echo 'rauc.slot=A' >"$FIXTURE/cmdline"
  echo cccccccc-cccc-4ccc-8ccc-cccccccccccc >"$FIXTURE/boot-id"
  bash "$HEALTH_SCRIPT"
  [ "$(grep -cx 'mark-good A' "$FIXTURE/calls")" = 1 ]
}

@test "terminal rolled back crash repairs quarantine after acknowledgement idempotently" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  "$BOOT_STATE_BIN" set-state B bad
  printf 'dddddddd-dddd-4ddd-8ddd-dddddddddddd\n' >"$FIXTURE/boot-id"
  run env CRASH_BOUNDARY=after-terminal-rolled-back bash "$HEALTH_SCRIPT"
  [ "$status" -eq 137 ]
  assert_state rolled_back
  [ ! -e "$FIXTURE/state/kernel-quarantine.json" ]
  jq '.acknowledged = true' "$FIXTURE/state/kernel-state.json" >"$FIXTURE/ack"
  mv "$FIXTURE/ack" "$FIXTURE/state/kernel-state.json"
  bash "$HEALTH_SCRIPT"
  bash "$HEALTH_SCRIPT"
  jq -e 'length == 1' "$FIXTURE/state/kernel-quarantine.json"
  [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
}

# The same faults cross every producer/consumer handoff. The stage and mirror
# rows inject inside persistence; all others change the on-disk files between
# real CLI calls. No timing races or replacement selector model.
handoff_fault() {
  local dir="$FIXTURE/state" overlay="$FIXTURE/state/slot-overlay-B.json"
  case "$HANDOFF_FAULT" in
    missing) rm "$overlay" ;;
    version) sed -i 's/7\.2\.0-ceralive2/7.2.0-ceralive3/' "$overlay"; grep -q 'ceralive3' "$overlay" ;;
    base) jq -ec '.base_bundle_identity.installedCount += 1' "$overlay" >"$FIXTURE/changed" &&
      mv "$FIXTURE/changed" "$overlay" ;;
    journal) rm "$dir/kernel-state.json" ;;
    truncated) truncate -s -2 "$dir/kernel-state.json" ;;
    older) cp "$FIXTURE/staged-copy" "$dir/kernel-state.json" ;;
  esac || return 1
  touch "$FIXTURE/injected"
}

handoff_writer() (
  set -e
  umask 022
  local original="$FIXTURE" WORK="$FIXTURE/lab" REPO="$ROOT" rc=0
  PATH="${PATH#"$original/bin:"}"
  source "$ROOT/tests/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  stage_fixture_reset
  real_selector boot-select >/dev/null
  case "$HANDOFF_ROW" in
    mirror)
      cp "$original/confirmed/slot-overlay-A.json" "$FIXTURE/state/"
      cp "$original/confirmed/kernel-state.json" "$FIXTURE/state/"
      RSYNC_BIN=/usr/bin/rsync bash "$CERALIVE_SLOT_SYNC_LIB" run || rc=$? ;;
    recover)
      KILL_AT=after_staged stage_run || rc=$?
      [[ "$rc" == 137 ]]
      stage_recover
      rc=0
      handoff_fault
      stage_recover || rc=$? ;;
    *) stage_run || rc=$? ;;
  esac
  cp -a "$FIXTURE/state/." "$original/state/"
  printf '{"boot_id":"00000000-0000-4000-8000-000000000001","slot":"A","build_id":"image-10","dpkg_status_sha256":"%s","recorded_at":"2026-10-01T00:00:00Z"}\n' \
    "$(sha256sum "$original/status" | cut -d' ' -f1)" >"$original/state/healthy-state.json"
  boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$original/boot-state"
  if [[ -e "$FIXTURE/injected" ]]; then cp "$FIXTURE/injected" "$original/"; fi
  if grep -q 'rauc status mark-good other' "$FIXTURE/events"; then echo grant >>"$original/writer"; fi
  echo "$rc" >"$original/rc"
)

handoff_case() (
  set -e
  export HANDOFF_ROW="$1" HANDOFF_FAULT="$2"
  export -f handoff_fault
  local rc=0 i initial a b next good=0 expected=1
  rm -rf "$FIXTURE/state" "$FIXTURE/lab"
  mkdir "$FIXTURE/state"
  rm -f "$FIXTURE/injected" "$FIXTURE/writer" "$FIXTURE/marker"
  : >"$FIXTURE/calls"
  printf 'rauc.slot=A\n' >"$FIXTURE/cmdline"
  printf 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa\n' >"$FIXTURE/boot-id"
  handoff_writer
  rc="$(<"$FIXTURE/rc")"
  case "$1" in
    stage) expected=75 ;;
    recover)
      [[ "$("$BOOT_STATE_BIN" get-order)" == A ]]
      if [[ "$2" == truncated ]]; then
        [[ "$rc" == 75 ]]
        ! jq -e . "$FIXTURE/state/kernel-state.json"
      else
        [[ "$rc" == 0 ]]
        if [[ "$2" != journal ]]; then assert_state failed; fi
        jq -e '.status=="invalid"' "$FIXTURE/state/slot-overlay-B.json"
      fi
      # Recovery succeeding is insufficient: the damaged attempt must not arm.
      rc=0
      bash "$ACTIVATE_SCRIPT" --arm || rc=$? ;;
    mirror) ;;
    *)
      [[ "$rc" == 0 ]]
      rm -f "$FIXTURE/writer"
      cp "$FIXTURE/state/kernel-state.json" "$FIXTURE/staged-copy"
      if [[ "$1" != arm ]]; then bash "$ACTIVATE_SCRIPT" --arm; fi
      if [[ "$1" == confirm || "$1" == rollback-confirm ]]; then
        bash "$ACTIVATE_SCRIPT" --now
        boot_target
        if [[ "$1" == rollback-confirm ]]; then
          boot_target
          boot_target
          [[ "$("$BOOT_STATE_BIN" boot-select)" == 'A rootfs_a' ]]
          printf 'rauc.slot=A\n' >"$FIXTURE/cmdline"
          expected=0
        fi
      fi
      handoff_fault
      case "$1" in
        arm) bash "$ACTIVATE_SCRIPT" --arm || rc=$? ;;
        disarm) bash "$ACTIVATE_SCRIPT" --disarm || rc=$? ;;
        activate) bash "$ACTIVATE_SCRIPT" --now || rc=$? ;;
        *) bash "$HEALTH_SCRIPT" || rc=$? ;;
      esac ;;
  esac
  [[ -e "$FIXTURE/injected" ]]
  initial="$("$BOOT_STATE_BIN" get-order)"
  a="$("$BOOT_STATE_BIN" get-left A)"
  b="$("$BOOT_STATE_BIN" get-left B)"
  if [[ "$1" != rollback-confirm ]]; then
    next="$("$BOOT_STATE_BIN" boot-select)"
    printf 'rauc.slot=%s\n' "${next%% *}" >"$FIXTURE/cmdline"
    printf 'dddddddd-dddd-4ddd-8ddd-dddddddddddd\n' >"$FIXTURE/boot-id"
    bash "$HEALTH_SCRIPT" || good=$?
  fi
  local calls
  calls="$(grep '^mark-good' "$FIXTURE/calls" || true)"
  echo "CELL $1/$2 rc=$rc order=$initial left=$a/$b health=$good calls=${calls:-none}"
  [[ "$rc" == "$expected" && "$initial" == A && "$b" == 0 && "$good" == 0 &&
     "$calls" == 'mark-good A' && ! -e "$FIXTURE/writer" &&
     "$("$BOOT_STATE_BIN" get-order)" == A && "$("$BOOT_STATE_BIN" get-left A)" == 3 &&
     "$("$BOOT_STATE_BIN" get-left B)" == 0 ]]
  if [[ "$1" == rollback-confirm ]]; then [[ "$a" == 3 ]]; else [[ "$a" == 2 ]]; fi
)

handoff_row() {
  local fault failures=0
  local -a faults=(missing version journal)
  case "$1" in
    stage) faults+=(base truncated) ;;
    mirror) faults+=(base) ;;
    recover) faults+=(truncated) ;;
    arm|activate) faults+=(truncated) ;;
    disarm) faults=(missing version truncated) ;;
    confirm) faults+=(truncated older) ;;
    rollback-confirm) faults+=(base truncated older) ;;
  esac
  for fault in "${faults[@]}"; do
    run handoff_case "$1" "$fault"
    echo "$output"
    if [[ "$status" != 0 ]]; then echo "FAILED $1/$fault"; failures=$((failures+1)); fi
  done
  [ "$failures" = 0 ]
}

@test "handoff matrix: stage" { handoff_row stage; }
@test "handoff matrix: recover" { handoff_row recover; }
@test "handoff matrix: arm" { handoff_row arm; }
@test "handoff matrix: disarm" { handoff_row disarm; }
@test "handoff matrix: activate" { handoff_row activate; }
@test "handoff matrix: confirm" { handoff_row confirm; }
@test "handoff matrix: rollback-confirm" { handoff_row rollback-confirm; }

older_arm() {
  local journal="$FIXTURE/state/kernel-state.json"
  "$BOOT_STATE_BIN" set-state B bad
  bash "$ACTIVATE_SCRIPT" --arm
  cp "$journal" "$FIXTURE/older"
  if [[ "$1" == disarm ]]; then
    bash "$ACTIVATE_SCRIPT" --disarm
    assert_state staged
  else
    bash "$ACTIVATE_SCRIPT" --now
    for _ in 1 2 3; do reboot_slot B; done
    reboot_slot A
    bash "$HEALTH_SCRIPT"
    assert_state rolled_back
    jq -e 'length==1' "$FIXTURE/state/kernel-quarantine.json"
  fi
  [ ! -e "$FIXTURE/state/activation-armed" ]
  cp "$FIXTURE/older" "$journal"
  : >"$FIXTURE/calls"
  run bash "$ACTIVATE_SCRIPT"
  echo "CELL shutdown/$1 order=$("$BOOT_STATE_BIN" get-order) calls=$(<"$FIXTURE/calls")"
  [ ! -s "$FIXTURE/calls" ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  reboot_slot A
  bash "$HEALTH_SCRIPT"
  if [[ "$1" == disarm ]]; then
    assert_state staged
    bash "$ACTIVATE_SCRIPT" --arm
    bash "$ACTIVATE_SCRIPT" --now
    reboot_slot B
  else
    assert_state failed
    jq -e 'length==1' "$FIXTURE/state/kernel-quarantine.json"
    [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
  fi
}

@test "handoff matrix: older arm after disarm" { older_arm disarm; }
@test "handoff matrix: older arm after rollback" { older_arm rollback; }

@test "handoff matrix: older activation cannot remove a confirmed OS" {
  write_state activated '"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"'
  mv "$FIXTURE/state/kernel-state.json" "$FIXTURE/older"
  rm "$FIXTURE/state/slot-overlay-B.json"
  "$BOOT_STATE_BIN" set-primary B
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  mv "$FIXTURE/older" "$FIXTURE/state/kernel-state.json"
  reboot_slot B
  run bash "$HEALTH_SCRIPT"
  echo "CELL OS/older rc=$status order=$("$BOOT_STATE_BIN" get-order)"
  [ "$status" = 0 ]
  assert_state failed
  [ "$("$BOOT_STATE_BIN" get-left B)" = 3 ]
  reboot_slot B
}

@test "handoff matrix: interrupted OS selection permits mirror and staging" {
  rm "$FIXTURE/state/"{kernel-state,slot-overlay-B}.json
  sed -i "s/INSTALLED_TIMESTAMP_2='2026-10/INSTALLED_TIMESTAMP_2='2026-11/" "$RAUC_BIN"
  "$BOOT_STATE_BIN" set-state B bad
  bash "$ACTIVATE_SCRIPT" --arm
  run env CRASH_BOUNDARY=after-selection bash "$ACTIVATE_SCRIPT" --now
  [ "$status" = 137 ]
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  local original="$FIXTURE" WORK="$FIXTURE/next" REPO="$ROOT" mirror=0 stage=0
  PATH="${PATH#"$original/bin:"}"
  source "$ROOT/tests/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  stage_fixture_reset
  stage_fixture_boot_b
  rm "$FIXTURE/state/slot-overlay-A.json"
  export CERALIVE_ACTIVATION_STATE_DIR="$FIXTURE/state"
  if [[ -e "$original/state/activation-armed" ]]; then cp "$original/state/activation-armed" "$FIXTURE/state/"; fi
  boot_record_copy "$original/boot-state" "$CERALIVE_BOOT_STATE_FILE"
  stage_recover
  RSYNC_BIN=/usr/bin/rsync bash "$CERALIVE_SLOT_SYNC_LIB" run || mirror=$?
  if [[ -e "$original/state/activation-armed" ]]; then cp "$original/state/activation-armed" "$FIXTURE/state/"; fi
  stage_run || stage=$?
  echo "CELL OS/interrupted mirror=$mirror stage=$stage"
  [ "$mirror/$stage" = 0/0 ]
  assert_state staged
  [ "$(real_selector get-order)" = B ]
}

inconsistent_record() {
  local WORK="$FIXTURE/recovery" REPO="$ROOT" rc=0
  PATH="${PATH#"$FIXTURE/bin:"}"
  source "$ROOT/tests/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  stage_fixture_reset
  printf '{' >"$FIXTURE/state/$1.json"
  stage_recover || rc=$?
  echo "CELL recover/$1 rc=$rc order=$(real_selector get-order)"
  [ "$rc" = 0 ]
  [ "$(real_selector get-order)" = 'A B' ]
  [ "$(<"$FIXTURE/state/$1.json.inconsistent")" = '{' ]
  RSYNC_BIN=/usr/bin/rsync bash "$CERALIVE_SLOT_SYNC_LIB" run
  stage_run
  assert_state staged
}

@test "handoff matrix: inconsistent journal on a healthy source" { inconsistent_record kernel-state; }
@test "handoff matrix: inconsistent quarantine on a healthy source" { inconsistent_record kernel-quarantine; }

reboot_slot() {
  local pick
  pick="$("$BOOT_STATE_BIN" boot-select)" || return 1
  echo "rauc.slot=${pick%% *}" >"$FIXTURE/cmdline"
  cat /proc/sys/kernel/random/uuid >"$FIXTURE/boot-id"
  echo "boot $pick order=$("$BOOT_STATE_BIN" get-order)"
  [[ "${pick%% *}" == "$1" ]]
}

@test "trial loss during unlocked service probes immediately excludes target" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  reboot_slot B
  cat >"$FIXTURE/bin/lose" <<'SH'
#!/bin/bash
rm -f "$FIXTURE/state/slot-overlay-B.json"
SH
  chmod +x "$FIXTURE/bin/lose"
  run env SYSTEMCTL_BIN="$FIXTURE/bin/lose" bash "$HEALTH_SCRIPT"
  echo "late overlay rc=$status order=$("$BOOT_STATE_BIN" get-order)"
  [ "$status" = 1 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  [ "$("$BOOT_STATE_BIN" get-left A)" = 3 ]
  [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
  [ "$(<"$FIXTURE/calls")" = "mark-active B" ]
}

@test "interrupted success cannot certify a wrong installed revision" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  reboot_slot B
  run env CRASH_BOUNDARY=after-terminal-succeeded bash "$HEALTH_SCRIPT"
  [ "$status" = 137 ]
  assert_state succeeded
  jq -e '.status=="pending"' "$FIXTURE/state/slot-overlay-B.json"
  reboot_slot B
  run env INSTALLED_VERSION=7.2.0-ceralive9 bash "$HEALTH_SCRIPT"
  echo "wrong revision rc=$status grants=$(grep -cx 'mark-good B' "$FIXTURE/calls")"
  [ "$status" = 1 ]
  [ "$(grep -cx 'mark-good B' "$FIXTURE/calls")" = 1 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
}

@test "interrupted arm permits both immediate and shutdown activation" {
  for action in --now --stop; do
    "$BOOT_STATE_BIN" init
    "$BOOT_STATE_BIN" set-state B bad
    write_state staged
    run env CRASH_BOUNDARY=armed-cut bash "$ACTIVATE_SCRIPT" --arm
    [ "$status" = 137 ]
    assert_state armed
    [ ! -e "$FIXTURE/state/activation-armed" ]
    bash "$ACTIVATE_SCRIPT" "$action"
    assert_state activated
    [ "$("$BOOT_STATE_BIN" get-order)" = 'B A' ]
  done
}

@test "source rechecks armed candidate after unlocked probes and retires permission" {
  bash "$ACTIVATE_SCRIPT" --arm
  reboot_slot A
  "$BOOT_STATE_BIN" set-state B good
  cat >"$FIXTURE/bin/lose" <<'SH'
#!/bin/bash
rm -f "$FIXTURE/state/slot-overlay-B.json"
SH
  chmod +x "$FIXTURE/bin/lose"
  SYSTEMCTL_BIN="$FIXTURE/bin/lose" bash "$HEALTH_SCRIPT"
  echo "late source order=$("$BOOT_STATE_BIN" get-order)"
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  [ "$("$BOOT_STATE_BIN" get-left A)" = 3 ]
  [ ! -e "$FIXTURE/state/activation-armed" ]
  assert_state failed
}

@test "interrupted activation retires permission after target confirms" {
  bash "$ACTIVATE_SCRIPT" --arm
  run env CRASH_BOUNDARY=before-activated-write bash "$ACTIVATE_SCRIPT" --now
  [ "$status" = 137 ]
  [ ! -e "$FIXTURE/state/activation-armed" ]
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
  [ ! -e "$FIXTURE/state/activation-armed" ]
  [ ! -e "$FIXTURE/state/kernel-stage-intent.json" ]
}

@test "reboot after confirmed overlay completes the same trial" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  reboot_slot B
  run env CRASH_BOUNDARY=confirmed-cut bash "$HEALTH_SCRIPT"
  [ "$status" = 137 ]
  assert_state succeeded
  jq -e '.status=="confirmed"' "$FIXTURE/state/slot-overlay-B.json"
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
  [ "$("$BOOT_STATE_BIN" get-left B)" = 3 ]
}

@test "pre-switch interruption across reboot is retryable without quarantine" {
  bash "$ACTIVATE_SCRIPT" --arm
  run env CRASH_BOUNDARY=before-mark-active bash "$ACTIVATE_SCRIPT" --now
  [ "$status" = 137 ]
  reboot_slot A
  bash "$HEALTH_SCRIPT"
  echo "pre-switch state=$(jq -r .state "$FIXTURE/state/kernel-state.json")"
  assert_state armed
  [ ! -e "$FIXTURE/state/kernel-quarantine.json" ]
  bash "$ACTIVATE_SCRIPT" --now
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
}

@test "last retry activation and disarm preserve each source budget" {
  local left action i
  for left in 0 1 2 3; do
    for action in --now --disarm; do
      rm -rf "$FIXTURE/state"
      mkdir "$FIXTURE/state"
      "$BOOT_STATE_BIN" init
      write_state staged
      bash "$ACTIVATE_SCRIPT" --arm
      for ((i=3;i>left;i--)); do reboot_slot A; done
      HANDOFF_FAULT=version handoff_fault
      run bash "$ACTIVATE_SCRIPT" "$action"
      echo "left=$left $action rc=$status order=$("$BOOT_STATE_BIN" get-order)"
      [ "$status" = 1 ]
      run bash "$ACTIVATE_SCRIPT" --disarm
      [ "$("$BOOT_STATE_BIN" get-order)" = A ]
      [ "$("$BOOT_STATE_BIN" get-left A)" = "$left" ]
      [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
      reboot_slot A
      [ ! -s "$FIXTURE/calls" ]
    done
  done
}

@test "no trial switch from exhausted fallback even if still primary" {
  "$BOOT_STATE_BIN" set-state B bad
  bash "$ACTIVATE_SCRIPT" --arm
  reboot_slot A
  reboot_slot A
  reboot_slot A
  run bash "$ACTIVATE_SCRIPT" --now
  echo "spent source rc=$status order=$("$BOOT_STATE_BIN" get-order)"
  [ "$status" = 1 ]
  [ "$("$BOOT_STATE_BIN" get-left A)" = 0 ]
  reboot_slot A
}

@test "OS activation refuses a running slot with no fallback attempts" {
  rm "$FIXTURE/state/"{kernel-state,slot-overlay-B}.json
  sed -i "s/INSTALLED_TIMESTAMP_2='2026-10/INSTALLED_TIMESTAMP_2='2026-11/" "$RAUC_BIN"
  "$BOOT_STATE_BIN" set-state B bad
  bash "$ACTIVATE_SCRIPT" --arm
  for _ in 1 2 3; do reboot_slot A; done
  run bash "$ACTIVATE_SCRIPT" --now
  [ "$status" = 1 ]
  [[ "$output" == *"no attempts"* ]]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  [ ! -s "$FIXTURE/calls" ]
}

@test "verified mirror survives an older switch and interrupted staging before writes" {
  local WORK="$FIXTURE/recovery" REPO="$ROOT" cut rc
  PATH="${PATH#"$FIXTURE/bin:"}"
  umask 022
  source "$ROOT/tests/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  for cut in older before_mark_bad after_mark_bad index_retired; do
    stage_fixture_reset
    rm "$FIXTURE/state/slot-overlay-B.json"
    RSYNC_BIN=/usr/bin/rsync bash "$CERALIVE_SLOT_SYNC_LIB" run
    mkdir -p "$FIXTURE/rauc-data/slot.rootfs.1/hash-old"
    if [[ "$cut" == older ]]; then
      jq '.state="activated" | .boot_id_at_activation="bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"' \
        "$ROOT/tests/fixtures/kernel-stage-contract/staged-state.json" >"$FIXTURE/state/kernel-state.json"
    else
      rc=0
      KILL_AT="$cut" stage_run || rc=$?
      [ "$rc" = 137 ]
    fi
    stage_recover
    stage_recover
    if [[ "$cut" == older ]]; then [ "$(real_selector get-order)" = 'A B' ]; fi
    mkdir -p "$FIXTURE/rauc-data/slot.rootfs.1/hash-old"
    TEST_ATTEMPT=cccccccc-cccc-4ccc-8ccc-cccccccccccc stage_run
    assert_state staged
    [ "$(real_selector get-order)" = A ]
  done
}

@test "incomplete slot-sync cannot confirm B or prevent A renewing on RK or GRUB" {
  local original="$FIXTURE"
  (
    local WORK="$original/copy" REPO="$ROOT" rc=0
    PATH="${PATH#"$original/bin:"}"
    umask 022
    source "$ROOT/tests/lib/kernel-stage-fixture.sh"
    stage_fixture_init
    stage_fixture_reset
    rm "$FIXTURE/state/slot-overlay-B.json"
    RSYNC_BIN=/usr/bin/false bash "$CERALIVE_SLOT_SYNC_LIB" run || rc=$?
    [ "$rc" = 1 ]
    jq -e '.status=="invalid"' "$FIXTURE/state/slot-overlay-B.json"
    [ ! -e "$CERALIVE_SYNC_RECEIPT_FILE" ]
    cp "$FIXTURE/state/slot-overlay-B.json" "$original/state/"
    boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$original/boot-state"
  )
  rm "$FIXTURE/state/kernel-state.json"
  echo rauc.slot=B >"$FIXTURE/cmdline"
  refuse_booted_target "$EXPECTED_VERSION" exclude
  reboot_slot A
  bash "$HEALTH_SCRIPT"
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  echo cera_slot=A >"$FIXTURE/cmdline"
  cat /proc/sys/kernel/random/uuid >"$FIXTURE/boot-id"
  sed -i 's/rauc.slot/cera_slot/g; s/"\$BOOT_STATE_BIN" set-state "\$slot" good || exit/:/' "$RAUC_BIN"
  export BOOT_STATE_BIN=not-installed
  bash "$HEALTH_SCRIPT"
  bash "$ACTIVATE_SCRIPT" --disarm
  [ "$(grep -cx 'mark-good A' "$FIXTURE/calls")" = 2 ]
}

@test "damaged global files do not disable independently proven fallback" {
  local fault
  for fault in truncated quarantine older; do
    rm -rf "$FIXTURE/state" "$FIXTURE/lab"
    mkdir "$FIXTURE/state"
    printf 'rauc.slot=A\n' >"$FIXTURE/cmdline"
    HANDOFF_ROW=arm handoff_writer
    cp "$FIXTURE/state/kernel-state.json" "$FIXTURE/older"
    bash "$ACTIVATE_SCRIPT" --arm
    bash "$ACTIVATE_SCRIPT" --now
    case "$fault" in
      truncated) truncate -s -2 "$FIXTURE/state/kernel-state.json" ;;
      quarantine) echo '[' >"$FIXTURE/state/kernel-quarantine.json" ;;
      older) cp "$FIXTURE/older" "$FIXTURE/state/kernel-state.json" ;;
    esac
    reboot_slot B
    run bash "$HEALTH_SCRIPT"
    echo "$fault health=$status order=$("$BOOT_STATE_BIN" get-order)"
    [ "$status" = 1 ]
    reboot_slot A
    bash "$HEALTH_SCRIPT"
    [ "$("$BOOT_STATE_BIN" get-left A)" = 3 ]
    [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  done
}

@test "older live journal cannot evict a confirmed slot" {
  cp "$FIXTURE/state/kernel-state.json" "$FIXTURE/old"
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  cp "$FIXTURE/old" "$FIXTURE/state/kernel-state.json"
  run bash "$ACTIVATE_SCRIPT" --arm
  [ "$status" = 1 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = 'B A' ]
  reboot_slot B
  run bash "$HEALTH_SCRIPT"
  echo "replay rc=$status order=$("$BOOT_STATE_BIN" get-order)"
  [ "$status" = 0 ]
  [ "$("$BOOT_STATE_BIN" get-left B)" = 3 ]
  [ "$(grep -cx 'mark-good B' "$FIXTURE/calls")" = 2 ]
  next_stage
}

@test "recovery retires an orphaned arm before the next stage" {
  local WORK="$FIXTURE/lost" REPO="$ROOT"
  PATH="${PATH#"$FIXTURE/bin:"}"
  umask 022
  source "$ROOT/tests/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  stage_fixture_reset
  stage_run
  export CERALIVE_ACTIVATION_STATE_DIR="$FIXTURE/state"
  bash "$ACTIVATE_SCRIPT" --arm
  rm "$FIXTURE/state/kernel-state.json"
  stage_recover
  TEST_ATTEMPT=cccccccc-cccc-4ccc-8ccc-cccccccccccc stage_run
  [ ! -e "$FIXTURE/state/activation-armed" ]
}

@test "confirmed identity survives mirror and loss of the journal on either boot" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  next_stage mirror
  cp -a "$FIXTURE/next/fixture/state/." "$FIXTURE/state/"
  rm "$FIXTURE/state/kernel-state.json"
  local slot
  for slot in A B; do
    "$BOOT_STATE_BIN" set-primary "$slot"
    reboot_slot "$slot"
    run bash "$HEALTH_SCRIPT"
    echo "proof loss $slot rc=$status"
    [ "$status" = 0 ]
    [ "$("$BOOT_STATE_BIN" get-left "$slot")" = 3 ]
  done
}

@test "confirmed identity rejects a changed kernel without a journal" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  rm "$FIXTURE/state/kernel-state.json"
  local expr file="$FIXTURE/state/slot-overlay-B.json"
  cp "$file" "$FIXTURE/base"
  for expr in '.kernel.version="7.2.0-ceralive9"' \
    '.kernel.package="linux-image-7.3.0-ceralive-rk3588"'; do
    jq "$expr" "$FIXTURE/base" >"$file"
    run bash "$HEALTH_SCRIPT"
    echo "change $expr rc=$status"
    [ "$status" = 1 ]
  done
}
@test "handoff matrix: mirror" {
  mkdir "$FIXTURE/confirmed"
  jq -c '.status="confirmed" | .base_bundle_identity.installedCount=3' "$FIXTURE/state/slot-overlay-B.json" >"$FIXTURE/confirmed/slot-overlay-A.json"
  jq '.state="succeeded" | .target_slot="A" | .booted_slot_at_stage="B" |
      .boot_id_at_activation="bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"' \
    "$FIXTURE/state/kernel-state.json" >"$FIXTURE/confirmed/kernel-state.json"
  handoff_row mirror
}

@test "legacy two-field intent can activate and confirm the original pending overlay" {
  jq '{attempt,target_write:"possible"}' "$FIXTURE/state/slot-overlay-B.json" >"$FIXTURE/state/kernel-stage-intent.json"
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
  [ "$(grep -cx 'mark-good B' "$FIXTURE/calls")" = 1 ]
}

@test "staging checks the installed revision of the confirmed source before writes" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  reboot_slot B
  bash "$HEALTH_SCRIPT"
  export INSTALLED_VERSION=7.2.0-ceralive9
  run next_stage
  echo "installed drift rc=$status $output"
  [ "$status" = 75 ]
  [[ "$output" == *kernel_identity_mismatch* ]]
  [ -f "$FIXTURE/next/fixture/events" ]
  ! grep -q 'mark-bad other' "$FIXTURE/next/fixture/events"
}

@test "confirmed version change cannot propagate into a mirror or new stage" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
  HANDOFF_FAULT=version handoff_fault
  run next_stage mirror
  local mirror="$status" why="$output"
  mv "$FIXTURE/next" "$FIXTURE/mirror"
  run next_stage
  echo "changed confirmed version: mirror=$mirror stage=$status"
  [ "$mirror" = 1 ]
  [[ "$why" == *"invalid booted kernel overlay"* ]]
  [ "$status" = 75 ]
  [[ "$output" == *"kernel_identity_mismatch"* ]]
}

@test "a refused legacy overlay leaves A confirmable without replacing evidence" {
  rm "$FIXTURE/state/slot-overlay-B.json"
  cp "$FIXTURE/state/kernel-state.json" "$FIXTURE/original"
  run bash "$ACTIVATE_SCRIPT" --arm
  [ "$status" -eq 1 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  [ "$("$BOOT_STATE_BIN" boot-select)" = "A rootfs_a" ]
  bash "$HEALTH_SCRIPT"
  [ "$(<"$FIXTURE/calls")" = "mark-good A" ]
  cmp "$FIXTURE/original" "$FIXTURE/state/kernel-state.json"
}

@test "target losing its journal during service probes is excluded before mark-good" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  cat >"$FIXTURE/bin/lose-journal" <<'SH'
#!/bin/bash
rm "$FIXTURE/state/kernel-state.json"
SH
  chmod +x "$FIXTURE/bin/lose-journal"
  run env SYSTEMCTL_BIN="$FIXTURE/bin/lose-journal" bash "$HEALTH_SCRIPT"
  [ "$status" -eq 1 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  [ "$("$BOOT_STATE_BIN" get-left B)" = 0 ]
  [ "$(<"$FIXTURE/calls")" = "mark-active B" ]
}

@test "x86 first boot has no kernel binding and confirms once" {
  rm "$FIXTURE/state/"*.json
  sed -i 's/rauc.slot/cera_slot/g' "$RAUC_BIN"
  printf 'cera_slot=A\n' >"$FIXTURE/cmdline"
  bash "$HEALTH_SCRIPT"
  bash "$HEALTH_SCRIPT"
  [ "$(<"$FIXTURE/calls")" = 'mark-good A' ]
}

@test "first arm refusal protects four healthy boots in the boot script" {
  HANDOFF_ROW=arm handoff_writer
  HANDOFF_FAULT=version handoff_fault
  run bash "$ACTIVATE_SCRIPT" --arm
  [ "$status" = 1 ]
  [ "$("$BOOT_STATE_BIN" get-left A)" = 2 ]
  mkdir "$FIXTURE/fat"
  boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$FIXTURE/fat/boot_state"
  export CERALIVE_BOOT_STATE_FILE="$FIXTURE/fat/boot_state"
  echo fdtfile=rk3588-rock-5b-plus.dtb >"$FIXTURE/fat/cera_board.env"
  local i selected history=""
  for i in 1 2 3 4; do
    (set +e; boot_scr_run "$FIXTURE/fat" "$FIXTURE/result")
    selected="$(<"$FIXTURE/result")"
    echo "rauc.slot=${selected%%|*}" >"$FIXTURE/cmdline"
    printf 'cccccccc-cccc-4ccc-8ccc-ccccccccccc%d\n' "$i" >"$FIXTURE/boot-id"
    run bash "$HEALTH_SCRIPT"
    history+="${selected%%|*}:$status:$("$BOOT_STATE_BIN" get-left A) "
  done
  echo "first arm boots=$history"
  [ "$history" = 'A:0:3 A:0:3 A:0:3 A:0:3 ' ]
  [ "$(grep -cx 'mark-good A' "$FIXTURE/calls")" = 4 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
}

@test "atomic writer keeps old complete JSON on file sync failure and ignores stale temps" {
  run bash -c '
    source "$CERALIVE_KERNEL_STATE_LIB"
    file="$FIXTURE/state/atomic.json"
    kernel_atomic_write "$file" "{\"old\":true}" || exit
    printf "torn" >"$file.tmp.leftover"
    SYNC_BIN=false
    kernel_atomic_write "$file" "{\"new\":true}" && exit 90
    [[ "$(<"$file")" == "{\"old\":true}" ]] || exit 91
    SYNC_BIN="$REAL_SYNC"
    kernel_atomic_write "$file" "{\"new\":true}" || exit
    [[ "$(<"$file")" == "{\"new\":true}" ]] || exit 92
    [[ "$(stat -c %a "$file")" == 600 ]]
  '
  [ "$status" -eq 0 ]
}

@test "health retries the exclusion flush after a visible write" {
  bash "$ACTIVATE_SCRIPT" --arm
  "$BOOT_STATE_BIN" set-state B good
  rm "$FIXTURE/state/slot-overlay-B.json"
  cat >"$SYNC_BIN" <<'SH'
#!/bin/bash
if [[ "$*" == "-f $CERALIVE_BOOT_STATE_FILE.1" ]]; then
  echo flush >>"$FIXTURE/flushes"
  exit 1
fi
exec "$REAL_SYNC" "$@"
SH
  local pass
  for pass in 1 2; do
    run bash "$HEALTH_SCRIPT"
    echo "flush pass=$pass rc=$status order=$("$BOOT_STATE_BIN" get-order)"
    [ "$status" = 1 ]
    [ "$(wc -l <"$FIXTURE/flushes")" = "$pass" ]
    [ "$("$BOOT_STATE_BIN" get-order)" = A ]
    assert_state armed
    [ ! -s "$FIXTURE/calls" ]
  done
  rm "$SYNC_BIN"
  SYNC_BIN="$REAL_SYNC" bash "$HEALTH_SCRIPT"
  assert_state failed
  [ "$(<"$FIXTURE/calls")" = 'mark-good A' ]
}

@test "health cannot publish its marker or receipt into a directory" {
  local path
  for path in "$CERALIVE_HEALTHCHECK_MARKER" "$CERALIVE_HEALTHY_STATE_FILE"; do
    mkdir "$path"
    run bash "$HEALTH_SCRIPT"
    echo "destination=${path##*/} rc=$status"
    [ "$status" = 1 ]
    rmdir "$path"
    [ "$("$BOOT_STATE_BIN" get-left A)" = 3 ]
  done
  bash "$HEALTH_SCRIPT"
  [ -f "$CERALIVE_HEALTHCHECK_MARKER" ]
  [ -f "$CERALIVE_HEALTHY_STATE_FILE" ]
}

# Model a cut that loses every unflushed change. FAT writeback alone leaves
# the record in the device cache. On /data the directory commits the unlink.
track_flushes() {
  boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$FIXTURE/saved-boot"
  cat >"$SYNC_BIN" <<'SH'
#!/bin/bash
set -e
"$REAL_SYNC" "$@"
case "$*" in
  "-f $CERALIVE_BOOT_STATE_FILE".[12]) cp "$2" "$FIXTURE/cache" ;;
  "$CERALIVE_BOOT_STATE_FILE".[12]) cp "$FIXTURE/cache" "$FIXTURE/saved-boot.${1##*.}" ;;
  "$CERALIVE_UPDATE_STATE_DIR")
    if [[ -f "$FIXTURE/state/activation-armed" ]]; then
      cp "$FIXTURE/state/activation-armed" "$FIXTURE/saved-arm"
    else
      rm -f "$FIXTURE/saved-arm"
    fi ;;
esac
SH
}

@test "power cut after OS disarm cannot bring the update back at shutdown" {
  rm "$FIXTURE/state/"{kernel-state,slot-overlay-B}.json
  sed -i "s/INSTALLED_TIMESTAMP_2='2026-10/INSTALLED_TIMESTAMP_2='2026-11/" "$RAUC_BIN"
  "$BOOT_STATE_BIN" set-state B bad
  track_flushes
  bash "$ACTIVATE_SCRIPT" --arm
  [ -s "$FIXTURE/saved-arm" ]
  bash "$ACTIVATE_SCRIPT" --disarm
  if [[ -e "$FIXTURE/saved-arm" ]]; then cp "$FIXTURE/saved-arm" "$FIXTURE/state/activation-armed"; fi
  bash "$ACTIVATE_SCRIPT"
  echo "after cancellation: $("$BOOT_STATE_BIN" get-order)"
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  [ ! -e "$FIXTURE/saved-arm" ]
}

@test "power cut after kernel refusal starts the confirmed slot" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  track_flushes
  run env INSTALLED_VERSION=7.2.0-ceralive1 bash "$HEALTH_SCRIPT"
  [ "$status" = 1 ]
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
  boot_record_copy "$FIXTURE/saved-boot" "$CERALIVE_BOOT_STATE_FILE"
  run "$BOOT_STATE_BIN" boot-select
  echo "after refusal: $output"
  [ "$status" = 0 ]
  [ "$output" = "A rootfs_a" ]
}

@test "power cut during first OS write leaves B unlisted without a status file flush" {
  local dir="$ROOT/mkosi/platform/boot"
  mkimage -A arm64 -O linux -T script -C none -n fixture -d "$dir/boot.scr.cmd" "$FIXTURE/boot.scr"
  [ "$("$BOOT_STATE_BIN" get-order)" = "A B" ]
  track_flushes
  CERALIVE_BOOT_DIR="$FIXTURE" CERALIVE_BOOT_SCRIPT_ABI="$dir/boot-script-abi.sh" \
    CERALIVE_BOOT_STATE_BIN="$BOOT_STATE_BIN" bash "$dir/ceralive-rauc-boot-adapter.sh" set-state B bad
  boot_record_copy "$FIXTURE/saved-boot" "$CERALIVE_BOOT_STATE_FILE"
  echo "during first write: $("$BOOT_STATE_BIN" get-order)"
  [ "$("$BOOT_STATE_BIN" get-order)" = A ]
}

@test "finished journal with an older empty marker permits recovery, mirror and direct stage" {
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  boot_target
  bash "$HEALTH_SCRIPT"
  assert_state succeeded
  local previous="$FIXTURE/state" WORK="$FIXTURE/next" REPO="$ROOT" mirror=0 stage=0
  PATH="${PATH#"$FIXTURE/bin:"}"
  source "$ROOT/tests/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  stage_fixture_reset
  stage_fixture_boot_b
  cp "$previous"/{kernel-state,slot-overlay-B}.json "$FIXTURE/state/"
  export CERALIVE_ACTIVATION_STATE_DIR="$FIXTURE/state"
  RSYNC_BIN=/usr/bin/rsync bash "$CERALIVE_SLOT_SYNC_LIB" run
  : >"$FIXTURE/state/activation-armed"
  stage_recover
  RSYNC_BIN=/usr/bin/rsync bash "$CERALIVE_SLOT_SYNC_LIB" run || mirror=$?
  : >"$FIXTURE/state/activation-armed"
  stage_run || stage=$?
  echo "after recovery: mirror=$mirror direct stage=$stage"
  [ "$mirror/$stage" = 0/0 ]
  assert_state staged
}

os_selection() {
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  cut_install
  bash "$ACTIVATE_SCRIPT" --arm
  run env CUT_SELECTION="$1" bash "$ACTIVATE_SCRIPT" --now
  [ "$status" = "$((137 * $1))" ]
  [ "$(real_selector get-order)" = "B A" ]
}

@test "handoff matrix: OS selection before status save cannot restart an exhausted trial" {
  os_selection 1
  for _ in 1 2 3; do cut_boot B; done
  cut_boot A
  cut_health
  stage_recover
  [ "$(real_selector get-left B)" = 0 ]
  bash "$ACTIVATE_SCRIPT"
  echo "CELL OS/fallback next=$(real_selector get-primary) B=$(real_selector get-left B)"
  [ "$(real_selector get-left B)" = 0 ]
  cut_boot A
}

os_round_trip() {
  local mirror=0 stage=0
  os_selection "$1"
  cut_boot B
  cut_health
  stage_recover
  cut_mirror
  stage_run
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  cut_boot A
  cut_health
  stage_recover
  cut_mirror || mirror=$?
  TEST_ATTEMPT=cccccccc-cccc-4ccc-8ccc-cccccccccccc stage_run || stage=$?
  echo "CELL OS/return-$1 mirror=$mirror stage=$stage"
  [ "$mirror/$stage" = 0/0 ]
  assert_state staged
}

@test "handoff matrix: OS selection before status save permits updates after returning to A" { os_round_trip 1; }
@test "handoff matrix: recorded OS selection permits updates after returning to A" { os_round_trip 0; }

@test "a waiting OS install stays protected after a previous selection on the same slot" {
  os_selection 1
  run cut_mirror
  [ "$status" = 75 ]
  for _ in 1 2 3; do cut_boot B; done
  cut_boot A
  cut_health
  cut_mirror
  cut_install
  jq -c '.slots[1]["rootfs.1"].slot_status.installed.count+=1' "$FIXTURE/rauc.json" >"$FIXTURE/new"
  mv "$FIXTURE/new" "$FIXTURE/rauc.json"
  run cut_mirror
  [ "$status" = 75 ]
  [[ "$output" == *other-slot-pending-activation* ]]
  run stage_run
  [ "$status" = 75 ]
  [[ "$output" == *other-slot-pending-activation* ]]
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  cut_boot B
}

@test "reconciling an interrupted kernel disarm flushes the empty marker removal" {
  bash "$ACTIVATE_SCRIPT" --arm
  cp "$FIXTURE/state/kernel-state.json" "$FIXTURE/armed"
  bash "$ACTIVATE_SCRIPT" --disarm
  cp "$FIXTURE/armed" "$FIXTURE/state/kernel-state.json"
  : >"$FIXTURE/state/activation-armed"
  track_flushes
  cp "$FIXTURE/state/activation-armed" "$FIXTURE/saved-arm"
  bash "$ACTIVATE_SCRIPT"
  assert_state staged
  [ ! -e "$FIXTURE/saved-arm" ]
}

@test "power cuts at OS and kernel write boundaries preserve complete slots and spent permissions" {
  source "$ROOT/tests/lib/update-cuts.sh"
  local CUT_TOTAL=0 CUT_WITH_SELECTIONS=0 CUT_CASES=0 original=$FIXTURE original_path=$PATH story action
  for story in first os mirror kernel rollback refusal; do
    FIXTURE=$original PATH=$original_path
    cut_fixture "$story"
    # Existing images can start without selection receipts. Exercise the
    # first adoption writes as well as the health path that now saves them.
    rm -f "$FIXTURE/state/os-selected-"{A,B}.json
    cut_watch
    case $story in
      first|mirror) cut_step "$story"; continue ;;
      os) cut_step install ;;
      kernel) cut_step stage ;;
      *) CUT_LOG="$FIXTURE/setup" stage_run
         bash "$ACTIVATE_SCRIPT" --arm
         bash "$ACTIVATE_SCRIPT" --now
         cut_boot B
         if [[ $story == refusal ]]; then
           cut_step refusal B
         else
           cut_boot B; cut_boot B; cut_boot A
           cut_step health
         fi
         continue ;;
    esac
    cut_step arm
    cp -a "$FIXTURE/state" "$FIXTURE/armed"
    boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$FIXTURE/initial"
    cp "$FIXTURE/rauc.json" "$FIXTURE/status"
    for action in disarm shutdown now; do
      /usr/bin/rsync -a --delete "$FIXTURE/armed/" "$FIXTURE/state/"
      boot_record_copy "$FIXTURE/initial" "$CERALIVE_BOOT_STATE_FILE"
      cp "$FIXTURE/status" "$FIXTURE/rauc.json"
      cut_step "$action"
    done
    cut_boot B
    cut_step health B
    cut_step mirror B
    if [[ $story == kernel ]]; then
      cut_step recover B
      TEST_ATTEMPT=cccccccc-cccc-4ccc-8ccc-cccccccccccc cut_step restage B
    fi
  done
  echo "CUT total $CUT_CASES/$CUT_TOTAL"
  [ "$CUT_CASES/$CUT_TOTAL" = 20/142 ]
  echo "CUT including selection receipts $CUT_WITH_SELECTIONS"
  [ "$CUT_WITH_SELECTIONS" = 148 ]
}

# Install B once. Mirroring and local kernel changes never install an OS on A.
kernel_history() {
  local history=$1 outcome=$2 cut=$3
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  if [[ $history == factory ]]; then
    jq -c '.slots[0]["rootfs.0"].slot_status={"bundle":{}} |
      del(.slots[1]["rootfs.1"].slot_status.activated)' "$FIXTURE/rauc.json" >"$FIXTURE/new"
    mv "$FIXTURE/new" "$FIXTURE/rauc.json"
  fi
  cut_install
  bash "$ACTIVATE_SCRIPT" --arm
  if [[ $cut == before-os-save ]]; then
    run env CUT_SELECTION=1 bash "$ACTIVATE_SCRIPT" --now
    [ "$status" = 137 ]
  else
    bash "$ACTIVATE_SCRIPT" --now
  fi
  cut_boot B
  cut_health
  stage_recover
  if [[ -n ${FIRST_KERNEL_TIME:-} ]]; then export CUT_ACTIVATED=$FIRST_KERNEL_TIME; fi
  cut_mirror
  stage_run
  bash "$ACTIVATE_SCRIPT" --arm
  if [[ $cut == after-kernel-save ]]; then
    run env CUT_AFTER_SAVE=1 bash "$ACTIVATE_SCRIPT" --now
    [ "$status" = 137 ]
    assert_state activating
  else
    bash "$ACTIVATE_SCRIPT" --now
  fi
  if [[ $outcome == rollback ]]; then
    for _ in 1 2 3; do cut_boot A; done
    cut_boot B
    cut_health
    stage_recover
    assert_state rolled_back
    [ "$(real_selector get-order)" = B ]
  else
    cut_boot A
    cut_health
    stage_recover
    assert_state succeeded
    cut_mirror
    cut_next_kernel 3
    stage_run
    bash "$ACTIVATE_SCRIPT" --arm
    if [[ -n ${SECOND_KERNEL_TIME:-} ]]; then export CUT_ACTIVATED=$SECOND_KERNEL_TIME; fi
    bash "$ACTIVATE_SCRIPT" --now
    if [[ $outcome == return-rollback ]]; then
      for _ in 1 2 3; do cut_boot B; done
      cut_boot A
      cut_health
      stage_recover
      assert_state rolled_back
      [ "$(real_selector get-order)" = A ]
      return
    fi
    cut_boot B
    export INSTALLED_VERSION="$TEST_VERSION"
    cut_health
    stage_recover
    assert_state succeeded
  fi
  cut_boot B
  cut_health
  stage_recover
}

slot_history() {
  local history=$1 outcome=$2 cut=$3 mirror=0 stage=0 check
  kernel_history "$history" "$outcome" "$cut"
  check="$(bash "$CERALIVE_SLOT_SYNC_LIB" check)"
  jq -e --arg history "$history" '.other_slot=="rootfs.0" and .other_slot_activated and
    (.other_slot_installed == ($history=="installed"))' <<<"$check"
  cut_mirror || mirror=$?
  cut_next_kernel 4
  stage_run || stage=$?
  echo "CELL $history/$outcome/$cut check=$(jq -r .would_refuse <<<"$check") mirror=$mirror stage=$stage"
  [ "$mirror/$stage" = 0/0 ]
  jq -e '(.would_refuse|not)' <<<"$check"
  assert_state staged
  [ "$(real_selector get-order)" = B ]
}

@test "handoff matrix: factory A after kernel rollback" { slot_history factory rollback clean; }
@test "handoff matrix: factory A after two healthy kernel switches" { slot_history factory twice clean; }
@test "handoff matrix: factory A after interruption following kernel status save" { slot_history factory rollback after-kernel-save; }
@test "handoff matrix: factory A after interrupted OS selection and two switches" { slot_history factory twice before-os-save; }
@test "handoff matrix: installed A after interruption following kernel status save" { slot_history installed rollback after-kernel-save; }

clock_step() {
  export CUT_ACTIVATED=2027-01-01T00:00:08Z
  case $1 in
    backward) FIRST_KERNEL_TIME=2026-08-31T23:54:00Z SECOND_KERNEL_TIME=2026-12-31T23:59:59Z ;;
    forward) FIRST_KERNEL_TIME=2027-01-01T00:04:00Z SECOND_KERNEL_TIME=2027-01-01T00:09:59Z ;;
  esac
}

clock_rollback() {
  local check mirror=0 stage=0
  clock_step "$1"
  if [[ $2 == B ]]; then
    kernel_history factory return-rollback clean
    cut_boot A
    cut_health
    stage_recover
  else
    kernel_history installed rollback clean
  fi
  check="$(bash "$CERALIVE_SLOT_SYNC_LIB" check)"
  cut_mirror || mirror=$?
  cut_next_kernel 4
  stage_run || stage=$?
  echo "CELL clock/$1/rollback-$2 check=$(jq -r .would_refuse <<<"$check") mirror=$mirror stage=$stage"
  [ "$mirror/$stage" = 0/0 ]
  jq -e '(.would_refuse|not)' <<<"$check"
  assert_state staged
}

@test "handoff matrix: backward clock and kernel rollback on B" { clock_rollback backward B; }
@test "handoff matrix: forward clock and kernel rollback on B" { clock_rollback forward B; }
@test "handoff matrix: backward clock and kernel rollback on A" { clock_rollback backward A; }
@test "handoff matrix: forward clock and kernel rollback on A" { clock_rollback forward A; }

assert_install_waiting() {
  bash "$CERALIVE_SLOT_SYNC_LIB" check | jq -e '.would_refuse and .refuse_reason=="other-slot-pending-activation"'
  run cut_mirror
  [ "$status" = 75 ]
  [[ "$output" == *other-slot-pending-activation* ]]
  run stage_run
  [ "$status" = 75 ]
  [[ "$output" == *other-slot-pending-activation* ]]
}

factory_install() {
  local direction=$1 outcome=$2 interruption=$3 mirror=0 stage=0
  clock_step "$direction"
  kernel_history factory "$outcome" clean
  "$RAUC_BIN" status mark-bad other
  jq -c '.slots[0]["rootfs.0"].slot_status.status="pending"' "$FIXTURE/rauc.json" >"$FIXTURE/new"
  mv "$FIXTURE/new" "$FIXTURE/rauc.json"
  jq -e '.slots[0]["rootfs.0"].slot_status | has("activated") and (has("installed")|not)' "$FIXTURE/rauc.json"
  [ "$(real_selector get-order)" = B ]
  if [[ $interruption == writing ]]; then
    cut_boot B
    cut_health
    stage_recover
  else
    # RAUC clears the old activation on completion. The real hook clears A's overlay.
    jq -c '.slots[0]["rootfs.0"].slot_status={
      status:"ok",bundle:{hash:("e"*64)},checksum:{sha256:("f"*64)},
      installed:{timestamp:"2027-01-01T00:00:00Z",count:1}}' "$FIXTURE/rauc.json" >"$FIXTURE/new"
    mv "$FIXTURE/new" "$FIXTURE/rauc.json"
    RAUC_TARGET_SLOTS=1 RAUC_SLOT_CLASS_1=rootfs RAUC_IMAGE_CLASS_1=rootfs RAUC_SLOT_DEVICE_1="$FIXTURE/by-partlabel/rootfs_a" \
      bash "$ROOT/mkosi/runtime/rauc/ceralive-post-install"
    cut_next_kernel 5
    assert_install_waiting
    bash "$ACTIVATE_SCRIPT" --arm
    [ "$(<"$FIXTURE/state/activation-armed")" = '"A"' ]
    if [[ $interruption == selection ]]; then
      run env CUT_SELECTION=1 bash "$ACTIVATE_SCRIPT" --now
      [ "$status" = 137 ]
    else
      CUT_ACTIVATED=$SECOND_KERNEL_TIME bash "$ACTIVATE_SCRIPT" --now
    fi
    cut_boot A
    cut_health
    stage_recover
  fi
  cut_mirror || mirror=$?
  cut_next_kernel 6
  stage_run || stage=$?
  echo "CELL install-A/$direction/$outcome/$interruption mirror=$mirror stage=$stage"
  [ "$mirror/$stage" = 0/0 ]
  assert_state staged
}

@test "handoff matrix: backward clock OS install after factory rollback" { factory_install backward rollback complete; }
@test "handoff matrix: forward clock OS install after factory rollback" { factory_install forward rollback complete; }
@test "handoff matrix: backward clock OS install after two switches" { factory_install backward twice complete; }
@test "handoff matrix: forward clock OS install after two switches" { factory_install forward twice complete; }
@test "handoff matrix: power cut writing OS onto factory A after rollback" { factory_install backward rollback writing; }
@test "handoff matrix: backward clock interrupted OS selection on A" { factory_install backward twice selection; }
@test "handoff matrix: forward clock interrupted OS selection on A" { factory_install forward twice selection; }

clock_reinstall() {
  local when=$1
  os_selection 1
  for _ in 1 2 3; do cut_boot B; done
  cut_boot A
  cut_health
  cut_mirror
  CUT_INSTALLED=$when cut_install
  assert_install_waiting
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  cut_boot B
  cut_health
  cut_mirror
  stage_run
  assert_state staged
}

@test "backward clock protects same version reinstall until selection" { clock_reinstall 2026-08-01T00:00:00Z; }
@test "forward clock protects same version reinstall until selection" { clock_reinstall 2027-03-01T00:00:00Z; }

direct_reinstall() {
  local target=$1 interruption=$2 source=A mirror=0 stage=0
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  export CUT_INSTALLED=2027-01-01T00:00:00Z
  if [[ $target == A ]]; then
    history_install complete
    history_select select
    cut_boot B
    cut_health
    stage_recover
    source=B
  fi
  history_install complete
  history_select select
  history_rollback "$target" "$source"
  if [[ $interruption != control ]]; then history_install "$interruption"; fi
  cut_boot "$source"
  cut_health
  stage_recover
  local check
  check="$(bash "$CERALIVE_SLOT_SYNC_LIB" check)"
  cut_mirror || mirror=$?
  cut_next_kernel 4
  stage_run || stage=$?
  echo "CELL reinstall/$target/$interruption check=$(jq -r .would_refuse <<<"$check") mirror=$mirror stage=$stage"
  [ "$mirror/$stage" = 0/0 ]
  jq -e '(.would_refuse|not)' <<<"$check"
  assert_state staged
  [ "$(real_selector get-order)" = "$source" ]
}

@test "handoff matrix: direct reinstall B cut after unlisting" { direct_reinstall B unlist; }
@test "handoff matrix: direct reinstall A cut after pending save" { direct_reinstall A pending; }
@test "handoff matrix: rollback without direct reinstall" { direct_reinstall B control; }

@test "handoff matrix: failed OS write stays excluded but both writers can replace it" {
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  export CUT_INSTALLED=2027-01-01T00:00:00Z
  history_install failed
  cut_boot A
  cut_health
  stage_recover
  local arm=0 mirror=0 stage=0
  bash "$ACTIVATE_SCRIPT" --arm || arm=$?
  [ "$(real_selector get-order)" = A ]
  [ "$(real_selector get-left B)" = 0 ]
  cut_mirror || mirror=$?
  stage_run || stage=$?
  echo "CELL install/B/failed arm=$arm mirror=$mirror stage=$stage"
  [ "$arm/$mirror/$stage" = 1/0/0 ]
  assert_state staged
}

replace_kernel() {
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  export CUT_INSTALLED=2027-01-01T00:00:00Z
  stage_run
  case "$1" in
    confirmed)
      bash "$ACTIVATE_SCRIPT" --arm
      bash "$ACTIVATE_SCRIPT" --now
      cut_boot B
      cut_health
      cut_mirror
      [ "$(jq -r .status "$FIXTURE/state/slot-overlay-A.json")" = confirmed ] ;;
    armed) bash "$ACTIVATE_SCRIPT" --arm ;;
  esac
  local source target left arm=0 pick
  source=$(jq -r .booted "$FIXTURE/rauc.json")
  target=$(stage_target)
  left=$(real_selector get-left "$source")
  history_install "$2"
  [ "$(real_selector get-left "$source")" = "$left" ]
  [ "$(real_selector get-order)" = "$source" ]
  if [[ "$3" == reboot ]]; then
    cut_boot "$source"
    cut_health
    stage_recover
  fi
  bash "$ACTIVATE_SCRIPT"
  if [[ $1 == armed ]]; then
    arm=unused
  else
    bash "$ACTIVATE_SCRIPT" --arm || arm=$?
    if (( ! arm )); then bash "$ACTIVATE_SCRIPT" --now; fi
  fi
  echo "OS $1/$2/$3 arm=$arm next=$(real_selector get-primary) order=$(real_selector get-order)"
  if [[ $2 == complete || $2 == before-post ]]; then
    [ "$arm" = 0 ]
    cut_boot "$target"
    cut_health
    stage_recover
    cut_mirror
  else
    for left in 2 1 0 0; do
      pick=$(real_selector boot-select)
      echo "selected $pick"
      [ "${pick%% *}" = "$source" ]
      [ "$(real_selector get-left "$source")" = "$left" ]
      [ "$(real_selector get-left "$target")" = 0 ]
    done
    run bash "$ACTIVATE_SCRIPT" --arm
    [ "$status" = 1 ]
    [ ! -e "$FIXTURE/state/activation-armed" ]
  fi
}

@test "OS replacement: confirmed overlay and cut after ok" { replace_kernel confirmed before-post reboot; }
@test "OS replacement: staged kernel and complete install" { replace_kernel staged complete reboot; }
@test "OS replacement: staged kernel and failed write" { replace_kernel staged failed direct; }
@test "OS replacement: staged kernel and interrupted write" { replace_kernel staged pending reboot; }
@test "OS replacement: armed kernel and failed write at shutdown" { replace_kernel armed failed direct; }
@test "OS replacement: armed kernel and failed write after reboot" { replace_kernel armed failed reboot; }
@test "OS replacement: armed kernel and interrupted write" { replace_kernel armed pending reboot; }

@test "OS replacement: certificate rotation and invalid target preserve kernel permission" {
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  stage_run
  bash "$ACTIVATE_SCRIPT" --arm
  cp -a "$FIXTURE/state" "$FIXTURE/before"
  export RAUC_CURRENT_BOOTNAME=A RAUC_TARGET_SLOTS='1 2' RAUC_SLOT_CLASS_1=rootfs RAUC_SLOT_BOOTNAME_1=B
  export RAUC_SLOT_CLASS_2=certs RAUC_IMAGE_CLASS_2=certs
  bash "$ROOT/mkosi/platform/boot/rauc-pre-install"
  bash "$ROOT/mkosi/runtime/rauc/ceralive-post-install"
  export RAUC_IMAGE_CLASS_1=rootfs RAUC_META_CERALIVE_BOOT_STATE_VERSION=3
  export RAUC_SYSTEM_CONFIG=/dev/null RAUC_BUNDLE_MOUNT_POINT="$FIXTURE/tools"
  run env RAUC_SLOT_BOOTNAME_1=A bash "$ROOT/mkosi/platform/boot/rauc-pre-install"
  [ "$status" = 1 ]
  run env RAUC_CURRENT_BOOTNAME=B RAUC_SLOT_BOOTNAME_1=A bash "$ROOT/mkosi/platform/boot/rauc-pre-install"
  [ "$status" = 1 ]
  diff -r "$FIXTURE/before" "$FIXTURE/state"
}

@test "OS replacement: failed journal or directory flush stops before RAUC writes" {
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  stage_run
  bash "$ACTIVATE_SCRIPT" --arm
  cp "$FIXTURE/rauc.json" "$FIXTURE/original"
  export CUT_INSTALLED=2027-01-01T00:00:00Z
  local path
  for path in "$FIXTURE/state/kernel-state.json" "$FIXTURE/state"; do
    export FAIL_SYNC=$path
    run history_install complete
    [ "$status" = 1 ]
    cmp "$FIXTURE/original" "$FIXTURE/rauc.json"
  done
  unset FAIL_SYNC
  history_install complete
  bash "$ACTIVATE_SCRIPT" --arm
}

@test "bounded update histories preserve admission and boot continuity" {
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  cut_watch
  export -f reboot_slot
  python3 -I "$ROOT/tests/lib/update-histories.py"
}

@test "activation alone cannot retire an unresolved marker naming factory B" {
  source "$ROOT/tests/lib/update-cuts.sh"
  cut_fixture
  jq -c 'del(.slots[1]["rootfs.1"].slot_status.installed)' "$FIXTURE/rauc.json" >"$FIXTURE/new"
  mv "$FIXTURE/new" "$FIXTURE/rauc.json"
  printf '"B"\n' >"$FIXTURE/state/activation-armed"
  bash "$CERALIVE_SLOT_SYNC_LIB" check | jq -e '.would_refuse and .refuse_reason=="other-slot-pending-activation"'
  run cut_mirror
  [ "$status" = 75 ]
  run stage_run
  [ "$status" = 75 ]
  [ "$(<"$FIXTURE/state/activation-armed")" = '"B"' ]
  printf '"A"\n' >"$FIXTURE/state/activation-armed"
  bash "$CERALIVE_SLOT_SYNC_LIB" check | jq -e '(.would_refuse|not)'
  [ -f "$FIXTURE/state/activation-armed" ]
  cut_mirror
  [ ! -e "$FIXTURE/state/activation-armed" ]
}

@test "direct second OS switch remembers B but a different install time protects a reinstall" {
  os_selection 1
  cut_boot B
  cut_health
  cut_install
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  cut_boot A
  cut_health
  cut_mirror
  cut_install
  jq -c '.slots[1]["rootfs.1"].slot_status.installed.timestamp="2027-01-03T00:00:00Z"' \
    "$FIXTURE/rauc.json" >"$FIXTURE/new"
  mv "$FIXTURE/new" "$FIXTURE/rauc.json"
  run cut_mirror
  [ "$status" = 75 ]
  [[ "$output" == *other-slot-pending-activation* ]]
  run stage_run
  [ "$status" = 75 ]
  [[ "$output" == *other-slot-pending-activation* ]]
  bash "$ACTIVATE_SCRIPT" --arm
  bash "$ACTIVATE_SCRIPT" --now
  cut_boot B
}
