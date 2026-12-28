# CeraLive Image Building Pipeline

A build pipeline for creating ready-to-use images for ARM-based streaming devices,
targeting Rockchip RK3588 devices (Orange Pi 5+, Radxa Rock 5B+) with future
support for Intel N100/N200 and AMD platforms.

> Status: Alpha — interfaces and docs may evolve. Contributions welcome! See [CONTRIBUTING.md](./CONTRIBUTING.md).

Start with the [host requirements](#build-requirements-at-a-glance), then [preview a build](#quick-start).
Building creates local files. It does not install, publish or qualify an image.
For installation, use [pre-flash verification](docs/DEVICE-BRINGUP.md#3-pre-flash-verification)
before [first boot](docs/FIRST-BOOT.md). For failures, see [troubleshooting](docs/DEVICE-BRINGUP.md#9-troubleshooting).

**Factory storage [PARTIAL].** The [10 GiB factory profile](docs/factory-storage.md)
keeps both 4 GiB roots. Only marked fresh flashes expand the trailing data
partition. Existing systems do not need a reflash for OTA. Physical interruption,
update and rollback qualification is pending; this is not a release notice.

## Supported Devices

### Current (RK3588-based)
- **Orange Pi 5+** — HDMI input, good power delivery
- **Radxa Rock 5B+** — best HDMI input EMI resistance, M.2 modem support

### Future Support
- Intel N100/N200 devices
- AMD-based microcomputers

**Real x86 builds stop at BSP fetch:** authenticated non-Armbian acquisition is not implemented.
The [x86 mini PC runbook](docs/X86-MINIPC-BRINGUP.md) is a procedure, not a hardware result. Physical validation is still open.

## Build Requirements (at a glance)

| Requirement | Version / detail | Verified |
|---|---|---|
| mkosi | ≥ 26 on host only for native mkosi | `mkosi --version` → `mkosi 26` on this host |
| Python | Python 3 with PyYAML and jsonschema on host; ≥ 3.12 for native mkosi | this host runs 3.14.6 |
| Container runtime | [System Docker Engine](docs/host-support.md#local-container-engine) at `unix:///var/run/docker.sock`; Docker Desktop and standalone Podman are refused | Canonical CI path |
| curl | ≥ 7.71.0 **on the build host**, including container mode | hosted Ubuntu 22.04 provides 7.81.0; see [host curl prerequisite](docs/host-support.md#build-host-curl-prerequisite) |
| Disk | ~24 GiB free workspace + Docker root for the production-runner contract; a dev box needs headroom for the mkosi cache + `.staging/` + output `.raw`/`.raucb` per board | see `df -h` in the [prerequisites walkthrough](docs/DEVICE-BRINGUP.md#1-prerequisites) |
| ccache | recommended for unpublished local kernel-from-source builds | `which ccache` → `/usr/bin/ccache` present on this host |
| Firmware gate | host Python >= 3.11, GNU tar and kmod (`modinfo`) | [Final-rootfs closure](docs/firmware-closure.md) runs after the size gate |

Use the [host matrix](docs/host-support.md) and [development guide](docs/dev-loop.md#full-image-build-canonical-containerized-path).
On Linux select `DOCKER_CONTEXT=default` with the running system engine and prebuilt builders.
Cross-building arm64 needs binfmt with the F flag. Privileged assembly belongs on an authorized
host, preferably a disposable guest. Do not build builder images from a workstation shell.
For a single-board plan, the host needs Bash, Python 3 with [PyYAML and jsonschema](ci/requirements-ci.txt),
`ar`, GNU `tar`, `flock`, `curl`, `sha256sum`, `xz`, `gpgv` and the Docker CLI for the default path.
Native mode on Debian trixie+ also uses host `rauc` and `mksquashfs` for real bundles. Package builds still use Docker.
The [bring-up guide](docs/DEVICE-BRINGUP.md#1-prerequisites) covers packages, disk space and installation paths.

## Quick Start

Use a clean, dedicated checkout. From its root, preview one board first.
**A single-board plan replaces `mkosi/.staging/<board>`**, takes a board lock and can probe the local APT proxy.
It does not download packages or produce an image. Multi-board previews list boards only.
The source-kernel plan stops before package and BSP validation.

Single-board `DRY_RUN=1` plans, including `x86-minipc`, do not resolve or access
RAUC signing material or require PKI configuration in either build mode.
Normal full builds retain the existing signer preflight and fail closed without
valid PKI. The separate `--rootfs-measurement` purpose still refuses dry-runs and
requires its approved public device root.

```bash
DRY_RUN=1 ./build rock-5b-plus
DRY_RUN=1 ./build --all  # selection only; includes x86
DRY_RUN=1 ./build --only rock-5b-plus,x86-minipc  # selection only
```

For a **real RK3588 build**, the host uses `jq` for firmware pins and `gpg` for Armbian fingerprints, in addition to `gpgv`.
Provide `mkimage`, `sgdisk`, `systemd-repart`, `mkfs.vfat`, `mcopy`, `dd`, `mkfs.ext4`, `tune2fs`, `dumpe2fs`, `debugfs`, `e2fsck`,
OpenSSL and the [shared host tools](docs/host-support.md#shared-host-tools). Both modes need `/usr/share/keyrings/debian-archive-keyring.gpg` for RAUC sources.
Set `ARMBIAN_APT_KEYRING` to the pinned file path. Native mode needs host `rauc` with verity support and `mksquashfs` to sign and verify the bundle.
Provision the separate first-party APT keyring and mTLS inputs
(`APT_GPG_PUBLIC_B64`, `APT_CLIENT_CRT_B64`, `APT_CLIENT_KEY_B64`) without logging them.
Use a matching development signer and device root (default `.dev-keys/`, fixture generator
`tests/generate-dev-rauc-pki.sh`). Never use the fixture for production. Production signing
requires explicit `CERALIVE_RAUC_PKI_DIR` and `RAUC_KEYRING_FILE` and a leaf valid for both
S/MIME and code signing. The production package set is not a production signature. Use only the [protected workflow](docs/RELEASE-PROCESS.md#4-build-and-sign) for a production candidate.
Choose one example below; debug variants never ship.

```bash
./build rock-5b-plus
./build orange-pi-5-plus
./build --only rock-5b-plus,orange-pi-5-plus
./build rock-5b-plus --variant edge       # RK3588 default
./build rock-5b-plus --variant edge-test  # bench only
MKOSI_NATIVE=1 ./build rock-5b-plus
```

A single resolved board execs the orchestrator directly. A real multi-board selection
(`--all`, or `--only` with 2+ boards) is handed to the parallel runner
`lib/build-all.sh`. An unknown board in `--only` fails loudly: it names the
offender and lists the available boards.

The build path lives at the repository root and uses mkosi v26 inside a pinned `debian:trixie-slim`
container (`ci/Dockerfile`). A local full-device build retains its uncompressed,
sparse `.raw`, emits the same verified `.raw.xz` transport artifact as the release
path, and builds a `.raucb` A/B OTA package. Both paths use `xz -T0 -6` and verify
the decompressed bytes against the raw SHA-256. The `.raucb` is already
squashfs-compressed and is not recompressed.

Find outputs under `images/<board>/`. [Bring-up](docs/DEVICE-BRINGUP.md) covers flashing,
smoke tests and signing. For changes, start with the [local test selector](#local-affected-test-preflight-exists).

### The full build matrix

Every real build is a point in a 3-axis space — board × kernel track × image
variant. Only `rk3588` declares source variants. `edge` is the default; use its verified released package when published.
By contrast, `x86-minipc` has no kernel-track
axis. Its Debian kernel and GRUB assembly path is blocked by BSP fetch on a real build. `PRODUCTION` is
the default in every cell; `DEBUG` is bench-only and never published (see
"Production vs Debug Image Variants" below).

| Board | Kernel track | Command | Notes |
|---|---|---|---|
| `rock-5b-plus` | **mainline 7.2 (source-built) — PRODUCTION** | `./build rock-5b-plus` | the family declares `default_variant: edge`, so a bare build resolves the `edge` overlay byte-identically to `--variant edge` |
| `rock-5b-plus` | mainline 7.2 (source-built), named explicitly | `./build rock-5b-plus --variant edge` | **Historical released-image qualification PASS (these versions only):** the final `cerastream 2026.8.6` / `ceralive-device 2026.8.9` deterministic reproduction streamed for 60+s, stopped cleanly, and stayed free of watchdog aborts through a 3+ minute post-stop window. Earlier `start_invalid` and BlueZ failures are superseded investigation history. |
| `orange-pi-5-plus` | **mainline 7.2 (source-built) — PRODUCTION** | `./build orange-pi-5-plus` | same `default_variant: edge` selection |
| `orange-pi-5-plus` | mainline 7.2 (source-built), named explicitly | `./build orange-pi-5-plus --variant edge` | **Historical released-image qualification PASS (these versions only):** the final `cerastream 2026.8.6` / `ceralive-device 2026.8.9` deterministic reproduction streamed for 60+s, stopped cleanly, and stayed free of watchdog aborts through a 3+ minute post-stop window. Earlier `start_invalid` is superseded history; HDMI video/audio remain non-blocking hardware-gated `not-run` without stimulus. |
| either RK3588 board | `edge-test` (debug sibling) | `./build <board> --variant edge-test` | KASAN + lockdep + the CeraLive MPP fault-injection seam; `ci/check-release-variant.sh` refuses to release it by property, and `[6c/9]` reports its size instead of enforcing the ceiling |
| `x86-minipc` | n/a (Debian prebuilt) | `DRY_RUN=1 ./build x86-minipc` | Plan only. Real fetch blocked before GRUB A/B assembly; **not yet validated on hardware** — see `docs/X86-MINIPC-BRINGUP.md` |
| any board | any track | add `CERALIVE_DEBUG_IMAGE=1 CERALIVE_DEBUG_PASSWORD_HASH='<crypt(3) hash>'` | DEBUG variant — bench only, adds the development package delta and enables SSH by default; see "Production vs Debug Image Variants" below |

`--variant` requires one board. A multi-board preview prints only the selected names, not individual fetch plans.
A real `--all` or mixed selection including x86 fails the aggregate even if the RK3588 jobs pass.
See [bring-up](docs/DEVICE-BRINGUP.md#2-building-the-image) for single-board examples.

## Find the right guide

| Task | Guide |
|---|---|
| Review the image layout | [Directory map](docs/image-reference.md#directory-structure), [target suite](docs/image-reference.md#target-release--one-mapping-derived-everywhere), [BSP trust](docs/image-reference.md#bsp-package-pins-provenance--advisory-drift-guard) |
| Diagnose a build | [Log census](docs/build-log-census.md#build-log-census), [verified downloads](docs/image-reference.md#verified-deb-download-cache), [parallelism](docs/image-reference.md#build-parallelism--cgroup-aware-and-configurable) |
| Check hardware support | [Hardware policy](docs/hardware-policy.md#hardware-policy-exists-proof-gated-firmware-sweep), [modem modules](docs/modem-matrix.md#supported-modem-matrix--wwan-module-check), [kernel tracks](docs/kernel-tracks.md), [kernel inputs](docs/kernel-build-from-source.md#kernel-build-from-source-the-production-path) |
| Diagnose a running board | [Offline boot](docs/FIRST-BOOT.md#offline-first-boot-readiness), [journal](docs/image-reference.md#journal-retention-and-the-persistent-machine-id), [USB-C](docs/image-reference.md#usb-c-type-c-adaptive-role-policy), [LEDs](docs/image-reference.md#status-leds), [HDMI profiles](docs/image-reference.md#hdmi-rx-edid-profiles) |
| Prepare a release | [Signed channels](docs/RELEASE-PROCESS.md#signed-channel-publishing-ceraui-os-agent), [publisher recovery](docs/RELEASE-PROCESS.md#publisher-ordering-and-retry-safety), [flash checks](docs/FIRST-BOOT.md#flash-transport-checks), [hardware evidence](docs/hardware-gated-completion.md) |

The [kernel release lane](docs/kernel-release.md) builds immutable family
candidates in single-job KVM runners on the owner's workstation [PARTIAL:
GitHub settings and actual publication remain owner actions]. Only candidate
dispatches run the full kernel release suite. Both publication modes verify
the successful tests and build from that exact commit. The approved
workflow creates the identity Release, then dispatches apt-worker only with a
matching bench report and immutable publication authorization.

## Build System

[Kernel builds and reuse](docs/kernel-build-from-source.md#family-outputs-and-reuse-limits) are distinct from
[offline measurement](docs/image-measurement.md#preparation-order-and-returned-artifacts) and
[signed release candidates](docs/RELEASE-PROCESS.md#candidate-host-and-signer-evidence).
See [artifact cache checks](docs/kernel-build-from-source.md#local-and-remote-artifact-checks) for source builds.

**The container build is canonical.** `MKOSI_NATIVE=1` runs mkosi (≥ 26, Python ≥ 3.12, Debian trixie+)
and RAUC bundle creation and verification on the host. The RAUC package and source-kernel builders still use Docker.
See the [host matrix](docs/host-support.md) for Ubuntu/Debian, Arch, Fedora, macOS Apple Silicon and WSL2.

See [`docs/dev-loop.md`](docs/dev-loop.md) for the full dev loop.

### Reproducible builds

Real builds also emit a fail-closed per-package lock next to the rootfs tar:
`<timestamp>.packages.lock.json`. It records installed package identities,
verified Debian/fetch digests, generated `libv4l-0` bytes and source-built
kernel provenance. Debian snapshot pinning is not enabled; the apt 3.0.3 TLS
probe and the lock's limits are in [`docs/build-reproducibility.md`](docs/build-reproducibility.md).

[versions.yaml](versions.yaml) records fetch provenance. [First-party Debian versions](manifests/first-party-deb-versions.txt)
select exact packages; architecture-specific entries override generic versions. See
[pin and credential history](docs/first-party-pin-currency.md#package-migration-evidence).

With fixed source, package and filesystem inputs and `SOURCE_DATE_EPOCH`, the ext4 rootfs content is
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
input in the release process.
The hardware-candidate wrapper sets it only from its required explicit
`--os-release-version` flag; this is not a release-cutting or publishing step.
The lagged mirror's `sync-receipt.json` records this stamp in its existing
`image_version` field so CeraUI displays the mirrored OS release rather than a
build commit. An absent, unreadable or malformed stamp falls back to the booted
slot's RAUC bundle version; the five-key receipt shape is unchanged. Receipt file
and parent-directory fsync must succeed before the mirrored slot is marked good.

A signed verity `.raucb` is **not bit-reproducible**. Native RAUC metadata varies between signings.
Compare the normalized build plan separately from the artifact. For a hardware candidate,
check [stamp and slot requirements](docs/RELEASE-PROCESS.md#candidate-identity-and-slot-bytes)
and [preflash boundaries](docs/hardware-gated-completion.md#rock-candidate-verification-boundaries).

## Testing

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

On a provisioned CI host with system D-Bus, RAUC service, loop devices, mount privileges and the native Debian rootfs, the complete hardware-free CI/test entrypoint is
`CERALIVE_RUN_REAL_AVAHI_CONTRACT=required
CERALIVE_RUN_REAL_RAUC_CONTRACT=required
CERALIVE_RUN_REAL_KERNEL_STAGE_CONTRACT=required
CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT=required ./run-tests`. It creates the
ignored, NON-PRODUCTION RAUC signing fixture on demand; production builds must
still provide `CERALIVE_RAUC_PKI_DIR` and `RAUC_KEYRING_FILE` explicitly. The kernel-stage leg also needs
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

All four default to `skip` so a developer machine is never mounted on
unexpectedly, and CI sets each to `required`. Avahi, RAUC and kernel staging gate their respective real contracts.
Privilege drop is narrower: it governs only the BSP and first-party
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
Only `kernel-release.yml`, `publish-release.yml`, `release-candidate-build.yml`,
`real-build-audit.yml` and `runner-admission-probe.yml` may select restricted runners,
subject to runner-group and admission checks.
Set `WORKFLOWS_DIR` to a scratch workflow directory to exercise failure cases.

## Historical transition

The completed Bookworm → Trixie/mainline transition used a RAUC-1.8-compatible
plain bundle, byte-identical compatible string and signing chain, with the deployed
U-Boot left outside the RAUC update. Both bench boards completed the production
Trixie/mainline/PipeWire OTA; the Orange Pi additionally completed the deliberate
failure and restoration arm. Verdict and evidence record:
[`docs/ota-bookworm-trixie-transition.md`](docs/ota-bookworm-trixie-transition.md).

## Key Features

- **Streaming-focused**: SRTLA bonding, WiFi management, HDMI capture
- **Hardware acceleration**: Rockchip MPP integration for encoding
- **Custom software stack**: `CeraUI`, `cerastream`, `srtla`, `srt` via .deb packages
- **Minimal system**: Debian-based with minimal apt sources; the target suite is
  pinned once in [`manifests/target-release.env`](manifests/target-release.env)
- **Installation media**: Images for eMMC/SD cards; follow first-boot setup before streaming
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

## Custom Components

All custom components are distributed via .deb packages from our repository:

- **CeraUI**: Main streaming application UI
- **cerastream**: The streaming engine (Rust) — sole engine since 2026-06-11, when the legacy
  ceracoder encoder was retired after the generic boot-parity profile passed; RK3588
  hardware-gated profiles now track as cerastream hardware-validation work, while
  Jetson profiles are DEFERRED — not currently planned
- **srtla**: SRT Link Aggregation implementation
- **srt**: Custom SRT implementation

The device APT source is `/etc/apt/sources.list.d/ceralive.sources`. The old `/etc/opt/ceraui/` layout is legacy, not the repository location.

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

Build a feature sysext: follow the [staging, JSON and signing recipe](docs/agents/add-on-subsystem.md#build-a-feature-sysext). Development keys do not authorize publication.

## Production vs Debug Image Variants

**Bench only:** debug enables SSH and unlocks the account. Never publish it.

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
`python3`, `strace`, `tcpdump`, `ffmpeg` and fourteen diagnostics
(`alsa-utils`, `usbutils`, `pciutils`, `lsof`, `i2c-tools`, `can-utils`, `htop`,
`iotop`, `nethogs`, `vnstat`, `nano`, `iperf3`, `socat`, `netcat-openbsd`) — and keeps its existing access behaviour: the injected password
hash unlocks `ceralive`, `ssh.service` is enabled by default, and
`/etc/ceralive/debug-image` is baked as the marker. The flag is validated before
the package set is resolved, so a value other than `0`/`1`, a hash without the
flag, or the flag without a hash all abort the build.

The debug image is **bench only and is never published to apt or R2**. No release
or publish path sets the flag.

Both variants keep the same **field-diagnostics** route: the signed `debug-toolset`
sysext add-on, installed at runtime on an ordinary production image with no
reflash. The delta exists for the case the add-on cannot serve — debugging the
boot / first-boot window, before any network or add-on manager is up. The original intent was a matching toolbox. The image now excludes PulseAudio because it conflicts with `pipewire-alsa`.

Adding a package to `development.delta.list` must not duplicate anything already
in `shared.list`, and any new code that reads `manifests/packages/*.delta.list`
must select its files through `lib/common.sh::runtime_pkg_list_files` — that
helper is what keeps the variant-keyed debug delta out of the production package
contract. Guards: `tests/package-contract.bats` §30.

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

For full device builds, `lib/measure-size.sh` runs at `[6c/9]` between normalized-tar emit and parity.
If the release guard rejects a non-shipping kernel variant, the size is reported, not enforced;
that artifact cannot ship. A debug package delta alone skips only the relative baseline comparison.
For a releasable kernel, if the rootfs content's
apparent size exceeds its **per-board ceiling** the build fails there, so no `.raw` and no `.raucb`
are produced. A `DRY_RUN=1` plan-only run never reaches it, and an
`INSTALL_BOOT_BSP=0` parity build skips it with a warning (a kernel-less rootfs is
not the shipped image). It is not architecture-gated — every shipped board carries a
real ceiling. See [`docs/size-notes.md`](docs/size-notes.md) for the wiring
 (§10) and the levers applied (locale strip, final-layer doc prune, firmware audit, Mesa
software-GL prune).

[Retired 1.5 GB measurements](docs/size-notes.md#historical-slim-package-measurements-retired-rk3588-15-gb-placeholder) are not current limits.

## Builder-Image apt Cache, Kernel-Source Mirror and the Optional apt Proxy

The [verified `.deb` cache](docs/image-reference.md#verified-deb-download-cache) covers the packages that go *into the image*. Three more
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

A containerized build runs mkosi as uid 0; a `MKOSI_NATIVE=1` build runs it as the
invoking user. mkosi 26 refuses to reuse a cache tree it does not own and, under
`--force`, deletes it — so alternating the two on one checkout used to throw away
the whole base layer every time, silently. Each domain now has its own leaf:

```
mkosi/cache/<BOARD_ID>/container
mkosi/cache/<BOARD_ID>/native
```

The real key is the manifest ID (`orangepi5-plus` for CLI `orange-pi-5-plus`), not the preview stem.
Both live under the same per-board root CI saves and restores, so nothing about
the release cache changes. `MKOSI_NATIVE` alone selects the domain; the
container path runs mkosi as uid 0. The existing
ownership assertion stays, because separate leaves make a collision unlikely but
not impossible (running native mkosi as root leaves a root-owned native cache).

### Default local apt proxy (apt-cacher-ng)

**Before startup:** on an authorized Linux runner, restrict inbound TCP 3142 to trusted build hosts
at the firewall. Compose publishes `3142:3142`, not just loopback. Use system Docker with
`DOCKER_CONTEXT=default`. The single-board plan replaces its staging tree; real builds require [credentials](#quick-start).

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
`http://cache.lan:3142` for a shared runner cache. The loopback probe checks availability, not access control.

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

<a id="kernel-freeze--the-boot-stack-updates-via-rauc-only"></a>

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
The Debian binary `conntrack` (source `conntrack-tools`) is required: a hard-DOWN uplink needs a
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
symbol declarations and unit-file content. On-device apply/reload/teardown is a labelled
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
updates remain actionable outside the held image-only set. The [verified local slot mirror](docs/agents/key-facts.md#verified-local-slot-mirror)
(`ceralive-slot-sync`) restores the other slot from a health-confirmed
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
Historical channel evidence: `2026.10.102`, then `2026.11.1` were beta OS images, not stable releases. Kernel APT is separate: the kernel-only path was bench-drilled on both boards with `7.2.0-ceralive3` (2026-11-02, which reached only the beta APT) and `7.2.0-ceralive4` (2026-11-03), and `7.2.0-ceralive4` reached stable APT.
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
of the guard alongside the encoder and receiver. Unit evidence: [runtime-services.bats](tests/runtime-services.bats) section 16 reconstructs the guard with stubbed `systemctl`. It does not boot an image.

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
documented constant (`CERALIVE_FAN_TRIP_MILLIC`), with values outside the 20-90 °C band rejected.

It never writes `thermal_zone*/mode` (that would also disable the 115 °C critical
trip), never writes `cur_state` or the hwmon PWM node, never touches any non-`active`
trip, and runs no monitoring loop. The kernel's `step_wise` governor keeps doing all
of the actual fan control.

Discovery is fully generic — it matches `cooling_device*/type == pwm-fan`, resolves
each zone's `cdevN` symlinks to find the binding zone, and walks trip points in
numeric order. No zone or cooling-device index is hardcoded, because both are
registration-order artefacts that differ per board and per kernel tree. A board with
no such device (x86-minipc) logs the absence and exits 0.

## Fan Kick-Start

The fan curve above fixed *when* the fan is asked to spin. This fixes the fact that
the state it is asked *into* cannot start it from a dead stop. On an Orange Pi 5 Plus
the `pwm-fan` cooling device declares `cooling-levels = <0 70 75 80 100>` out of 255,
so the first active state is only **~27.5 % duty** — enough to keep a turning rotor
turning, not enough to break static friction on a stopped one. The fan sits energised
and stalled until someone nudges it by hand, which is exactly the long-standing
operator complaint that the fan "gets stuck and needs a push".

`ceralive-fan-kickstart.service` watches `cur_state`. When a stopped fan enters a state below
maximum but above zero, it tries to write that fan's `max_state`, then waits about one second.
The design adapts Linux's `fan-stop-to-start-percent` and `fan-stop-to-start-us` in `pwm-fan.c`
to userspace. Those device-tree properties were absent on the historical v6.1 and v6.6 paths.
This does not establish their status on edge 7.2. A jump straight to maximum needs no kick.
The timer bounds the wait, not the actual time the fan spends at maximum.

**The final readback decides whether to restore.** Even if the kick write fails, the service checks
`cur_state` after the wait. If it reads `max_state`, the service tries to restore the state saved at the edge.
A different or missing reading skips the write. The service does not monitor changes during the wait.
If restoration fails, it warns and the fan may stay at maximum. On the measured kernel a userspace write
is *sticky*: the sysfs store does not clear the cooling device's `updated` flag. The thermal core skips
reassertion while that flag is set, and `step_wise` clears it only when its computed target changes.
Waiting for the next poll alone could therefore leave the fan at full speed throughout a trip band.

Unlike every other unit in this family it is **resident**, not a boot oneshot, because
the fan returns to state 0 and re-enters an active state many times over a device's
uptime and each re-entry is a fresh dead start. It never fires on `nonzero → nonzero`
or on `anything → 0`, never writes the hwmon PWM nodes, `thermal_zone*/mode` or any
trip point, and takes its kick value from the discovered device's own `max_state` —
never a hardcoded index and never a hand-invented "100 %". A board with no `pwm-fan`,
or one whose only active state is already `max_state` (nothing to kick above), logs
the condition and exits 0.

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
On that stack the engine defaulted to `[audio] backend = "pipewire"`; `[audio] backend =
"alsa"` was the documented one-release rollback hatch. Bluetooth B4 hardware
validation remains independently hardware-gated and is not implied by this result.

## License

This project is dual-licensed under either:
- MIT (see LICENSE-MIT)
- Apache-2.0 (see LICENSE-APACHE)

You may choose either license.
