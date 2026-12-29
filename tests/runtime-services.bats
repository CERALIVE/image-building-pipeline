#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# runtime-services.bats — runtime service contracts — the deterministic hostname/mDNS
# identity allocator, the OTA-during-stream guard, USB-C source-role pinning,
# boot dead-weight masks, the fan curve, the fan kick-start, and status LEDs.
#
# Split out of the former tests/manifest.bats with the cases moved VERBATIM;
# the shared setup and every fixture helper live in manifest-helpers.bash.
#
# Run:  run-tests              (CI entrypoint)
#   or: bats tests/runtime-services.bats

load manifest-helpers

@test "hostname: real Avahi socket paths fit D-Bus even with a long TMPDIR" {
  local long_tmp="$BATS_TEST_TMPDIR/long-checkout-path-for-disk-backed-image-fixtures"
  local allocation
  mkdir -p "$long_tmp"
  allocation="$(awk '/^TMP=/ { print; found++ } END { if (found != 1) exit 1 }' \
    "$BATS_TEST_DIRNAME/real-avahi-hostname-contract.sh")"
  [ -n "$allocation" ]
  run env LC_ALL=C TMPDIR="$long_tmp" bash -euo pipefail -c '
    eval "$1"
    trap '\''rm -rf -- "$TMP"'\'' EXIT
    path="$TMP/concurrent/device-a/bus"
    printf "socket_path_bytes=%s path=%s\n" "${#path}" "$path"
    # libdbus rejects paths above 99 bytes, below the Linux sun_path limit.
    [[ "$TMP" = /* && -d "$TMP" && ${#path} -le 99 ]]
    [[ "$(stat -c %a "$TMP")" = 700 ]]
  ' bash "$allocation"
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
}

# Exercise the real harness and its extracted allocator without starting daemons
# or namespaces. Substitute the device commands and, for deadline tests, time.
run_real_avahi_stub_claim() (
  set -euo pipefail
  local root="$1" scenario="$2" clock_step="${3:-}" poll_interval=0
  # shellcheck source=tests/real-avahi-hostname-contract.sh
  source "$BATS_TEST_DIRNAME/real-avahi-hostname-contract.sh"
  mkdir -m 0700 "$root" "$root/run" "$root/state"
  install -m 0600 /dev/null "$root/device"
  cat >"$root/device" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" = -n ]]; then shift; fi
case "$1" in
  env)
    if [[ "${2:-}" = DBUS_SYSTEM_BUS_ADDRESS=* ]]; then
      exit 0
    fi
    if [[ "${2:-}" = -u ]]; then
      printf 'started\n' >"$REAL_DEVICE_ROOT/allocator-started"
      if [[ -s "$REAL_DEVICE_ROOT/clock.env" ]]; then
        export BASH_ENV="$REAL_DEVICE_ROOT/clock.env"
      fi
    fi
    exec "$@"
    ;;
  /usr/bin/ip) printf '2: eth0 inet 10.245.1.2/24\n'; exit 0 ;;
esac
case "${!#}" in
  monitor)
    [[ "$*" = *"member='StateChanged'"* && "$*" = *"member='NameOwnerChanged'"* ]]
    if [[ "$REAL_SCENARIO" != no-ack ]]; then
      printf 'Monitoring bus message stream.\n' >&2
    fi
    printf 'Member=StateChanged\nMember=NameOwnerChanged\n'
    ;;
  GetState)
    if (( $(<"$REAL_DEVICE_ROOT/probes") == 0 )); then
      printf 'i 2\n'
    elif [[ "$REAL_SCENARIO" = no-reply ]]; then
      exit 124
    elif (( $(<"$REAL_DEVICE_ROOT/probes") < 61 )); then
      printf 'i 1\n'
    else
      printf 'i 2\n'
    fi
    ;;
  GetHostName)
    [[ "$REAL_SCENARIO" != no-reply ]] || exit 124
    printf 's "ceralive"\n'
    ;;
  *) exit 2 ;;
esac
SH
  chmod 0700 "$root/device"
  local file
  for file in hostname hosts system-hostname calls machine-id allocator-started clock.env avahi.log dbus.log ceralive-set-hostname; do
    install -m 0600 /dev/null "$root/$file"
  done
  if [[ -n "$clock_step" ]]; then
    poll_interval=1
    # Turn Bash's SECONDS into a manual clock in the allocator shell only.
    # The first claim poll advances it; subsequent polls take no virtual time.
    printf 'unset BASH_ENV SECONDS\nSECONDS=0\nadvance=%s\n' "$clock_step" >"$root/clock.env"
    printf '%s\n' 'sleep() { SECONDS=$((SECONDS + advance)); advance=0; }' >>"$root/clock.env"
  fi
  printf '0123456789abcdef0123456789abcdef\n' >"$root/machine-id"
  printf 'avahi-tail-witness\n' >"$root/avahi.log"
  printf 'dbus-tail-witness\n' >"$root/dbus.log"
  extract_hostname_script >"$root/ceralive-set-hostname"
  write_device_wrappers "$root"
  local fixture_sudo="$root/device" fixture_busctl="$root/device"
  export REAL_DEVICE_ROOT="$root" REAL_SCENARIO="$scenario"
  if [[ "$scenario" == no-observer ]]; then
    prepare_allocator "$root"
    REAL_POLL_INTERVAL=0 REAL_MACHINE_ID_FILE="$root/machine-id" \
      run_allocator "$root" stub a
    return $?
  fi
  observe_allocator "$root" a || return 1
  REAL_POLL_INTERVAL="$poll_interval" REAL_MACHINE_ID_FILE="$root/machine-id" \
    run_allocator "$root" stub a &
  collect_allocator "$root" a "$!"
)

@test "hostname: real Avahi fixture refuses to launch without acknowledgement" {
  local root="$BATS_TEST_TMPDIR/no-ack"
  run run_real_avahi_stub_claim "$root" no-ack
  printf '%s\n' "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AVAHI_OBSERVER_ERROR device=a reason=subscription-not-acknowledged"* ]]
  [[ ! -s "$root/allocator-started" && ! -e "$root/state/host_index" ]]
}

@test "hostname: real Avahi fixture rejects an allocator launched without an observer" {
  local root="$BATS_TEST_TMPDIR/no-observer"
  run run_real_avahi_stub_claim "$root" no-observer
  printf '%s\n' "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == "AVAHI_ALLOCATION_ERROR device=a reason=observer-not-ready-at-launch" ]]
  [[ -f "$root/allocator-started" && ! -s "$root/allocator-started" ]]
  [ ! -e "$root/state/host_index" ]
}

@test "hostname: real Avahi fixture can finish a claim after probe 60" {
  local root="$BATS_TEST_TMPDIR/delayed-claim"
  run run_real_avahi_stub_claim "$root" delayed
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  [ "$(<"$root/state/host_index")" = 1 ]
  [ "$(<"$root/hostname")" = ceralive ]
}

@test "hostname: real Avahi fixture preserves failure and reports bounded claim diagnostics" {
  local root="$BATS_TEST_TMPDIR/no-reply"
  run run_real_avahi_stub_claim "$root" no-reply
  printf '%s\n' "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ceralive-set-hostname: could not establish Avahi ownership of ceralive.local within the bounded wait"* ]]
  [[ "$output" =~ AVAHI_SET_HOSTNAME\ device=a\ at=[0-9]+\.[0-9]+\ name=ceralive\ rc=0 ]]
  [[ "$output" == *"AVAHI_FINAL device=a probes=120 state=unavailable name=unavailable"* ]]
  [[ "$output" == *"AVAHI_OBSERVER device=a subscribed=1"* ]]
  [[ "$output" == *"Member=StateChanged"* && "$output" == *"Member=NameOwnerChanged"* ]]
  [[ "$output" == *"AVAHI_LOG device=a source=avahi.log"* && "$output" == *"avahi-tail-witness"* ]]
  [[ "$output" == *"AVAHI_LOG device=a source=dbus.log"* && "$output" == *"dbus-tail-witness"* ]]
  [ ! -e "$root/state/host_index" ]
}

@test "hostname: real Avahi fixture can claim at 119 virtual seconds" {
  local root="$BATS_TEST_TMPDIR/before-deadline"
  run run_real_avahi_stub_claim "$root" delayed 119
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  [ "$(<"$root/state/host_index")" = 1 ]
}

@test "hostname: real Avahi fixture stops claiming at 120 virtual seconds" {
  local root="$BATS_TEST_TMPDIR/at-deadline"
  run run_real_avahi_stub_claim "$root" delayed 120
  printf '%s\n' "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not establish Avahi ownership of ceralive.local within the bounded wait"* ]]
  [[ "$output" == *"AVAHI_FINAL device=a probes=1 "* ]]
  [ ! -e "$root/state/host_index" ]
}

@test "hostname: no collision commits and publishes ceralive" {
  local root="$BATS_TEST_TMPDIR/no-collision"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"hostnamectl set-hostname ceralive"* ]]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"hostname-file=ceralive"* ]]
  [[ "$output" == *"hosts=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  printf '%s\n' "$output"
}

# Real Rock 5B+ regression (2026-07-19, empirically reproduced against live
# avahi): the baked /etc/hostname=ceralive makes avahi already publish ceralive,
# so avahi-set-host-name ceralive returns AVAHI_ERR_NO_CHANGE (exit 1). The old
# claim treated that as a lost claim and died, cascading DEPEND failures across
# the whole appliance. The fix accepts "already own it" as success.
@test "hostname: avahi already owns the baked name (NO_CHANGE) is accepted as success" {
  local root="$BATS_TEST_TMPDIR/preowned"
  make_hostname_fixture "$root"
  printf 'ceralive\n' >"$root/avahi/published"
  run run_hostname_script "$root" "" preowned
  [ "$status" -eq 0 ]
  [[ "$output" == *"avahi-set-host-name ceralive"* ]]
  [[ "$output" == *"hostnamectl set-hostname ceralive"* ]]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"hosts=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  [[ "$output" != *"avahi-set-host-name ceralive2"* ]]
  printf '%s\n' "$output"
}

# wait_for_avahi_ready must poll GetState until the daemon is query-ready rather
# than issue the first claim into a cold daemon. slow-ready reports not-ready
# (state 0) for the first two GetState calls, then RUNNING.
@test "hostname: allocation waits for avahi to become query-ready" {
  local root="$BATS_TEST_TMPDIR/slow-ready"
  make_hostname_fixture "$root"
  run run_hostname_script "$root" "" slow-ready
  [ "$status" -eq 0 ]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  [ "$(cat "$root/avahi/state-poll-count")" -ge 3 ]
  printf '%s\n' "$output"
}

@test "hostname: occupied ceralive commits and publishes ceralive2" {
  local root="$BATS_TEST_TMPDIR/one-collision"
  make_hostname_fixture "$root"
  run run_hostname_script "$root" "ceralive"
  [ "$status" -eq 0 ]
  [[ "$output" == *"hostnamectl set-hostname ceralive2"* ]]
  [[ "$output" == *"index=2"* ]]
  [[ "$output" == *"system-hostname=ceralive2"* ]]
  [[ "$output" == *"hostname-file=ceralive2"* ]]
  [[ "$output" == *"hosts=ceralive2"* ]]
  [[ "$output" == *"published=ceralive2"* ]]
  [[ "$output" != *"system-hostname=ceralive-2"* ]]
  printf '%s\n' "$output"
}

@test "hostname: occupied ceralive and ceralive2 commit and publish ceralive3" {
  local root="$BATS_TEST_TMPDIR/two-collisions"
  make_hostname_fixture "$root"
  run run_hostname_script "$root" "ceralive,ceralive2"
  [ "$status" -eq 0 ]
  [[ "$output" == *"hostnamectl set-hostname ceralive3"* ]]
  [[ "$output" == *"index=3"* ]]
  [[ "$output" == *"system-hostname=ceralive3"* ]]
  [[ "$output" == *"hostname-file=ceralive3"* ]]
  [[ "$output" == *"published=ceralive3"* ]]
  printf '%s\n' "$output"
}

@test "hostname: concurrent first boots establish distinct deterministic names" {
  local root_a="$BATS_TEST_TMPDIR/concurrent-a"
  local root_b="$BATS_TEST_TMPDIR/concurrent-b"
  local shared="$BATS_TEST_TMPDIR/concurrent-shared"
  run run_concurrent_hostname_scripts "$root_a" "$root_b" "$shared"
  [ "$status" -eq 0 ]
  [[ "$output" == *"overlap-observed=1"* ]]
  local concurrent_output="$output"
  run bash -c "printf '%s\n' \"\$(cat '$root_a/system-hostname')\" \"\$(cat '$root_b/system-hostname')\" | sort | paste -sd,"
  [ "$status" -eq 0 ]
  [ "$output" = "ceralive,ceralive2" ]
  [ "$(cat "$root_a/system-hostname")" = "$(cat "$root_a/hostname")" ]
  [ "$(cat "$root_a/hostname")" = "$(cat "$root_a/avahi/published")" ]
  [ "$(cat "$root_b/system-hostname")" = "$(cat "$root_b/hostname")" ]
  [ "$(cat "$root_b/hostname")" = "$(cat "$root_b/avahi/published")" ]
  printf '%s\n' "$concurrent_output"
}

@test "hostname: symmetric Avahi renames retry the unowned lower candidate" {
  local root_a="$BATS_TEST_TMPDIR/symmetric-gap-a"
  local root_b="$BATS_TEST_TMPDIR/symmetric-gap-b"
  local shared="$BATS_TEST_TMPDIR/symmetric-gap-shared"
  run run_concurrent_hostname_scripts "$root_a" "$root_b" "$shared" symmetric-gap
  [ "$status" -eq 0 ]
  [[ "$output" == *"overlap-observed=1"* ]]
  [[ "$output" == *"has no stable owner; retrying the same deterministic candidate"* ]]
  local race_output="$output"
  run bash -c "printf '%s\n' \"\$(cat '$root_a/system-hostname')\" \"\$(cat '$root_b/system-hostname')\" | sort | paste -sd,"
  [ "$status" -eq 0 ]
  [ "$output" = "ceralive,ceralive2" ]
  [ "$(cat "$root_a/system-hostname")" = "$(cat "$root_a/avahi/published")" ]
  [ "$(cat "$root_b/system-hostname")" = "$(cat "$root_b/avahi/published")" ]
  printf '%s\n' "$race_output"
}

@test "hostname: stale Avahi snapshot is retried without skipping ceralive" {
  local root="$BATS_TEST_TMPDIR/stale-probe"
  make_hostname_fixture "$root"
  run run_hostname_script "$root" "" stale
  [ "$status" -eq 0 ]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"hostname-file=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  [[ "$output" == *"get-name-count=3"* ]]
  printf '%s\n' "$output"
}

@test "hostname: malformed Avahi snapshots fail closed without persisting identity" {
  local root="$BATS_TEST_TMPDIR/malformed-probe"
  make_hostname_fixture "$root"
  CERALIVE_HOSTNAME_MAX_WAIT=4 run run_hostname_script "$root" "" malformed
  [ "$status" -ne 0 ]
  [[ "$output" == *"index=<missing>"* ]]
  [[ "$output" == *"system-hostname=<missing>"* ]]
  [[ "$output" == *"hostname-file=<missing>"* ]]
  printf '%s\n' "$output"
}

@test "hostname: Avahi automatic hyphen rename advances to deterministic next candidate" {
  local root="$BATS_TEST_TMPDIR/avahi-rename"
  make_hostname_fixture "$root"
  run run_hostname_script "$root" "" rename
  [ "$status" -eq 0 ]
  [[ "$output" == *"avahi-set-host-name ceralive"* ]]
  [[ "$output" == *"avahi-set-host-name ceralive2"* ]]
  [[ "$output" == *"index=2"* ]]
  [[ "$output" == *"system-hostname=ceralive2"* ]]
  [[ "$output" == *"hostname-file=ceralive2"* ]]
  [[ "$output" == *"published=ceralive2"* ]]
  [[ "$output" != *"system-hostname=ceralive-2"* ]]
  printf '%s\n' "$output"
}

@test "hostname: restart reapplies persisted identity to system and Avahi" {
  local root="$BATS_TEST_TMPDIR/restart"
  make_hostname_fixture "$root"
  mkdir -p "$root/data"
  ln -s "$root/data/host_index" "$root/state/host_index"
  ln -s "$root/data/hostname.lock" "$root/state/hostname.lock"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [ -L "$root/state/host_index" ]
  [ -L "$root/state/hostname.lock" ]
  [ ! -e "$root/data/hostname.lock" ]
  [ -f "$root/run/hostname.lock" ]
  [ "$(cat "$root/data/host_index")" = 1 ]
  local first_boot_output="$output"

  printf 'factory-seed\n' >"$root/hostname"
  printf 'factory-seed\n' >"$root/system-hostname"
  rm -f "$root/avahi/published" "$root/avahi/get-name-count" "$root/calls"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"hostnamectl set-hostname ceralive"* ]]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"hostname-file=ceralive"* ]]
  [[ "$output" == *"hosts=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  printf '%s\n--- restart ---\n%s\n' "$first_boot_output" "$output"
}

@test "hostname: stale persisted lock symlink is ignored without clobbering its target" {
  local root="$BATS_TEST_TMPDIR/stale-lock-symlink"
  make_hostname_fixture "$root"
  printf 'do-not-clobber\n' >"$root/victim"
  ln -s "$root/victim" "$root/state/hostname.lock"

  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [ "$(cat "$root/victim")" = do-not-clobber ]
  [ -L "$root/state/hostname.lock" ]
  [ -f "$root/run/hostname.lock" ]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  printf '%s\n' "$output"
}

@test "hostname: identity files are synced before the persisted claim completes" {
  local root="$BATS_TEST_TMPDIR/durable-identity"
  make_hostname_fixture "$root"

  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^sync -f ' "$root/calls")" -eq 9 ]
  grep -Fq "sync -f $root/hostname" "$root/calls"
  grep -Fq "sync -f $root/hosts" "$root/calls"
  grep -Fq "sync -f $root/state/host_index" "$root/calls"
  [ "$(tail -n 1 "$root/calls")" = "sync -f $root/state" ]
  printf '%s\n' "$output"
}

@test "hostname: interrupted commit leaves no identity and restart converges" {
  local root="$BATS_TEST_TMPDIR/interrupted-commit"
  make_hostname_fixture "$root"
  run run_hostname_script "$root" "" normal device "$root/shared" interrupt
  [ "$status" -ne 0 ]
  [[ "$output" == *"index=<missing>"* ]]
  [[ "$output" == *"system-hostname=<missing>"* ]]
  [[ "$output" == *"hostname-file=<missing>"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  [ -f "$root/run/hostname.lock" ]
  local interrupted_output="$output"

  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"hostname-file=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  printf '%s\n--- recovered ---\n%s\n' "$interrupted_output" "$output"
}

@test "hostname: claim tooling and identity consumer ordering ship together" {
  local hostname_unit
  run bash -c "sed 's/#.*//' '$PIPELINE_DIR/manifests/packages/shared.list' | awk 'NF { print \$1 }' | grep -Fx avahi-utils"
  [ "$status" -eq 0 ]
  hostname_unit="$(extract_hostname_unit)"
  grep -Fq 'Requires=ceralive-migrate-data.service' "$POSTINST_LIB"
  grep -Fq 'RequiresMountsFor=/data' "$POSTINST_LIB"
  [[ "$hostname_unit" == *'ExecStartPost=/usr/bin/systemctl --no-block start ceralive.service'* ]]
  [[ "$hostname_unit" == *'ExecStartPost=/usr/bin/systemctl --no-block restart ceralive-tls-firstboot.service nginx.service ceralive-hawkbit-provision.service ceralive-healthcheck.service'* ]]
  [[ "$hostname_unit" == *'RemainAfterExit=yes'* ]]
  [[ "$hostname_unit" != *'OnSuccess='* ]]
  grep -Fq 'ceralive-hostname-reconcile.service' "$POSTINST_LIB"
  grep -Fq 'ExecStart=/usr/local/sbin/ceralive-set-hostname reconcile' "$POSTINST_LIB"
  grep -Fq 'ceralive-hostname-reconcile.timer' "$POSTINST_LIB"
  grep -Fq 'OnUnitActiveSec=30s' "$POSTINST_LIB"
  grep -Fq 'Unit=ceralive-hostname-reconcile.service' "$POSTINST_LIB"
  grep -Fq 'RuntimeDirectory=ceralive-hostname' "$POSTINST_LIB"
  # Startup must wait for the network manager daemon, never for a usable uplink.
  # The hostname allocator owns offline deferral; a structural wait-online gate
  # would turn normal no-uplink boot into a failed system state.
  grep -Fq 'After=systemd-machine-id-commit.service ceralive-migrate-data.service NetworkManager.service avahi-daemon.service' "$POSTINST_LIB"
  grep -Fq 'Wants=NetworkManager.service avahi-daemon.service' "$POSTINST_LIB"
  [[ "$hostname_unit" == *'After='*'NetworkManager.service'*'avahi-daemon.service'* ]]
  [[ "$hostname_unit" == *'Wants=NetworkManager.service avahi-daemon.service'* ]]
  [[ "$hostname_unit" != *'network-online.target'* ]]
  # Graceful degradation: appliance consumers Wants= (not Requires=) the hostname
  # claim, so a failed claim boots on the baked default instead of cascading
  # DEPEND failures across ceralive.service/nginx/tls/hawkbit. Only the reconcile
  # retry service keeps a hard Requires= (its failure is harmless, timer refires).
  grep -Fq 'Wants=ceralive-hostname.service' "$POSTINST_LIB"
  grep -Fq 'Wants=ceralive-hostname.service' "$PIPELINE_DIR/mkosi/runtime/ceralive-tls-firstboot.service"
  run ! grep -Fq 'Requires=ceralive-hostname.service' "$PIPELINE_DIR/mkosi/runtime/ceralive-tls-firstboot.service"
  grep -Fq 'Requires=ceralive-hostname.service' "$POSTINST_LIB"
  grep -Fq 'x509 -in "$cert" -noout -checkhost "$FQDN"' "$PIPELINE_DIR/mkosi/runtime/ceralive-tls-firstboot.sh"
  run ! grep -Fq 'HOSTNAME_STAMP=' "$PIPELINE_DIR/mkosi/runtime/ceralive-tls-firstboot.sh"
  grep -Fq 'After=ceralive-migrate-data.service ceralive-hostname.service NetworkManager.service' \
    "$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  grep -Fq 'Wants=NetworkManager.service ceralive-hostname.service' \
    "$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  run ! grep -Fq 'Requires=ceralive-hostname.service' "$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"

  grep -Fq 'After=ceralive.service NetworkManager.service' \
    "$PIPELINE_DIR/mkosi/runtime/ceralive-healthcheck.service"
  grep -Fq 'Wants=NetworkManager.service' \
    "$PIPELINE_DIR/mkosi/runtime/ceralive-healthcheck.service"
  grep -Fq 'After=ceralive-hawkbit-provision.service NetworkManager.service' \
    "$PIPELINE_DIR/mkosi/runtime/hawkbit-updater/rauc-hawkbit-updater.service"
  grep -Fq 'Wants=NetworkManager.service ceralive-hawkbit-provision.service' \
    "$PIPELINE_DIR/mkosi/runtime/hawkbit-updater/rauc-hawkbit-updater.service"
  run ! grep -R -F 'network-online.target' \
    "$PIPELINE_DIR/mkosi/runtime/ceralive-healthcheck.service" \
    "$PIPELINE_DIR/mkosi/runtime/hawkbit-updater/rauc-hawkbit-updater.service"
}

@test "hostname: aligned reconciliation is a no-op" {
  local root="$BATS_TEST_TMPDIR/reconcile-aligned"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]

  : >"$root/calls"
  run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"identity already aligned at ceralive.local"* ]]
  [[ "$output" != *"avahi-set-host-name"* ]]
  [[ "$output" != *"systemctl --no-block restart"* ]]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  printf '%s\n' "$output"
}

@test "hostname: late Avahi rename advances identity and restarts every consumer" {
  local root="$BATS_TEST_TMPDIR/reconcile-conflict"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]

  printf 'ceralive-2\n' >"$root/avahi/published"
  printf '2\n' >"$root/avahi/state"
  : >"$root/calls"
  run run_hostname_script "$root" "" rename device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"publication diverged"* ]]
  [[ "$output" == *"index=2"* ]]
  [[ "$output" == *"system-hostname=ceralive2"* ]]
  [[ "$output" == *"hostname-file=ceralive2"* ]]
  [[ "$output" == *"hosts=ceralive2"* ]]
  [[ "$output" == *"published=ceralive2"* ]]
  [[ "$output" == *"systemctl --no-block restart ceralive-tls-firstboot.service nginx.service ceralive.service ceralive-hawkbit-provision.service ceralive-healthcheck.service"* ]]
  [[ "$output" != *"system-hostname=ceralive-2"* ]]
  printf '%s\n' "$output"
}

@test "hostname: registering publication defers reconciliation without churn" {
  local root="$BATS_TEST_TMPDIR/reconcile-registering"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]

  printf '1\n' >"$root/avahi/state"
  : >"$root/calls"
  run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"publication is still registering; deferring"* ]]
  [[ "$output" != *"avahi-set-host-name"* ]]
  [[ "$output" != *"systemctl --no-block restart"* ]]
  [[ "$output" == *"index=1"* ]]
  printf '%s\n' "$output"
}

@test "hostname: malformed reconciliation probe fails closed without mutation" {
  local root="$BATS_TEST_TMPDIR/reconcile-malformed"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]

  : >"$root/calls"
  run run_hostname_script "$root" "" malformed device "$root/shared" normal reconcile
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot read a strict Avahi publication snapshot"* ]]
  [[ "$output" != *"avahi-set-host-name"* ]]
  [[ "$output" != *"systemctl --no-block restart"* ]]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"hostname-file=ceralive"* ]]
  printf '%s\n' "$output"
}

