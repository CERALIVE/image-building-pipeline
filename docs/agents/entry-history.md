# Superseded image routing

2026-12-28. This historical table is superseded by the [current task routes](../../AGENTS.md#where-to-look) and [contract index](README.md). It is not a second set of instructions.

## WHERE TO LOOK
| Code path or task | Contract |
|---|---|
| ARP | `mkosi/customize/postinst.d/networking.sh` |
| `run-tests`, registry, CI shards and receipts | [Suite ownership](key-facts.md#hosted-test-shards-exists); `tests/ci_shards_test.py` |
| Hostname reconcile and Rock recheck logging | [Polling services](key-facts.md#polling-services); `tests/runtime-services.bats` |
| CeraUI build stamps across OTA, APT and rollback | [Migration contract](key-facts.md); `tests/ceraui-build-stamps.test.sh` |
| Factory-only data expansion and existing OTA media [PARTIAL] | [Partition contract](../partition-contract.md#8-change-control), [qualification](../factory-storage.md) |
| Rock 5B+ Type-C attachment budgets, active USB guard and dual restoration | [Rock camera recovery](key-facts.md#rock-camera-recovery) |
| Before edits: read the contract | [Index](README.md) |
| Repository scope and legacy context | [Overview (preamble)](overview.md) |
| Role and ownership | [ROLE IN THE GROUP](role-in-the-group.md) |
| Directory layout | [STRUCTURE](structure.md) |
| Subsystem routing and existing runbooks | [WHERE TO LOOK](where-to-look.md) |
| lib/, manifests/, mkosi/, ci/, tests/: build, runtime, boot loadaddr error, bench labels, safety and release contracts | [KEY FACTS](key-facts.md) |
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
| Selected audio card re-enumeration [PARTIAL: host tests only] | [Audio contract](key-facts.md); `tests/audio-card-reprobe.test.sh` |
| Rock USB-C camera recovery [PARTIAL] | [Policy and bench limits](key-facts.md#rock-camera-recovery); `tests/runtime-services.bats` |
| Hardware-class registry, family exclusions, board add-backs, resolver output and kernel exclusions [EXISTS] | [Hardware policy](../hardware-policy.md) |
| Final-rootfs firmware closure after size gate [EXISTS: artifact gate] | [Closure contract](../firmware-closure.md); `tests/firmware-closure-gate.test.sh` |
| Unsafe build/runtime patterns | [ANTI-PATTERNS](anti-patterns.md) |
| Known issues, deferred work and hardware acceptance limits | [KNOWN ISSUES / DEFERRED](known-issues-deferred.md) |
