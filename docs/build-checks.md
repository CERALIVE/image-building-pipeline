# Build checks and artifact identity

[Image builder](../README.md) · [Host requirements](../README.md#build-requirements-at-a-glance) · [Safe preview](../README.md#quick-start)

## Reproducible builds

Real builds also emit a fail-closed per-package lock next to the rootfs tar:
`<timestamp>.packages.lock.json`. It records installed package identities,
verified Debian/fetch digests, generated `libv4l-0` bytes and source-built
kernel provenance. Debian snapshot pinning is not enabled; the apt 3.0.3 TLS
probe and the lock's limits are in [`docs/build-reproducibility.md`](build-reproducibility.md).

[versions.yaml](../versions.yaml) records fetch provenance. [First-party Debian versions](../manifests/first-party-deb-versions.txt)
select exact packages; architecture-specific entries override generic versions. See
[pin and credential history](first-party-pin-currency.md#package-migration-evidence).

### Filesystem timestamps and versions

With fixed source, package and filesystem inputs and `SOURCE_DATE_EPOCH`, the ext4 rootfs content is
reproducible **except** for `/etc/ceralive/image-version`: every build writes its
actual UTC postinstall time there as one `YYYYMMDDTHHMMSSZ` line (mode 0444),
independent of `SOURCE_DATE_EPOCH`.

The separate
`/etc/ceralive/image-build-commit` git SHA identity marker and its consumers are unchanged.
Neither marker is an OS release version. Only a deliberate real build with
`CERALIVE_OS_RELEASE_VERSION=YYYY.MINOR.PATCH` writes
`/etc/ceralive/os-release-version` as one newline-terminated CalVer line (mode
0444); ordinary CI/dev builds leave that file absent.

This fills the
dpkg-comparability gap found by CeraUI's OS-update-agent consumer: only the
CalVer stamp can be compared with a channel manifest's CalVer `version`.
The production release workflow sets this variable from the validated version
input in the release process.

The hardware-candidate wrapper sets it only from its required explicit
`--os-release-version` flag; this is not a release-cutting or publishing step.
The lagged mirror's `sync-receipt.json` records this stamp in its existing
`image_version` field so CeraUI displays the mirrored OS release rather than a
build commit.

An absent, unreadable or malformed stamp falls back to the booted
slot's RAUC bundle version; the five-key receipt shape is unchanged. Receipt file
and parent-directory fsync must succeed before the mirrored slot is marked good.

A signed verity `.raucb` is **not bit-reproducible**. Native RAUC metadata varies between signings.
Compare the normalized build plan separately from the artifact. For a hardware candidate,
check [stamp and slot requirements](RELEASE-PROCESS.md#candidate-identity-and-slot-bytes)
and [preflash boundaries](hardware-gated-completion.md#rock-candidate-verification-boundaries).

## Full test gate

`./run-tests --list` prints the full default file list without running it.
Hosted CI partitions that list across four isolated runners with
`CERALIVE_CI_SHARD=1` through `4`. Leave it unset locally. Add each new default
file to both `tests/registry.tsv` and `tests/ci-shards.tsv`.
See [shard checks and reruns](agents/key-facts.md#hosted-test-shards-exists).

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
CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT=required ./run-tests`.

It creates the
ignored, NON-PRODUCTION RAUC signing fixture on demand; production builds must
still provide `CERALIVE_RAUC_PKI_DIR` and `RAUC_KEYRING_FILE` explicitly. The kernel-stage leg also needs
`CERALIVE_KERNEL_STAGE_ROOTFS`, a pre-exported native Debian rootfs; see
[`docs/kernel-staging.md`](kernel-staging.md).

The real-Avahi leg uses private
network namespaces and D-Bus sockets to prove simultaneous first boot and
late-network-merge reconciliation without touching the host publication.
The real RAUC GPT fixture settles udev metadata after formatting before reading
PARTLABELs, with a ten-second deadline.

Failed commands and GPT service/client
logs are printed on failure; the default rootless transition tests cover the
metadata race and negative controls.

The Avahi harness keeps its small, private fixture under `/var/tmp` regardless
of `TMPDIR`: libdbus rejects socket paths longer than 99 bytes, so a long
checkout-relative scratch path can prevent the private bus from starting.
Disk-heavy suites still honor their own scratch configuration. See
[`Privileged contract prerequisites`](host-support.md#privileged-contract-prerequisites).

All four default to `skip` so a developer machine is never mounted on
unexpectedly, and CI sets each to `required`. Avahi, RAUC and kernel staging gate their respective real contracts.
Privilege drop is narrower: it governs only the BSP and first-party
package-index probes in `tests/mkosi-package-staging.test.sh` that must run
`find` as a different, unprivileged UID (via `runuser` as real root, or
passwordless `sudo`).

Those probes always run when that privilege IS available,
whichever value is set — `skip` only decides that a genuinely unavailable probe
reports `SKIP` instead of failing, while `required` makes its absence fatal. The
rest of that file needs no privilege and always runs, which is why it stays in
the always-run `default-shell` set rather than being reclassified `opt-in`.

When GNU parallel is available, Bats files run in parallel but cases within each
file stay serial; tests that share the build staging tree also use file locks so
CI concurrency cannot alter their assertions. The real-RAUC harness uses RAUC's
supported boot-slot override for its synthetic file-backed slots, so CI does not
depend on the runner's boot device.

The CI Bats job builds RAUC 1.15.2 from the
image's pinned source, caches the install, and installs its CLI, systemd unit
and D-Bus activation/policy files instead of Ubuntu's older `rauc`/`rauc-service`
pair. It verifies the executable version and reloads the system bus policy
before the required real-RAUC contract; it does not substitute a session bus or
skip the service check.

Standalone DRY_RUN build-plan jobs also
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
`/etc/ceralive/debug-image` is baked as the marker.

The flag is validated before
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
For image builds, the [BSP pin list](../manifests/armbian-bsp-deb-versions.txt)
selects its exact version and the [content pin](../manifests/armbian-firmware-content.json)
binds the archive bytes.

Kernel-only builds take the version from the content
pin instead. Use [`ci/armbian-bsp-pin-diff.py`](RELEASE-PROCESS.md#armbian-bsp-package-pin-promotion)
to review proposed replacements. Both RK3588 content
ceilings are **3.5 GB**; x86 remains **1.5 GB**.

Each populated 4096 MiB RK3588 slot
must also retain **512 MiB available (`bavail`) bytes** and
`max(ceil(total_inodes/10),20000)` free inodes. Assembly and preflash enforce the
same assertion. Bluetooth roots survive the consumer-based prune, with exactly
two reviewed future-hardware static-firmware gaps.

See
[`Full firmware and populated-slot safety`](bluetooth-firmware-closure.md)
for the check commands, exceptions and validation boundary. The 2026-09-15 Rock
RGA candidate completed a full image build and boot with this firmware closure;
new-adapter validation is separate and is not implied by that result.

### Measurement and enforcement

The current baselines come from independently verified production rootfs
measurements on 2026-12-11 with kernel `7.2.0-ceralive9`: ROCK 5B+
**2,173,245,440 B**, Orange Pi 5+ **2,171,883,520 B**. Both passed the unchanged
3.5 GB absolute gate. Neither is a signed candidate or hardware qualification.
See the artifacts, hashes and populated-slot results in
[`docs/size-notes.md` §4](size-notes.md#4-relative-size-regression-tracking-task-6).

For full device builds, `lib/measure-size.sh` runs at `[6c/9]` between normalized-tar emit and parity.
If the release guard rejects a non-shipping kernel variant, the size is reported, not enforced;
that artifact cannot ship. A debug package delta alone skips only the relative baseline comparison.

For a releasable kernel, if the rootfs content's
apparent size exceeds its **per-board ceiling** the build fails there, so no `.raw` and no `.raucb`
are produced. A `DRY_RUN=1` plan-only run never reaches it, and an
`INSTALL_BOOT_BSP=0` parity build skips it with a warning (a kernel-less rootfs is
not the shipped image).

It is not architecture-gated — every shipped board carries a
real ceiling. See [`docs/size-notes.md`](size-notes.md) for the wiring
 (§10) and the levers applied (locale strip, final-layer doc prune, firmware audit, Mesa
software-GL prune).

[Retired 1.5 GB measurements](size-notes.md#historical-slim-package-measurements-retired-rk3588-15-gb-placeholder) are not current limits.
