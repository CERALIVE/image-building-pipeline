# shellcheck shell=bash
# One RAUC status file for the entire story, including changes of booted slot.
cut_fixture() {
  local WORK="$FIXTURE/${1:-story}" REPO="$ROOT"
  PATH="${PATH#"$FIXTURE/bin:"}"
  # shellcheck source=tests/lib/kernel-stage-fixture.sh
  source "$ROOT/tests/lib/kernel-stage-fixture.sh"
  stage_fixture_init
  stage_fixture_reset
  rm "$FIXTURE/state/slot-overlay-B.json" "$CERALIVE_SYNC_RECEIPT_FILE"
  export CERALIVE_ACTIVATION_STATE_DIR="$FIXTURE/state" CERALIVE_HEALTHCHECK_CMDLINE_FILE="$FIXTURE/cmdline"
  export CERALIVE_HEALTHCHECK_MARKER="$FIXTURE/state/.slot-marked-good"
  export BOOT_STATE_BIN="$REAL_BOOT_STATE" CERALIVE_BOOT_STATE_BIN="$REAL_BOOT_STATE"
  export ADAPTER="$ROOT/mkosi/platform/boot/ceralive-rauc-boot-adapter.sh"
  echo rauc.slot=A >"$FIXTURE/cmdline"
  mkdir "$FIXTURE/tools"
  export PATH="$FIXTURE/tools:$PATH" RAUC_BIN="$FIXTURE/tools/rauc"
  cat >"$RAUC_BIN" <<'SH'
#!/bin/bash
set -eu
file="$FIXTURE/rauc.json"
booted=$(jq -r .booted "$file")
other=A
if [[ $booted == A ]]; then other=B; fi
primary=rootfs.0
if [[ $("$BOOT_STATE_BIN" get-primary) == B ]]; then primary=rootfs.1; fi
case "$*" in
  'status --detailed --output-format=json') jq -c --arg p "$primary" '.boot_primary=$p' "$file" ;;
  'status --detailed --output-format=shell')
    jq -r --arg p "$primary" 'def q: "\u0027\(.)\u0027";
      "RAUC_BOOT_PRIMARY=\($p|q)", "RAUC_SYSTEM_BOOTED_BOOTNAME=\(.booted|q)",
      "RAUC_SYSTEM_SLOTS=\("rootfs.0 rootfs.1"|q)", "RAUC_SLOTS=\("1 2"|q)",
      (.slots|to_entries[]|(.key+1) as $i|.value[]|
       "RAUC_SLOT_BOOTNAME_\($i)=\(.bootname|q)", "RAUC_SLOT_STATE_\($i)=\(.state|q)",
       "RAUC_SLOT_STATUS_STATUS_\($i)=\(.slot_status.status // ""|q)",
       "RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_\($i)=\(.slot_status.installed.timestamp // ""|q)",
       "RAUC_SLOT_STATUS_INSTALLED_COUNT_\($i)=\(.slot_status.installed.count // ""|q)",
       "RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_\($i)=\(.slot_status.activated.timestamp // ""|q)")' "$file" ;;
  'status mark-bad other') bash "$ADAPTER" set-state "$other" bad ;;
  'status mark-good other') bash "$ADAPTER" set-state "$other" good ;;
  'status mark-good') bash "$ADAPTER" set-state "$booted" good ;;
  'status mark-active other')
    bash "$ADAPTER" set-primary "$other"
    if [[ ${CUT_SELECTION:-0} == 1 ]]; then kill -KILL "$PPID"; exit 99; fi
    jq -c --arg s "$other" --arg stamp "${CUT_ACTIVATED:-2027-01-02T00:00:00Z}" \
      '(.slots[][]|select(.bootname==$s).slot_status.activated.timestamp)=$stamp' "$file" >"$file.new"
    mv "$file.new" "$file"
    if [[ ${CUT_AFTER_SAVE:-0} == 1 ]]; then
      sync "$file" "$FIXTURE"
      kill -KILL "$PPID"
      exit 99
    fi
    if [[ -n ${CUT_LOG:-} ]]; then cut_snapshot data; fi ;;
  *) exit 90 ;;
