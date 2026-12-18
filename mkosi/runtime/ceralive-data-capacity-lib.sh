#!/usr/bin/env bash
# shellcheck disable=SC2034
# Measured floor for a retail 16 GB card. Published 16 GB cards measure about
# 15.48-15.93 GB; this floor stays about 3% below the smallest of them.
CERALIVE_MIN_MEDIA_BYTES=15000000000
CERALIVE_DATA_MIN_AVAILABLE_BYTES=1073741824 # 1 GiB available for update staging.
CERALIVE_GROW_PROFILE=ceralive-ab-v3
GROW_BOOT=/boot
GROW_FIRST=32768
GROW_TYPE=bc13c2ff-59e6-4262-a352-b275fd6f7172
GROW_MARKER=$GROW_BOOT/grow.dat

growth_layout() {
  case "$1" in
    /boot) ;;
    /boot/efi)
      GROW_BOOT=/boot/efi
      GROW_FIRST=2048
      GROW_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
      GROW_MARKER=$GROW_BOOT/grow.dat ;;
    *) return 1 ;;
  esac
}

# Unmarked v2 and already expanded v3 partitions must meet the v2 floor.
unmarked_data_valid() {
  [[ "$1" =~ ^[1-9][0-9]{0,14}$ ]] && (( $1 >= 2048 * 1048576 ))
}

data_fills_disk() {
  local start="$1" bytes="$2" media="$3" tail
  [[ "$start" == "$((GROW_FIRST + 8448 * 2048))" && "$bytes" =~ ^[1-9][0-9]{0,14}$ && "$media" =~ ^[1-9][0-9]{0,14}$ ]] || return 1
  tail=$((media - start * 512 - bytes))
  (( tail >= 33 * 512 && tail <= 1048576 ))
}
