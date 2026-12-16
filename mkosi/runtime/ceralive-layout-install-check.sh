#!/bin/sh
# Signed install-check runs before any slot write, including on older images.
set -eu
[ "${1:-}" = install-check ] || exit 1
refuse() {
    echo 'Unsupported root partition geometry; expected 4 GiB root slots.' >&2
    exit 78
}
# An install-check replaces RAUC's built-in compatibility check.
[ -n "${RAUC_SYSTEM_COMPATIBLE:-}" ] && [ "$RAUC_SYSTEM_COMPATIBLE" = "${RAUC_MF_COMPATIBLE:-}" ] || {
    echo 'Bundle does not match the installed board.' >&2
    exit 78
}
slots=$(awk '
    /^\[/ { section=$0 }
    /^device=/ && section=="[slot.rootfs.0]" { a=substr($0,8); na++ }
    /^device=/ && section=="[slot.rootfs.1]" { b=substr($0,8); nb++ }
    END { if (na!=1 || nb!=1) exit 1; print a,b }
' /etc/rauc/system.conf) || refuse
case "$slots" in
    '/dev/disk/by-partlabel/rootfs_a /dev/disk/by-partlabel/rootfs_b') prefix='' ;;
    '/dev/disk/by-partlabel/xrootfs_a /dev/disk/by-partlabel/xrootfs_b') prefix=x ;;
    *) refuse ;;
esac
root=$(findmnt -nro SOURCE /) || refuse
root=$(readlink -f "$root") || refuse
parent=$(lsblk -dnro PKNAME "$root") || refuse
[ -n "$parent" ] || refuse
for label in "${prefix}rootfs_a" "${prefix}rootfs_b"; do
    device=$(readlink -f "/dev/disk/by-partlabel/$label") || refuse
    [ "$(lsblk -dnro PKNAME "$device")" = "$parent" ] || refuse
    [ "$(lsblk -dnro PARTLABEL "$device")" = "$label" ] || refuse
    if [ "$device" = "$root" ]; then booted=yes; fi
    bytes=$(lsblk -bdnro SIZE "$device") || refuse
    [ "$bytes" = 4294967296 ] || refuse
done
[ "${booted:-no}" = yes ] || refuse
if [ -x /usr/libexec/ceralive/ceralive-data-ready ]; then
    /usr/libexec/ceralive/ceralive-data-ready --update || exit 78
fi
