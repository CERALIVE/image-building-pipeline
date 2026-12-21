#!/bin/bash
# Command boundary stubs, not a second implementation of the transaction.
set -uo pipefail
tool="${0##*/}"
event() { printf '%s\n' "$*" >>"${FIXTURE}/events"; }
checkpoint() {
  if [[ "${KILL_AT:-}" == "$1" ]]; then
    event "interrupted $1"
    kill -KILL "${STAGE_PID}"
    exit 0
  fi
}
fault() { event "fault $1"; exit "${2:-1}"; }
field() { jq -r ".$2" "$1"; }
target_slot() {
  jq -r '.slots[] | to_entries[] | select(.value.class=="rootfs" and .value.state=="inactive") | .key' "${FIXTURE}/rauc.json"
}
target_bootname() {
  jq -r '.slots[] | to_entries[] | select(.value.class=="rootfs" and .value.state=="inactive") | .value.bootname' "${FIXTURE}/rauc.json"
}
target_overlay() {
  printf '%s/state/slot-overlay-%s.json' "${FIXTURE}" "$(target_bootname)"
}
# The real selector record, through the real adapter RAUC's custom backend calls,
# with the real coreutils (not these stubs) underneath it.
selector() {
  if [[ -n "${FAIL_RECORD_IO:-}" && "$1" == set-state ]]; then
    bash "${REAL_BOOT_STATE}" "$@"
  else
    PATH="${PATH#"${FIXTURE}/bin:"}" bash "${REAL_BOOT_STATE}" "$@"
  fi
}
# Past the first target write only an abort calls the selector again.
aborting() { grep -qs '"target_write":"possible"' "${FIXTURE}/state/kernel-stage-intent.json"; }
if [[ "${HANG_TOOL:-}" == "${tool}" ]]; then
  event "hung ${tool}"
  IFS= read -r _ <"${HANG_FIFO}"
