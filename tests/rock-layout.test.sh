#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/shared/layout.sh
[[ "$(BOARD_ID=rock-5b-plus ceralive_rootfs_mb)" == 4096 ]]
[[ "$(BOARD_ID=orange-pi-5-plus ceralive_rootfs_mb)" == 4096 ]]
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for board in orangepi5-plus x86-minipc; do
  assembler=lib/assemble-disk.sh
  boot_start=32768
  if [[ "$board" == x86-minipc ]]; then
    assembler=lib/assemble-disk-x86.sh
    boot_start=2048
  fi
  BOARD_ID=rock-5b-plus bash "$assembler" build --board "$board" --output "$work/$board" --no-format
  [[ $(stat -c %s "$work/$board") == 10737418240 ]]
  [[ $(sgdisk -i 1 "$work/$board" | awk '/First sector:/{print $3}') == "$boot_start" ]]
  [[ $(sgdisk -i 4 "$work/$board" | awk '/First sector:/{print $3}') == "$((boot_start + 8448*2048))" ]]
  [[ $(BOARD_ID="$board" ceralive_min_media_bytes) == 15000000000 ]]
done
bash lib/assemble-disk.sh build --board rock-5b-plus --output "$work/disk" --no-format
[[ $(stat -c %s "$work/disk") == 10737418240 ]]
source tests/preflash-verify.sh
source lib/common.sh
source lib/verify-disk.sh
check_gpt_geometry "$work/disk" rock-5b-plus
[[ "$FAILS" == 0 ]]
check_target_capacity "$work/disk" 15000000000 rock-5b-plus
[[ "$FAILS" == 0 ]]
check_target_capacity "$work/disk" 14999999999 rock-5b-plus
[[ "$FAILS" == 1 ]]
truncate -s 15000000001 "$work/oversized"
check_target_capacity "$work/oversized" 15000000000 rock-5b-plus
[[ "$FAILS" == 2 ]]
# Retain the default host growth regression too; the opt-in suite additionally
# exercises the target version and all supported layout forms.
source mkosi/runtime/ceralive-grow-data.sh
for image in disk orangepi5-plus x86-minipc; do
  sectors=$(part_field "$work/$image" 4 'Partition size')
  if unmarked_data_valid "$((sectors * 512))"; then
    echo "accepted compact $image without its factory marker"; exit 1
  fi
done
(
  growth_layout /boot/efi
  mkdir "$work/esp-defs"
  for n in 1 2 3 4; do
    info=$(sgdisk -i "$n" "$work/x86-minipc")
    label=$(sed -n "s/Partition name: '\(.*\)'/\1/p" <<<"$info")
    type=$(awk '/Partition GUID code:/{print $4}' <<<"$info")
    sectors=$(part_field "$work/x86-minipc" "$n" 'Partition size')
    first=$(part_field "$work/x86-minipc" "$n" 'First sector')
    printf 'part %s %s %s %s %s\n' "$label" "$type" "$((sectors * 512))" "$n" "$first"
    if (( n < 4 )); then printf '%s\n' "$info" >"$work/efi-before$n"; fi
  done >"$work/efi-table"
  grow_data_definitions "$work/esp-defs" data <"$work/efi-table"
  truncate -s "$CERALIVE_MIN_MEDIA_BYTES" "$work/x86-minipc"
  systemd-repart --offline=yes --definitions="$work/esp-defs" --empty=refuse --dry-run=no --discard=no "$work/x86-minipc"
  for n in 1 2 3; do sgdisk -i "$n" "$work/x86-minipc" >"$work/efi-after$n"; cmp "$work/efi-before$n" "$work/efi-after$n"; done
  data_fills_disk "$(part_field "$work/x86-minipc" 4 'First sector')" "$(( $(part_field "$work/x86-minipc" 4 'Partition size') * 512 ))" "$CERALIVE_MIN_MEDIA_BYTES"
)
mkdir "$work/mismatch"
if grow_data_definitions "$work/mismatch" data <"$work/efi-table"; then echo 'accepted EFI as RK3588'; exit 1; fi
mkdir "$work/defs"
: >"$work/table"
for n in 1 2 3 4; do
  info=$(sgdisk -i "$n" "$work/disk")
  label=$(sed -n "s/Partition name: '\(.*\)'/\1/p" <<<"$info")
  type=$(sed -n 's/Partition GUID code: \([^ ]*\).*/\1/p' <<<"$info")
  sectors=$(awk '/Partition size:/{print $3}' <<<"$info")
  first=$(awk '/First sector:/{print $3}' <<<"$info")
  printf 'part %s %s %s %s %s\n' "$label" "$type" "$((sectors * 512))" "$n" "$first" >>"$work/table"
  if (( n < 4 )); then printf '%s\n' "$info" >"$work/before$n"; fi