@test "hostname: interrupted consumer requeue is retried without reallocating" {
  local root="$BATS_TEST_TMPDIR/reconcile-requeue-interruption"
  make_hostname_fixture "$root"
  mkdir -p "$root/data"
  ln -s "$root/data/hostname_consumers_pending" "$root/state/hostname_consumers_pending"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]

  printf 'ceralive-2\n' >"$root/avahi/published"
  printf '2\n' >"$root/avahi/state"
  : >"$root/calls"
  HOSTNAME_SYSTEMCTL_SCENARIO=fail run run_hostname_script \
    "$root" "" rename device "$root/shared" normal reconcile
  [ "$status" -ne 0 ]
  [ -e "$root/state/hostname_consumers_pending" ]
  [ -L "$root/state/hostname_consumers_pending" ]
  [ -e "$root/data/hostname_consumers_pending" ]
  [[ "$output" == *"failed to requeue identity consumers"* ]]
  [[ "$output" == *"index=2"* ]]
  [[ "$output" == *"system-hostname=ceralive2"* ]]
  [[ "$output" == *"published=ceralive2"* ]]

  : >"$root/calls"
  run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [ ! -e "$root/state/hostname_consumers_pending" ]
  [ -L "$root/state/hostname_consumers_pending" ]
  [ ! -e "$root/data/hostname_consumers_pending" ]
  [[ "$output" == *"completed pending consumer restart for ceralive2.local"* ]]
  [[ "$output" == *"identity already aligned at ceralive2.local"* ]]
  [[ "$output" != *"avahi-set-host-name"* ]]
  [[ "$output" == *"systemctl --no-block restart ceralive-tls-firstboot.service nginx.service ceralive.service ceralive-hawkbit-provision.service ceralive-healthcheck.service"* ]]
  printf '%s\n' "$output"
}

@test "hostname: TLS certificate follows the committed identity and stays stable" {
  local tls_script="$PIPELINE_DIR/mkosi/runtime/ceralive-tls-firstboot.sh"
  local root="$BATS_TEST_TMPDIR/tls-hostname"
  local bin="$root/bin"
  local cert="$root/state/ceralive.crt"
  local key="$root/state/ceralive.key"
  mkdir -p "$bin"

  grep -Fq 'CERALIVE_TLS_STATE_DIR' "$tls_script"
  cat >"$bin/hostname" <<'SH'
#!/usr/bin/env bash
cat "$TLS_TEST_HOSTNAME_FILE"
SH
  cat >"$bin/ip" <<'SH'
#!/usr/bin/env bash
printf '2: eth0    inet 192.0.2.20/24 brd 192.0.2.255 scope global eth0\n'
SH
  chmod +x "$bin/hostname" "$bin/ip"

  printf 'ceralive\n' >"$root/runtime-hostname"
  TLS_TEST_HOSTNAME_FILE="$root/runtime-hostname" \
    CERALIVE_TLS_STATE_DIR="$root/state" HOSTNAME_BIN="$bin/hostname" IP_BIN="$bin/ip" \
    run bash "$tls_script"
  [ "$status" -eq 0 ]
  [ -s "$cert" ]
  [ -s "$key" ]
  local first_fingerprint
  first_fingerprint="$(openssl x509 -in "$cert" -noout -fingerprint -sha256)"
  [[ "$(openssl x509 -in "$cert" -noout -checkhost ceralive.local 2>/dev/null)" == *"does match certificate"* ]]

  TLS_TEST_HOSTNAME_FILE="$root/runtime-hostname" \
    CERALIVE_TLS_STATE_DIR="$root/state" HOSTNAME_BIN="$bin/hostname" IP_BIN="$bin/ip" \
    run bash "$tls_script"
  [ "$status" -eq 0 ]
  [ "$(openssl x509 -in "$cert" -noout -fingerprint -sha256)" = "$first_fingerprint" ]

  printf 'ceralive2\n' >"$root/runtime-hostname"
  TLS_TEST_HOSTNAME_FILE="$root/runtime-hostname" \
    CERALIVE_TLS_STATE_DIR="$root/state" HOSTNAME_BIN="$bin/hostname" IP_BIN="$bin/ip" \
    run bash "$tls_script"
  [ "$status" -eq 0 ]
  [ "$(openssl x509 -in "$cert" -noout -fingerprint -sha256)" != "$first_fingerprint" ]
  [[ "$(openssl x509 -in "$cert" -noout -checkhost ceralive2.local 2>/dev/null)" == *"does match certificate"* ]]
  [[ "$(openssl x509 -in "$cert" -noout -checkhost ceralive.local 2>/dev/null)" != *"does match certificate"* ]]
  [ "$(openssl x509 -in "$cert" -pubkey -noout | openssl pkey -pubin -outform DER | sha256sum | awk '{print $1}')" = \
    "$(openssl pkey -in "$key" -pubout -outform DER | sha256sum | awk '{print $1}')" ]
  printf 'first=%s\nsecond=%s\n' "$first_fingerprint" \
    "$(openssl x509 -in "$cert" -noout -fingerprint -sha256)"
}

@test "dev-sync: target selection is explicit when deterministic names can collide" {
  local missing="$BATS_TEST_TMPDIR/no-dev-sync-config.yaml"
  run env -u DEV_SYNC_TARGET_HOST -u DEV_SYNC_TARGET_IP \
    DEV_SYNC_CONFIG="$missing" DRY_RUN=1 bash "$PIPELINE_DIR/lib/dev-sync/transport.sh" resolve
  [ "$status" -ne 0 ]
  [[ "$output" == *"neither DEV_SYNC_TARGET_HOST nor DEV_SYNC_TARGET_IP is set"* ]]
  [[ "$output" != *"ceralive.local"* ]]
  printf '%s\n' "$output"
}

@test "hostname: valid-looking D-Bus output with trailing data fails closed" {
  local scenario root
  for scenario in misleading-state misleading-name; do
    root="$BATS_TEST_TMPDIR/$scenario"
    make_hostname_fixture "$root"
    CERALIVE_HOSTNAME_MAX_WAIT=4 run run_hostname_script "$root" "" "$scenario"
    [ "$status" -ne 0 ]
    [[ "$output" == *"index=<missing>"* ]]
    [[ "$output" == *"system-hostname=<missing>"* ]]
    [[ "$output" == *"hostname-file=<missing>"* ]]
    printf 'scenario=%s\n%s\n' "$scenario" "$output"
  done
}

@test "hostname: multiline D-Bus output fails closed without persisting identity" {
  local scenario root
  for scenario in multiline-state multiline-name; do
    root="$BATS_TEST_TMPDIR/$scenario"
    make_hostname_fixture "$root"
    CERALIVE_HOSTNAME_MAX_WAIT=4 run run_hostname_script "$root" "" "$scenario"
    [ "$status" -ne 0 ]
    [[ "$output" == *"index=<missing>"* ]]
    [[ "$output" == *"hostname-file=<missing>"* ]]
    printf 'scenario=%s\n%s\n' "$scenario" "$output"
  done
}

write_hostname_portal_marker() {
  local root="$1" marker_boot="$2" iface="$3" gateway="$4"
  printf '%s\n' \
    'ssid=CeraLive-Setup-test' "gateway=$gateway" "iface=$iface" 'ifindex=4' \
    'perm_mac=02:00:00:00:00:04' "boot_id=$marker_boot" \
    'ap_uuid=cab9512b-8c6a-4ed9-9ffe-0e7012d1f28a' 'con=ceralive-ap' \
    'user_con=ceralive-wifi' 'pending_name=' 'pending_uuid=' >"$root/portal-active"
}

@test "hostname: the current boot's selected AP pair alone is not publishable" {
  local root="$BATS_TEST_TMPDIR/setup-ap-only"
  local boot=11345553-0976-4a3d-98a4-d97731060018
  make_hostname_fixture "$root"
  printf '%s\n' "$boot" >"$root/boot-id"
  write_hostname_portal_marker "$root" "$boot" wlu-test 192.0.2.10

  HOSTNAME_LOCAL_IP=192.0.2.10 HOSTNAME_LOCAL_IFACE=wlu-test run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"persisted provisional identity ceralive.local"* ]]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"hostname-file=ceralive"* ]]
  [[ "$output" == *"published=<missing>"* ]]
  [[ "$output" != *"avahi-set-host-name"* ]]
  printf '%s\n' "$output"
}

@test "hostname: stale, absent or malformed markers do not exclude a LAN address" {
  local case root boot=11345553-0976-4a3d-98a4-d97731060018
  for case in stale absent malformed; do
    root="$BATS_TEST_TMPDIR/$case"
    make_hostname_fixture "$root"
    printf '%s\n' "$boot" >"$root/boot-id"
    case "$case" in
      stale)
        write_hostname_portal_marker "$root" 21345553-0976-4a3d-98a4-d97731060018 wlan0 192.168.42.1
        ;;
      malformed)
        write_hostname_portal_marker "$root" "$boot" wlan0 192.168.42.1
        printf 'iface=$(touch -- "%s/executed"; printf wlan0)\n' "$root" >>"$root/portal-active"
        ;;
    esac

    HOSTNAME_LOCAL_IP=192.168.42.1 HOSTNAME_LOCAL_IFACE=wlan0 run run_hostname_script "$root"
    printf 'marker=%s\n%s\n' "$case" "$output"
    [ "$status" -eq 0 ]
    [ "$( <"$root/avahi/published")" = ceralive ]
    [ ! -e "$root/executed" ]
  done
}

@test "hostname: a current AP marker excludes neither the same gateway on another iface nor another address on the AP iface" {
  local root boot=11345553-0976-4a3d-98a4-d97731060018 iface address
  for iface in eth0 wlu-test; do
    root="$BATS_TEST_TMPDIR/$iface"
    make_hostname_fixture "$root"
    printf '%s\n' "$boot" >"$root/boot-id"
    write_hostname_portal_marker "$root" "$boot" wlu-test 192.0.2.10
    address=192.0.2.10
    [[ "$iface" != wlu-test ]] || address=192.0.2.11

    HOSTNAME_LOCAL_IP="$address" HOSTNAME_LOCAL_IFACE="$iface" run run_hostname_script "$root"
    printf 'iface=%s address=%s\n%s\n' "$iface" "$address" "$output"
    [ "$status" -eq 0 ]
    [ "$( <"$root/avahi/published")" = ceralive ]
  done
}

@test "hostname: fresh offline allocation persists a reusable provisional identity" {
  local root="$BATS_TEST_TMPDIR/fresh-offline"
  make_hostname_fixture "$root"

  HOSTNAME_IP_SCENARIO=offline run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"persisted provisional identity ceralive.local"* ]]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"hostname-file=ceralive"* ]]
  [[ "$output" == *"hosts=ceralive"* ]]
  [[ "$output" == *"published=<missing>"* ]]

  printf 'factory-seed\n' >"$root/avahi/published"
  : >"$root/calls"
  run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"reconciled and established ceralive.local"* ]]
  [[ "$output" == *"index=1"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  [[ "$output" != *"avahi-set-host-name ceralive2"* ]]
  printf '%s\n' "$output"
}

@test "hostname: same-subnet non-AP LAN address remains publishable" {
  local root="$BATS_TEST_TMPDIR/same-subnet-lan"
  make_hostname_fixture "$root"
  HOSTNAME_LOCAL_IP=192.168.42.50 HOSTNAME_LOCAL_IFACE=eth0 run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  printf '%s\n' "$output"
}

@test "hostname: Ethernet IPv4 link-local remains a publishable collision domain" {
  local root="$BATS_TEST_TMPDIR/ethernet-link-local"
  make_hostname_fixture "$root"
  HOSTNAME_LOCAL_IP=169.254.50.2 HOSTNAME_LOCAL_IFACE=eth0 run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"system-hostname=ceralive"* ]]
  [[ "$output" == *"published=ceralive"* ]]
  printf '%s\n' "$output"
}

@test "hostname: malformed persisted index fails closed without reinterpretation" {
  local root="$BATS_TEST_TMPDIR/malformed-index"
  make_hostname_fixture "$root"
  printf '2stale\n' >"$root/state/host_index"
  run run_hostname_script "$root"
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid persisted hostname index"* ]]
  [[ "$output" == *"index=2stale"* ]]
  [[ "$output" == *"system-hostname=<missing>"* ]]
  [[ "$output" == *"hostname-file=<missing>"* ]]
  [[ "$output" == *"published=<missing>"* ]]
  printf '%s\n' "$output"
}

@test "hawkbit enrollment: an offline token endpoint exits successfully and leaves a retry pending" {
  local canonical="$PIPELINE_DIR/mkosi/runtime/hawkbit-updater/provision-token.sh"
  local inline="$BATS_TEST_TMPDIR/ceralive-hawkbit-provision-inline"
  awk '
    /cat >\/usr\/local\/sbin\/ceralive-hawkbit-provision <<'\''HBPROV'\''/ { f=1; next }
    f && /^HBPROV$/ { exit }
    f { print }
  ' "$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot" >"$inline"
  chmod +x "$inline"

  local script label root
  for script in "$canonical" "$inline"; do
    label="$(basename "$script")"
    root="$BATS_TEST_TMPDIR/hawkbit-$label"
    mkdir -p "$root/bin" "$root/data" "$root/etc" "$root/apt-credentials" "$root/legacy-certs"
    printf 'package cert\n' >"$root/apt-credentials/client.crt"
    printf 'package key\n' >"$root/apt-credentials/client.key"
    printf 'legacy cert\n' >"$root/legacy-certs/client.crt"
    printf 'legacy key\n' >"$root/legacy-certs/client.key"
    cat >"$root/enroll.conf" <<'EOF'
HAWKBIT_SERVER=hawkbit.example:8080
HAWKBIT_PROVISION_URL=https://provision.example/token
HAWKBIT_TARGET_NAME=test-device
EOF
    cat >"$root/template.conf" <<'EOF'
[client]
hawkbit_server=@HAWKBIT_SERVER@
@HAWKBIT_AUTH_LINE@
target_name=@HAWKBIT_TARGET_NAME@
ssl=@HAWKBIT_SSL@
ssl_verify=@HAWKBIT_SSL_VERIFY@
tenant_id=@HAWKBIT_TENANT@
[device]
compatible=@COMPATIBLE@
EOF
    printf '[system]\ncompatible=ceralive-test\n' >"$root/system.conf"
    cat >"$root/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${HAWKBIT_CURL_ARGS_LOG}"
case "${HAWKBIT_CURL_MODE:-offline}" in
  online) printf 'device-token\n' ;;
  empty) exit 0 ;;
  *) exit 7 ;;
esac
EOF
    chmod +x "$root/bin/curl"
    local cert_args="$root/curl-args.log"

    run env PATH="$root/bin:$PATH" HAWKBIT_CURL_MODE=offline HAWKBIT_CURL_ARGS_LOG="$cert_args" \
      CERALIVE_APT_CREDENTIALS_DIR="$root/apt-credentials" CERALIVE_APT_LEGACY_CERTS_DIR="$root/legacy-certs" \
      CERALIVE_HAWKBIT_ENROLL_CONF="$root/enroll.conf" \
      CERALIVE_HAWKBIT_TOKEN_FILE="$root/data/token" \
      CERALIVE_HAWKBIT_TEMPLATE="$root/template.conf" \
      CERALIVE_HAWKBIT_EFFECTIVE="$root/data/effective.conf" \
      CERALIVE_HAWKBIT_PENDING="$root/data/provision.pending" \
      CERALIVE_RAUC_SYSTEM_CONF="$root/system.conf" \
      bash "$script"
    [ "$status" -eq 0 ]
    [[ "$output" == *"retry pending"* ]]
    [ -f "$root/data/provision.pending" ]
    [ "$(stat -c '%a' "$root/data/provision.pending")" = 600 ]
    [ ! -e "$root/data/token" ]
    [ ! -e "$root/data/effective.conf" ]

    run env PATH="$root/bin:$PATH" HAWKBIT_CURL_MODE=online HAWKBIT_CURL_ARGS_LOG="$cert_args" \
      CERALIVE_APT_CREDENTIALS_DIR="$root/apt-credentials" CERALIVE_APT_LEGACY_CERTS_DIR="$root/legacy-certs" \
      CERALIVE_HAWKBIT_ENROLL_CONF="$root/enroll.conf" \
      CERALIVE_HAWKBIT_TOKEN_FILE="$root/data/token" \
      CERALIVE_HAWKBIT_TEMPLATE="$root/template.conf" \
      CERALIVE_HAWKBIT_EFFECTIVE="$root/data/effective.conf" \
      CERALIVE_HAWKBIT_PENDING="$root/data/provision.pending" \
      CERALIVE_RAUC_SYSTEM_CONF="$root/system.conf" \
      bash "$script"
    [ "$status" -eq 0 ]
    [ ! -e "$root/data/provision.pending" ]
    [ "$(cat "$root/data/token")" = device-token ]
    grep -Fq 'auth_token                = device-token' "$root/data/effective.conf"
    grep -Fq 'compatible=ceralive-test' "$root/data/effective.conf"
    grep -Fq -- "--cert $root/apt-credentials/client.crt --key $root/apt-credentials/client.key" "$cert_args"
    ! grep -Fq -- "--cert $root/legacy-certs/client.crt" "$cert_args"

    # A legacy image without either packaged file can still enroll until upgraded.
    rm -f "$root/apt-credentials/client.crt" "$root/apt-credentials/client.key"
    : >"$cert_args"
    run env PATH="$root/bin:$PATH" HAWKBIT_CURL_MODE=online HAWKBIT_CURL_ARGS_LOG="$cert_args" \
      CERALIVE_APT_CREDENTIALS_DIR="$root/apt-credentials" CERALIVE_APT_LEGACY_CERTS_DIR="$root/legacy-certs" \
      CERALIVE_HAWKBIT_ENROLL_CONF="$root/enroll.conf" \
      CERALIVE_HAWKBIT_TOKEN_FILE="$root/data/token" \
      CERALIVE_HAWKBIT_TEMPLATE="$root/template.conf" \
      CERALIVE_HAWKBIT_EFFECTIVE="$root/data/effective.conf" \
      CERALIVE_HAWKBIT_PENDING="$root/data/provision.pending" \
      CERALIVE_RAUC_SYSTEM_CONF="$root/system.conf" \
      bash "$script"
    [ "$status" -eq 0 ]
    grep -Fq -- "--cert $root/legacy-certs/client.crt --key $root/legacy-certs/client.key" "$cert_args"

    # A partially installed package must not fall back to the legacy pair.
    printf 'package cert\n' >"$root/apt-credentials/client.crt"
    : >"$cert_args"
    rm -f "$root/data/token" "$root/data/effective.conf"
    run env PATH="$root/bin:$PATH" HAWKBIT_CURL_MODE=online HAWKBIT_CURL_ARGS_LOG="$cert_args" \
      CERALIVE_APT_CREDENTIALS_DIR="$root/apt-credentials" CERALIVE_APT_LEGACY_CERTS_DIR="$root/legacy-certs" \
      CERALIVE_HAWKBIT_ENROLL_CONF="$root/enroll.conf" \
      CERALIVE_HAWKBIT_TOKEN_FILE="$root/data/token" \
      CERALIVE_HAWKBIT_TEMPLATE="$root/template.conf" \
      CERALIVE_HAWKBIT_EFFECTIVE="$root/data/effective.conf" \
      CERALIVE_HAWKBIT_PENDING="$root/data/provision.pending" \
      CERALIVE_RAUC_SYSTEM_CONF="$root/system.conf" \
      bash "$script"
    [ "$status" -eq 0 ]
    [ -f "$root/data/provision.pending" ]
    [ ! -s "$cert_args" ]
    [ ! -e "$root/data/token" ]
    rm -f "$root/apt-credentials/client.crt" "$root/data/provision.pending"

    rm -f "$root/data/token" "$root/data/effective.conf"
    run env PATH="$root/bin:$PATH" HAWKBIT_CURL_MODE=empty HAWKBIT_CURL_ARGS_LOG="$cert_args" \
      CERALIVE_APT_CREDENTIALS_DIR="$root/apt-credentials" CERALIVE_APT_LEGACY_CERTS_DIR="$root/legacy-certs" \
      CERALIVE_HAWKBIT_ENROLL_CONF="$root/enroll.conf" \
      CERALIVE_HAWKBIT_TOKEN_FILE="$root/data/token" \
      CERALIVE_HAWKBIT_TEMPLATE="$root/template.conf" \
      CERALIVE_HAWKBIT_EFFECTIVE="$root/data/effective.conf" \
      CERALIVE_HAWKBIT_PENDING="$root/data/provision.pending" \
      CERALIVE_RAUC_SYSTEM_CONF="$root/system.conf" \
      bash "$script"
    [ "$status" -ne 0 ]
    [[ "$output" == *"returned an empty token"* ]]
    [ ! -e "$root/data/provision.pending" ]

    local no_curl="$root/no-curl"
    mkdir -p "$no_curl"
    run env PATH="$no_curl" \
      CERALIVE_APT_CREDENTIALS_DIR="$root/apt-credentials" CERALIVE_APT_LEGACY_CERTS_DIR="$root/legacy-certs" \
      CERALIVE_HAWKBIT_ENROLL_CONF="$root/enroll.conf" \
      CERALIVE_HAWKBIT_TOKEN_FILE="$root/data/token" \
      CERALIVE_HAWKBIT_TEMPLATE="$root/template.conf" \
      CERALIVE_HAWKBIT_EFFECTIVE="$root/data/effective.conf" \
      CERALIVE_HAWKBIT_PENDING="$root/data/provision.pending" \
      CERALIVE_RAUC_SYSTEM_CONF="$root/system.conf" \
      "$BASH" "$script"
    [ "$status" -ne 0 ]
    [[ "$output" == *"curl missing"* ]]
    [ ! -e "$root/data/provision.pending" ]
    [ ! -e "$root/data/token" ]
    [ ! -e "$root/data/effective.conf" ]
  done
}

@test "hawkbit enrollment: generated retry timer re-runs only pending enrollment" {
  local postinst="$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  grep -Fq 'CERALIVE_HAWKBIT_PENDING:-/data/ceralive/hawkbit-provision.pending' \
    "$PIPELINE_DIR/mkosi/runtime/hawkbit-updater/provision-token.sh"
  grep -Fq 'CERALIVE_HAWKBIT_PENDING:-/data/ceralive/hawkbit-provision.pending' "$postinst"
  grep -Fq 'ceralive-hawkbit-provision-retry.service' "$postinst"
  grep -Fq 'ConditionPathExists=/data/ceralive/hawkbit-provision.pending' "$postinst"
  grep -Fq 'Unit=ceralive-hawkbit-provision-retry.service' "$postinst"
  grep -Fq 'OnUnitInactiveSec=30s' "$postinst"
  grep -Fq 'ExecStartPost=-/usr/bin/systemctl --no-block start rauc-hawkbit-updater.service' "$postinst"
  grep -Fq 'enable_service ceralive-hawkbit-provision-retry.timer' "$postinst"
}

# ===========================================================================
# 16. OTA-during-stream guard (Task 4).
#     /usr/local/bin/ceralive-update (generated by postinst-lib.sh::
#     setup_data_persistence) refuses to install a RAUC bundle while a stream
#     is live. The guard MUST cover the bonding SENDER unit — srtla-send.service
#     — not just the cerastream encoder and the srtla RECEIVER. These tests
#     reconstruct the generated script and drive its guard loop with a stubbed
#     `systemctl is-active`, so they exercise the SHIPPED guard body verbatim
#     (extracted from postinst-lib.sh), with no image boot — UNIT scope.
# ===========================================================================

@test "ota guard: srtla-send.service active BLOCKS the update (bonding sender — Task 4 fix)" {
  run_ota_guard "srtla-send.service"
  [ "$status" -ne 0 ]
  [[ "$output" == *"stream active (srtla-send.service)"* ]]
  [[ "$output" == *"refusing to update"* ]]
}

@test "ota guard: srtla-send.service inactive/absent ALLOWS the update (is-active=inactive for not-installed)" {
  run_ota_guard ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"installing RAUC bundle"* ]]
  [[ "$output" != *"stream active"* ]]
}

@test "ota guard: cerastream.service active STILL blocks (regression — pre-existing check preserved)" {
  run_ota_guard "cerastream.service"
  [ "$status" -ne 0 ]
  [[ "$output" == *"stream active (cerastream.service)"* ]]
}

@test "ota guard: srtla.service (receiver) active STILL blocks (regression — pre-existing check preserved)" {
  run_ota_guard "srtla.service"
  [ "$status" -ne 0 ]
  [[ "$output" == *"stream active (srtla.service)"* ]]
}

@test "ota guard: all three stream units inactive ALLOWS the update (regression)" {
  run_ota_guard ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"installed to inactive slot"* ]]
}

@test "ota manual path accepts HTTPS verity URL only under the shared exclusive update lock" {
  run_ota_guard ""
  [ "$status" -eq 0 ]
  grep -Fq 'flock -n -x 9' "$PIPELINE_DIR/mkosi/customize/postinst.d/persistence.sh"
  grep -Fq '/run/lock/ceralive-update.lock' "$PIPELINE_DIR/mkosi/customize/postinst.d/persistence.sh"
  local lock="$BATS_TEST_TMPDIR/manual-update.lock"
  exec 8>"$lock"
  flock -x 8
  run_ota_guard ""
  [ "$status" -ne 0 ]
  [[ "$output" == *'update lock busy'* ]]
  flock -u 8
  exec 8>&-
}

# ===========================================================================
# 18d. Adaptive USB-C Type-C policy — the connector remains DRP so charger and
#      power-bank peers can make the board a sink. A udev-triggered, serialized
#      oneshot inspects current state and requests the proven DR_SWAP whenever the
#      port settles sink/device. These drive the shipped installer, artifacts and
#      script against fake sysfs trees — no image boot, no hardware.
# ===========================================================================

@test "typec policy: Rock back power corrects a sink attachment once" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  [ ! -e "$root/run" ]

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ "$(cat "$root/typec/port0/preferred_role")" = source ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  [ "$(cat "$root/typec/port0/port_type")" = dual ]
  [ -f "$root/run/corrected" ]
}

@test "typec policy: a recent Rock correction suppresses partner-add recursion" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rock_tick 100 1 normal
  rm "$root/run/failed"
  : >"$root/iio/writes"

  # Keep this attachment nine seconds old even if the runner is descheduled.
  rock_tick 109 2 normal
  [ ! -s "$root/iio/writes" ]
}

@test "typec policy: a Rock correction older than ten seconds permits one new cycle" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rock_tick 100 1
  mv "$root/typec/port0-partner" "$root/old"
  mkdir "$root/typec/port0-partner"
  : >"$root/iio/writes"
  rock_tick 111 2
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec policy: Rock source settlement needs neither DR_SWAP nor a failed marker" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  printf '[source] sink\n' >"$root/settled"
  export CERALIVE_TYPEC_SETTLED_POWER_ROLE="$root/settled"

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]
  [ ! -e "$root/run/failed" ]
  [[ "$output" != *DR_SWAP* ]]
}

