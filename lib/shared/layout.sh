#!/usr/bin/env bash
# Boardless geometry fixtures and single-slot images retain their v2 contract.
ceralive_factory_ab() {
  [[ "${2:-false}" == false ]] || return 1
  case "$1" in
    rock-5b-plus|orangepi5-plus|orange-pi-5-plus|x86-minipc) return 0 ;;
    *) return 1 ;;
  esac
}
ceralive_factory_mb() { echo 10240; }
ceralive_rootfs_mb() {
  echo 4096
}
ceralive_data_floor_mb() {
  if ceralive_factory_ab "${BOARD_ID:-}" "${1:-false}"; then echo 1775; else echo 2048; fi
}
stage_factory_data_floor() {
  if ceralive_factory_ab "$2" "$3"; then
    sed -i "s/^SizeMinBytes=2048M$/SizeMinBytes=$(BOARD_ID="$2" ceralive_data_floor_mb "$3")M/" "$1"
  fi
}
stage_factory_marker() {
  if ceralive_factory_ab "$2" "$3"; then
    printf '%s\n' "$CERALIVE_GROW_PROFILE" >"$1/grow.dat"
  fi
}

# One policy shared with the installed runtime readiness check.
# shellcheck source=mkosi/runtime/ceralive-data-capacity-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../mkosi/runtime/ceralive-data-capacity-lib.sh"
ceralive_min_media_bytes() {
  if ceralive_factory_ab "${BOARD_ID:-}"; then
    echo "$CERALIVE_MIN_MEDIA_BYTES"
  else echo 0; fi
}