esac
SH
  # The post-install handler labels a real block device; the slots here are folders.
  printf '#!/bin/bash\nbasename "${@: -1}"\n' >"$FIXTURE/tools/blkid"
  # The bundle's own check accepts here; rauc-boot-generation.test.sh covers its refusals.
  printf '#!/bin/bash\n' | tee "$FIXTURE/tools/"{lsblk,install-check.sh} >"$FIXTURE/tools/e2label"
  chmod +x "$RAUC_BIN" "$FIXTURE/tools/"{blkid,lsblk,e2label,install-check.sh}
  cut_health
}

cut_health() { SYSTEMCTL_BIN=true bash "$HEALTH_SCRIPT"; }

cut_install() {
  "$RAUC_BIN" status mark-bad other
  if [[ -n ${CUT_LOG:-} ]]; then
    if [[ ${1:-} != first ]]; then cut_snapshot data; fi
    cut_snapshot writing
  fi
  jq -c --arg stamp "${CUT_INSTALLED:-2027-01-01T00:00:00Z}" \
    '(.slots[][] | select(.state=="inactive").slot_status.installed)={timestamp:$stamp,count:9}' \
    "$FIXTURE/rauc.json" >"$FIXTURE/new"
  mv "$FIXTURE/new" "$FIXTURE/rauc.json"
  if [[ -n ${CUT_LOG:-} ]]; then cut_snapshot complete; cut_snapshot data; fi
}

cut_boot() {
  reboot_slot "$1"
  local a=booted b=mnt/target
  if [[ $1 == B ]]; then a=mnt/target b=booted; fi
  ln -sfn "$FIXTURE/$a" "$FIXTURE/by-partlabel/rootfs_a"
  ln -sfn "$FIXTURE/$b" "$FIXTURE/by-partlabel/rootfs_b"
  jq -c --arg s "$1" '.booted=$s | .slots[][] |= (.state=if .bootname==$s then "booted" else "inactive" end)' \
    "$FIXTURE/rauc.json" >"$FIXTURE/new"
  mv "$FIXTURE/new" "$FIXTURE/rauc.json"
}

cut_mirror() { RSYNC_BIN=/usr/bin/rsync bash "$CERALIVE_SLOT_SYNC_LIB" run; }

