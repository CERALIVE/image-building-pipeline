#!/bin/bash
# systemd 257 matches repart definitions by type and order, not Label.
set -euo pipefail
# shellcheck source=mkosi/runtime/ceralive-data-capacity-lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/ceralive-data-capacity-lib.sh"

# Input: lsblk --bytes --raw --paths --output TYPE,PARTLABEL,PARTTYPE,SIZE,PARTN,START (arbitrary order).
# Validate the entire known layout before permitting any disk mutation. Generate
# one ordered definition per existing partition; never invent a missing B slot.
grow_data_definitions() {
  local dest="$1" data_label="$2" prefix kind label type bytes number start extra previous_end="$GROW_FIRST" index=0 names="" sorted
  case "$data_label" in data) prefix="" ;; xdata) prefix=x ;; *) return 1 ;; esac
  local generic=0fc63daf-8483-4772-8e79-3d69d8477de4
  local boot="$GROW_TYPE" expected_type conf
  sorted=$(LC_ALL=C sort -k5,5n) || return 1
  while read -r kind label type bytes number start extra; do
    [[ "$kind" != disk && "$kind" != loop ]] || continue
    [[ "$kind" == part && "$bytes" =~ ^[1-9][0-9]{0,14}$ && "$number" =~ ^[1-4]$ ]] || return 1
    [[ "$start" =~ ^[1-9][0-9]{0,15}$ && -z "$extra" ]] || return 1
    (( number == index + 1 )) || return 1
    (( bytes >= 268435456 && bytes % 4096 == 0 )) || return 1
    # START is always in 512-byte sectors, including on 4K-sector devices.
    # Partition numbers alone cannot establish physical order or non-overlap.
    (( start == previous_end )) || return 1
    previous_end=$((start + bytes / 512))
    expected_type="$generic"
    case "$label" in
      "${prefix}boot") expected_type="$boot"; [[ "$bytes" == 268435456 ]] || return 1 ;;
      "${prefix}rootfs_a"|"${prefix}rootfs_b")
        [[ "$bytes" == 4294967296 ]] || return 1 ;;
      "$data_label") (( bytes >= 1775 * 1048576 )) || return 1 ;;
      *) return 1 ;;
    esac
    [[ "${type,,}" == "$expected_type" ]] || return 1
    index=$((index + 1))
    names+="${label} "
    printf -v conf '%s/%02d.conf' "$dest" "$index"
    {
      printf '[Partition]\nType=%s\nSizeMinBytes=%s\n' "$type" "$bytes"
      if [[ "$label" != "$data_label" ]]; then printf 'SizeMaxBytes=%s\n' "$bytes"; fi
      # No Format, CopyFiles or Label: preserve existing contents and identity.
    } >"$conf" || return 1
  done <<<"$sorted"
  [[ "$names" == "${prefix}boot ${prefix}rootfs_a ${prefix}rootfs_b ${data_label} " \
    || "$names" == "${prefix}boot ${prefix}rootfs_a ${data_label} " ]]
}

grow_data_is_block_device() { [[ -b "$1" ]]; }

# The mount and fsck use PARTLABEL, which is global across all attached disks.
growth_device() {
  local label="$1" rows path
  rows=$(lsblk -nrpo PATH,PARTLABEL,TYPE) || return 1
  path=$(awk -v label="$label" '$2==label && $3=="part" {print $1}' <<<"$rows")
  [[ "$path" == /dev/* && "$path" != *$'\n'* && "$(lsblk -dnro PKNAME "$path")" == "$parent" ]] || return 1
  printf '%s\n' "$path"
}

grow_data_main() {
  local data_label="$1" root parent disk table root_label prefix media root_bytes minimum ro boot data start bytes
  case "$data_label" in data) prefix="" ;; xdata) prefix=x ;; *) return 1 ;; esac
  root="$(findmnt -nro SOURCE /)"
  root="$(readlink -f "$root")"
  grow_data_is_block_device "$root" || return 1
  root_label="$(lsblk -dnro PARTLABEL "$root")"
  [[ "$root_label" == "${prefix}rootfs_a" || "$root_label" == "${prefix}rootfs_b" ]] || return 1
  parent="$(lsblk -dnro PKNAME "$root")"
  [[ "$parent" =~ ^[a-zA-Z0-9._-]+$ ]] || return 1
  disk="/dev/$parent"
  grow_data_is_block_device "$disk" || return 1
  boot=$(growth_device "${prefix}boot")
  [[ "$(readlink -f "$(findmnt -nro SOURCE "$GROW_BOOT")")" == "$boot" ]] || return 1
  data=$(growth_device "$data_label")
  [[ "$(readlink -f "/dev/disk/by-partlabel/$data_label")" == "$data" ]] || return 1
  # Unmarked v2 media, including both sides of an OTA, never enter repart.
  if [[ ! -e "$GROW_MARKER" ]]; then
    bytes=$(lsblk -bdnro SIZE "$data") || return 1
    unmarked_data_valid "$bytes" || {
      echo 'Unmarked data partition must be at least 2 GiB; refusing automatic growth' >&2
      return 1
    }
    return 0
  fi
  [[ "$(<"$GROW_MARKER")" == "$CERALIVE_GROW_PROFILE" ]] || return 1
  [[ "$(lsblk -dnro LOG-SEC "$disk")" == 512 && "$(lsblk -dnro RO "$data")" == 0 ]] || return 1
  # Refuse before repart can write GPT or touch an already failing card.
  root_bytes=$(lsblk -bdnro SIZE "$root")
  [[ "$root_bytes" == 4294967296 ]] || return 1
  minimum=$CERALIVE_MIN_MEDIA_BYTES
  media=$(lsblk -bdnro SIZE "$disk")
  [[ "$media" =~ ^[1-9][0-9]{0,14}$ ]] || return 1
  (( media >= minimum )) || { echo 'Refusing to grow data: card too small' >&2; return 78; }
  ro=$(lsblk -dnro RO "$disk")
  [[ "$ro" == 0 ]] || { echo 'Refusing to grow data: card read-only or unknown' >&2; return 78; }
  table="$(lsblk --bytes --noheadings --raw --paths --sort PARTN --output TYPE,PARTLABEL,PARTTYPE,SIZE,PARTN,START "$disk")"
  GROW_DATA_DEFS="$(mktemp -d /run/ceralive-grow-data.XXXXXX)"
  trap 'rm -rf -- "$GROW_DATA_DEFS"' EXIT
  grow_data_definitions "$GROW_DATA_DEFS" "$data_label" <<<"$table" || {
    echo 'Refusing to grow data: unexpected boot-disk partition layout' >&2
    return 1
  }
  [[ -s "$GROW_DATA_DEFS/04.conf" ]] || return 1
  # Repart otherwise discards unallocated space, including the raw bootloader.
  systemd-repart --definitions="$GROW_DATA_DEFS" --empty=refuse --dry-run=no --discard=no "$disk" || return 1
  udevadm settle --timeout=15
  [[ "$(growth_device "$data_label")" == "$data" && "$(readlink -f "/dev/disk/by-partlabel/$data_label")" == "$data" ]] || return 1
  read -r start bytes < <(lsblk -bdnro START,SIZE "$data")
  data_fills_disk "$start" "$bytes" "$media" || {
    echo 'Kernel has not adopted the expanded data partition; retry on next boot' >&2
    return 1
  }
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  growth_layout "${2:?boot mount required}"
  grow_data_main "${1:?data partition label required}"
fi
