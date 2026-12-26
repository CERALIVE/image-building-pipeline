# CeraLive Image Building Pipeline

**Factory storage [PARTIAL].** The [10 GiB factory profile](docs/factory-storage.md)
keeps both 4 GiB roots. Only marked fresh flashes expand the trailing data
partition. Existing systems do not need a reflash for OTA. Physical interruption,
update and rollback qualification is pending; this is not a release notice.

The [UVC package migration](docs/uvc-package-migration.md) is [EXISTS]: the pipeline
pins the released, APT-served `gstreamer1.0-libuvcsrc=2026.9.0` on both architectures.
This is an input migration, not a claim that a new image was built or flashed.

The update-system integration branch now selects `ceralive-apt-credentials=1.0.1`
as an app-layer package rather than baking CI's APT client key into the runtime
image. Its `apt-credentials-v1.0.1` GitHub release is published and served on
stable; both bench boards installed `1.0.1` and authenticated through the enforced
mTLS path. Catalog refresh alone does not establish APT-channel availability.
The authenticated release-currency refresh records
the new component even when its previous catalog predates it; it still fails
on a downgrade of any previously recorded component. This is not a shipped-image claim.

A build pipeline for creating ready-to-use images for ARM-based streaming devices,
targeting Rockchip RK3588 devices (Orange Pi 5+, Radxa Rock 5B+) with future
support for Intel N100/N200 and AMD platforms.

The [kernel release lane](docs/kernel-release.md) builds immutable family
candidates in single-job KVM runners on the owner's workstation [PARTIAL:
GitHub settings and actual publication remain owner actions]. Only candidate
dispatches run the full kernel release suite. Both publication modes verify
the successful tests and build from that exact commit. The approved
workflow creates the identity Release, then dispatches apt-worker only with a
matching bench report and immutable publication authorization.

> Status: Alpha — interfaces and docs may evolve. Contributions welcome! See [CONTRIBUTING.md](./CONTRIBUTING.md).

## Build Requirements (at a glance)