fi
case "${tool}" in
  kernel-release) printf '%s\n' "${TEST_PACKAGE#linux-image-}" ;;
  kernel-query) printf 'hold ok installed\t%s\n' "${INSTALLED_VERSION:-$TEST_VERSION}" ;;
  id) printf '%s\n' "${UID_FIXTURE:-0}" ;;
  rauc)
    event "rauc $*"
    case "$*" in
      'status --detailed --output-format=json')
        jq -c --arg eligibility "$(selector get-state "$(target_bootname)" 2>/dev/null || printf bad)" \
          '(.slots[][] | select(.state=="inactive").boot_status) = $eligibility' "${FIXTURE}/rauc.json" ;;
      'status --detailed --output-format=shell')
        jq -r '[.slots[] | to_entries[0]] as $slots |
          "RAUC_BOOT_PRIMARY='"'"'\(.boot_primary)'"'"'",
          "RAUC_SYSTEM_BOOTED_BOOTNAME='"'"'\($slots[] | select(.value.state=="booted") | .value.bootname)'"'"'",
          "RAUC_SYSTEM_SLOTS='"'"'\([$slots[].key] | join(" "))'"'"'",
          "RAUC_SLOTS='"'"'\([range(1; ($slots | length) + 1) | tostring] | join(" "))'"'"'",
          ($slots | to_entries[] | "RAUC_SLOT_BOOTNAME_\(.key + 1)='"'"'\(.value.value.bootname)'"'"'",
            "RAUC_SLOT_STATE_\(.key + 1)='"'"'\(.value.value.state)'"'"'")' "${FIXTURE}/rauc.json" ;;
      'status mark-bad other')
        checkpoint before_mark_bad
        [[ "${FAIL_TOOL:-}" != mark-bad && "${FAIL_TOOL:-}" != revocation ]] || exit 1
        # selector-lie: success reported, record unchanged (the weak read-back case).
        [[ "${FAIL_TOOL:-}" != selector-lie ]] || exit 0
        selector set-state "$(target_bootname)" bad >/dev/null || exit 1
        checkpoint after_mark_bad ;;
      'status mark-good other')
        # The side effect is real; only the mount boundary is a protocol check.
        [[ ! -s "${FIXTURE}/mounts" ]] || exit 9
        [[ "${FAIL_TOOL:-}" != mark-good ]] || fault mark-good
        selector set-state "$(target_bootname)" good >/dev/null || exit 1
        checkpoint after_mark_good
        [[ "${FAIL_TOOL:-}" != mark-good-after ]] || fault mark-good-after ;;
      *) exit 2 ;;
    esac ;;
  # BOOT_STATE_BIN: the writers' direct selector access, faults injected here only.
  ceralive-boot-state)
    event "boot-state $*"
    case "$1" in
      set-state)
        [[ "${FAIL_TOOL:-}" != revocation ]] || exit 1
        [[ "${FAIL_TOOL:-}" != selector-lie ]] || exit 0 ;;
      get-order)
        if [[ -e "$FIXTURE/state/kernel-state.json" && -n "${STAGE_PID:-}" &&
              "$(field "$FIXTURE/state/kernel-state.json" state)" == staged ]]; then
          if [[ -e "$FIXTURE/state/kernel-stage-intent.json" ]]; then
            [[ "${FAIL_TOOL:-}" != final-order ]] || fault final-order
          else
            checkpoint after_settlement
            [[ "${FAIL_TOOL:-}" != final-order-after ]] || fault final-order-after
          fi
        fi
        [[ "${FAIL_ABORT:-}" != revocation ]] || ! aborting || fault abort-revocation ;;
    esac
    selector "$@" ;;
  busctl) printf 's "%s"\n' "${TEST_RAUC_OPERATION:-idle}" ;;
  systemctl) [[ "${HAWKBIT_ACTIVE:-0}" == 1 ]] && exit 0; exit 3 ;;
  nmcli)
    event "network nmcli $*"
    case "$*" in
      '-t -f UUID,TYPE connection show')
        [[ "${RECOVERY_NETWORK:-none}" != none ]] || exit 0
        printf '11111111-1111-4111-8111-111111111111:802-11-wireless\n' ;;
      '-g connection.autoconnect,802-11-wireless.mode connection show uuid 11111111-1111-4111-8111-111111111111')
        printf 'yes\ninfrastructure\n' ;;
      '-t -f UUID,TYPE,DEVICE connection show --active')
        printf '11111111-1111-4111-8111-111111111111:802-11-wireless:station0\n' ;;
      *) exit 2 ;;
    esac ;;
  ip)
    event "network ip $*"
    case "$*" in
      '-o -4 route show default')
        if [[ "${RECOVERY_NETWORK:-none}" == online ]]; then printf 'default via 192.0.2.1 dev station0\n'; fi ;;
      '-o link show dev station0') printf '3: station0: <UP,LOWER_UP> mtu 1500 state UP\n' ;;
      *) exit 2 ;;
    esac ;;
  dpkg)
    case "$*" in
      --audit) printf '%s' "${AUDIT_OUTPUT:-}" ;;
      *--verify*) [[ "${VERIFY_MISMATCH:-0}" != 1 || "$1" != *target* ]] || printf '??5 /etc/wrong\n' ;;
      *) exit 2 ;;
    esac ;;
  stat)
    if [[ "$1" == -f ]]; then
      [[ "$2" == -c ]] || exit 2
      # Reserved blocks belong to root-free (%f), never unprivileged bavail (%a).
      first=""
      for format in $3; do
        printf '%s' "${first}"; first=" "
        case "${format}" in
          %a) printf '%s' "${CAPACITY_AVAILABLE:-300000}" ;;
          %f) printf '%s' "${CAPACITY_ROOT_FREE:-400000}" ;;
          %S) printf 4096 ;;
          %c) printf '%s' "${CAPACITY_TOTAL:-300000}" ;;
          %d) printf '%s' "${CAPACITY_FREE:-100000}" ;;
          *) exit 2 ;;
        esac
      done
      printf '\n'
    else exec /usr/bin/stat "$@"; fi ;;
  cp)
    /usr/bin/cp "$@" || exit 1
    if [[ "${!#}" == "${CERALIVE_KERNEL_STAGE_TARGET}/var/cache/ceralive-kernel-stage/candidate.deb" ]]; then
      checkpoint after_package_copy
    fi
    if [[ "${TAMPER_CACHED_DEB:-0}" == 1 &&
          "${!#}" == "${CERALIVE_KERNEL_STAGE_TARGET}/var/cache/ceralive-kernel-stage/candidate.deb" ]]; then
      printf 'damaged after source validation\n' >>"${!#}"
    fi ;;
  mount)
    event "mount $*"
    [[ "${FAIL_TOOL:-}" != mount ]] || exit 1
    destination="${!#}"
    printf '%s\n' "${destination}" >>"${FIXTURE}/mounts"
    if [[ "${destination}" == "${CERALIVE_KERNEL_STAGE_SOURCE}" ]]; then
      /usr/bin/rsync -a --delete "${FIXTURE}/booted/" "${destination}/" || exit 1
      checkpoint after_source_mount
    elif [[ "${destination}" == "${CERALIVE_KERNEL_STAGE_TARGET}" ]]; then
      checkpoint after_target_mount
    elif [[ "${destination}" == "${CERALIVE_KERNEL_STAGE_TARGET}/run" ]]; then
      checkpoint after_child_mounts
    fi ;;
  umount)
    event "umount $*"
    [[ "${FAIL_TOOL:-}" != umount ]] || exit 1
    awk -v path="$1" '$0!=path' "${FIXTURE}/mounts" >"${FIXTURE}/mounts.new"
    mv "${FIXTURE}/mounts.new" "${FIXTURE}/mounts"
    if [[ "$1" == "${CERALIVE_KERNEL_STAGE_TARGET}" && -e "${FIXTURE}/installed" ]]; then
      checkpoint after_unmount
    fi ;;
  findmnt)
    event "findmnt $*"
    [[ "${MOUNT_TABLE_ERROR:-0}" != 1 ]] || exit 2
    if [[ "$*" == '-rn -o TARGET' ]]; then
      cat "${FIXTURE}/mounts"
      [[ "${FINAL_MOUNT_LEAK:-0}" != 1 || ! -e "${FIXTURE}/installed" ]] \
        || printf '%s/run\n' "${CERALIVE_KERNEL_STAGE_TARGET}"
    else [[ ! -s "${FIXTURE}/mounts" ]]; [[ ! -s "${FIXTURE}/mounts" ]] && exit 1; exit 0; fi ;;
  e2fsck)
    event "fsck $*"
    [[ ! -s "${FIXTURE}/mounts" ]] || exit 9
    [[ "${FAIL_TOOL:-}" != fsck ]] || exit 4
    [[ "$1" != -fn || "${FAIL_TOOL:-}" != final-fsck ]] || fault final-fsck 4
    if [[ "$1" == -fy && "${KILL_AT:-}" == during_repair ]]; then
      printf 'partially repaired\n' >"${CERALIVE_KERNEL_STAGE_TARGET}/repair-write"
      checkpoint during_repair
    elif [[ "$1" == -fn ]]; then
      if [[ "${FAIL_TOOL:-}" == changed-journal ]]; then
        jq '.attempt="cccccccc-cccc-4ccc-8ccc-cccccccccccc"' "${FIXTURE}/state/kernel-state.json" >"${FIXTURE}/replacement" || exit 1
        cp "${FIXTURE}/replacement" "${FIXTURE}/state/kernel-state.json" || exit 1
      fi
      checkpoint final_fsck
    fi ;;
  rsync)
    event mirror
    [[ "$(field "${FIXTURE}/state/kernel-state.json" state)" == staging &&
       " $(selector get-order) " != *" $(target_bootname) "* &&
       ! -e "${CERALIVE_SYNC_RECEIPT_FILE}" &&
       ! -d "${FIXTURE}/rauc-data/slot.$(target_slot)/hash-old" &&
       "$(field "$(target_overlay)" status)" == invalid ]] || exit 9
    checkpoint mirror
    if [[ "${KILL_AT:-}" == during_mirror ]]; then
      printf 'partially copied\n' >"${CERALIVE_KERNEL_STAGE_TARGET}/rollback"
      checkpoint during_mirror
    fi
    [[ "${FAIL_TOOL:-}" != mirror ]] || exit 1
    exec /usr/bin/rsync "$@" ;;
  chroot)
    event dpkg
    cat >"${FIXTURE}/chroot-script"
    checkpoint dpkg
    [[ "${FAIL_TOOL:-}" != dpkg ]] || exit 1
    dpkg-deb -x "$1/var/cache/ceralive-kernel-stage/candidate.deb" "$1" || exit 1
    touch "${FIXTURE}/installed"
    rm -f "$1/var/cache/ceralive-kernel-stage/candidate.deb"
    checkpoint after_dpkg ;;
  boot-staging)
    event "boot $*"
    if [[ "${1:-}" == firmware-check ]]; then
      checkpoint firmware
      [[ "$#" -eq 6 && "$3" == --kernel-release && "$5" == --firmware-root &&
         "$6" == "${CERALIVE_KERNEL_STAGE_TARGET}/lib/firmware" ]] || exit 2
      case "${FIRMWARE_RC:-0}" in 1) printf 'missing: vendor/blob.bin\n' >&2; exit 1 ;; 2) exit 2 ;; esac
    else
      checkpoint boot_artifacts
      [[ "${FAIL_TOOL:-}" != boot-staging ]] || exit 1
    fi ;;
  boot-verify)
    event "verify $*"
    [[ "$#" -eq 4 && "$1" == --root-dir && "$3" == --dtb-name ]] || exit 2
    ! grep -qF "${CERALIVE_KERNEL_STAGE_TARGET}/" "${FIXTURE}/mounts" || exit 9
    checkpoint boot_verify
    [[ "${FAIL_TOOL:-}" != boot-verify ]] || exit 1 ;;
  dumpe2fs)
    event reserve
    [[ ! -s "${FIXTURE}/mounts" ]] || exit 9
    checkpoint reserve
    cat <<EOF