@test "typec policy: Rock absent or unknown back power performs zero connector writes" {
  local root="$BATS_TEST_TMPDIR/rock" value
  for value in 3 100 101 499 invalid; do
    typec_rock_fixture "$root"
    printf '%s\n' "$value" >"$root/iio/iio:device7/in_voltage6_raw"
    printf '[host] device\n' >"$root/typec/port0/data_role"

    run run_typec_rock
    [ "$status" -eq 0 ]
    [ ! -e "$root/iio/writes" ]
    [ "$(cat "$root/typec/port0/preferred_role")" = '[sink] source' ]
    [ "$(cat "$root/typec/port0/port_type")" = '[dual] source sink' ]
    [ "$(cat "$root/typec/port0/data_role")" = '[host] device' ]
    [ ! -e "$root/run/corrected" ]
  done
}

@test "typec policy: mixed or non-integer Rock ADC double reads remain unknown" {
  local root="$BATS_TEST_TMPDIR/rock" second
  for second in 3 invalid; do
    typec_rock_fixture "$root"
    rm -f "$root/iio/read"
    printf '%s\n' "$second" >"$root/iio/second"

    export CERALIVE_TYPEC_MODE=recheck
    run run_typec_rock
    [ "$status" -eq 0 ]
    [ "$(cat "$root/run/state")" = unknown ]
    [ ! -e "$root/iio/writes" ]
    [ "$(cat "$root/typec/port0/preferred_role")" = '[sink] source' ]
    [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]
  done
}

@test "typec policy: Rock ADC retries unknown for two seconds with no connector writes" {
  local root="$BATS_TEST_TMPDIR/rock" start
  typec_rock_fixture "$root"
  printf 'invalid\n' >"$root/iio/iio:device7/in_voltage6_raw"
  printf '[host] device\n' >"$root/typec/port0/data_role"
  export CERALIVE_TYPEC_ADC_RETRY=2
  start=$SECONDS

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ "$((SECONDS - start))" -lt 5 ]
  [ "$(cat "$root/run/state")" = unknown ]
  [ ! -e "$root/iio/writes" ]
  [ "$(cat "$root/typec/port0/preferred_role")" = '[sink] source' ]
}

@test "typec policy: non-Rock normal and recheck runs create no Rock state or writes" {
  local root="$BATS_TEST_TMPDIR/orange" mode
  typec_rock_fixture "$root"
  printf 'xunlong,orangepi-5-plus\0rockchip,rk3588\0' >"$root/dt/compatible"
  printf '[host] device\n' >"$root/typec/port0/data_role"
  for mode in normal recheck; do
    export CERALIVE_TYPEC_MODE="$mode"
    run run_typec_rock
    [ "$status" -eq 0 ]
    [ ! -e "$root/run" ]
    [ ! -e "$root/iio/writes" ]
    [ "$(cat "$root/typec/port0/preferred_role")" = '[sink] source' ]
    [ "$(cat "$root/typec/port0/data_role")" = '[host] device' ]
  done
}

@test "typec policy: Rock run-directory and lock-open faults prevent all connector correction" {
  local root="$BATS_TEST_TMPDIR/rock" fault
  typec_rock_fixture "$root"
  export CERALIVE_TYPEC_MODE=recheck
  for fault in directory lock; do
    if [ "$fault" = directory ]; then
      printf 'not a directory\n' >"$root/run"
    else
      rm "$root/run"
      mkdir -p "$root/run/lock"
    fi

    run run_typec_rock
    [ "$status" -eq 0 ]
    [[ "$output" == *ERROR* ]]
    [ ! -e "$root/iio/writes" ]
    [ "$(cat "$root/typec/port0/preferred_role")" = '[sink] source' ]
    [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]
  done
}

@test "typec policy: Rock recheck corrects once without ever writing data_role" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  export CERALIVE_TYPEC_MODE=recheck

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]
  [ "$(cat "$root/run/failed")" = unknown ]
  [[ "$output" != *DR_SWAP* ]]
}

@test "typec policy: Rock correction retries a rejected dual restoration once" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  touch "$root/iio/reject-dual-once"
  export CERALIVE_TYPEC_MODE=recheck

  run run_typec_rock
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERROR: Rock port_type=dual write was rejected"* ]]
  [ "$(cat "$root/iio/writes")" = $'source\ndual\ndual' ]
  [ "$(cat "$root/typec/port0/port_type")" = dual ]
}

@test "typec policy: two rejected dual writes restore the recorded role and mark the attach failed" {
  local root original mode
  for mode in normal recheck; do
    for original in dual sink; do
      root="$BATS_TEST_TMPDIR/$mode-$original"
      typec_rock_fixture "$root"
      printf '[%s] source\n' "$original" >"$root/typec/port0/port_type"
      cp "$root/typec/port0/port_type" "$root/iio/accepted-port-type"
      mkdir -p "$root/typec/port0-partner/identity"
      printf '0x12345678\n' >"$root/typec/port0-partner/identity/id_header"
      touch "$root/iio/reject-dual-twice"
      export CERALIVE_TYPEC_MODE="$mode" CERALIVE_TYPEC_DATA_ROLE_WRITE=/dev/null

      rock_tick 100 1 "$mode"
      printf '%s\n' "$output"
      printf 'WRITE_ATTEMPTS:\n'
      cat "$root/iio/writes"
      printf 'LAST_ACCEPTED_PORT_TYPE=%s POLICY_EXIT=%s\n' \
        "$(cat "$root/iio/accepted-port-type")" "$status"
      [ "$status" -eq 0 ]
      [ "$(cat "$root/iio/writes")" = "$(printf 'source\ndual\ndual\n%s' "$original")" ]
      [ "$(cat "$root/iio/accepted-port-type")" = "$original" ]
      [ "$(cat "$root/run/failed")" = 0x12345678 ]
      [ "$(printf '%s\n' "$output" | grep -c 'ERROR:.*port_type=dual')" -eq 2 ]
      [[ "$output" != *DR_SWAP* ]]
      [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]

      : >"$root/iio/writes"
      rock_tick 111 2
      [ ! -s "$root/iio/writes" ]
    done
  done
}

@test "typec policy: dual repair resumes after temporary sysfs write faults" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  printf '[sink] source dual\n' >"$root/typec/port0/port_type"
  cp "$root/typec/port0/port_type" "$root/iio/accepted-port-type"
  touch "$root/iio/reject-dual-twice" "$root/iio/reject-restore"
  export CERALIVE_TYPEC_MODE=normal CERALIVE_TYPEC_DATA_ROLE_WRITE=/dev/null

  run run_typec_rock
  printf '%s\n' "$output"
  printf 'WRITE_ATTEMPTS:\n'
  cat "$root/iio/writes"
  printf 'LAST_ACCEPTED_PORT_TYPE=%s POLICY_EXIT=%s\n' \
    "$(cat "$root/iio/accepted-port-type")" "$status"
  [ "$status" -eq 0 ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual\ndual\nsink' ]
  [ "$(cat "$root/iio/accepted-port-type")" = source ]
  [ "$(cat "$root/run/failed")" = unknown ]
  [ "$(printf '%s\n' "$output" | grep -c 'ERROR:.*port_type=')" -eq 3 ]
  [[ "$output" == *"interface rejected every restoration"* ]]
  [[ "$output" != *DR_SWAP* ]]
  [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]

  : >"$root/iio/writes"
  rock_tick 110 1
  rock_tick 120 2
  rock_tick 130 3
  [ "$(cat "$root/iio/writes")" = $'dual\ndual\ndual' ]
  [ "$(cat "$root/iio/accepted-port-type")" = source ]
  rm "$root/iio/reject-restore"
  rock_tick 140 4
  [ "$(cat "$root/iio/writes")" = $'dual\ndual\ndual\ndual' ]
  [ "$(cat "$root/iio/accepted-port-type")" = dual ]
}

@test "typec policy: Rock correction never cycles without a writable correction marker" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  mkdir -p "$root/run"
  ln -s "$root/missing/marker" "$root/run/corrected"
  export CERALIVE_TYPEC_MODE=recheck

  run run_typec_rock
  [ "$status" -eq 0 ]
  [[ "$output" == *"ERROR: cannot record Rock correction marker"* ]]
  [ ! -e "$root/iio/writes" ]
  [ "$(cat "$root/typec/port0/port_type")" = '[dual] source sink' ]
}

@test "typec policy: a held Rock correction lock defers the recheck without connector writes" {
  local root="$BATS_TEST_TMPDIR/rock" lock
  typec_rock_fixture "$root"
  mkdir -p "$root/run"
  exec {lock}>"$root/run/lock"
  flock -n "$lock"
  export CERALIVE_TYPEC_MODE=recheck

  run run_typec_rock
  flock -u "$lock"
  exec {lock}>&-
  [ "$status" -eq 0 ]
  [[ "$output" == *"INFO: Rock correction lock timed out"* ]]
  [ ! -e "$root/iio/writes" ]
  [ "$(cat "$root/typec/port0/preferred_role")" = '[sink] source' ]
  [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]
}

@test "typec policy: a failed Rock attach blocks later normal and recheck correction" {
  local root="$BATS_TEST_TMPDIR/rock" mode
  for mode in normal recheck; do
    typec_rock_fixture "$root"
    rm -rf "$root/run"
    mkdir -p "$root/typec/port0-partner/identity"
    printf '0x12345678\n' >"$root/typec/port0-partner/identity/id_header"
    rock_tick 100 1 "$mode"
    [ "$(cat "$root/run/failed")" = 0x12345678 ]
    : >"$root/iio/writes"

    rock_tick 111 2 "$mode"
    [ ! -s "$root/iio/writes" ]
  done
}

@test "typec policy: Rock no-partner runs clear failed state and set future source preference" {
  local root="$BATS_TEST_TMPDIR/rock" mode
  for mode in normal recheck; do
    typec_rock_fixture "$root"
    rm -rf "$root/typec/port0-partner" "$root/iio/writes"
    mkdir -p "$root/run"
    printf 'old partner\n' >"$root/run/failed"
    export CERALIVE_TYPEC_MODE="$mode"

    run run_typec_rock
    [ "$status" -eq 0 ]
    [ "$(cat "$root/typec/port0/preferred_role")" = source ]
    if [ "$mode" = normal ]; then
      [ ! -e "$root/run/failed" ]
      [ ! -e "$root/iio/writes" ]
    else
      # A timed-out empty probe has no attachment to suppress.
      [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
      [ ! -e "$root/run/failed" ]
    fi
  done
}

@test "typec policy: Rock recheck with back power and no partner cycles port_type once per spacing window" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rm -rf "$root/typec/port0-partner"
  export CERALIVE_TYPEC_MODE=recheck

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  [[ "$output" == *"no partner seen"* ]]
  [ "$(cut -d' ' -f1 "$root/run/nopartner")" = 1 ]

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec policy: Rock no-partner cycles stop at the per-boot limit" {
  local root="$BATS_TEST_TMPDIR/rock" n
  typec_rock_fixture "$root"
  rm -rf "$root/typec/port0-partner"
  export CERALIVE_TYPEC_MODE=recheck CERALIVE_TYPEC_NOPARTNER_SPACING=0 CERALIVE_TYPEC_NOPARTNER_MAX=2

  for n in 1 2 3; do
    run run_typec_rock
    [ "$status" -eq 0 ]
  done
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 2 ]
  [ "$(cut -d' ' -f1 "$root/run/nopartner")" = 2 ]
}

@test "typec policy: a partner that stays up for a minute resets the no-partner try count" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  rock_tick 8 0
  rock_tick 38 1
  mkdir "$root/typec/port0-partner"
  echo source >"$root/typec/port0/power_role"
  rock_tick 160 8
  rock_tick 219 8
  [ "$(cat "$root/run/nopartner")" = "2 38" ]
  rock_tick 220 8
  [ ! -e "$root/run/nopartner" ]
}

@test "typec policy: a partner that reappears right after a cycle keeps the try count" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  rock_tick 8 0
  rock_tick 38 1
  mkdir "$root/typec/port0-partner"
  rock_tick 39 2
  [ "$(cat "$root/run/nopartner")" = "2 38" ]
}

@test "typec policy: a flapping front charger runs out of no-partner tries" {
  local root="$BATS_TEST_TMPDIR/rock" n
  typec_rock_fixture "$root"
  export CERALIVE_TYPEC_MODE=recheck CERALIVE_TYPEC_NOPARTNER_SPACING=0 CERALIVE_TYPEC_NOPARTNER_MAX=3

  for n in 1 2 3 4 5 6; do
    rm -rf "$root/typec/port0-partner"
    run run_typec_rock
    [ "$status" -eq 0 ]
    mkdir -p "$root/typec/port0-partner"
    run run_typec_rock
    [ "$status" -eq 0 ]
  done
  [ "$(grep -c '^source$' "$root/iio/writes")" -le 9 ]
  [ "$(cut -d' ' -f1 "$root/run/nopartner")" = 3 ]
}

rock_tick() {
  export TYPEC_WALL=$((1700000000 + $1))
  mkdir -p "$root/proc"
  printf '%s.50 0.00\n' "$1" >"$root/proc/uptime"
  printf ' 91: 1 %s 0 0 GPIO Level fsc_interrupt_int_n\n' "$2" >"$root/proc/interrupts"
  printf ' 91: 1 %s 0 0 GPIO Level fsc_interrupt_int_n\n' "$(($2 + 1))" >"$root/proc/reset"
  export CERALIVE_TYPEC_MODE="${3:-recheck}"
  run run_typec_rock
  [ "$status" -eq 0 ]
}

@test "typec lifecycle: a sink arriving during blind settlement still gets one attached cycle" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  export TYPEC_DURING=settle CERALIVE_TYPEC_WAIT=10
  rock_tick 8 0
  [ -f "$root/iio/added" ]
  rock_tick 19 4 normal
  rock_tick 31 5
  [ "$(cat "$root/iio/writes")" = $'source\ndual\nsource\ndual' ]
  [ "$(cat "$root/iio/swaps")" = host ]
}

@test "typec lifecycle: a different PD peer arriving in settlement inherits neither failure nor timer swap" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  mkdir "$root/typec/port0-partner/identity"
  echo 0x11111111 >"$root/typec/port0-partner/identity/id_header"
  export TYPEC_TEST_ATTACH=irq
  rock_tick 90 1 normal
  unset TYPEC_TEST_ATTACH
  export TYPEC_DURING=settle CERALIVE_TYPEC_WAIT=10
  rock_tick 100 2
  [ -f "$root/iio/added" ]
  [ ! -e "$root/iio/swaps" ]
  rock_tick 111 3 normal
  [ "$(cat "$root/iio/writes")" = $'source\ndual\nsource\ndual' ]
  [ "$(cat "$root/iio/swaps")" = host ]
}

@test "typec lifecycle: one normal activation handles coalesced adds during ADC and unknown retries" {
  local root value
  for value in 3 910 unknown; do
    root="$BATS_TEST_TMPDIR/$value"
    typec_rock_fixture "$root"
    echo "$value" >"$root/iio/iio:device7/in_voltage6_raw"
    export TYPEC_DURING=adc CERALIVE_TYPEC_ADC_RETRY=3 CERALIVE_TYPEC_WAIT=10
    if [[ $value == unknown ]]; then
      export TYPEC_DURING=retry
    else
      rmdir "$root/typec/port0-partner"
    fi
    rock_tick 100 2 normal
    [ -f "$root/iio/added" ]
    [ "$(cat "$root/iio/swaps")" = host ]
    if [[ $value == 910 ]]; then
      [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
    else
      [ ! -e "$root/iio/writes" ]
    fi
  done
}

@test "typec policy: front power gets one more quiet check after transient activity" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  echo 3 >"$root/iio/iio:device7/in_voltage6_raw"
  export TYPEC_TEST_ATTACH=irq
  rock_tick 100 4 normal
  [[ "$output" == *defer* ]]
  [ "$(cat "$root/iio/swaps")" = host ]
  [ ! -e "$root/iio/writes" ]
}

@test "typec lifecycle: empty timeout cannot suppress the next attached sink" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  rock_tick 8 0
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  mkdir "$root/typec/port0-partner"
  rock_tick 18 4
  [ "$(cat "$root/iio/writes")" = $'source\ndual\nsource\ndual' ]
}

@test "typec lifecycle: only the failed charger is suppressed across a fast camera swap" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rock_tick 100 1
  rock_tick 120 9
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  mv "$root/typec/port0-partner" "$root/charger"
  mkdir "$root/typec/port0-partner"
  rock_tick 121 12 normal
  [ "$(cat "$root/iio/writes")" = $'source\ndual\nsource\ndual' ]
}

@test "typec lifecycle: quiet ticks finish a deferred normal swap once, never through active USB" {
  local root event
  for event in irq unreadable missing; do
    root="$BATS_TEST_TMPDIR/$event"
    typec_rock_fixture "$root"
    export TYPEC_TEST_ATTACH="$event" TYPEC_TEST_SWAP=reject
    local role="$root/usb_role/fc000000.usb-role-switch/role"
    if [[ $event == missing ]]; then rm "$role"; fi
    rock_tick 100 2 normal
    unset TYPEC_TEST_ATTACH
    echo device >"$role"
    mkdir -p "$root/platform/fc000000.usb/xhci-hcd.10.auto/usb9/9-1"
    rock_tick 110 3
    [ ! -e "$root/iio/swaps" ]
    [ ! -e "$root/iio/writes" ]
    rmdir "$root/platform/fc000000.usb/xhci-hcd.10.auto/usb9/9-1"
    rock_tick 120 3
    rock_tick 130 4
    rock_tick 140 4
    [ "$(cat "$root/iio/swaps")" = $'host\nhost' ]
    [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  done
}

@test "typec lifecycle: a delayed headerless sink rebind stops after one source write" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  export TYPEC_DURING=rebind CERALIVE_TYPEC_WAIT=10 TYPEC_TEST_SWAP=reject
  rock_tick 100 1
  [ -d "$root/typec/port0-partner" ]
  [ ! -e "$root/typec/port0-partner/identity/id_header" ]
  rock_tick 111 2 normal
  rock_tick 122 3
  rock_tick 133 4
  run grep -c '^source$' "$root/iio/writes"
  [ "$output" = 1 ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec lifecycle: cycle re-registration preserves a host request until the switch returns" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  export TYPEC_DURING=rebind-offline CERALIVE_TYPEC_WAIT=10
  rock_tick 100 1 normal
  [ ! -e "$root/iio/swaps" ]
  echo device >"$root/usb_role/fc000000.usb-role-switch/role"
  rock_tick 111 2
  [ "$(cat "$root/iio/swaps")" = host ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec lifecycle: timer carries a deferred host request through a delayed headerless rebind" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  export TYPEC_TEST_ATTACH=irq
  rock_tick 100 1 normal
  [ ! -e "$root/iio/swaps" ]
  unset TYPEC_TEST_ATTACH
  export TYPEC_DURING=rebind CERALIVE_TYPEC_WAIT=10
  rock_tick 111 2
  rock_tick 122 3
  [ "$(cat "$root/iio/swaps")" = host ]
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec lifecycle: deferred host request expires or ends on unrelated replacement" {
  local root event
  for event in expired replaced; do
    root="$BATS_TEST_TMPDIR/$event"
    typec_rock_fixture "$root"
    export TYPEC_TEST_ATTACH=irq
    rock_tick 100 1 normal
    unset TYPEC_TEST_ATTACH
    if [[ $event == replaced ]]; then
      mv "$root/typec/port0-partner" "$root/old"
      mkdir "$root/typec/port0-partner"
      rock_tick 110 2
    else
      rock_tick 161 2
    fi
    [ ! -e "$root/iio/swaps" ]
    [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  done
}

@test "typec lifecycle: rejected source does not repeat over minutes" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  export TYPEC_TEST_SOURCE=reject
  rock_tick 100 2
  rock_tick 111 4
  rock_tick 180 5
  rock_tick 300 10
  [ "$(cat "$root/iio/writes")" = source ]
}

@test "typec lifecycle: changing IRQs and charger generations cannot refill attached failures" {
  local root="$BATS_TEST_TMPDIR/rock" n
  typec_rock_fixture "$root"
  for n in 100 120 140 160 180; do
    mkdir "$root/typec/port0-partner/identity"
    echo 0x11111111 >"$root/typec/port0-partner/identity/id_header"
    rock_tick "$n" "$n"
    mv "$root/typec/port0-partner" "$root/old-$n"
    rock_tick "$((n+10))" "$((n+1))" normal
    mkdir "$root/typec/port0-partner"
  done
  [ "$(cat "$root/iio/writes")" = $'source\ndual\nsource\ndual\nsource\ndual' ]
  mkdir "$root/typec/port0-partner/identity"
  echo 0x11111111 >"$root/typec/port0-partner/identity/id_header"
  rock_tick 439 201
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
  rock_tick 440 202
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec lifecycle: three charger failures do not put the next camera on cooldown" {
  local root="$BATS_TEST_TMPDIR/rock" n
  typec_rock_fixture "$root"
  for n in 100 120 140; do
    mkdir "$root/typec/port0-partner/identity"
    echo 0x11111111 >"$root/typec/port0-partner/identity/id_header"
    rock_tick "$n" "$n"
    mv "$root/typec/port0-partner" "$root/old-$n"
    mkdir "$root/typec/port0-partner"
  done
  mkdir "$root/typec/port0-partner/identity"
  echo 0x22222222 >"$root/typec/port0-partner/identity/id_header"
  rock_tick 145 150 normal
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
  [ "$(cat "$root/iio/swaps")" = host ]
}

@test "typec policy: final switch veto preserves the same late IRQ and spends no cycle" {
  local root="$BATS_TEST_TMPDIR/rock"
  rock_exhaust_boot
  export TYPEC_DURING=veto
  rock_tick 128 10
  [ ! -f "$root/usb_role/fc000000.usb-role-switch/role" ]
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
  unset TYPEC_DURING
  echo device >"$root/usb_role/fc000000.usb-role-switch/role"
  rock_tick 138 10
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec lifecycle: timed-out normal lock hands off without writing through contention" {
  local root="$BATS_TEST_TMPDIR/rock" lock
  typec_rock_fixture "$root"
  mkdir "$root/run"
  exec {lock}>"$root/run/lock"
  flock -n "$lock"
  export TYPEC_LOCK_BUSY=1
  rock_tick 100 1 normal
  flock -u "$lock"
  exec {lock}>&-
  unset TYPEC_LOCK_BUSY
  [ ! -e "$root/iio/writes" ]
  [ ! -e "$root/iio/swaps" ]
  rock_tick 110 2
  [ "$(cat "$root/iio/swaps")" = host ]
}

@test "typec lifecycle: brief late partner does not refill exhausted blind probes" {
  local root="$BATS_TEST_TMPDIR/rock"
  rock_exhaust_boot
  mkdir "$root/typec/port0-partner"
  echo source >"$root/typec/port0/power_role"
  rock_tick 140 10
  rmdir "$root/typec/port0-partner"
  rock_tick 150 11
  rock_tick 180 14
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec lifecycle: rear power lost during guard prevents the cycle" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  export TYPEC_TEST_ATTACH=power-loss
  rock_tick 100 4
  [ ! -e "$root/iio/writes" ]
}

@test "typec lifecycle: normal lock failure forbids even a data write" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  mkdir -p "$root/run/lock"
  rock_tick 100 4 normal
  [ ! -e "$root/iio/swaps" ]
  [ ! -e "$root/iio/writes" ]
}

@test "typec lifecycle: second request stops on changed partner, power role, data role or USB" {
  local root event
  for event in replace source host usb; do
    root="$BATS_TEST_TMPDIR/$event"
    typec_rock_fixture "$root"
    echo 3 >"$root/iio/iio:device7/in_voltage6_raw"
    export TYPEC_TEST_SWAP="$event"
    rock_tick 100 4 normal
    [ "$(cat "$root/iio/swaps")" = host ]
    [ ! -e "$root/iio/writes" ]
  done
}

@test "typec policy: interrupted source is restored even on active host without rear power" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  export TYPEC_TEST_SOURCE=interrupt CERALIVE_TYPEC_MODE=recheck
  run run_typec_rock
  [ "$status" -eq 77 ]
  [ "$(cat "$root/typec/port0/port_type")" = source ]
  unset TYPEC_TEST_SOURCE
  mkdir -p "$root/platform/fc000000.usb/xhci-hcd.10.auto/usb9/9-1"
  echo 3 >"$root/iio/iio:device7/in_voltage6_raw"
  rock_tick 110 2
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  [ ! -e "$root/run/failed" ]
  echo 910 >"$root/iio/iio:device7/in_voltage6_raw"
  rock_tick 120 2
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  [ "$(cat "$root/typec/port0/port_type")" = dual ]
}

@test "typec policy: rear loss after source never delays dual" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  export TYPEC_TEST_SOURCE=power-loss
  rock_tick 100 2
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  rock_tick 110 3
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  echo 910 >"$root/iio/iio:device7/in_voltage6_raw"
  rock_tick 120 3
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec lifecycle: recurring charger refusal warnings are limited without hiding success" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  echo 3 >"$root/iio/iio:device7/in_voltage6_raw"
  export TYPEC_TEST_SWAP=reject
  rock_tick 100 1 normal
  [[ $output == *WARNING* ]]
  rock_tick 110 2 normal
  [[ $output != *WARNING* ]]
  [[ $output == *requesting* ]]
  unset TYPEC_TEST_SWAP
  rock_tick 120 3 normal
  [[ $output == *succeeded* ]]
}

@test "typec lifecycle: switch loss logs once until recovery" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  local role="$root/usb_role/fc000000.usb-role-switch/role"
  rm "$role"
  rock_tick 100 4
  [[ $output == *switch* ]]
  rock_tick 110 4
  [ -z "$output" ]
  echo device >"$role"
  rock_tick 120 4
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec lifecycle: persistent missing port errors are rate limited" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  mv "$root/typec/port0" "$root/offline"
  rock_tick 100 4
  [[ $output == *ERROR* ]]
  rock_tick 110 4
  [ -z "$output" ]
  rock_tick 410 4
  [[ $output == *ERROR* ]]
}

@test "typec lifecycle: Orange sink and front-powered Rock request host only" {
  local root board
  for board in orange rock; do
    root="$BATS_TEST_TMPDIR/$board"
    typec_rock_fixture "$root"
    if [[ $board == orange ]]; then
      printf 'xunlong,orangepi-5-plus\0rockchip,rk3588\0' >"$root/dt/compatible"
    else
      echo 3 >"$root/iio/iio:device7/in_voltage6_raw"
    fi
    rock_tick 100 4 normal
    [ "$(cat "$root/typec/port0/data_role")" = host ]
    [ "$(cat "$root/typec/port0/preferred_role")" = '[sink] source' ]
    [ ! -e "$root/iio/writes" ]
    if [[ $board == orange ]]; then [ ! -e "$root/run" ]; fi
  done
}

