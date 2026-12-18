#!/bin/bash
# Requires ceralive-kernel-state-lib.sh. Compare fields from one validated receipt.
read_healthy_state() {
  local record key
  [[ -f "$1" && ! -L "$1" && -r "$1" ]] || return 1
  # read -d '' returns success on a NUL, which no JSON receipt can contain.
  if IFS= read -r -d '' record <"$1"; then return 1; fi
  local -n receipt="$2"
  kernel_json_read_object "${record}" "$2" 'boot_id slot build_id dpkg_status_sha256 recorded_at' || return 1
  for key in boot_id build_id dpkg_status_sha256; do
    receipt[${key}]="$(kernel_json_unquote "${receipt[${key}]:-}")" &&
      [[ -n "${receipt[${key}]}" ]] || return 1
  done
}