Filesystem magic number: 0xEF53
Filesystem state: clean
Filesystem features: extent
Block count: 1000000
Free blocks: 800000
Reserved block count: 10000
Block size: 4096
Inode count: 300000
Free inodes: ${CAPACITY_FINAL_FREE:-100000}
EOF
    ;;
  mv)
    if [[ "${*: -1}" == "${FIXTURE}/state/kernel-state.json" ]]; then
      case "${FAIL_TOOL:-}" in
        nul-readback|truncated-readback)
          /usr/bin/mv "$@" || exit 1
          if [[ "${FAIL_TOOL}" == nul-readback ]]; then
            printf '\0' >>"${*: -1}"
          else
            truncate -s -2 "${*: -1}"
          fi
          exit $? ;;
      esac
    fi
    # Simulate a successful rename followed by a read of the old valid journal.
    if [[ "${FAIL_TOOL:-}" == stale-readback && "${*: -1}" == "${FIXTURE}/state/kernel-state.json" ]]; then
      exit 0
    fi
    exec /usr/bin/mv "$@" ;;
  dd)
    [[ "${FAIL_RECORD_IO:-}" != spare-write || " $* " != *" of=${CERALIVE_BOOT_STATE_FILE}.2 "* ]] || exit 1
    exec /usr/bin/dd "$@" ;;
  sync)
    event "sync $*"
    if [[ "${1:-}" == -f ]]; then
      case "${FAIL_RECORD_IO:-}:${2##*/}" in
        spare-sync:boot_state.2|used-sync:boot_state.1) exit 1 ;;
      esac
      exec /usr/bin/sync "$@"
    fi
    [[ -z "${FAIL_SYNC:-}" || "${FAIL_SYNC}" != "${1:-}" ]] || exit 1
    state_file="${FIXTURE}/state/kernel-state.json"
    case "${1:-}" in
      '') checkpoint after_mirror ;;
      "${FIXTURE}/rauc-data/"*) checkpoint index_retired ;;
      "${CERALIVE_SYNC_RECEIPT_FILE}.tmp."*)
        if [[ "${HANDOFF_ROW:-}" == mirror ]]; then handoff_fault || exit 1; fi ;;
      *kernel-state.json.tmp.*)
        if [[ ! -e "${state_file}" ]]; then checkpoint before_staging; fi ;;
      *kernel-stage-intent.json.tmp.*)
        [[ "${FAIL_TOOL:-}" != intent-sync ]] || exit 1
        if grep -q '"target_write":"possible"' "$1"; then checkpoint before_write_intent; fi ;;
    esac
    if [[ "${1:-}" == *slot-overlay-?.json.tmp.* ]] && grep -q '"status":"pending"' "$1"; then
      checkpoint before_overlay
      [[ "${FAIL_TOOL:-}" != pending-sync ]] || fault pending-sync
    fi
    # An abort's overlay invalidation, i.e. after the pending overlay was written.
    if [[ "${1:-}" == *slot-overlay-?.json.tmp.* && "${FAIL_ABORT:-}" == overlay ]] &&
      grep -q '"status":"invalid"' "$1" && [[ "$(field "$(target_overlay)" status)" == pending ]]; then
      fault abort-overlay
    fi
    if [[ "${1:-}" == "${FIXTURE}/state" && -f "$(target_overlay)" ]] &&
      [[ -f "${state_file}" ]]; then
      case "$(field "${state_file}" state)/$(field "$(target_overlay)" status)" in
        staged/pending)
          if [[ "${HANDOFF_ROW:-}" == stage && ! -e "${FIXTURE}/injected" ]]; then handoff_fault || exit 1; fi
          checkpoint after_staged
          # The rename landed but its directory sync failed: an ambiguous commit.
          [[ "${FAIL_TOOL:-}" != staged-dir-sync ]] || fault staged-dir-sync ;;
        failed/invalid) checkpoint after_failed ;;
        staging/pending) checkpoint after_overlay ;;
        staging/invalid)
          if [[ "$(jq -r .target_write "${FIXTURE}/state/kernel-stage-intent.json" 2>/dev/null)" == possible ]]; then
            checkpoint after_write_intent
          else
            checkpoint after_invalid
          fi ;;
      esac
    fi
    if [[ "${1:-}" == *kernel-state.json.tmp.* ]] && grep -q '"state":"staged"' "$1"; then
      checkpoint before_staged
      case "${FAIL_TOOL:-}" in
        late-version) sed -i 's/7\.2\.0-ceralive2/7.3.0-ceralive2/' "$(target_overlay)" ;;
        late-vt) truncate -s -1 "$(target_overlay)"; printf '\v' >>"$(target_overlay)" ;;
        late-base) sed -i 's/"installedCount":3/"installedCount":4/' "$(target_overlay)" ;;
      esac
      if [[ "${FAIL_TOOL:-}" == late-* ]]; then cp "$(target_overlay)" "${FIXTURE}/damaged"; fi
      [[ "${FAIL_TOOL:-}" != staged-sync ]] || fault staged-sync
    elif [[ "${1:-}" == *kernel-state.json.tmp.* ]] && grep -q '"state":"failed"' "$1"; then
      checkpoint before_failed
      [[ "${FAIL_ABORT:-}" != state ]] || fault abort-state
    fi ;;
  *) exit 2 ;;
esac
