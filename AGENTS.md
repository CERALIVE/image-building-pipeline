# image-building-pipeline — Agent entrypoint

[Workspace rules](https://github.com/CERALIVE/ceralive/blob/master/AGENTS.md)

<!-- workspace-hard-rules:begin -->
## Workspace hard rules (identical in every CeraLive AGENTS.md)
- Commits and PRs carry the human author only: no Co-authored-by, no AI attribution.
- Start from the updated canonical branch; rebase to update; never `reset --hard` or discard others' work.
- One focused PR per repo, opened against CERALIVE/<repo>; the root policy PR merges first.
- A repo is self-contained: no path above its root; consume @ceralive packages from the registry, never link:/file:.
- Never delete, skip or weaken a test; every behavior change ships with a test.
- A user-visible change updates docs.ceralive.tv in English and Spanish (es-419), and any ceralive.tv claim it touches, in the same release.
- AGENTS.md holds rules and routing only, within budget; contracts and history live in docs/agents/.
- Full canon: https://github.com/CERALIVE/ceralive/blob/master/AGENTS.md
<!-- workspace-hard-rules:end -->


## ROLE
Build standalone CeraLive device images from board/family manifests, pinned packages and kernel sources.
Own rootfs assembly, A/B boot contracts, signed RAUC bundles and feature add-ons.
Reference relocation is documentation-only; it does not qualify hardware or authorize releases.

Start with [host requirements](README.md#build-requirements-at-a-glance) before any build.
Use the [lock and identity guide](docs/build-checks.md#reproducible-builds) to compare artifacts.
Run the full CI commands below only on a [provisioned host](docs/host-support.md#privileged-contract-prerequisites) with a native Debian rootfs.

## STRUCTURE
`lib/` build orchestration and validators; `manifests/` board/family/package contracts.
`mkosi/` image layers and runtime; `ci/` gates and candidate/release tooling.
`tests/` contract suites; `tools/` generators; `fleet/` fleet support; `docs/` engineering reference.

## COMMANDS
Local [preflight](README.md#local-affected-test-preflight-exists): `python3 -I ci/affected-tests.py`.
`tests/registry.tsv` governs. Never pass selections to `run-tests`.

PR lint/test jobs in `.github/workflows/v2-ci.yml` (no image build required):
```bash
mapfile -t files < <(git ls-files '**/*.sh' 'build' 'dev-push' 'run-tests')
shellcheck --severity=warning -x "${files[@]}"
ci/check-suite-literals.sh --self-test
ci/check-suite-literals.sh
python3 ci/check-first-party-pins.py
python3 ci/validate-manifests.py
CERALIVE_RUN_REAL_AVAHI_CONTRACT=required CERALIVE_RUN_REAL_RAUC_CONTRACT=required CERALIVE_RUN_REAL_KERNEL_STAGE_CONTRACT=required CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT=required ./run-tests
```
`v2-ci.yml` and `ci/kernel-runner/ci-tests.sh` share `ci/provision-test-host.sh` and `ci/requirements-ci.txt`.
Workflow security: `tests/workflow-security-contract.test.sh` checks fork boundaries,
runner groups, owner admission, checkout credentials and third-party action SHAs;
`WORKFLOWS_DIR` selects QA fixtures.
The kernel-stage contract also needs `CERALIVE_KERNEL_STAGE_ROOTFS`, a pre-exported
native Debian rootfs; see [staging](docs/kernel-staging.md).
Build/boot/release lanes are distinct from the lint/test gate; never claim unrun hardware qualification.

## UPDATE RELEASE BOUNDARY [PARTIAL]
The pinned CeraUI release selects the unified APT/RAUC orchestrator.
Read [Update Paths](docs/update-paths.md#update-paths--unified-orchestrator-image-qualification-partial)
for the two-board drill scope, origin protection and verified-other-slot mirror rule;
[release process](docs/RELEASE-PROCESS.md) owns verity bundles and signed image channels.
Build caches are reusable state, never candidate, signature or board-proof substitutes.
Multi-uplink failover, full override-free candidate boot and amd64 hardware remain unverified.
Keep [physical bench-label verification](docs/DEFERRED.md) item 12 open without evidence.

## WHERE TO LOOK

Read the full contract for the task before editing. Use the [index](docs/agents/README.md)
for scope, ownership, layout and deferred issues, not as a mandatory reading list.
Update affected authoritative docs in the same PR for any behavior or structure change.
Review README.md and AGENTS.md; edit only affected claims, routes or instructions.

| Task | Start here |
|---|---|
| Build or debug a stage | [Build plan](README.md#quick-start), [subsystem map](docs/agents/where-to-look.md), [unsafe patterns](docs/agents/anti-patterns.md) |
| Check boot load addresses, bench labels or runtime | [Key facts](docs/agents/key-facts.md), [bench overlay](docs/dev-loop.md#bench-partlabel-overlay-ceralive_bench_labels1--bench-media-only), [hardware limits](docs/hardware-gated-completion.md) |
| CI and release admission | [Fork and runner rules](docs/agents/ci-security.md), [kernel releases](docs/kernel-release.md), [shards](docs/agents/key-facts.md#hosted-test-shards-exists) |
| Kernel and firmware | [Mapping and builds](docs/kernel-build-from-source.md), [hardware policy](docs/hardware-policy.md), [closure](docs/firmware-closure.md), [activation](docs/ota-activation.md) |
| Storage and measurements | [Factory expansion](docs/factory-storage.md), [isolated measurement](docs/image-measurement.md) |
| Runtime | [Camera recovery](docs/agents/key-facts.md#rock-camera-recovery), [audio](docs/agents/key-facts.md#system-audio), [WiFi](docs/wifi-provisioning.md), [add-ons](docs/agents/add-on-subsystem.md), [kiosk](docs/agents/kiosk-stack.md) |
| ARP, timers, CeraUI stamps and test files | [Specialist routes](docs/agents/README.md#specialist-routes) |

## HARD RULES
- REPOS case and order are sacred: `("srt" "cerastream" "CeraUI" "srtla" "modem-stack")`; repo-local `versions.yaml` governs fetch provenance.
- gstreamer-rockchip and librga use platform-layer URL+SHA pins; never add them to REPOS or FIRST_PARTY_APT_PKGS.
- `kernel_source.patches_commit` must be an immutable 40-character SHA, never a branch or mutable ref.
- Firmware content, Bluetooth closure, required/forbidden Kconfig and rootfs size gates fail the build; never downgrade them to warnings.
- Each populated ext4 slot must have >= 512 MiB ACTUAL free space; image size alone is not proof of slot reserve.
- The healthcheck is the only mark-good caller for the BOOTED slot; never manually confirm an unverified boot.
- Slot-sync may mark only the OTHER slot good after mirroring a boot-health-confirmed state. Both callers must check mirror loading, execution and verification on both roots; read [the mirror contract](docs/agents/key-facts.md#verified-local-slot-mirror) before editing verification, receipts or ordering.
- Staging keeps OTHER unlisted. Only activation lists a kernel trial; healthcheck confirms it. Read [staging](docs/kernel-staging.md).
- Slot-sync clears its stale mounts before refusing a still-mounted target; only pre-copy repair rc 0/1 permits copying, and the final read-only filesystem check remains mandatory before mark-good.
- Never shadow packaged udev rules with image-owned rules of the same basename; udev resolves ownership by basename.
- Preserve frozen A/B labels, UUID and bootloader contracts; bench PARTLABEL overlays are explicit opt-ins, never production defaults.
- Signed RAUC/add-on trust and immutable release keys are mandatory; never publish unsigned or byte-different replacement artifacts.
- Do not log private keys or credential values; mTLS client keys must remain `_apt`-readable without undoing their numeric ownership.
- One firmware owner: pin archive identity as well as version; an unexplained missing retained-module firmware reference fails closed.
- Never treat DRY_RUN, a clean boot or a test-pattern stream as proof of physical capture, radio or full-image qualification.
- Plan-only `DRY_RUN=1` must never resolve or access RAUC PKI; normal signer preflight and measurement public-root admission remain separate.
- Kernel release runners must use throwaway KVM disks, no host shares/secrets and the workflow-restricted `kernel-release` group; never register a persistent or default-group runner.
- Offline measurements use the explicit production purpose, approved public root, sealed inputs and private returns; they never constitute signed candidates.