done
grow_data_definitions "$work/defs" data <"$work/table"
if (growth_layout /boot/efi; grow_data_definitions "$work/mismatch" data <"$work/table"); then echo 'accepted RK3588 as EFI'; exit 1; fi
start=$(part_field "$work/disk" 4 'First sector')
factory_bytes=$(( $(part_field "$work/disk" 4 'Partition size') * 512 ))
(( factory_bytes >= 1775 * 1048576 ))
if data_fills_disk "$start" "$factory_bytes" "$CERALIVE_MIN_MEDIA_BYTES"; then exit 1; fi
# Grow the actual GPT at the physical minimum before growing to larger media.
truncate -s "$CERALIVE_MIN_MEDIA_BYTES" "$work/disk"
systemd-repart --offline=yes --definitions="$work/defs" --empty=refuse --dry-run=no --discard=no "$work/disk"
minimum_data_bytes=$(( (CERALIVE_MIN_MEDIA_BYTES / 1048576 - 16 - 256 - 2 * 4096 - 1) * 1024 * 1024 ))
[[ "$(part_field "$work/disk" 4 'Partition size')" -ge "$((minimum_data_bytes / 512))" ]]
data_fills_disk "$start" "$(( $(part_field "$work/disk" 4 'Partition size') * 512 ))" "$CERALIVE_MIN_MEDIA_BYTES"
# Real ext4 metadata/reservations after growing a factory-size filesystem at
# that conservative floor must leave 1 GiB even after budgeting 256 MiB payload.
truncate -s "$factory_bytes" "$work/data.ext4"
mkfs.ext4 -q -F "$work/data.ext4"
truncate -s "$minimum_data_bytes" "$work/data.ext4"
resize2fs "$work/data.ext4" >/dev/null 2>&1
source lib/shared/slot-reserve.sh
reserve=$(slot_reserve_assert_ext4 "$work/data.ext4" data)
metadata=$(dumpe2fs -h "$work/data.ext4" 2>/dev/null)
read -r fs_blocks fs_block_size < <(awk -F: '$1=="Block count" {b=$2} $1=="Block size" {s=$2} END {print b,s}' <<<"$metadata")
(( fs_blocks * fs_block_size >= minimum_data_bytes - 1048576 ))
available=$(sed -n 's/.*field=bavail free=\([0-9]*\).*/\1/p' <<<"$reserve")
(( available - 256 * 1024 * 1024 >= CERALIVE_DATA_MIN_AVAILABLE_BYTES ))
printf 'minimum media data partition floor=%s; grown ext4 available=%s; factory payload budget=268435456\n' "$minimum_data_bytes" "$available"
truncate -s 32G "$work/disk"
systemd-repart --offline=yes --definitions="$work/defs" --empty=refuse --dry-run=no --discard=no "$work/disk"
for n in 1 2 3; do sgdisk -i "$n" "$work/disk" >"$work/after$n"; cmp "$work/before$n" "$work/after$n"; done
[[ "$(part_field "$work/disk" 4 'First sector')" == "$start" ]]
[[ "$(part_field "$work/disk" 4 'Partition size')" -gt "$((256*2048))" ]]
sgdisk --backup="$work/gpt1" "$work/disk"
systemd-repart --offline=yes --definitions="$work/defs" --empty=refuse --dry-run=no --discard=no "$work/disk"
sgdisk --backup="$work/gpt2" "$work/disk"
cmp "$work/gpt1" "$work/gpt2"
grep -q 'x-systemd.growfs' mkosi/customize/postinst.d/persistence.sh
echo 'ROCK geometry acceptance, mutation rejection and CLI precedence pass'
