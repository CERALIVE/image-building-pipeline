#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
helper="$work/bin/ceralive-data-ready"
install -m755 mkosi/runtime/ceralive-data-ready.sh "$helper"
sed 's|\$GROW_BOOT/grow.dat|$FIXTURE_MARKER|g' mkosi/runtime/ceralive-data-capacity-lib.sh >"$work/bin/ceralive-data-capacity-lib.sh"
export FIXTURE_MARKER="$work/grow.dat"
printf 'ceralive-ab-v3\n' >"$work/grow.dat"
cat >"$work/bin/sync" <<'SH'
#!/bin/bash
if [[ "$1" == -f && ( "$2" == /data || "$2" == /boot ) ]]; then exit 0; fi
exec /usr/bin/sync "$@"
SH
export CERALIVE_DATA_STATUS_FILE="$work/status"
export CONTROL_CALLS="$work/control-calls"
: >"$CONTROL_CALLS"
cat >"$work/bin/findmnt" <<'SH'
#!/bin/bash
case "$*" in
  '-nro SOURCE /') echo /dev/test2 ;;
  '-nro SOURCE /data') echo /dev/test4 ;;
  '-nro TARGET /data') echo "${DATA_TARGET:-/data}" ;;
  '-nro FSTYPE /data') echo ext4 ;;
  '-nro OPTIONS /data') echo "${DATA_OPTIONS:-rw,noatime}" ;;
  *) exit 1 ;;
esac
SH
cat >"$work/bin/lsblk" <<'SH'
#!/bin/bash
case "$*" in
  '-bdnro SIZE /dev/test') echo "${MEDIA_BYTES:-15000000000}" ;;
  '-bdnro SIZE /dev/test2') echo "${ROOT_BYTES:-4294967296}" ;;
  '-bdnro SIZE /dev/test4') echo "${PART_BYTES:-$(( (${MEDIA_BYTES:-15000000000} - 17334272*512 - 65536) / 4096 * 4096 ))}" ;;
  '-dnro START /dev/test4') echo 17334272 ;;
   '-dnro PKNAME /dev/test2') echo test ;;
  '-dnro PKNAME /dev/test4') echo "${DATA_PARENT:-test}" ;;
  '-dnro PARTLABEL /dev/test4') echo data ;;
  *) exit 1 ;;
esac
SH
cat >"$work/bin/systemctl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"$CONTROL_CALLS"
case "$*" in
  *ceralive-grow-data.service) [[ ${GROW_STATE:-success} == success ]] ;;
  *systemd-growfs@data.service) [[ ${FS_STATE:-success} == success ]] ;;
  *) exit 1 ;;
esac
SH
cat >"$work/bin/stat" <<'SH'
#!/bin/bash
[[ "$*" == '-f -c %b %S %a /data' ]] || exec /usr/bin/stat "$@"
if [[ ${SMALL_FS:-0} == 1 ]]; then echo '65536 4096 60000'
elif [[ ${LOW_FREE:-0} == 1 ]]; then echo '440000 4096 60000'
else echo '440000 4096 300000'; fi
SH
cat >"$work/bin/dumpe2fs" <<'SH'
#!/bin/bash
if [[ ${SMALL_FS:-0} == 1 ]]; then echo 'Block count: 65536'; else echo "Block count: $(( $(lsblk -bdnro SIZE /dev/test4) / 4096 ))"; fi
echo 'Block size: 4096'
SH
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
for state in failure pending; do
  if GROW_STATE=$state bash "$helper" >"$work/out" 2>&1; then echo 'growth not complete but readiness passed'; exit 1; fi
  grep -q 'refusing health confirmation/updates' "$work/out"
done
if FS_STATE=failure bash "$helper"; then exit 1; fi
if SMALL_FS=1 bash "$helper"; then exit 1; fi
if ROOT_BYTES=unknown bash "$helper"; then exit 1; fi
if DATA_PARENT=foreign bash "$helper"; then exit 1; fi
if LOW_FREE=1 bash "$helper" --update; then exit 1; fi
LOW_FREE=1 bash "$helper"
if PART_BYTES=1835008000 bash "$helper" --finish; then exit 1; fi
if SMALL_FS=1 bash "$helper" --finish; then exit 1; fi
[[ -e "$work/grow.dat" ]]
bash "$helper"
# Exercise the actual health consumer at mark_good, with no real RAUC effects.
install -m644 mkosi/runtime/ceralive-{kernel,healthy}-state-lib.sh "$work/"
sed '/^if \[\[ "${1:-}" == --partlabel-guard \]\]; then/,$d' mkosi/runtime/ceralive-healthcheck.sh >"$work/health"
(
  export CERALIVE_ACTIVATION_LOCK="$work/activation.lock"
  source "$work/health"
  partlabel_guard_ok() { return 0; }
  dpkg_integrity_ok() { return 0; }
  drill_guard_ok() { return 0; }
  export CERALIVE_DATA_READY_BIN="$helper"
  export RAUC_BIN=false
  for state in failure pending; do
    export GROW_STATE=$state
    : >"$CONTROL_CALLS"
    if mark_good; then echo 'health consumer ignored incomplete growth'; exit 1; fi
    grep -Fxq 'is-active --quiet ceralive-grow-data.service' "$CONTROL_CALLS"
  done
)
# Mount/grow/consumer sequencing is exercised dynamically by
# systemd-ordering-cycle.test.sh using rendered installed units and drop-ins.
echo 'data readiness failure/pending/success and health refusal pass'