rock_exhaust_boot() {
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  rock_tick 8 0
  rock_tick 38 1
  rock_tick 68 2
  [ "$(cat "$root/run/irq")" = 4 ]
}

@test "typec policy: Rock retains a late retry after the second IRQ read fails" {
  local root="$BATS_TEST_TMPDIR/rock"
  rock_exhaust_boot
  export TYPEC_TEST_ATTACH=unreadable
  rock_tick 128 10
  unset TYPEC_TEST_ATTACH
  [ ! -e "$root/proc/interrupts" ]
  [ "$(cat "$root/run/nopartner")" = "3 68" ]
  rock_tick 138 10
  [ "$(cat "$root/run/nopartner")" = "3 138" ]
  rock_tick 238 11
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec policy: Rock retains a late retry while the switch is unavailable" {
  local root="$BATS_TEST_TMPDIR/rock"
  local role="$root/usb_role/fc000000.usb-role-switch/role"
  rock_exhaust_boot
  rm "$role"
  rock_tick 128 10
  [ "$(cat "$root/run/nopartner")" = "3 68" ]
  echo device >"$role"
  rock_tick 138 10
  [ "$(cat "$root/run/nopartner")" = "3 138" ]
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec policy: Rock rebaselines a lower counter and accepts the next edge" {
  local root="$BATS_TEST_TMPDIR/rock"
  rock_exhaust_boot
  echo 4294967295 >"$root/run/irq"
  rock_tick 128 10
  rock_tick 138 10
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
  rock_tick 148 11
  [ "$(cat "$root/run/nopartner")" = "3 148" ]
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec policy: Rock accepts the first new edge after a wrap during settlement" {
  local root="$BATS_TEST_TMPDIR/rock"
  rock_exhaust_boot
  export TYPEC_TEST_ATTACH=wrap
  rock_tick 128 10
  unset TYPEC_TEST_ATTACH
  [ "$(cat "$root/run/nopartner")" = "3 68" ]
  rock_tick 138 1
  [ "$(cat "$root/run/nopartner")" = "3 138" ]
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec policy: Rock defers a missing initial IRQ after boot without refilling on time" {
  local root="$BATS_TEST_TMPDIR/rock"
  rock_exhaust_boot
  rm "$root/proc/interrupts"
  echo '128.50 0.00' >"$root/proc/uptime"
  run run_typec_rock
  [ "$status" -eq 0 ]
  [ "$(cat "$root/run/irq")" = 4 ]
  rock_tick 138 3
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
  rock_tick 148 4
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec policy: Rock protects a departing USB child even without IRQ readings" {
  local root="$BATS_TEST_TMPDIR/rock"
  local device="$root/platform/fc000000.usb/xhci-hcd.10.auto/usb9/9-1"
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  mkdir -p "$device" "$root/proc"
  echo '8.50 0.00' >"$root/proc/uptime"
  export CERALIVE_TYPEC_MODE=recheck TYPEC_TEST_ATTACH=detach
  run run_typec_rock
  [ "$status" -eq 0 ]
  [ ! -e "$root/iio/writes" ]
  [ ! -e "$root/run/nopartner" ]
}

@test "typec policy: Rock leaves a starting host alone before enumeration" {
  local root="$BATS_TEST_TMPDIR/rock"
  local role="$root/usb_role/fc000000.usb-role-switch/role"
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  mkdir -p "$root/platform/fc000000.usb/xhci-hcd.10.auto"/usb{9,10}
  echo host >"$role"
  rock_tick 8 1
  rock_tick 48 2
  [ ! -e "$root/iio/writes" ]
  rm "$role"
  rock_tick 58 2
  [ ! -e "$root/run/nopartner" ]
  echo device >"$role"
  echo '[host] device' >"$root/typec/port0/data_role"
  rock_tick 68 2
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec policy: Rock defers a late retry if attach starts during settlement" {
  local root event
  for event in irq host usb; do
    root="$BATS_TEST_TMPDIR/$event"
    typec_rock_fixture "$root"
    rmdir "$root/typec/port0-partner"
    rock_tick 8 0
    rock_tick 38 1
    rock_tick 68 2
    export TYPEC_TEST_ATTACH="$event"
    rock_tick 128 10
    unset TYPEC_TEST_ATTACH
    [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
    [ "$(cat "$root/run/nopartner")" = "3 68" ]
    if [[ "$event" == irq ]]; then
      rock_tick 138 11
      [ "$(cat "$root/run/nopartner")" = "3 138" ]
      [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
    fi
  done
}

@test "typec policy: Rock preserves enumerated USB before partner registration and after replug" {
  local root="$BATS_TEST_TMPDIR/rock"
  local bus="$root/platform/fc000000.usb/xhci-hcd.10.auto/usb9"
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  mkdir -p "$bus/9-0:1.0" "$root/platform/fcd00000.usb/xhci-hcd.7.auto/usb8/8-1"
  rock_tick 8 0
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]

  mkdir "$bus/9-1"
  rock_tick 38 0
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  rock_tick 78 10
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  [ "$(cat "$root/run/nopartner")" = "1 8" ]

  rmdir "$bus/9-1"
  rock_tick 88 11
  [ "$(cat "$root/iio/writes")" = $'source\ndual\nsource\ndual' ]
  mkdir -p "$root/platform/fc000000.usb/xhci-hcd.17.auto/usb12/12-1"
  rock_tick 128 20
  [ "$(cat "$root/iio/writes")" = $'source\ndual\nsource\ndual' ]
  [ "$(cat "$root/run/nopartner")" = "2 88" ]
}

@test "typec policy: Rock protects late USB after three tries and retains the limit across a brief partner" {
  local root="$BATS_TEST_TMPDIR/rock"
  local device="$root/platform/fc000000.usb/xhci-hcd.10.auto/usb10/10-1"
  typec_rock_fixture "$root"
  rmdir "$root/typec/port0-partner"
  rock_tick 8 0
  rock_tick 38 1
  rock_tick 68 2
  mkdir -p "$device"
  rock_tick 98 5
  rock_tick 128 5
  rock_tick 188 6
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
  [ "$(cat "$root/run/nopartner")" = "3 68" ]

  mkdir "$root/typec/port0-partner"
  rock_tick 190 7 normal
  [ "$(cat "$root/run/nopartner")" = "3 68" ]
  rmdir "$device" "$root/typec/port0-partner"
  rock_tick 200 7
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
  rock_tick 210 8
  [ "$(cat "$root/run/nopartner")" = "3 210" ]
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec policy: Rock skips sink correction only while the controller has a USB device" {
  local root="$BATS_TEST_TMPDIR/rock"
  local device="$root/platform/fc000000.usb/xhci-hcd.10.auto/usb9/9-1"
  typec_rock_fixture "$root"
  mkdir -p "$device"
  rock_tick 100 7 normal
  [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]
  rock_tick 110 8
  [ ! -e "$root/iio/writes" ]
  rmdir "$device"
  rock_tick 120 9
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
}

@test "typec policy: Rock never treats an attached correction or rejected restore IRQ as a new plug" {
  local root fault expected
  for fault in detach reject-dual-twice; do
    root="$BATS_TEST_TMPDIR/$fault"
    typec_rock_fixture "$root"
    touch "$root/iio/detach" "$root/iio/$fault"
    rock_tick 100 7 normal
    expected=$'source\ndual'
    if [[ "$fault" == reject-dual-twice ]]; then
      expected+=$'\ndual\ndual'
      [[ "$output" != *DR_SWAP* ]]
    fi
    [ ! -e "$root/typec/port0-partner" ]
    [ ! -e "$root/run/failed" ]
    rock_tick 110 8
    rock_tick 200 8
    [ "$(cat "$root/iio/writes")" = "$expected" ]
    rock_tick 210 9
    [ "$(cat "$root/iio/writes")" = "$expected"$'\nsource\ndual' ]
  done
}

@test "typec policy: Rock handles 20 replugs including a partnerless tenth attach" {
  local root="$BATS_TEST_TMPDIR/rock" n t=70 irq=0 expected
  typec_rock_fixture "$root"
  printf '[source] sink\n' >"$root/typec/port0/power_role"
  rm -r "$root/typec/port0-partner"
  rock_tick 8 0
  rock_tick 38 1
  rock_tick 68 2
  expected=$'source\ndual\nsource\ndual\nsource\ndual'
  for n in {1..20}; do
    t=$((t + 5))
    irq=$((irq + 10))
    mkdir -p "$root/typec/port0-partner"
    rock_tick "$t" "$irq" normal
    rm -r "$root/typec/port0-partner"
    rock_tick "$((t + 1))" "$((irq + 1))" normal
    if (( n == 10 )); then
      rock_tick 128 "$((irq + 3))"
      expected+=$'\nsource\ndual'
      [ "$(cat "$root/iio/writes")" = "$expected" ]
      t=128
    fi
    mkdir -p "$root/typec/port0-partner"
    rock_tick "$((t + 3))" "$((irq + 5))" normal
    [[ "$output" != *"cycling port_type"* ]]
  done
  [ "$(cat "$root/iio/writes")" = "$expected" ]
}

@test "typec policy: Rock stops at three empty boot cycles but handles fresh activity hours later" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rm -r "$root/typec/port0-partner"
  rock_tick 8 0
  [ "$(cat "$root/iio/writes")" = $'source\ndual' ]
  rock_tick 37 1
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 1 ]
  rock_tick 38 1
  rock_tick 68 2
  rock_tick 72000 3
  rock_tick 72001 4 normal
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
  rock_tick 72010 4
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
  rock_tick 72100 5
  rock_tick 72200 5
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec policy: Rock coalesces interrupt flaps but retains the last pending event" {
  local root="$BATS_TEST_TMPDIR/rock" n
  typec_rock_fixture "$root"
  rm -r "$root/typec/port0-partner"
  for n in {100..210..10}; do
    rock_tick "$n" "$n"
  done
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 3 ]
  rock_tick 220 210
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
  rock_tick 400 211
  [ "$(grep -c '^source$' "$root/iio/writes")" -eq 4 ]
}

@test "typec policy: Rock no-partner recheck without back power performs zero connector writes" {
  local root="$BATS_TEST_TMPDIR/rock"
  typec_rock_fixture "$root"
  rm -rf "$root/typec/port0-partner"
  printf '3\n' >"$root/iio/iio:device7/in_voltage6_raw"
  export CERALIVE_TYPEC_MODE=recheck

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ ! -s "$root/iio/writes" ]
  [ ! -e "$root/run/nopartner" ]
}

@test "typec policy: a Rock partner missing after correction leaves no failed attach" {
  local root="$BATS_TEST_TMPDIR/rock" mode
  for mode in normal recheck; do
    typec_rock_fixture "$root"
    rm -rf "$root/run"
    touch "$root/iio/detach"
    export CERALIVE_TYPEC_MODE="$mode"

    run run_typec_rock
    [ "$status" -eq 0 ]
    [ ! -e "$root/run/failed" ]
    [ ! -e "$root/typec/port0-partner" ]
    [ "$(cat "$root/typec/port0/data_role")" = 'host [device]' ]
  done
}

@test "typec policy: Rock rechecks skip ADC retries and log only decisions or writes" {
  local root="$BATS_TEST_TMPDIR/rock" start
  typec_rock_fixture "$root"
  printf 'invalid\n' >"$root/iio/iio:device7/in_voltage6_raw"
  export CERALIVE_TYPEC_MODE=recheck CERALIVE_TYPEC_ADC_RETRY=15
  start=$SECONDS
  run run_typec_rock
  [ "$status" -eq 0 ]
  [ "$((SECONDS - start))" -lt 2 ]
  [[ "$output" == *"back power=unknown"* ]]

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  printf '3\n' >"$root/iio/iio:device7/in_voltage6_raw"
  run run_typec_rock
  [ "$status" -eq 0 ]
  [[ "$output" == *"back power=absent"* ]]
  [ "$(cat "$root/run/state")" = absent ]
  [ ! -e "$root/iio/writes" ]
}

@test "typec policy: script, unit and udev rules are installed and the boot unit is enabled" {
  local unit_dir="$BATS_TEST_TMPDIR/typec-units"
  local sbin_dir="$BATS_TEST_TMPDIR/typec-sbin"
  local rules_dir="$BATS_TEST_TMPDIR/typec-rules"
  local bin="$BATS_TEST_TMPDIR/typec-bin"
  local calls="$BATS_TEST_TMPDIR/typec-calls"
  mkdir -p "$bin"
  cat >"$bin/systemctl" <<'SH'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$TYPEC_CALLS"
exit 0
SH
  chmod +x "$bin/systemctl"

  run env PATH="$bin:$PATH" TYPEC_CALLS="$calls" \
    CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" \
    TYPEC_UNIT_DIR="$unit_dir" TYPEC_SBIN_DIR="$sbin_dir" TYPEC_RULES_DIR="$rules_dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_typec_policy"
  [ "$status" -eq 0 ]
  [ -x "$sbin_dir/ceralive-typec-policy" ]
  [ -f "$unit_dir/ceralive-typec-policy.service" ]
  [ -f "$unit_dir/ceralive-typec-recheck.service" ]
  [ -f "$unit_dir/ceralive-typec-recheck.timer" ]
  [ -f "$rules_dir/99-ceralive-typec-policy.rules" ]
  [ ! -e "$sbin_dir/ceralive-typec-source" ]
  [ ! -e "$unit_dir/ceralive-typec-source.service" ]

  run cat "$calls"
  [ "$status" -eq 0 ]
  [[ "$output" == *"enable ceralive-typec-policy.service"* ]]
  [[ "$output" == *"enable ceralive-typec-recheck.timer"* ]]
  [[ "$output" != *"enable ceralive-typec-recheck.service"* ]]
}

@test "typec policy: the Rock-only recheck timer guarantees bounded periodic reevaluation" {
  local service="$PIPELINE_DIR/mkosi/runtime/ceralive-typec-recheck.service"
  local timer="$PIPELINE_DIR/mkosi/runtime/ceralive-typec-recheck.timer" unit
  for unit in "$service" "$timer"; do
    grep -Fxq 'ConditionFirmware=device-tree-compatible(radxa,rock-5b-plus)' "$unit"
  done
  grep -Fxq 'Type=oneshot' "$service"
  grep -Fxq 'TimeoutStartSec=60' "$service"
  grep -Fxq 'Environment=CERALIVE_TYPEC_MODE=recheck' "$service"
  grep -Fxq 'ExecStart=/usr/local/sbin/ceralive-typec-policy' "$service"
  run grep -Fxq '[Install]' "$service"
  [ "$status" -ne 0 ]
  grep -Fxq 'OnBootSec=8s' "$timer"
  grep -Fxq 'OnUnitActiveSec=10s' "$timer"
  grep -Fxq 'AccuracySec=1s' "$timer"
  grep -Fxq 'Unit=ceralive-typec-recheck.service' "$timer"
  grep -Fxq 'WantedBy=timers.target' "$timer"
}

@test "typec policy: udev add events hand off to one systemd service without RUN or change recursion" {
  local rules="$PIPELINE_DIR/mkosi/runtime/99-ceralive-typec-policy.rules"
  [ "$(grep -c 'ACTION=="add"' "$rules")" -eq 2 ]
  grep -Fq 'ENV{DEVTYPE}=="typec_partner"' "$rules"
  grep -Fq 'ENV{DEVTYPE}=="typec_port"' "$rules"
  [ "$(grep -c 'TAG+="systemd"' "$rules")" -eq 2 ]
  [ "$(grep -c 'ENV{SYSTEMD_WANTS}+="ceralive-typec-policy.service"' "$rules")" -eq 2 ]
  run grep -E 'ACTION=="change"|RUN[+:]?=' "$rules"
  [ "$status" -ne 0 ]
}

@test "typec policy: the retriggerable oneshot retains boot ordering before both media consumers" {
  local unit="$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.service"
  grep -Eq '^Type=oneshot$' "$unit"
  grep -Eq '^TimeoutStartSec=60$' "$unit"
  grep -Eq '^Before=.*\bcerastream\.service\b' "$unit"
  grep -Eq '^Before=.*\bceralive\.service\b' "$unit"
  run grep -Eq '^(Requires|Requisite|BindsTo|Wants)=.*cerastream' "$unit"
  [ "$status" -ne 0 ]
  run grep -Eq '^RemainAfterExit=yes$' "$unit"
  [ "$status" -ne 0 ]
}

@test "typec policy: settled sink-device attach swaps to host before any camera can enumerate" {
  local sysfs="$BATS_TEST_TMPDIR/typec-coldplug"
  typec_fake_sysfs "$sysfs" 'source [sink]' 'host [device]'
  printf '%s\n' '[dual] source sink' >"$sysfs/port0/port_type"
  printf '%s\n' '[none] source sink' >"$sysfs/port0/preferred_role"

  run env CERALIVE_TYPEC_DT_ROOT="$BATS_TEST_TMPDIR" CERALIVE_TYPEC_CLASS_DIR="$sysfs" CERALIVE_TYPEC_WAIT=0 \
    bash "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DR_SWAP attempt 1/2 succeeded"* ]]
  [ "$(cat "$sysfs/port0/data_role")" = host ]
  [ "$(cat "$sysfs/port0/power_role")" = 'source [sink]' ]
  [ "$(cat "$sysfs/port0/port_type")" = '[dual] source sink' ]
  [ "$(cat "$sysfs/port0/preferred_role")" = '[none] source sink' ]
}

@test "typec policy: current-state parsing is idempotent when the coldplugged port is already host" {
  local sysfs="$BATS_TEST_TMPDIR/typec-idem"
  typec_fake_sysfs "$sysfs" 'source [sink]' '[host] device'

  run env CERALIVE_TYPEC_DT_ROOT="$BATS_TEST_TMPDIR" CERALIVE_TYPEC_CLASS_DIR="$sysfs" CERALIVE_TYPEC_WAIT=0 \
    bash "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"data_role=host — no data-role swap needed"* ]]
  [ "$(cat "$sysfs/port0/data_role")" = '[host] device' ]
}

@test "typec policy: DR_SWAP retries once, logs both attempts, then stops" {
  local sysfs="$BATS_TEST_TMPDIR/typec-bounded"
  typec_fake_sysfs "$sysfs" 'source [sink]' 'host [device]'

  run env CERALIVE_TYPEC_DT_ROOT="$BATS_TEST_TMPDIR" CERALIVE_TYPEC_CLASS_DIR="$sysfs" \
    CERALIVE_TYPEC_WAIT=0 CERALIVE_TYPEC_DATA_ROLE_WRITE=/dev/null \
    bash "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c 'DR_SWAP attempt [12]/2: requesting')" -eq 2 ]
  [[ "$output" == *"failed after 2 attempts"* ]]
}

@test "typec policy: only the guarded Rock function can write connector policy, never power_role" {
  local script="$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh"
  local outside="$BATS_TEST_TMPDIR/outside-rock"
  grep -Fq 'rock_back_power_correction() {' "$script"
  awk '
    /^rock_back_power_correction\(\) \{/ { inside=1 }
    !inside { print }
    inside && /^}/ { inside=0 }
  ' "$script" >"$outside"
  grep -Fq 'printf '\''%s\n'\'' host >"${DATA_ROLE_WRITE}"' "$outside"
  [ "$(grep -cE '>"\$\{[A-Z_]+\}"' "$outside")" -eq 1 ]
  run grep -E '>.*(POWER_ROLE|power_role)' "$script"
  [ "$status" -ne 0 ]
  run grep -E '>.*(port_type|preferred_role)' "$outside"
  [ "$status" -ne 0 ]
}

@test "typec policy: absent partner and unsettled role attributes are bounded clean no-ops" {
  local sysfs="$BATS_TEST_TMPDIR/typec-empty"
  mkdir -p "$sysfs/port0"

  run env CERALIVE_TYPEC_DT_ROOT="$BATS_TEST_TMPDIR" CERALIVE_TYPEC_CLASS_DIR="$sysfs" \
    bash "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no attached partner"* ]]

  mkdir -p "$sysfs/port0-partner"
  run env CERALIVE_TYPEC_DT_ROOT="$BATS_TEST_TMPDIR" CERALIVE_TYPEC_CLASS_DIR="$sysfs" CERALIVE_TYPEC_WAIT=0 \
    bash "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"role attributes did not settle within 0s"* ]]

  run env CERALIVE_TYPEC_DT_ROOT="$BATS_TEST_TMPDIR" CERALIVE_TYPEC_CLASS_DIR="$BATS_TEST_TMPDIR/typec-absent" \
    bash "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to inspect"* ]]
  grep -Fq 'deadline=$((SECONDS + WAIT_SECONDS))' "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh"
}

@test "typec policy: missing runtime source fails the build before anything is installed" {
  local unit_dir="$BATS_TEST_TMPDIR/typec-failclosed-units"
  local sbin_dir="$BATS_TEST_TMPDIR/typec-failclosed-sbin"
  local rules_dir="$BATS_TEST_TMPDIR/typec-failclosed-rules"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" \
    TYPEC_UNIT_DIR="$unit_dir" TYPEC_SBIN_DIR="$sbin_dir" TYPEC_RULES_DIR="$rules_dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_typec_policy"
  [ "$status" -ne 0 ]
  [[ "$output" == *"typec-policy script not found"* ]]
  [ ! -e "$unit_dir/ceralive-typec-policy.service" ]
  [ ! -e "$rules_dir/99-ceralive-typec-policy.rules" ]
}

