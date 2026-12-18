#!/usr/bin/env bash
# Shared geometry and service-only device lookup for the real RAUC fixture.
# shellcheck source=lib/shared/layout.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/shared/layout.sh"

rauc_fixture_slot_images() {
  local work="$1" mb
  mb=$(BOARD_ID=rock-5b-plus ceralive_rootfs_mb)
  truncate -s "${mb}M" "${work}/slot-a.ext4" "${work}/slot-b.ext4"
}

rauc_fixture_gpt() {
  local work="$1" mb
  mb=$(BOARD_ID=rock-5b-plus ceralive_rootfs_mb)
  truncate -s "$((2 * mb + 108))M" "${work}/gpt.raw"
  sgdisk -o -n "1:2048:+${mb}M" -c 1:rootfs_a -n "2:0:+${mb}M" -c 2:rootfs_b "${work}/gpt.raw" >/dev/null
}

rauc_fixture_device_map() {
  local work="$1" slot_a="$2" slot_b="$3"
  mkdir -p "${work}/bin" "${work}/partlabels"
  ln -sfn -- "${slot_a}" "${work}/partlabels/rootfs_a"
  ln -sfn -- "${slot_b}" "${work}/partlabels/rootfs_b"
  # The service runs with a private -c configuration. Model the equivalent
  # installed paths and boot disk without exposing fake labels to host udev.
  cat >"${work}/bin/awk" <<'SH'
#!/bin/sh
if [ "$#" = 2 ] && [ "$2" = /etc/rauc/system.conf ]; then
  p=${FIXTURE_PREFIX:-}
  printf '[slot.rootfs.0]\ndevice=/dev/disk/by-partlabel/%srootfs_a\n[slot.rootfs.1]\ndevice=/dev/disk/by-partlabel/%srootfs_b\n' "$p" "$p" | /usr/bin/awk "$1"
else exec /usr/bin/awk "$@"; fi
SH
  cat >"${work}/bin/findmnt" <<'SH'
#!/bin/sh
if [ "$*" = '-nro SOURCE /' ]; then
  readlink -f "/dev/disk/by-partlabel/${FIXTURE_PREFIX:-}rootfs_${FIXTURE_SLOT:-a}"
elif [ "$*" = "-rn -o MAJ:MIN,FSTYPE,FSROOT -M ${CERALIVE_BOOT_DIR}" ]; then
  printf '%s\n' "${TEST_FAT-179:1 vfat /}"
elif [ "$*" = '-rn -o MAJ:MIN,FSTYPE,FSROOT -M /' ]; then
  printf '%s ext4 /\n' "${TEST_ROOT:-179:2}"
else exec /usr/bin/findmnt "$@"; fi
SH
  cat >"${work}/bin/lsblk" <<'SH'
#!/bin/sh
case "$1 $2" in
  '-rno MAJ:MIN,TYPE,PKNAME,PARTN,PARTLABEL')
    [ "${TEST_NO_PARTN:-0}" != 1 ] || exit 1
    if [ -n "${TEST_INVENTORY:-}" ]; then exec cat "$TEST_INVENTORY"; fi
    printf '179:1 part mmcblk0 1 boot\n179:2 part mmcblk0 2 rootfs_a\n179:3 part mmcblk0 3 rootfs_b\n'
    exit 0 ;;
  '-dnro PKNAME'|'-dnro PARTLABEL')
    for letter in a b; do
      label="${FIXTURE_PREFIX:-}rootfs_$letter"
      [ "$3" = "$(readlink -f "/dev/disk/by-partlabel/$label")" ] || continue
      if [ "$2" = PARTLABEL ]; then echo "$label"
      elif [ "$letter" = b ]; then echo "${FIXTURE_PARENT_B:-fixture}"
      else echo fixture; fi
      exit 0
    done ;;
  '-bdnro SIZE') if [ -f "$3" ]; then exec stat -c %s "$3"; fi ;;
esac
exec /usr/bin/lsblk "$@"
SH
  chmod +x "${work}/bin/"{awk,findmnt,lsblk}
  # Only the service's PATH gets this shim. The signed production hook remains
  # byte-identical and lsblk reads the real fixture loop devices, never host slots.
  cat >"${work}/bin/readlink" <<'SH'
#!/bin/sh
if [ "$#" = 2 ] && [ "$1" = -f ]; then
  case "$2" in
    /dev/disk/by-partlabel/rootfs_[ab]|/dev/disk/by-partlabel/xrootfs_[ab])
      work=$(dirname "$(dirname "$0")")
      exec /usr/bin/readlink -f "$work/partlabels/${2##*/}"
      ;;
  esac
fi
exec /usr/bin/readlink "$@"
SH
  chmod +x "${work}/bin/readlink"
}
