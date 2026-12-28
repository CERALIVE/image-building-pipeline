# Image assembly reference

From the repository root, check [build prerequisites](../README.md#build-requirements-at-a-glance) first. These examples do not install an image. Read only the relevant section.

[Release mapping](#target-release--one-mapping-derived-everywhere) | [BSP trust](#bsp-package-pins-provenance--advisory-drift-guard) | [Package cache](#verified-deb-download-cache) | [Parallelism](#build-parallelism--cgroup-aware-and-configurable) | [Runtime](#journal-retention-and-the-persistent-machine-id)

## Directory Structure

```
.                          # Build system lives at the repository root (mkosi v26)
├── build                  # Entry point: ./build <board>
├── run-tests              # Canonical test entrypoint
├── dev-push / dev-sync    # Dev-loop helpers
├── ci/
│   ├── Dockerfile         # Pinned trixie-slim builder (mkosi 26)
│   ├── seal-raw-candidate.sh # Seal verified sparse raw as .raw.xz + checksums
│   └── publish-immutable-r2-pair.sh # Approved RAUC bundle publisher
├── manifests/             # Board/family manifests, package pins, add-on descriptors
├── lib/                   # Orchestrator, assembler, bundle scripts,
│   │                      #   build-all.sh (parallel runner),
│   │                      #   build-feature-sysext.sh (add-on builder),
│   │                      #   fetch-debs.sh (REPOS + FIRST_PARTY_APT_PKGS)
│   └── app-layer/         # sysext.sh — extract → prune → squashfs
├── mkosi/                 # mkosi config, customize hooks, runtime artifacts, platform
├── fleet/                 # hawkBit provisioning + platform bridge
├── docs/                  # Dev loop, kiosk display, host support, size notes,
│   │                      #   Cog add-on recipe, sysext refresh protocol,
│   │                      #   fast-reload.md (dev-sync live-reload loop)
│   └── partition-contract.md # Frozen GPT layout contract
├── tests/                 # Orientation only: registry.tsv, manifest-helpers.bash,
│                          #   RK3588 A/B/preflash + x86 rollback
└── CONTRIBUTING.md        # Contribution rules
```

## Target Release — one mapping, derived everywhere

Device Debian sources use HTTPS with the Debian archive keyring explicitly
selected by `Signed-By`. TLS prevents a carrier's HTTP captive portal from
substituting an HTML page for signed repository metadata. It does not repair a
broken address family: CeraUI selects a working family per apt run, without a
persistent ForceIPv4 setting. Signature and validity-date checks remain enabled.

Which Debian suite the rootfs is built from, and which os-release `VERSION_ID`
that suite ships, are declared exactly once:

```sh
# manifests/target-release.env
: "${RELEASE:=trixie}"
: "${OS_VERSION_ID:=13}"
: "${APT_SUITE:=${RELEASE}}"
: "${APT_SUITE_UPDATES:=${RELEASE}-updates}"
: "${APT_SUITE_SECURITY:=${RELEASE}-security}"
```

Everything downstream derives from it — mkosi's `--release`, the device's own
deb822 apt sources, the sysext `extension-release` merge key, the add-on
descriptors and their JSON Schema, the add-on artifact stem
(`<feature>-<board>-<os_version>.raw`), the R2 delivery key
(`addons/{os_version}/{board}/{feature}.raw`, so `lib/upload-addons.sh` defaults
`--os-version` from the same mapping the builder stamps from), and the
board-preflight self-test fixture. Shell consumers read it through the one reader:

```bash
source lib/shared/target-release-lib.sh
target_release_load     # sets + exports RELEASE OS_VERSION_ID APT_SUITE APT_SUITE_*
```

An already-set environment variable wins, and the derived suites re-expand from
it — which is how the value reaches an mkosi **subimage chroot**, where the file
is not mounted and the orchestrator's forwarded `RELEASE`/`APT_SUITE*` are the
only source. Those chroot writers fail closed if it is missing; none of them has
a literal fallback, because a stale default produces an image that builds, boots
and quietly names the wrong suite.

**Keep `ARMBIAN_SUITE` separate.** It selects the independently versioned Armbian archive for
U-Boot and firmware, historically also vendor kernel/DTBs. It does not select the current
RK3588 source kernel. Deriving it from Debian `RELEASE` could lose the required BSP packages.

Three sites can read no shell or Python file and therefore carry a **mirrored**
value: mkosi's `[Distribution] Release=`, the add-on schema's `versionId` const,
and the add-on descriptors. `ci/check-suite-literals.sh` is the gate that keeps
them honest:

```bash
ci/check-suite-literals.sh              # the gate: literal sweep + mirror drift
ci/check-suite-literals.sh --list       # every accepted literal and what accepted it
ci/check-suite-literals.sh --self-test  # prove the gate can reject, both directions
```

It rejects any `bookworm` / `VERSION_ID=12` occurrence in a production file
unless the line states why — `# suite-literal-ok: <reason>` on the line, on the
line above (for data rows), or `# suite-literal-ok(file): <reason>` file-wide. An
empty reason is refused. Documentation, `tests/` and `manifests/packages/` are
excluded, each for a reason stated in the script. Contract:
`tests/target-release-derivation.test.sh`, which additionally resolves every
derived value against a *different* mapping so a derivation that silently
returns a constant cannot pass.

## BSP Package Pins, Provenance + Advisory Drift-Guard

Armbian BSP metadata is accepted only with a public keyring whose primary-key
fingerprints are exactly the current dual-signing transition set:
`DF00FAF1C577104B50BF1D0093D6889F9F0E78D5` and
`8CFA83D13EB2181EEF5843E41EB30FAF236099FE`. A missing key, unusable primary or
subkey, malformed keyring, normalization failure, or unrelated extra primary key
fails before apt runs. The SHA-pinned official key sources, identities, live
`InRelease` check, and stdin-only GitHub secret update are documented in
[`docs/RELEASE-PROCESS.md`](RELEASE-PROCESS.md) §4.

For image builds, family manifests select BSP package names and
`manifests/armbian-bsp-deb-versions.txt` supplies the exact versions. Kernel-only
firmware takes its version from the JSON content attestation instead. Before
downloading package archives,
both native apt and curl paths extract `gpgv`'s verified Release plaintext,
require both pinned Armbian signatures, and verify that plaintext identifies the
configured suite, `main` component, and architecture. The curl path then requires
one compatible (`arm64` or `all`) record for every exact `package=version` spec.
Every staged package SHA-256 and Debian control package/version/architecture are
verified. Verified `.deb` archives are staged atomically as mode `0644`, then
partitioned into mode-`0755` mkosi consumer directories with archive mode `0644`.
Those modes are explicit even under a restrictive runner umask because mkosi's
sandboxed local-repository helper is unprivileged. Container builds mount only
the BSP and first-party consumer leaves read-only, so private mode-`0700` runner
checkout ancestors remain private without hiding packages from mkosi. The
platform postinstall is non-chrooted so mkosi exposes its `mkosi-install`
wrapper; raw `apt-get` would miss the generated `file:/repository` and its
ephemeral package-list state while installing the authenticated BSP. Mode, mount, rename, or local
repository consumption failures fail closed and remove private package-temporary
artifacts. There is no fallback to another version, suite, architecture, or
mirror.
Families with `armbian_branch: none` omit Armbian from DRY_RUN and fail closed on
a real BSP fetch until an authenticated, exact-versioned non-Armbian package
source is implemented.

**Historical vendor kernel gate.** The following describes the former Armbian kernel path, not the current source kernel. `manifests/bsp-baseline.json` now has null package, version and hash fields.

After the BSP fetch, `lib/fetch-debs.sh` writes the kernel package's resolved
version + content `sha256` to `bsp-provenance.json` in the image output dir
(gitignored, never committed), then runs the content drift-guard against the
committed baseline `manifests/bsp-baseline.json`.

- A differing version **or** a same-version content-hash re-spin prints a
  `BSP drift` banner. On the **release path** — any build with
  `CERALIVE_BUILD_MODE=production`, which is what `release-candidate-build.yml` sets and what
  `ci/build-hardware-candidates.sh` refuses unless the board's trust anchor
  really is a production root — that banner is **fatal**. A development build
  reports it and continues, so local iteration is not blocked.
- The escape hatches are explicit and both directions are documented:
  `BSP_DRIFT_STRICT=1` opts in anywhere, and `BSP_DRIFT_STRICT=0` is the opt-out
  that wins **even on the release path**, for the one case the gate exists to
  make deliberate — knowingly shipping a drifted BSP. Any other value is refused
  rather than read as "off", because a typo that quietly disabled a release gate
  is indistinguishable from the gate working. Every banner names the rule that
  decided it, so an operator never has to guess which knob won.
- Seeding is always exempt: an unseeded/first-run baseline and a clean match are
  exit 0 in every mode, so a fresh baseline can never fail a release build.
- The baseline was seeded with the reviewed Armbian 26.5.1 kernel package version
  and SHA-256. A package promotion requires an authenticated signed-index review
  and explicit updates to the version registry and kernel baseline.
- The provenance artifact is deliberately **excluded** from the build-plan `sha256`
  determinism comparison; that comparison hashes the normalized plan, not build
  output files.

## Verified `.deb` Download Cache

**Release currency is checked separately from checksums.** CI reconciles app
pins on both architectures, `versions.yaml` provenance and the CeraLive platform
pins against an authenticated, bounded-age release catalog. Stale pins fail;
intentional rollbacks require exact, reasoned, expiring exceptions. The optional
saved-inventory report makes APT-installed drift visible without accessing a
board. Commands, freshness limits and override examples:
[`First-party pin currency`](first-party-pin-currency.md).

First-party package versions are selected from
`manifests/first-party-deb-versions.txt`. A normal `package=version` entry applies
to both architectures. When release builds produce different Debian versions per
architecture, `package[amd64]=version` and `package[arm64]=version` override that
generic entry. Resolution remains exact: the selected version is matched against
the GPG-verified architecture index before its `.deb` is downloaded.

The engine pin is `cerastream=2026.12.0`, the minimum version required by
CeraUI v2026.12.2. The engine provides
`cerastream-ipc-1` and depends on `gstreamer1.0-libuvcsrc`. The Rust sender is
pinned to `srtla=4.3.1`; see the
[December 21 pin receipt](first-party-pin-currency.md#srtla-pin-receipt-2026-12-21).
The RK3588 plugin pin is `1.14.4+ceralive.8`. Its `rgaconvert` fit mode can
preserve the input aspect ratio by adding black bars. The platform layer
fetches the release URL and verifies its SHA-256. The commented rollback rows
in `manifests/rk3588-userspace-deb-versions.txt` retain `.7` as the first
choice and the original Radxa build as the second.
Exact serving proof for the older `.6` plugin and `2026.9.4` engine pins:
[`Media pin receipt`](first-party-pin-currency.md#media-pin-serving-receipt--2026-09-16).
These are package-pin updates, not a claim that a new device image has been
built, flashed or hardware-qualified.

CeraUI is pinned to stable release v2026.12.2 (tag commit `1881ba7`) using its exact
per-architecture Debian versions, `2026.12.2-20261218T225550.1881ba7` (amd64) and
`2026.12.2-20261218T225431.1881ba7` (arm64). The
[CeraUI pin receipt](first-party-pin-currency.md#ceraui-pin-receipt-2026-12-18)
compares the release assets with the stable APT publisher records.
This pin update does not build or qualify an image, or authorize an OS release.
Full override-free image boot, amd64 hardware and media
qualification remain separate gates;
the documented early-import SIGUSR1 residual
window is unchanged.

All three verified fetch families — the Armbian BSP, the RK3588 HW-accel userspace
pins, and the first-party packages from `apt.ceralive.tv` — share a persistent
content-addressed cache at `mkosi/.staging/.debcache/`, keyed on
`<package>_<version>_<arch>.deb`. Warm, intact local entries avoid downloading those eligible payloads.
Bypass, eviction, corruption or a failed lookup can require a fresh download. Even a full app-cache hit
still reaches `bsp_fetch_kernel`: a normal online build downloads an available published platform kernel
directly and verifies it separately. Repeating the plan does not guarantee zero downloads.

Reuse cannot weaken verification. Every family already resolves the artifact's
expected SHA-256 *before* it downloads — from the `gpgv`-verified `Packages` index
on the four apt/curl transports, or from the committed
`rk3588-userspace-deb-versions.txt` pin file — so a cache hit is re-checked against
exactly the hash the network path would have been checked against. An entry whose
hash no longer matches is deleted and re-fetched, not skipped.

On a local miss, `CERALIVE_REMOTE_CACHE=auto` tries
`https://build-cache.ceralive.tv/debs/<sha256>/<filename>` before origin. The
digest comes from the fetch family's signed Packages index or committed userspace
pin, never from the remote cache. They also pass the calling family's Debian
control identity check. Verified hits use the existing atomic publisher
to fill the local cache; corrupt remote bytes warn and fall back to origin.
`CERALIVE_REMOTE_CACHE=0` selects local-only operation; other values are refused.
`CERALIVE_DEBCACHE=0` still disables the whole `.deb` cache and `DRY_RUN=1`
consults neither tier. Apt indexes and signing metadata are never cached.

Only `release-candidate-build.yml` (called by `release.yml`) and `real-build-audit.yml` upload, after build verification
and only when all `R2_BUILD_CACHE_*` secrets are present. The uploader verifies
staged bytes against signed metadata/pins and kernel artifacts against manifest,
deb/DTB and Kconfig gates; S3 `put-object --if-none-match '*'` prevents overwrites
and an existing object is accepted only after byte comparison. Developer builds
never upload. Missing credentials report `r2.build-cache BLOCKED-if-absent`;
there is no served-R2 HTTP 200 proof until a credentialed CI build runs.

Only final `.deb` payloads are cached. `InRelease`, `Release`, `Packages.gz`, the
apt lists and the GPG keyring are never cached: that is the rotating trust material
whose whole job is to be fresh. Online fetches still acquire index metadata. Neither that traffic nor the separate platform kernel fetch is a cache hit.

Concurrency is a **per-cache-key `flock`** under `.debcache/.locks/`, not the
orchestrator's per-board build lock — that one is keyed on a single board and
different boards are explicitly allowed to build in parallel, so it cannot protect
a cache all of them share. A reader holds its key lock across the whole hit
sequence (existence check → SHA re-verification → copy-out), and eviction takes
each victim's own key lock before unlinking, skipping any victim a reader is
currently holding.

```bash
CERALIVE_DEBCACHE=0 ./build rock-5b-plus              # disable it entirely
CERALIVE_DEBCACHE_MAX_BYTES=8589934592 ./build …      # raise the 4 GiB ceiling
CERALIVE_DEBCACHE_DIR=/srv/debcache ./build …         # relocate it
CERALIVE_REMOTE_CACHE=0 ./build rock-5b-plus           # local-only read tier
```

The cache is bounded at 4 GiB by default and evicted least-recently-used first by
mtime, which a reuse refreshes. Disabled, the fetch behaves exactly as it did
before the cache existed; a `DRY_RUN=1` plan never touches it and its resolved
output is byte-identical. Every cache failure is non-fatal — an unwritable
directory or a lost lock degrades to an ordinary download. Contract:
`tests/debcache.test.sh`.

## Build Parallelism — cgroup-aware, and configurable

`nproc` and `MemAvailable` describe the **machine**. Every build this pipeline runs
in CI executes inside a cgroup that gives it a fraction of that machine, and
neither reader can see the constraint: `make -j$(nproc)` in a 4-CPU container on a
32-core host spawns 32 compilers that timeshare 4 CPUs, and a memory-thin cgroup
reports the host's generous `MemAvailable` right up to the moment its own limit is
hit — at which point the kernel OOM-kills the compile instead of reclaiming.

`lib/shared/resource-lib.sh` is the one reader. It walks the process's cgroup v2
chain **leaf to root**, because a v2 limit is inherited and the effective one is
the minimum over the whole chain — a leaf whose own `cpu.max` reads `max` is not
unlimited when a parent slice caps it. CPU is `ceil(quota/period)` minimised across
ancestors. Memory headroom is computed **per ancestor** as
`memory.max − memory.current` and only then minimised, never by picking the
smallest absolute limit first: a higher-limit parent that sibling processes have
nearly exhausted has less room left than an empty lower-limit leaf. Every step
saturates, because `memory.current` can legitimately exceed `memory.max`.

A host with no cgroup limits (or a v1-only host) finds nothing, and the answer
collapses to exactly the pre-cgroup one — **an unconfigured host sees no change**,
apart from the `FETCH_JOBS` default below.

| Knob | Default | Behaviour |
|---|---|---|
| `CERALIVE_KERNEL_BUILD_JOBS` | derived | the `make -j` width. **Clamped** to the memory-derived ceiling; a stale `-j16` inherited from a roomier machine is the exact dead build the ceiling exists to prevent |
| `CERALIVE_KERNEL_BUILD_JOBS_FORCE` | `0` | `0` keeps the clamp; `1` restores the unconditional override, including upward. Other values are refused |
| `JOBS` | `min(nproc, 4)` | the multi-board runner's cap. Unchanged, and keeps absolute precedence |
| `CERALIVE_BUILD_BOARD_JOBS` | unset | the explicit raise knob for that cap. A positive integer (fatal otherwise), clamped to what memory feeds at 4 GiB per concurrent board |
| `FETCH_JOBS` | `min(cpus, 8)` | fetch concurrency, **was a flat 4**. A verified fetch is IO-bound and wants more width than a compile; the cap of 8 is where the archive starts rate-limiting |
| `CERALIVE_RESOURCE_MEMINFO_FILE` | `/proc/meminfo` | fixture hook |
| `CERALIVE_RESOURCE_CGROUP_ROOT` | `/sys/fs/cgroup` | fixture hook |
| `CERALIVE_RESOURCE_CGROUP_PROC_FILE` | `/proc/self/cgroup` | fixture hook |
| `CERALIVE_RESOURCE_MEM_SAFETY_MARGIN_KIB` | 256 MiB | subtracted from the **cgroup** headroom only — `MemAvailable` is already a conservative estimate, while `memory.max − memory.current` is a hard wall |

Kernel job selection logs its limiting constraint. Default board parallelism can log just `JOBS`;
`default_fetch_jobs` returns only a number. Contract:
`tests/build-parallelism.test.sh`.

## Journal Retention and the Persistent machine-id

A shipped Rock 5B+ was measured with **one boot in the journal, six lines of
NetworkManager history spanning about a hundred seconds, an empty
`wpa_supplicant` journal, `/data` at 98 % full and twenty machine-id journal
directories** — nineteen of which `journalctl` does not read. A device in that
state cannot be diagnosed at all; every field report becomes "reproduce it while
I watch". Three independent causes, so three fixes.

**The journal now has a budget, and it is a budget against `/data`.**
`/etc/systemd/journald.conf.d/10-ceralive-journal.conf` sets
`Storage=persistent` with an explicit `SystemMaxUse=256M`, `SystemKeepFree=1G`
and `SystemMaxFiles=16`. `/var/log` is bind-mounted from `/data/log`, so an
unbounded journal does not merely lose logs — it competes with the OTA download
directory, the cert store and the CeraUI config for the one partition that
survives a slot swap. `RateLimitIntervalSec=`/`RateLimitBurst=` are journald's
**per-service** limits, set well below the upstream default so one runaway unit
can no longer evict every other unit's history. `Audit=no` stops the kernel audit
stream, which was 144 of the last ~350 records on the measured board and has no
reader on this image (`auditd` is not installed).

**The board identity is now validated, persistent and never rotated.**
`ceralive-machine-id.service` keeps ONE 32-lowercase-hex id at
`/data/ceralive/machine-id` and commits it to `/etc/machine-id`. A machine-id
persistence mechanism was already shipped and was broken in two ways that both
look like success: it accepted any non-empty content — including the literal
`uninitialized` this image ships as systemd's first-boot marker — and its
`mount --bind` was silently skipped whenever `/etc/machine-id` was already a
mountpoint, which is exactly what PID 1 leaves behind on the transient path. That
is why the measured board had a valid id on `/data`, a *different* one in `/etc`,
and a journal fragmented across twenty directories.

On the measured system the fix was a commit to the rootfs file rather than a mount, because the board
boots with **no initramfs** (the selector loads the bare name `/boot/initrd.img`,
the kernel package installs only `/boot/initrd.img-<REL>`, and that load is
optional by design), so nothing can run before PID 1 reads the file. Writing it
means PID 1 — and therefore journald, NetworkManager and the hostname service —
resolves the persistent value on every subsequent boot of the slot. A valid id is
never regenerated, and a fresh board adopts the id PID 1 generated instead of
inventing a second one.

**The leftover journal directories are cleaned up exactly once.**
`ceralive-journal-gc` retains the live machine-id's directory plus at most one
predecessor and then stamps `/data/ceralive/.journal-dir-gc-done`. It is a
migration, not a collector: an ongoing sweep would make id churn survivable
instead of fixed. It only ever removes directories named 32 lowercase hex digits
directly under the journal root, and refuses to act at all if the current
machine-id is invalid.

All of this is verified offline — installers, unit ordering (via
`systemd-analyze verify` probes), validation, never-rotate byte-equality across a
simulated reboot and a simulated A/B slot flip, and the cleanup's retention rule.
The Rock RGA candidate booted with these artifacts on 2026-09-15, but its
qualification did not measure cross-boot machine-id equality, journal retention
or the one-time GC result. Those specific checks remain unproven by that receipt.
Guards:
`tests/journal-diagnosability.bats` and `tests/systemd-ordering-cycle.test.sh`
Part D.

## USB-C Type-C Adaptive Role Policy

The board's USB-C connector is a dual-role (DRP) FUSB302/TCPM port, so on a fresh
boot it does not pick a role — it toggles, and Try.SRC/Try.SNK arbitration on the
cable decides. Whenever that lands on the sink side the SoC runs as a USB peripheral
and an attached camera never appears on the bus at all. That is the root cause of
"the camera sometimes isn't detected over USB-C".

The port is deliberately **left dual-role**. `ceralive-typec-policy` — a
udev-triggered, serialized systemd oneshot ordered before `cerastream.service` —
inspects the port's current settled state and, when it has settled `power_role=sink`
**and** `data_role=device`, requests a bounded (at most two attempts) **DR_SWAP** to
`host`. It never writes `power_role`.

**Rock 5B+ exception [PARTIAL].** With confirmed back power only, the policy
prefers source and can briefly request `port_type=source` then restore `dual`.
It skips this cycle while the data port is starting as a host or has a USB
device, even before the Type-C partner appears. A controller interrupt during
the half-second check also defers the cycle.
The timer tries up to three times at empty boot. Later controller activity
can trigger another attempt if no partner appears. A temporary failure to
read the switch or IRQ counter leaves that attempt pending. Time alone never
refills the retry budget. A failed empty probe does not suppress charging
for a camera plugged in while the probe settles.
For up to a minute the timer can finish a deferred host request on rear power.
If a correction is interrupted, the next activation restores dual role
even when rear power is gone or USB is active.
See [limits and hardware checks](agents/key-facts.md#rock-camera-recovery).

> **The earlier `port_type=source` pin is retired, and it is not coming back.**
> Forcing the port to source made both ends present Rp, so no attachment could form
> at all: against a DJI Osmo Pocket 3 that scored 3 of 3 physical replicates with no
> attach (2026-08-27), each cycle hardware-confirmed by a real interrupt transition.
> It also destroyed the charger and power-bank case, because a pinned-source port
> can never be a sink. Leaving the port dual is what makes one policy correct for
> both peer populations, with no peer-type special-casing anywhere in the script.

### Historical bench results (August 2026, before the Rock exception)

| Peer | What happens | Verified |
|---|---|---|
| **A camera the board must capture from** (DJI Osmo Pocket 3, `2ca3:0023`) | If the port settles sink/device, the bounded DR_SWAP promotes the board to `host` and the camera enumerates as a real UVC capture device. If it settles source/host on its own, the policy correctly does nothing. | 2026-08-27, both RK3588 boards — cold boot with the camera already attached, hot-plug on a live board, and reboot persistence all pass with no manual command |
| **A USB-C PD charger or power bank** | The board attaches as a normal **sink**. The same bounded DR_SWAP is attempted (same trigger, no peer detection) and the kernel refuses it outright — a plain charger has no USB data capability — after which the policy stops and leaves the power contract untouched. | 2026-08-27, Rock 5B+ — `power_role: source [sink]`, two refusals with `Operation not supported`, then a clean stop |

### Charging

These August results predate the Rock runtime preference. At the time, two
boards with the same camera and script isolated the device tree preference:

| Board / kernel | `try-power-role` | Charging behaviour | Scope of the claim |
|---|---|---|---|
| **Orange Pi 5 Plus**, edge `7.1.7-ceralive-rk3588` | `source` — its own pre-existing mainline default, unrelated to CeraLive | The port settles source/host on first attach with no swap needed at all, and charging worked immediately and reliably. No software change required on this board. | Measured 2026-08-27, operator-confirmed |
| **Rock 5B+**, edge v7.2, **unpatched** | `sink` | The same camera lands mostly sink: **no in-band charging**, with repeated `SNK_WAIT_CAPABILITIES_TIMEOUT` and no completed PD contract. This is the honest outcome and the policy does not chase it — it never attempts a PR_SWAP, because a PR_SWAP measured 1 success, 1 timeout and 2 rejections across four attempts. | Measured 2026-08-27 |
| **Rock 5B+**, edge v7.2, **patched** `try-power-role = "source"` | `source` | `preferred_role` reads `source` where it read `sink` before, and every observed attach cycle landed the board as source with zero failures — one fully instrumented cycle captured a clean PD source contract through to `SRC_READY` (`VBUS on`, the camera granted `5000 mV / 3000 mA` capped at 2000 mA, no reset, no timeout, no reject, `vbus5v0_typec` regulator enabled), plus multiple operator-driven replug cycles all landing source. A measurable improvement on the unpatched baseline above. | Measured 2026-08-27. **Rock 5B+ only. Requires the patched EDGE (mainline v7.2) kernel — the vendor 6.1 production track gains none of it.** A qualitative multi-cycle result, not a numeric reliability guarantee |

Two things to keep straight about that last row. `try-power-role` is a **soft
Try.SRC preference** that still completes the normal CC-toggle handshake — the exact
opposite of the retired hard `port_type=source` pin, which skipped the handshake and
broke attachment. And no delivered wattage or current figure exists for either
board: there is no VBUS current-sense part on the i2c bus and the FUSB302 is a
CC-line PD controller with no VBUS ADC, so the `tcpm_source_psy_*` hwmon nodes read
`0` even mid-contract. Every claim above is protocol-level — VBUS enabled, PD
contract accepted, regulator enabled — and `tcpm-source-psy-*/online` reads `0`
while sourcing and is never treated as sourcing proof.

### Still open

The **F19** electrical item — spontaneous CC-line dropout, which can escalate into a
full xHCI host-controller teardown — is a **separate, still-open, never-root-caused**
problem that this work does not touch, address, or fix. It was already known to fire
spontaneously even at complete idle. Role policy is about which end wins arbitration;
it says nothing about the CC lines dropping out later.

Both August deployments used locally built, bench-labelled artifacts. Per-board verdicts,
the retired mechanism's full post-mortem, and the udev-vs-oneshot reasoning are in
`docs/agents/key-facts.md`. Guards: `tests/runtime-services.bats` §18d ("typec policy").
The hardware-only drill that produced the peer, DR_SWAP, PR_SWAP and
charging verdicts is `tests/realhw-typec-matrix.sh`; it is never run by CI.

## Status LEDs

The board's indicator LEDs are registered by the kernel and then left completely
unconfigured. On an Orange Pi 5 Plus, `blue:indicator-1` (gpio-leds) and
`green:indicator-2` (pwm-leds) both sit at `trigger = [none]` with
`brightness = 0` for the life of the device — wired, working, and never asked to
do anything. A headless appliance with no screen therefore gives its operator no
visual evidence that it booted or that it is doing any work.

`ceralive-led-status.service` (a boot oneshot) assigns an ordered default policy
to the LEDs it discovers: the **first** indicator LED gets the stock `heartbeat`
trigger (the kernel is alive and scheduling) and the **second** gets `mmc1`
(card activity — the board is doing I/O). Each trigger is verified to be offered
by that LED's own `trigger` menu before anything is written.

It never writes `brightness` — a trigger hands the LED to the kernel, and writing
brightness afterwards fights the trigger just installed — and it never re-points
an LED that already has a trigger, so it is idempotent across reboots and A/B
slot swaps.

Discovery is fully generic: the LED name is split on `:` and the LED is skipped
if any field matches `mmc[0-9]*` (the MMC core's own, already-working activity
LED, e.g. `mmc0::`) or `power` (a power-rail indicator must keep meaning
"powered"). No LED name is hardcoded, because `indicator-1`/`indicator-2` are
vendor DTS labels that carry no semantics and differ per board and per kernel
tree. Discovery is fail-soft. No candidates by the deadline means no assignment.
One eligible LED still gets the first policy request. With two or more, the first two receive
their respective requests; surplus LEDs retain their kernel settings. Logs vary by outcome.

There is no red LED in the kernel's LED class on this board — the visible red one
is a hardwired power-rail indicator with no software visibility, and nothing here
can drive it.

## HDMI-RX EDID Profiles

The SoC's HDMI receiver ships with no EDID of its own — its own Kconfig says a
product is expected to load a custom, branded one from userspace, and until
something does, an attached source reads nothing on the DDC lines and either
falls back to its most conservative mode or refuses to output at all.
`ceralive-hdmirx-edid.service` writes one at boot.

The image carries **two** committed 256-byte blobs and programs exactly one:

| Profile | Advertises | Use it when |
|---|---|---|
| `full` (default) | 4K60 at 594 MHz over RGB/4:2:2, an HDMI Forum VSDB with SCDC Present and a 600 MHz max TMDS character rate, plus a Y420CMDB marking the 4K60 modes as additionally 4:2:0-capable | normally — it is everything the receiver can take |
| `robust-4k60` | an HDMI 1.4-class posture: **no** HDMI Forum VSDB (so no SCDC and a 300 MHz ceiling), 4K60 offered **only** as 4:2:0 through a Y420VDB, and a 4K30/297 MHz preferred timing with 1080p60 second | a source cannot hold a clean 594 MHz link, and you would rather it fall back to safer signalling than fail |

Which one is active is one key in one file on the persistent partition:

**Stop the stream before changing the profile.**

```sh
# /data/ceralive/hdmirx.conf
hdmirx.edid_profile = robust-4k60
```

```sh
sudo systemctl restart ceralive-hdmirx-edid.service   # apply the change
journalctl -u ceralive-hdmirx-edid.service -b          # see which profile won
```

`/data` is the partition an A/B OTA preserves, so the choice survives an update.
An absent file, an absent key, an unreadable or implausibly large file, an
unrecognised value, or a selected profile whose blob is missing all resolve to
`full` and say so in the journal — a fresh or upgraded device therefore behaves
exactly as it did before profiles existed.

**Never mid-stream.** Writing an EDID drops HPD, writes, and raises HPD again,
which under a live capture renegotiates the source in the middle of a broadcast.
The kernel refuses the write with `-EBUSY` while the node is streaming and the
service honours that: it refuses without retrying and without forcing, and fails
loudly rather than reporting an EDID it did not apply. Stop the stream first.

Both blobs are generated by `tools/gen-hdmirx-edid.py` (`--profile`,
`--list-profiles`) and committed alongside their `edid-decode` output for human
review. CI regenerates both, byte-compares them, checks each `.txt` really
decodes the blob beside it, and asserts each profile's blocks by name in both
directions — what must be present, and what must not.

> The 2026-09-15 Rock RGA candidate built and booted with the two blobs, but its
> qualification did not exercise profile switching or `robust-4k60` negotiation.
> Whether a given camera chooses 4:2:0 with that profile remains an empirical,
> per-source question; image inclusion is not profile-behaviour validation.