@test "typec policy: missing recheck timer or service fails before installing any artifact" {
  local src="$BATS_TEST_TMPDIR/src" artifact
  mkdir -p "$src"
  cp "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh" \
    "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.service" \
    "$PIPELINE_DIR/mkosi/runtime/99-ceralive-typec-policy.rules" "$src/"
  for artifact in timer service; do
    if [ "$artifact" = service ]; then
      cp "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-recheck.timer" "$src/"
    fi
    run env CERALIVE_RUNTIME_SRC="$src" \
      TYPEC_UNIT_DIR="$BATS_TEST_TMPDIR/units" \
      TYPEC_SBIN_DIR="$BATS_TEST_TMPDIR/sbin" TYPEC_RULES_DIR="$BATS_TEST_TMPDIR/rules" \
      bash -c "source '$POSTINST_ENTRY'; setup_typec_policy"
    [ "$status" -ne 0 ]
    [[ "$output" == *"recheck $artifact not found"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/units" ]
    [ ! -e "$BATS_TEST_TMPDIR/sbin" ]
    [ ! -e "$BATS_TEST_TMPDIR/rules" ]
  done
}

@test "typec policy: adaptive policy setup is wired into configure_services" {
  run grep -E '^\s*setup_typec_policy$' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
}

# ===========================================================================
# 18e. Boot dead-weight masks — seven stock units that made an offline appliance
#      wait up to ~2 minutes and left it permanently `degraded`.
#      systemd-networkd{,.socket,-wait-online} can never be satisfied (NM owns
#      every link; networkctl reports all `unmanaged`), yet wait-online burned a
#      flat 120s inside network-online.target and held ceralive.service — the
#      CeraUI web UI on :80 — unreachable for 2 minutes after power-on.
#      systemd-machine-id-commit fails forever because OUR OWN migrate-data bind
#      mount satisfies its ConditionPathIsMountPoint while the bind source is real
#      ext4. Standalone dnsmasq.service always loses port 53 to systemd-resolved.
#      NetworkManager-wait-online additionally makes a normal no-uplink boot fail
#      after 60s even though this appliance is expected to establish links later.
#      chrony-wait blocks multi-user.target ~21s for NTP convergence nothing
#      orders itself after. These drive the SHIPPED function against a temp mask
#      dir (CERALIVE_MASK_UNIT_DIR) with a faithful `systemctl mask` stub — no
#      image boot, no hardware, UNIT scope.
# ===========================================================================

@test "boot unit masks: all seven unusable/blocking units are masked to /dev/null" {
  local bin="$BATS_TEST_TMPDIR/mask-bin"
  local calls="$BATS_TEST_TMPDIR/mask-calls"
  local dir="$BATS_TEST_TMPDIR/mask-units"
  rm -rf "$bin" "$calls" "$dir"
  mask_stub_bin "$bin"

  run env PATH="$bin:$PATH" MASK_CALLS="$calls" CERALIVE_MASK_UNIT_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; suppress_unusable_boot_units"
  [ "$status" -eq 0 ]

  local unit
  for unit in systemd-networkd.service systemd-networkd.socket \
              systemd-networkd-wait-online.service \
              NetworkManager-wait-online.service \
              systemd-machine-id-commit.service dnsmasq.service \
              chrony-wait.service; do
    [ -L "$dir/$unit" ]
    [ "$(readlink "$dir/$unit")" = "/dev/null" ]
  done
}

@test "boot unit masks: NetworkManager.service Also= cannot resurrect its masked wait-online unit" {
  # Debian's emitted NetworkManager.service enables its wait-online sibling through
  # [Install] Also=. NetworkManager itself must remain enabled, so the waiter's own
  # mask is the resurrection barrier. Use the emitted unit when a real rootfs is
  # present; otherwise keep the vendor premise explicit in a hermetic fixture.
  local emitted=""
  local candidate
  for candidate in \
    "$PIPELINE_DIR/mkosi/build/app/usr/lib/systemd/system/NetworkManager.service" \
    "$PIPELINE_DIR/mkosi/build/runtime/usr/lib/systemd/system/NetworkManager.service"; do
    if [ -f "$candidate" ]; then
      emitted="$candidate"
      break
    fi
  done
  if [ -z "$emitted" ]; then
    emitted="$BATS_TEST_TMPDIR/NetworkManager.service"
    cat >"$emitted" <<'EOF'
[Install]
WantedBy=multi-user.target
Also=NetworkManager-wait-online.service
EOF
  fi
  grep -Fq 'Also=NetworkManager-wait-online.service' "$emitted"

  local bin="$BATS_TEST_TMPDIR/mask-nm-also-bin"
  local calls="$BATS_TEST_TMPDIR/mask-nm-also-calls"
  local dir="$BATS_TEST_TMPDIR/mask-nm-also-units"
  rm -rf "$bin" "$calls" "$dir"
  mask_stub_bin "$bin"

  run env PATH="$bin:$PATH" MASK_CALLS="$calls" CERALIVE_MASK_UNIT_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; suppress_unusable_boot_units"
  [ "$status" -eq 0 ]
  [ -L "$dir/NetworkManager-wait-online.service" ]
  [ "$(readlink "$dir/NetworkManager-wait-online.service")" = /dev/null ]

  run env MASK_CALLS="$calls" CERALIVE_MASK_UNIT_DIR="$dir" \
    MASK_ENABLE_ALSO_UNIT=NetworkManager-wait-online.service \
    "$bin/systemctl" enable NetworkManager.service
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to enable masked Also= unit"* ]]
  [ "$(readlink "$dir/NetworkManager-wait-online.service")" = /dev/null ]
}

@test "boot unit masks: emitted rootfs has no hard dependency on NetworkManager wait-online" {
  local modeled="$BATS_TEST_TMPDIR/emitted-rootfs"
  local units="$modeled/etc/systemd/system"
  mkdir -p "$units"
  grep -R -h -E '^(After|Wants|Requires|Requisite|BindsTo)=' \
    "$PIPELINE_DIR/mkosi/runtime" \
    "$PIPELINE_DIR/mkosi/customize" \
    "$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot" \
    >"$units/first-party-emitted-directives.service"
  [ -s "$units/first-party-emitted-directives.service" ]
  ln -s /etc/systemd/system/first-party-emitted-directives.service \
    "$units/emitted-alias.service"

  scan_wait_online_hard_deps() {
    local root="$1"
    local dir rc
    local -a dirs=()
    for dir in "$root/etc/systemd/system" "$root/usr/lib/systemd/system" \
               "$root/lib/systemd/system"; do
      [ ! -d "$dir" ] || dirs+=("$dir")
    done
    [ "${#dirs[@]}" -gt 0 ] || return 2
    # Absolute unit aliases belong to the image, not the build host. Scan the
    # canonical files in all three unit directories without following aliases.
    grep -r -E \
      '^(Requires|Requisite|BindsTo)=.*NetworkManager-wait-online\.service([[:space:]]|$)' \
      "${dirs[@]}" >/dev/null 2>&1
    rc=$?
    [ "$rc" -eq 1 ]
  }

  ln -s /usr/lib/systemd/system/ceralive-offline-scan-fixture.service \
    "$units/ceralive-offline-scan-alias.service"
  run scan_wait_online_hard_deps "$modeled"
  [ "$status" -eq 0 ]
  run grep -R -E \
    '^(After|Wants|Requires|Requisite|BindsTo)=.*network-online\.target([[:space:]]|$)' \
    "$PIPELINE_DIR/mkosi/runtime" "$PIPELINE_DIR/mkosi/customize" \
    "$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  [ "$status" -eq 1 ]

  local emitted
  local -a emitted_roots=()
  if [ -n "${CERALIVE_ROOTFS_DIR:-}" ]; then
    emitted_roots+=("$CERALIVE_ROOTFS_DIR")
  else
    emitted_roots+=("$PIPELINE_DIR/mkosi/build/app" "$PIPELINE_DIR/mkosi/build/runtime")
  fi
  for emitted in "${emitted_roots[@]}"; do
    if [ -d "$emitted/etc/systemd/system" ] || [ -d "$emitted/usr/lib/systemd/system" ] \
      || [ -d "$emitted/lib/systemd/system" ]; then
      run scan_wait_online_hard_deps "$emitted"
      [ "$status" -eq 0 ]
    fi
  done

  printf 'Requires=NetworkManager-wait-online.service\n' \
    >>"$units/first-party-emitted-directives.service"
  run scan_wait_online_hard_deps "$modeled"
  [ "$status" -ne 0 ]
}

@test "boot unit masks: masking systemd-networkd.service itself closes the Also= resurrection path" {
  # Debian's 90-systemd.preset says `enable systemd-networkd.service` AND
  # `disable systemd-networkd-wait-online.service` — and the disable LOSES, because
  # systemd-networkd.service's [Install] carries
  # `Also=systemd-networkd-wait-online.service`, applied unconditionally by enable.
  # Masking the parent is what makes that Also= unreachable, so both must be masked.
  grep -Fq 'Also=systemd-networkd-wait-online.service' \
    "$PIPELINE_DIR/mkosi/build/runtime/usr/lib/systemd/system/systemd-networkd.service" \
    || skip "built runtime tree not present — Also= premise checked on the real unit only"

  local bin="$BATS_TEST_TMPDIR/mask-also-bin"
  local calls="$BATS_TEST_TMPDIR/mask-also-calls"
  local dir="$BATS_TEST_TMPDIR/mask-also-units"
  rm -rf "$bin" "$calls" "$dir"
  mask_stub_bin "$bin"

  run env PATH="$bin:$PATH" MASK_CALLS="$calls" CERALIVE_MASK_UNIT_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; suppress_unusable_boot_units"
  [ "$status" -eq 0 ]
  [ -L "$dir/systemd-networkd.service" ]
  [ -L "$dir/systemd-networkd-wait-online.service" ]
}

@test "boot unit masks: mask, NOT disable — first-boot preset-all would undo a disable" {
  # /etc/machine-id ships as the literal string `uninitialized`, so every freshly
  # flashed board is a systemd FIRST BOOT and PID 1 runs `preset-all`, re-applying
  # the vendor presets over anything this build merely disabled. `systemctl enable`
  # refuses to act on a masked unit, so only a mask survives.
  run grep -E '^\s*mask_service "\$\{svc\}"' "$POSTINST_LIB"
  [ "$status" -eq 0 ]

  local unit
  for unit in systemd-networkd systemd-networkd-wait-online NetworkManager-wait-online \
              systemd-machine-id-commit dnsmasq chrony-wait; do
    run grep -E "disable_service ${unit}" "$POSTINST_LIB"
    [ "$status" -ne 0 ]
  done
}

@test "boot unit masks: a mask that does not land FAILS the build (fail-closed, never silent)" {
  # A silently-ineffective mask ships the exact defect back to the fleet on an image
  # that otherwise builds, boots and passes every other gate — so the shipped
  # function VERIFIES the symlink instead of trusting the systemctl exit status.
  local bin="$BATS_TEST_TMPDIR/mask-noop-bin"
  local dir="$BATS_TEST_TMPDIR/mask-noop-units"
  rm -rf "$bin" "$dir"
  mkdir -p "$bin"
  cat >"$bin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$bin/systemctl"

  run env PATH="$bin:$PATH" CERALIVE_MASK_UNIT_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; suppress_unusable_boot_units"
  [ "$status" -ne 0 ]
  [[ "$output" == *"mask did not land"* ]]
  [ ! -e "$dir/systemd-networkd.service" ]
}

@test "boot unit masks: NEVER widen to NetworkManager.service, resolved, udevd or chronyd" {
  # NetworkManager is the only network stack; only its wait-online sibling is
  # structurally unusable. systemd-resolved owns :53 and the resolv.conf stub;
  # systemd-udevd's BUILT-IN net_setup_link (not networkd) applies the image's
  # wired eth0/eth1 .link files and the stock naming policy; chrony.service is the
  # NTP daemon itself — only its boot-blocking chrony-wait sibling may be masked.
  local bin="$BATS_TEST_TMPDIR/mask-scope-bin"
  local calls="$BATS_TEST_TMPDIR/mask-scope-calls"
  local dir="$BATS_TEST_TMPDIR/mask-scope-units"
  rm -rf "$bin" "$calls" "$dir"
  mask_stub_bin "$bin"

  run env PATH="$bin:$PATH" MASK_CALLS="$calls" CERALIVE_MASK_UNIT_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; suppress_unusable_boot_units"
  [ "$status" -eq 0 ]

  run grep -cE '^systemctl mask ' "$calls"
  [ "$output" -eq 7 ]

  run grep -E '^systemctl mask (NetworkManager|systemd-resolved|systemd-udevd|systemd-networkd-generator|chrony)\.(service|socket)$' "$calls"
  [ "$status" -ne 0 ]

  # The positive half: the units above are still ENABLED and the wired .link writer intact.
  run grep -E '^\s*for svc in systemd-resolved NetworkManager ModemManager chrony avahi-daemon' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
  run grep -F '/etc/systemd/network/10-ceralive-${role}.link' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
}

@test "boot unit masks: suppression is wired into configure_services" {
  # An unreferenced setup function is dead code — the 2-minute stall would ship.
  run grep -E '^\s*suppress_unusable_boot_units$' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
}

# REPLACED, NOT DELETED (todo 28) — the case that used to live here was
#
#   "BT policy: BlueALSA capture packages and the bluetooth enable state survive an
#    A/B OTA"
#
# and it asserted `bluez-alsa-utils` + `libasound2-plugin-bluez` PRESENT in
# shared.list, plus that `bluealsad` is never image-enabled. Its subject was
# removed from the image in the same change, so the assertion could not be kept:
# cerastream's ADR-0010 "BT manager exclusivity" makes BlueALSA and PipeWire's BlueZ
# backend mutually exclusive BY CONSTRUCTION — BlueZ permits exactly one provider of
# a Bluetooth audio profile — and states outright that there is no supported "both
# installed, one disabled" configuration, because a masked-unit arrangement is one
# apt upgrade away from unmasking itself.
#
# Every property the old case pinned is pinned below, inverted where the subject
# flipped and preserved verbatim where it did not:
#   * the two BlueALSA packages: present -> ABSENT (the swap itself)
#   * the replacement provider `libspa-0.2-bluetooth`: NEW, present
#   * `bluez` present: UNCHANGED — the adapter still needs bluetoothd
#   * bluetooth.service's image enable state surviving an A/B OTA: UNCHANGED
#   * `bluealsad` never image-enabled: KEPT, and now additionally proven by the
#     package being absent, so it cannot be enabled even by accident
# The old `bluealsad` negative is deliberately retained rather than deleted with the
# package: it is the assertion that would catch a partial revert that re-added the
# unit without the packages.
@test "BT policy: PipeWire's BlueZ backend REPLACES BlueALSA, and bluetooth's enable state survives an A/B OTA" {
  local packages="$BATS_TEST_TMPDIR/bluetooth-runtime-packages"
  sed 's/#.*//' "$PIPELINE_DIR/manifests/packages/shared.list" | awk 'NF { print $1 }' >"$packages"

  # The adapter half is untouched: without bluez there is no bluetoothd at all.
  local package
  for package in bluez libspa-0.2-bluetooth; do
    run grep -Fx "$package" "$packages"
    [ "$status" -eq 0 ]
  done

  # NEVER BOTH. The exclusivity is a packaging fact, so it is asserted on the
  # package set rather than on a unit's enable state.
  for package in bluez-alsa-utils libasound2-plugin-bluez; do
    run grep -Fx "$package" "$packages"
    [ "$status" -ne 0 ]
  done

  run grep -F 'disable_service cups.service' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
  run grep -F 'disable_service "bluetooth.service"' "$POSTINST_LIB"
  [ "$status" -ne 0 ]
  run grep -E '(enable_service|systemctl enable).*bluealsad' "$POSTINST_LIB"
  [ "$status" -ne 0 ]
}

# ===========================================================================
# 18f. Fan curve — the RK3588 package thermal zone ships `active` trips at 55 C
#      and 65 C plus `critical` at 115 C, so the pwm-fan stays silent through
#      idle (measured 46-52 C at rest on a Rock 5B+) and then snaps on audibly.
#      setup_fan_curve (postinst-lib.sh) installs a oneshot that LOWERS exactly
#      one value: the temperature of the FIRST `active` trip in the zone bound to
#      the pwm-fan cooling device. The kernel step_wise governor (live-proven to
#      auto-step cur_state 0 -> 1 at a real trip crossing and revert cleanly)
#      keeps doing all the actual fan control.
#
#      The fixture below deliberately numbers everything DIFFERENTLY from the
#      reference board — pwm-fan is cooling_device7 (not 4), the zone is
#      thermal_zone3 (not 0), it is the zone's cdev1 (not cdev0), and the first
#      `active` trip is index 1 behind a `critical` at index 0. A hardcoded index
#      anywhere in the discovery therefore fails these tests. No image boot, no
#      hardware, UNIT scope.
# ===========================================================================

@test "fan curve: the lowering script + boot unit are installed and enabled" {
  local unit_dir="$BATS_TEST_TMPDIR/fan-units"
  local sbin_dir="$BATS_TEST_TMPDIR/fan-sbin"
  local bin="$BATS_TEST_TMPDIR/fan-bin"
  local calls="$BATS_TEST_TMPDIR/fan-calls"
  mkdir -p "$bin"
  cat >"$bin/systemctl" <<'SH'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$FAN_CALLS"
exit 0
SH
  chmod +x "$bin/systemctl"

  run env PATH="$bin:$PATH" FAN_CALLS="$calls" \
    CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" \
    FAN_CURVE_UNIT_DIR="$unit_dir" FAN_CURVE_SBIN_DIR="$sbin_dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_fan_curve"
  [ "$status" -eq 0 ]
  [ -x "$sbin_dir/ceralive-fan-curve" ]
  [ -f "$unit_dir/ceralive-fan-curve.service" ]

  run cat "$calls"
  [ "$status" -eq 0 ]
  [[ "$output" == *"enable ceralive-fan-curve.service"* ]]
}

@test "fan curve: discovery is generic — pwm-fan is found at ANY cooling_device/zone/cdev/trip index" {
  # Reference hardware is cooling_device4 in thermal_zone0; this fixture is
  # cooling_device7 in thermal_zone3 at cdev1 with the first active trip at
  # index 1. Any hardcoded index fails here.
  local sysfs="$BATS_TEST_TMPDIR/fan-generic"
  fan_fake_thermal "$sysfs"

  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cooling_device7"* ]]
  [[ "$output" == *"thermal_zone3"* ]]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_1_temp")" = "45000" ]

  # And no executable line in the shipped script may name a concrete index.
  run bash -c "grep -vE '^[[:space:]]*#' '$(FAN_SCRIPT)' | grep -E 'thermal_zone[0-9]|cooling_device[0-9]'"
  [ "$status" -ne 0 ]
}

@test "fan curve: ONLY the first active trip moves — critical and every other trip are untouched" {
  # This is the core safety property. `critical` at 115 C is the board's last
  # line of defence; the second `active` trip and the decoy zone's own active
  # trip are equally out of scope.
  local sysfs="$BATS_TEST_TMPDIR/fan-scope"
  fan_fake_thermal "$sysfs"

  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]

  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_0_temp")" = "115000" ]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_2_temp")" = "65000" ]
  [ "$(fan_attr "$sysfs/thermal_zone0/trip_point_0_temp")" = "70000" ]
  [ "$(fan_attr "$sysfs/thermal_zone0/trip_point_1_temp")" = "115000" ]

  # Nothing else in the tree may have been written either.
  [ "$(fan_attr "$sysfs/thermal_zone3/mode")" = "enabled" ]
  [ "$(fan_attr "$sysfs/thermal_zone0/mode")" = "enabled" ]
  [ "$(fan_attr "$sysfs/cooling_device7/cur_state")" = "0" ]
}

@test "fan curve: the script never writes mode/cur_state/pwm and runs no polling loop" {
  # Disabling a zone would ALSO disable its critical trip; driving cur_state or
  # the hwmon pwm node means owning the fan forever. The kernel governor already
  # works — this unit only moves the threshold it acts on.
  local script unit
  script="$(FAN_SCRIPT)"
  unit="$(FAN_UNIT)"

  # No executable line may even MENTION the attributes that would take ownership
  # of the fan or switch the zone off (and with it the 115 C critical trip).
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -E '(cur_state|emul_temp|/mode|pwm1)'"
  [ "$status" -ne 0 ]

  # A oneshot that exits, never a resident monitor or a timer.
  grep -Eq '^Type=oneshot$' "$unit"
  run grep -E '^(Type=(simple|notify|exec)|Restart=(always|on-failure))' "$unit"
  [ "$status" -ne 0 ]
  run grep -E '^(OnCalendar|OnUnitActiveSec)=' "$unit"
  [ "$status" -ne 0 ]

  # Exactly ONE sysfs write exists in the whole script, and it is the trip temp.
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -cE '>\"\\\$\{temp_attr\}\"'"
  [ "$output" -eq 1 ]
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -cE '^[^#]*>[[:space:]]*\"?\\\$\{(THERMAL_DIR|zone|temp_attr)'"
  [ "$output" -eq 1 ]
}

@test "fan curve: a board with no pwm-fan cooling device is an informational no-op, not a failure" {
  # x86-minipc has a populated /sys/class/thermal (ACPI) and no pwm-fan at all.
  local sysfs="$BATS_TEST_TMPDIR/fan-nofan"
  rm -rf "$sysfs"
  mkdir -p "$sysfs/cooling_device0" "$sysfs/thermal_zone0"
  printf 'Processor\n' >"$sysfs/cooling_device0/type"
  printf 'acpitz\n' >"$sysfs/thermal_zone0/type"
  ln -s ../cooling_device0 "$sysfs/thermal_zone0/cdev0"
  printf 'active\n' >"$sysfs/thermal_zone0/trip_point_0_type"
  printf '80000\n' >"$sysfs/thermal_zone0/trip_point_0_temp"

  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" CERALIVE_FAN_WAIT=1 bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no fan to re-curve"* ]]
  [ "$(fan_attr "$sysfs/thermal_zone0/trip_point_0_temp")" = "80000" ]

  # A board with no thermal class at all is equally a clean no-op.
  run env CERALIVE_FAN_THERMAL_DIR="$BATS_TEST_TMPDIR/fan-absent" bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no thermal class"* ]]

  # The wait is a deadline-bounded poll, not a bare fixed settle constant.
  grep -Fq 'deadline=$((SECONDS + WAIT_SECONDS))' "$(FAN_SCRIPT)"
}

@test "fan curve: a pwm-fan zone with no active trip is skipped, never failed or force-written" {
  local sysfs="$BATS_TEST_TMPDIR/fan-noactive"
  fan_fake_thermal "$sysfs"
  printf 'passive\n' >"$sysfs/thermal_zone3/trip_point_1_type"
  printf 'passive\n' >"$sysfs/thermal_zone3/trip_point_2_type"

  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"declares no 'active' trip"* ]]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_0_temp")" = "115000" ]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_1_temp")" = "55000" ]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_2_temp")" = "65000" ]
}

@test "fan curve: lowering is idempotent and can only ever LOWER, never raise" {
  local sysfs="$BATS_TEST_TMPDIR/fan-idem"
  fan_fake_thermal "$sysfs"

  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_1_temp")" = "45000" ]

  # Second run: no error, no rewrite, and it says so.
  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"at or below"* ]]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_1_temp")" = "45000" ]

  # An operator (or a future DT) that already set a COOLER trip keeps it.
  printf '38000\n' >"$sysfs/thermal_zone3/trip_point_1_temp"
  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_1_temp")" = "38000" ]
}

@test "fan curve: the threshold is one named constant, defaulting to 45000 m°C and band-clamped" {
  # 45 C sits just under the 46-52 C idle band measured on a Rock 5B+, so the fan
  # idles gently instead of waiting for the stock 55 C. It is a named constant
  # precisely so it can be retuned without touching the discovery logic.
  grep -Eq '^FAN_TRIP_MILLICELSIUS="\$\{CERALIVE_FAN_TRIP_MILLIC:-45000\}"$' "$(FAN_SCRIPT)"

  local sysfs="$BATS_TEST_TMPDIR/fan-tunable"
  fan_fake_thermal "$sysfs"
  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" CERALIVE_FAN_TRIP_MILLIC=50000 bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_1_temp")" = "50000" ]

  # A value anywhere near the 115 C critical trip would defeat the whole point.
  fan_fake_thermal "$sysfs"
  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" CERALIVE_FAN_TRIP_MILLIC=110000 bash "$(FAN_SCRIPT)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"outside the accepted"* ]]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_1_temp")" = "55000" ]

  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" CERALIVE_FAN_TRIP_MILLIC=forty bash "$(FAN_SCRIPT)"
  [ "$status" -ne 0 ]
}

@test "fan curve: a write the kernel ACCEPTS but ignores FAILS loudly (read-back verified)" {
  # The observable shape of a thermal core that takes the write and then clamps
  # or discards it: a `cat` double keeps answering the stale value, so the write
  # succeeds and the read-back disagrees. Silently reporting that as success is
  # exactly how a fan fix ships without ever having changed anything.
  local sysfs="$BATS_TEST_TMPDIR/fan-stale"
  local bin="$BATS_TEST_TMPDIR/fan-stale-bin"
  fan_fake_thermal "$sysfs"
  mkdir -p "$bin"
  cat >"$bin/cat" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    */trip_point_1_temp) printf '55000\n'; exit 0 ;;
  esac
done
exec "$(PATH=/usr/bin:/bin command -v cat)" "$@"
SH
  chmod +x "$bin/cat"

  run env PATH="$bin:$PATH" CERALIVE_FAN_THERMAL_DIR="$sysfs" bash "$(FAN_SCRIPT)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"after accepting a write"* ]]
}

@test "fan curve: an unwritable or nonsensical trip WARNs and exits 0 (RO is a legal ABI configuration)" {
  # `trip_point_Y_temp` is documented "RO, Optional" in
  # Documentation/ABI/testing/sysfs-class-thermal, so a zone whose driver offers
  # no setter is a LEGAL configuration — the board keeps its stock curve and
  # nothing is broken. That must never become a failed unit on every boot.
  local sysfs="$BATS_TEST_TMPDIR/fan-nonnumeric"
  fan_fake_thermal "$sysfs"
  ln -sf /dev/null "$sysfs/thermal_zone3/trip_point_1_temp"

  run env CERALIVE_FAN_THERMAL_DIR="$sysfs" bash "$(FAN_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not a temperature"* ]]
  [ "$(fan_attr "$sysfs/thermal_zone3/trip_point_0_temp")" = "115000" ]

  if [ "$(id -u)" -ne 0 ]; then
    local ro="$BATS_TEST_TMPDIR/fan-readonly"
    fan_fake_thermal "$ro"
    chmod 0444 "$ro/thermal_zone3/trip_point_1_temp"
    run env CERALIVE_FAN_THERMAL_DIR="$ro" bash "$(FAN_SCRIPT)"
    [ "$status" -eq 0 ]
    [[ "$output" == *"refused the write"* ]]
    [ "$(fan_attr "$ro/thermal_zone3/trip_point_1_temp")" = "55000" ]
  fi
}

@test "fan curve: missing runtime source FAILS the build (fail-closed, nothing installed)" {
  local unit_dir="$BATS_TEST_TMPDIR/fan-failclosed-units"
  local sbin_dir="$BATS_TEST_TMPDIR/fan-failclosed-sbin"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" \
    FAN_CURVE_UNIT_DIR="$unit_dir" FAN_CURVE_SBIN_DIR="$sbin_dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_fan_curve"
  [ "$status" -ne 0 ]
  [[ "$output" == *"fan-curve script not found"* ]]
  [ ! -e "$unit_dir/ceralive-fan-curve.service" ]
}

@test "fan curve: the fix is wired into configure_services and registered in the drift gate" {
  # An unreferenced setup function is dead code — the silent-until-55C fan ships.
  run grep -E '^\s*setup_fan_curve$' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
  # Standalone-artifact idiom: defined once in postinst-lib.sh, never inlined.
  grep -Fq 'setup_fan_curve' "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  run grep -cE '^setup_fan_curve\(\) \{' "$POSTINST_LIB"
  [ "$output" -eq 1 ]
}

# ===========================================================================
# 18g. Status LEDs — the board's indicator LEDs are registered by the kernel and
#      then left completely unconfigured (`trigger = [none]`, `brightness = 0`),
#      so a headless appliance gives its operator no visual feedback at all.
#      setup_led_status (postinst-lib.sh) installs a oneshot that assigns the
#      FIRST discovered indicator LED the `heartbeat` trigger and the SECOND the
#      `mmc1` trigger, and writes nothing else — never `brightness`, which would
#      fight the trigger it just installed.
#
#      The reference board (Orange Pi 5 Plus) names its LEDs `blue:indicator-1`
#      (gpio-leds), `green:indicator-2` (pwm-leds) and `mmc0::` (the MMC host's
#      own, already-working activity LED). The fixture below deliberately uses
#      DIFFERENT names — `amber:status-a`, `white:status-b`, `mmc2::` and a
#      `red:power` decoy — so any hardcoded LED name, and any `mmc0`-literal
#      exclusion, fails these tests. Note the fixture's sort order is also not
#      the discovery order of the names it stands in for. No image boot, no
#      hardware, UNIT scope.
# ===========================================================================

@test "led status: the trigger script + boot unit are installed and enabled" {
  local unit_dir="$BATS_TEST_TMPDIR/led-units"
  local sbin_dir="$BATS_TEST_TMPDIR/led-sbin"
  local bin="$BATS_TEST_TMPDIR/led-bin"
  local calls="$BATS_TEST_TMPDIR/led-calls"
  mkdir -p "$bin"
  cat >"$bin/systemctl" <<'SH'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$LED_CALLS"
exit 0
SH
  chmod +x "$bin/systemctl"

  run env PATH="$bin:$PATH" LED_CALLS="$calls" \
    CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" \
    LED_STATUS_UNIT_DIR="$unit_dir" LED_STATUS_SBIN_DIR="$sbin_dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_led_status"
  [ "$status" -eq 0 ]
  [ -x "$sbin_dir/ceralive-led-status" ]
  [ -f "$unit_dir/ceralive-led-status.service" ]

  run cat "$calls"
  [ "$status" -eq 0 ]
  [[ "$output" == *"enable ceralive-led-status.service"* ]]
}

@test "led status: discovery is generic — indicator LEDs are found under ANY name" {
  # The reference board is blue:indicator-1 / green:indicator-2; this fixture is
  # amber:status-a / white:status-b. Any hardcoded name fails here.
  local sysfs="$BATS_TEST_TMPDIR/led-generic"
  led_fake_class "$sysfs"

  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$(LED_SCRIPT)"
  [ "$status" -eq 0 ]
  [ "$(led_attr "$sysfs/amber:status-a/trigger")" = "heartbeat" ]
  [ "$(led_attr "$sysfs/white:status-b/trigger")" = "mmc1" ]

  # And no executable line in the shipped script may name a concrete LED, a
  # concrete LED index, or the reference board's vendor DTS labels.
  run bash -c "grep -vE '^[[:space:]]*#' '$(LED_SCRIPT)' | grep -E 'indicator-[0-9]|blue:|green:|mmc0|led[0-9]'"
  [ "$status" -ne 0 ]
}

@test "led status: the kernel's own mmc* LED and a power indicator are never touched" {
  # mmc0::/mmc1:: are the MMC core's activity LEDs — already working, kernel
  # managed, and not indicator LEDs. A power-rail LED must keep meaning "powered".
  local sysfs="$BATS_TEST_TMPDIR/led-reserved"
  led_fake_class "$sysfs"

  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$(LED_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"mmc2::"* ]]
  [[ "$output" == *"red:power"* ]]

  [ "$(led_attr "$sysfs/mmc2::/trigger")" = "nonerfkill-anyheartbeat[mmc2]mmc1" ]
  [ "$(led_attr "$sysfs/red:power/trigger")" = "[none]rfkill-anyheartbeatmmc0mmc1" ]
  [ "$(led_attr "$sysfs/mmc2::/brightness")" = "0" ]
  [ "$(led_attr "$sysfs/red:power/brightness")" = "1" ]
}

