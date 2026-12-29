#!/usr/bin/env bash
# Recreate one kernel sound card's userspace profile set after a no-signal probe.
set -uo pipefail
export LC_ALL=C

die() { printf 'audio-reprobe: %s\n' "$*" >&2; exit 1; }

passive=0
if [[ $# -eq 2 && "$1" == --passive && "$2" == HDMIIN ]]; then
  passive=1
  shift
fi
[[ $# -eq 1 && "$1" =~ ^[A-Za-z0-9_-]{1,32}$ ]] || die "invalid card id"
id="$1"
sysfs="${CERALIVE_AUDIO_SYSFS_ROOT:-/sys/class/sound}"
run_dir="${CERALIVE_AUDIO_RUN_DIR:-/run/ceralive}"
card_name=""
for card in "${sysfs}"/card[0-9]*; do
  [[ "${card##*/}" =~ ^card[0-9]+$ && -r "${card}/id" ]] || continue
  IFS= read -r candidate <"${card}/id" || continue
  if [[ "${candidate}" == "${id}" ]]; then
    card_name="${card##*/}"
    break
  fi
done
[[ -n "${card_name}" ]] || die "unknown card id"

# /run/ceralive is shared with other services; only this helper's files are private.
mkdir -p -- "${run_dir}" || die "cannot create runtime directory"
umask 077
stamp="${run_dir}/audio-reprobe-${id}.stamp"
exec 9>"${stamp}.lock" || die "cannot open card lock"
if [[ "$id" == HDMIIN && "$passive" == 0 ]]; then
  # Only one Start can reach the card lock. If it is busy, discovery
  # owns it: let cerastream wait for the node instead of triggering twice.
  exec 8>"${stamp}.start.lock" || die "cannot open Start lock"
  flock -n 8 || die "card reprobe already running"
  flock -n -E 75 9 || { [[ $? == 75 ]] && exit 0; die "cannot lock card"; }
else
  flock -n 9 || die "card reprobe already running"
fi
now="$(date +%s)" || die "cannot read current time"
check_budget() {
  [[ -e "$1" ]] || return 0
  IFS= read -r previous <"$1" || die "cannot read attempt stamp"
  [[ "${previous}" =~ ^[0-9]{1,12}$ ]] || die "invalid attempt stamp"
  (( now - 10#${previous} >= 30 )) || die "card reprobe rate limited"
}
check_budget "$stamp"
if (( passive )); then
  stamp="${stamp}.passive"
  check_budget "$stamp"
fi
# Failed attempts consume the same budget, preventing repeated device churn.
printf '%s\n' "${now}" >"${stamp}" || die "cannot record attempt"
timeout --signal=KILL 1s udevadm trigger --action=remove \
  --subsystem-match=sound "--sysname-match=${card_name}" || die "remove trigger failed"
timeout --signal=KILL 1s udevadm trigger --action=add \
  --subsystem-match=sound "--sysname-match=${card_name}" || die "add trigger failed"
# udev marks a card SOUND_INITIALIZED only on change, and PipeWire skips a card without it.
timeout --signal=KILL 1s udevadm trigger --action=change \
  --subsystem-match=sound "--sysname-match=${card_name}" || die "change trigger failed"
