#!/bin/bash
# ACP probes the receiver only at card creation. Wait for the first usable
# link without holding up boot or changing WirePlumber's profile choice.
set -uo pipefail
export LC_ALL=C
pcm="${CERALIVE_ASOUND_ROOT:-/proc/asound}/HDMIIN/pcm0c/sub0/status"

receiver() {
  timeout -s KILL 2 pw-cli ls Device | awk '
    $1 == "id" { id = $2; sub(/,$/, "", id) }
    $1 == "device.name" && $3 ~ /^"alsa_card[.]platform-(hdmi-receiver|hdmirx)-sound"$/ { print id }
  '
}

locked() {
  timeout -s KILL 2 v4l2-ctl -d /dev/hdmirx --query-dv-timings 2>/dev/null |
    grep -E '^[[:space:]]*Active width: [1-9][0-9]*$' >/dev/null
}

attempts=0
backoff=0
while :; do
  sleep 2 || exit 1
  # Keep sampling through the passive cooldown. Loss rearms discovery
  # but cannot bring the next attempt forward.
  if (( backoff > 0 )); then ((backoff-=1)); fi
  # Ignore transient modes during HDMI negotiation.
  if ! locked; then
    attempts=0
    continue
  fi
  (( backoff == 0 )) || continue
  sleep 1 || exit 1
  locked || { attempts=0; continue; }

  # A saved Start may already have replaced the card while we waited.
  device=$(receiver) || continue
  [[ "$device" =~ ^[0-9]+$ ]] || continue
  profiles=$(timeout -s KILL 2 pw-cli enum-params "$device" EnumProfile) || continue
  [[ "$profiles" != *'String "input:'* ]] || exit 0
  [[ "$profiles" == *'String "off"'* && "$profiles" == *'String "pro-audio"'* ]] || continue
  if (( attempts == 2 )); then
    while locked; do sleep 2 || exit 1; done
    attempts=0
    continue
  fi
  active=$(timeout -s KILL 2 pw-cli enum-params "$device" Profile) || continue
  [[ "$active" == *'String "off"'* ]] || continue
  nodes=$(timeout -s KILL 2 pw-cli ls Node) || continue
  if grep -Eq 'node[.]name = "alsa_input[.]platform-(hdmi-receiver|hdmirx)-sound[.]' <<<"$nodes"; then
    exit 0
  fi
  [[ -r "$pcm" && "$(<"$pcm")" == closed ]] || continue
  ((attempts+=1))
  "${0%/*}/ceralive-audio-reprobe" --passive HDMIIN
  backoff=15
done