# Undersized media is refused.
for media in 8000000000 14999999999; do
  if timeout 2s env MEDIA_BYTES="$media" bash "$helper" >"$work/capacity-error" 2>&1; then exit 1; else status=$?; fi
  [[ "$status" == 78 ]]
  grep -q 'no automatic retry or reboot' "$work/capacity-error"
done
MEDIA_BYTES=15000000000 bash "$helper"
if LOW_FREE=1 bash "$helper" --update; then exit 1; else [[ "$?" == 78 ]]; fi

# Repeated operator boots cannot refresh attempts or mark the undersized slot
# healthy. The existing selector spends A x3, B x3, then stays on last-resort A;
# neither readiness nor the selector schedules a reboot itself.
export CERALIVE_BOOT_STATE_FILE="$work/boot-state" CERALIVE_BOOT_ATTEMPTS=3
bs() { bash mkosi/platform/boot/ceralive-boot-state.sh "$@"; }
bs init
selected=""
for _ in {1..8}; do
  selected+="$(bs boot-select | cut -d' ' -f1)"
  if MEDIA_BYTES=8000000000 bash "$helper" >"$work/capacity-error" 2>&1; then exit 1; else [[ "$?" == 78 ]]; fi
done
[[ "$selected" == AAABBBAA ]]
[[ "$(bs get-left A)" == 0 ]]
[[ "$(bs get-left B)" == 0 ]]
! grep -Eq '^(reboot|restart|reset)( |$)' "$CONTROL_CALLS"
echo 'capacity boundary, terminal refusal and finite boot-attempt regression pass'

# Receipts distinguish every fatal readiness class without disclosing device paths.
for scenario in media growth filesystem incomplete full readonly inventory; do
  case "$scenario" in
    media) envs=(MEDIA_BYTES=8000000000); expected='media-too-small' ;;
    growth) envs=(GROW_STATE=failure); expected='partition-growth' ;;
    filesystem) envs=(FS_STATE=failure); expected='filesystem-growth' ;;
    incomplete) envs=(SMALL_FS=1); expected='filesystem-incomplete' ;;
    full) envs=(LOW_FREE=1); expected='data-full' ;;
    readonly) envs=(DATA_OPTIONS=ro); expected='data-unusable' ;;
    inventory) envs=(ROOT_BYTES=unknown); expected='readiness-failed' ;;
  esac
  if env "${envs[@]}" bash "$helper" --update; then exit 1; fi
  grep -q "^$expected " "$CERALIVE_DATA_STATUS_FILE"
done
bash "$helper"
[[ ! -e $CERALIVE_DATA_STATUS_FILE ]]

# Retail 16 GB policy: the floor and published 16 GB card sizes pass.
for media in 15000000000 15480000000 15931539456; do
  ROOT_BYTES=4294967296 MEDIA_BYTES=$media bash "$helper"
done
for media in 8000000000 14999999999; do
  if ROOT_BYTES=4294967296 MEDIA_BYTES=$media bash "$helper"; then exit 1; else [[ $? == 78 ]]; fi
done
bash "$helper" --finish
[[ ! -e "$work/grow.dat" ]]
# A later boot or OTA must not impose the new factory expansion on legacy data.
MEDIA_BYTES=14000000000 PART_BYTES=3221225472 LOW_FREE=1 bash "$helper" --finish
# A missing marker cannot make an unexpanded factory partition a valid v2 disk.
for mount in /boot /boot/efi; do
  if PART_BYTES=2147483136 bash "$helper" --check "$mount"; then
    echo "accepted unmarked data below 2 GiB on $mount"; exit 1
  fi
  PART_BYTES=2147483648 LOW_FREE=1 bash "$helper" --check "$mount"
done