# The installer's mark-bad is durable before it saves pending status, and
# pending keeps the previous install identity until the image is complete.
history_install() {
  local mode=$1 target running
  target=$(stage_target)
  running=$(jq -r .booted "$FIXTURE/rauc.json")
  local -x RAUC_META_CERALIVE_BOOT_STATE_VERSION=3 RAUC_CURRENT_BOOTNAME="$running" \
    RAUC_TARGET_SLOTS='2 3' RAUC_SLOT_CLASS_2=rootfs RAUC_SLOT_BOOTNAME_2="$target" \
    RAUC_SLOT_DEVICE_2="$FIXTURE/by-partlabel/rootfs_${target,}" \
    RAUC_IMAGE_CLASS_2=rootfs RAUC_SLOT_CLASS_3=certs \
    RAUC_SYSTEM_CONFIG=/dev/null RAUC_BUNDLE_MOUNT_POINT="$FIXTURE/tools"
  HISTORY_FLUSH_PHASE=retire bash "$ROOT/mkosi/platform/boot/rauc-pre-install" || return 1
  "$RAUC_BIN" status mark-bad other || return 1
  # RAUC may write the slot from here on.
  if [[ -n ${HISTORY_FLUSHES:-} ]]; then cut_snapshot writing; fi
  [[ $mode != unlist ]] || return 0
  jq -c --arg mode "$mode" --arg stamp "$CUT_INSTALLED" '
    (.slots[][] | select(.state=="inactive").slot_status) |=
    if $mode=="pending" then .status="pending" | del(.checksum)
    else .status=(if $mode=="failed" then "failed" else "ok" end) | del(.activated) |
      .installed={timestamp:$stamp,count:((.installed.count // 0)+1)} |
      .checksum.sha256=("c"*64) |
      if $mode=="different" then .bundle.hash=("f"*64) else . end end' \
    "$FIXTURE/rauc.json" >"$FIXTURE/new"
  mv "$FIXTURE/new" "$FIXTURE/rauc.json"
  if [[ $mode != pending && $mode != failed && $mode != before-post ]]; then
    bash "$ROOT/mkosi/runtime/rauc/ceralive-post-install" || return 1
  fi
  if [[ -n ${HISTORY_FLUSHES:-} ]]; then cut_snapshot data; fi
}

history_select() {
  bash "$ACTIVATE_SCRIPT" --arm || return 1
  if [[ $1 == selected-cut || $1 == status-cut ]]; then
    local rc=0
    if [[ $1 == selected-cut ]]; then
      CUT_SELECTION=1 bash "$ACTIVATE_SCRIPT" --now || rc=$?
    else
      CUT_AFTER_SAVE=1 bash "$ACTIVATE_SCRIPT" --now || rc=$?
    fi
    [[ $rc == 137 ]]
  else
    bash "$ACTIVATE_SCRIPT" --now
  fi
}

# drain: the power also fails before the fallback is healthy, until neither slot has
# an attempt left and only the last resort can start it.
history_rollback() {
  local trial=$1 fallback=$2
  for _ in 1 2 3; do
    [[ $(real_selector get-left "$trial") != 0 ]] || break
    cut_boot "$trial" || return 1
  done
  if [[ ${3:-} == drain ]]; then
    while [[ $(real_selector get-left "$fallback") != 0 ]]; do cut_boot "$fallback" || return 1; done
  fi
  cut_boot "$fallback" && cut_health && stage_recover &&
    [[ $(real_selector get-left "$trial") == 0 && $(real_selector get-primary) == "$fallback" ]]
}

cut_next_kernel() {
  TEST_VERSION="7.2.0-ceralive$1"
  TEST_ATTEMPT="$(cat /proc/sys/kernel/random/uuid)"
  sed -i "s/^Version: .*/Version: $TEST_VERSION/" "$FIXTURE/package/DEBIAN/control"
  dpkg-deb --build --root-owner-group "$FIXTURE/package" "$TEST_DEB" >/dev/null
  TEST_SHA="$(sha256sum "$TEST_DEB" | cut -d' ' -f1)"
}

# Capture visible records, not temporary files. Each operation advances one
# filesystem; a cut may keep any prefix since its last completed flush.
cut_snapshot() {
  local file data selections boot marker=0
  if [[ -n ${HISTORY_FLUSHES:-} ]]; then
    if [[ $1 == data || $1 == boot || $1 == writing ]]; then
      local dest phase=${HISTORY_FLUSH_PHASE:-flush}
      if [[ $1 == writing ]]; then phase=writing; fi
      dest=$(mktemp -d "$HISTORY_FLUSHES/$phase.XXXXXXXX")
      /usr/bin/cp -a "$FIXTURE"/{state,rauc.json,cmdline,boot-id} "$CERALIVE_BOOT_STATE_FILE".[12] "$dest/"
      printf '%s\n' "$dest" >>"$CUT_LOG"
    fi
    return
  fi
  data=$(
    shopt -s dotglob
    for file in "$FIXTURE/state/"* "$FIXTURE/rauc.json"; do
      [[ -f $file && $file != *.tmp.* ]] || continue
      [[ $file != "$FIXTURE/state/os-selected-"*.json ]] || continue
      printf '%s\0%s\0' "${file##*/}" "$(<"$file")"
    done | sha256sum
  )
  # Keep the original state count as well as the full state with receipts.
  selections=$(
    for file in "$FIXTURE/state/os-selected-"*.json; do
      [[ -f $file ]] || continue
      printf '%s\0%s\0' "${file##*/}" "$(<"$file")"
    done | sha256sum
  )
  boot=$(cat "$CERALIVE_BOOT_STATE_FILE".[12] | sha256sum)
  boot=${boot%% *}
  [[ -f "$FIXTURE/$boot.1" ]] || boot_record_copy "$CERALIVE_BOOT_STATE_FILE" "$FIXTURE/$boot"
  if [[ -e "$FIXTURE/state/activation-armed" ]]; then marker=1; fi
  if [[ -f "$FIXTURE/state/kernel-state.json" && $(<"$FIXTURE/state/kernel-state.json") == *'"state":"armed"'* ]]; then marker=1; fi
  printf '%s %s:%s %s %s\n' "$1" "${data%% *}" "${selections%% *}" "$boot" "$marker" >>"$CUT_LOG"
}

cut_watch() {
  export -f cut_snapshot boot_record_copy
  export E2FSCK_BIN="$FIXTURE/tools/e2fsck" SYNC_BIN="$FIXTURE/tools/sync"
  cat >"$SYNC_BIN" <<'SH'
#!/bin/bash
set -eu
tool=${0##*/}
if [[ $tool == e2fsck ]]; then
  "$FIXTURE/bin/e2fsck" "$@"
  [[ -n ${CUT_LOG:-} ]] || exit 0
  if [[ $1 == -fy ]]; then cut_snapshot writing; else cut_snapshot complete; fi
  exit
fi
"/usr/bin/$tool" "$@"
[[ -n ${CUT_LOG:-} ]] || exit 0
case "$tool:$*" in
  sync:"$CERALIVE_BOOT_STATE_FILE".[12]) cut_snapshot boot ;;
  sync:"$FIXTURE/state"*) cut_snapshot data ;;
  *"$FIXTURE/state"*|*"$CERALIVE_BOOT_STATE_FILE"*) cut_snapshot visible ;;
esac
SH
  chmod +x "$SYNC_BIN"
  local tool
  for tool in mv rm dd e2fsck; do ln -s sync "$FIXTURE/tools/$tool"; done
}

cut_step() {
  local action=$1 source=${2:-A} event data boot marker writing=0 done=0 record state order rc=0
  local -A states=() records=() seen=() original_states=()
  export CUT_LOG="$FIXTURE/$action.cuts"
  cut_snapshot start
  case "$action" in
    install|first) cut_install "$action" ;;
    arm|disarm|now) bash "$ACTIVATE_SCRIPT" "--$action" ;;
    shutdown) bash "$ACTIVATE_SCRIPT" ;;
    health) cut_health ;;
    refusal) INSTALLED_VERSION=7.2.0-ceralive1 cut_health || rc=$?; [[ $rc == 1 ]] ;;
    mirror) cut_mirror ;;
    recover) stage_recover ;;
    stage|restage) stage_run ;;
  esac
  cut_snapshot return
  local log=$CUT_LOG
  unset CUT_LOG
  while read -r event data boot marker; do
    case $event in
      data) states=(); records=() ;; # /data flush also drains the shared device
      boot) records=() ;;
      writing) writing=1 ;;
      complete) writing=0 ;;
      return) done=1 ;;
    esac
    states[$data]=$marker
    if [[ ! -v records[$boot] ]]; then
      records[$boot]=$(CERALIVE_BOOT_STATE_FILE="$FIXTURE/$boot" real_selector get-order)
    fi
    for record in "${!records[@]}"; do
      order=${records[$record]}
      if (( writing )); then [[ $order == "$source" ]]; fi
      if (( done )); then
        [[ $record == "$boot" ]]
        if [[ $action == refusal ]]; then [[ $order == A ]]; fi
      fi
      for state in "${!states[@]}"; do
        if (( done )) && [[ $action == disarm ]]; then [[ ${states[$state]} == 0 ]]; fi
        seen[$state:$record:$writing:$done]=1
        original_states[${state%%:*}:$record:$writing:$done]=1
      done
    done
  done <"$log"
  echo "CUT $action ${#seen[@]}"
  CUT_TOTAL=$((CUT_TOTAL + ${#original_states[@]}))
  CUT_WITH_SELECTIONS=$((CUT_WITH_SELECTIONS + ${#seen[@]}))
  CUT_CASES=$((CUT_CASES + 1))
}
