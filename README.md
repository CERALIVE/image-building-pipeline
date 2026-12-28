# CeraLive Image Building Pipeline

This repository builds Debian images for CeraLive streaming devices. A board manifest selects the kernel, packages and hardware configuration. The build produces a disk image for SD or eMMC and a signed RAUC bundle for updating the inactive system slot.

> **Alpha.** Interfaces and documentation may change. [Contributions are welcome](./CONTRIBUTING.md).

| Goal | Start here |
| --- | --- |
| Understand the device | [Features](#key-features) and [software layers](#architecture) |
| Build locally | [Host requirements](#build-requirements-at-a-glance), then [preview one board](#quick-start) |
| Install an image | [Verify before flashing](docs/DEVICE-BRINGUP.md#3-pre-flash-verification), then follow [first boot](docs/FIRST-BOOT.md) |
| Investigate a failure | [Troubleshooting](docs/DEVICE-BRINGUP.md#9-troubleshooting) or [specialist guides](#find-the-right-guide) |
| Support CeraLive | [Ways to help](#support-the-project) |

Building creates local files. It does not install, publish or qualify an image.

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

Check the [host matrix](docs/host-support.md) and [development guide](docs/dev-loop.md#full-image-build-canonical-containerized-path). Use an authorized host for privileged assembly, preferably a disposable guest. Do not build builder images from a workstation shell.

- **Linux:** select `DOCKER_CONTEXT=default` with the running system engine and prebuilt builders. Cross-building arm64 requires binfmt with the F flag.
- **Single-board plan:** install Bash, Python 3 with [PyYAML and jsonschema](ci/requirements-ci.txt), `ar`, GNU `tar`, `flock`, `curl`, `sha256sum`, `xz`, `gpgv` and the Docker CLI for the default path.
- **Native Debian trixie or newer:** real bundles need host `rauc` and `mksquashfs`. Package builds still use Docker.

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

### Prepare a real RK3588 build

- **Host tools:** use `jq` for firmware pins, `gpg` for Armbian fingerprints and `gpgv` for verification. Install the [shared host tools](docs/host-support.md#shared-host-tools), OpenSSL, `mkimage`, `sgdisk`, `systemd-repart`, `mkfs.vfat`, `mcopy`, `dd`, `mkfs.ext4`, `tune2fs`, `dumpe2fs`, `debugfs` and `e2fsck`.
- **Trust:** both modes need `/usr/share/keyrings/debian-archive-keyring.gpg` for RAUC sources. Set `ARMBIAN_APT_KEYRING` to the pinned file. Native mode also needs `rauc` with verity support and `mksquashfs` to sign and verify bundles.
- **Package access:** provision the first-party APT key and mTLS inputs (`APT_GPG_PUBLIC_B64`, `APT_CLIENT_CRT_B64`, `APT_CLIENT_KEY_B64`). Never log them.
- **Development signing:** use a matching signer and device root (`.dev-keys/` by default). `tests/generate-dev-rauc-pki.sh` creates fixtures. Never use them in production.

**Production signing** requires explicit `CERALIVE_RAUC_PKI_DIR` and `RAUC_KEYRING_FILE` and a leaf valid for S/MIME and code signing. Selecting production packages does not sign an image for production. Use only the [protected workflow](docs/RELEASE-PROCESS.md#4-build-and-sign) for a production candidate.

Choose one example. Debug variants never ship.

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

Each real build writes a package lock beside the rootfs tar. Use the [artifact identity guide](docs/build-checks.md#reproducible-builds) to compare inputs, timestamps and versions. Debian snapshots are not pinned.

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

`./run-tests --list` lists the default tests without running them. The full gate needs a provisioned host, not a developer workstation. See [test requirements and CI shards](docs/build-checks.md#full-test-gate).

## Historical transition

The completed Bookworm → Trixie/mainline transition used a RAUC-1.8-compatible
plain bundle, byte-identical compatible string and signing chain, with the deployed
U-Boot left outside the RAUC update. Both bench boards completed the production
Trixie/mainline/PipeWire OTA; the Orange Pi additionally completed the deliberate
failure and restoration arm. Verdict and evidence record:
[`docs/ota-bookworm-trixie-transition.md`](docs/ota-bookworm-trixie-transition.md).

## Architecture

The build combines three layers:

1. **Board support:** the kernel and drivers for Orange Pi 5+ or Radxa Rock 5B+.
2. **Operating system:** Debian, Wi-Fi management, GStreamer and Rockchip MPP for hardware encoding.
3. **Streaming applications:** CeraUI controls the engine and network links. `cerastream` processes the media, and `srtla` and `srt` carry the stream.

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
See [variant selection and field diagnostics](docs/build-checks.md#production-vs-debug-image-variants).

## Image Size Gate

A releasable kernel must meet its board’s rootfs ceiling before the build can produce a disk image or update bundle. See [measurements and exceptions](docs/build-checks.md#image-size-gate).

<a id="builder-image-apt-cache-kernel-source-mirror-and-the-optional-apt-proxy"></a>
<a id="buildkit-apt-cache-mounts"></a>
<a id="persistent-kernel-source-mirror"></a>
<a id="mkosi-cache-privilege-domains"></a>
<a id="default-local-apt-proxy-apt-cacher-ng"></a>

## Build caches

| Reuse | Guide |
| --- | --- |
| Builder packages | [BuildKit mounts](docs/build-caches.md#buildkit-apt-cache-mounts) |
| Kernel sources | [Persistent mirror](docs/build-caches.md#persistent-kernel-source-mirror) |
| Native and container builds | [Separate mkosi caches](docs/build-caches.md#mkosi-cache-privilege-domains) |
| Debian downloads | [Local APT proxy and access restrictions](docs/build-caches.md#default-local-apt-proxy-apt-cacher-ng) |

<a id="kernel-freeze--the-boot-stack-updates-via-rauc-only"></a>

## Kernel freeze on the running slot

Ordinary APT upgrades cannot replace the running kernel, DTB, board U-Boot or firmware. See [how the inactive slot protects rollback](docs/update-paths.md#kernel-freeze-on-the-running-slot).

<a id="update-paths--unified-orchestrator-image-qualification-partial"></a>

## Update paths [PARTIAL]

CeraUI manages APT packages and RAUC system updates on capable images. Legacy images have a restricted package path.
Read [which updater runs](docs/update-paths.md#which-updater-runs), [boot health checks](docs/update-paths.md#booted-versions-and-health-checks) and [board drill limits](docs/update-paths.md#what-the-board-drills-proved).

### OTA-During-Stream Guard

The [manual installer guard](docs/update-paths.md#ota-during-stream-guard) checks three live-media services. CeraUI does not invoke this script.

<a id="firewall-mark-classifier--now-in-tree"></a>
<a id="uplink-sharing--carrier-packages-and-network-posture"></a>
<a id="fan-curve"></a>
<a id="fan-kick-start"></a>
<a id="audio--system-mode-pipewire-and-why-bluealsa-is-gone"></a>

## Device services

- **Sharing:** [kernel classifier](docs/device-services.md#firewall-mark-classifier--now-in-tree) and [hotspot and LAN forwarding](docs/device-services.md#uplink-sharing--carrier-packages-and-network-posture).
- **Cooling:** the [fan curve](docs/device-services.md#fan-curve) sets the temperature threshold. [Kick-start](docs/device-services.md#fan-kick-start) helps a stopped fan start spinning.
- **Audio:** [system PipeWire](docs/device-services.md#service-ownership) lets the meter and live stream share one input. See [HDMI profiles](docs/device-services.md#hdmi-input-profile) and [hardware evidence](docs/device-services.md#hardware-evidence).

## Support the Project

If you use a CeraLive image, you can support independent development and testing on physical boards, from first boot to system updates.

**[Buy me a coffee on Ko-fi](https://ko-fi.com/andrescera)** · [Donate with PayPal](https://www.paypal.com/donate/?business=7KKQS9KBSAMNE&no_recurring=0&item_name=CERALIVE+Development+Support&currency_code=USD)

[Reporting an issue](CONTRIBUTING.md#filing-issues) with your board model and image version helps too.

## License

This project is dual-licensed under either:
- MIT (see LICENSE-MIT)
- Apache-2.0 (see LICENSE-APACHE)

You may choose either license.