| Requirement | Version / detail | Verified |
|---|---|---|
| mkosi | ≥ 26 (native builds only; container build needs none of this host-side) | `mkosi --version` → `mkosi 26` on this host |
| Python | ≥ 3.12 (native build host requirement) | this host runs 3.14.6 |
| Container runtime | [System Docker Engine](docs/host-support.md#local-container-engine) at `unix:///var/run/docker.sock`; Docker Desktop and standalone Podman are refused | Canonical CI path |
| curl | ≥ 7.71.0 **on the build host**, including container mode | hosted Ubuntu 22.04 provides 7.81.0; see [host curl prerequisite](docs/host-support.md#build-host-curl-prerequisite) |
| Disk | ~24 GiB free workspace + Docker root for the production-runner contract; a dev box needs headroom for the mkosi cache + `.staging/` + output `.raw`/`.raucb` per board | see `df -h` in the full prerequisites walkthrough below |
| ccache | recommended for unpublished local kernel-from-source builds | `which ccache` → `/usr/bin/ccache` present on this host |
| Firmware gate | host Python >= 3.11, GNU tar and kmod (`modinfo`) | [Final-rootfs closure](docs/firmware-closure.md) runs after the size gate |

This table is the quick-reference; the full, step-by-step, executed walkthrough
— including the container-vs-native host matrix, the full board × kernel-track
× image-variant build matrix, and every flash path — lives in
[`docs/DEVICE-BRINGUP.md`](docs/DEVICE-BRINGUP.md) §1-4. **The container build
is canonical** — most of the table above (mkosi/Python versions) matters only
if you opt into `--native`; container-mode fetches still need host curl ≥ 7.71.0
alongside system Docker. Workstations use prebuilt builder images.

## Supported Devices

### Current (RK3588-based)
- **Orange Pi 5+** — HDMI input, good power delivery
- **Radxa Rock 5B+** — best HDMI input EMI resistance, M.2 modem support

### Future Support
- Intel N100/N200 devices
- AMD-based microcomputers

## Key Features

- **Streaming-focused**: SRTLA bonding, WiFi management, HDMI capture
- **Hardware acceleration**: Rockchip MPP integration for encoding
- **Custom software stack**: `CeraUI`, `cerastream`, `srtla`, `srt` via .deb packages
- **Minimal system**: Debian-based with minimal apt sources; the target suite is
  pinned once in [`manifests/target-release.env`](manifests/target-release.env)
- **Ready-to-use**: Images for eMMC/SD cards, no additional setup required
- **Predictable LAN identity**: Avahi-arbitrated `ceralive.local`, `ceralive2.local`,
  `ceralive3.local`, ... allocation with no random or hyphenated fallback
- **Wi-Fi setup AP**: NetworkManager-native portal AP and teardown passed on both
  RK3588 boards (Todo 48, 2026-09-25). Future images omit unused `hostapd`;
  systemd retries and client handoff still need hardware validation (see
  [`docs/wifi-provisioning.md`](docs/wifi-provisioning.md)).
- **Device support**: Automatic USB audio/video device detection and access
- **Modem support**: M.2 and USB 4G/5G modems
- **Feature add-ons**: Optional per-board/per-OS sysext `.raw` artifacts (display engine, debug tools, etc.)

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                    CeraUI Application                       │
├─────────────────────────────────────────────────────────────┤
│ cerastream  │ srtla│     srt     │   WiFi Manager   │
├─────────────────────────────────────────────────────────────┤
│           GStreamer + Rockchip MPP (Hardware Encoding)      │
├─────────────────────────────────────────────────────────────┤
│      Debian (manifests/target-release.env) + CeraLive       │
├─────────────────────────────────────────────────────────────┤
│                    Hardware Layer                           │
│  Orange Pi 5+ │ Radxa Rock 5B+ │ Future Intel/AMD devices  │
└─────────────────────────────────────────────────────────────┘
```

## Build System

The kernel-only build lane is [EXISTS]:
`./build rk3588 --kernel-only` (or either board name) builds one family artifact,
then extracts and gates it separately for every board in that family. It emits
the `.deb`, `resolved.config`, `built-modules.txt`, `kernel-artifact.json` and
`SHA256SUMS` under `mkosi/build/kernel-only/rk3588/` only after all boot and
pinned-firmware checks pass. Firmware uses exactly the image's Bluetooth/UHID
closure and its two reviewed hardware gaps; other modules' firmware is not
gated in this kernel-only lane. Full image builds additionally enforce
[final-rootfs firmware closure](docs/firmware-closure.md) after the size gate.
`DRY_RUN=1` prints only resolution and kernel work;
`--release` rejects debug variants. This does not publish or qualify hardware.
See [kernel build details](docs/kernel-build-from-source.md#kernel-only-build-lane-exists).

Released kernel reuse is [EXISTS]. When the pinned version is published, image
builds select it from the authenticated `apt.ceralive.tv` index, verify its bytes
against immutable release metadata and restore its config/module inventory
without compiling. `--release` image builds and production candidates refuse
`kernel_not_on_apt`; local builds may compile only an unpublished version above
all released kernels.
The production source pin is `7.2.0-ceralive10`. Kernel-patches PR #35 fixes
Rock 5B+ USB-C camera attachment in both plug orientations and handles queued
FUSB302 Power Delivery messages on both boards. Revision 9 was last published
to stable APT. Revision 10 still needs a build, a two-board drill and publication.
See [identity and version gates](docs/kernel-build-from-source.md#released-kernel-reuse-exists).
The non-fingerprinted `lib/kernel/released.sh` entrypoint owns release admission
and reuse; the fingerprinted producer and its inputs stay byte-identical to the
verified stack except for the revision-5 reject fragment and required list.
A digest and exclusion regression protects that boundary.

The build path lives at the repository root and uses mkosi v26 inside a pinned `debian:trixie-slim`
container (`ci/Dockerfile`). A local full-device build retains its uncompressed,
sparse `.raw`, emits the same verified `.raw.xz` transport artifact as the release
path, and builds a `.raucb` A/B OTA package. Both paths use `xz -T0 -6` and verify
the decompressed bytes against the raw SHA-256. The `.raucb` is already
squashfs-compressed and is not recompressed.

The separate [offline rootfs measurement profile](docs/image-measurement.md)
is [PARTIAL: real VM/build qualification pending]. It imports sealed inputs
into a no-network disposable guest and uses `--rootfs-measurement` in
production mode with the approved public device root. All content and real
slot-reserve gates remain; signing and compression are omitted. Returned
artifacts stay private and require an independent verifier. This route does
not create a signed candidate or refresh the size baselines.
Its host preparation command, `python3 ci/prepare-image-capsule.py`, fetches an
explicit reviewed package closure with origin-scoped client certificate paths
and preserves the original signed metadata. It supports separately pinned signed
Suite/Codename identities and bounded gzip/xz binary-index decoding, including
complete validation of every concatenated xz stream and its padding. See the
profile's preparation contract before authorizing any authenticated prefetch.
The preceding `python3 ci/discover-image-metadata.py` command fills reviewed
package hashes, sizes and URLs from approved original signed metadata without
fetching package payloads. It emits an inventory fragment and preserves the
metadata for review; archive public trust must be supplied independently.
Both commands share optional bounded HTTPS redirects for uncredentialed BSP
requests, retaining `https://apt.armbian.com` as the logical origin and recording
the mirror chain only in receipts. Redirects default to zero.

**The container build is canonical.** Native builds (`--native` /
`MKOSI_NATIVE=1`) are opt-in and require mkosi ≥ 26 + Python ≥ 3.12 on a Debian
trixie+ host. See [`docs/host-support.md`](docs/host-support.md) for the
full host matrix (Ubuntu/Debian, Arch, Fedora, macOS Apple Silicon, WSL2).

The protected production-candidate job builds both `rock-5b-plus` and
`orange-pi-5-plus` in production mode with the production RAUC PKI from
`RAUC_RELEASE_PKI_TAR_B64`. Each matrix job uploads `<board>-<commit sha>` and
stamps the OS CalVer from its `vYYYY.M.P` tag or the required
`CERALIVE_OS_RELEASE_VERSION` repository Actions variable on `release/**`
branch pushes. See [`docs/RELEASE-PROCESS.md`](docs/RELEASE-PROCESS.md) §1 for
the cross-channel monthly patch rule. The job has a stricter host contract than local
development: it pins Docker's native Linux `default` context and fails before
BuildKit unless the daemon exposes at least 16 GiB RAM, live memory plus swap
headroom is at least 16 GiB, and both the workspace and Docker root have at
least 24 GiB free. Docker Desktop is not a supported production runner daemon.
On the persistent self-hosted runner, digest-pinned pre-checkout and `always()`
post-run cleanup removes only the ignored mkosi `build` and `cache` paths so an
interrupted rootful build cannot block the next clean checkout.
The separate scheduled real-build audit requires the local Debian cache before
building to avoid the runner's diagnosed direct-apt TLS failure; it is not a PR
check. Its `_apt`/`sqv` execution repair and its release-signer rotation are both
real-run proven. A pre-build gate checks the supplied signer against the device
keyring's root for the S/MIME and code-signing purposes the bundle is verified
with; after `RAUC_RELEASE_PKI_TAR_B64` was rotated to the current dual-EKU
production leaf (same root and intermediate, so the device keyring is unchanged)
the audit passed twice consecutively — runs `35908389533` and `35911623365` at
`6614ada`, each a full production-mode build whose signed bundle verified
`leaf -> intermediate -> root`.
See the production-runner section of the host matrix for the exact checks.

See [`docs/dev-loop.md`](docs/dev-loop.md) for the full dev loop.

Real builds also emit a fail-closed per-package lock next to the rootfs tar:
`<timestamp>.packages.lock.json`. It records installed package identities,
verified Debian/fetch digests, generated `libv4l-0` bytes and source-built
kernel provenance. Debian snapshot pinning is not enabled; the apt 3.0.3 TLS
probe and the lock's limits are in [`docs/build-reproducibility.md`](docs/build-reproducibility.md).

### Reproducible builds

With fixed source state and `SOURCE_DATE_EPOCH`, the ext4 rootfs content is
reproducible **except** for `/etc/ceralive/image-version`: every build writes its
actual UTC postinstall time there as one `YYYYMMDDTHHMMSSZ` line (mode 0444),
independent of `SOURCE_DATE_EPOCH`. The separate
`/etc/ceralive/image-build-commit` git SHA identity marker and its consumers are unchanged.
Neither marker is an OS release version. Only a deliberate real build with
`CERALIVE_OS_RELEASE_VERSION=YYYY.MINOR.PATCH` writes
`/etc/ceralive/os-release-version` as one newline-terminated CalVer line (mode
0444); ordinary CI/dev builds leave that file absent. This fills the
dpkg-comparability gap found by CeraUI's OS-update-agent consumer: only the
CalVer stamp can be compared with a channel manifest's CalVer `version`.
The production release workflow sets this variable from the validated version
input described above.
The hardware-candidate wrapper sets it only from its required explicit
`--os-release-version` flag; this is not a release-cutting or publishing step.
The lagged mirror's `sync-receipt.json` records this stamp in its existing
`image_version` field so CeraUI displays the mirrored OS release rather than a
build commit. An absent, unreadable or malformed stamp falls back to the booted
slot's RAUC bundle version; the five-key receipt shape is unchanged. Receipt file
and parent-directory fsync must succeed before the mirrored slot is marked good.

For a hardware drill candidate, use `ci/build-hardware-candidates.sh` with
`--only <candidate> --trust-verdict <path> --signing-env <path> --evidence <dir>
--bench-labels 0|1 --os-release-version YYYY.MINOR.PATCH` (and `--debug-image
--debug-env <path>` for a debug image). The flag is mandatory even when
`CERALIVE_OS_RELEASE_VERSION` is present in the shell; that ambient value is
ignored. After `./build`, the wrapper reads the stamp from the emitted
`rootfs.tar`, rejects absent, malformed, mismatched or non-newline-terminated
content, and only then records `os_release_version` in its schema-4 tuple.
The six existing Todo-44 artifacts predate this check and lack the stamp; they
must be rebuilt before any OS-update drill publication. Neither the wrapper nor
the old artifacts constitute a released or board-qualified image.
RK3588 and x86 factory assembly and OTA use the same 4096 MiB `mkfs.ext4 -d`
writer and reserve helper. A shared checksum/hash seed preserves metadata across
their distinct label-derived UUIDs, so images of one tree differ only in
superblocks and adaptive updates can reuse their metadata blocks. The
[storage contract](docs/agents/key-facts.md) describes the host fixture coverage;
x86 hardware qualification remains pending.
The OTA's neutral-labelled ext4 image is relabelled after install
from the written partition's own GPT PARTLABEL, whether production (`rootfs_a/b`)
or bench (`xrootfs_a/b`); an unreadable label aborts installation. New OS bundles
are `format=verity` with `adaptive=block-hash-index`; cert-rotation bundles also
use verity. The signed `.raucb` container is **not bit-reproducible**: native
RAUC's CMS/verity metadata varies between signings. The deterministic OpenSSL
plain-format signer has been removed. Verification remains `rauc info --keyring`
against the device root CA. These changes are on the integration branch; no newly
built or booted device image is claimed.

Rock 5B+ production images use a populated A/B factory layout: both 4096 MiB
rootfs slots carry the baseline OS, slot A starts primary, and RAUC uses the
RK3588 custom bootcount backend with explicit `rauc.slot=A|B` kernel arguments.
Before flashing, run `tests/preflash-verify.sh --target-size-bytes <bytes>`; it
requires exact GPT geometry, both RK3588 bootloader stages, bounded and SHA-256-valid
embedded/external FIT payloads, a compiled selector, complete kernel/DTB/initrd sets
in both slots, and a real compatible signed bundle.
Images are hand-tested on real hardware before a manual release is cut — there
is no automated CI job that flashes or tests real hardware. The bench
flash-and-verify tool (`ci/verify-and-flash-candidate.sh`, run by an operator)
starts with one Rock 5B+ in Maskrom, carries a SHA-256-pinned loader in the
candidate artifact, checks loader-mode eMMC capacity, and verifies a full readback
before reset. A canonical hash approves the Maskrom USB port before loader
transfer. The initial `rkdeveloptool db` runs under a pinned leader in an owned
process group with a monotonic 15-second budget and bounded one-second
TERM-to-KILL cleanup. Returning from `db` is not treated as success: for up to 10
seconds the tool requires the same VID/PID/`LocationID` to reappear in exact
`Loader` mode before it can query capacity or identity. A timeout, malformed or
multiple listing, changed fixture, or unexpected mode fails with no retry and
before `rfi`, write, readback, or reset. Command timeout and USB re-enumeration
timeout have separate diagnostics. After flashing and readback, `/` on the booted
board must resolve to the flashed eMMC. UART observes first boot through a bounded
one-shot bootstrap that emits a fresh device nonce. Its request is signed by a
host-local key, bound to that nonce and the baked candidate commit, protected by
consumed-nonce and non-decreasing epoch records on `/data`, and provisions only a
restricted, expiring per-run root SSH public key into `/data`; the immutable image
contains no CI SSH credential or password (only the UART verification public key).
The runner key is matched to that public key before USB access, and cleanup proves
the exact key and marker were removed after the physical checks. Planned RAUC
reboots consume a one-use retention marker; any unarmed later boot revokes
leftover CI access before sshd starts. Legacy single-slot images require a full
re-flash because their data partition overlaps the new B-slot extent; they cannot
be converted by OTA.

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
├── tests/                 # Six manifest contract suites + shared manifest-helpers.bash,
│                          #   RK3588 A/B/preflash + x86 rollback
└── CONTRIBUTING.md        # Contribution rules
```

## Hardware policy [EXISTS: proof-gated firmware sweep]

[`manifests/hardware/module-classes.yaml`](manifests/hardware/module-classes.yaml)
defines hardware classes and preserved firmware roots. Families declare excluded
classes and sweep candidates; boards can add excluded classes back. The resolver
emits deduplicated firmware prefixes, module globs and Kconfig symbols, and forwards
the firmware parameters into mkosi. The platform layer sweeps those firmware
prefixes after installing firmware packages, retaining any prefix requested by
an installed module or built-in driver and keeping everything when that inventory
cannot be read completely or its metadata is malformed. Preserved and Bluetooth roots remain
protected. Kernel configuration is unchanged; x86 declares no exclusions and
resolves an empty sweep list. See the [prune contract](docs/bluetooth-firmware-closure.md#what-the-prune-may-and-may-not-delete).

See [the policy contract](docs/hardware-policy.md) for field ownership, validation
and the emitted parameters.

## Quick Start

```bash
cd image-building-pipeline

# Build for a specific board (container build — canonical)
./build rock-5b-plus
./build orange-pi-5-plus

# Build every board manifest, or a named subset
./build --all
./build --only rock-5b-plus,x86-minipc

# The bare form IS the mainline source-built kernel (rk3588 default_variant: edge)
./build rock-5b-plus

# The same thing named explicitly, and its never-released debug sibling
./build rock-5b-plus --variant edge
./build rock-5b-plus --variant edge-test

# Dry run (resolve + fetch plan only, no image written)
DRY_RUN=1 ./build rock-5b-plus
DRY_RUN=1 ./build --all                 # preview the resolved board list

# Opt-in native build (Debian trixie+ host with mkosi ≥ 26 only)
./build rock-5b-plus --native
```

A single resolved board execs the orchestrator directly. A multi-board selection
(`--all`, or `--only` with 2+ boards) is handed to the parallel runner
`lib/build-all.sh`. An unknown board in `--only` fails loudly: it names the
offender and lists the available boards.

Single-board `DRY_RUN=1` plans, including `x86-minipc`, do not resolve or access
RAUC signing material or require PKI configuration in either build mode.
Normal full builds retain the existing signer preflight and fail closed without
valid PKI. The separate `--rootfs-measurement` purpose still refuses dry-runs and
requires its approved public device root.

A source-kernel dry run exits after emitting the fetch and kernel plans; it does
not send the intentionally empty staging tree through package or BSP validation.
A real source-kernel build retains `resolved.config` (the exact post-
`olddefconfig` configuration) and `built-modules.txt` (the sorted `.ko`
inventory) beside the kernel `.deb` under
`mkosi/.staging/<board>/kernel-build/`.
With `CERALIVE_KERNEL_ARTIFACT_CACHE=auto` (the default), a successful build also
stores these three files with per-file SHA-256 in
`mkosi/cache/kernel-artifacts/<input-key>/`. A subsequent exact-input build
reuses them only after validating the checksums, Debian identity/board DTB and
resolved Kconfig survival plus required/forbidden symbols. A corrupt entry is
discarded and rebuilt. `CERALIVE_KERNEL_ARTIFACT_CACHE=0` disables both lookup
and storage; any other value is refused. The input key includes source/patch/config
pins, ordered fragment bytes, variant, output identity and timestamp, the actual
builder image ID and build/verifier code bytes. It does not use mtimes. This is a
local build cache, not an image or board qualification receipt.

With `CERALIVE_REMOTE_CACHE=auto` (default), a local kernel miss can fetch
`https://build-cache.ceralive.tv/kernel/<input-key>/` before compiling. The four
files must pass `manifest.json` digests, Debian identity/board DTB checks and
resolved Kconfig survival plus required/forbidden closure before local reuse.
A bad or unavailable remote entry falls back to the source build. The separate
real-CI-runner cache-hit timing proof remains open.

For the full developer bring-up guide (prerequisites, flashing, dev loop, E2E
smoke test, and signing), see
[`docs/DEVICE-BRINGUP.md`](docs/DEVICE-BRINGUP.md).

### The full build matrix

Every real build is a point in a 3-axis space — board × kernel track × image
variant. Not every cell is populated: kernel-from-source variants are opt-in
and only the `rk3588` family declares them; `x86-minipc` has no kernel-track
axis at all (it always uses its prebuilt Debian kernel path). `PRODUCTION` is
the default in every cell; `DEBUG` is bench-only and never published (see
"Production vs Debug Image Variants" below).

| Board | Kernel track | Command | Notes |
|---|---|---|---|
| `rock-5b-plus` | **mainline 7.2 (source-built) — PRODUCTION** | `./build rock-5b-plus` | the family declares `default_variant: edge`, so a bare build resolves the `edge` overlay byte-identically to `--variant edge` |
| `rock-5b-plus` | mainline 7.2 (source-built), named explicitly | `./build rock-5b-plus --variant edge` | **released-image qualification PASS:** the final `cerastream 2026.8.6` / `ceralive-device 2026.8.9` deterministic reproduction streamed for 60+s, stopped cleanly, and stayed free of watchdog aborts through a 3+ minute post-stop window. Earlier `start_invalid` and BlueZ failures are superseded investigation history. |
| `orange-pi-5-plus` | **mainline 7.2 (source-built) — PRODUCTION** | `./build orange-pi-5-plus` | same `default_variant: edge` selection |
| `orange-pi-5-plus` | mainline 7.2 (source-built), named explicitly | `./build orange-pi-5-plus --variant edge` | **released-image qualification PASS:** the final `cerastream 2026.8.6` / `ceralive-device 2026.8.9` deterministic reproduction streamed for 60+s, stopped cleanly, and stayed free of watchdog aborts through a 3+ minute post-stop window. Earlier `start_invalid` is superseded history; HDMI video/audio remain non-blocking hardware-gated `not-run` without stimulus. |
| either RK3588 board | `edge-test` (debug sibling) | `./build <board> --variant edge-test` | KASAN + lockdep + the CeraLive MPP fault-injection seam; `ci/check-release-variant.sh` refuses to release it by property, and `[6c/9]` reports its size instead of enforcing the ceiling |
| `x86-minipc` | n/a (Debian prebuilt) | `./build x86-minipc` | GRUB A/B disk assembly ships; **not yet validated on hardware** — see `docs/X86-MINIPC-BRINGUP.md` |
| any board | any track | add `CERALIVE_DEBUG_IMAGE=1 CERALIVE_DEBUG_PASSWORD_HASH='<crypt(3) hash>'` | DEBUG variant — bench only, adds the development package delta and enables SSH by default; see "Production vs Debug Image Variants" below |

Bulk/dry-run forms cut across every cell: `./build --all`, `./build --only
<comma-list>`, and `DRY_RUN=1` in front of any of the above to resolve+fetch a
plan with no image written (see the executed transcript in
[`docs/DEVICE-BRINGUP.md`](docs/DEVICE-BRINGUP.md) §2).

### Local affected-test preflight [EXISTS]

Before pushing, run `python3 -I ci/affected-tests.py` to see likely registry
tests and why they match. It compares the merge base with `origin/master`
(`--base REV` overrides it) and includes staged, unstaged and untracked files.
`--head REV` explains a historical tree instead, without checking it out.

On a **trusted checkout** with the normal test dependencies installed, add
`--run` to stop at the first failure. Only the two RK3588 pin assertions,
the image and capsule Python cases through Bats, and the offline MPP shell
contract are eligible, and only when selected. They run serially at nice +10.
Other matches are advisory. Exit 2 means no selection, a lookup error, or
incomplete execution. Dynamic paths may be missed and shared helpers can
overselect. **Always keep the full gate.**

Check the selector with `python3 -I tests/affected_tests_test.py`. Add
`--replay` for the separate static PR #354 check (requires the original
bump, failed and fixed commits locally, not just the squash).

### Full test gate

`./run-tests --list` prints the full default file list without running it.
Hosted CI partitions that list across four isolated runners with
`CERALIVE_CI_SHARD=1` through `4`. Leave it unset locally. Add each new default
file to both `tests/registry.tsv` and `tests/ci-shards.tsv`.
See [shard checks and reruns](docs/agents/key-facts.md#hosted-test-shards-exists).

Hosted CI and the disposable kernel-release VM source `ci/provision-test-host.sh`
for Python requirements, pinned RAUC, D-Bus reload and bounded image pulls.
Only hosted CI uses four isolated checkouts. The release VM runs the full
suite once with all four real contracts required.
Both print `[shell k/N]` before each shell suite and the Bats test and file
totals for the current run or shard.

The complete hardware-free CI/test entrypoint is
`CERALIVE_RUN_REAL_AVAHI_CONTRACT=required
CERALIVE_RUN_REAL_RAUC_CONTRACT=required
CERALIVE_RUN_REAL_KERNEL_STAGE_CONTRACT=required
CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT=required ./run-tests`. It creates the
ignored, NON-PRODUCTION RAUC signing fixture on demand; production builds must
still provide `CERALIVE_RAUC_PKI_DIR` explicitly. The kernel-stage leg also needs
`CERALIVE_KERNEL_STAGE_ROOTFS`, a pre-exported native Debian rootfs; see
[`docs/kernel-staging.md`](docs/kernel-staging.md). The real-Avahi leg uses private
network namespaces and D-Bus sockets to prove simultaneous first boot and
late-network-merge reconciliation without touching the host publication.
The real RAUC GPT fixture settles udev metadata after formatting before reading
PARTLABELs, with a ten-second deadline. Failed commands and GPT service/client
logs are printed on failure; the default rootless transition tests cover the
metadata race and negative controls.

The Avahi harness keeps its small, private fixture under `/var/tmp` regardless
of `TMPDIR`: libdbus rejects socket paths longer than 99 bytes, so a long
checkout-relative scratch path can prevent the private bus from starting.
Disk-heavy suites still honor their own scratch configuration. See
[`Privileged contract prerequisites`](docs/host-support.md#privileged-contract-prerequisites).

All three default to `skip` so a developer machine is never mounted on
unexpectedly, and CI sets each to `required`. The first two decide whether their
suite runs at all. The third is narrower: it governs only the three
package-index probes in `tests/mkosi-package-staging.test.sh` that must run
`find` as a different, unprivileged UID (via `runuser` as real root, or
passwordless `sudo`). Those probes always run when that privilege IS available,
whichever value is set — `skip` only decides that a genuinely unavailable probe
reports `SKIP` instead of failing, while `required` makes its absence fatal. The
rest of that file needs no privilege and always runs, which is why it stays in
the always-run `default-shell` set rather than being reclassified `opt-in`.
When GNU parallel is available, Bats files run in parallel but cases within each
file stay serial; tests that share the build staging tree also use file locks so
CI concurrency cannot alter their assertions. The real-RAUC harness uses RAUC's
supported boot-slot override for its synthetic file-backed slots, so CI does not
depend on the runner's boot device. The CI Bats job builds RAUC 1.15.2 from the
image's pinned source, caches the install, and installs its CLI, systemd unit
and D-Bus activation/policy files instead of Ubuntu's older `rauc`/`rauc-service`
pair. It verifies the executable version and reloads the system bus policy
before the required real-RAUC contract; it does not substitute a session bus or
skip the service check. Standalone DRY_RUN build-plan jobs also
materialize the same ignored NON-PRODUCTION fixture before resolving, so they
do not depend on the Bats job's checkout.

The same PR unit-test job also runs `python3 ci/upstream-watch.py --self-test`.
It uses committed fixtures without network access or credentials; the live,
issue-only upstream reconciliation remains in its separate scheduled workflow.

The default suite includes `tests/workflow-security-contract.test.sh` [EXISTS].
It parses workflow YAML to reject unsafe triggers, pull-request jobs with
non-hosted runners, secrets, environments, reusable workflow calls or elevated
permissions, persisted checkout credentials, and mutable third-party action refs.
Only the named release workflows may select runners outside the hosted allowlist.
Set `WORKFLOWS_DIR` to a scratch workflow directory to exercise failure cases.

Production RAUC publication follows [`docs/RELEASE-PROCESS.md`](docs/RELEASE-PROCESS.md)
§5. Its low-level `ci/publish-immutable-r2-pair.sh` helper requires the
independently approved candidate SHA-256, snapshots both inputs privately, and
uses create-only writes with exact-byte retry recovery; it never deletes an
immutable release key.

The new OS-channel path uses `ci/publish-release.sh` through the approved
`publish-release.yml` dispatch. It splits a real xz flash transport and verity
bundle into 256 MiB immutable parts, publishes one index, then a dedicated
codeSigning-only CMS signature and channel manifest (JSON last). Signing and
existing-pointer reads require the leaf issuer to be exactly
`CN=CeraLive RAUC Intermediate CA,O=CeraLive` (production) or
`CN=CeraLive RAUC Bench Intermediate CA,O=CeraLive` (non-production bench),
not merely any intermediate or a root-direct leaf chaining to the keyring.
RK3588 releases also carry immutable `kernel.json` and `kernel.json.sig`, derived
from the candidate's package lock, not the publisher checkout. Publish and
promotion refuse a kernel below the maximum published kernel/OS floor. The
non-cancelling publisher job now uses the shared `ceralive-kernel-floor` group;
strict channel JSON fields are unchanged.
`publish`,
`promote`, `refresh`, `prune`, `--dry-run` and the 600 MiB `--selftest` are
separate modes. Current zstd candidates are decoded and re-encoded as xz;
earlier xz candidates are copied as-is. Both verify the original raw checksum.
`refresh` takes a single board and an observed serial plus quoted JSON ETag,
which CI rechecks before forwarding.
The upstream watcher's expiry issue supplies both inputs from the same HTTP
response, preserving the quoted R2 JSON ETag in its copyable refresh command;
review the signed pointer before dispatch and re-observe after any drift refusal.
The create-only recovery intent lets a retry
authenticate and finish an interrupted signature-first write by JSON ETag CAS;
the workflow exports its R2 credentials before the direct refresh pre-read.
Recovery [EXISTS] explicitly aborts on an invalid release index, whole-file
digest mismatch or signed-bundle compatible mismatch in both dry-run and real
mode. A trusted signature does not authorize a cross-channel replay: the signed
channel identity must match its object key before publish, promote, refresh or
prune can use it. Readers can still see a mismatched pair until recovery and
must fail closed. See the
runbook for the retention, RAUC-compatible identity (Orange's board ID differs
from its product slug), verified bundle/index, and pointer-only refresh gates;
existence of this publisher does not certify any candidate or authorize a
stable/beta release.

Publisher `--dry-run` is remote-read-only in every mode [EXISTS]. An authenticated
interrupted pointer produces `PLAN recover ...` and exits successfully without
repairing the pair or continuing publication; invalid pairs still fail closed.
See the release runbook's recovery section before retrying in real mode.

`tools/flash-download.sh` accepts a channel manifest only for the board's
resolver-derived RAUC compatible; a provided `--keyring` additionally requires
the dedicated manifest signer CN, one of those two exact intermediate issuer
DNs, Code Signing EKU and no E-mail Protection.
Without `--keyring` it is unauthenticated by design: SHA-256 alone is not a
release-identity check. Invalid pre-existing raw output is removed before a
`--decompress` attempt, including when that attempt fails.

For a new board with no installed OS, download the sealed `.raw.xz` candidate.
`ci/verify-and-flash-candidate.sh` verifies its adjacent `.raw.xz.sha256`,
decompresses it into a private sparse snapshot, verifies that snapshot against
`raw.sha256`, and hashes the exact sector range read back after flashing. Manual
`dd` users must verify the compressed sidecar and decompress first; see
[`docs/FIRST-BOOT.md`](docs/FIRST-BOOT.md) §1.

The completed Bookworm → Trixie/mainline transition used a RAUC-1.8-compatible
plain bundle, byte-identical compatible string and signing chain, with the deployed
U-Boot left outside the RAUC update. Both bench boards completed the production
Trixie/mainline/PipeWire OTA; the Orange Pi additionally completed the deliberate
failure and restoration arm. Verdict and evidence record:
[`docs/ota-bookworm-trixie-transition.md`](docs/ota-bookworm-trixie-transition.md).

## Custom Components

All custom components are distributed via .deb packages from our repository:

- **CeraUI**: Main streaming application UI
- **cerastream**: The streaming engine (Rust) — sole engine since 2026-06-11, when the legacy
  ceracoder encoder was retired after the generic boot-parity profile passed; RK3588
  hardware-gated profiles now track as cerastream hardware-validation work, while
  Jetson profiles are DEFERRED — not currently planned
- **srtla**: SRT Link Aggregation implementation
- **srt**: Custom SRT implementation

Repository location: `/etc/opt/ceraui/`

## Feature Add-Ons

Optional capabilities are delivered as signed per-board/per-OS sysext `.raw`
artifacts, served from `apt.ceralive.tv/R2` at path
`addons/{os_version}/{board}/{feature}.raw`. Each add-on:

- Extends `/usr` and `/opt` only (`SYSEXT_LEVEL=1`, plus the `VERSION_ID` from
  [`manifests/target-release.env`](manifests/target-release.env) — the kernel's merge key)
- Is GPG-signed with the add-on keyring from `cert-work/`
- Has a sha256 checksum verified by CeraUI before activation
- Is managed at runtime by the CeraUI add-on manager (install, enable, disable)

**The `{os_version}` axis is a RELEASE step, not a build step.** A build on the
current mapping stamps and names its artifact for `13` and plans the `addons/13/…`
key, but those objects do not exist in R2 until someone publishes them — and until
they do, a trixie device that enables an add-on 404s into the reconciler's
non-terminal `pending` phase. Publishing every add-on for the new OS line is a
checklist item, not an automatic consequence of the suite bump:
[`docs/addon-sysext-refresh.md`](docs/addon-sysext-refresh.md) → "The OS-version
axis, and the release step it creates".

Current validated add-ons:

| Add-on | Status | Notes |
|--------|--------|-------|
| `cog-display` (Cog + WPEWebKit display engine) | `[PARTIAL]` — trixie closure built and measured, render hardware-gated | `cog` 0.18.4-1+b1 + `libwpewebkit-2.0-1` 2.48.3-1; GPU stack is Panthor (kernel) + Mesa (userspace, carried in the `.raw`). See [`docs/cog-display-addon.md`](docs/cog-display-addon.md) |

Build a feature sysext:

```bash
lib/build-feature-sysext.sh \
  --descriptor manifests/addons/<id>.sysext.conf \
  --board rock-5b-plus \
  --out dist/
```

## Production vs Debug Image Variants

Every build is one of two variants, selected by a single environment flag:

```bash
./build rock-5b-plus                                    # PRODUCTION (default)

CERALIVE_DEBUG_IMAGE=1 \
CERALIVE_DEBUG_PASSWORD_HASH='<crypt(3) hash>' \
  ./build rock-5b-plus                                  # DEBUG (bench only)
```

**Production** is the shipped image: the runtime package set is
`manifests/packages/shared.list` plus the resolved `<family>.delta.list` and
nothing else, `ssh.service` is not enabled, and the `ceralive` account is
password-locked.

**Debug** is that same image plus `manifests/packages/development.delta.list` —
`python3`, `strace`, `tcpdump` and the fifteen `debug-toolset` diagnostics
(`alsa-utils`, `usbutils`, `pciutils`, `lsof`, `i2c-tools`, `can-utils`, `htop`,
`iotop`, `nethogs`, `vnstat`, `nano`, `iperf3`, `socat`, `netcat-openbsd`,
`pulseaudio`) — and keeps its existing access behaviour: the injected password
hash unlocks `ceralive`, `ssh.service` is enabled by default, and
`/etc/ceralive/debug-image` is baked as the marker. The flag is validated before
the package set is resolved, so a value other than `0`/`1`, a hash without the
flag, or the flag without a hash all abort the build.

The debug image is **bench only and is never published to apt or R2**. No release
or publish path sets the flag.

Both variants keep the same **field-diagnostics** route: the signed `debug-toolset`
sysext add-on, installed at runtime on an ordinary production image with no
reflash. The delta exists for the case the add-on cannot serve — debugging the
boot / first-boot window, before any network or add-on manager is up. The two sets
are deliberately identical so an operator does not have to know which route they
are on.

Adding a package to `development.delta.list` must not duplicate anything already
in `shared.list`, and any new code that reads `manifests/packages/*.delta.list`
must select its files through `lib/common.sh::runtime_pkg_list_files` — that
helper is what keeps the variant-keyed debug delta out of the production package
contract. Guards: `tests/package-contract.bats` §30.

## Build-Log Census

A build that exits 0 is not the same as a build that is clean. A real
`rock-5b-plus --variant edge` build emitted 26 distinct warning/error signatures
on its way to a successful `.raw` + `.raucb` — among them two mkosi deprecation
notices, three `GrowFileSystem=` keys systemd-repart silently ignored, an
`update-alternatives: error`, an initrd that quietly fell back to gzip, and eight
multi-GB cross-filesystem copies.

[`docs/build-log-census.md`](docs/build-log-census.md) freezes 34 signatures with
a baseline count, build stage, owner and a disposition — `FIXED` (removed; must
never reappear), `ACCEPTED` (external or inherent, allowed up to its baseline
count) or `BLOCKING`. 12 are FIXED, 22 ACCEPTED, 0 BLOCKING.

```bash
ci/check-build-log-census.py --expect-count 34 docs/build-log-census.md  # schema
ci/check-build-log.sh --self-test                                        # non-vacuity
ci/check-build-log.sh <build.log>                                        # the gate
ci/check-build-log.sh --census-report <build.log>                        # counts only
```

The lint rejects a `BLOCKING` signature, a `FIXED` regression, a signature in no
table at all, and an `ACCEPTED` signature that appears more often than its
baseline. There are no wildcard exceptions: every entry is compared with `==`
against a normalized line. It runs in `release-candidate-build.yml`, called by
`release.yml` at master, right after the production
candidate build, which is the only place a real production build log exists — the
PR gate is `DRY_RUN=1` and never executes the image layers.

Rows 27-34 are the result of auditing the anchor VOCABULARY rather than the
dispositions. Every line of a real 20,016-line Debian 13 build log matching
`-iE 'error|warn|fail|denied|permission|cannot|unable'` was classified: 220
matched, 142 were already anchored, and of the 93 that were not, 51 are substring
noise (`libgpg-error0`, `liberror-perl`, `net/core/failover.o`, a patch filename)
and 42 were real diagnostics the anchors could not see — the two builder-image
builds' own `update-alternatives`/`invoke-rc.d` output behind BuildKit's
`#<step> <elapsed> ` prefix, its Dockerfile-lint report, and the `runit:` and
`Running in chroot, …` service-suppression paths that sit beside the
`invoke-rc.d` denial the census already knew about. All eight are `ACCEPTED`; none
was a defect.

The keyword sweep is how the gaps were found and is **not** what the lint does.
It is strictly weaker in the other direction: 35 anchored lines in that same log
carry none of those keywords at all (`Ign:<N> …`, `invoke-rc.d: could not
determine current runlevel`, `dir not exist`).

## Image Size Gate

**Current RK3588 policy:** `armbian-firmware-full` replaces the trimmed package.
For image builds, the [BSP pin list](manifests/armbian-bsp-deb-versions.txt)
selects its exact version and the [content pin](manifests/armbian-firmware-content.json)
binds the archive bytes. Kernel-only builds take the version from the content
pin instead. Use [`ci/armbian-bsp-pin-diff.py`](docs/RELEASE-PROCESS.md#armbian-bsp-package-pin-promotion)
to review proposed replacements. Both RK3588 content
ceilings are **3.5 GB**; x86 remains **1.5 GB**. Each populated 4096 MiB RK3588 slot
must also retain **512 MiB available (`bavail`) bytes** and
`max(ceil(total_inodes/10),20000)` free inodes. Assembly and preflash enforce the
same assertion. Bluetooth roots survive the consumer-based prune, with exactly
two reviewed future-hardware static-firmware gaps. See
[`Full firmware and populated-slot safety`](docs/bluetooth-firmware-closure.md)
for the check commands, exceptions and validation boundary. The 2026-09-15 Rock
RGA candidate completed a full image build and boot with this firmware closure;
new-adapter validation is separate and is not implied by that result.

The current baselines come from independently verified production rootfs
measurements on 2026-12-11 with kernel `7.2.0-ceralive9`: ROCK 5B+
**2,173,245,440 B**, Orange Pi 5+ **2,171,883,520 B**. Both passed the unchanged
3.5 GB absolute gate. Neither is a signed candidate or hardware qualification.
See the artifacts, hashes and populated-slot results in
[`docs/size-notes.md` §4](docs/size-notes.md#4-relative-size-regression-tracking-task-6).

Every real build runs `lib/measure-size.sh` as the orchestrator's `[6c/9]` stage,
between the normalized-tar emit and the parity check. If the rootfs content's
apparent size exceeds its **per-board ceiling** the build fails there, so no `.raw` and no `.raucb`
are produced. A `DRY_RUN=1` plan-only run never reaches it, and an
`INSTALL_BOOT_BSP=0` parity build skips it with a warning (a kernel-less rootfs is
not the shipped image). It is not architecture-gated — every shipped board carries a
real ceiling. See [`docs/size-notes.md`](docs/size-notes.md) for the wiring
 (§10) and the levers applied (locale strip, final-layer doc prune, firmware audit, Mesa
software-GL prune).

### Historical slim-package measurements (retired RK3588 1.5 GB placeholder)

Both RK3588 boards were under the old ceiling: `rock-5b-plus` 1,412,259,840 B and
`orange-pi-5-plus` 1,418,792,960 B. The largest single lever is the Mesa
software-GL prune — `libgl1-mesa-dri` drags Mesa's Gallium megadriver, LLVM's JIT
and the Z3 solver into the image for a rasterizer no base-image component ever
asks for. On the vendor track the Mali blob additionally wins the EGL/GLES/GBM
lookup, so none of it is even reachable; on the mainline `edge` track the blob is
gone and Mesa *is* reachable, but the conclusion is unchanged because nothing in
the base image instantiates a GL element on either track. The metapackage stays
installed (removing it would cascade into the GStreamer plugins cerastream needs);
only its 185.3 MB of payload is stripped.

The one component that does want GL — the optional, inert-by-default Cog kiosk
add-on — therefore carries its own copy of exactly those four pruned globs inside
its own `.raw`, so the base image is byte-unchanged and the size gate is
untouched. Under the retired 1.5 GB RK3588 policy, un-pruning on the mainline
path was measured and rejected: +185 MB would have put that historical `edge`
image near 1.62 GB. The current RK3588 ceiling is 3.5 GB.

Those prune globs are **version-wildcarded on purpose**. The trixie migration
found that the previous version-pinned ones matched almost nothing — Debian moved
to LLVM 19 (`libLLVM.so.19.1`) and Mesa 25 moved the Gallium megadriver into a
separate `mesa-libgallium` package — and a prune that matches nothing does not
fail, it just silently ships ~158 MB and blows the size gate. See
[`docs/trixie-package-resolution.md`](docs/trixie-package-resolution.md).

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

**`ARMBIAN_SUITE` is a separate knob and must stay one.** It selects the Armbian
archive the kernel/DTB/U-Boot/firmware `.deb`s come from, which Armbian versions
on its own schedule; deriving it from `RELEASE` would repoint the boot stack at a
suite that may not carry the RK35xx vendor BSP at all.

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
[`docs/RELEASE-PROCESS.md`](docs/RELEASE-PROCESS.md) §4.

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
- The baseline is seeded with the reviewed Armbian 26.5.1 kernel package version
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
[`First-party pin currency`](docs/first-party-pin-currency.md).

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
[December 21 pin receipt](docs/first-party-pin-currency.md#srtla-pin-receipt-2026-12-21).
The RK3588 plugin pin is `1.14.4+ceralive.8`. Its `rgaconvert` fit mode can
preserve the input aspect ratio by adding black bars. The platform layer
fetches the release URL and verifies its SHA-256. The commented rollback rows
in `manifests/rk3588-userspace-deb-versions.txt` retain `.7` as the first
choice and the original Radxa build as the second.
Exact serving proof for the older `.6` plugin and `2026.9.4` engine pins:
[`Media pin receipt`](docs/first-party-pin-currency.md#media-pin-serving-receipt--2026-09-16).
These are package-pin updates, not a claim that a new device image has been
built, flashed or hardware-qualified.

CeraUI is pinned to stable release v2026.12.2 (tag commit `1881ba7`) using its exact
per-architecture Debian versions, `2026.12.2-20261218T225550.1881ba7` (amd64) and
`2026.12.2-20261218T225431.1881ba7` (arm64). The
[CeraUI pin receipt](docs/first-party-pin-currency.md#ceraui-pin-receipt-2026-12-18)
compares the release assets with the stable APT publisher records.
This pin update does not build or qualify an image, or authorize an OS release.
Full override-free image boot, amd64 hardware and media
qualification remain separate gates;
the documented early-import SIGUSR1 residual
window is unchanged.

All three verified fetch families — the Armbian BSP, the RK3588 HW-accel userspace
pins, and the first-party packages from `apt.ceralive.tv` — share a persistent
content-addressed cache at `mkosi/.staging/.debcache/`, keyed on
`<package>_<version>_<arch>.deb`. A second real fetch of the same plan performs
**zero `.deb` payload downloads**.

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
whose whole job is to be fresh. Index metadata is therefore still fetched on every
run, and the "zero downloads" claim is about payloads only.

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

## Builder-Image apt Cache, Kernel-Source Mirror and the Optional apt Proxy

The `.deb` cache above covers the packages that go *into the image*. Three more
caches cover what the build itself downloads: the builder images' own apt
transactions, the pinned kernel source tree, and — optionally — everything, via a
local proxy.

### BuildKit apt cache mounts

`ci/Dockerfile` and `ci/Dockerfile.kernel` mount BuildKit caches over
`/var/cache/apt` and `/var/lib/apt/lists` (both `sharing=locked`, because
`lib/build-all.sh` builds boards concurrently). A rebuild that genuinely
re-executes the apt layer downloads no packages at all:

| ci/Dockerfile apt layer | cold | layer cache pruned, cache mounts kept |
|---|---|---|
| apt reports | `Need to get 129 MB of archives` | `Need to get 0 B/129 MB of archives` |
| package `Get:` lines | 114 | **0** |
| index | 3 × `Get:` | 3 × `Hit:` |

`ci/Dockerfile.kernel` behaves the same (`136 MB/184 MB` → `0 B/184 MB`), and
because both files mount the same cache they share it — the kernel builder's
first cold build already found 48 MB of its closure present.

Two things make that work and are easy to undo by accident, so both are pinned by
`tests/build-cache-overhaul.bats`:

- **`docker-clean` is moved aside for the transaction and moved back.** Every
  Debian image ships `/etc/apt/apt.conf.d/docker-clean`, whose `DPkg::Post-Invoke`
  deletes `/var/cache/apt/archives/*.deb` at the end of the very `apt-get` that
  filled the mount. Left in place, the cache is populated and then emptied on
  every build and the hit rate is permanently zero. Restoring it afterwards keeps
  the finished builder image's `/etc/apt` byte-identical to its base's.
- **No apt layer may end in `rm -rf /var/lib/apt/lists/*`.** Under a cache mount
  that path *is* the cache. The size argument for the cleanup does not survive
  either: a cache-mounted directory contributes nothing to the image layer.

`RUN --mount` needs BuildKit, and the legacy `docker build` builder does not
ignore the flag — it refuses to parse the Dockerfile. So `lib/common.sh`'s
`container_image_build` is the one entry point both builder-image build sites go
through on authorized builders: it sets `DOCKER_BUILDKIT=1` and requires Docker
23 or newer when building an image with cache mounts.

> **Measuring cache reuse:** On a disposable authorized builder, invalidate only
> the layer cache, not the cache mounts, so the apt layer re-executes against a
> warm mount. For workstation use, see the [system engine policy](docs/host-support.md#local-container-engine).

### Persistent kernel-source mirror

Every build fetched the whole pinned kernel tree again. `mkosi/cache/kernel-src.git`
is an optional bare mirror; when it holds the pinned commit the in-container
checkout becomes a local `git clone --shared` with **no network at all**, and the
mirror is only fetched when the pin actually moves.

```bash
CERALIVE_KERNEL_SRC_MIRROR=1 ./build rock-5b-plus     # create it (once), then use it
./build rock-5b-plus                                  # `auto`: uses it because it exists
CERALIVE_KERNEL_SRC_MIRROR=0 ./build rock-5b-plus     # off
```

`auto` is the default and it never *creates* a mirror, because the payoff is
strictly for a host that builds repeatedly: `mkosi/cache` is on the CI cleanup
allowlist, so an ephemeral runner would pay a full mirror clone per job and never
read it back. Opting a long-lived builder in is one env var, once.

The mirror is fetched under a **per-mirror `flock`** and then mounted read-only
into the builder. That lock is a correctness fix rather than a speedup: boards
build concurrently and all resolve the same kernel pin, so two unlocked
`git fetch`es write one object store and leave it corrupt. `gc.auto` is disabled
on the mirror for the other half of the same problem — an automatic gc is the one
operation that would delete objects a concurrent reader is using. A mirror that
does not carry the pin is a cache **miss**, never a different build: the checkout
falls back to the network and the `HEAD == commit` assertion still runs. Contract:
`tests/kernel-src-mirror.test.sh`, which builds a mirror, destroys the upstream,
and requires the checkout to succeed anyway — plus the inverse leg requiring the
same checkout without the mirror to fail.

The patch series and the kernel config deliberately get **no** mirror; they are
small and must stay fresh.

### mkosi cache privilege domains

A containerized build runs mkosi as uid 0; a `--native` build runs it as the
invoking user. mkosi 26 refuses to reuse a cache tree it does not own and, under
`--force`, deletes it — so alternating the two on one checkout used to throw away
the whole base layer every time, silently. Each domain now has its own leaf:

```
mkosi/cache/<board>/container
mkosi/cache/<board>/native
```

Both live under the same per-board root CI saves and restores, so nothing about
the release cache changes. `MKOSI_NATIVE` alone selects the domain; the
container path runs mkosi as uid 0. The existing
ownership assertion stays, because separate leaves make a collision unlikely but
not impossible (a `sudo ./build --native` still owns the native leaf as root).

### Default local apt proxy (apt-cacher-ng)

```bash
./dev-cache up                     # digest-pinned, persistent named volume
./dev-cache status                 # check the local report endpoint
DRY_RUN=1 ./build rock-5b-plus    # prints selected cache or direct path
./build rock-5b-plus
./dev-cache down                   # keeps the volume for the next build
```

When `CERALIVE_APT_PROXY` is **unset**, the build probes
`http://127.0.0.1:3142/acng-report.html` with a one-second deadline. A responding
cache is used for host APT fetches and both builder Dockerfiles; an unavailable
cache falls back to direct APT and logs that choice. Docker containers reach the
host cache via the host gateway (not their own loopback). Use
`CERALIVE_APT_PROXY=off ./build …` to opt out, or set an explicit HTTP URL such as
`http://cache.lan:3142` for a shared runner cache. The Compose service publishes
port 3142: restrict access to trusted build hosts at the runner firewall.

**Only Debian archive downloads inside the build are remapped.** The runtime
postinstall points every apt call in that layer at a temporary `HTTPS///` copy
of the Debian source (through an exported `APT_CONFIG`, never a file under
`/etc/apt`), so apt-cacher-ng fetches and caches upstream over TLS; the copy is
removed when the layer exits. The device's installed `debian.sources`
stays byte-identical (HTTPS and `Signed-By`), and the first-party
`apt.ceralive.tv` mTLS source is never routed through the cache: apt's https
method would otherwise inherit the http proxy, so every proxied apt call also
carries `Acquire::https::Proxy=DIRECT`. The cache's
CONNECT allowlist names only `apt.ceralive.tv:443`, for explicit clients that
need a tunnel; it does not make this build use one. No apt signature, expiry,
or TLS verification setting changes. See [runner setup](docs/host-support.md#persistent-debian-apt-cache-on-build-hosts).

**The cache cannot weaken verification.** Every fetch family here verifies *after*
acquisition — `gpgv` over `InRelease`, then the SHA-256 that signed plaintext
declares, or a committed pin's hash. Bytes from a proxy are checked against exactly
the same expectations as bytes from the origin, so a proxy that served something
else fails the build instead of poisoning it. No proxy option touches apt's
authentication settings, and `tests/apt-lib.test.sh` asserts that in both
directions.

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
| `CERALIVE_KERNEL_BUILD_JOBS_FORCE` | `0` | `1` restores the unconditional override, including upward. Any other value is refused rather than read as "off" |
| `JOBS` | `min(nproc, 4)` | the multi-board runner's cap. Unchanged, and keeps absolute precedence |
| `CERALIVE_BUILD_BOARD_JOBS` | unset | the explicit raise knob for that cap. A positive integer (fatal otherwise), clamped to what memory feeds at 4 GiB per concurrent board |
| `FETCH_JOBS` | `min(cpus, 8)` | fetch concurrency, **was a flat 4**. A verified fetch is IO-bound and wants more width than a compile; the cap of 8 is where the archive starts rate-limiting |
| `CERALIVE_RESOURCE_MEMINFO_FILE` | `/proc/meminfo` | fixture hook |
| `CERALIVE_RESOURCE_CGROUP_ROOT` | `/sys/fs/cgroup` | fixture hook |
| `CERALIVE_RESOURCE_CGROUP_PROC_FILE` | `/proc/self/cgroup` | fixture hook |
| `CERALIVE_RESOURCE_MEM_SAFETY_MARGIN_KIB` | 256 MiB | subtracted from the **cgroup** headroom only — `MemAvailable` is already a conservative estimate, while `memory.max − memory.current` is a hard wall |

Every derivation logs the number **and the constraint that produced it**, so an
operator never has to reverse-engineer an unexplained `-j`. Contract:
`tests/build-parallelism.test.sh`.

## Kernel Freeze — the boot stack updates via RAUC only

The kernel, device tree, board U-Boot and firmware packages change **only** when a
full-image RAUC bundle writes a new rootfs slot. They are never changed by `apt` on
the running device, because `docs/partition-contract.md` rule 3 puts kernel/DTB/initrd
*inside* each slot — an in-place apt upgrade would rewrite `/boot` in the running slot
and leave the rollback target a slot nobody tested.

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
(`linux-u-boot-rock-5b-plus-vendor` / `linux-u-boot-orangepi5-plus-vendor`) is covered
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
[`docs/kernel-freeze-contract.md`](docs/kernel-freeze-contract.md).

## Firewall-mark classifier — now in-tree

The uplink shaper needs `NET_CLS_FW`, the `tc filter … handle <fwmark> fw
classid` classifier that maps the skb mark nftables sets onto a qdisc class.

The production kernel is built from source with `CONFIG_NET_CLS_FW=y`
([`manifests/kernel/rk3588-edge.fragment`](manifests/kernel/rk3588-edge.fragment),
pinned in `manifests/kernel/required-symbols.list`), so the classifier is
built into the kernel image — no module to load, no `modules-load.d` entry, no
vermagic to match.

It used to be an out-of-tree module. The prebuilt Armbian vendor kernel omitted
the symbol entirely, so the image carried `ceralive-cls-fw`, a separately built
ABI-matched `cls_fw.ko`. That package, its pins, its builder image and the whole
`kernel_extension_packages` mechanism are **retired**;
`tests/packaging-hygiene.bats` fails the build if any half reappears. The vendor
kernel track itself is retired too, so there is no longer any kernel this
pipeline builds that lacks the classifier. History and the remaining
hardware-gated traffic check are in
[`docs/notes/sharing-kernel-capability.md`](docs/notes/sharing-kernel-capability.md).

## Uplink Sharing — carrier, packages and network posture

The device can share its bonded internet with hotspot and LAN clients. CeraUI is
the decider: its backend renders a complete desired-state nftables ruleset to
`/run/ceralive/share.nft` and drives `tc` for the egress shaper. This repo ships
the parts that make those decisions land on a real board.

`ceralive-share.service` is the **carrier**: a `Type=oneshot` +
`RemainAfterExit=yes` unit whose two ordered `ExecStart=` lines validate the
ruleset (`nft -c -f`) and then apply it (`nft -f`). They are two lines rather than
one because systemd is not a shell — an `&&` between them would be passed to `nft`
as an argument. `ExecReload=` repeats exactly those two steps, so an ordinary
reweight is delivered as `systemctl reload` and never as a restart, which would
run the teardown first and open a window with client traffic unsteered.
`ExecStop=` runs a committed teardown script that deletes only the
`inet ceralive_share` table, removes only our own `ip rule` band, drops only the
shaper's reserved root qdisc, and restores `ip_forward` **only from a value it
observed** — an unconditional zero there would cut every NetworkManager
shared-mode client off the internet the moment sharing stopped.

The unit is deliberately **not enabled** and carries no `[Install]` section: the
ruleset lives on tmpfs and is authored at runtime, so there is nothing to apply at
boot, and an `[Install]` section would be picked up by systemd's first-boot
`preset-all` on every freshly flashed board.

Two packages back it. `nftables` was already present for the LAN-ingest firewall
and now has a second, independent consumer using a separate table.
`conntrack-tools` is new and is not optional: a hard-DOWN uplink needs a
**mark-scoped** `conntrack -D` to release the flows pinned to it, and `nft`
removes rules, never conntrack state.

NetworkManager is pinned to `firewall-backend=nftables` — not `none`, so NM's own
shared-mode NAT stays as a working floor beneath the per-uplink masquerade even
when the steering layer is degraded.

`ip_forward` is never baked into the image. It is toggled at runtime, only on
client-zone transitions. That is a deliberate posture: the image already runs a
loose reverse-path filter (`rp_filter = 2`) so multi-WAN modem return traffic is
not dropped, and loose RPF on a box that *can* forward is a different security
posture from loose RPF on one that never does — so forwarding stays off unless an
operator turns sharing on.

When Ethernet and Wi-Fi share a subnet, `60-ceralive-arp.conf` keeps Wi-Fi
from answering ARP for the wired address. Outgoing ARP requests prefer an
address on the sending interface. This keeps peers from associating the wired
dashboard address with the Wi-Fi MAC. The policy also covers late USB links.

Which queueing disciplines and netfilter objects each kernel track actually
carries is measured, not assumed:
[`docs/notes/sharing-qdisc-matrix.md`](docs/notes/sharing-qdisc-matrix.md). The
production `edge` fragment declares the whole closure — `sch_cake`, `sch_htb`,
`sch_fq_codel`, `sch_prio` and `NET_CLS_FW` — in-tree. That note also retains, as
a clearly-marked historical section, the same measurement taken on the retired
vendor kernel: it had the four qdiscs as modules and no `NET_CLS_FW`, which is
what the out-of-tree `ceralive-cls-fw` package described above existed for.

Everything CI asserts here is static — package presence, config text, kernel
symbol declarations and unit-file content — because this repo's CI has no
privileged network namespace. On-device apply/reload/teardown is a labelled
hardware gate ([`docs/DEFERRED.md`](docs/DEFERRED.md) item 11).

## Update Paths — unified orchestrator, image qualification [PARTIAL]

The pinned stable CeraUI v2026.12.2 drives both APT package updates and RAUC OS
updates on capability-bearing images. OS discovery uses signed channel manifests
at `images.ceralive.tv/channels/<channel>/<board>.json`; the signed metadata
selects the immutable release bytes, not a guessed bundle URL. Legacy images
without the required capabilities keep their restricted package-update path.

On boot, Settings > Device Versions gets the CeraUI revision and version from the
booted slot when its saved stamps match the installed package. After an APT
upgrade or a partial capture, migration checks each remaining regular stamp
against the installed package's checksums. Without usable checksums an old
stamp can remain. See the [partition contract](docs/partition-contract.md).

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
**verity** URL and holds `/run/lock/ceralive-update.lock` through install. A remote
**plain** bundle is still rejected by RAUC streaming. Both new OS and cert-rotation
bundles are verity; historical plain bundles remain permitted locally during the
transition (no `bundle-formats=-plain` exclusion yet). Installation stages an inactive slot;
it does not make it the next boot slot. Activation at clean idle shutdown and the
scheduled/automatic trigger belong to CeraUI's capability-gated orchestrator, not this
manual recovery script. Do not reboot expecting a staged slot to boot automatically.

`/usr/lib/ceralive/update-capabilities.json` is generated from the actual
`ceralive-ota` and `_apt` UIDs and, only after the complete 990/-1 origin pin
passes the independent authority check, advertises all eight schema-1 update features:
RAUC verity streaming, deferred activation, slot sync, origin protection,
all-package APT, reprune hook, APT credentials and UID-range transport.
Origin protection selects our first-party package names from `apt.ceralive.tv`
at priority 990 and rejects same-name Debian candidates at -1; permitted Debian
updates remain actionable outside the held image-only set. The lagged
`ceralive-slot-sync` mirror restores the other slot from a health-confirmed
running slot, including after rollback. Only the healthcheck may confirm the
booted slot; slot-sync may mark only the verified mirrored other slot good.
Both roots must complete `dpkg --verify` and report identical findings after
pruning. Only stdout supplies findings. A failed library load, a missing
mirror function or a failed mirror stops both transactions before mark-good.

The [kernel stager](docs/kernel-staging.md) [PARTIAL: host contract, not board
qualification] prepares a new kernel only in the other slot. It requires the
`kernel-apt-stage` capability and CeraUI's parent flock, leaves the running slot
unchanged, and keeps the target out of boot order even after verification.
Only activation lists a kernel trial. A switch requires fallback attempts.
Both writers invalidate the target before repair or copy. A refused trial
leaves the list without spending the running system's retries.
Capability emission and activation reconciliation are separate
release gates; this helper alone does not enable kernel updates.
The [activation lifecycle](docs/ota-activation.md#local-kernel-activation-and-recovery-partial)
now reconciles kernel boot identity, outcomes and quarantine before health
confirmation, and retires overlays on verified mirror or full OS install.
Kernel and health records share validation. Activation and health confirmation
use the same lock, so a healthcheck cannot mistake a live switch for a crash.
Kernel writers check the running release and installed version when a confirmed
overlay exists. They recheck the records before granting eligibility. Recovery
from a trial cannot revoke the fallback. An interrupted switch can resume from
`armed`. An older arm does not override a disarmed overlay or a completed
quarantine. Health can settle an older switch on an already confirmed OS.
On RK3588, the boot order identifies an OS selection interrupted before RAUC
saved its activation time. Even if activation reports an error, the next restart
can try the new slot with the old slot as fallback. See [limits](docs/ota-activation.md#limits).
Host crash-boundary tests cover these helpers; images that carry the stager and pin a
CeraUI payload at or above the default minimum `2026.10.1` advertise `kernel-apt-stage`.
Images that carry it (`2026.10.102`, then `2026.11.1`) are published to the beta channel only; no OS image is on stable. Kernels are published to the stable APT channel only: the kernel-only path was bench-drilled on both boards with `7.2.0-ceralive3` (2026-11-02, which reached only the beta APT) and `7.2.0-ceralive4` (2026-11-03), and `7.2.0-ceralive4` is on the stable APT.
The source pin `7.2.0-ceralive10` excludes desktop GPU, datacenter NIC and Intel IPU drivers,
retaining nftables reject and the Rock 5B+ sink-first Type-C default. Its drill and publication remain pending.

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
of the guard alongside the encoder and receiver. Proof: `run-tests`
section 16.

## Offline-First Boot Readiness

The image treats “no uplink yet” as a normal appliance state, not a failed boot.
`NetworkManager-wait-online.service` is permanently masked alongside the
systemd-networkd stack, `systemd-machine-id-commit.service`, standalone
`dnsmasq.service`, and `chrony-wait.service` — seven masks total. A mask is
required because both NetworkManager and networkd expose `Also=` resurrection
paths that first-boot presets can re-enable after an ordinary disable.

First-party units order after `NetworkManager.service`, never
`network-online.target`. With no publishable LAN address the hostname allocator
persists a provisional deterministic identity and exits successfully; its timer
claims the same candidate when a link appears. An unreachable hawkBit enrollment
endpoint likewise returns success, leaves a mode-0600 pending marker, and retries
every 30 seconds without putting the system into `degraded`.

The hostname reconcile and Rock USB-C recheck timers filter routine info
messages. Decisions and failures remain visible. If Avahi keeps registering
for 300 seconds, reconciliation logs one warning and a notice when the
deferral ends. If uptime is unavailable before the warning, it logs one
notice and starts timing when the clock returns.

The x86 QEMU acceptance engine requires `systemctl is-system-running` to equal
`running`; a synthetic `degraded` transcript must fail. Follow-up unit ordering in
the sibling repos is recorded, not edited here: cerastream expects
`After=NetworkManager.service srtla-send.service` and
`Wants=NetworkManager.service`; CeraUI's add-on reconciler expects
`After=ceralive.service NetworkManager.service` and
`Wants=NetworkManager.service`.

Boot speed is governed by a matched-cold-boot budget rather than an estimated
source-level target. `ci/check-boot-budget.sh` requires at least three samples
with the artifact, slot, peripherals, and uplink state held constant, reports
median + range, and blocks an over-budget userspace median. Board thresholds are
intentionally unset until privileged measurements on both RK3588 boards supply
their basis. The QEMU transcript timing check is only an auxiliary parser guard,
not an RK3588 measurement. See [`docs/boot-performance.md`](docs/boot-performance.md).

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

The fix is a commit to the rootfs file rather than a mount, because the board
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
See [limits and hardware checks](docs/agents/key-facts.md#rock-camera-recovery).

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
## Fan Curve

The RK3588 package thermal zone ships from the device tree with its first `active`
trip at 55 °C (plus a second at 65 °C and a `critical` trip at 115 °C), while the
board idles at 46-52 °C. The fan is therefore silent through the entire normal
operating range and only becomes audible once heat has already built up. The
`pwm-fan` cooling device itself is healthy — its `cooling-levels` range reliably
spins the fan — it is simply never asked to run.

`ceralive-fan-curve.service` (a boot oneshot) lowers exactly one value: the
temperature of the **first `active` trip** in the thermal zone bound to the
`pwm-fan` cooling device, from 55 °C to **45 °C**. The threshold is one named,
documented constant (`CERALIVE_FAN_TRIP_MILLIC`), clamped to a 20-90 °C band.

It never writes `thermal_zone*/mode` (that would also disable the 115 °C critical
trip), never writes `cur_state` or the hwmon PWM node, never touches any non-`active`
trip, and runs no monitoring loop. The kernel's `step_wise` governor keeps doing all
of the actual fan control.

Discovery is fully generic — it matches `cooling_device*/type == pwm-fan`, resolves
each zone's `cdevN` symlinks to find the binding zone, and walks trip points in
numeric order. No zone or cooling-device index is hardcoded, because both are
registration-order artefacts that differ per board and per kernel tree. A board with
no such device (x86-minipc) logs one informational line and exits 0.

## Fan Kick-Start

The fan curve above fixed *when* the fan is asked to spin. This fixes the fact that
the state it is asked *into* cannot start it from a dead stop. On an Orange Pi 5 Plus
the `pwm-fan` cooling device declares `cooling-levels = <0 70 75 80 100>` out of 255,
so the first active state is only **~27.5 % duty** — enough to keep a turning rotor
turning, not enough to break static friction on a stopped one. The fan sits energised
and stalled until someone nudges it by hand, which is exactly the long-standing
operator complaint that the fan "gets stuck and needs a push".

`ceralive-fan-kickstart.service` watches the cooling device's own `cur_state` and, on
a **0 → nonzero transition only**, drives it to that device's `max_state` for a
bounded ~1 s before writing the governor's commanded state straight back. It is
upstream Linux's own answer to this problem — `fan-stop-to-start-percent` /
`fan-stop-to-start-us` in `pwm-fan.c` — ported to userspace because those device-tree
properties postdate both v6.1 and v6.6 and so do not exist in this board's kernel.

**The restore write is mandatory, not cosmetic.** On this kernel a userspace
`cur_state` write is *sticky*: the sysfs store never clears the cooling device's
`updated` flag, the thermal core's re-assert path short-circuits while that flag is
set, and `step_wise` clears it only when its computed target changes. "Kick and let
the governor's next poll correct it" would therefore leave the fan at full speed for
as long as the temperature stayed inside one trip band. Writing the governor's own
state back is what makes the full-PWM period equal to the timer instead.

Unlike every other unit in this family it is **resident**, not a boot oneshot, because
the fan returns to state 0 and re-enters an active state many times over a device's
uptime and each re-entry is a fresh dead start. It never fires on `nonzero → nonzero`
or on `anything → 0`, never writes the hwmon PWM nodes, `thermal_zone*/mode` or any
trip point, and takes its kick value from the discovered device's own `max_state` —
never a hardcoded index and never a hand-invented "100 %". A board with no `pwm-fan`,
or one whose only active state is already `max_state` (nothing to kick above), logs
one informational line and exits 0.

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
tree. A board with no LEDs, one LED, or more than two logs one informational line
and exits 0.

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

## Audio — system-mode PipeWire (and why BlueALSA is gone)

The device shares ONE capture card between the always-on audio meter and the live
program-audio leg. ALSA hands out exactly one capture handle per card, so the
streaming engine has to arbitrate the two with an ownership lease. PipeWire
multiplexes the device instead, so both hold it at the same time — which is the
whole reason the image now ships it. The decision, its compatibility contract and
its rollback hatch are cerastream's
[`ADR-0010`](https://github.com/CERALIVE/cerastream/blob/main/docs/adr/ADR-0010-pipewire-capture.md);
this repository supplies the runtime.

Capture clocking belongs to the engine: cerastream sets
`node.group = pipewire.dummy` on every PipeWire capture stream, including the meter,
through `pipewiresrc` stream properties (ADR-0010). The image keeps the graph at
48000 Hz and uses the packaged `Dummy-Driver`; its two configuration fragments
create no objects and set no clock, driver or resampler overrides.
`tests/runtime-services.bats` guards that boundary and checks the packaged driver's
group when a built rootfs is present. The HDMI-RX profile rule selects a profile
independently of capture clocking.

The image installs trixie's own `pipewire` 1.4.2-1, `wireplumber` **0.5.8-2**,
`pipewire-alsa`, `gstreamer1.0-pipewire` (the `pipewiresrc` the engine builds its
capture source from) and `libspa-0.2-bluetooth`.

**Debian ships no system unit for any of it** — `pipewire` and `wireplumber` carry
`/usr/lib/systemd/user/*` and nothing else — and this board has no login session, no
seat and no `XDG_RUNTIME_DIR`. So the system instances are first-party artifacts in
`mkosi/runtime/pipewire/`, installed and enabled by
`postinst-lib.sh::setup_pipewire_system_mode`:

- a **dedicated non-root `pipewire` system user** (the Debian postinst creates only
  the matching group), reaching `/dev/snd` through `SupplementaryGroups=audio` rather
  than any capability. The build FAILS if that user ever resolves to uid 0.
- a socket at a fixed **`/run/pipewire/pipewire-0`**, in a `0750` directory declared
  once in `tmpfiles.d`, with `SocketMode=0660` and group `pipewire`. The root-run
  `cerastream.service` is admitted by construction; nothing else unprivileged on the
  board can reach the graph.
- **real-time scheduling without rtkit**, granted by the units' own `LimitRTPRIO=88`
  / `LimitRTTIME=200000` / `LimitMEMLOCK=infinity` / `LimitNICE=-11`. Note that the
  packaged `/etc/security/limits.d/25-pw-rlimits.conf` grants the same values through
  pam_limits and is **inert for a systemd service** — those unit directives are what
  actually apply.
- **no network or zeroconf modules**, enforced structurally as well as by omission:
  `RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_BLUETOOTH` plus `IPAddressDeny=any`
  mean such a module could not open a socket even if a future config loaded one.
  `AF_BLUETOOTH` is required, not optional — the BlueZ backend's SCO/A2DP transports
  are `PF_BLUETOOTH` sockets.
- a **headless WirePlumber profile** that disables the session bus, logind seat
  monitoring, device reservation and the portal permission store, on upstream's own
  advice for system-wide deployments. The ALSA and BlueZ device monitors stay on.
- the packaged **user units masked**, so exactly one PipeWire exists on the box.

**`bluez-alsa-utils` and `libasound2-plugin-bluez` were removed in the same
release**, and that pairing is mandatory rather than tidy: BlueZ permits exactly one
service to provide a given Bluetooth audio profile, so the two managers are mutually
exclusive by construction, and ADR-0010 states there is no supported "both installed,
one disabled" arrangement — a masked unit is one `apt` upgrade away from unmasking
itself. `bluez` stays; the adapter still needs `bluetoothd`. `pulseaudio` also left
the debug package delta, because `pipewire-alsa` declares `Conflicts: pulseaudio` and
the runtime layer installs both lists in one transaction.

Measured cost: **+20.9 MiB net** (18 packages added, 2 removed) — see
[`docs/size-notes.md`](docs/size-notes.md) §15.

**The HDMI-RX card's profile rule names `input:stereo-fallback` and nothing else.**
WirePlumber picks that profile deterministically whenever the card enumerated one,
which is the case on any board probed with HDMI audio present. When the card was
probed with no signal at all, ACP can describe no input profile, the card parks at
`off`, and `hw:CARD=HDMIIN` is absent from the engine's device list until the card
is re-enumerated. The image installs the root-owned, mode-0755 helper
`/usr/libexec/ceralive/ceralive-audio-reprobe` for the engine to request this when
the operator selects a kernel card with no PipeWire node. It accepts only an exact
ALSA card id, sends remove, add and then change for that card, and limits attempts
to one per card per 30 seconds, including failures. The change is required: udev
marks a card `SOUND_INITIALIZED` only on a change event, and PipeWire skips a card
without it, so remove and add alone take the card out of PipeWire until its next
change event, normally the next boot. Each udev command has a one-second limit.
The engine must still observe a usable node; helper success alone proves no audio.
Host tests cover the helper and installation; boot-without-signal recovery on a
physical receiver remains unqualified. The `pro-audio` floor that
used to cover that case is removed: it published a capture node whose PCM cannot
start without a signal (`set_hw_params: Link has been severed`), and the engine's
always-on meter then leaked one PipeWire capture pipeline every 30 s against it —
measured +15.6 fds/min idle on a Rock 5B+, exhausting the engine's 1024-descriptor
limit and SIGABRT-ing it after about 66 minutes. The conditions for restoring it are
written down in `docs/agents/key-facts.md` and in the config file itself.

**Hardware validation passed on the released stack.** Todo 31 passed on the exact
Trixie/mainline/PipeWire image, and the release chain shipped cerastream v2026.8.4
and ceralive-device v2026.8.8. Both bench boards OTA-booted that image healthy; the
Orange Pi also completed the deliberate-failure fallback and restoration drill.
The engine now defaults to `[audio] backend = "pipewire"`; `[audio] backend =
"alsa"` remains the documented one-release rollback hatch. Bluetooth B4 hardware
validation remains independently hardware-gated and is not implied by this result.

## Supported-Modem Matrix + WWAN Module Check

The cellular modem stack (ModemManager + libqmi/libmbim + usb-modeswitch, SRTLA
modem source-routing, the M.2 SIM-detection quirk, and the known-good modem
table) is documented as-is in
[`docs/modem-matrix.md`](docs/modem-matrix.md).

A kernel can pass every config gate and still ship a package with a module
missing: `lib/verify-kernel-config.sh` proves a SYMBOL resolved in `.config`,
which is a different claim from a `.ko` having been built into the `.deb`.
`lib/check-wwan-modules.sh` is the second claim. It inspects a kernel `.deb` (or
an extracted module tree) and reports each modem module as loadable (`=m`),
built-in (`=y`, in `modules.builtin`), or present via `modules.alias`:

```bash
lib/check-wwan-modules.sh <kernel.deb | module-tree-dir>
lib/check-wwan-modules.sh --help
```

**Severity is split.** The nine **REQUIRED** USB-datapath modules — `qmi_wwan`,
`cdc_mbim`, `cdc_wdm`, `option`, `cdc_ether`, `cdc_ncm`, `cdc_acm`, `qcserial`,
`usb_wwan` — are what both shipped boards' modems actually bind through, so a
missing one is named and the check **exits non-zero**. The four **ADVISORY**
ones — `mhi`, `mhi_wwan_ctrl`, `mhi_wwan_mbim` and `rndis_host` — print an
`ADVISORY` line and the check still exits 0, because no CeraLive board has
qualified a PCIe/M.2 modem and RNDIS is a fallback QMI/MBIM already cover.

The whole check used to be advisory. That is precisely how it went three
releases without noticing that a module had been added to the kernel fragment
and never to the checker: a warning nobody has to act on is not a gate.

`CERALIVE_WWAN_CHECK_ADVISORY=1` restores that all-advisory, always-exit-0
behaviour for bisecting a kernel change or probing a deliberately narrow tree.
It logs that it is active, and any value other than `0`/`1` is refused rather
than guessed at.

The module set is written down once, as `<CONFIG symbol>|<module>|<severity>`
rows, and tests check it against `manifests/kernel/required-symbols.list` in both
directions — every symbol the checker names must be pinned there, and every
valued modem/WWAN leaf pinned there must reach the checker. It edits nothing:
not `shared.list`, not the kernel config. It is hyphen/underscore aware (the
`cdc_wdm` module ships on disk as `cdc-wdm.ko`) and matches the `option` module
by an exact `option.ko` / `modules.builtin` / alias entry, never a bare `option`
substring. Proof: `run-tests` section 17.

## Kernel Build From Source (the production path)

The island `v2026.9.4` RGA ownership pin **passed artifact-bound Rock 5B+
qualification on 2026-09-15**, including restoration to production B. This is
sufficient for this memory-routing pin, not a fleet-release or post-rebase
image-qualification claim. Changes require independent exact-head review before
merge; there is no separate owner-authorization merge gate. The fail-closed reset behavior retains
memory and power until reboot and refuses unload; fault-injected recovery was
not exercised. Release coordinates, rollback pin and qualification scope are in
[`kernel-build-from-source.md`](docs/kernel-build-from-source.md#rga-ownership-candidate--island-v202694).

**Every kernel this pipeline ships is built from pinned source.** The rk3588
family manifest declares two variants and both do so — there is no prebuilt-kernel
path left:

```bash
./build rock-5b-plus                            # the PRODUCTION default (= edge)
./build rock-5b-plus --variant edge             # the same thing, named explicitly
./build rock-5b-plus --variant edge-test        # debug sibling; NEVER released
```

`rk3588` declares `default_variant: edge`, so the mainline source-built kernel is
what a variant-less build produces. That key is a POINTER, not a copy of the
pins: copying the `edge` block to the family top level would force `edge-test`
(which `extends: edge`) to restate its parent's pins — the exact byte-for-byte
drift `extends` exists to prevent.

| Variant | Kernel | Patch series | Built package |
|---|---|---|---|
| `edge` | mainline `v7.2` | `CERALIVE/rk3588-kernel-patches` | `linux-image-7.2.0-ceralive-rk3588` |
| `edge-test` | `extends: edge` — same source, plus KASAN/lockdep and fault injection | (inherited) | `linux-image-7.2.0-ceralive-rk3588-test` |

**The Armbian vendor 6.1 BSP track is RETIRED** — both the prebuilt overlay and
the source-built one that rebuilt it with the HDMI-RX audio-capture series. Their
overlays, pins, bootloader rows, fixtures and tests were all removed and are
preserved at the annotated tag `vendor-kernel-final`
(`git show vendor-kernel-final:<path>`). Two mechanisms that track forced into
`build-kernel.sh` deliberately SURVIVE it, because they are the general answer to
a general problem and the next BSP track will need them: a commit-only source
checkout (for a branch that publishes no tags) and config-FILE mode (start from a
complete published `.config` instead of a defconfig). Both stay schema-gated and
tested. See
[`docs/kernel-build-from-source.md`](docs/kernel-build-from-source.md) §2b/§2c.

Every input is exact-pinned — the kernel commit, the patch-series commit (an
immutable SHA, never a branch), the kernel config's source revision, and the
builder container digest — and each pin is verified after checkout, so a moved
tag or a moved branch fails the build instead of silently building different
source. A source whose branch publishes no tags at all is fetched by exact commit
rather than given a fabricated tag. The backend is plain
kernel `make bindeb-pkg`; the Armbian build framework is consulted for the
branch→version mapping and for the plain `.config` file it publishes, and is
never invoked as the build system.

Each of the three network fetches is retried up to three times under a
`timeout(1)`, and every attempt runs in a private directory destroyed *before*
it starts — a tree half-written by a killed clone would otherwise make each
retry fail deterministically, so one blip would present as a total outage. A
**pin mismatch is never retried**: it is checked after the retry loop and fails
on the spot, because a moved tag or a squash-merge-orphaned SHA is permanent and
re-fetching it three times only misreports it as a network fault. Nothing is
published at the path the build reads until it has verified.

`make -j` is derived as `min(cpus, memory budget / 2 GiB)` rather than plain
`nproc`, because a kernel compile job peaks around 1-2 GiB and a core-rich,
memory-thin builder gets OOM-killed deep inside `bindeb-pkg` after every pin has
already passed. Both inputs are **cgroup-aware** (see "Build Parallelism" below),
so a containerized build plans against the CPUs and memory it actually has.
`CERALIVE_KERNEL_BUILD_JOBS` still overrides it, but is clamped to the
memory-derived ceiling unless `CERALIVE_KERNEL_BUILD_JOBS_FORCE=1` says otherwise.

Selecting the variant suppresses the remote fetch of the kernel/DTB packages
(U-Boot and firmware stay prebuilt-fetched), replaces their names with the built
ones, and fails the build if any package name ends up with both a fetched and a
built candidate.

Both variants use arm64 `defconfig` plus
[`manifests/kernel/rk3588-edge.fragment`](manifests/kernel/rk3588-edge.fragment)
(`edge-test` merges a second, debug fragment on top of it, in that order). The
alternative — config-FILE mode, starting from a complete published `.config` —
is still supported and schema-gated, but no shipped variant uses it since the
vendor BSP track was retired.

Either way `lib/verify-kernel-config.sh` asserts inside the builder that every
symbol the declared config names survived `olddefconfig` — a leaf whose
`menuconfig` parent is off is otherwise dropped in complete silence. Four real
defects have been found that way, each disabling a whole capability on a booting,
validating image: no RTL8852BE WiFi (`CONFIG_RTW89`), no `/dev/dma_heap` for MPP
encode (`CONFIG_DMABUF_HEAPS`), a `=y` that had been resolving to `=m` for three
releases (`CONFIG_TYPEC_FUSB302`), and no nftables at all — which failed
`ceralive-ingest-firewall.service` every boot and left the WAN-side drop of the
unauthenticated RTMP/SRT ingest ports unapplied (`CONFIG_NF_TABLES`). A fifth was
caught at the `v7.2` base bump before it shipped: `CONFIG_IP_MULTIPLE_TABLES` was
declared without its `depends on` parent `CONFIG_IP_ADVANCED_ROUTER`, so the
`ip rule` band CeraUI's uplink steering selects into would have been dropped in
silence.

A config-file-mode variant may additionally name a small, reviewed
`config_absent_symbols` list — the symbols a published upstream config names for
**out-of-tree** drivers its own build framework copies in and this pipeline
deliberately does not. No such list is committed today (the one that existed
belonged to the retired vendor BSP track), but the mechanism is live and gated,
and it is not an escape hatch: a listed symbol that *did* survive fails the build
as a stale exception.

**The production resolve is pinned byte-for-byte** by the committed golden
fixtures at `tests/manifests/fixtures/production-baseline/`, with a non-vacuity
leg proving the same comparison fails on `edge-test`. The historical released
Trixie/mainline artifacts were built and OTA-validated on both RK3588 bench
boards; this does not qualify every later pin combination. That two-board PASS used cerastream v2026.8.6 /
ceralive-device v2026.8.9: both deterministic reproductions streamed for 60+s,
stopped cleanly, and observed 3+ post-stop minutes with zero watchdog aborts. The
earlier `start_invalid`, BlueZ, and Orange HDMI-stimulus findings are superseded
investigation history; Orange HDMI remains a non-blocking hardware-gated `not-run`
coverage gap. Full detail:
[`docs/kernel-build-from-source.md`](docs/kernel-build-from-source.md);
remaining independent hardware gaps: [`docs/DEFERRED.md`](docs/DEFERRED.md).

## Kernel Tracks

Which patch repository feeds which opt-in variant, the pin chain from each
repo's `kernel-pin.env` through to `rk3588.yaml`, and where each track's
retire-on-merge status is tracked — a thin index, not a restatement — lives in
[`docs/kernel-tracks.md`](docs/kernel-tracks.md).

## Kernel Currency Watch

The Trixie migration may proceed to **mainline 7.2 + Rockchip MPP**. Both
supported boards proved the existing MPP userspace ABI against the mainline
kernel, and a real Debian 13 arm64 install resolved the exact URL/SHA-pinned
`.deb`s unchanged. The explicit W3/W4 kill-switch verdict is **PROCEED** in
[`docs/kernel-currency-watch.md`](docs/kernel-currency-watch.md).

The MPP **userspace** that makes either kernel track's HW encoders reachable from
GStreamer (`gstreamer1.0-rockchip-ceralive` + `librockchip-mpp1` + `librga2-ceralive`) is not in
Debian or the Armbian feed. It is baked from exact pinned upstream release assets,
verified by SHA-256, in
[`manifests/rk3588-userspace-deb-versions.txt`](manifests/rk3588-userspace-deb-versions.txt)
(fetched by `fetch_rk3588_userspace`) — no live third-party apt source is added.

The RGA pin selects released CeraLive **R1 `1.10.5+ceralive.1`**, including the
YUV-destination blend-validation fix needed by composition. The runtime provides
the old `librga2 (= 2.2.0)` dependency and retains SONAME `librga.so.2`. Both
Radxa and R0 rows are commented above it for rollback. This remains a platform-layer
URL+SHA swap, never a `REPOS` or `FIRST_PARTY_APT_PKGS` addition. The matching
`librga-ceralive-dev` artifact remains a separately distributed build dependency,
indexed, retained and protected alongside the runtime; it is not installed in
the device image. Its matching URL+SHA coordinate is pinned separately in
`manifests/librga-dev-deb-versions.txt` and checked alongside the runtime.
Exact artifacts, stable-index serving proof and the missing-`ldconfig` trigger
caveat: [`R1 librga pin`](docs/librga-r1-pin.md). This pin claims no image build,
fresh-image board result, normal-loader activation or working PiP.

**`libmali` is RETIRED, with the vendor kernel track.** No variant declares it
and its URL/SHA pin is deleted (recoverable at the `vendor-kernel-final` tag).
The production kernel drives the same Mali-G610 through the in-tree open
`panthor` DRM driver with Mesa userspace. Re-adding the blob would not merely
fail to help: it is ABI-bound to Rockchip's out-of-tree module and its
`/dev/mali0`, which a mainline kernel never creates, and its `ld.so.conf.d`
drop-in would capture `libEGL`/`libGLESv2`/`libgbm` image-wide for a driver that
cannot work — removing GL rather than degrading it.

## License

This project is dual-licensed under either:
- MIT (see LICENSE-MIT)
- Apache-2.0 (see LICENSE-APACHE)

You may choose either license.
