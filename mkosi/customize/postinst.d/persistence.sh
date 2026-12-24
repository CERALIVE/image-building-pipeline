#!/usr/bin/env bash
#
# postinst.d/persistence.sh — what survives a slot swap, and what must not change
# outside one.
#
# Sourced by customize/postinst-lib.sh (never executed). One concern seen from
# both sides of the A/B boundary:
#
#   * setup_data_persistence  the /data skeleton, the first-boot migration and
#                             the bind mounts that keep config, logs and WiFi
#                             profiles ACROSS a RAUC slot swap — plus
#                             /usr/local/bin/ceralive-update, the entrypoint
#                             that performs the swap.
#   * the three DIAGNOSABILITY installers (journald retention, the persistent
#                             machine-id, the one-time journal-dir migration).
#                             They live here because all three are statements
#                             about what /data holds and what survives a slot
#                             swap; machine-id in particular USED to be part of
#                             setup_data_persistence and was moved out because a
#                             validated identity needs its own ordered unit.
#   * freeze_boot_packages    the apt-mark holds + name+version pin that stop the
#                             boot stack changing WITHOUT one, because
#                             docs/partition-contract.md rule 3 puts
#                             kernel/DTB/initrd inside the slot.
#   * setup_slot_sync         installs /usr/libexec/ceralive/ceralive-slot-sync
#                             (task 26) — the verified local rsync mirror of the
#                             booted slot onto the other, lagged one — plus its
#                             oneshot unit and rsync exclude list. Called from
#                             configure_services() (postinst.d/services.sh),
#                             not from this module's own callers, the same
#                             cross-module pattern hardware.sh's setup_*
#                             functions already use.
#
# They are the same contract read forwards and backwards — state is persistent
# because the rootfs is disposable, and the rootfs is only safely disposable
# because apt cannot rewrite the boot stack underneath a committed slot.
#
# CALL ORDER IS NOT DEFINED HERE. freeze_boot_packages must run LAST in the
# runtime executor's main(), after every apt transaction in that layer; that
# ordering lives in mkosi.images/runtime/mkosi.postinst.chroot and moving the
# definition into this module does not touch it.
#
# resolve_partlabel: deliberately NOT re-implemented here. There are exactly
# three copies of that resolver in the repo (lib/common.sh, the entry
# postinst-lib.sh, and platform/boot/install-boot.sh) and a fourth would be one
# more place for the bench-label overlay to drift. This module is always sourced
# through the entry, which provides it.
#
# CHROOT-SAFE STANDALONE: like every module under postinst.d/, this file carries
# its own declare -F-guarded log()/die() fallbacks. The modules are sourced
# inside mkosi SUBIMAGE CHROOTS where the repo's lib/ is NOT mounted, so a module
# must never assume that anything else has already been sourced.
#
# shellcheck shell=bash

if ! declare -F log >/dev/null 2>&1; then
  log() { printf '[runtime-lib] %s\n' "$*" >&2; }
fi
if ! declare -F die >/dev/null 2>&1; then
  die() { log "FATAL: $*"; exit 1; }
fi