@test "led status: brightness is NEVER written and the unit runs no polling loop" {
  # Assigning a trigger hands the LED to the kernel; writing brightness
  # afterwards fights the very trigger just installed — the same
  # "kernel does 100% of the driving" rule ceralive-fan-curve follows.
  local script unit sysfs
  script="$(LED_SCRIPT)"
  unit="$(LED_UNIT)"
  sysfs="$BATS_TEST_TMPDIR/led-nobrightness"
  led_fake_class "$sysfs"

  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$script"
  [ "$status" -eq 0 ]
  [ "$(led_attr "$sysfs/amber:status-a/brightness")" = "0" ]
  [ "$(led_attr "$sysfs/white:status-b/brightness")" = "0" ]

  # The script never even constructs a brightness path.
  run grep -F '/brightness' "$script"
  [ "$status" -ne 0 ]

  # Exactly ONE sysfs write exists in the whole script, and it is the trigger.
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -cE '>\"\\\$\{trigger_attr\}\"'"
  [ "$output" -eq 1 ]
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -cE '^[^#]*>[[:space:]]*\"?\\\$\{(LED_CLASS_DIR|led|trigger_attr)'"
  [ "$output" -eq 1 ]

  # A oneshot that exits, never a resident monitor or a timer.
  grep -Eq '^Type=oneshot$' "$unit"
  run grep -E '^(Type=(simple|notify|exec)|Restart=(always|on-failure))' "$unit"
  [ "$status" -ne 0 ]
  run grep -E '^(OnCalendar|OnUnitActiveSec)=' "$unit"
  [ "$status" -ne 0 ]
  # Nothing consumes an LED trigger, so this must not sit on any unit's
  # critical path — a board with no LEDs would pay the bounded wait for nothing.
  run grep -E '^Before=' "$unit"
  [ "$status" -ne 0 ]
}

@test "led status: zero, one and more-than-two LED boards are all informational no-ops" {
  local script sysfs
  script="$(LED_SCRIPT)"

  # No LED class at all (a board or kernel without CONFIG_LEDS_CLASS).
  run env CERALIVE_LED_CLASS_DIR="$BATS_TEST_TMPDIR/led-absent" bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no LED class"* ]]

  # An empty LED class.
  sysfs="$BATS_TEST_TMPDIR/led-empty"
  rm -rf "$sysfs"; mkdir -p "$sysfs"
  run env CERALIVE_LED_CLASS_DIR="$sysfs" CERALIVE_LED_WAIT=1 bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no LEDs under"* ]]

  # Only kernel-managed/reserved LEDs — nothing free to configure.
  sysfs="$BATS_TEST_TMPDIR/led-onlymmc"
  rm -rf "$sysfs"; mkdir -p "$sysfs/mmc1::"
  printf 'none [mmc1] heartbeat\n' >"$sysfs/mmc1::/trigger"
  run env CERALIVE_LED_CLASS_DIR="$sysfs" CERALIVE_LED_WAIT=1 bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kernel-managed or reserved"* ]]
  [ "$(led_attr "$sysfs/mmc1::/trigger")" = "none[mmc1]heartbeat" ]

  # Exactly one free LED: it gets the heartbeat and the policy simply runs out.
  sysfs="$BATS_TEST_TMPDIR/led-one"
  rm -rf "$sysfs"; mkdir -p "$sysfs/violet:lonely"
  printf '[none] heartbeat mmc1\n' >"$sysfs/violet:lonely/trigger"
  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$script"
  [ "$status" -eq 0 ]
  [ "$(led_attr "$sysfs/violet:lonely/trigger")" = "heartbeat" ]

  # Three free LEDs: the first two are assigned, the surplus is logged and left
  # exactly as the kernel set it.
  sysfs="$BATS_TEST_TMPDIR/led-three"
  led_fake_class "$sysfs"
  mkdir -p "$sysfs/zzz:spare"
  printf '[none] heartbeat mmc1\n' >"$sysfs/zzz:spare/trigger"
  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no trigger left in the policy"* ]]
  [ "$(led_attr "$sysfs/amber:status-a/trigger")" = "heartbeat" ]
  [ "$(led_attr "$sysfs/white:status-b/trigger")" = "mmc1" ]
  [ "$(led_attr "$sysfs/zzz:spare/trigger")" = "[none]heartbeatmmc1" ]

  # The wait is a deadline-bounded poll, not a bare fixed settle constant.
  grep -Fq 'deadline=$((SECONDS + WAIT_SECONDS))' "$script"
}

@test "led status: an LED that already has a trigger is never re-pointed (idempotent)" {
  local sysfs="$BATS_TEST_TMPDIR/led-idem"
  led_fake_class "$sysfs"

  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$(LED_SCRIPT)"
  [ "$status" -eq 0 ]

  # Re-render the trigger files the way real sysfs does — the whole menu with
  # the active entry in brackets. A naive literal compare is never true here,
# which is the bracket trap ceralive-typec-policy documents for role attributes.
  printf 'none rfkill-any [heartbeat] mmc0 mmc1\n' >"$sysfs/amber:status-a/trigger"
  printf 'none rfkill-any heartbeat mmc0 [mmc1]\n' >"$sysfs/white:status-b/trigger"

  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$(LED_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already driven by the 'heartbeat' trigger"* ]]
  [[ "$output" == *"already driven by the 'mmc1' trigger"* ]]
  [ "$(led_attr "$sysfs/amber:status-a/trigger")" = "nonerfkill-any[heartbeat]mmc0mmc1" ]

  # An operator (or a device tree default-trigger) that already claimed an LED
  # for something else keeps it.
  printf 'none [panic] heartbeat mmc1\n' >"$sysfs/amber:status-a/trigger"
  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$(LED_SCRIPT)"
  [ "$status" -eq 0 ]
  [ "$(led_attr "$sysfs/amber:status-a/trigger")" = "none[panic]heartbeatmmc1" ]
}

@test "led status: a trigger this kernel does not offer is skipped, never forced" {
  # The trigger menu is the kernel's own answer about what it supports; writing
  # a name that is not in it just yields EINVAL and a failed unit on every boot.
  local sysfs="$BATS_TEST_TMPDIR/led-notoffered"
  led_fake_class "$sysfs"
  printf '[none] rfkill-any usbport\n' >"$sysfs/amber:status-a/trigger"
  printf '[none] rfkill-any usbport heartbeat\n' >"$sysfs/white:status-b/trigger"

  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$(LED_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"does not offer a 'heartbeat' trigger"* ]]
  [[ "$output" == *"does not offer a 'mmc1' trigger"* ]]
  [ "$(led_attr "$sysfs/amber:status-a/trigger")" = "[none]rfkill-anyusbport" ]
  [ "$(led_attr "$sysfs/white:status-b/trigger")" = "[none]rfkill-anyusbportheartbeat" ]
}

@test "led status: a write the kernel ACCEPTS but ignores FAILS loudly (read-back verified)" {
  # The observable shape of an LED core that takes the write and then discards
  # it: `cat` keeps answering the stale menu, so the write succeeds and the
  # read-back disagrees. Reporting that as success is exactly how an LED fix
  # ships without ever having lit anything.
  local sysfs="$BATS_TEST_TMPDIR/led-stale"
  local bin="$BATS_TEST_TMPDIR/led-stale-bin"
  led_fake_class "$sysfs"
  mkdir -p "$bin"
  cat >"$bin/cat" <<'SH'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    */amber:status-a/trigger) printf '[none] heartbeat mmc0 mmc1\n'; exit 0 ;;
  esac
done
exec "$(PATH=/usr/bin:/bin command -v cat)" "$@"
SH
  chmod +x "$bin/cat"

  run env PATH="$bin:$PATH" CERALIVE_LED_CLASS_DIR="$sysfs" bash "$(LED_SCRIPT)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"after accepting a write"* ]]
}

@test "led status: an unwritable trigger WARNs and exits 0 (a dark LED is the state it shipped in)" {
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores file permissions"; fi
  local sysfs="$BATS_TEST_TMPDIR/led-readonly"
  led_fake_class "$sysfs"
  chmod 0444 "$sysfs/amber:status-a/trigger"

  run env CERALIVE_LED_CLASS_DIR="$sysfs" bash "$(LED_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"refused the write"* ]]
  [ "$(led_attr "$sysfs/amber:status-a/trigger")" = "[none]rfkill-anykbd-scrolllockheartbeatmmc0mmc1usbport" ]
  # The second LED is still configured — one bad node is not a reason to stop.
  [ "$(led_attr "$sysfs/white:status-b/trigger")" = "mmc1" ]
}

@test "led status: missing runtime source FAILS the build (fail-closed, nothing installed)" {
  local unit_dir="$BATS_TEST_TMPDIR/led-failclosed-units"
  local sbin_dir="$BATS_TEST_TMPDIR/led-failclosed-sbin"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" \
    LED_STATUS_UNIT_DIR="$unit_dir" LED_STATUS_SBIN_DIR="$sbin_dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_led_status"
  [ "$status" -ne 0 ]
  [[ "$output" == *"led-status script not found"* ]]
  [ ! -e "$unit_dir/ceralive-led-status.service" ]
}

@test "led status: the fix is wired into configure_services and registered in the drift gate" {
  # An unreferenced setup function is dead code — the dark LEDs ship.
  run grep -E '^\s*setup_led_status$' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
  # Standalone-artifact idiom: defined once in postinst-lib.sh, never inlined.
  grep -Fq 'setup_led_status' "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  run grep -cE '^setup_led_status\(\) \{' "$POSTINST_LIB"
  [ "$output" -eq 1 ]
}

# ===========================================================================
# 29. Fan kick-start — setup_fan_curve fixed WHEN the pwm-fan is asked to spin;
#     this covers the fact that the state it is asked INTO is too weak to start
#     it from a dead stop. Measured on a live Orange Pi 5 Plus, the first active
#     state is 70/255 (~27.5% duty): enough to sustain a turning rotor, not
#     enough to break stiction on a stopped one, so the fan sits energised and
#     stalled until someone nudges it by hand.
#
#     ceralive-fan-kickstart.service watches the pwm-fan cooling device's own
#     cur_state for a 0 -> nonzero transition and, on that edge only, drives it
#     to max_state for a bounded window before writing the governor's own
#     commanded state straight back.
#
#     THE RESTORE IS THE LOAD-BEARING PART AND THESE TESTS PIN IT. On this
#     kernel a userspace cur_state write is STICKY, not self-correcting:
#     cur_state_store never clears cdev->updated, thermal_cdev_update()
#     short-circuits while that flag is set, and step_wise clears it only when
#     its computed target CHANGES. "Write max_state and let the governor's next
#     poll fix it" would therefore leave the fan at full speed for as long as
#     the temperature stayed inside one trip band.
#
#     Unlike every other unit in this family this one is RESIDENT, not a boot
#     oneshot, because the fan returns to state 0 and re-enters an active state
#     many times over a device's uptime and every re-entry is a fresh dead start.
#
#     The reference board is cooling_device4 with max_state 4 and cooling-levels
#     `0 70 75 80 100`. The fixture below deliberately uses cooling_device6 with
#     max_state 6 behind a decoy CPUFreq cooling_device2, so any hardcoded index
#     and any hand-invented "100%" kick value fails these tests. No image boot,
#     no hardware, UNIT scope.
# ===========================================================================

@test "fan kickstart: the monitor script + unit are installed and enabled" {
  local unit_dir="$BATS_TEST_TMPDIR/fk-units"
  local sbin_dir="$BATS_TEST_TMPDIR/fk-sbin"
  local bin="$BATS_TEST_TMPDIR/fk-bin"
  local calls="$BATS_TEST_TMPDIR/fk-calls"
  mkdir -p "$bin"
  cat >"$bin/systemctl" <<'SH'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$FK_CALLS"
exit 0
SH
  chmod +x "$bin/systemctl"

  run env PATH="$bin:$PATH" FK_CALLS="$calls" \
    CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" \
    FAN_KICKSTART_UNIT_DIR="$unit_dir" FAN_KICKSTART_SBIN_DIR="$sbin_dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_fan_kickstart"
  [ "$status" -eq 0 ]
  [ -x "$sbin_dir/ceralive-fan-kickstart" ]
  [ -f "$unit_dir/ceralive-fan-kickstart.service" ]

  run cat "$calls"
  [ "$status" -eq 0 ]
  [[ "$output" == *"enable ceralive-fan-kickstart.service"* ]]
}

@test "fan kickstart: a genuine 0 -> nonzero edge kicks to the REAL max_state, then restores" {
  # The reference board's max_state is 4; this fixture's is 6. A kick value that
  # is a hand-invented "100%", a hardcoded 4, or anything but this device's own
  # max_state fails here.
  local sysfs="$BATS_TEST_TMPDIR/fk-edge"
  local timeline="$BATS_TEST_TMPDIR/fk-edge-timeline"
  fankick_fake_thermal "$sysfs" 6 0

  run fankick_run "$sysfs" 800 16 \
    FANKICK_GOVERNOR_STATES=1 FANKICK_TIMELINE="$timeline"
  [ "$status" -eq 0 ]

  [[ "$output" == *"nudging to state 6"* ]]
  [[ "$output" == *"max_state"* ]]
  # It kicked: max_state was actually observed on the device mid-run.
  grep -qx '6' "$timeline"
  # It restored: the governor's own commanded state is what is left behind.
  [[ "$output" == *"state 1 handed back"* ]]
  [ "$(fankick_attr "$sysfs/cooling_device6/cur_state")" = "1" ]
  # The decoy CPUFreq cooling device was never touched.
  [ "$(fankick_attr "$sysfs/cooling_device2/cur_state")" = "0" ]
}

@test "fan kickstart: the kick is BOUNDED — it ends on its own timer, not on a governor decision" {
  # The whole safety argument. A kick that outlived its window would sit at full
  # PWM until the temperature left the trip band, because a userspace cur_state
  # write is sticky against this kernel's governor.
  local sysfs="$BATS_TEST_TMPDIR/fk-bounded"
  local timeline="$BATS_TEST_TMPDIR/fk-bounded-timeline"
  fankick_fake_thermal "$sysfs" 6 0

  run fankick_run "$sysfs" 500 20 \
    FANKICK_GOVERNOR_STATES=2 FANKICK_TIMELINE="$timeline"
  [ "$status" -eq 0 ]

  # Nothing external ever moved it off max_state, so if it is not at max_state
  # by the end, the monitor's own bounded window is what ended the kick.
  [ "$(fankick_attr "$sysfs/cooling_device6/cur_state")" = "2" ]
  # And the full-PWM period really was a period, not the whole run.
  local at_max total
  at_max="$(grep -cx '6' "$timeline" || true)"
  total="$(grep -cx '[0-9]*' "$timeline" || true)"
  [ "$at_max" -ge 1 ]
  [ "$at_max" -lt "$total" ]

  # Structurally: exactly ONE sleep spans the kick, and its length comes from a
  # validated, band-clamped constant rather than a literal.
  run bash -c "grep -vE '^[[:space:]]*#' '$(FANKICK_SCRIPT)' | grep -cE '^[[:space:]]*sleep \"\\\$\{KICK_SECONDS\}\"'"
  [ "$output" -eq 1 ]
  run fankick_run "$sysfs" 60000 4
  [ "$status" -ne 0 ]
  [[ "$output" == *"outside the accepted"* ]]
}

@test "fan kickstart: nonzero -> nonzero NEVER fires — no re-kick while the fan is already turning" {
  # The governor climbing 1 -> 3 under its own control must not be interrupted,
  # and a poll tick that simply re-observes an active fan must not re-kick.
  local sysfs="$BATS_TEST_TMPDIR/fk-nonzero"
  fankick_fake_thermal "$sysfs" 6 1

  run fankick_run "$sysfs" 300 12 FANKICK_GOVERNOR_STATES=3
  [ "$status" -eq 0 ]
  [[ "$output" != *"nudging"* ]]
  [ "$(fankick_attr "$sysfs/cooling_device6/cur_state")" = "3" ]
}

@test "fan kickstart: nonzero -> 0 NEVER fires — a fan being shut off is not a dead start" {
  local sysfs="$BATS_TEST_TMPDIR/fk-tozero"
  fankick_fake_thermal "$sysfs" 6 2

  run fankick_run "$sysfs" 300 12 FANKICK_GOVERNOR_STATES=0
  [ "$status" -eq 0 ]
  [[ "$output" != *"nudging"* ]]
  [ "$(fankick_attr "$sysfs/cooling_device6/cur_state")" = "0" ]
}

@test "fan kickstart: 0 -> max_state NEVER fires — the governor already commands full PWM" {
  # There is no room to kick above the target, so a write would be pointless.
  # Same skip condition upstream's in-driver version uses (it boosts only when
  # the target duty is BELOW the from-stopped duty).
  local sysfs="$BATS_TEST_TMPDIR/fk-atmax"
  fankick_fake_thermal "$sysfs" 6 0

  run fankick_run "$sysfs" 300 12 FANKICK_GOVERNOR_STATES=6
  [ "$status" -eq 0 ]
  [[ "$output" != *"nudging"* ]]
  [ "$(fankick_attr "$sysfs/cooling_device6/cur_state")" = "6" ]
}

@test "fan kickstart: priming means a monitor that STARTS on an already-spinning fan does not kick" {
  # Restart=on-failure and a mid-life restart must not produce a spurious nudge:
  # the previous state is seeded from the device, never assumed to be 0.
  local sysfs="$BATS_TEST_TMPDIR/fk-prime"
  fankick_fake_thermal "$sysfs" 6 2

  run fankick_run "$sysfs" 300 6
  [ "$status" -eq 0 ]
  [[ "$output" == *"currently state 2"* ]]
  [[ "$output" != *"nudging"* ]]
  [ "$(fankick_attr "$sysfs/cooling_device6/cur_state")" = "2" ]
}

@test "fan kickstart: a governor decision made DURING the kick wins — it is not overwritten by the restore" {
  local sysfs="$BATS_TEST_TMPDIR/fk-race" timeline="$BATS_TEST_TMPDIR/fk-race-timeline"
  local attr="$sysfs/cooling_device6/cur_state" out
  fankick_fake_thermal "$sysfs" 6 0

  run fankick_run "$sysfs" 2500 30 \
    FANKICK_GOVERNOR_STATES=1 FANKICK_DURING_KICK=4 FANKICK_TIMELINE="$timeline"
  out="$output"
  [ "$status" -eq 0 ]
  [[ "$out" == *"currently state 0"* ]]
  grep -qx '6' "$timeline"
  [[ "$out" == *"nudging to state 6"* ]]
  [[ "$out" == *"re-asserted state 4"* ]]
  [[ "$out" != *"state 1 handed back"* ]]
  [ "$(fankick_attr "$attr")" = "4" ]
}

@test "fan kickstart: it re-kicks on EVERY cooldown/reheat cycle — this is why it is not a oneshot" {
  local sysfs="$BATS_TEST_TMPDIR/fk-cycles"
  fankick_fake_thermal "$sysfs" 6 0

  run fankick_run "$sysfs" 300 26 FANKICK_GOVERNOR_STATES="1 0 1"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c 'nudging to state 6')" -eq 2 ]
}

@test "fan kickstart: discovery is generic and the kick value is READ, never a literal" {
  local script
  script="$(FANKICK_SCRIPT)"

  # No executable line may name a concrete index, the hwmon node, or a trip point.
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -E 'thermal_zone[0-9]|cooling_device[0-9]|hwmon'"
  [ "$status" -ne 0 ]

  # It selects the device by the exact `pwm-fan` type string and reads max_state.
  grep -Fq 'readonly WANTED_CDEV_TYPE="pwm-fan"' "$script"
  grep -Fq 'read_attr "${cdev}/max_state"' "$script"

  # cur_state is written exactly twice — the kick and the restore — and BOTH
  # values are variable references, so no hand-invented "100%" can creep in.
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -cE 'write_attr \"\\\$\{cdev\}/cur_state\"'"
  [ "$output" -eq 2 ]
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -E 'write_attr \"\\\$\{cdev\}/cur_state\" \"[0-9]'"
  [ "$status" -ne 0 ]
}

@test "fan kickstart: the governor is nudged, never replaced — no pwm1, no mode, no trip writes" {
  # Writing the hwmon pwm nodes means owning the fan forever (including across
  # suspend and shutdown); writing thermal_zone*/mode would also disable that
  # zone's critical trip. Both are out of bounds, exactly as for the fan curve.
  local script
  script="$(FANKICK_SCRIPT)"
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -E '(pwm1|pwm1_enable|/mode|trip_point|emul_temp)'"
  [ "$status" -ne 0 ]

  # And it must not reach for the fan curve's own artifacts.
  run bash -c "grep -vE '^[[:space:]]*#' '$script' | grep -E 'ceralive-fan-curve'"
  [ "$status" -ne 0 ]
}

@test "fan kickstart: the restore write is present and is NOT deletable as redundant" {
  # A userspace cur_state write is sticky against this kernel's governor
  # (cur_state_store leaves cdev->updated set, thermal_cdev_update()
  # short-circuits on it, step_wise clears it only when its target changes), so
  # the restore is the only thing that ends the kick. Pin both the code and the
  # explanation, because the tempting "simplification" is to delete it.
  local script
  script="$(FANKICK_SCRIPT)"
  grep -Fq 'write_attr "${cdev}/cur_state" "${edge_states[i]}"' "$script"
  grep -q 'STICKY' "$script"
  grep -q 'cdev->updated' "$script"
}

@test "fan kickstart: a board with no pwm-fan cooling device is an informational no-op" {
  # x86-minipc has a populated ACPI thermal tree and no pwm-fan at all.
  local sysfs="$BATS_TEST_TMPDIR/fk-nofan"
  rm -rf "$sysfs"
  mkdir -p "$sysfs/cooling_device0"
  printf 'Processor\n' >"$sysfs/cooling_device0/type"
  printf '0\n' >"$sysfs/cooling_device0/max_state"

  run env CERALIVE_FAN_KICK_THERMAL_DIR="$sysfs" CERALIVE_FAN_KICK_WAIT=1 \
    bash "$(FANKICK_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no fan to kick-start"* ]]

  # A board with no thermal class at all is equally a clean no-op.
  run env CERALIVE_FAN_KICK_THERMAL_DIR="$BATS_TEST_TMPDIR/fk-absent" \
    bash "$(FANKICK_SCRIPT)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no thermal class"* ]]

  # The wait is a deadline-bounded poll, not a bare fixed settle constant.
  grep -Fq 'deadline=$(( SECONDS + WAIT_SECONDS ))' "$(FANKICK_SCRIPT)"
}

@test "fan kickstart: a single-active-state board is skipped — there is nothing to kick above" {
  # max_state == 1 means the only active state IS max_state, so entering it
  # already commands full PWM and a kick would be a pointless write.
  local sysfs="$BATS_TEST_TMPDIR/fk-single"
  fankick_fake_thermal "$sysfs" 1 0

  # MAX_CYCLES is a hang guard, not part of the contract: this run is supposed to
  # exit at discovery. Without it a regression that drops the skip would leave the
  # resident monitor looping forever and this test would hang instead of failing.
  run fankick_run "$sysfs" 300 6
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to kick above"* ]]
  [[ "$output" != *"nudging"* ]]
  [ "$(fankick_attr "$sysfs/cooling_device6/cur_state")" = "0" ]
}

@test "fan kickstart: the unit is RESIDENT (Type=exec + Restart=on-failure), not a oneshot" {
  # The fan re-enters an active state many times over a device's uptime, so a
  # boot oneshot would fix only the first dead start.
  local unit
  unit="$(FANKICK_UNIT)"
  grep -Eq '^Type=exec$' "$unit"
  grep -Eq '^Restart=on-failure$' "$unit"
  grep -Eq '^RestartSec=' "$unit"

  # NOT a oneshot, and NOT Restart=always: the script exits 0 on purpose on a
  # board with no fan, and `always` would respawn that in a hot loop forever.
  run grep -E '^Type=oneshot$' "$unit"
  [ "$status" -ne 0 ]
  run grep -E '^Restart=always$' "$unit"
  [ "$status" -ne 0 ]

  # Hardening must not remount /sys read-only — that would break the one write
  # this unit exists to make.
  run grep -E '^ProtectKernelTunables=yes$' "$unit"
  [ "$status" -ne 0 ]
}

@test "fan kickstart: missing runtime source FAILS the build (fail-closed, nothing installed)" {
  local unit_dir="$BATS_TEST_TMPDIR/fk-failclosed-units"
  local sbin_dir="$BATS_TEST_TMPDIR/fk-failclosed-sbin"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/fk-empty-src" \
    FAN_KICKSTART_UNIT_DIR="$unit_dir" FAN_KICKSTART_SBIN_DIR="$sbin_dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_fan_kickstart"
  [ "$status" -ne 0 ]
  [[ "$output" == *"fan-kickstart script not found"* ]]
  [ ! -e "$unit_dir/ceralive-fan-kickstart.service" ]
}

@test "fan kickstart: the fix is wired into configure_services and registered in the drift gate" {
  # An unreferenced setup function is dead code — the stalling fan ships.
  run grep -E '^\s*setup_fan_kickstart$' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
  # Standalone-artifact idiom: defined once in postinst-lib.sh, never inlined.
  grep -Fq 'setup_fan_kickstart' "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  run grep -cE '^setup_fan_kickstart\(\) \{' "$POSTINST_LIB"
  [ "$output" -eq 1 ]

  # It is ADDITIVE to setup_fan_curve, which must remain untouched and separate.
  run grep -cE '^setup_fan_curve\(\) \{' "$POSTINST_LIB"
  [ "$output" -eq 1 ]
}

# ===========================================================================
# 30. System-mode PipeWire (todo 28, cerastream ADR-0010).
#
#     The device shares ONE capture card between the always-on audio-meter
#     sidecar and the live program-audio leg. ALSA hands out one capture handle
#     per card, so the ALSA arm has to arbitrate them with the ADR-0007 lease;
#     PipeWire multiplexes the device so both hold it at once. Adopting it means
#     the image must supply a daemon that Debian ships NO SYSTEM UNIT FOR — the
#     `pipewire` and `wireplumber` packages carry
#     /usr/lib/systemd/user/* and nothing else — on a board with no login
#     session, no seat and no XDG_RUNTIME_DIR.
#
#     setup_pipewire_system_mode (postinst.d/services.sh) is what closes that:
#     a dedicated non-root system user, a fixed 0750 runtime dir declared once in
#     tmpfiles.d, a 0660 group-permissioned socket, RT limits granted by the units
#     themselves rather than by rtkit, a headless WirePlumber profile, and the
#     packaged USER units masked so exactly one PipeWire exists.
#
#     These drive the SHIPPED installer and the SHIPPED artifacts against temp
#     directories with stubbed systemctl/useradd — no image boot, no hardware,
#     UNIT scope. The fixture deliberately places every destination somewhere
#     other than its production path, so a hardcoded /etc path fails.
# ===========================================================================

