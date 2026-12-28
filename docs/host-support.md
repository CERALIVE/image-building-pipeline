# CeraLive v2 — Build Host Support Matrix

Which developer/CI hosts can run the **containerized** image build, and what
each one needs. The focus is the Stage-4 **disk-assembly** path
([`lib/assemble-disk.sh`](../lib/assemble-disk.sh)) — `systemd-repart`,
`mkfs.ext4 -d`, `mcopy`, `sgdisk`, `dd` — and the loop-device / mount / binfmt
support each host provides to a container.

> Historical evidence: `task-16-host-spikes.txt` recorded assembly primitives,
> loop/binfmt probes and citations. That log is not part of this checkout.
> See [local engine restrictions](#local-container-engine) and [build prerequisites](../README.md#quick-start) before running examples.

---

## TL;DR — the one fact that decides everything

**RK3588 assembly uses flat files and offline tools**, not mounted loop partitions.
The factory path writes each populated root separately and places the boot region with its own `dd`.

| Step | Tool | Owner |
|---|---|---|
| GPT pre-seed (16 MiB gap) | `sgdisk` | [build_disk](../lib/assemble-disk.sh) |
| Partition and format | `systemd-repart --offline=yes` | [build_disk](../lib/assemble-disk.sh) |
| Populate both factory slots | `mkfs.ext4 -d`, `tune2fs` | [make_slot_image](../lib/disk/slot-image.sh) |
| Format boot region | `mkfs.vfat` | [build_disk](../lib/assemble-disk.sh) |
| Fill boot partition | `mkimage`, `mcopy` | [populate_boot_partition](../lib/disk/boot.sh) |
| Write regions at offsets | `dd conv=notrunc` | [populate_rootfs_slot](../lib/disk/slot.sh) and `build_disk` |

The historical spike tested assembly primitives only, running steps [A]–[D] inside an
**unprivileged** `debian:trixie-slim` container with **no `/dev/loop*` present** —
all passed. So the famous *"Docker Desktop doesn't expose loop devices"*
limitation **does not block CeraLive assembly**: we never use loop devices.

Consequently, host portability reduces to two questions:

> **1. Can this host run a `--privileged` Linux container with working
> bind/overlay mounts and arm64 binfmt (or native arm64)?**
>
> **2. Is the container's bind mount a REAL kernel mount of the checkout —
> carrying real uids, POSIX ACLs and xattrs — rather than a VM file share?**

Question 2 is not a portability nicety, it is a hard gate, and the build now
enforces it (see "Docker Desktop is refused" below).

`--privileged` ([`stages/mkosi.sh::mkosi_invoke`](../lib/stages/mkosi.sh)) is there for the
*other* stage — mkosi building the Debian rootfs (bind/overlay mounts, apt in a
chroot ⇒ `CAP_SYS_ADMIN`) — **not** for assembly.

---

## Shared host tools

Use a dedicated Linux checkout. Single-board plans recreate `mkosi/.staging/<board>` and may probe the local proxy.
Provide Bash, Python 3 with [PyYAML and jsonschema](../ci/requirements-ci.txt), `ar`, GNU `tar`, `flock`, curl ≥ 7.71.0,
`sha256sum`, `xz`, `gpgv` and the Docker CLI for the default plan. Multi-board previews list names only.

**Real RK3588 builds:** install Python ≥ 3.11, `modinfo`, OpenSSL, `jq` (firmware pins), `gpg` (Armbian fingerprints), `gpgv` (signatures),
`gzip`, `zstd` for zstd archives, `dpkg` for version checks, `mkimage`, `sgdisk`, `systemd-repart`, `mkfs.vfat`, `mcopy`, `dd`, `mkfs.ext4`, `tune2fs`, `dumpe2fs`, `debugfs` and `e2fsck`.
Use `/usr/share/keyrings/debian-archive-keyring.gpg` for RAUC sources and `ARMBIAN_APT_KEYRING` for the pinned Armbian file. Keep [first-party and signing inputs](../README.md#quick-start) separate.
**Native mode:** on Debian trixie+ use mkosi ≥ 26, Python ≥ 3.12, `mksquashfs` and host `rauc` supporting verity, `rauc bundle` signing and `rauc info` verification with the matching keyring.
Both modes still use system Docker for RAUC package and source-kernel compilation. Use an authorized host and prebuilt builders.

## Host support matrix

The optional [offline image measurement profile](image-measurement.md) instead
contains privileged mkosi, binfmt, Docker and read-only slot verification mounts
inside one disposable KVM guest. The workstation launcher only handles owned
VM disks, a read-only input capsule, bounded pipes and regular output files.
It requires the documented cgroup/affinity/memory/disk limits and shared host
lock. This profile is implementation-tested with Python stand-ins; a real
network-denial/return/cancellation probe and board builds remain unrun.

| Host | Status | Build mode | Live-tested here | Notes |
|---|---|---|---|---|
| **Ubuntu/Debian (CI)** | ✅ Fully supported | container (native on Debian trixie+) | by parity¹ | Canonical CI builder. |
| **Arch Linux** | ✅ Fully supported | system Docker | ✅ yes | The host this spike ran on. |
| **Fedora/RHEL** | ⚠️ Documented, not CI-verified | container via system Docker | no | Use a lab host or hosted CI if SELinux blocks the build. |
| **macOS Apple Silicon** | ❌ Refused (Docker Desktop) | — | no (no macOS in env) | arm64 is native and the loop limit is moot, but the VM file share carries neither real uids nor ACLs/xattrs — the build refuses the daemon. |
| **WSL2** | ⚠️ Container-only, caveated | container *(native possible)* | no (no Windows in env) | binfmt/WSLInterop collision needs handling. |

¹ The CI builder **is** the pinned `debian:trixie-slim` image
([`ci/Dockerfile`](../ci/Dockerfile)) that every assembly step in
`task-16-host-spikes.txt` ran inside; these assembly tests do not replace shared host prerequisites or prove a full build.

Legend: ✅ = run it as-is · ⚠️ = works for the **container** build with the noted
limitation + workaround; do **not** assume the **native** build works.

---

## Build-host curl prerequisite

All supported build hosts, **including container-mode hosts**, need curl
**>= 7.71.0** for `--retry-all-errors`. Package and RAUC source downloads run
on the host through `lib/stages/fetch.sh` and `lib/stages/rauc-build.sh`;
only the MediaMTX fetch runs in the image chroot. Ubuntu 22.04 hosted runners
provide curl 7.81.0; the pinned Trixie builder containers and candidate chroot
use the curl 8.14.1 package line. Neither container supplies curl to the host.

Older host versions (for example, RHEL 8's 7.61.1 or Ubuntu 20.04's 7.68.0)
reject the option with curl exit 2, followed by a failed-download diagnostic.
Upgrade the host curl before building; there is no compatibility fallback.
See [fetch retry boundaries](build-reproducibility.md#build-fetch-retry-boundary-exists)
for retry timing, provenance and the unchanged verification gates.

## Privileged contract prerequisites

Only on an authorized host with sudo, mount and network namespaces, loop devices, system D-Bus, Avahi, RAUC and a native Debian rootfs. Require all four contracts:

```sh
CERALIVE_RUN_REAL_AVAHI_CONTRACT=required \
CERALIVE_RUN_REAL_RAUC_CONTRACT=required \
CERALIVE_RUN_REAL_KERNEL_STAGE_CONTRACT=required \
CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT=required ./run-tests
```

The kernel-stage leg additionally consumes a pre-exported native Debian rootfs
via `CERALIVE_KERNEL_STAGE_ROOTFS`; see [`kernel-staging.md`](kernel-staging.md).

The host needs passwordless/cached `sudo`, network and mount namespace support,
Avahi plus D-Bus tools, and the RAUC/loop/mount prerequisites described in the
[README test gate](../README.md#full-test-gate). The Avahi harness starts its private D-Bus as the invoking user in the
host network namespace; only Avahi enters the isolated network/mount namespaces.

The Avahi fixture is small and uses a unique, mode-0700 directory under
`/var/tmp`, intentionally independent of `TMPDIR`. libdbus rejects socket
pathnames over 99 bytes, so a disk-backed `TMPDIR` under a long checkout can
make D-Bus exit with `Socket name too long` even though the same command works
under a short path. The harness prints D-Bus stderr on startup failure before
removing its private resources. Do not disable security policy or skip the real
contract to address a pathname-length error. Disk-heavy tests can retain their
disk-backed scratch directory; the Avahi fixture contains no board images.

## Docker Desktop is refused — the bind mount cannot carry a rootfs

### Local container engine

Host-side repo tooling uses `python3 ci/container-engine.py docker …` on Linux.
Select `DOCKER_CONTEXT=default` for the command; the wrapper checks the selected
context and pins `-H unix:///var/run/docker.sock`. It refuses Desktop, alternate
sockets, remote daemons and standalone Podman rather than changing any context
or starting an engine. The system daemon must already be running.

Container creation requires positive `--cpus` and `--memory` limits; `start` and
`exec` require an existing container with both. The CLI gets `/dev/null` as
stdin and starts in a new session without the desktop environment. Do not use
`-t`, `-i`, or stdin attachment even in automation. Redirect to a log to keep
output when running from a terminal.

The only host-access opt-ins go **before** `run`, `create`, `start` or `exec`:
`--allow-privileged`, `--allow-host-devices` (including `/dev` binds),
`--allow-host-namespaces` (PID/IPC), and `--allow-host-network`. The existing
mkosi build opts into privileged operation for its nested image assembly; it
opts into host networking only for the sealed mirror inside the disposable
guest. These flags do not waive resource or terminal rules. Prefer a disposable
guest to a privileged build on a workstation.

Developer shells cannot start BuildKit image creation, even with redirected
input. Use prebuilt builder images. The disposable runner guest retains its
own BuildKit path under the VM limits. On the host, a GitHub-hosted job for
this repository or a protected self-hosted audit or release job may build a
missing builder image only when it has no controlling TTY, no TTY on standard
streams, and neither `DISPLAY` nor `WAYLAND_DISPLAY` set. `GITHUB_ACTIONS=true`
by itself is not sufficient. The workflow-restricted runner group remains
the authorization boundary; the environment checks are not authentication.

A qualifying runner job on the owner's workstation may use only the native
system socket and default Docker driver. Buildx 0.35+ and daemon BuildKit
0.31+ are required for per-`RUN` limits of 4 CPUs and 16 GiB RAM with no
additional swap. These limit build steps, not all daemon activity. The CLI
runs detached with null stdin; the BuildKit path accepts no alternate builder,
insecure entitlements, privileged flags, device or `/dev` mounts. The separate,
existing privileged mkosi assembly opt-in does not apply to cold image builds.
Guest-only daemon commands baked into the approved base stay inside that VM.
Existing inline workflow commands in `kernel-release.yml`,
`real-build-audit.yml`, `release-candidate-build.yml`, and `v2-ci.yml` under
`.github/workflows/` are outside the local wrapper and unchanged.

Do not start Docker Desktop or its VM for base preparation. The repository's
base command only starts QEMU; `provision.sh` starts the system Docker Engine
inside that Ubuntu guest. On Linux the Desktop application can open a graphical
window. The `docker-desktop.service` user unit can start its VM separately
through `/opt/docker-desktop/bin/com.docker.backend`. The preparation
receipt does not show a Desktop launch or establish who started its VM, what
display/console options it had, or whether it displayed anything. The separate
reported Debian login incident involved the system daemon, not the Desktop socket;
the container's starter has not been identified.

`lib/common.sh::assert_container_daemon_supported` reads the daemon's reported
`OperatingSystem` and **dies** when it contains `Docker Desktop`. Both the mkosi
stage (`lib/stages/mkosi.sh::mkosi_invoke`) and the kernel-from-source stage
(`lib/kernel/builder.sh::ensure_kernel_builder_image`) call it, so the refusal
lands at `[2b/9]` or `[5/9]` rather than after a multi-minute compile.

This is empirical, not precautionary. A Docker Desktop daemon on this repo's own
hardware-candidate build failed in two independent ways:

- **It cannot unlink a host-root-owned file, even from a `--privileged` root
  container.** The bind mount is a VM share whose host-side I/O is performed as
  the desktop user. mkosi/cache/`<board>`/`*base.cache` is written as uid 0 by
  the canonical containerized build, and mkosi 26 refuses to reuse a cache tree
  whose owner uid is not its own (`have_cache`) — it deletes it instead, through
  `mkosi.tree.rmtree`, whose `rm -rf` runs `check=True`. Under Docker Desktop
  every unlink is denied and the build dies in a wall of

  ```
  rm: cannot remove '/work/work/mkosi/cache/rock-5b-plus/debian~bookworm~arm64~base.cache/etc/ucf.conf': Permission denied
  ```

  That path exists in no filesystem an operator can inspect, which is what makes
  the failure so hard to read: the **leading** `/work` is mkosi's own sandbox
  remapping (`mkosi.run.workdir()` = `/work` + the absolute in-container path)
  and the **second** is this pipeline's `-v "${PIPELINE_DIR}:/work"` mount.
- **The same share supports no POSIX ACLs or xattrs**, and mkosi extracts every
  subimage with `tar --acls --xattrs`, so the base layer dies with
  `acl_set_file_at: Cannot set POSIX ACLs … Operation not supported` before a
  single package is installed.

Both reproduce in three commands against a scratch directory: create a tree as
root under a **native** daemon's bind mount, then try to remove it from a
`--privileged` container on the Docker Desktop daemon.

**Do not "fix" this by chowning the cache to the invoking user.** mkosi's uid
check would then reject the cache on every subsequent containerized run: a
permanently cold base layer wearing the costume of a repair. The cache must stay
inside ONE privilege domain, which is what
`lib/stages/mkosi.sh::assert_cache_privilege_domain` asserts — see below.

## The mkosi cache lives in ONE privilege domain

The containerized build runs mkosi as uid 0; a `MKOSI_NATIVE=1` build runs it as the
invoking user. Each produces a cache only its own domain owns, and mkosi will
not reuse the other's. `assert_cache_privilege_domain` is checked before mkosi
starts on both paths:

| Situation | Behaviour |
|---|---|
| cache absent | proceed |
| owner uid == the uid mkosi will run as | proceed (warm cache) |
| container path (uid 0) meets a user-owned cache | **warn** — root can discard it; the cost is one cold base layer, stated in the log rather than hidden |
| native path meets a root-owned cache | **die** — mkosi cannot remove it and would fail mid-build; the message names `sudo rm -rf <cache>` and the privileged-container equivalent |

Alternating modes used to discard the shared base cache. `lib/paths.sh` now
selects separate `mkosi/cache/<BOARD_ID>/container` and `native` leaves. The Orange manifest uses `orangepi5-plus`, not the plan stem `orange-pi-5-plus`.
The ownership checks still apply inside each leaf.

---

## Persistent Debian APT cache on build hosts

Before startup on an authorized Linux runner, restrict incoming TCP 3142 to trusted build hosts at the firewall.
Compose publishes `3142:3142`, not just loopback. Install the Compose plugin, then run
`DOCKER_CONTEXT=default ./dev-cache up` from this checkout. It uses the guarded
system socket during runner provisioning as well. The image is pinned by OCI digest and stores downloaded
packages in the `apt-cache` named volume; `./dev-cache down` stops the service
without deleting the volume. `./dev-cache status` reports the listener and report
page. On an always-on runner the Compose service's `restart: unless-stopped`
restores it after daemon reboot; start it once during provisioning, not inside a
per-build job.

The build probes loopback within one second when `CERALIVE_APT_PROXY` is unset,
logs the choice, and falls back to direct acquisition when absent. Explicit
`CERALIVE_APT_PROXY=off` disables it. The host-side fetcher uses HTTP proxy
options with `Acquire::https::Proxy=DIRECT` (apt's https method otherwise inherits
the http proxy and would CONNECT first-party mTLS through the cache); Dockerfile APT uses build args and the host-gateway mapping; the runtime
postinst remaps Debian HTTPS sources through apt-cacher-ng's `HTTPS///` URL
format for every apt call in the runtime layer, via an exported `APT_CONFIG` that
points at a `/tmp` source directory. The cache verifies upstream TLS, while APT
still verifies the Debian archive signature. Nothing under `/etc/apt` changes and
the `/tmp` directory is removed when the layer exits: installed `debian.sources`
remains the exact HTTPS deb822 payload on the device. The first-party
`apt.ceralive.tv` source retains its direct mTLS transport.

Check `DRY_RUN=1 ./build rock-5b-plus` both with the service up and down to
confirm the chosen proxy/direct path before a real build. The plan does not
execute mkosi postinstall; a real-build audit is required to prove runtime
acquisition on a particular runner.

## Protected production-candidate runner

The developer matrix above describes functional portability. The protected
GitHub release candidate has a narrower, fail-closed resource contract: a native
Linux Docker daemon on the `default` context and socket, at least 16 GiB visible
to Docker, at least 16 GiB current `MemAvailable` + `SwapFree`, and at least
24 GiB free on both the checkout and Docker-root filesystems. Docker Desktop is
refused here and for local development.

The host also needs `xz` from `xz-utils`. Image construction and preflash checks
finish on the uncompressed sparse raw; candidate sealing then runs `xz -T0 -6`
on the host and fails closed if the compressed stream does not reproduce the raw
SHA-256. This is a release-transport requirement, not a package added to the
device image.

The workflow exports `DOCKER_CONTEXT=default`, so an interactive `docker context
use desktop-linux` cannot redirect the runner service. It then runs:

```bash
DOCKER_CONTEXT=default GITHUB_WORKSPACE="$PWD" ./ci/check-builder-resources.sh
```

Run that command from the checkout before a manual production-path proof. A
failure is actionable resource/topology evidence; do not compensate by extending
workflow timeouts or skipping verification.

The runner workspace is persistent, but rootful mkosi output is not allowed to
survive as an obstacle to the next clean checkout. Before `actions/checkout` and
again in an `always()` step after cache save, the release workflow uses the
digest-pinned Debian cleanup image with networking disabled to remove only
`mkosi/build`, `mkosi/cache` and `.mkosi-workspace`. Release secrets and temporary roots use a separate step. The pre-checkout pass recovers when a host
or runner interruption prevented the prior post-run pass. Do not broaden this
allowlist: `.staging`, `images`, `candidate`, source, and trust inputs are not
runner-cleanup targets.

The same restrictive runner umask also makes checkout and `.staging` ancestors
mode `0700`. The containerized build therefore mounts the verified BSP and
first-party consumer directories directly at dedicated read-only paths. Do not
route mkosi package inputs back through `/work/mkosi/.staging`: its unprivileged
repository indexer cannot traverse those private ancestors and will produce an
empty local package index. The platform postinstall must remain non-chrooted so
mkosi exposes `mkosi-install`; raw `apt-get` uses the image's persistent APT state
and cannot resolve packages from mkosi's ephemeral `file:/repository`.

---

### Scheduled real-build audit: Debian TLS on the runner (2026-09-23)

The scheduled audit runs on the same native-Linux builder but is **not** a
required PR check. Runs
[`35626350745`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35626350745)
and [`35669090715`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35669090715)
reached runtime postinstall and then failed direct `apt-get update` against
`deb.debian.org` with `certificate verify failed`; their post-job bare `rm -rf`
also failed on root-owned mkosi cache files. Audit run
[`35852947598`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35852947598)
reproduced the TLS failure after containerized cleanup cleared those paths.
The runtime-chroot capture at the **first** failed apt acquisition recorded:

- `date -u`: Wed Sep 23 11:27:57 UTC 2026. The CA bundle existed and was
  nonempty (`224449` bytes). The bootstrap's earlier direct apt probe printed
  “validates … skipping”, but apt can return exit 0 even when it reports failed
  index fetches, so that message is not proof of a working direct apt TLS path.
- Direct `openssl s_client -4 -connect deb.debian.org:443 -servername
  deb.debian.org -verify_hostname deb.debian.org -verify_return_error` reached
  `151.101.194.132`: TLS 1.3, `Verification: OK`, verified hostname, leaf
  `CN=cdn-fastly.deb.debian.org`, issuer Let's Encrypt `YR2`, valid Aug 9–Nov 7.
  No TLS-rewriting middlebox was observed on this IPv4 route.
- The equivalent `-6` connection failed with `Network is unreachable` before
  a certificate was presented. But apt's failed attempts reported **IPv4** Fastly
  addresses (`151.101.*.132`), so unavailable IPv6 does not explain apt's
  certificate-verification failure. Eight direct apt retries all failed.

The failure is therefore on the runner's **direct apt HTTPS acquisition path**,
not a missing CA store, a wrong clock, a demonstrated intercepted TLS peer, or
an IPv6-only apt route. OpenSSL success alone does not identify the precise
libapt/GnuTLS rejection; do not invent an issuer or disable verification. The
audit now brings up the digest-pinned apt-cacher-ng service and **requires** its
report endpoint before the build. It pins `CERALIVE_APT_PROXY` to the local
listener for this job, so loss of the cache fails closed rather than reverting
to direct apt. The first cache startup failed on this runner because the checkout's
restrictive umask made `ci/apt-cache/ceralive.conf` unreadable to the container's
unprivileged apt-cacher-ng process (runs `35856518948`, `35856704302`). The audit
copies only this public config to a mode-0644 file under `RUNNER_TEMP`, mounts
that copy, and removes the copy after the job; local Compose users retain the
default checked-out config. Run
[`35856946523`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35856946523)
then proved the cache healthy and the runtime remap active, but its nested mkosi
postinstall failed to resolve `host.docker.internal` on every apt attempt. The
outer builder gets that name via Docker `--add-host`; mkosi mounts the target
rootfs over `/etc` inside its sandbox, hiding the outer `/etc/hosts`. With
`--with-network=yes` the sandbox keeps the network path but not the alias. The
builder therefore resolves the host-gateway mapping to an IPv4 literal **before**
invoking mkosi, then forwards that build-only URL through the existing
`CERALIVE_BUILD_APT_PROXY` environment contract. A missing mapping aborts the
build, never falls back to direct acquisition. Do not substitute the runner's
default-route address: the required address is Docker's *host-gateway mapping
inside the builder*, not an inferred runner route. A local mkosi-sandbox probe
with an empty `/etc/hosts` reached the live cache at the mapped IPv4 address;
the scheduled audit still needs two consecutive successful end-to-end receipts.
The existing runtime-only Debian `HTTPS///` remap moves the
upstream TLS leg to apt-cacher-ng, while Debian archive signatures and package
digests remain checked and the installed HTTPS source remains unchanged. The
first-party mTLS fetch stays DIRECT. A run proving the remapped install works
is required before this is called resolved.

Run
[`35889225710`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35889225710)
(head `86bc968`) established that the literal gateway is reachable from the
actual runtime chroot: all three `InRelease` files were acquired through
`172.17.0.1:3142`, but apt reported `sqv` exit 123. The decisive probes ran
**inside the failing chroot**, not in a reconstructed rootfs:

- [`35896791171`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35896791171):
  root's `sqv` verified three signatures on the cache-fetched Debian
  `InRelease`; `_apt` could not even launch `sqv --version` (`Permission
  denied`). The reported 123 was apt's subprocess launch failure, not a bad
  signature or an `sqv` signature-rejection exit code.
- [`35899522292`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35899522292):
  `/usr` was root-owned mode **0700**, despite `/usr/bin/sqv` mode 0755 and
  the Debian keyring mode 0644. `_apt` could not launch even `/usr/bin/true`;
  root still verified the same signed index. The local arm64 replay had used a
  pre-existing, traversable `/usr`, explaining its disagreement with CI.

Before the runtime's first apt transaction, the build now restores only `/usr`
to standard mode 0755 and checks that `_apt` can execute. A local arm64
reproduction with `/usr=0700` failed `_apt` execution and passed after the
helper ran. Neither apt authentication nor the installed HTTPS `debian.sources`
is relaxed. Run
[`35902300468`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35902300468)
then completed the signed Debian update and runtime package installation, installed
all 15 first-party packages, verified the boot artifacts and populated both rootfs
slots (20/0/0 parity). This is the real-run receipt that the `sqv` boundary is
repaired; it is **not** a green audit.

That run failed later while signing the RAUC bundle: OpenSSL CMS verification
with `-purpose smimesign` returned `Verify error: unsuitable certificate purpose`
for the CI-provided release leaf. The separate, locally provisioned production
leaf in `cert-work/rauc/` was inspected on 2026-09-23: its actual EKU is
`emailProtection, codeSigning`, and `openssl verify -purpose smimesign` succeeds
through the existing intermediate to the existing root. The intermediate's
private key is locally available, and **no new leaf was needed** — the correctly
purposed one already existed. The Actions secret `RAUC_RELEASE_PKI_TAR_B64` still
held a pre-2026-07-18 codeSigning-only leaf, so it was rotated on 2026-09-23
19:17:56Z to the current production PKI. The public root is unchanged at
`b7ff3c7b…`, so the baked device keyring is untouched. The audit preflights the
supplied leaf against that root for both S/MIME and code-signing purposes before
spending time on a real build; the pre-rotation secret was refused by exactly
that gate in run
[`35908288341`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35908288341),
and the test drives a valid, codeSigning-only negative fixture against the same
check. Never weaken CMS verification or use the non-production test fixture here.
**The audit has since passed twice consecutively.** Runs
[`35908389533`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35908389533)
and
[`35911623365`](https://github.com/CERALIVE/image-building-pipeline/actions/runs/35911623365)
each built the full production-mode image at `6614ada`; the bundle was signed by
the rotated leaf and its `leaf -> intermediate -> root` chain verified before the
run sealed the artifact.

## Per-host detail

### Ubuntu/Debian (CI baseline) — ✅ fully supported

The reference platform. The canonical build runs `mkosi` inside the pinned
trixie builder; host curl, firmware tools and the build inputs above still apply.

**Exact requirements**

| Requirement | Minimum | Why |
|---|---|---|
| System Docker Engine | Docker 23+ for builder-image creation on authorized runners | runs the builder `--privileged` |
| Kernel | any maintained 5.x+ | overlayfs + binfmt_misc |
| `qemu-user-static` + `binfmt-support` | distro current | arm64 emulation (host-side, **F-flag**) |

```bash
sudo apt-get install -y qemu-user-static binfmt-support
# confirm the F (fix-binary) flag — required so emulation works inside containers:
grep -A2 '^enabled' /proc/sys/fs/binfmt_misc/qemu-aarch64   # flags: ... F
./build rock-5b-plus
```
For [native mode](#shared-host-tools) on Debian **trixie+**, also install mkosi ≥ 26, Python ≥ 3.12,
`mksquashfs` and a verity-capable `rauc` for signing and verification before `MKOSI_NATIVE=1 ./build rock-5b-plus`.


---

### Arch Linux — ✅ fully supported (live-tested)

The host this spike ran on. Docker 29.5.2, systemd 260, kernel 7.0.11. All four
assembly primitives passed inside the trixie builder, privileged **and**
unprivileged.

**Exact requirements**

```bash
sudo pacman -S docker
# arm64 binfmt with the F-flag (one of):
sudo pacman -S qemu-user-static qemu-user-static-binfmt   # extra/community
sudo systemctl restart systemd-binfmt        # register the handlers
grep flags /proc/sys/fs/binfmt_misc/qemu-aarch64    # must contain F
./build rock-5b-plus
```

Caveat: ensure the binfmt handler carries the **F** flag (the
`qemu-user-static-binfmt` package / `systemd-binfmt` registers it as `PF`). A
handler registered *without* F will not fire inside the build container.

---

### Fedora/RHEL

Install system Docker Engine or your distro's Moby packages where authorized.
Use its system socket at `unix:///var/run/docker.sock`, select
`DOCKER_CONTEXT=default`, and provision prebuilt builder images. Docker Desktop,
standalone/rootless Podman, and its Docker CLI shim are not supported. For arm64
builds, confirm `qemu-aarch64` is registered with the binfmt `F` flag.

This setup is not CI-verified on Fedora/RHEL. If system Docker is unavailable or
SELinux denies the checkout bind mount, build on an authorized Linux lab host
or use hosted CI rather than bypassing the launch guard or disabling SELinux.

---

### macOS Apple Silicon (Docker Desktop) — ❌ refused

> **Status changed.** This section previously read "⚠️ container-only, caveated —
> should work" on the strength of documented Docker Desktop behaviour plus the
> loop-free proof from the live Linux run. That reasoning covered loop devices
> and architecture and never touched the file share, which is where the build
> actually breaks: Docker Desktop's VM share carries neither host uids nor POSIX
> ACLs/xattrs, and this pipeline needs both. `assert_container_daemon_supported`
> now refuses the daemon outright — see "Docker Desktop is refused" above for the
> two observed failures. Everything below about loop devices remains accurate and
> is retained, because it explains what is NOT the problem.

Docker Desktop runs containers inside a Linux VM (Virtualization.Framework /
LinuxKit). There is **no native build path** — macOS is not Linux, so
`MKOSI_NATIVE=1` mkosi is impossible. Use an authorized Linux builder instead.

**What's actually fine**

- **arm64 is native.** The device target is `arm64`; Apple Silicon is arm64, so
  `--architecture=arm64` runs **natively in the VM — no qemu emulation at all.**
  The binfmt question simply doesn't arise for the default board builds.
- **Assembly is loop-free** (steps [A]–[D]), so the well-known Docker-Desktop
  loop limitation below never bites CeraLive.

**The precise limitation (and why it doesn't block us)**

In a `--privileged` container on Docker Desktop, `losetup -f -P <img>` creates
`/dev/loop0` but **does not populate the per-partition nodes** `/dev/loop0pX` —
the VM kernel doesn't propagate device-hotplug uevents into the container's
`/dev` (docker/for-mac#5967, moby/moby#27886). Builders that *mount partitioned
loop images* (pi-gen, `armbian/build`) break here. **CeraLive never does that** —
`assemble-disk.sh` writes a flat file with `mkfs.ext4 -d` + `mcopy` + `dd`, so
there is no `loop0pX` to miss.

*Workaround for the limitation itself* (only if a future step ever needs a
partitioned loop mount — today none do): scan + `mknod` the partition nodes by
hand, or run `losetup` in a throwaway side-container; see
`task-16-host-spikes.txt` references. **Not required for the current pipeline.**

**Bottom line:** refused. The target arch being native and assembly being
loop-free are both true and both beside the point — the blocker is the VM file
share, which cannot represent the root-owned, ACL/xattr-bearing Debian rootfs
that mkosi builds. An M-series Mac needs a real Linux VM with a genuine
filesystem. Run the build on that Linux host, not against a remote Docker socket.

---

### WSL2

> **Not validated in this environment** (no Windows/WSL2 host reachable).
> Derived from the WSL2 kernel feature set + the loop-free proof.

WSL2 runs a **real Microsoft-built Linux kernel**, so it is much closer to a
native Linux host than macOS is. For a container build use system Docker
installed inside the WSL distro, not the Docker Desktop backend or Podman.
The `MKOSI_NATIVE=1` path requires a distro with mkosi ≥ 26.

**What's fine**

- **Loop devices exist.** The WSL2 kernel ships `/dev/loop0..7` + `/dev/loop-control`
  built-in since ~5.x (e.g. `5.15.90.1-microsoft-standard-WSL2`). `modprobe loop`
  "fails" only because it is compiled-in, not a module — the nodes are present
  (microsoft/WSL#4980). Irrelevant to us anyway (assembly is loop-free), but it
  means even loop-dependent tooling works in WSL2, unlike macOS.
- **mount/overlay** in a privileged container works (real kernel).

**The precise caveat — binfmt arm64 vs WSLInterop**

arm64 builds on WSL2 (x86 Windows host) need `qemu-aarch64` registered with the
**F** flag. WSL2's `binfmt_misc` is shared/owned by `WSLInterop` (runs Windows
`.exe`) and `systemd-binfmt` will **wipe other handlers** when a systemd-enabled
distro starts/stops — so a freshly-registered `qemu-aarch64` can silently
disappear (systemd/systemd#28126, microsoft/WSL#8843, #12013, #14443). A handler
registered *without* F also won't fire inside the build container/chroot.

*Workarounds* (pick what fits):

```bash
# 1) Let qemu register with the F flag and keep it from being wiped:
sudo apt-get install -y qemu-user-static binfmt-support
# 2) If systemd-binfmt keeps clearing it, in /etc/wsl.conf:
#      [boot]
#      protectBinfmt=false
#    then: wsl --shutdown   (restart the distro)
# 3) Or pin qemu last so it survives:
#      /etc/binfmt.d/zz-qemu-aarch64.conf  with the :...:F registration string
grep flags /proc/sys/fs/binfmt_misc/qemu-aarch64   # confirm 'F' after restart
```

**Required versions / settings**

| Requirement | Setting |
|---|---|
| WSL | WSL 2 (`wsl --set-default-version 2`); kernel ≥ 5.15 |
| Distro | for `MKOSI_NATIVE=1`: Debian **trixie+** with mkosi ≥ 26, Python ≥ 3.12 |
| Runtime | System Docker inside the distro, using `unix:///var/run/docker.sock` and prebuilt builder images |
| binfmt | `qemu-user-static` **with F flag**, surviving `systemd-binfmt` (above) |

```bash
# WSL2 — container build (x86 host emulating arm64 via qemu F-flag):
./build rock-5b-plus
```

**Bottom line:** closer to native Linux than macOS; loop + mount + overlay all
present; the one real gotcha is keeping the arm64 binfmt handler alive past
`systemd-binfmt`/WSLInterop. Flagged *caveated* because it is not yet reproduced
on hardware here and the binfmt collision is environment-specific.

---

## How to reproduce the spike on your host

Historical example only. The spike used the former `v2` layout, not this checkout.
Do not run the transcript as current setup. For a new plan use the [quick start](../README.md#quick-start).

```text
# 1) Does the assembly run loop-free in an UNPRIVILEGED container? (the key test)
DOCKER_CONTEXT=default python3 ci/container-engine.py docker run --rm \
  --cpus=2 --memory=2g -v "$PWD":/repo:ro debian:trixie-slim bash -euo pipefail -c '
  apt-get update -qq && apt-get install -y --no-install-recommends \
    systemd-repart e2fsprogs dosfstools mtools gdisk coreutils >/dev/null
  cp -r /repo/v2 /tmp/v2
  bash /tmp/lib/assemble-disk.sh verify            # sgdisk + repart geometry
  mkdir -p /tmp/t/etc && echo hi >/tmp/t/etc/hostname
  bash /tmp/lib/assemble-disk.sh build --output /tmp/x.img \
    --total-mb 8192 --single-slot --rootfs-tree /tmp/t --bootloader-adapter efi
'
# All steps PASS with no /dev/loop* => your host can assemble CeraLive images.

# 2) Confirm arm64 binfmt has the F flag (needed on non-arm64 hosts):
grep flags /proc/sys/fs/binfmt_misc/qemu-aarch64    # must contain 'F'
```

A pass demonstrated loop-free assembly primitives only. It did not test bind-mount fidelity,
privileged mkosi or a complete image. Check binfmt for cross-architecture builds.

---

## See also

- [`dev-loop.md`](dev-loop.md) — the canonical containerized build path + native opt-in
- [`ci/Dockerfile`](../ci/Dockerfile) — the pinned trixie builder (mkosi 26)
- [`mkosi/mkosi.conf`](../mkosi/mkosi.conf) (§28-29) — binfmt/qemu-user-static cross-arch note
- [`lib/assemble-disk.sh`](../lib/assemble-disk.sh) — the loop-free Stage-4 assembler
- Historical host spike: `task-16-host-spikes.txt` (external evidence, not shipped here).
