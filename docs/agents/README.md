# Pipeline agent reference

[Entry rules](../../AGENTS.md). Read the applicable contract before editing its subsystem.

Use the relevant row below. Historical findings are evidence for their stated versions only. For [other-slot verification](key-facts.md#verified-local-slot-mirror), read through the mirror tests. The [superseded entry table](entry-history.md) is for history only. The update-system integration contracts are carried into their owning sections; source/host-test evidence never implies a newly released or board-qualified image.

| Original heading | Preserved file | Governed paths / scope |
|---|---|---|
| CI SECURITY [PARTIAL: runner settings and live probes pending] | [ci-security.md](ci-security.md) | `.github/workflows/`; `tests/workflow-security-contract.test.sh`; runner registration and contributor checks |
| Overview (preamble) | [overview.md](overview.md) | `docs/uvc-package-migration.md` |
| ROLE IN THE GROUP | [role-in-the-group.md](role-in-the-group.md) | Repository role, layout and contribution scope |
| STRUCTURE | [structure.md](structure.md) | Repository role, layout and contribution scope |
| WHERE TO LOOK | [where-to-look.md](where-to-look.md) | `docs/dev-loop.md`; `manifests/target-release.env`; `lib/shared/target-release-lib.sh::target_release_load`; `ci/check-suite-literals.sh`; `tests/target-release-derivation.test.sh`; `lib/stages/<stage>.sh`; `lib/build-kernel.sh`; `lib/kernel/{config,checkout,builder,package}.sh`; `manifests/families/rk3588.yaml`; `lib/resolve.py::resolve_default_variant`; `tests/variant-contract.bats`; `manifests/kernel/rk3588-edge.fragment` |
| KEY FACTS | [key-facts.md](key-facts.md) | `ci/check-first-party-pins.py`; `manifests/first-party-releases.json`; `manifests/first-party-pin-overrides.json`; `docs/first-party-pin-currency.md`; `tests/healthcheck-boot-marker.bats`; `tests/apt-mtls-and-dedupe.test.sh`; `tests/real-avahi-hostname-contract.sh`; `tests/runtime-services.bats`; `tests/mkosi-contract.bats`; `docs/bluetooth-firmware-closure.md`; `tests/variant-contract.bats`; `docs/kernel-build-from-source.md` |
| ADD-ON SUBSYSTEM [EXISTS] | [add-on-subsystem.md](add-on-subsystem.md) | `manifests/schema/addon.schema.json`; `lib/app-layer/sysext.sh`; `lib/upload-addons.sh`; `docs/addon-sysext-refresh.md`; `mkosi/runtime/`; `docs/ssh-hardening.md`; `lib/parity-check.sh`; `/usr/lib/systemd/system-preset/80-mkosi-ssh.preset`; `tests/ssh-enablement-contract.test.sh`; `tests/systemd-ordering-cycle.test.sh`; `ci/uart-provision-ssh.sh`; `tests/uart-console-path.test.sh` |
| KIOSK STACK | [kiosk-stack.md](kiosk-stack.md) | `manifests/kernel/required-symbols.list`; `manifests/families/rk3588.yaml`; `docs/cog-display-addon.md`; `docs/kiosk-display.md §7`; `docs/kiosk-display.md §3` |
| ANTI-PATTERNS | [anti-patterns.md](anti-patterns.md) | `manifests/target-release.env`; `ci/check-suite-literals.sh`; `mkosi/mkosi.conf`; `tests/dongle-netns-retirement.test.sh`; `ci/fetch-rk3588-loader.sh`; `manifests/kernel/required-symbols.list`; `ci/build-hardware-candidates.sh`; `lib/orchestrate.sh`; `tests/fixtures/gpt-baseline/*.gpt`; `tests/manifests/fixtures/vendor-baseline/*.params`; `tools/gen-hdmirx-edid.py` |
| KNOWN ISSUES / DEFERRED | [known-issues-deferred.md](known-issues-deferred.md) | `docs/DEFERRED.md`; `mkosi/mkosi.conf`; `manifests/boards/orange-pi-5-plus.yaml`; `tests/manifests/fixtures/vendor-baseline/orange-pi-5-plus.params`; `mkosi/customize/networking-srtla.sh`; `ci/postinst-drift-check.sh`; `lib/parity-check.sh`; `tests/dongle-netns-retirement.test.sh`; `docs/cog-display-addon.md §7` |

## Specialist routes

| Task | Owner and checks |
|---|---|
| ARP | `mkosi/customize/postinst.d/networking.sh` |
| `run-tests`, registry, CI shards and receipts | [Suite ownership](key-facts.md#hosted-test-shards-exists); `tests/ci_shards_test.py` |
| Hostname reconcile and Rock recheck logging | [Polling services](key-facts.md#polling-services); `tests/runtime-services.bats` |
| CeraUI build stamps across OTA, APT and rollback | [Migration contract](key-facts.md#ceraui-build-stamps); `tests/ceraui-build-stamps.test.sh` |
| Factory-only data expansion and existing OTA media [PARTIAL] | [Partition contract](../partition-contract.md#8-change-control), [qualification](../factory-storage.md) |
| Feature sysext generation, signing and publishing | [ADD-ON SUBSYSTEM [EXISTS]](add-on-subsystem.md) |
| Reusable kernel boot staging, board-boot.json and root/tar verification [EXISTS] | [Kernel mapping](../kernel-build-from-source.md#4-the-dtb-install-mapping) |
| Family kernel-only builds, fingerprints and shared Bluetooth/UHID closure checks [EXISTS] | [Kernel-only lane](../kernel-build-from-source.md#kernel-only-build-lane-exists) |
| Immutable kernel versions, APT image reuse and signed OS kernel floors [EXISTS] | [Artifact reuse](../kernel-build-from-source.md#released-kernel-reuse-exists); [channel publishing](../RELEASE-PROCESS.md#signed-channel-publishing-ceraui-os-agent) |
| Immutable kernel candidates, suite verification and owner-approved single-job KVM runners [PARTIAL: settings/publication manual] | [Kernel release runbook](../kernel-release.md) |
| Isolated offline image/rootfs measurement, host metadata discovery and bounded uncredentialed BSP redirects [PARTIAL: real VM/build qualification pending] | [Image measurement](../image-measurement.md); `ci/discover-image-metadata.py`; `tests/image-route.bats`; `tests/capsule-producer.bats` |
| Fork CI, image-builder admission, owner-only jobs and runner registration [PARTIAL: group/move/probes owner-gated] | [CI security contract](ci-security.md) |
| Kernel activation, boot identity, durable overlays/quarantine and owner-gated capability [PARTIAL] | [Activation lifecycle](../ota-activation.md) |
| First-boot WiFi [PARTIAL]: systemd setup and join, brand lock, notice and fail-soft mark | [Portal contract](add-on-subsystem.md); [flow and brand refresh](../wifi-provisioning.md) |
| Kiosk display and input stack | [KIOSK STACK](kiosk-stack.md) |
| Selected audio card re-enumeration [PARTIAL: host tests only] | [Audio contract](key-facts.md#system-audio); `tests/audio-card-reprobe.test.sh` |
| Rock USB-C camera recovery, attachment budgets, active USB guard and dual restoration [PARTIAL] | [Policy and bench limits](key-facts.md#rock-camera-recovery); `tests/runtime-services.bats` |
| Hardware-class registry, family exclusions, board add-backs, resolver output and kernel exclusions [EXISTS] | [Hardware policy](../hardware-policy.md) |
| Final-rootfs firmware closure after size gate [EXISTS: artifact gate] | [Closure contract](../firmware-closure.md); `tests/firmware-closure-gate.test.sh` |