# pw_install_env — run setup_pipewire_system_mode against a scratch sysroot.
# Every install destination is redirected, and `useradd`/`getent`/`id`/`systemctl`
# are stubbed so the function can be exercised unprivileged.
pw_install_env() {
  local root="$1"
  mkdir -p "$root/bin" "$root/passwd.d"
  : >"$root/calls"
  : >"$root/passwd.d/users"
  : >"$root/passwd.d/groups"

  cat >"$root/bin/systemctl" <<'SH'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >>"$PW_CALLS"
exit 0
SH
  cat >"$root/bin/getent" <<'SH'
#!/usr/bin/env bash
case "$1" in
  passwd) grep -qxF "$2" "$PW_USERS" ;;
  group)  grep -qxF "$2" "$PW_GROUPS" ;;
  *) exit 2 ;;
esac
SH
  cat >"$root/bin/useradd" <<'SH'
#!/usr/bin/env bash
printf 'useradd %s\n' "$*" >>"$PW_CALLS"
printf '%s\n' "${!#}" >>"$PW_USERS"
SH
  cat >"$root/bin/groupadd" <<'SH'
#!/usr/bin/env bash
printf 'groupadd %s\n' "$*" >>"$PW_CALLS"
printf '%s\n' "${!#}" >>"$PW_GROUPS"
SH
  cat >"$root/bin/id" <<'SH'
#!/usr/bin/env bash
# Non-zero uid: the whole point of the check the function performs.
printf '%s\n' "${PW_FAKE_UID:-970}"
SH
  chmod +x "$root/bin/"*
}

# pw_run — invoke the shipped installer with every destination redirected.
pw_run() {
  local root="$1"
  env PATH="$root/bin:$PATH" \
    PW_CALLS="$root/calls" PW_USERS="$root/passwd.d/users" PW_GROUPS="$root/passwd.d/groups" \
    PW_FAKE_UID="${PW_FAKE_UID:-970}" \
    CERALIVE_RUNTIME_SRC="${PW_RUNTIME_SRC:-$PIPELINE_DIR/mkosi/runtime}" \
    PIPEWIRE_UNIT_DIR="$root/etc/systemd/system" \
    PIPEWIRE_USER_UNIT_DIR="$root/etc/systemd/user" \
    PIPEWIRE_CONF_DIR="$root/etc/pipewire/pipewire.conf.d" \
    WIREPLUMBER_CONF_DIR="$root/etc/wireplumber/wireplumber.conf.d" \
    PIPEWIRE_TMPFILES_DIR="$root/etc/tmpfiles.d" \
    PIPEWIRE_DBUS_DIR="$root/etc/dbus-1/system.d" \
    CERASTREAM_PIPEWIRE_DROPIN_DIR="$root/etc/systemd/system/cerastream.service.d" \
    CERALIVE_LIBEXEC_DIR="$root/usr/libexec/ceralive" \
    bash -c "source '$POSTINST_ENTRY'; setup_pipewire_system_mode"
}

PW_RUNTIME_DIR() { printf '%s' "${PW_RUNTIME_SRC:-$PIPELINE_DIR/mkosi/runtime}/pipewire"; }

@test "pipewire: the trixie-native package set is present and BlueALSA is gone from shared.list" {
  # Package NAMES and their exclusivity, asserted on the one file that decides the
  # runtime package set. The versions themselves are recorded in shared.list's own
  # comment block after being resolved against a real trixie arm64 index — notably
  # wireplumber 0.5.8-2, which does NOT follow PipeWire's 1.4.2 version family.
  local packages="$BATS_TEST_TMPDIR/pw-runtime-packages"
  sed 's/#.*//' "$PIPELINE_DIR/manifests/packages/shared.list" | awk 'NF { print $1 }' >"$packages"

  local package
  for package in pipewire wireplumber pipewire-alsa gstreamer1.0-pipewire libspa-0.2-bluetooth; do
    run grep -Fx "$package" "$packages"
    [ "$status" -eq 0 ]
  done

  # BT-MANAGER EXCLUSIVITY (ADR-0010). Never both, in either direction.
  for package in bluez-alsa-utils libasound2-plugin-bluez; do
    run grep -Fx "$package" "$packages"
    [ "$status" -ne 0 ]
  done

  # No network/zeroconf sound-server packages either — the configuration half of
  # the no-network rule (pipewire.service carries the structural half).
  for package in pipewire-pulse pipewire-jack pipewire-zeroconf; do
    run grep -Fx "$package" "$packages"
    [ "$status" -ne 0 ]
  done

  # pipewire-alsa Conflicts: pulseaudio, and the runtime layer installs shared.list
  # plus the debug delta as ONE apt transaction — so a surviving pulseaudio entry
  # would break every debug build.
  run grep -Fx pulseaudio <(active_pkgs_of "$PIPELINE_DIR/manifests/packages/development.delta.list")
  [ "$status" -ne 0 ]
}

@test "pipewire: every system-mode artifact is installed and all three units are enabled" {
  local root="$BATS_TEST_TMPDIR/pw-install"
  pw_install_env "$root"
  run pw_run "$root"
  [ "$status" -eq 0 ]

  [ -f "$root/etc/systemd/system/pipewire.socket" ]
  [ -f "$root/etc/systemd/system/pipewire.service" ]
  [ -f "$root/etc/systemd/system/wireplumber.service" ]
  [ -f "$root/etc/pipewire/pipewire.conf.d/10-ceralive-system.conf" ]
  [ -f "$root/etc/wireplumber/wireplumber.conf.d/10-ceralive-headless.conf" ]
  [ -f "$root/etc/tmpfiles.d/ceralive-pipewire.conf" ]
  [ -f "$root/etc/dbus-1/system.d/ceralive-pipewire-bluez.conf" ]
  [ -f "$root/etc/systemd/system/cerastream.service.d/40-pipewire.conf" ]
  local helper="$root/usr/libexec/ceralive/ceralive-audio-reprobe"
  [ "$(stat -c %a "$helper")" = 755 ]
  [ "$(stat -c %u "$helper")" = "$EUID" ]
  cmp "$PIPELINE_DIR/mkosi/runtime/ceralive-audio-reprobe.sh" "$helper"

  run cat "$root/calls"
  [ "$status" -eq 0 ]
  [[ "$output" == *"enable pipewire.socket"* ]]
  [[ "$output" == *"enable pipewire.service"* ]]
  [[ "$output" == *"enable wireplumber.service"* ]]
}

hdmi_fixture() {
  root="$BATS_TEST_TMPDIR/first-lock"
  pw_install_env "$root"
  pw_run "$root"
  unit="$root/etc/systemd/system/ceralive-hdmi-audio.service"
  watcher="$root/usr/libexec/ceralive/ceralive-hdmi-audio"
  mkdir -p "$root/sys/card7" "$root/sys/card2" "$root/proc/HDMIIN/pcm0c/sub0"
  printf 'HDMIIN\n' >"$root/sys/card7/id"
  printf 'Analog\n' >"$root/sys/card2/id"
  printf '0\n' >"$root/tick"
  cat >"$root/bin/sleep" <<'SH'
#!/bin/bash
before=$(<"$ROOT/tick")
t=$((before + $1))
if [[ ${CASE:-} == start ]] && (( before < 12 && t >= 12 )); then
  echo 12 >"$ROOT/tick"
  "$ROOT/usr/libexec/ceralive/ceralive-audio-reprobe" HDMIIN
  echo "$?" >"$ROOT/start"
fi
(( t <= 105 )) || exit 1
echo "$t" >"$ROOT/tick"
if (( t == 4 || t == 5 )); then echo RUNNING; else echo closed; fi >"$ROOT/proc/HDMIIN/pcm0c/sub0/status"
SH
  cat >"$root/bin/date" <<'SH'
#!/bin/bash
echo $((1700000000 + $(<"$ROOT/tick")))
SH
  cat >"$root/bin/v4l2-ctl" <<'SH'
#!/bin/bash
[[ "$*" == '-d /dev/hdmirx --query-dv-timings' ]] || exit 1
t=$(<"$ROOT/tick")
(( t >= 3 )) || exit 1
if [[ ${CASE:-} == flap ]] && (( t >= 45 && t < 55 )); then exit 1; fi
echo 'Active width: 1920'
SH
  cat >"$root/bin/pw-cli" <<'SH'
#!/bin/bash
case "$*" in
  'ls Node')
    echo ' node.name = "alsa_input.platform-sound.stereo-fallback"'
    if [[ ${EXISTING:-} == node ]]; then echo ' node.name = "alsa_input.platform-hdmi-receiver-sound.stereo-fallback"'; fi ;;
  'ls Device')
    printf ' id 11, type PipeWire:Interface:Device/3\n device.name = "alsa_card.platform-sound"\n'
    printf ' id 40, type PipeWire:Interface:Device/3\n device.name = "alsa_card.platform-hdmi-receiver-sound"\n' ;;
  'enum-params 40 Profile')
    echo '    Prop: key Spa:Pod:Object:Param:Profile:name (2), flags 00000000'
    if [[ -e "$ROOT/ready" ]]; then echo '      String "input:stereo-fallback"'; else echo '      String "off"'; fi ;;
  'enum-params 40 EnumProfile')
    echo '      String "off"'
    echo '      String "pro-audio"'
    if [[ -e "$ROOT/ready" || ${EXISTING:-} == profile ]]; then echo '      String "input:stereo-fallback"'; fi ;;
  *) exit 1 ;;
esac
SH
  cat >"$root/bin/udevadm" <<'SH'
#!/bin/bash
t=$(<"$ROOT/tick")
echo "$t $*" >>"$ROOT/events"
if [[ ${CASE:-} == overlap && "$*" == *--action=remove* && ! -e "$ROOT/join" ]]; then
  : >"$ROOT/join"
  "$ROOT/usr/libexec/ceralive/ceralive-audio-reprobe" HDMIIN
  echo "$?" >"$ROOT/join"
fi
if [[ "$*" == *--action=change* ]] && (( t >= ${AUDIO_AT:-0} )); then touch "$ROOT/ready"; fi
SH
  chmod +x "$root/bin/"*
  watch=(env PATH="$root/bin:$PATH" ROOT="$root" CERALIVE_AUDIO_SYSFS_ROOT="$root/sys"
    CERALIVE_AUDIO_RUN_DIR="$root/run" CERALIVE_ASOUND_ROOT="$root/proc" timeout 5 "$watcher")
}

@test "pipewire: a saved Start can reprobe when audio arrives after a passive miss" {
  hdmi_fixture
  CASE=start AUDIO_AT=11 run "${watch[@]}"
  [ "$(<"$root/start")" = 0 ]
  [ "$status" -eq 0 ]
  [ -e "$root/ready" ]
  [ "$(awk '/--action=change/{print $1}' "$root/events")" = $'8\n12' ]
  [ "$(<"$root/run/audio-reprobe-HDMIIN.stamp.passive")" = 1700000008 ]
  [ "$(<"$root/run/audio-reprobe-HDMIIN.stamp")" = 1700000012 ]
}

@test "pipewire: Start joins an in-flight passive reprobe without another remove" {
  hdmi_fixture
  CASE=overlap run "${watch[@]}"
  [ "$(<"$root/join")" = 0 ]
  [ "$status" -eq 0 ]
  [ ! -e "$root/run/audio-reprobe-HDMIIN.stamp" ]
  [ "$(wc -l <"$root/events")" -eq 3 ]
}

@test "pipewire: a reconnect during the second cooldown restores passive discovery" {
  hdmi_fixture
  CASE=flap AUDIO_AT=55 run "${watch[@]}"
  [ -e "$root/ready" ]
  [ "$status" -eq 0 ]
  awk '/--action=change/ { if (n && $1-last < 30) exit 1; last=$1; n++ }
       END { if (n != 3 || last < 55) exit 1 }' "$root/events"
}

@test "pipewire: uninterrupted video without audio stops after two passive attempts" {
  hdmi_fixture
  AUDIO_AT=999 run "${watch[@]}"
  [ "$status" -eq 1 ]
  (( $(<"$root/tick") >= 100 ))
  [ "$(grep -c -- '--action=change' "$root/events")" -eq 2 ]
}

@test "pipewire: first HDMI lock after a silent boot reprobes only parked, unused HDMIIN before Start" {
  hdmi_fixture
  for existing in node profile; do
    EXISTING="$existing" run "${watch[@]}"
    [ "$status" -eq 0 ]
    [ ! -e "$root/events" ]
    echo 0 >"$root/tick"
  done
  run "${watch[@]}"
  [ "$status" -eq 0 ]
  local tick
  read -r tick _ <"$root/events"
  (( tick > 5 ))
  for action in remove add change; do
    echo "$tick trigger --action=$action --subsystem-match=sound --sysname-match=card7"
  done | diff -u - "$root/events"
  grep -Fq 'enable ceralive-hdmi-audio.service' "$root/calls"
  grep -Fxq 'ExecStart=/usr/libexec/ceralive/ceralive-hdmi-audio' "$unit"
  grep -Fxq 'WantedBy=wireplumber.service' "$unit"
}

@test "pipewire: the daemon runs as a DEDICATED non-root system user, created fail-closed" {
  local root="$BATS_TEST_TMPDIR/pw-user"
  pw_install_env "$root"
  run pw_run "$root"
  [ "$status" -eq 0 ]

  # Created with a real system identity, no home and no shell.
  run cat "$root/calls"
  [ "$status" -eq 0 ]
  [[ "$output" == *"useradd --system"* ]]
  [[ "$output" == *"--shell /usr/sbin/nologin"* ]]
  [[ "$output" == *"--no-create-home"* ]]

  # Both units run AS that user, and neither carries User=root.
  local unit
  for unit in pipewire.service wireplumber.service; do
    grep -Eq '^User=pipewire$'  "$root/etc/systemd/system/$unit"
    grep -Eq '^Group=pipewire$' "$root/etc/systemd/system/$unit"
    run grep -Eq '^User=root$' "$root/etc/systemd/system/$unit"
    [ "$status" -ne 0 ]
    # /dev/snd is GROUP="audio" MODE="0664" — a supplementary group, never a
    # capability and never root.
    grep -Eq '^SupplementaryGroups=audio$' "$root/etc/systemd/system/$unit"
  done

  # Idempotent: a second run must not try to create the user again.
  : >"$root/calls"
  run pw_run "$root"
  [ "$status" -eq 0 ]
  run grep -c '^useradd ' "$root/calls"
  [ "$output" -eq 0 ]
}

@test "pipewire: a user that resolves to uid 0 FAILS the build (fail-closed, never a root audio daemon)" {
  # The failure this guards is silent by nature: systemd would happily run the
  # daemon as root and everything would appear to work, with the security posture
  # quietly gone. So the uid is checked, not just the existence.
  local root="$BATS_TEST_TMPDIR/pw-rootuser"
  pw_install_env "$root"
  PW_FAKE_UID=0 run pw_run "$root"
  [ "$status" -ne 0 ]
  [[ "$output" == *"must never run as root"* ]]
}

@test "pipewire: the socket is group-permissioned at a FIXED runtime dir, never world-accessible" {
  local sock="$(PW_RUNTIME_DIR)/pipewire.socket"
  local tmpf="$(PW_RUNTIME_DIR)/ceralive-pipewire.tmpfiles.conf"

  # A FIXED system runtime dir, not $XDG_RUNTIME_DIR — there is no session here.
  grep -Eq '^ListenStream=/run/pipewire/pipewire-0$' "$sock"
  grep -Eq '^SocketUser=pipewire$'  "$sock"
  grep -Eq '^SocketGroup=pipewire$' "$sock"
  # 0660: admits the group, refuses everyone else. A 0666 socket would let ANY
  # local process enumerate and open the operator's capture devices.
  grep -Eq '^SocketMode=0660$' "$sock"
  run grep -E '^SocketMode=0(6|7)(6|7)(6|7)$' "$sock"
  [ "$status" -ne 0 ]

  # The directory's mode is declared exactly ONCE, and it is not world-traversable.
  grep -Eq '^d /run/pipewire 0750 pipewire pipewire' "$tmpf"
  run grep -E '^d /run/pipewire 07(5|7)5' "$tmpf"
  [ "$status" -ne 0 ]

  # The client half of the same path. Without it a system service resolves no
  # runtime dir at all and cannot connect, while the daemon sits healthy.
  grep -Fq 'Environment=PIPEWIRE_RUNTIME_DIR=/run/pipewire' \
    "$(PW_RUNTIME_DIR)/ceralive-cerastream-pipewire.dropin.conf"
  grep -Fq 'core.name   = pipewire-0' "$(PW_RUNTIME_DIR)/10-ceralive-system.conf"
}

@test "pipewire: RT scheduling comes from the unit's own limits — no rtkit, no PAM" {
  local unit="$(PW_RUNTIME_DIR)/pipewire.service"
  # module-rt's own defaults are rt.prio 88 / rt.time 200000 / nice -11; the unit
  # grants exactly those, so the module never asks for more than it is given.
  grep -Eq '^LimitRTPRIO=88$'        "$unit"
  grep -Eq '^LimitRTTIME=200000$'    "$unit"
  grep -Eq '^LimitMEMLOCK=infinity$' "$unit"
  grep -Eq '^LimitNICE=-11$'         "$unit"

  # rtkit is a D-Bus service wanting polkit and a session; this board has neither,
  # so it is neither installed nor referenced.
  run grep -Fx rtkit <(active_pkgs_of "$PIPELINE_DIR/manifests/packages/shared.list")
  [ "$status" -ne 0 ]
  run grep -riE 'rtkit' "$(PW_RUNTIME_DIR)/pipewire.service" "$(PW_RUNTIME_DIR)/10-ceralive-system.conf"
  [ "$status" -eq 0 ]  # mentioned only in prose, which the next line pins
  run grep -E '^[^#]*rtkit' "$(PW_RUNTIME_DIR)/10-ceralive-system.conf"
  [ "$status" -ne 0 ]

  # THE TRAP: pipewire-bin ships /etc/security/limits.d/25-pw-rlimits.conf granting
  # the same values to @pipewire, and pam_limits does not apply to a systemd
  # service. Nothing here may depend on that file.
  run grep -rE '^[^#]*limits\.d' "$(PW_RUNTIME_DIR)"
  [ "$status" -ne 0 ]
}

@test "pipewire: no network or zeroconf modules — structurally, not just by omission" {
  local unit
  for unit in pipewire.service wireplumber.service; do
    local f="$(PW_RUNTIME_DIR)/$unit"
    # AF_INET/AF_INET6 are absent, so a network module could not open a socket even
    # if a future config drift loaded one.
    grep -Eq '^RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_BLUETOOTH$' "$f"
    grep -Eq '^IPAddressDeny=any$' "$f"
    # AF_BLUETOOTH is load-bearing: the BlueZ backend's SCO/A2DP transports are
    # PF_BLUETOOTH sockets, and dropping it fails silently rather than loudly.
    grep -Fq 'AF_BLUETOOTH' "$f"
    # PrivateDevices=yes would hide /dev/snd, which is the entire job.
    run grep -Eq '^PrivateDevices=yes$' "$f"
    [ "$status" -ne 0 ]
  done

  # No executable line in either config may name a network/discovery module.
  run bash -c "grep -hvE '^[[:space:]]*#' '$(PW_RUNTIME_DIR)/10-ceralive-system.conf' '$(PW_RUNTIME_DIR)/10-ceralive-headless.conf' | grep -iE 'zeroconf|avahi|rtp|raop|pulse-tunnel|protocol-simple|roc-'"
  [ "$status" -ne 0 ]
}

@test "pipewire: the session manager is its OWN unit, never pipewire.conf context.exec" {
  # pipewire.conf(5): starting the session manager from context.exec "has been
  # demoted to development aid ... Avoid [it] in production". ADR-0010 §3 pins it.
  local wp="$(PW_RUNTIME_DIR)/wireplumber.service"
  grep -Eq '^ExecStart=/usr/bin/wireplumber$' "$wp"
  grep -Eq '^BindsTo=pipewire.service$' "$wp"
  run bash -c "grep -vE '^[[:space:]]*#' '$(PW_RUNTIME_DIR)/10-ceralive-system.conf' | grep -E 'context\.exec'"
  [ "$status" -ne 0 ]

  # Drop-in ARRAY sections are APPENDED, not merged — a context.modules block here
  # would load module-rt a SECOND time rather than reconfigure the first.
  run bash -c "grep -vE '^[[:space:]]*#' '$(PW_RUNTIME_DIR)/10-ceralive-system.conf' | grep -E 'context\.modules'"
  [ "$status" -ne 0 ]
}

@test "pipewire: image fragments leave capture clocking to the engine" {
  local fragment
  for fragment in 10-ceralive-system.conf 10-ceralive-headless.conf; do
    # The engine joins the stock Dummy-Driver through stream-properties. Image
    # objects or device rules must not compete with that clock or its resampler.
    run python3 "$BATS_TEST_DIRNAME/lib/pipewire-clock-contract.py" ownership \
      "$(PW_RUNTIME_DIR)/$fragment"
    printf '%s: %s\n' "$fragment" "$output"
    [ "$status" -eq 0 ]
  done
}

@test "pipewire: the default graph rate stays at 48000 with no alternate rates" {
  local checker="$BATS_TEST_DIRNAME/lib/pipewire-clock-contract.py"
  local system="$(PW_RUNTIME_DIR)/10-ceralive-system.conf"
  local headless="$(PW_RUNTIME_DIR)/10-ceralive-headless.conf"
  run python3 "$checker" rate "$system" "$headless"
  [ "$status" -eq 0 ]
  [ "$output" = 48000 ]
  run python3 "$checker" allowed-rates "$system" "$headless"
  [ "$status" -eq 0 ]
  [ "$output" = '[48000]' ]
}

@test "pipewire: rate guard rejects inline overrides and retains declaration history" {
  local checker="$BATS_TEST_DIRNAME/lib/pipewire-clock-contract.py"
  local fixture="$BATS_TEST_TMPDIR/rate.conf" override
  local valid='context.properties = { default.clock.rate = 48000 default.clock.allowed-rates = [ 48000 ] }'
  for override in \
    'context.properties = { default.clock.rate = 44100 default.clock.allowed-rates = [ 44100 ] }' \
    'context.properties = { default.clock.rate = 48000 default.clock.allowed-rates = [ 48000 44100 ] }' \
    'rules = [ { actions = { update-props = { "default.clock.rate": 44100 } } } ]'; do
    printf '%s\n%s\n' "$valid" "$override" >"$fixture"
    run python3 "$checker" rate "$fixture"
    [ "$status" -ne 0 ]
    [[ "$output" == *44100* ]]
    # Restoring 48000 later must not hide the earlier bad declaration.
    printf '%s\n' "$valid" >>"$fixture"
    run python3 "$checker" rate "$fixture"
    [ "$status" -ne 0 ]
    [[ "$output" == *44100* ]]
  done
  # A later section replaces the earlier one: both effective fields are required.
  printf '%s\ncontext.properties = { default.clock.rate = 48000 }\n' "$valid" >"$fixture"
  run python3 "$checker" allowed-rates "$fixture"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Effective default.clock.allowed-rates"* ]]
}

@test "pipewire: rate guard checks the other fragment and ignores commented overrides" {
  local checker="$BATS_TEST_DIRNAME/lib/pipewire-clock-contract.py"
  local system="$BATS_TEST_TMPDIR/system.conf" headless="$BATS_TEST_TMPDIR/headless.conf"
  printf '%s\n' 'context.properties={default.clock.rate=48000 default.clock.allowed-rates=[48000]}' >"$system"
  printf '%s\n' '# default.clock.rate = 44100' 'rules = [ { default.clock.allowed-rates = [44100] } ]' >"$headless"
  run python3 "$checker" rate "$system" "$headless"
  [ "$status" -ne 0 ]
  [[ "$output" == *"default.clock.allowed-rates"*44100* ]]
}

@test "pipewire: ownership guard rejects every forbidden key across SPA assignment forms" {
  local checker="$BATS_TEST_DIRNAME/lib/pipewire-clock-contract.py"
  local fixture="$BATS_TEST_TMPDIR/ownership.conf" key value declaration
  for key in context.objects node.group priority.driver node.driver resample.disable node.force-rate node.lock-rate; do
    case "$key" in
      context.objects) value='[]' ;;
      node.group) value='pipewire.dummy' ;;
      *) value=0 ;;
    esac
    for declaration in "$key $value" "\"$key\": $value" "$key=$value" \
      "$(printf '\"%s\"\n  =\n  %s' "$key" "$value")"; do
      printf 'rules = [ { actions = { update-props = { %s } } } ]\n' "$declaration" >"$fixture"
      run python3 "$checker" ownership "$fixture"
      [ "$status" -ne 0 ]
      [[ "$output" == *"image sets $key"* ]]
    done
  done
  printf '%s\n' '"\u0070riority.driver" = 0' >"$fixture"
  run python3 "$checker" ownership "$fixture"
  [ "$status" -ne 0 ]
  [[ "$output" == *"image sets priority.driver"* ]]
}

@test "pipewire: packaged driver guard requires direct properties in the actual args" {
  local checker="$BATS_TEST_DIRNAME/lib/pipewire-clock-contract.py"
  local fixture="$BATS_TEST_TMPDIR/driver.conf" properties
  local markers='factory.name=support.node.driver node.name=Dummy-Driver node.group=pipewire.dummy'
  for properties in \
    "unused = { $markers }" \
    "args = { unused = { $markers } }" \
    'args = { factory.name=support.node.driver node.name=Dummy-Driver node.group=pipewire.wrong }'; do
    printf 'context.objects = [ { factory=spa-node-factory %s } ]\n' "$properties" >"$fixture"
    run python3 "$checker" driver "$fixture"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Missing Dummy-Driver args"* ]]
  done
}

