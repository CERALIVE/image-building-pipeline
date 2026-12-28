# Device updates and rollback

[Image builder](../README.md) · [Host requirements](../README.md#build-requirements-at-a-glance) · [Safe preview](../README.md#quick-start)

## Kernel freeze on the running slot

Ordinary APT upgrades cannot replace the running slot's kernel, DTB, board U-Boot or firmware.
Kernel, DTB and initrd belong to each rootfs. Replacing them in place would invalidate rollback.
A full RAUC image writes the inactive rootfs. On capable images CeraUI can also stage a
kernel package in the other slot only. Staging does not activate it or replace the selector.

Every image bakes two layers of enforcement:

- **`apt-mark hold`** on each package — the primary mechanism, and the only one that
  also blocks an explicit `apt-get install <pkg>`. The build verifies each hold landed
  and fails if one did not.
- **`/etc/apt/preferences.d/ceralive-kernel-freeze`** — a supplementary
  `Pin: version <installed>` / `Pin-Priority: 1001` stanza per package. It pins by
  name+version rather than origin because the boot BSP is installed from a
  build-time-only local package directory that has no apt-origin identity on the
  device. Apt preferences rank candidate versions and do not forbid an explicitly
  named one, so `apt-get install <pkg>=<ver>`, `--allow-downgrades` and `dpkg -i`
  bypass the pin — the limitation is stated in the generated file itself, and is why
  the hold is primary.

The package set comes from the resolved manifest, so each board's own U-Boot package
(`linux-u-boot-rock-5b-plus-edge` / `linux-u-boot-orangepi5-plus-edge`) is covered
without any hardcoded name.

**First-party CeraLive packages are deliberately not held.** `cerastream`,
`ceralive-device`, `srtla`, the forked libsrt and the ModemManager closure
stay apt-updatable from `apt.ceralive.tv` — that is the software-update path CeraUI
drives — and the build refuses by name if one ever reaches the freeze set. There is no
`unattended-upgrades` on the image.

**RAUC does not consult dpkg holds.** It writes the whole inactive slot without
running dpkg or apt; the new slot arrives with its own dpkg database and its own baked
holds. Each image freezes itself, so nothing has to be unheld before an update or
re-held after one.

Verify on a device with `apt-mark showhold`,
`apt-cache policy linux-image-7.2.0-ceralive-rk3588` and `apt-get -s upgrade`. Full contract:
[`docs/kernel-freeze-contract.md`](kernel-freeze-contract.md).

## Update Paths — unified orchestrator, image qualification [PARTIAL]

The pinned stable CeraUI v2026.12.2 drives both APT package updates and RAUC OS
updates on capability-bearing images. OS discovery uses signed channel manifests
at `images.ceralive.tv/channels/<channel>/<board>.json`; the signed metadata
selects the immutable release bytes, not a guessed bundle URL. Legacy images
without the required capabilities keep their restricted package-update path.

### Booted versions and health checks

On boot, Settings > Device Versions gets the CeraUI revision and version from the
booted slot when its saved stamps match the installed package. After an APT
upgrade or a partial capture, migration checks each remaining regular stamp
against the installed package's checksums. Without usable checksums an old
stamp can remain. See the [partition contract](partition-contract.md).

Boot health confirmation runs on every new kernel boot, including ordinary
same-slot reboots. The persistent `.slot-marked-good` marker suppresses only
repeat invocations within the boot whose ID it records. Old markers cannot
satisfy another slot's healthcheck or let its attempt budget decay. The service
must be active and both streaming binaries must load before RAUC mark-good.
The optional receiver TCP probe only warns. SRT uses UDP, so a TCP refusal
does not show that the slot is unhealthy.

The image-owned healthcheck unit wants and follows `ceralive.service` at boot,
but is not hard-bound to its lifecycle. A CeraUI `.deb` postinst restarts the
backend during dpkg; this must not restart the already-completed boot check while
dpkg's updates directory is non-empty. An independently invoked check still
refuses pending dpkg state, and a missing app still prevents mark-good. This
2026-09-28 correction has host regression coverage; full override-free candidate
boot qualification of this pinned image remains pending.

### Which updater runs

One orchestrator owns the product update paths; the dormant legacy and manual
recovery entrypoints are not additional automatic updaters:

| Path | Trigger | What it does |
|---|---|---|
| **apt package upgrade** | CeraUI's orchestrator or legacy `system.startUpdate` RPC launches a detached `systemd-run` apt unit | Legacy images use the exact first-party app roster; capable images use permitted-origin packages excluding holds. Neither changes the frozen boot stack (see "Kernel Freeze" above). |
| **RAUC OS update, capability-gated** | CeraUI's orchestrator, through the operator action or automatic schedule | Verifies the signed channel manifest from images.ceralive.tv, runs `rauc install` to stage the inactive slot, and defers activation until a clean idle shutdown or reboot. Not available on legacy images without the required capabilities. |
| **RAUC OS update, dormant legacy** | `rauc-hawkbit-updater` | Package and config template remain installed, but the updater is disabled and masked against first-boot presets; no server is configured. The legacy bundle-watching marker-clear units are removed; boot-scoped health confirmation needs no download hook. |
| **RAUC OS update, manual** | An operator running `/usr/local/bin/ceralive-update` | **Inert by default.** `persistence.sh` seeds `/data/ceralive/update.conf` with an empty `BUNDLE_URL`, and the script refuses to run without one |

**CeraUI does not invoke `ceralive-update`.** No caller of that manual script exists
in the workspace. Its legacy slot observation uses read-only `rauc status`; on
capable images its separate OS agent also invokes `rauc install`.

The pinned RAUC 1.15.2 has a dedicated non-login `ceralive-ota` streaming identity, persistent
`/data/ceralive/rauc` metadata and `activate-installed=false` in every system.conf
writer. The manual entrypoint accepts an absolute local bundle path or an HTTPS
**verity** URL and holds `/run/lock/ceralive-update.lock` through install.

A remote
**plain** bundle is still rejected by RAUC streaming. Both new OS and cert-rotation
bundles are verity; historical plain bundles remain permitted locally during the
transition (no `bundle-formats=-plain` exclusion yet). Installation stages an inactive slot;
it does not make it the next boot slot.

Activation at clean idle shutdown and the
scheduled/automatic trigger belong to CeraUI's capability-gated orchestrator, not this
manual recovery script. Do not reboot expecting a staged slot to boot automatically.

### Image capabilities

`/usr/lib/ceralive/update-capabilities.json` is generated from the actual
`ceralive-ota` and `_apt` UIDs and, only after the complete 990/-1 origin pin
passes the independent authority check, advertises all eight schema-1 update features:
RAUC verity streaming, deferred activation, slot sync, origin protection,
all-package APT, reprune hook, APT credentials and UID-range transport.

Origin protection selects our first-party package names from `apt.ceralive.tv`
at priority 990 and rejects same-name Debian candidates at -1; permitted Debian
updates remain actionable outside the held image-only set. The [verified local slot mirror](agents/key-facts.md#verified-local-slot-mirror)
(`ceralive-slot-sync`) restores the other slot from a health-confirmed
running slot, including after rollback.

Only the healthcheck may confirm the
booted slot; slot-sync may mark only the verified mirrored other slot good.
Both roots must complete `dpkg --verify` and report identical findings after
pruning. Only stdout supplies findings. A failed library load, a missing
mirror function or a failed mirror stops both transactions before mark-good.

### Staging a kernel

The [kernel stager](kernel-staging.md) [PARTIAL: host contract, not board
qualification] prepares a new kernel only in the other slot. It requires the
`kernel-apt-stage` capability and CeraUI's parent flock, leaves the running slot
unchanged, and keeps the target out of boot order even after verification.

Only activation lists a kernel trial. A switch requires fallback attempts.
Both writers invalidate the target before repair or copy. A refused trial
leaves the list without spending the running system's retries.
Capability emission and activation reconciliation are separate
release gates; this helper alone does not enable kernel updates.

The [activation lifecycle](ota-activation.md#local-kernel-activation-and-recovery-partial)
now reconciles kernel boot identity, outcomes and quarantine before health
confirmation, and retires overlays on verified mirror or full OS install.
Kernel and health records share validation.

Activation and health confirmation
use the same lock, so a healthcheck cannot mistake a live switch for a crash.
Kernel writers check the running release and installed version when a confirmed
overlay exists. They recheck the records before granting eligibility.

Recovery
from a trial cannot revoke the fallback. An interrupted switch can resume from
`armed`. An older arm does not override a disarmed overlay or a completed
quarantine. Health can settle an older switch on an already confirmed OS.
On RK3588, the boot order identifies an OS selection interrupted before RAUC
saved its activation time.

Even if activation reports an error, the next restart
can try the new slot with the old slot as fallback. See [limits](ota-activation.md#limits).
Host crash-boundary tests cover these helpers; images that carry the stager and pin a
CeraUI payload at or above the default minimum `2026.10.1` advertise `kernel-apt-stage`.

Historical channel evidence: `2026.10.102`, then `2026.11.1` were beta OS images, not stable releases. Kernel APT is separate: the kernel-only path was bench-drilled on both boards with `7.2.0-ceralive3` (2026-11-02, which reached only the beta APT) and `7.2.0-ceralive4` (2026-11-03), and `7.2.0-ceralive4` reached stable APT.

The source pin `7.2.0-ceralive10` excludes desktop GPU, datacenter NIC and Intel IPU drivers,
retaining nftables reject and the Rock 5B+ sink-first Type-C default. Its drill and publication remain pending.

### What the board drills proved

**Hardware scope [PARTIAL], 2026-10-19/20:** Rock 5B+ and Orange Pi 5+ drills
exercised OS staging, stream-triggered abort/restage, fallback after three failed
boots, package-install crash recovery, mirror restoration and notifications.
Power-loss arms ran on Orange Pi only; Rock had no controlled power plug.

Origin protection rejected higher-version fake Debian candidates on both boards.
The interrupted-filesystem mirror repair used the reviewed image script deployed
separately, not a rebuilt image; some fallback/recovery checks used an earlier
CeraUI package. A restage may re-download about a cold run, and interrupted broken
package installs do not yet create a quarantine pin. These are recorded limits,
not promises of byte reuse or complete crash coverage.

Multi-uplink failover arms remain unverified: each board had only one healthy
uplink. Full override-free candidate boot qualification follows this pin change;
amd64 hardware has not been tested. These drills and the released arm64 package
installation do not establish a newly built, fully qualified production image.

### OTA-During-Stream Guard

`/usr/local/bin/ceralive-update` — the manual path above — refuses to install a
bundle while the device is actively streaming. The guard is real and correct; it
simply belongs to that path, and applies whenever the script is run. It checks all
three live-media units with `systemctl is-active` and aborts if any is running:

- `cerastream.service` — the encoder
- `srtla.service` — the bonding **receiver** role
- `srtla-send.service` — the bonding **sender** role

A stopped or not-installed unit reads `inactive`, so the guard is a no-op on a
device that isn't streaming. The sender unit (`srtla-send.service`) is the one
that actually carries the uplink on a bonding sender device, so it is now part
of the guard alongside the encoder and receiver. Unit evidence: [runtime-services.bats](../tests/runtime-services.bats) section 16 reconstructs the guard with stubbed `systemctl`. It does not boot an image.