# --- 12. Persist user-mutable state on /data (verbatim, postinst section 12) -
setup_data_persistence() {
  local data_root="/data" data_partlabel
  data_partlabel="$(resolve_partlabel data)"
  local workdir="/opt/ceralive" nm_conn="/etc/NetworkManager/system-connections"

  log "persisting CeraLive state on ${data_root} (config/logs/wifi/srtla)"

  local grow_order="" boot_mount=/boot boot_unit=boot.mount
  if [[ "${SINGLE_SLOT_FALLBACK:-false}" == false ]]; then
    grow_order=",x-systemd.after=ceralive-grow-data.service,x-systemd.requires=ceralive-grow-data.service"
    if [[ "${FAMILY:-}" == x86_64 || "${ARCH:-}" == amd64 ]]; then
      boot_mount=/boot/efi
      boot_unit=boot-efi.mount
    fi
  fi
  if ! grep -qE "^[^#]*[[:space:]]${data_root}[[:space:]]" /etc/fstab 2>/dev/null; then
    mkdir -p "${data_root}"
    printf 'PARTLABEL=%s\t%s\text4\tdefaults,noatime,nofail,x-systemd.growfs%s\t0\t2\n' \
      "${data_partlabel}" "${data_root}" "$grow_order" >>/etc/fstab
  fi

  if [[ -n "$grow_order" ]]; then
    mkdir -p /etc/systemd/system/ceralive-migrate-data.service.d
    install -D -m 0755 "${CERALIVE_RUNTIME_SRC:?}/ceralive-grow-data.sh" /usr/libexec/ceralive/ceralive-grow-data
    cat >/etc/systemd/system/ceralive-grow-data.service <<UNIT
[Unit]
Description=Grow persistent data partition to the boot disk capacity
DefaultDependencies=no
Wants=systemd-udev-settle.service
After=systemd-udev-settle.service
Requires=${boot_unit}
After=${boot_unit}
Before=data.mount

[Service]
Type=oneshot
ExecStart=/usr/libexec/ceralive/ceralive-grow-data ${data_partlabel} ${boot_mount}
RemainAfterExit=yes
UNIT
    cat >/etc/systemd/system/ceralive-migrate-data.service.d/data-growth.conf <<UNIT
[Unit]
Requires=systemd-growfs@data.service
After=systemd-growfs@data.service

[Service]
ExecStartPre=/usr/libexec/ceralive/ceralive-data-ready --finish ${boot_mount}
UNIT

    install -D -m 0644 "${CERALIVE_RUNTIME_SRC:?}/ceralive-data-capacity-lib.sh" /usr/libexec/ceralive/ceralive-data-capacity-lib.sh
    install -D -m 0755 "${CERALIVE_RUNTIME_SRC:?}/ceralive-data-ready.sh" /usr/libexec/ceralive/ceralive-data-ready
    cat >/etc/systemd/system/ceralive-data-ready.service <<UNIT
[Unit]
Description=Verify persistent data readiness for health and updates
Wants=ceralive-grow-data.service data.mount systemd-growfs@data.service
After=ceralive-grow-data.service data.mount systemd-growfs@data.service

[Service]
Type=oneshot
ExecStart=/usr/libexec/ceralive/ceralive-data-ready --check ${boot_mount}
TimeoutStartSec=30s
Restart=no
RemainAfterExit=yes
UNIT
    # fstab starts fsck as a sibling of the mount. It must not repair-write a
    # refused card while the mount itself is still waiting for partition growth.
    local data_fsck
    data_fsck=$(systemd-escape --path --template=systemd-fsck@.service "/dev/disk/by-partlabel/${data_partlabel}")
    mkdir -p "/etc/systemd/system/${data_fsck}.d"
    cat >"/etc/systemd/system/${data_fsck}.d/data-growth.conf" <<'UNIT'
[Unit]
Requires=ceralive-grow-data.service
After=ceralive-grow-data.service
UNIT
    # Gate update owners without adding a hard SSH/rescue dependency.
    # SSH still requires enablement and a successful persistent-identity guard.
    local consumer
    for consumer in ceralive-healthcheck ceralive rauc rauc-hawkbit-updater; do
      mkdir -p "/etc/systemd/system/${consumer}.service.d"
      cat >"/etc/systemd/system/${consumer}.service.d/data-ready.conf" <<'UNIT'
[Unit]
Requires=ceralive-data-ready.service
After=ceralive-data-ready.service

[Service]
ExecStartPre=/usr/libexec/ceralive/ceralive-data-ready
UNIT
    done
  fi

  mkdir -p /usr/local/sbin
  cat >/usr/local/sbin/ceralive-migrate-data <<EOF
#!/bin/bash
# CeraLive first-boot data migration + /data skeleton. Idempotent; re-runs and
# A/B slot swaps preserve user state but refresh CeraUI build stamps.
set -euo pipefail
DATA="${data_root}"
WORKDIR="${workdir}"
NM_CONN="${nm_conn}"
EOF
  cat >>/usr/local/sbin/ceralive-migrate-data <<'EOF'

log() { logger -t ceralive-migrate -- "$*" 2>/dev/null || true; echo "ceralive-migrate: $*"; }

[ -d "$DATA" ] || { log "ERROR: $DATA missing (data partition not mounted?)"; exit 1; }

mkdir -p "$DATA/ceralive" "$DATA/log" "$DATA/nm/system-connections" "$DATA/srtla"
# OTA (task 41): RAUC bundle download dir + the rendered per-device hawkBit
# updater config dir, BOTH on /data (never the rootfs slot). The updater config
# carries the DDI token → 0700.
mkdir -p "$DATA/ceralive/rauc-downloads" "$DATA/ceralive/hawkbit-updater"
chmod 0755 "$DATA/ceralive" "$DATA/log" "$DATA/srtla" "$DATA/ceralive/rauc-downloads"
chmod 0700 "$DATA/nm" "$DATA/nm/system-connections" "$DATA/ceralive/hawkbit-updater"

# Cert-rotation store (task 42): persistent intermediate/leaf certs + the staging
# dir a rotation bundle's install hook drops candidates into. The .rauc-certs-slot
# placeholder is the [slot.certs.0] device referenced by /etc/rauc/system.conf so a
# cert-rotation .raucb can target it without a reflash. On /data → survives A/B.
mkdir -p "$DATA/ceralive/certs/incoming"
chmod 0755 "$DATA/ceralive/certs" "$DATA/ceralive/certs/incoming"
[ -e "$DATA/ceralive/certs/.rauc-certs-slot" ] || : >"$DATA/ceralive/certs/.rauc-certs-slot"

# ONE-TIME legacy config migration: /etc/ceralive/config.json -> /data, then drop
# the legacy copy so /data is the single source of truth.
if [ -f /etc/ceralive/config.json ] && [ ! -e "$DATA/ceralive/config.json" ]; then
    log "migrating legacy /etc/ceralive/config.json -> $DATA/ceralive/config.json"
    cp -a /etc/ceralive/config.json "$DATA/ceralive/config.json"
    rm -f /etc/ceralive/config.json
fi

# Seed the CeraUI working dir + /var/log + NM connections before the binds shadow
# them (missing entries can be seeded again after rollback). "public" is the frontend
# static-serving symlink ($WORKDIR/public -> /var/www/ceralive) the CeraUI .deb
# ships; the $DATA/ceralive:$WORKDIR bind below shadows it, so it must be seeded
# onto /data or the frontend 404s. cp -a copies the symlink itself (never the bulk
# /var/www asset tree, which stays on the rootfs to track image/OTA updates); the
# -L guards catch a target-absent symlink and never clobber an existing /data entry.
if [ -d "$WORKDIR" ] && ! mountpoint -q "$WORKDIR"; then
    for f in "$WORKDIR"/*.json "$WORKDIR/revision" "$WORKDIR/public"; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        base="$(basename "$f")"
        if [ -e "$DATA/ceralive/$base" ] || [ -L "$DATA/ceralive/$base" ]; then
            continue
        fi
        if [ "$base" = revision ]; then
            # Rollback can leave this label absent. It must not block the binds.
            cp -a "$f" "$DATA/ceralive/$base" || log "WARN: could not seed CeraUI revision"
        else
            cp -a "$f" "$DATA/ceralive/$base"
        fi
    done
fi
if ! mountpoint -q /var/log; then
    cp -a /var/log/. "$DATA/log/" 2>/dev/null || true
fi
if [ -d "$NM_CONN" ] && ! mountpoint -q "$NM_CONN"; then
    cp -a "$NM_CONN"/. "$DATA/nm/system-connections/" 2>/dev/null || true
fi

# CeraUI's build stamps (`revision` = its commit, `version` = its CalVer). CeraUI
# reads them from its working dir, which the bind replaces with $DATA/ceralive, so
# a copy seeded there once would name the first image's CeraUI forever, even after
# OTAs. While the installed ceralive-device is the one this slot's image was built
# with, link both to the copies its app layer kept
# (mkosi.images/app/mkosi.postinst.chroot::keep_ceraui_build_stamps), replacing
# any older file. Both slots use the same link target path, so a link is only
# right on a slot whose installed package matches its kept copies.
#
# For each stamp without a matching copy (including partial captures), links
# to the kept copies are removed. A regular file is checked against the md5sums
# of the installed package instance, as dpkg-query reports them: dpkg writes the
# stamps through the bind, so a file that matches is the package's and stays,
# and one that differs is a stale seed or another slot's and goes. When dpkg
# cannot name one installed instance, or its md5sums lack a valid entry for the
# file, regular files are left alone. Without stamps CeraUI shows the dpkg
# version.
# NON-FATAL: a problem here costs a version label, never the binds below.
CERAUI_STAMPS=/usr/libexec/ceralive/ceraui-stamps
installed="$(dpkg-query -W -f='${Version}' ceralive-device 2>/dev/null)" || installed=""
stamped_for="$(cat "$CERAUI_STAMPS/package-version" 2>/dev/null)" || stamped_for=""
unset sums
for name in revision version; do
    src="$CERAUI_STAMPS/$name"
    dest="$DATA/ceralive/$name"
    if [ -n "$installed" ] && [ "$installed" = "$stamped_for" ] && [ -f "$src" ]; then
        [ "$(readlink "$dest" 2>/dev/null || true)" != "$src" ] || continue
        log "pointing $dest at this slot's CeraUI $name stamp"
        if ! { ln -sfT "$src" "$dest.stamp-link" && mv -fT "$dest.stamp-link" "$dest"; }; then
            rm -f "$dest.stamp-link" 2>/dev/null || true
            log "WARN: could not link $dest; CeraUI may show an older $name"
        fi
        continue
    fi
    case "$(readlink "$dest" 2>/dev/null || true)" in
        "$CERAUI_STAMPS"/*)
            log "removing $dest: no matching copy of this slot's $name"
            rm -f "$dest" 2>/dev/null || log "WARN: could not remove $dest; CeraUI may show another build's $name"
            continue ;;
    esac
    [ -n "$installed" ] && [ -f "$dest" ] && [ ! -L "$dest" ] || continue
    if [[ ! -v sums ]]; then
        sums="$(dpkg-query --control-show ceralive-device md5sums 2>/dev/null)" || sums=""
    fi
    [ -n "$sums" ] || continue
    want="$(printf '%s\n' "$sums" | awk -v p="opt/ceralive/$name" 'NF == 2 && $2 == p { n++; d = $1 } END { if (n == 1) print d }' 2>/dev/null)" || continue
    printf '%s' "$want" | grep -Eqx '[0-9a-f]{32}' || continue
    have="$(md5sum < "$dest" 2>/dev/null | awk '{ print $1 }')" || continue
    [ -n "$have" ] && [ "$have" != "$want" ] || continue
    log "removing $dest: it is not the installed ceralive-device's $name"
    rm -f "$dest" 2>/dev/null || log "WARN: could not remove $dest; CeraUI may show another build's $name"
done

# machine-id is NOT handled here. It used to be — an `[ -s ]` seed plus a
# `mount --bind ... || true`, which accepted systemd's literal `uninitialized`
# first-boot marker as a board identity and skipped its own bind whenever
# /etc/machine-id was already a mountpoint. A board carrying that mechanism was
# measured with TWENTY journal directories and an /etc copy that disagreed with
# the /data one. It now belongs to ceralive-machine-id.service, which validates
# the value and COMMITS it to /etc rather than mounting over it; this unit only
# guarantees the /data/ceralive directory that holds it.

# Relocate first-boot hostname state onto /data (contract §6). The local
# allocation lock stays under /run because it is process coordination only.
for n in host_index hostname_consumers_pending; do
    if [ -e "/etc/ceralive/$n" ] && [ ! -L "/etc/ceralive/$n" ]; then
        [ -e "$DATA/ceralive/$n" ] || cp -a "/etc/ceralive/$n" "$DATA/ceralive/$n"
        rm -f "/etc/ceralive/$n"
    fi
    [ -L "/etc/ceralive/$n" ] || ln -s "$DATA/ceralive/$n" "/etc/ceralive/$n" 2>/dev/null || true
done

# RAUC bundle URL lives on /data (never hardcoded). Seed a disabled default.
if [ ! -e "$DATA/ceralive/update.conf" ]; then
    log "seeding $DATA/ceralive/update.conf (OTA disabled until BUNDLE_URL is set)"
    cat >"$DATA/ceralive/update.conf" <<'CONF'
# CeraLive OS update (RAUC) configuration — persistent /data, editable on device.
# Consumed by /usr/local/bin/ceralive-update.
# BUNDLE_URL : local .raucb or HTTPS verity bundle. Empty = OTA disabled.
# CHANNEL    : release channel hint (informational; URL is authoritative).
BUNDLE_URL=
CHANNEL=stable
# Boot healthcheck (task 29) — gates `rauc mark-good` on real streaming health.
# IRL_SERVER_HOST            : irl-srt-server host for the SRT reach check (empty = skip; warns only).
# IRL_SERVER_SRT_PORT        : SRT/SRTLA port (TCP-reach probed).
# HEALTHCHECK_TIMEOUT        : seconds to reach health before giving up (→ rollback).
# HEALTHCHECK_RETRY_INTERVAL : seconds between health attempts.
IRL_SERVER_HOST=
IRL_SERVER_SRT_PORT=9000
HEALTHCHECK_TIMEOUT=60
HEALTHCHECK_RETRY_INTERVAL=5
CONF
    chmod 0644 "$DATA/ceralive/update.conf"
fi

log "data persistence ready (config/logs/wifi/srtla on $DATA)"
exit 0
EOF
  chmod +x /usr/local/sbin/ceralive-migrate-data

  cat >/etc/systemd/system/ceralive-migrate-data.service <<EOF
[Unit]
Description=CeraLive one-time data migration + /data skeleton
# Seeds the /data skeleton (log, ceralive, nm) that the bind mounts below shadow,
# so it MUST run in the local-fs setup phase: after ${data_root} is mounted (via
# RequiresMountsFor) and BEFORE local-fs.target. A normal service inherits
# After=basic.target (basic is After sysinit After local-fs); combined with the
# bind mounts being Before=local-fs.target and After=this unit, that forms a
# local-fs.target ordering cycle. DefaultDependencies=no keeps it out of that
# late chain — RequiresMountsFor still orders it after the data mount.
DefaultDependencies=no
Conflicts=shutdown.target
RequiresMountsFor=${data_root}
Before=local-fs.target shutdown.target ceralive-hostname.service ceralive.service
ConditionPathIsMountPoint=${data_root}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/ceralive-migrate-data

[Install]
WantedBy=local-fs.target
EOF
  enable_service ceralive-migrate-data.service

  local spec src dst unit
  for spec in "${data_root}/ceralive:${workdir}" \
              "${data_root}/log:/var/log" \
              "${data_root}/nm/system-connections:${nm_conn}"; do
    src="${spec%%:*}"
    dst="${spec#*:}"
    unit="$(systemd-escape -p --suffix=mount "${dst}")"
    cat >"/etc/systemd/system/${unit}" <<EOF
[Unit]
Description=CeraLive persistent state bind: ${dst} backed by ${src}
Requires=ceralive-migrate-data.service
After=ceralive-migrate-data.service
RequiresMountsFor=${data_root}
Before=ceralive.service

[Mount]
What=${src}
Where=${dst}
Type=none
Options=bind

[Install]
WantedBy=local-fs.target
EOF
    enable_service "${unit}"
  done

  mkdir -p /etc/systemd/system/ceralive.service.d
  cat >/etc/systemd/system/ceralive.service.d/10-data-persistence.conf <<EOF
[Unit]
RequiresMountsFor=${workdir} /var/log
After=ceralive-migrate-data.service
EOF

  mkdir -p /usr/local/bin
  cat >/usr/local/bin/ceralive-update <<EOF
#!/bin/bash
# CeraLive MANUAL OS update entrypoint — run by an operator, NOT by CeraUI.
# CeraUI's system.startUpdate RPC is the apt package path and never calls this
  # script; hawkBit is dormant and CeraUI orchestrates automatic OS updates. Installs a
# RAUC bundle whose URL is read from persistent /data, and is inert until an
# operator sets BUNDLE_URL there; the post-reboot mark-good is the task-29 gate.
set -euo pipefail
CONF="${data_root}/ceralive/update.conf"
DATA="${data_root}"
EOF
  cat >>/usr/local/bin/ceralive-update <<'EOF'

die() { echo "ceralive-update: $*" >&2; exit 1; }

if [[ -x /usr/libexec/ceralive/ceralive-data-ready ]]; then
  /usr/libexec/ceralive/ceralive-data-ready --update || die "persistent data is not ready"
fi
command -v rauc >/dev/null 2>&1 || die "rauc is not installed"
mountpoint -q "$DATA" || die "$DATA is not mounted; refusing to update"
[ -f "$CONF" ] || die "no $CONF; OTA is not provisioned on this device"

# shellcheck disable=SC1090
. "$CONF"
[ -n "${BUNDLE_URL:-}" ] || die "BUNDLE_URL is empty in $CONF; OTA disabled"
case "$BUNDLE_URL" in
    https://*|/*) ;;
    *) die "BUNDLE_URL must be HTTPS or an absolute local path" ;;
esac

LOCK="${CERALIVE_UPDATE_LOCK_PATH:-/run/lock/ceralive-update.lock}"
exec 9>"$LOCK"
flock -n -x 9 || die "update lock busy: $LOCK"

for svc in cerastream.service srtla.service srtla-send.service; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
        die "stream active ($svc); refusing to update"
    fi
done

echo "ceralive-update: installing RAUC bundle from $CONF (BUNDLE_URL=$BUNDLE_URL)"
rauc install "$BUNDLE_URL"

# Force the staged slot to re-prove streaming health after activation before it is
# confirmed: /data is shared across A/B, so the new slot must NOT inherit this
# slot's mark-good marker (task 29). The boot healthcheck re-creates it on success.
rm -f "$DATA/ceralive/.slot-marked-good"

echo "ceralive-update: installed to inactive slot but not activated; activate it at a clean idle shutdown before reboot."
exit 0
EOF
  chmod +x /usr/local/bin/ceralive-update
}

# --- Verified local slot mirror (task 26, Metis G3/G4/G14) -----------------
# Installs the standalone artifacts under mkosi/runtime/ (same idiom as
# setup_avahi_restart / setup_tls_proxy — never inlined here): the script at
# /usr/libexec/ceralive/ceralive-slot-sync, its rsync exclude list at
# /usr/lib/ceralive/slot-sync.exclude, and ceralive-slot-sync.service. The unit
# carries NO [Install] section (see the committed unit file for why) and is
# therefore never enable_service'd here — nothing calls this at boot; a future
# lagged-mirror orchestrator starts it on demand.
setup_slot_sync() {
  log "installing verified local slot mirror (ceralive-slot-sync)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  local artifact
  for artifact in ceralive-slot-sync.sh ceralive-slot-sync.service ceralive-slot-sync.exclude; do
    [[ -n "${src}" && -f "${src}/${artifact}" ]] \
      || die "slot-sync source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  install -D -m 0755 "${src}/ceralive-slot-sync.sh" /usr/libexec/ceralive/ceralive-slot-sync
  install -D -m 0644 "${src}/ceralive-slot-sync.exclude" /usr/lib/ceralive/slot-sync.exclude
  install -D -m 0644 "${src}/ceralive-slot-sync.service" /etc/systemd/system/ceralive-slot-sync.service
  install -D -m 0644 "${src}/ceralive-slot-mirror-lib.sh" /usr/lib/ceralive/ceralive-slot-mirror-lib.sh
  install -D -m 0644 "${src}/ceralive-kernel-state-lib.sh" /usr/lib/ceralive/ceralive-kernel-state-lib.sh
  install -D -m 0644 "${src}/ceralive-healthy-state-lib.sh" /usr/lib/ceralive/ceralive-healthy-state-lib.sh
  install -D -m 0755 "${src}/ceralive-kernel-stage.sh" /usr/lib/ceralive/ceralive-kernel-stage
}

# Guarded boot.scr sync: the image build ships a compiled boot.scr under
# /usr/lib/ceralive/boot/; this unit (enabled, After/Requires the healthcheck)
# replaces /boot/boot.scr with it only after a confirmed boot. See the script.
setup_boot_script_sync() {
  log "installing guarded boot.scr sync (ceralive-boot-script-sync)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  local artifact
  for artifact in ceralive-boot-script-sync.sh ceralive-boot-script-sync.service; do
    [[ -n "${src}" && -f "${src}/${artifact}" ]] \
      || die "boot-script-sync source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  install -D -m 0755 "${src}/ceralive-boot-script-sync.sh" /usr/libexec/ceralive/ceralive-boot-script-sync
  install -D -m 0644 "${src}/ceralive-boot-script-sync.service" /etc/systemd/system/ceralive-boot-script-sync.service
  enable_service ceralive-boot-script-sync.service
}

# ---------------------------------------------------------------------------
# DIAGNOSABILITY — a device whose journal holds a hundred seconds of history
# cannot be diagnosed, and this image shipped exactly that.
#
# Measured on a shipped Rock 5B+ (2026-08-30): one boot in the journal, six lines
# of NetworkManager, an EMPTY wpa_supplicant unit journal, /data at 98 % full,
# and twenty machine-id journal directories that journalctl does not read. Three
# independent defects, so three installers — each of which is only the CARRIER
# for a committed artifact under mkosi/runtime/, never an inlined heredoc (the
# ci/postinst-drift-check.sh line ceiling on the runtime executor, and the same
# standalone-artifact idiom as setup_avahi_restart / setup_tls_proxy).
#
# Test seams: JOURNALD_DROPIN_DIR, MACHINE_ID_{SBIN,UNIT}_DIR,
# JOURNAL_GC_{SBIN,UNIT}_DIR.
# ---------------------------------------------------------------------------

# The journal has no budget of its own, so it inherits whatever is left of the
# /data partition it is bind-mounted onto — which on the measured board was
# nothing. See the drop-in's own header for the sizing argument.
setup_journald_retention() {
  log "installing journald retention and flush-ordering drop-ins (persistent storage, explicit /data budget, per-unit rate limits)"
  local src="${CERALIVE_RUNTIME_SRC:-}/journald"
  local artifact
  for artifact in 10-ceralive-journal.conf 10-ceralive-journal-flush.conf; do
    [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${src}/${artifact}" ]] \
      || die "journald drop-in source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  local dropin_dir="${JOURNALD_DROPIN_DIR:-/etc/systemd/journald.conf.d}"
  local flush_dropin_dir="${JOURNAL_FLUSH_DROPIN_DIR:-/etc/systemd/system/systemd-journal-flush.service.d}"
  mkdir -p "${dropin_dir}" "${flush_dropin_dir}"
  install -m 0644 "${src}/10-ceralive-journal.conf" "${dropin_dir}/10-ceralive-journal.conf"
  install -m 0644 "${src}/10-ceralive-journal-flush.conf" "${flush_dropin_dir}/10-ceralive-persistence.conf"
}

# The A/B-stable board identity. Its whole reason for existing is that the
# mechanism this replaces validated nothing and bound too late; the script header
# carries the full post-mortem.
setup_machine_id_persistence() {
  log "installing persistent machine-id service (validated 32-hex id on /data, committed to /etc/machine-id)"
  local src="${CERALIVE_RUNTIME_SRC:-}/machine-id"
  local artifact
  for artifact in ceralive-machine-id.sh ceralive-machine-id.service; do
    [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${src}/${artifact}" ]] \
      || die "machine-id source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  local sbin_dir="${MACHINE_ID_SBIN_DIR:-/usr/local/sbin}"
  local unit_dir="${MACHINE_ID_UNIT_DIR:-/etc/systemd/system}"
  mkdir -p "${sbin_dir}" "${unit_dir}"
  install -m 0755 "${src}/ceralive-machine-id.sh" "${sbin_dir}/ceralive-machine-id"
  install -m 0644 "${src}/ceralive-machine-id.service" "${unit_dir}/ceralive-machine-id.service"
  enable_service ceralive-machine-id.service
}

# The bounded migration that clears what the churn already left behind. It is
# enabled because it has to run once on a board that has never run it; it is
# stamped because it must never become the thing that keeps churn survivable.
setup_journal_dir_gc() {
  log "installing one-time journal-directory migration (retains the live machine-id's journal + one predecessor)"
  local src="${CERALIVE_RUNTIME_SRC:-}/journald"
  local artifact
  for artifact in ceralive-journal-gc.sh ceralive-journal-gc.service; do
    [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${src}/${artifact}" ]] \
      || die "journal-gc source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  local sbin_dir="${JOURNAL_GC_SBIN_DIR:-/usr/local/sbin}"
  local unit_dir="${JOURNAL_GC_UNIT_DIR:-/etc/systemd/system}"
  mkdir -p "${sbin_dir}" "${unit_dir}"
  install -m 0755 "${src}/ceralive-journal-gc.sh" "${sbin_dir}/ceralive-journal-gc"
  install -m 0644 "${src}/ceralive-journal-gc.service" "${unit_dir}/ceralive-journal-gc.service"
  enable_service ceralive-journal-gc.service
}

# ---------------------------------------------------------------------------
# KERNEL FREEZE GUARDRAILS — the boot stack changes ONLY via a RAUC full-image
# update, never via on-device apt.
#
# `docs/partition-contract.md` §1 rule 3 ("Kernel rides with the rootfs") makes
# kernel/DTB/initrd part of the rootfs SLOT, so the only sanctioned way to change
# them is to write a whole new slot. An `apt-get upgrade` on the running device
# would instead swap the kernel underneath a slot whose `/boot` the A/B selector
# has already committed to, producing a slot that no longer matches what was
# verified at install time. This function bakes the guardrails that stop it.
#
# TWO MECHANISMS, deliberately layered:
#
#   1. dpkg HOLDS (`apt-mark hold`) — the PRIMARY mechanism. A hold lives in
#      /var/lib/dpkg/status as `Status: hold ok installed`; apt refuses to
#      upgrade or remove a held package in any ordinary transaction, and the
#      refusal is a hard stop rather than a preference ranking.
#   2. An apt PREFERENCES entry (/etc/apt/preferences.d/ceralive-kernel-freeze)
#      pinning each package BY EXACT NAME to the version that is installed, at
#      priority 1001 — the supplementary belt to the hold's braces. It is
#      name+version pinning, NOT origin pinning, and that is forced by how these
#      packages arrive: the boot BSP is installed from a LOCAL, build-time-only
#      package directory that has no apt origin identity on the device at all
#      (mkosi's ephemeral `file:/repository`, gone by the time the image ships).
#      There is no `Pin: origin …` or `Pin: release …` expression that can
#      designate "the staged local set", so the only expressible pin is the one
#      written here: the literal package name plus the literal installed version.
#
# THE PIN'S LIMITATION IS REAL AND IS NOT A BUG. Apt preferences rank CANDIDATE
# versions; they do not forbid an operator from naming another version
# explicitly. `apt-get install <pkg>=<other>`, `--allow-downgrades`, a
# `-o Dir::Etc::Preferences=` override, or a plain `dpkg -i` all bypass it. That
# is precisely why the hold is primary: `apt-mark hold` also blocks the explicit
# `apt-get install <pkg>` form (apt reports the package as held back and makes no
# change) and can only be undone by a deliberate `apt-mark unhold` or an explicit
# `--allow-change-held-packages`. Neither mechanism is claimed to stop a root
# operator who has decided to override it; both stop the ACCIDENT.
#
# RAUC DOES NOT CONSULT EITHER MECHANISM, and must not be expected to. RAUC
# writes the whole INACTIVE slot (mkfs + image copy) — it never runs dpkg or apt,
# so the running slot's holds are simply not in its path. The new slot arrives
# with its OWN /var/lib/dpkg/status, carrying the holds that ITS build baked, and
# those govern that slot's apt from its first boot. Each image therefore freezes
# itself; the freeze is not fleet state that an update has to preserve.
#
# SCOPE IS THE BOOT STACK ONLY. The package names come from the resolved manifest
# (KERNEL_PACKAGES / DTB_PACKAGES / UBOOT_PACKAGES / FIRMWARE_PACKAGES), so the
# per-board U-Boot package is picked up automatically and no name is hardcoded
# here. First-party CeraLive packages — cerastream, CeraUI (`ceralive-device`),
# srtla, the forked libsrt and the ModemManager closure — MUST stay
# apt-updatable from apt.ceralive.tv, so they are refused by name below: a
# manifest that ever routed one of them into a boot-BSP field fails the build
# instead of silently shipping an unupdatable app layer.
# ---------------------------------------------------------------------------

# Package names that may NEVER be frozen. Mirror every active name in
# manifests/first-party-apt-names.txt (plus the legacy rauc-hawkbit-updater):
# that host manifest is not accessible inside this subimage chroot. The test
# checks exact set equality, so a new first-party name cannot escape the guard.
CERALIVE_NEVER_FREEZE_PKGS="${CERALIVE_NEVER_FREEZE_PKGS:-cerastream ceralive-device ceralive-modem-support srtla gstreamer1.0-libuvcsrc gstreamer1.0-rockchip-ceralive librga2-ceralive ceralive-apt-credentials libsrt1.5-ceralive rauc-hawkbit-updater modemmanager libmm-glib0 libmbim-glib4 libmbim-proxy libmbim-utils libqmi-glib5 libqmi-proxy libqmi-utils libqrtr-glib0}"

# RAUC itself (Todo 22 RAUC-version-path follow-up, decisions.md 2026-09-24):
# frozen alongside the boot stack, not apt-updatable. UNLIKE
# KERNEL_PACKAGES/DTB_PACKAGES/UBOOT_PACKAGES/FIRMWARE_PACKAGES this pair is not
# board/family-manifest-resolved — rauc/rauc-service are fixed names installed
# identically on every board via the platform-layer pin
# (mkosi/mkosi.images/runtime/mkosi.postinst), so a fixed default here (same
# pattern as CERALIVE_NEVER_FREEZE_PKGS immediately above) is correct rather
# than a manifest-resolved list. RAUC's own version can then only change via a
# full, tested image OTA — never a stray `apt upgrade` — closing a pre-existing
# gap (the plain shared.list rauc/rauc-service rows were never held before
# either). No collision with CERALIVE_NEVER_FREEZE_PKGS: RAUC is neither
# first-party nor meant to be apt-updatable, so it belongs in THIS held set.
RAUC_PACKAGES="${RAUC_PACKAGES:-rauc rauc-service}"

# Third-party RK3588 MPP runtime (Todo 29, update-system-overhaul): held
# alongside RAUC for the same reason — none is a CeraLive-owned package, so
# holding them does not violate CERALIVE_NEVER_FREEZE_PKGS, and none is
# board/family-manifest-resolved by name (the family manifest's own
# gstreamer_runtime_packages also carries librga2-ceralive, our OWN fork, which
# must stay apt-updatable and is therefore deliberately NOT in this fixed set).
# Root AGENTS.md "Origin protection replaces version freezes" names this exact
# set: librockchip-mpp1, rockchip-multimedia-config, libv4l-0.
MPP_COMPAT_PACKAGES="${MPP_COMPAT_PACKAGES:-librockchip-mpp1 rockchip-multimedia-config libv4l-0}"

freeze_boot_packages() {
  local pref_dir="${CERALIVE_APT_PREFERENCES_DIR:-/etc/apt/preferences.d}"
  local pref_file="${pref_dir}/ceralive-kernel-freeze"

  # Gated on the RESOLVED gstreamer_runtime_packages membership (family
  # manifest -> GSTREAMER_RUNTIME_PACKAGES, already forwarded/exported), not a
  # blind ARCH check: only a build that actually resolved
  # rockchip-multimedia-config into its platform-layer install set has these
  # third-party packages installed to hold. Empty/unset on every non-RK3588
  # build (and on every existing test fixture, which never sets this var), so
  # freeze_boot_packages' "declared but not installed -> die under
  # INSTALL_BOOT_BSP=1" fail-closed check is never spuriously tripped.
  local mpp_compat=""
  [[ " ${GSTREAMER_RUNTIME_PACKAGES:-} " == *" rockchip-multimedia-config "* ]] && mpp_compat="${MPP_COMPAT_PACKAGES}"

  local -a declared=()
  read -r -a declared <<<"${KERNEL_PACKAGES:-} ${DTB_PACKAGES:-} ${UBOOT_PACKAGES:-} ${FIRMWARE_PACKAGES:-} ${RAUC_PACKAGES:-} ${mpp_compat}"

  # Dedupe while preserving manifest order (kernel, dtb, u-boot, firmware).
  local pkg seen=" " candidates=()
  for pkg in ${declared[@]+"${declared[@]}"}; do
    [[ -n "${pkg}" ]] || continue
    [[ "${seen}" == *" ${pkg} "* ]] && continue
    seen+="${pkg} "
    candidates+=("${pkg}")
  done

  if (( ${#candidates[@]} == 0 )); then
    log "kernel freeze: manifest declares no kernel/DTB/U-Boot/firmware packages — nothing to freeze"
    return 0
  fi

  # Fail-closed guard: an app-layer package must never reach the freeze set.
  for pkg in "${candidates[@]}"; do
    if [[ " ${CERALIVE_NEVER_FREEZE_PKGS} " == *" ${pkg} "* ]]; then
      die "kernel freeze: refusing to hold first-party package '${pkg}' — CeraLive app packages must stay apt-updatable (it reached the freeze set via KERNEL/DTB/UBOOT/FIRMWARE_PACKAGES; fix the manifest)"
    fi
  done

  # Only INSTALLED packages can be held or pinned to an installed version.
  local -a frozen=() versions=() absent=()
  local state version
  for pkg in "${candidates[@]}"; do
    state="$(dpkg-query -W -f='${db:Status-Status} ${Version}' "${pkg}" 2>/dev/null || true)"
    version="${state#* }"
    if [[ "${state%% *}" != "installed" || -z "${version}" ]]; then
      absent+=("${pkg}")
      continue
    fi
    frozen+=("${pkg}")
    versions+=("${version}")
  done

  if (( ${#absent[@]} > 0 )); then
    # On a full device build the platform layer installed every declared boot-BSP
    # package, so an absent one means the freeze would silently be partial.
    if [[ "${INSTALL_BOOT_BSP:-1}" == "1" ]]; then
      die "kernel freeze: declared boot package(s) not installed: ${absent[*]} — INSTALL_BOOT_BSP=1 promised them, so freezing only part of the boot stack would ship an image whose kernel apt can still replace"
    fi
    log "kernel freeze: INSTALL_BOOT_BSP=0 parity build — skipping uninstalled boot package(s): ${absent[*]}"
  fi

  if (( ${#frozen[@]} == 0 )); then
    log "kernel freeze: no declared boot package is installed (parity build) — no holds, no pin file"
    rm -f "${pref_file}"
    return 0
  fi

  log "kernel freeze: holding ${#frozen[@]} boot package(s) — ${frozen[*]}"
  apt-mark hold "${frozen[@]}"

  # VERIFY the holds actually landed. A hold that silently did not apply would put
  # an apt-upgradable kernel straight back into the fleet on an image that
  # otherwise builds, boots and passes every other gate (same fail-closed
  # discipline as mask_service).
  local held; held=" $(apt-mark showhold | tr '\n' ' ')"
  for pkg in "${frozen[@]}"; do
    [[ "${held}" == *" ${pkg} "* ]] \
      || die "kernel freeze: 'apt-mark hold ${pkg}' did not land — dpkg does not report it as held"
  done
  # …and that the guard held in the other direction too: no first-party package
  # may be on the hold list when we are done, whatever put it there.
  # shellcheck disable=SC2086  # the never-freeze list is a space-separated set, split on purpose
  for pkg in ${CERALIVE_NEVER_FREEZE_PKGS}; do
    if [[ "${held}" == *" ${pkg} "* ]]; then
      die "kernel freeze: first-party package '${pkg}' is on dpkg's hold list — CeraLive app packages must stay apt-updatable"
    fi
  done

  # Supplementary name+version pin (see the header for why not an origin pin, and
  # for the documented bypass limitation).
  mkdir -p "${pref_dir}"
  {
    printf '# CeraLive kernel freeze — generated by postinst-lib.sh::freeze_boot_packages.\n'
    printf '#\n'
    printf '# The boot stack changes ONLY via a RAUC full-image update (see\n'
    printf '# docs/partition-contract.md rule 3 and docs/kernel-freeze-contract.md).\n'
    printf '# The PRIMARY mechanism is the dpkg hold on each package below\n'
    printf '# (`apt-mark showhold`); this pin is supplementary.\n'
    printf '#\n'
    printf '# Name+version, not origin: these packages were installed from a local\n'
    printf '# build-time package directory that has no apt origin identity on the\n'
    printf '# device, so no `Pin: origin`/`Pin: release` expression can designate them.\n'
    printf '#\n'
    printf '# LIMITATION: apt preferences rank candidate versions; they do not forbid an\n'
    printf '# explicitly named one. `apt-get install <pkg>=<version>`, --allow-downgrades,\n'
    printf '# -o Dir::Etc::Preferences=, and `dpkg -i` all bypass this file. The dpkg hold\n'
    printf '# is what blocks those ordinary apt forms; neither stops a root operator who\n'
    printf '# has decided to override the freeze on purpose.\n'
    local i
    for (( i = 0; i < ${#frozen[@]}; i++ )); do
      printf '\nPackage: %s\nPin: version %s\nPin-Priority: 1001\n' "${frozen[i]}" "${versions[i]}"
    done
  } >"${pref_file}"
  chmod 0644 "${pref_file}"
  log "kernel freeze: wrote ${pref_file} (name+version pins for ${#frozen[@]} package(s))"
}