@test "pipewire: clock guards accept realistic reformatting and benign comments" {
  local checker="$BATS_TEST_DIRNAME/lib/pipewire-clock-contract.py"
  local fragment="$BATS_TEST_TMPDIR/benign.conf" packaged="$BATS_TEST_TMPDIR/packaged.conf"
  cat >"$fragment" <<'CONF'
# context.objects = [] priority.driver 0 node.group = pipewire.dummy
# node.driver true resample.disable true node.force-rate 44100 node.lock-rate true
"context.properties": {
  "default.clock.rate"=48000 # A compact assignment keeps the same rate.
  "default.clock.allowed-rates"
    =
    [48000]
  node.description = "priority.driver # context.objects"
}
# default.clock.rate=44100 default.clock.allowed-rates=[44100]
CONF
  run python3 "$checker" ownership "$fragment"
  [ "$status" -eq 0 ]
  run python3 "$checker" rate "$fragment"
  [ "$status" -eq 0 ]
  [ "$output" = 48000 ]
  run python3 "$checker" allowed-rates "$fragment"
  [ "$status" -eq 0 ]
  [ "$output" = '[48000]' ]
  cat >"$packaged" <<'CONF'
"context.objects": [
  {
    factory spa-node-factory
    # unused = { node.name = Dummy-Driver } is only a comment.
    "args"
    =
    {
      "factory.name": "support.node.driver",
      node.name=Dummy-Driver
      node.group pipewire.dummy
    }
  }
]
CONF
  run python3 "$checker" driver "$packaged"
  [ "$status" -eq 0 ]
}

@test "pipewire: the WirePlumber profile is HEADLESS — no seat, no session bus, no reservation" {
  local wp="$(PW_RUNTIME_DIR)/10-ceralive-headless.conf"
  local feature
  for feature in support.dbus support.reserve-device support.logind \
                 support.portal-permissionstore monitor.bluez.seat-monitoring \
                 monitor.alsa.reserve-device; do
    grep -Eq "^[[:space:]]*${feature//./\\.}[[:space:]]*=[[:space:]]*disabled$" "$wp"
  done

  # What must STAY on: the audio and Bluetooth device monitors are the whole point.
  local kept
  for kept in monitor.alsa monitor.bluez policy.standard; do
    run bash -c "grep -vE '^[[:space:]]*#' '$wp' | grep -E '^[[:space:]]*${kept//./\\.}[[:space:]]*=[[:space:]]*disabled'"
    [ "$status" -ne 0 ]
  done

  # `disabled` is the fail-safe verdict across versions: a feature name this
  # WirePlumber does not have is inert, whereas `required` on a missing feature is
  # fatal. Nothing here may use `required`.
  run bash -c "grep -vE '^[[:space:]]*#' '$wp' | grep -E '=[[:space:]]*required'"
  [ "$status" -ne 0 ]
}

@test "pipewire: the fragment is 0.5 SPA-JSON config, never a 0.4-era Lua rules block" {
  # WirePlumber 0.4 configured itself in Lua (alsa_monitor.rules / bluez_monitor.rules
  # in .lua.d fragments); 0.5 replaced that with SPA-JSON `wireplumber.profiles` +
  # `<component>.rules` sections in .conf drop-ins. A 0.4 spelling that survived a
  # migration is read by NOTHING and fails SILENTLY — the dead-writer shape.
  local wp="$(PW_RUNTIME_DIR)/10-ceralive-headless.conf"
  local body="$BATS_TEST_TMPDIR/wp-headless-body"
  grep -vE '^[[:space:]]*#' "$wp" >"$body"

  local legacy
  for legacy in alsa_monitor bluez_monitor v4l2_monitor 'lua_modules' '\.lua'; do
    run grep -E "$legacy" "$body"
    [ "$status" -ne 0 ]
  done

  # The 0.5 section names, read back off the shipped trixie WirePlumber 0.5.8:
  # scripts/monitors/alsa.lua:17 and scripts/monitors/bluez.lua:18 both call
  # Conf.get_section_as_json on exactly these.
  grep -Eq '^monitor\.alsa\.rules[[:space:]]*=[[:space:]]*\[' "$body"
  grep -Eq '^monitor\.bluez\.rules[[:space:]]*=[[:space:]]*\[' "$body"
  grep -Eq '^wireplumber\.profiles[[:space:]]*=' "$body"
}

@test "pipewire: a CAPTURE node is never suspended, and a sink still is" {
  # suspend-node.lua reads `session.suspend-timeout-seconds` off the NODE and
  # defaults to 5 s; the value 0 is an early `return` before any timer is armed,
  # i.e. "never" — not "immediately", and not a disabled feature.
  local wp="$(PW_RUNTIME_DIR)/10-ceralive-headless.conf"
  local body="$BATS_TEST_TMPDIR/wp-suspend-body"
  grep -vE '^[[:space:]]*#' "$wp" >"$body"

  # Exactly one opt-out per monitor: ALSA (every capture card, incl. the SoC
  # HDMI-RX) and BlueZ (a Bluetooth microphone is an ordinary node here).
  run grep -cE '^[[:space:]]*session\.suspend-timeout-seconds[[:space:]]*=[[:space:]]*0$' "$body"
  [ "$output" -eq 2 ]

  # It must be the timeout key, never the suspend FEATURE — disabling
  # hooks.node.suspend would also pin every sink open, which this deliberately does
  # not do.
  run grep -E 'hooks\.node\.suspend' "$body"
  [ "$status" -ne 0 ]

  # Capture-scoped on both monitors. `media.class` is set by the monitor BEFORE
  # rules are applied, so it is the semantic match; the node-name globs are the
  # second, independent match object.
  grep -Fq 'media.class = "Audio/Source"' "$body"
  grep -Fq 'node.name = "~alsa_input.*"' "$body"
  grep -Fq 'node.name = "~bluez_input.*"' "$body"

  # SINKS ARE LEFT ALONE — the board's analog output has no CeraLive consumer, and
  # pinning it open would turn a capture fix into "never suspend anything".
  run grep -E 'Audio/Sink|alsa_output|bluez_output' "$body"
  [ "$status" -ne 0 ]
}

@test "pipewire: the HDMI-RX profile rule selects the real input profile and NEVER pro-audio" {
  # An ACP profile set is built ONCE at device creation. A live OPi 5+ enumerated
  # `off`+`pro-audio` ONLY when the card was probed with no HDMI audio present, and
  # `scripts/device/find-best-profile.lua` excludes `pro-audio` BY NAME — so the
  # fallback chain reached `off`, no node was published, and the engine refused
  # `hw:CARD=HDMIIN` with `audio-device-unavailable` for the whole uptime.
  # `device.profile.priority.rules` is read by `find-preferred-profile.lua`, which
  # runs `before` that chooser and has no such exclusion. That half is kept.
  local wp="$(PW_RUNTIME_DIR)/10-ceralive-headless.conf"
  local body="$BATS_TEST_TMPDIR/wp-profile-body"
  grep -vE '^[[:space:]]*#' "$wp" >"$body"

  grep -Eq '^device\.profile\.priority\.rules[[:space:]]*=[[:space:]]*\[' "$body"

  # EXACTLY ONE entry. The real stereo input profile is the whole list, so the good
  # path is bit-for-bit what it was and the degraded set is left to park at `off`.
  grep -Fq 'priorities = [ "input:stereo-fallback" ]' "$body"

  # `pro-audio` MAY NOT APPEAR ANYWHERE IN THIS RULE, in any position. Selecting it
  # publishes an `Audio/Source` whose I2S PCM cannot `set_hw_params` without an HDMI
  # signal (ENOLINK -> `suspended -> error`), and cerastream's always-on meter then
  # builds and abandons one PipeWire capture stream every 30 s against it: measured
  # +15.6 fds/min idle on a Rock 5B+ (2026-09-20), exhausting the engine unit's
  # default soft RLIMIT_NOFILE of 1024 and SIGABRT-ing cerastream at ~66 minutes.
  # Restoring it requires an engine that bounds a failed sidecar open — see the
  # conf's own ordered-list section.
  run grep -E 'priorities[[:space:]]*=.*pro-audio' "$body"
  [ "$status" -ne 0 ]

  # Three OR-ed match alternatives so one missing key cannot silently disable it.
  grep -Fq 'alsa.id = "HDMIIN"' "$body"
  grep -Fq 'device.name = "~alsa_card.platform-hdmi-receiver-sound.*"' "$body"
  grep -Fq 'device.name = "~alsa_card.platform-hdmirx-sound.*"' "$body"

  # SCOPE: the analog card and the two HDMI TRANSMITTER cards keep whatever the
  # automatic policy picks for them, so they must never be named here.
  run grep -E 'alsa_card\.platform-sound|platform-hdmi0-sound|platform-hdmi1-sound' "$body"
  [ "$status" -ne 0 ]
}

@test "pipewire: the profile rule reaches the image as part of the ONE headless fragment" {
  # The fragment is deliberately singular (see the file's own header), so the profile
  # floor must ride in it rather than in a second drop-in that merges by filename.
  local root="$BATS_TEST_TMPDIR/pw-profile-installed"
  pw_install_env "$root"
  run pw_run "$root"
  [ "$status" -eq 0 ]

  local rel="etc/wireplumber/wireplumber.conf.d/10-ceralive-headless.conf"
  [ -f "$root/$rel" ]
  grep -Eq '^device\.profile\.priority\.rules[[:space:]]*=' "$root/$rel"

  # Still exactly one CeraLive fragment in that directory.
  run bash -c "ls -1 '$root/etc/wireplumber/wireplumber.conf.d' | wc -l"
  [ "$output" -eq 1 ]
}

@test "pipewire: the packaged USER units are masked, so exactly ONE PipeWire exists" {
  local root="$BATS_TEST_TMPDIR/pw-mask"
  pw_install_env "$root"
  run pw_run "$root"
  [ "$status" -eq 0 ]

  local unit
  for unit in pipewire.service pipewire.socket filter-chain.service wireplumber.service; do
    [ -L "$root/etc/systemd/user/$unit" ]
    [ "$(readlink "$root/etc/systemd/user/$unit")" = "/dev/null" ]
  done

  # The system instances are a DIFFERENT scope and must survive the masking.
  [ -f "$root/etc/systemd/system/pipewire.service" ]
  [ ! -L "$root/etc/systemd/system/pipewire.service" ]
}

@test "pipewire: the units are ordered BEFORE cerastream.service, from both sides" {
  local unit
  for unit in pipewire.socket pipewire.service wireplumber.service; do
    grep -Eq '^Before=.*\bcerastream\.service\b' "$(PW_RUNTIME_DIR)/$unit"
  done

  # The socket is what makes that edge mean "connectable": systemd binds a socket
  # unit's listener before the service is executed, whereas After= on a Type=simple
  # service only means its exec has started.
  grep -Eq '^Service=pipewire.service$' "$(PW_RUNTIME_DIR)/pipewire.socket"
  local dropin="$(PW_RUNTIME_DIR)/ceralive-cerastream-pipewire.dropin.conf"
  grep -Eq '^After=pipewire.socket wireplumber.service$' "$dropin"
  # ORDERING-ONLY: cerastream's shipped default is backend = "alsa", which opens no
  # PipeWire client at all, so a hard dependency would make the rollback hatch a
  # liability.
  grep -Eq '^Wants=pipewire.socket wireplumber.service$' "$dropin"
  run grep -E '^(Requires|Requisite|BindsTo)=' "$dropin"
  [ "$status" -ne 0 ]
}

@test "pipewire: missing runtime source FAILS the build before anything is installed" {
  local root="$BATS_TEST_TMPDIR/pw-failclosed"
  pw_install_env "$root"
  PW_RUNTIME_SRC="$BATS_TEST_TMPDIR/pw-empty-src" run pw_run "$root"
  [ "$status" -ne 0 ]
  [[ "$output" == *"pipewire runtime source not found"* ]]
  [ ! -e "$root/etc/systemd/system/pipewire.service" ]

  # A source dir that exists but is missing ONE artifact must also fail, and name it.
  local partial="$BATS_TEST_TMPDIR/pw-partial-src/pipewire"
  mkdir -p "$partial"
  cp "$(PW_RUNTIME_DIR)/pipewire.socket" "$partial/"
  PW_RUNTIME_SRC="$BATS_TEST_TMPDIR/pw-partial-src" run pw_run "$root"
  [ "$status" -ne 0 ]
  [[ "$output" == *"pipewire artifact not found"* ]]
  [ ! -e "$root/etc/systemd/system/pipewire.service" ]
}

@test "pipewire: the WirePlumber fragment LANDS in the rootfs, at the one path and only once" {
  # The fragment is inert unless it is at the path WirePlumber reads, and a SECOND
  # CeraLive fragment would split the headless profile from the rules that depend on
  # it across two files merged by filename order. Both halves are checked: the
  # shipped installer's own destination, then a real emitted rootfs when one exists.
  local rel="etc/wireplumber/wireplumber.conf.d/10-ceralive-headless.conf"

  # 1. The production default in the shipped installer — the fixture redirects it,
  #    so without this the redirected install could pass against any path at all.
  grep -Fq 'WIREPLUMBER_CONF_DIR:-/etc/wireplumber/wireplumber.conf.d' \
    "$PIPELINE_DIR/mkosi/customize/postinst.d/services.sh"
  grep -Fq '10-ceralive-headless.conf' \
    "$PIPELINE_DIR/mkosi/customize/postinst.d/services.sh"

  # 2. The installer really writes it, and its content is the shipped artifact.
  local root="$BATS_TEST_TMPDIR/pw-rootfs"
  pw_install_env "$root"
  run pw_run "$root"
  [ "$status" -eq 0 ]
  [ -f "$root/$rel" ]
  cmp -s "$root/$rel" "$(PW_RUNTIME_DIR)/10-ceralive-headless.conf"
  run bash -c "ls -1 '$root/etc/wireplumber/wireplumber.conf.d' | wc -l"
  [ "$output" -eq 1 ]

  # 3. A REAL emitted rootfs when one is present — assert-when-present, exactly like
  #    the wait-online emitted scan. This is the leg that proves the image ships it.
  local emitted
  local -a emitted_roots=()
  if [ -n "${CERALIVE_ROOTFS_DIR:-}" ]; then
    emitted_roots+=("$CERALIVE_ROOTFS_DIR")
  else
    emitted_roots+=("$PIPELINE_DIR/mkosi/build/app" "$PIPELINE_DIR/mkosi/build/runtime")
  fi
  for emitted in "${emitted_roots[@]}"; do
    [ -d "$emitted/etc/wireplumber/wireplumber.conf.d" ] || continue
    [ -f "$emitted/$rel" ]
    cmp -s "$emitted/$rel" "$(PW_RUNTIME_DIR)/10-ceralive-headless.conf"
    run bash -c "ls -1 '$emitted/etc/wireplumber/wireplumber.conf.d' | wc -l"
    [ "$output" -eq 1 ]

    # The engine's stream group needs the packaged driver, with both properties
    # in the same args object; a Freewheel-Driver group cannot satisfy this.
    local packaged="$emitted/usr/share/pipewire/pipewire.conf"
    [ -f "$packaged" ]
    run python3 "$BATS_TEST_DIRNAME/lib/pipewire-clock-contract.py" driver "$packaged"
    printf '%s\n' "$output"
    [ "$status" -eq 0 ]
  done
}

@test "pipewire: the installer is wired into configure_services and registered in the drift gate" {
  # An unreferenced setup function is dead code — the image would carry the packages
  # and no system units at all, which is exactly the state Debian ships.
  run grep -E '^\s*setup_pipewire_system_mode$' "$POSTINST_LIB"
  [ "$status" -eq 0 ]
  grep -Fq 'setup_pipewire_system_mode' "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  run grep -cE '^setup_pipewire_system_mode\(\) \{' "$POSTINST_LIB"
  [ "$output" -eq 1 ]
}

# ===========================================================================
# Quiet polling units — a timer tick that changes nothing journals nothing.
# The recheck (10 s) and hostname reconcile (30 s) units cap their journal at
# notice; their scripts print decisions and failures at notice or above.
# ===========================================================================

@test "typec recheck: the unit caps its journal at notice" {
  grep -Fxq 'LogLevelMax=notice' "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-recheck.service"
  # Untagged stderr (a shell or kernel error) defaults to notice under the cap.
  grep -Fxq 'SyslogLevel=notice' "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-recheck.service"
  # The boot/udev policy unit keeps its default level.
  run grep -Fq 'LogLevelMax' "$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.service"
  [ "$status" -eq 1 ]
}

@test "typec policy: every line it prints carries notice or a higher priority" {
  local root="$BATS_TEST_TMPDIR/rock" line
  typec_rock_fixture "$root"

  run run_typec_rock
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  while IFS= read -r line; do
    [[ "$line" =~ ^\<[345]\>ceralive-typec-policy:\  ]]
  done <<<"$output"
  # The tag decides the priority.
  run bash -c "source <(sed -n '/^log() {/,/^}/p' '$PIPELINE_DIR/mkosi/runtime/ceralive-typec-policy.sh'); log 'ERROR: x'; log 'WARNING: y'; log 'INFO: z'; log 'plain'"
  [ "$output" = $'<3>ceralive-typec-policy: ERROR: x\n<4>ceralive-typec-policy: WARNING: y\n<5>ceralive-typec-policy: INFO: z\n<5>ceralive-typec-policy: plain' ]
}

@test "hostname reconcile: the 30 s unit caps its journal at notice; actions stay above it" {
  local src="$PIPELINE_DIR/mkosi/customize/postinst.d/hostname.sh" unit
  unit="$(awk '/cat >\/etc\/systemd\/system\/ceralive-hostname-reconcile\.service <</ { f=1; next } f && /^EOF$/ { exit } f { print }' "$src")"
  [ -n "$unit" ]
  grep -Fxq 'LogLevelMax=notice' <<<"$unit"
  # The boot-time hostname unit keeps its default level.
  local boot
  boot="$(awk '/cat >\/etc\/systemd\/system\/ceralive-hostname\.service <</ { f=1; next } f && /^EOF$/ { exit } f { print }' "$src")"
  [ -n "$boot" ]
  run grep -Fq 'LogLevelMax' <<<"$boot"
  [ "$status" -eq 1 ]
  # Routine reconcile lines are tagged info, so a no-change tick is silent. That
  # includes an offline box re-confirming an unchanged provisional identity and a
  # short registration deferral; the behavioural tests below cover the rest.
  grep -Fq '<6>ceralive-set-hostname: identity already aligned at' "$src"
  grep -Fq '<6>ceralive-set-hostname: publication is still registering;' "$src"
  grep -Eq '<6>ceralive-set-hostname: provisional identity .+\.local unchanged;' "$src"
  # Anything untagged (a set -e exit from mkdir, chmod or the lock redirection,
  # a tool's own stderr) defaults to notice, so the cap never hides a failure.
  grep -Fxq 'SyslogLevel=notice' <<<"$unit"
  # ... which means every line the helper itself prints must carry a tag.
  run grep -Eq '(^|[^>])ceralive-set-hostname: ' "$src"
  [ "$status" -eq 1 ]
  # Changes and failures are notice or above.
  local msg
  for msg in 'completed pending consumer restart' \
    'publication diverged' 'reconciled and established' 'conflicted; trying next' \
    'has no stable owner' 'persisted provisional identity' 'cannot list network addresses' \
    'has been registering for' 'cannot record when the deferral started'; do
    grep -Eq "<[345]>ceralive-set-hostname: .*${msg}" "$src"
  done
  # Exercise die() on stderr before the helper can touch system state.
  run --separate-stderr bash -s -- invalid-mode < <(extract_hostname_script)
  [ "$status" -eq 1 ]
  [[ "$stderr" == '<3>ceralive-set-hostname: usage:'* ]]
  # The end of a reported deferral is a notice, whichever path ends it.
  grep -Eq '<5>ceralive-set-hostname: .*\$1' "$src"
  grep -Eq 'clear_registering_deferral .+the registration deferral ended; no publishable LAN address' "$src"
}

@test "hostname reconcile: a failed address query is reported, not taken for an empty result" {
  local root="$BATS_TEST_TMPDIR/reconcile-ip-fails"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]

  : >"$root/calls"
  HOSTNAME_IP_SCENARIO=fail run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"Cannot open netlink socket"* ]]
  [[ "$output" == *"<4>ceralive-set-hostname: cannot list network addresses"* ]]
  [[ "$output" == *"<6>ceralive-set-hostname: provisional identity ceralive.local unchanged"* ]]
  [[ "$output" != *"avahi-set-host-name"* ]]
  run grep -Fq 'avahi-set-host-name' "$root/calls"
  [ "$status" -eq 1 ]

  # A query that works and finds nothing stays quiet.
  HOSTNAME_IP_SCENARIO=offline run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" != *"cannot list network addresses"* ]]
  [[ "$output" == *"<6>ceralive-set-hostname: provisional identity ceralive.local unchanged"* ]]
}

@test "hostname reconcile: writing a provisional identity is a notice, re-confirming it is info" {
  local root="$BATS_TEST_TMPDIR/reconcile-provisional"
  make_hostname_fixture "$root"
  HOSTNAME_IP_SCENARIO=offline run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"<5>ceralive-set-hostname: persisted provisional identity ceralive.local"* ]]

  HOSTNAME_IP_SCENARIO=offline run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<6>ceralive-set-hostname: provisional identity ceralive.local unchanged"* ]]
  [[ "$output" != *"persisted provisional identity"* ]]
}

@test "hostname reconcile: a long registration deferral is reported once, then its end" {
  local root="$BATS_TEST_TMPDIR/reconcile-registering-long"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  printf '1\n' >"$root/avahi/state"

  printf '100.25 50.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<6>ceralive-set-hostname: publication is still registering; deferring"* ]]

  printf '399.00 50.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" != *"has been registering"* ]]

  printf '400.00 50.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<4>ceralive-set-hostname: publication has been registering for 300 s; still deferring"* ]]

  printf '430.00 50.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" != *"has been registering"* ]]
  [[ "$output" == *"<6>ceralive-set-hostname: publication is still registering; deferring"* ]]

  printf '2\n' >"$root/avahi/state"
  printf '460.00 50.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<5>ceralive-set-hostname: publication is no longer registering"* ]]
  [[ "$output" == *"identity already aligned at ceralive.local"* ]]
  [ ! -e "$root/run/registering-since" ]
}

@test "hostname reconcile: an unreadable clock is reported once, not every tick" {
  local root="$BATS_TEST_TMPDIR/reconcile-registering-noclock"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  printf '1\n' >"$root/avahi/state"
  printf 'bogus\n' >"$root/uptime"

  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<5>ceralive-set-hostname: publication is still registering; cannot read $root/uptime"* ]]

  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" != *"cannot read"* ]]
  [[ "$output" == *"<6>ceralive-set-hostname: publication is still registering; deferring"* ]]

  # Once the clock reads again, timing starts over.
  printf '100.00 1.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [ "$(cat "$root/run/registering-since")" = 100 ]
}

@test "hostname reconcile: a missing uptime file emits only one tagged notice" {
  local root="$BATS_TEST_TMPDIR/reconcile-missing-clock"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  printf '1\n' >"$root/avahi/state"

  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<5>ceralive-set-hostname: publication is still registering; cannot read $root/uptime"* ]]
  [ "$(grep -Fc "$root/uptime" <<<"$output")" -eq 1 ]

  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" != *"$root/uptime"* ]]
  [[ "$output" == *"<6>ceralive-set-hostname: publication is still registering; deferring"* ]]
}

@test "hostname reconcile: clock loss after a warning preserves the deferral end notice" {
  local root="$BATS_TEST_TMPDIR/reconcile-reported-clock"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  printf '1\n' >"$root/avahi/state"
  printf '100 reported\n' >"$root/run/registering-since"
  printf 'bogus\n' >"$root/uptime"

  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  printf '2\n' >"$root/avahi/state"
  run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<5>ceralive-set-hostname: publication is no longer registering"* ]]
  [ ! -e "$root/run/registering-since" ]
}

@test "hostname reconcile: an unwritable reported flag restarts the timer instead of warning every tick" {
  [ "$(id -u)" -ne 0 ] || skip "file permissions do not stop root"
  local root="$BATS_TEST_TMPDIR/reconcile-registering-roflag"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  printf '1\n' >"$root/avahi/state"
  mkdir -p "$root/run"
  printf '100\n' >"$root/run/registering-since"
  chmod 0444 "$root/run/registering-since"

  printf '400.00 1.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<4>ceralive-set-hostname: publication has been registering for 300 s"* ]]
  [ ! -e "$root/run/registering-since" ]

  printf '430.00 1.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" != *"has been registering"* ]]
  [ "$(cat "$root/run/registering-since")" = 430 ]
}

@test "hostname reconcile: a non-file at the deferral marker path is removed, not read" {
  local root="$BATS_TEST_TMPDIR/reconcile-registering-fifo"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  printf '1\n' >"$root/avahi/state"
  mkdir -p "$root/run"
  mkfifo "$root/run/registering-since"

  printf '100.00 1.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run timeout 20 bash -c 'source "$1"; run_hostname_script "$2" "" normal device "$2/shared" normal reconcile' _ "$PIPELINE_DIR/tests/manifest-helpers.bash" "$root"
  [ "$status" -eq 0 ]
  [[ "$output" == *"<4>ceralive-set-hostname: removing unexpected non-file at $root/run/registering-since"* ]]
  [ -f "$root/run/registering-since" ]
  [ "$(cat "$root/run/registering-since")" = 100 ]
}

@test "hostname reconcile: a valid non-registering state clears an old deferral before a later failure" {
  local root="$BATS_TEST_TMPDIR/reconcile-registering-stale"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  printf '1\n' >"$root/avahi/state"
  printf '100.00 1.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [ -e "$root/run/registering-since" ]

  # RUNNING, but the hostname read is malformed: the tick fails as before, and
  # the old timer is gone.
  printf '2\n' >"$root/avahi/state"
  printf '200.00 1.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" multiline-name device "$root/shared" normal reconcile
  [ "$status" -ne 0 ]
  [ ! -e "$root/run/registering-since" ]

  printf '1\n' >"$root/avahi/state"
  printf '400.00 1.00\n' >"$root/uptime"
  CERALIVE_UPTIME_FILE="$root/uptime" run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" != *"has been registering"* ]]
}

@test "hostname reconcile: going offline ends a reported deferral without claiming publication state" {
  local root="$BATS_TEST_TMPDIR/reconcile-registering-offline"
  make_hostname_fixture "$root"
  run run_hostname_script "$root"
  [ "$status" -eq 0 ]
  mkdir -p "$root/run"
  printf '100 reported\n' >"$root/run/registering-since"

  HOSTNAME_IP_SCENARIO=offline run run_hostname_script "$root" "" normal device "$root/shared" normal reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"<5>ceralive-set-hostname: the registration deferral ended; no publishable LAN address"* ]]
  [[ "$output" != *"no longer registering"* ]]
  [ ! -e "$root/run/registering-since" ]
}
