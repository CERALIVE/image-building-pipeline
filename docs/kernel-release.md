# Kernel-only release runbook [PARTIAL]

A kernel change can reach a device without a full OS release. This page is the
owner's path from a bumped `kernel_source.package_version` to a kernel a capable
device can install, plus how to read the result when it succeeds or rolls back.

**What exists today.** The kernel-only build lane and its gates are [EXISTS]:
`./build <family> --kernel-only` compiles one family kernel and validates it
for every board in that family. The local release command
`ci/kernel-release.py` is [EXISTS] up to one immutable candidate bundle per
version. The approved workflow adapter and ephemeral VM scripts are [EXISTS].
APT publication is [PARTIAL]: GitHub settings, runner registration, approval and
each publication are owner actions, not performed by implementation/tests.
The two-board bench drill for `7.2.0-ceralive3` passed on 2026-11-02 and its report is attached to that kernel's Release. Kernels are published to the stable APT channel only: `7.2.0-ceralive3` reached only the beta APT, and its identical successor `7.2.0-ceralive4` was drilled on 2026-11-03 and is on stable.
The production source pin is `7.2.0-ceralive10` (kernel-patches PR #35).
Revision 9 was last published to stable APT. Revision 10 has no release
or two-board qualification. Before merge, regenerate the firmware fixture
from an owner-approved production build and authenticated firmware archive.
Freeze master from merge through publication so the tag matches master.
The owner can merge the preparation PR once CI passes and independent review
approves it. The Rock 5B+ and Orange Pi 5 Plus image measurements are post-merge,
pre-release evidence and are not a prerequisite for merging the kernel PR.

When ready, run the deferred revision-8 baseline measurements (todo 19) using
the approved image-building-pipeline source commit
`9d74a7dee0c92b01ec2af85614a04889874e6783` as the capsule's `source_commit`.
That tree still resolves `7.2.0-ceralive8`, which the offline measurement route
uses from the released archive. The offline measurement route follows the
approved source bundle's shipping variant and requires both populated RK3588 slots.
Follow the [offline measurement runbook](image-measurement.md), including
its authorization and admission steps. Retain each board's `measurement.json`
and verifier `acceptance.json` in the private output store. Record the verified
sizes in `ci/size-baseline.rock-5b-plus.json`,
`ci/size-baseline.orange-pi-5-plus.json`, and `manifests/size-budget.json`
without raising the ceilings.

New production RK3588 image builds from the merged tree require
`linux-image-7.2.0-ceralive-rk3588=7.2.0-ceralive10` in the signed CeraLive APT
index. If that exact version is unavailable, the build fails with
`kernel_not_on_apt` without falling back to revision 9 or compiling from source.
Kernel release and publication remain owner actions.

Revision 8 carries revision 7's kernel, which is revision 6's kernel, which is revision 5's kernel,
re-tagged each time (revision 5 was never published) on a master that includes the unattended-rollback `boot.scr` fix (PR #229).
Revision 6 has an identity Release and was drilled on both boards (2026-11-05), but is not on APT: that drill showed the old
`boot.scr` did not reset after a rejected kernel, so rollback needed manual resets and power-cycles. Revision 7 has a candidate and a
tag, but its release run failed in the real Avahi hostname contract, whose 30 s wait was too tight for the allocator's own retry
schedule; revision 8 gives that contract the production wait. Revision 8 has a GitHub identity Release
(published 2026-11-06); the revision-9 drill and publication remain pending owner steps.

| Part | State | Contract |
|---|---|---|
| Family compile, boot/DTB/firmware gates | EXISTS | [`kernel-build-from-source.md`](kernel-build-from-source.md#kernel-only-build-lane-exists) |
| Immutable per-version candidate | EXISTS | this page |
| APT publication of a candidate | PARTIAL, owner-gated | this page, "Publish" |
| Device staging into the inactive slot | EXISTS as a host contract; advertised by images that carry the stager (CeraUI >= 2026.10.1), first published as `2026.10.102`, then `2026.11.1`, on beta only | [`kernel-staging.md`](kernel-staging.md) |
| Two-board bench drill | passed for `7.2.0-ceralive3` (2026-11-02) and `7.2.0-ceralive4` (2026-11-03, on stable APT); revision 6 was drilled (2026-11-05) but needed manual resets for the rollback leg; source revision 10 is pending | [`ota-activation.md`](ota-activation.md#local-kernel-activation-and-recovery-partial) |

Kernel compilation runs only inside a dedicated KVM guest on the owner's
workstation, never on GitHub-hosted runners or a remote machine. Cheap lint
can run on GitHub-hosted compute; the full tests, candidate and publication
jobs use the `kernel-release` runner group and `ceralive-kernel-vm` label.
Lint runs on every dispatch. Only `candidate` launches a `tests` VM.
Each `release` or `apt-publish` dispatch needs just one fresh VM and one
environment approval for `publish`, one fewer VM and approval per dispatch.

The offline release contracts clear inherited `GITHUB_*` and `RUNNER_*`
variables before defining their scenarios. Workflow-adapter scenarios then set
their exact dispatch context explicitly; local publication-refusal scenarios
remain local even when the suite runs inside `kernel-release.yml`. The command
contract also corrupts and unsets each guarded dispatch variable independently,
with one approved-context control proving the guard admits the full context.
`bash tests/kernel-release-environment.test.sh` checks the command contract's
exit status and exact pass/fail totals in both parent environments.

## 0. Owner setup and runner lifecycle [MANUAL]

Set these GitHub controls before registering any runner:

- Organization runner group `kernel-release`: repository access **Selected
  repositories**, only `CERALIVE/image-building-pipeline`; enable **Allow public
  repositories**. Workflow access **Selected workflows**, only
  `CERALIVE/image-building-pipeline/.github/workflows/kernel-release.yml@refs/heads/master`.
  Keep it out of the default groups (currently IDs 1 and 5); use the new group's
  numeric ID with `--group-id`.
- Repository environment `kernel-release`: required reviewer `andrescera`;
  prevent administrator bypass. Use **Selected branches and tags**, add branch
  `master` as a branch rule and `kernel/v*` as a separate tag rule.
  The workflow nevertheless admits VM jobs only for dispatches on master.
  Leave **Prevent self-review** off so the named
  release owner can initiate and approve each run; turning it on requires a
  second authorized reviewer and a changed release procedure.
- Organization secret `CERALIVE_DISPATCH_TOKEN`: retain selected-repository
  visibility and add `image-building-pipeline`. Its token needs Contents:
  read/write on `apt-worker` for repository dispatch, and Contents: read plus
  Actions: read on `image-building-pipeline` for the publisher's independent
  provenance/artifact checks. Preserve its existing consumers.
- Environment secrets `KERNEL_FLOOR_R2_ACCESS_KEY_ID` and
  `KERNEL_FLOOR_R2_SECRET_ACCESS_KEY`: a separate **read-only**, bucket-scoped
  `ceralive-images` credential for complete OS publication inventory, never
  the image publisher's write key. `R2_IMAGES_ENDPOINT` is that bucket's S3 API
  endpoint. Environment variable `OTA_MANIFEST_ROOT_CA_B64` is the base64
  **public** OTA manifest verification root. No signing key is needed.
- Repository Actions settings: **Require approval for first-time contributors**
  for fork pull requests. Workflow-restricted runner groups and admission
  conditions protect runners even after a contributor's first merge; approval
  history is not the isolation control. Do not allow PR workflows access to this
  runner group. A label by itself is not an access control. See the
  [CI security contract](agents/ci-security.md).

The scripts require user-accessible `/dev/kvm`, QEMU, `qemu-img`, `xorriso`,
Python/PyYAML, curl and authenticated `gh` on the host. A group-scoped JIT
request needs organization self-hosted-runners write permission, held only by
the host's `gh` session. No script runs host sudo. If `/dev/kvm` is inaccessible,
an administrator must grant the owner KVM access outside this procedure.

Build the base once, then boot a **new overlay for every job**:

```bash
: "${KERNEL_HEAVY_LOCK:?Set the workstation shared heavy-suite.lock path}"
flock --exclusive --close "$KERNEL_HEAVY_LOCK" \
  python3 ci/kernel-runner/vm.py build-base --base mkosi/cache/kernel-runner/base.qcow2
flock --exclusive --close "$KERNEL_HEAVY_LOCK" \
  python3 ci/kernel-runner/vm.py run --base mkosi/cache/kernel-runner/base.qcow2 \
    --group-id "${KERNEL_RUNNER_GROUP_ID:?Set the dedicated group numeric ID}"
```

Run these commands under the workstation's shared exclusive heavy-suite lock.
The base uses SHA-verified Ubuntu noble/20261017 and runner 2.338.2; cloud-init
installs guest-local Docker Engine and CI/build dependencies, disables SSH and console logins,
then powers off. Job output uses journal+console, not a shared login terminal.
Base preparation never calls a host Docker engine or starts Docker Desktop.
QEMU starts in a new session without a window or TTY; redirect launcher output
to a regular log to retain base/check serial diagnostics. JIT guest output
is never relayed.
The host alone requests a single-use JIT configuration. It reaches the guest
through an anonymous RAM fd/QEMU firmware configuration; no registration
credential is written to a host file or printed. The guest starts `run.sh
--jitconfig`, handles one job, then powers off. The overlay is deleted on
success, guest/registration failure, timeout, SIGTERM or Ctrl-C. Job disks are
unlinked temporary-file descriptors, so SIGKILL cannot leave an overlay path.
**The guest admits the job itself.** A single-use JIT config still executes
whatever job context GitHub delivers, so the runner is started with
`ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/lib/ceralive-kernel-runner/admit-job.sh`
(root-owned 0755, installed by the base, not writable by the runner user). That
hook exits non-zero unless `GITHUB_ACTIONS=true`, `GITHUB_REPOSITORY` is
`CERALIVE/image-building-pipeline`, `GITHUB_EVENT_NAME` is `workflow_dispatch`,
`GITHUB_REF` is `refs/heads/master`, `GITHUB_WORKFLOW_REF` is
`CERALIVE/image-building-pipeline/.github/workflows/kernel-release.yml@refs/heads/master`
and `GITHUB_RUN_ATTEMPT` is `1`, and it fails closed on any missing value. It is
independent of `ci/kernel-release.py`'s `--publish` guard: that one gates
publication, this one gates execution on the workstation. `guest-job.sh` refuses
to start the runner when the hook is absent or writable by the runner user;
the `check --check-script` path runs no runner and is unaffected.
Linux parent-death signals kill QEMU when Python dies and kill Python when its
flock parent dies. Stop by sending
SIGTERM to the `vm.py run` process; never reuse its overlay. Start again with
the same command for the next job.
Wait for that process to exit before another launch. Keep the direct flock to
Python chain above; do not insert a host `timeout` process group or cancel only
an outer shell. Guest and transport deadlines are enforced inside `vm.py`.
The launcher refuses execution without that direct exclusive/close flock parent.

There are no host directory mounts, Docker socket forwarding, SSH agent
forwarding or host secrets in the guest. QEMU uses user-mode outbound networking,
which is not a network firewall: guest egress can reach host/LAN services, so do
not expose credential services there. Workflow credentials are short-lived
Actions tokens plus the explicitly configured job secrets, not copied host
credentials. JIT logs stay inside the disposable guest. `check --check-script
FILE` replaces the runner with a local stand-in and never contacts GitHub;
`--source-bundle FILE` attaches only a public-source tar capsule as a read-only
block device. It is not a host directory share; credentials still use RAM only.

**CI policy note:** this dedicated VM lane uses `actions/cache` for the
kernel-builder Docker archive/dependency caches instead of `type=gha`, since
the existing kernel engine uses `docker build`, not a Buildx exporter. Record
this targeted cache deviation in the root CI standard when integrating policy;
do not change the compiler/producer to satisfy a cache convention.

## 1. Bump the kernel version

The first kernel-only publication advances exactly one Debian revision in
`manifests/families/rk3588.yaml`, now prepared as:

```yaml
kernel_source:
  package_version: 7.2.0-ceralive2
```

Revision 1 (`7.2.0-ceralive1`) identifies the existing image kernel and captured
firmware fixture. Revision 2 is the source pin for the first kernel-only
publication, not a publication receipt. Never reissue an existing revision with
different bytes. A new
upstream base changes `kernel_release`, and with it the package name
(`linux-image-<release>-ceralive-rk3588`).

## 2. Create the local candidate

For standalone diagnostics, run this inside an unregistered workstation VM,
from a clean, non-shallow checkout with complete local tags. For publication,
use the approved dispatch sequence in section 5:

```bash
python3 ci/kernel-release.py rk3588 \
  --candidate-run-id 12345 --channel beta \
  --os-releases mkosi/cache/reviewed-os-kernel-sidecars
```

| Argument | Meaning |
|---|---|
| `family` (positional) | Family to build, for example `rk3588`. |
| `--candidate-run-id N` | Required positive decimal local candidate ID. It is not, and does not claim to be, an Actions run. |
| `--channel beta\|stable` | Channel recorded in the authorization inputs. Default `beta`. |
| `--os-releases DIR` | Required for a normal candidate. Authenticated snapshot of published OS kernel sidecars across boards and channels, used for the floor. An empty directory claims no OS kernel publication. |
| `--local-unpublishable` | Contributor build for sealed measurement only. Use instead of `--os-releases`, never with `--publish` or `--bench-report`. |
| `--output-dir DIR` | Optional repo-local bundle store. Default `mkosi/build/kernel-releases`. |
| `--bench-report FILE` | Optional report bound to a normal candidate; not accepted with `--local-unpublishable`. See step 4. |
| `--publish` | Refuses outside the exact approved workflow context; see step 5. |

The command refuses, before any build, when `DRY_RUN` has any value other than
`0`, the repository is shallow or dirty, an existing `kernel/v<version>` tag does
not point at HEAD, a bundle for that version already exists (even with identical
bytes), or the store is outside the repository. It reads tags and never creates
or moves one.

A private, unpublished bundle may be reviewed for the separate
[sealed measurement path](image-measurement.md). Approve the kernel build
window and private bundle location before running the producer. Guest base
rollout, base digest approval, capsule reseal, and approval of the resulting
capsule digest are separate decisions. Measurement approval is not release
authorization: full-image and release jobs still require the exact signed
first-party APT kernel and reject sealed candidate input even if that kernel is
available.

Contributors without access to the OS release store can run
`python3 ci/kernel-release.py rk3588 --candidate-run-id 12345 --local-unpublishable`.
This still runs the kernel build, local tag and both-board gates, but
intentionally skips the OS floor and marks the bundle `local-unpublishable`.
If `CERALIVE_KERNEL_HISTORY_DIR` points to a local GitHub Release metadata
snapshot, it also checks that history; otherwise the receipt records that check
as skipped and the producer does not fall back to `gh`. This is not an offline
build mode: pinned source, build tools, and firmware still need their usual
inputs. A local bundle is not eligible for GitHub Release, APT, or OS
publication or promotion. Make a new candidate through the approved workflow
for release.

`--published` and `--floor` read published kernel versions and their metadata
through `gh`. Set `CERALIVE_KERNEL_HISTORY_DIR` to a local directory of
`<version>/` metadata directories to read them from disk instead.

## 3. Gates, in the order the command runs them

1. `ci/check-release-variant.sh --variant default`: the production variant, never a debug sibling.
2. `ci/check-kernel-version-monotonic.py --candidate`: the version is at least the newest local `kernel/v*` tag (published versions join that set when `CERALIVE_KERNEL_HISTORY_DIR` is set), and a lower one is refused. An equal version is admitted only when its identity is unchanged: an equal version that is already published must keep its released family fingerprint against the current inputs, and an equal tag with no Release admits its first publication.
3. `--published`: the version exceeds every published kernel. In local mode this checks the supplied local history snapshot only; without one, both history checks use an empty private history and the published-history check is recorded as skipped.
4. Normal mode only: `--floor --os-releases DIR` rejects a candidate below the highest published kernel or OS kernel sidecar version (`os_kernel_below_floor`).
5. `./build <family> --kernel-only`: compile, then validate every board of the family (4-axis package checks, config survival, DTB and boot-artifact staging, pinned Bluetooth/UHID firmware closure).
6. Post-build admission on the snapshot: strict metadata parse, exactly one production archive, `sha256sum --check`, all-family `validated_boards`, recomputed family fingerprint, then `--candidate --artifact` and `--published` again. Normal mode repeats the OS floor check; local mode skips it both times. Source HEAD and status must be unchanged.

The bundle lands in `mkosi/build/kernel-releases/<version>/` and holds:

- The arm64 `.deb`, `kernel-artifact.json`, `resolved.config`, `built-modules.txt` and `SHA256SUMS`. A normal bundle keeps all five byte for byte. A local bundle adds the local status fields to `kernel-artifact.json` and regenerates `SHA256SUMS`; the other three files are unchanged. Pin the final bundle bytes for sealing.
- `candidate.json`: family, commit and candidate ID. Normal mode records the observed floor and `publication: "blocked-pending-owner"`. Local mode records `publication: "local-unpublishable"`, `kernel_floor: "skipped-local"` and `github_release_history` (`checked-local-snapshot` or `skipped-local`); the same three fields appear in its artifact metadata.
- `publish-authorization.inputs.json`: apt-worker's eleven authorization field names. Normal mode records `mode: "apt-publish"` and the bench-report digest if supplied. Local mode records `mode: "local-unpublishable"` and no report. `publish_run_id` and `run_attempt` are `null` in both modes. Neither record authorizes publication.
- `BUNDLE.SHA256SUMS`: digests of every file above.

Files are made read-only and the version directory is installed create-only,
so an existing version is never reused or replaced. Manual writes into the
store are outside that guarantee.

## 4. Bench report, before any future publication

A kernel-lane report comes from the two-board drill on `rock-5b-plus` and
`orange-pi-5-plus`: happy install, forced rollback and restore, each with
evidence, bound to this candidate's ID, `kernel/v<version>` tag, commit and
`.deb` SHA-256. Validate it with:

```bash
python3 ci/validate-kernel-bench-report.py REPORT \
  CANDIDATE_RUN_ID kernel/v7.2.0-ceralive2 COMMIT DEB_SHA256 7.2.0-ceralive2
```

The schema is `ci/kernel-bench-report.schema.json`. A `kernel-lane` report needs
both boards with `happy`, `forced_rollback` and `restored` all `pass`; a
`bootstrap` report carries `approving_owner` and the statement
`No kernel-apt-stage image is published.`, and its eligibility is apt-worker's
decision, not this command's. Pass the file as `--bench-report` during candidate
creation: the command keeps the raw bytes and binds their hash. A report cannot
be attached later by rerunning the immutable command.

**The drill has been run once, for `7.2.0-ceralive3` (2026-11-02).** These are the steps a report must
satisfy; the report attached to the Release is the receipt.

## 5. Owner release sequence [MANUAL]

1. Merge the reviewed release source on `master`, with revision 2 for the first
   publication. Create `kernel/v<version>` at that exact commit. Do not advance
   `master` during this three-run release sequence. The tag push runs lint only:
   the group deliberately permits workflow code only from `master`, not tags.
2. Dispatch `kernel-release.yml` **on master**, `mode=candidate`, channel
   `beta`, and `tag=kernel/v<version>`. The explicit tag must match the manifest
   and this exact master commit. Approve the `kernel-release` environment and start one fresh VM for
   `tests`, then another for `candidate`. The workflow runs the four real
   contracts, authenticates the complete OS kernel floor and calls the existing
   candidate engine. Retain the successful run ID and five-file immutable
   `kernel-candidate-<commit>` artifact.
3. Dispatch `mode=release`, the same tag/candidate run ID/channel and exact master
   commit. Approve `publish` and start one fresh VM. Under the
   shared non-cancelling `ceralive-kernel-floor` job group it checks GitHub
   provenance, tag/manifest/commit, checksums, `--published` and `--floor`, then
   creates the identity Release. This mode needs no bench report and never
   dispatches APT.
4. Attach `bench-<version>.json` to that existing Release. For the first kernel
   use the owner-reviewed bootstrap statement; only apt-worker's inventory
   decides bootstrap eligibility. Later versions need both boards' passing
   happy/forced-rollback/restore observations. Never invent a passing report.
5. Dispatch `mode=apt-publish` with the same successful candidate ID, exact
   master/tag commit, explicit tag input and chosen channel. Approve `publish`
   and start one fresh VM. The adapter compares all five released files to the candidate,
   validates the raw bench bytes, uploads `publish-authorization` **before**
   dispatch and reads that immutable artifact back before sending `apt-reindex`.
   apt-worker independently checks the approved workflow and authorization,
   signs the APT indexes and verifies served bytes. It stays the sole publisher.
   For bootstrap, choose the channel the capable OS consumes (normally stable);
   an APT retry must replay the original authorization, not manufacture a new
   bootstrap authorization or use it as a cross-channel promotion.
   **Single-step first publication:** for a bootstrap, dispatch `mode=apt-publish` once with
   `bootstrap_owner=<your GitHub login>` (it must equal the dispatching actor). The same run
   creates the identity Release if it is absent and attaches the fixed bootstrap statement
   (`approving_owner` = that login) before the unchanged authorize and dispatch steps
   re-verify the released bytes and the report, so steps 3 and 4 are not separate dispatches.
   A Release or report that already exists is never replaced, and without `bootstrap_owner`
   the two-step flow above applies. A later kernel with a drill report still needs that
   report attached to the Release first.
6. Confirm apt-worker's successful served-verification receipt before building
   a capable OS release. Images fetch the released kernel only from authenticated
   APT, never the Release's `.deb`; a production miss refuses `kernel_not_on_apt`.

Before either publication mode can write anything, `publish` checks the supplied
`candidate_run_id` through GitHub. It must identify a successful first-attempt
`kernel-release.yml` **workflow_dispatch** in this repository on `master` at
this exact `GITHUB_SHA`. Exactly one `tests` job and one `candidate` job must
each report `completed` and `success`, the candidate run ID, attempt 1 and
that same commit. Missing job evidence, a mismatched run or an API error
stops publication. A tag push cannot satisfy the master-only runner restriction.
Every operation still requires master HEAD == the kernel tag commit. A rerun
is refused; a new explicitly approved dispatch is a new authorization, not an
immutable candidate overwrite.

`ci/publish-release.sh kernel-floor --kernel-version V --os-releases DIR` is
read-only: it reuses the image publisher's complete R2 marker inventory, CMS
verification and existing version comparator. It never receives a signing key.
Kernel and OS publication share the floor exclusion. No APT eligibility check
is duplicated upstream. Direct `ci/kernel-release.py --publish` still refuses
before imports/output when the exact workflow context is absent.

## 6. Reading the outcome on a device

A device that declares the `kernel-apt-stage` capability stages a kernel only
into the inactive slot. An image advertises the capability only if it carries the
stager and pins a CeraUI payload at or above the minimum (default `2026.10.1`); older
images, such as the published `2026.10.100`, do not. The records live in
`/data/ceralive/update-state/`:

| File | What it holds |
|---|---|
| `kernel-state.json` | `state` is one of `staging`, `staged`, `armed`, `activating`, `activated`, `succeeded`, `rolled_back`, `failed`, with `attempt`, `package`, `version`, `deb_sha256`, slot fields, a nullable reason and per-state `timestamps`. |
| `kernel-quarantine.json` | Identities `{package, version, deb_sha256}` that failed to boot. |
| `slot-overlay-A.json` / `slot-overlay-B.json` | The RAUC base identity, the kernel overlay and `status`: `invalid`, `pending` or `confirmed`. |

`succeeded` means the healthcheck booted the target, matched `uname -r` and the
installed package version, and marked the slot good. `rolled_back` means the
selector gave up and the previous slot booted; the failed version is quarantined
and later updates are not blocked. An armed activation with a missing or
inconsistent overlay is refused, never downgraded to the retained bundle
timestamp. Slot-sync refuses `kernel_staged_pending` while a transaction is
pending, and a verified mirror repairs the target slot afterwards. The full
sequencing is in [`ota-activation.md`](ota-activation.md) and
[`kernel-staging.md`](kernel-staging.md).

## 7. Tests

The contracts compare the entire parsed `kernel-release.yml` with
`tests/golden/kernel-release.workflow.json`, ignoring mapping order and trailing
newlines only in step `run` scripts and job or step `if` expressions.
For an intentional change, run `python3 tests/lib/kernel_workflow_snapshot.py --update`
locally (not in CI), review the snapshot diff and include it in the same PR.

The separate unregistered `vm.py image` profile is documented in
[offline image measurement](image-measurement.md). It uses a dedicated 128 GiB
base, four vCPUs, 20 GiB RAM and no NIC. Its capsule/artifact protocol and
signer-free purpose do not change this kernel lane's `run`/`check` defaults,
public-source-only `--source-bundle`, JIT registration or release admission.
Real image-profile VM execution remains unqualified until its owner-approved
probe/cancellation check and measurement run.

PR CI runs offline tests for this lane, through `tests/registry.tsv` and
`./run-tests`. `tests/kernel-release-command.test.sh` drives the real command
with stubbed build and transport boundaries, and `tests/kernel-bench-report.test.sh`
drives the validator. Fixture success is not a kernel build, a board drill or a
publication. `tests/kernel-release-workflow.test.sh` drives the workflow
adapter with stubbed GitHub transport; `tests/kernel-runner.test.sh` checks
anonymous JIT handoff, QEMU arguments and cleanup with stubbed QEMU/gh.

## See also

- [`kernel-build-from-source.md`](kernel-build-from-source.md): the pins, the kernel-only lane, released-artifact reuse and known gaps.
- [`RELEASE-PROCESS.md`](RELEASE-PROCESS.md#local-kernel-candidates-partial): the same command's inputs, store and refusal, next to OS image publishing.
- [`kernel-tracks.md`](kernel-tracks.md): the pin chain, including `package_version`.
- [`kernel-staging.md`](kernel-staging.md) and [`ota-activation.md`](ota-activation.md): the device transaction and its recovery.
