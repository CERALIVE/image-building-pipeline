# Release process

How a CeraLive device image actually goes from a merged commit to a bundle a
fielded device can install. The integration branch implements the signed image
channel publisher and pins stable CeraUI's unified update orchestrator.
**Qualification [PARTIAL]:** two-board update drills and released arm64 package
installation are proven; full override-free candidate boot, multi-uplink failover
and amd64 hardware remain separate, unverified gates. Build-time APT credential
rotation and fleet OTA rollback runbooks remain below.

> **Honesty rule for this doc.** Every stage below is either (a) backed by a
> script or workflow that exists in this repo right now, with its path cited, or
> (b) explicitly marked **MANUAL (no automation yet)** with the exact operator
> steps to run by hand. Nothing here describes a CI job that isn't committed.

---

## Local kernel candidates [PARTIAL]

Kernel compilation runs in an ephemeral KVM Actions runner on the owner's
workstation, never on GitHub-hosted compute or a remote builder.
The ordered owner steps, exact GitHub settings, VM start/stop, bench binding and device
outcome records live in [`kernel-release.md`](kernel-release.md). From a clean,
non-shallow checkout with complete kernel tags inside an unregistered
workstation VM (publication uses the approved workflow sequence):

```bash
python3 ci/kernel-release.py rk3588 \
  --candidate-run-id 12345 --channel beta \
  --os-releases mkosi/cache/reviewed-os-kernel-sidecars
```

`--candidate-run-id` is an owner-selected positive decimal **local candidate ID**,
not a claim that an Actions run exists. `--os-releases` is required: provide a
complete, already authenticated snapshot of the published OS kernel sidecars
across boards/channels, as described under signed channel publishing below.
An empty directory asserts no OS kernel publication; it is not a substitute
for inventorying live releases. `CERALIVE_KERNEL_HISTORY_DIR` optionally supplies
the existing version gate's local kernel metadata history; otherwise that gate
reads kernel Release metadata through `gh`. No APT credentials are needed for
the local bundle store; the builder retains its normal authenticated dependencies.
This command does not refresh tags or authenticate the supplied OS snapshot.

The command refuses a dirty/shallow source, mismatched existing kernel tag,
DRY_RUN, an existing version bundle, or any failed gate. It checks the production
variant and runs `ci/check-kernel-version-monotonic.py --candidate`, `--published`
and `--floor --os-releases ...` before invoking exactly
`./build rk3588 --kernel-only`. That existing builder performs all-family
package/config/boot/DTB/firmware checks. The command then snapshots its five
outputs, reuses the strict metadata parser, verifies the archive's checksum and
all-family validation list, recomputes the existing family fingerprint, and
repeats candidate/publication/floor admission before sealing. A local producer
lock is not an APT publication lease or the image publisher's Actions lock.
Its persistent file is `mkosi/.kernel-release.lock`, outside candidate stores;
stores containing that lock are refused. Failed attempts remove only empty
store directories and parents that they created. Existing stores, completed
bundles and the shared lock are never removed by failure cleanup.

The default store is `mkosi/build/kernel-releases/<version>/`; `--output-dir`
can select another repo-local, ignored store. Linux `renameat2(RENAME_NOREPLACE)`
installs the complete bundle create-only, including against an empty-directory
collision. Files become read-only, as does the completed version directory.
The command never overwrites or reuses an existing version, even for identical
bytes. Manual filesystem writes by the owner are outside this command's
immutability guarantee. The original five builder files remain byte-identical:

- The production arm64 `.deb`, `kernel-artifact.json`, `resolved.config`,
  `built-modules.txt` and their original `SHA256SUMS`.
- `candidate.json`: local ID, source commit, family, observed floor and
  `publication: "blocked-pending-owner"`.
- `publish-authorization.inputs.json`: exactly apt-worker's eleven authorization
  field names. The artifact identity, candidate ID, tag, commit and channel are
  bound. `publish_run_id` and `run_attempt` are `null` because no approved Actions
  run exists; `bench_report_sha256` is `null` unless a report was supplied.
  This is an input record, **not** a valid or approved publish authorization.
- `BUNDLE.SHA256SUMS`: digests for every file above, including the original
  checksum list and the two local records.

Optionally supply `--bench-report FILE` during candidate creation. The command
uses `ci/validate-kernel-bench-report.py` and the byte-identical apt-worker schema,
requires exact candidate/tag/commit/archive identity and all six passing board
observations, then retains `bench-<version>.json` and binds its **raw-byte** hash.
Bootstrap reports use the same publisher schema and version/digest binding;
their eligibility still belongs exclusively to apt-worker's publication state.
A report cannot be attached later by rerunning this immutable local command.
No report is required to build a candidate; a report can separately be prepared
against that frozen candidate for the owner-approved workflow publication interface.

```bash
python3 ci/kernel-release.py --publish
```

Outside the exact approved master workflow context this exits nonzero before
repository imports or output. Inside `kernel-release.yml`, the adapter verifies
the running first-attempt dispatch, environment approval, live shared floor
lease and a successful candidate run on the exact tag/master commit. The
`candidate` mode calls the same local engine above. The `release` mode repeats
version/floor admission and creates the immutable identity Release without
requiring a bench report or dispatching APT. The `apt-publish` mode compares
the Release bytes with the candidate, validates the attached bench report,
uploads and reads back an immutable run-scoped `publish-authorization`, then
dispatches apt-worker's `apt-reindex` with component `ceralive-kernel`.
apt-worker remains unchanged and independently authorizes/signs/indexes it.

The full tests, candidate and publication jobs use the workflow-restricted
`kernel-release` runner group and owner-approved environment. The host's
`ci/kernel-runner/vm.py` creates a pristine throwaway overlay and passes only a
single-use JIT config through RAM; there are no host directory shares or host
credentials in the guest. Each job needs a fresh VM. Tag pushes run lint only;
candidate dispatches run on master because the required runner-group workflow
allowlist is pinned to `@refs/heads/master`. Each dispatch supplies a required
`tag=kernel/v<version>` input matching the manifest and master commit.
Master must remain at that kernel tag during candidate, release and apt-publish.
The environment allows branch `master` and tag pattern `kernel/v*`; those tag
deployment policies do not bypass the master-only self-hosted job guards.

The read-only `ci/publish-release.sh kernel-floor` mode reuses the existing
complete R2 publication inventory, CMS verifier and floor gate. Configure only
bucket-scoped read credentials and the public verification root for it; never
copy the image signing key into the kernel VM. The Docker dependency archive
uses `actions/cache` rather than a Buildx `type=gha` exporter; the runbook records
this targeted CI-standard deviation.

The floor refuses any live OS release without a signed `kernel.json`. The four releases
published before sidecars existed (`rock-5b-plus` and `orange-pi-5-plus` `2026.10.100`,
the `rock-5b-plus` `2026.10.96` and `orange-pi-5-plus` `2026.10.97` drill builds)
ship a source-built `7.2.0-ceralive1` kernel that has no APT origin or kernel Release, so
the normal generator rejects it. `publish-release.yml` `mode=backfill-kernel` (one board per
dispatch, release environment) is the owner-attested exception: pass the exact
`expect_kernel_version` and `expect_deb_sha256` from that release's published
`packages.lock.json`. It verifies the lock against the release `SHA256SUMS`, refuses any
release outside that four-entry allowlist, any APT-origin kernel and an already complete
sidecar pair, then signs and uploads only `kernel.json` and `kernel.json.sig`. A half
published pair (an interrupted earlier run) is completed only if the surviving file is
exactly what the attestation yields; it is never overwritten. The OTA signer signature is
the owner's attestation. It does not run the floor, which cannot pass before the sidecars
exist, and extending the allowlist needs a reviewed change.

The production source pin is `7.2.0-ceralive10` (kernel-patches PR #35).
Revision 9 was last published to stable APT. Before merging revision 10,
refresh the firmware fixture from a production build and authenticated archive.
Reserve master from merge through publication. The new package still needs
the two-board drill and a bench report before APT publication.
Tag creation, GitHub settings, JIT registration, dispatch, environment approval and actual publication
are owner actions not performed by implementation/tests. PR CI runs offline
command/bench/workflow/runner fixtures through `tests/registry.tsv`; the release
workflow additionally runs all four native real contracts inside a fresh VM.
Fixture success is not a real kernel build, board drill or publication.

---

## 1. The path at a glance

```
push to release/** or vX.Y.Z tag
        │
        ▼
release.yml: admission + production build for rock-5b-plus and orange-pi-5-plus
        │
        ▼
./build <board>  →  orchestrate.sh  →  build-bundle.sh
        │                                       │
        │                                       ▼
        │                            signs the leaf-key .raucb,
        │                            verifies leaf→intermediate→root
        │
        ▼
verify each uncompressed raw, then seal + upload one immutable artifact per board
(.raw.xz + compressed and uncompressed SHA-256 records)
        │
        ▼  (MANUAL from here down — no automated hardware gate)
operator flashes the compressed candidate with verify-and-flash-candidate.sh and
hand-tests it on a REAL RK3588 (realhw-suite.sh: boot/service,
encode-path init, dev-loop sanity, RAUC A/B rollback), then revokes bench access
        │
        ▼  (once the operator confirms the hand-test is green)
owner approves publish-release.yml for the hand-tested candidate run
        │
        ▼
publish-release.sh writes immutable releases/<board>/<OS CalVer>/ parts + index,
then channels/<channel>/<board>.json.sig and signed JSON pointer (JSON last)
        │
        ▼
device CeraUI verifies the images.ceralive.tv signed channel manifest,
stages via RAUC, activates only at clean idle shutdown/reboot
        │
        ▼
verification: preflash-verify.sh (pre-flash) + on-device
rauc status / ceralive-healthcheck (post-boot), then lagged other-slot mirror
```

The production job signs and seals the exact candidate first so the operator
hand-tests the bytes that could ship. A human may publish those bytes only after
hand-testing that exact candidate on real hardware — there is no automated CI job
that flashes or tests real hardware. Hardware acceptance and publication approval
remain human decisions; the committed channel-publishing workflow automates the
approved upload, promotion, refresh and retention operations (§5). The manual
bundle-pair/hawkBit procedures are legacy tooling, not the product's automatic
update path; `rauc-hawkbit-updater` is disabled and masked on the new image.

### OS release version rule

Use `YYYY.M.P`, where `YYYY.M` is the UTC month of the candidate build and `P`
is one above the highest patch ever used in that month on **any channel and
either board**, including private drill releases. If that month has no previous
release, start at `P = 0`. Establish the high-water mark from the full release
record for both boards and every channel: list each `releases/<board>/` prefix,
read every stable, beta and drill pointer and channel marker, and include drill
versions that were never promoted. The
`publish-release.sh prune --dry-run` output is only a deletion plan. It omits
retained versions, currently referenced versions, and anything already pruned,
and pointers and markers alone are partial. No single service records every
allocation, so do not treat any one listing as authoritative. If the high-water
mark cannot be established from the available records, fail closed: do not
build, tag or assign a version. Never reuse a patch because its release was
pruned.

For a tag build, `vYYYY.M.P` supplies `CERALIVE_OS_RELEASE_VERSION` after removing
the leading `v`. For a `release/**` branch push, the repository Actions variable
`CERALIVE_OS_RELEASE_VERSION` is a required version input: set it to the reviewed
CalVer before pushing. The tag takes precedence over that variable. The workflow
rejects a missing or malformed version against `^[0-9]{4}\.[0-9]+\.[0-9]+$`
before building, then exports the validated value to both board jobs so each
rootfs carries `/etc/ceralive/os-release-version`. Patch allocation and the UTC
month are operator checks, not an automated live inventory or version bump.

---

## 2. Trigger

[`release.yml`](../.github/workflows/release.yml) fires on:

- a push to `release/**`
- a `v*` tag (e.g. `v2026.7.0`)

It builds and seals one production candidate per board in the
`[rock-5b-plus, orange-pi-5-plus]` matrix, as immutable artifacts named
`<board>-<commit sha>`, for an operator to download, flash, and hand-test on real hardware — there is no
automated hardware-flashing gate. `concurrency.cancel-in-progress: false` prevents
a newer release push from cancelling a build in progress.

The only job calls
[`release-candidate-build.yml`](../.github/workflows/release-candidate-build.yml)
at `@master` with inherited secrets. The triggering run remains `release.yml`,
so candidate publication still verifies that workflow path and its push event.
Before assigning the image builder, the called job requires this repository,
a push to `release/**` or `v*`, and `github.triggering_actor == 'andrescera'`.
It has no build approval environment under the sole-admin rule; publish still
uses the `release` environment. Nested `release/a/b` names match the trigger;
there is no build environment branch policy restricting them.

Immediately after the full-history checkout, the build compares
`.github/workflows/release-candidate-build.yml` at `GITHUB_SHA` with the
immutable `job.workflow_sha` that GitHub selected for the running job. A
missing revision or file, or different bytes, fails before the build. The
step logs the checked workflow SHA. Both the release-branch and tag builds
must match the workflow recorded in the same source commit; a newer master
commit is harmless if those workflow bytes are unchanged. If they differ, or
the prior untagged proof used the old checkout-time master comparison, create
a new release branch at the updated commit, build and hand-test again, then
tag that proven commit.

PR CI does not run the protected candidate job and cannot prove that GitHub
populates `job.workflow_sha` there. On the first owner-authorized `release/**`
push after the fix lands on master, check attempt 1 of `Release candidate
build` at the intended source SHA. For both board jobs, record the run ID,
source SHA and the same nonempty 40-hex SHA from `Verified reusable build
workflow at …` in the successful proof step. This is evidence from the
actual candidate jobs, not from a separate probe. If either proof step is
absent or fails, stop before tagging or publishing. Resolve the identity
failure and prove a new release branch; do not substitute `origin/master`.

There is no version-bump automation in this repo. Section 1 defines the OS CalVer
input and tag rule; the resulting rootfs stamp is distinct from the bundle's
`BUNDLE_VERSION` diagnostic (§4).

A workflow rerun for an existing tag always checks out that tag's original SHA.
If a release fix lands after the tag, rotate any affected secret first; rerunning
the old tag does not include the merged code. Merge the fix, push an untagged
`release/**` branch at that exact merge SHA, require the production candidate
build to pass, and hand-test the rebuilt candidate on real hardware. Verify the
successful run SHA equals the merge SHA, then create the next unused CalVer patch
tag at that same proven commit. A new tag must not be the first production
execution of a release-path repair, and an older tag is never moved or rerun to
pick up the fix.

For the resource failure after `v2026.7.2`, the only eligible next patch is
`v2026.7.3`; never rerun or move `v2026.7.0`, `v2026.7.1`, or `v2026.7.2`.

### CeraUI package release and image pins (separate release train)

The earlier 2026.9.5 update-system release was **stable**, not a beta package
release: CeraUI PR #379 merged to
`23ee67ae14d9b548475cc7cc670573943e597d91`, then its own `publish-release.yml`
was dispatched from `main` once with `release_type=stable` and
`force_version=2026.9.5` (run `39361690725`). Tag v2026.9.5 and both exact Debian
versions are published and served on stable. That image pin selected
`ceralive-device[arm64]=2026.9.5-20261020T030724.23ee67a` and
`ceralive-device[amd64]=2026.9.5-20261020T030729.23ee67a` in
`manifests/first-party-deb-versions.txt`, with `CeraUI.pin: v2026.9.5` in the
repo-local registry. Both release downloads matched their SHA-256 sidecars;
both bench boards installed the arm64 release through the product.

The image pins CeraUI **v2026.12.2** with cerastream **v2026.12.0**. The
[December 18 pin receipt](first-party-pin-currency.md#ceraui-pin-receipt-2026-12-18)
records the exact Debian versions and stable APT publisher evidence.
The image pins the Rust sender to srtla **v4.3.1**; see the
[December 21 pin receipt](first-party-pin-currency.md#srtla-pin-receipt-2026-12-21).
Pinning is not image qualification or OS stable/beta authorization; OS
2026.10.97 remains private-drill only and channel pointers are unchanged.

Keep `ceralive-apt-credentials=1.0.1` and registry tag
`apt-credentials-v1.0.1`: this release is served on stable and the boards use it
under enforced mTLS. After a package release, refresh the authenticated catalog
with `python3 ci/check-first-party-pins.py --refresh`, then run the ordinary
check; do not waive unrelated stale or unverifiable pins. Release builds and the
weekly audit refresh this evidence themselves in the job, so only the committed
snapshot used by PR CI needs a manual refresh. A registry refresh
alone is not signed APT-index serving proof.

Package installation is not full-image qualification. Next build override-free
candidates from the committed image tree, verify no local-package overrides,
boot each exact candidate and restore the saved board state before image merge.
Do not infer that proof from the earlier package/script-deployment drills or
close physical bench-label verification (`DEFERRED.md` item 12) without evidence.
An OS-channel `promote` below is a different operation from the stable-only
CeraUI package release; executors publish OS drill candidates only, while the
owner controls OS stable/beta publication.

---

## 3. Manual hand-test on real hardware

`release.yml` builds and uploads one immutable production candidate per supported
board; there is no automated CI job that flashes or tests real hardware. An
operator downloads each candidate artifact and hand-tests it on its matching
Rock 5B+ or Orange Pi 5 Plus before a manual release, using
the bench flash-and-verify tool (`ci/verify-and-flash-candidate.sh`) plus the
acceptance suite (`tests/realhw-suite.sh`). The candidate artifact carries the
   xz-compressed raw image, SHA-256 records for both its compressed transport and
   decompressed bytes, the production and rollback-probe bundles, the keyring,
   the hash-pinned Maskrom loader, and the candidate-bound `dev-debs/` package.
   The artifact name ties these bytes to the board and commit. The operator
   supplies the separate bench and access inputs in [runner setup §8](../ci/runner-setup.md).

**Orange Pi 5 Plus qualification still requires a fresh physical run.** Before
any loader transfer, including recovery, require a fresh, exact Orange candidate
carrying the approved Orange loader and a verifier that independently checks the
loader bytes against the Orange board pin. Do not transfer an older artifact's
Rock loader, even if its checksum matches the artifact metadata. A source fix
does not replace physical and cleanup evidence.

Steps, in order:

1. **Candidate verification** — verify the compressed download SHA-256, decompress
   into a private sparse snapshot, verify the exact raw SHA-256, production bundle,
   embedded slot keyrings, boot artifacts, GPT geometry, loader SHA-256, and
   loader-mode eMMC capacity before any media write.
2. **Required flash and identity proof** — use that decompressed private snapshot
   for preflight and the RK3588
   Maskrom write. The board is expected to be in Maskrom when the tool starts;
   no pre-flash SSH session, password, or power helper is required. Before reset,
   read the exact candidate sector range into a
   private file, verify its size and SHA-256, and refuse to boot on any mismatch.
   Use the approved fixture for the board under test: the Rock 5B+ fixture for
   `--board rock-5b-plus`, or the Orange Pi 5 Plus fixture for
   `--board orange-pi-5-plus`. Both share the RK3588 VID/PID (`0x2207`/`0x350b`),
   which cannot distinguish the boards. Before loader transfer the verifier
   requires exactly one Maskrom target and compares the SHA-256 of its canonical
   `Vid=0x2207,Pid=0x350b,LocationID=<id> Maskrom` identity with the matching
   fixture's `--expected-maskrom-id-sha256`. This checks the approved USB
   location; the artifact's board ID, DTB and RAUC compatible string are checked
   separately against `--board`. The initial `rkdeveloptool db` is isolated
   under a pinned leader in an owned process group with a monotonic 15-second budget.
   Timeout or interruption sends TERM to the group, waits one second, sends KILL
   to survivors, reaps the leader, and fails unless no group member or zombie
   remains. A clean command exit starts a
   distinct 10-second USB re-enumeration phase: only exactly one target with the
   same VID/PID/`LocationID` in `Loader` mode may advance to `rfi`. Zero targets
   or the same target still in Maskrom may be transient; malformed, multiple,
   changed, or unexpected-mode output fails immediately. There is no `db` retry,
   and no capacity query, identity read, write, readback, or reset follows either
   failure. Logs distinguish “rkdeveloptool db command timed out” from “loader
   re-enumeration timed out.”

   After the pinned loader is positively observed, a UART helper acquires the
   serial port before the write, then interrupts U-Boot and supplies a volatile,
   one-boot data-only UART bootstrap argument. A dedicated host-local Ed25519 key
   signs the request; the image contains only its public verification key. Before
   USB access, the verifier proves that the configured private key derives that
   exact public key. The bootstrap emits a fresh device nonce and verifies the
   signature, nonce, baked candidate commit, one-hour maximum expiry, and a
   persistent non-decreasing epoch floor before it installs a newly generated,
   restricted root public key with an absolute expiry into the empty `/data`
   authorized-key store; neither the key nor a password is embedded in the
   immutable image. The board must reconnect before the bounded retry budget
   expires with a root filesystem whose parent is the flashed eMMC and a fresh
   run-local SSH host-key record.
   The tool deliberately does not hash
   post-boot media because U-Boot state and the mounted rootfs are mutable. Its
   later `rkdeveloptool` children retain their cancellable/reaped behavior. The
   verifier resets inherited
   ignored INT/TERM dispositions before Bash starts its traps, covering
   asynchronous CI-shell launches where SIGINT would otherwise remain ignored.
   Artifact filenames in the identity record are restricted to a safe
   line-oriented character set.
3. **The acceptance suite** — [`tests/realhw-suite.sh`](../tests/realhw-suite.sh),
   which runs four sub-harnesses in sequence and aggregates one exit code:
   - **boot+service** (`tests/realhw-smoke.sh`) — boot, service, binary,
     quirk checks, and required live parity against the manifest. Missing or
     incomplete parity collection is a hard failure.
   - **encode-path init** — `cerastream --version` / `srtla_send --version`
     actually run on the board.
   - **dev-loop sanity** — `dev-push` completes in under 120s using the
     candidate-bound package in `DEV_DEB_DIR`; this lane is required.
   - **RAUC A/B rollback** ([`tests/rauc-rollback.sh`](../tests/rauc-rollback.sh))
     — the same rollback proof described in §8, run live against real
     silicon rather than the mock harness.
4. **Access cleanup and evidence** — the operator runs
   `ci/revoke-ephemeral-ssh.sh` even if the suite fails, then deletes the local
   private key. The script proves the run-local authorized-key line and markers
   are gone and records a cleanup receipt. If cleanup cannot run, the
   server-enforced key expiry bounds access, and any later boot without a one-use
   marker armed by the authenticated RAUC harness revokes the key before sshd.
   Save the candidate identity, artifact digest, UART log, suite logs, and
   cleanup receipt with the bench record; the build workflow does not upload them.

A release may proceed only after all four sub-harnesses pass on the physical
board and cleanup is recorded. A successful build job is not that proof.

### RK3588 boot record v3 board gate

[PARTIAL: host-verified, no board has run it.] **Do not publish an RK3588 image with the
version-3 boot record until all 12 tests below pass on both the Rock 5B+ and the Orange
Pi 5 Plus** ([ADR-0019](https://github.com/CERALIVE/ceralive/blob/master/docs/adr/0019-rk3588-boot-record-v3.md)).
One board does not qualify the other, and a microSD card does not qualify eMMC or NVMe.

**You need:** a spare card, a serial console that records every start, a power supply you
can switch, and these files built or published for this exact board:

- `new.raw` and `new.raucb`: this build.
- `old.raw` and `old.raucb`: the last published release before version 3, signed for the
  same root certificate.

All four must use the same partition labels: production, or all built with
`--bench-labels`. Published releases use production labels. Otherwise test 12 meets the
label refusal (`is13_bundle_partition_labels_mismatch`) before the one it tests.

**Before you start:**

- Remove every other bootable disk. When the selector stops, U-Boot looks for another one.
- Leave the Rock on one power input throughout.
- Stop the first start at the U-Boot prompt and record `printenv bootcmd`. It must be
  `bootflow scan -lb`. The Rock loader keeps a saved environment in SPI flash, outside the
  card, so an old one can change the result. The Orange Pi loader has none.
- Keep the board off the internet, so that no automatic update runs during a test. A cable
  to your own computer is enough.
- Flashing a card erases `/data`. After every flash (tests 1, 7 and 12), start the card,
  wait for `healthy`, and copy `new.raucb` and `old.raucb` to `/data` again.
- CeraUI may copy the healthy slot to the other one by itself, some time after a start. That
  lists the other slot again and raises the generation. So run `record` right after
  `healthy`, and enter each row's commands up to its restart in one go.

Run the commands as root on the board. Load these helpers after every start:

```bash
run=$(grep -o 'rauc.slot=.' /proc/cmdline | cut -d= -f2)        # the running slot
other=$([ "$run" = A ] && echo b || echo a)
dev=$(ls /dev/disk/by-partlabel/*rootfs_$other)                 # the other slot
healthy() { until grep -q "$(cat /proc/sys/kernel/random/boot_id)" /data/ceralive/.slot-marked-good; do sleep 2; done; }
record() { ceralive-boot-state dump; cmp /boot/boot_state.1 /boot/boot_state.2 && echo same; }
activate() { systemctl start ceralive-rauc-arm@arm.service && systemctl start ceralive-rauc-arm@now.service && record; }
mirror() { systemctl start ceralive-slot-sync.service && journalctl -b -u ceralive-slot-sync | grep 'slot-sync complete'; }
break_other() { mount "$dev" /mnt && mv /mnt/boot/Image /mnt/boot/Image.off && umount /mnt; }
hashes() { sha256sum "$dev" /boot/boot.scr /boot/boot_state* &&
  { [ ! -d /data/ceralive/update-state ] || find /data/ceralive/update-state -type f -exec sha256sum {} +; }; }
```

`rauc install` alone does not activate an update. `activate` does. In the lines below `R` is
the running slot, `O` is the other one, and a "good record" means that `record` prints
`COPY_1=good`, `COPY_2=good` and `same`. The selector's own serial lines start with
`CeraLive: `, except the one that starts with `BOOT_ORDER=`. Commands are chained with
`&&`: if one fails, stop and write down its message. If `activate` fails, run
`record` before restarting. It reads through the Linux page cache and can show two
good copies and `same` even when a copy on the card is torn. Use the next start's
serial line `CeraLive: boot state copies good=..` to see what U-Boot actually read.
The new slot can still start as a normal trial, with
the old slot listed for fallback. Test 10 does not cut power during activation.

| # | Steps | Pass |
|---|---|---|
| 1 | Write `new.raw` to the card. Start from fully off, with the serial log running. Then `healthy; record`. | First start: `boot state copies good=11 using=1 generation=1`, `BOOT_ORDER=A B A_LEFT=3 A_OK=1 B_LEFT=3 B_OK=1`, `booting slot A`. Then a good record with a generation of 2 or more. |
| 2 | Ten times: `systemctl reboot`, then `healthy; record`. | Every start: `good=11`, `booting slot A`. Every time: a good record, 3 attempts for `A`, and a higher generation than before. |
| 3 | `rm /boot/boot_state.1 && sync && systemctl reboot`, then `healthy; record`. Repeat with `.2`. | Starts alone with `good=01` for `.1`, `good=10` for `.2`. The file is back: a good record. |
| 4 | Four separate restarts. For copy 1: `head -c 4096 /dev/urandom >/boot/boot_state.1`, then in the next one `truncate -s 100 /boot/boot_state.1`. The same for copy 2. Each time `sync && systemctl reboot`, then `healthy; record`. | As in test 3 after each restart. |
| 5 | `cp /boot/boot_state.1 /data/stale && rauc status mark-bad other && cp /data/stale /boot/boot_state.1 && sync && systemctl reboot`, then `healthy; record`. Then `mirror` must print `slot-sync complete` before you repeat with `.2`. | The log shows `good=11`, uses the copy you did not replace, and prints `BOOT_ORDER=R` only. `O` stays out of `ceralive-boot-state get-order` until the mirror lists it again. |
| 6 | `rm /boot/boot_state.1 /boot/boot_state.2 && sync && systemctl reboot`. Write down what the screen and lights show. Then recover as described below the table. | The log says `both boot state copies missing, damaged or not version 3 - no slot is booted` and no `booting slot` line follows. The recovery steps start Linux on the chosen slot. It stays unconfirmed and `ceralive-boot-state dump` says `no usable boot state`. |
| 7 | Flash `new.raw` again, start it, wait for `healthy` and copy both bundles to `/data`. Then `rauc install /data/new.raucb && record && activate && systemctl reboot`. After the start, load the helpers, then `healthy; record; mirror; record`. | After the install: `BOOT_ORDER=R` only. After `activate`: `BOOT_ORDER=O R`, 3 attempts and `OK=0` for `O`. The next start is `booting slot O`. When healthy, its `OK` bit is 1. `mirror` prints `slot-sync complete`, and `/data/ceralive/update-state/sync-receipt.json` is new. |
| 8 | `rauc install /data/new.raucb && break_other && activate && cp /boot/boot_state.1 /data/active && systemctl reboot`. Do not touch the board. When it is back: `healthy; record`. Then `cp /data/active /boot/boot_state.1 && sync && systemctl reboot`, and `healthy; record` once more. | Three times: `booting slot O`, `FATAL /boot/Image missing in slot O`, `resetting to spend the next attempt`. Then `booting slot R` without help. The record has 0 attempts and `OK=0` for `O`, which stays listed. The old copy does not bring `O` back: the last start is `booting slot R` too. |
| 9 | `mirror && rauc install /data/new.raucb && break_other && activate && systemctl reboot`. Pull the power as soon as the log prints `booting slot R`, before Linux is healthy. Start again, and pull the power twice more at the same line. Then start and leave it alone. | The three interrupted starts show `R` with 3, 2 and 1 attempts and `O` with 0. The last one shows 0 for both, then `last-resort booting confirmed slot R`. It starts, and `healthy; record` shows 3 attempts for `R`. |
| 10 | Cut the power while the record is being updated, 60 counted cuts for each of three writers, as described below the table. | After every counted cut the next start says `booting slot R`, never `no slot is booted`. After `healthy`, a good record. |
| 11 | `rauc status mark-bad other && sed -i 's#^\(PARTLABEL=x\?boot /boot vfat \)rw,#\1ro,#' /etc/fstab`, then restart eight times. Then `sha256sum "$dev" /boot/boot_state* >/data/before && { rauc install /data/new.raucb; echo "install exit $?"; } && sha256sum -c /data/before`. To undo: `mount -o remount,rw /boot`, change `ro,` back to `rw,`, restart, `healthy; mirror`. | Starts 1 to 3 show `booting slot R` with 3, 2 and 1 attempts. Starts 4 to 8 show 0 attempts and `last-resort booting confirmed slot R`. The health check stays failed, because Linux cannot write. `install exit 1`, `journalctl -u rauc` says `cannot persist boot state: 0 of 2 copies`, and `sha256sum -c` prints `OK` for every file. |
| 12 | On the card with `new.raw`: `hashes >/data/before && { rauc install /data/old.raucb; echo "install exit $?"; } && hashes >/data/after && cmp /data/before /data/after && echo unchanged`. Then flash `old.raw`, start it, copy `new.raucb` to `/data`, and run the same line with that bundle. After each, `journalctl -b -u rauc \| grep -o 'is13_[a-z0-9_]*' \| tail -1`. | Both runs print `install exit 1` and `unchanged`. The reason is `is13_bundle_generation_refused` on the new image and `is13_boot_selector_requires_reflash` on the old one. `is13_boot_media_unverified` on the old one means its `lsblk` lacks the `PARTN` column: record it, it is not a pass. |

**Test 11, write-protected storage (optional).** The `fstab` change stops Linux only. U-Boot
still writes, so the log must not show a write error there. If you have storage with a
working write protection switch, start it once with attempts left. The log then says
`could not persist and read back the spent attempt in either copy`, followed by
`booting slot R`, and the next start shows the same number of attempts. Linux itself may
not finish starting from such storage. That is not part of this test.

**Test 6, recovery.** Restart, stop at the U-Boot prompt, and use the number that `mmc list`
gives for the card. Test 7 starts with a new flash. Do not run `ceralive-boot-state init`:
it would list both slots again without proof.

```text
setenv devtype mmc; setenv devnum <n>
load mmc <n>:1 0x00c00000 cera_board.env; env import -t 0x00c00000 ${filesize}
setenv cera_recovery_slot A
load mmc <n>:1 0x00c00000 recovery.scr; source 0x00c00000
```

**Test 10, power cuts.** A cut counts only when it interrupted an update of the record: the
serial log must show that a write could have been in progress, and the next start must show
that a copy changed. A cut before the first write changes nothing and does not count. Cut
from a script that reads the serial log, after a random delay of 0 to 30 ms from the trigger
line. Write down the last lines before each cut and the next start's `boot state copies` and
`BOOT_ORDER=` lines. Between counted cuts, let one start finish with `healthy`, so that no
slot runs out of attempts.

*U-Boot.* After the `BOOT_ORDER=` line, U-Boot prints three lines for each copy it writes:
`4096 bytes written in <n> ms`, `4096 bytes read in <n> ms` and `Total of 4096 byte(s) were
the same`, then `CeraLive: booting slot R`. Trigger on the `BOOT_ORDER=` line and note the
attempts it shows for `R`. The last line before the cut must be that `BOOT_ORDER=` line or the
first `Total of 4096 byte(s) were the same` after it. The cut counts if the next start shows
`good=01` or `good=10`, or `R` with one attempt fewer. With `good=11` and the same attempts,
the cut came before the first write.

*Linux.* Linux prints nothing while it writes, so add a witness on the test card only. These
two files come first in the `PATH` of every service, print one line on the serial console
and then run the real command. A mirror copies them to the other slot too, so after test 10
run `rm /usr/local/sbin/dd /usr/local/sbin/sync && mirror`.

```bash
cat >/usr/local/sbin/dd <<'EOF'
#!/bin/bash
for arg; do case $arg in of=/boot/boot_state.[12]) echo "witness: writing ${arg#of=/boot/}" >/dev/console ;; esac; done
exec /usr/bin/dd "$@"
EOF
cat >/usr/local/sbin/sync <<'EOF'
#!/bin/bash
/usr/bin/sync "$@" || exit
case $* in /boot/boot_state.[12]) echo "witness: flushed ${1#/boot/}" >/dev/console ;; esac
EOF
chmod 0755 /usr/local/sbin/dd /usr/local/sbin/sync
```

The last witness line before the cut must be `witness: writing boot_state.<n>`, with no
`witness: flushed boot_state.<n>` after it. The cut counts if the next start shows `good=01`
or `good=10`, or a higher `generation=` than before the command. With `good=11` and the same
generation, nothing reached the card.

| Writer | How to run it | Generation before | Trigger |
|---|---|---|---|
| Linux, confirming | Restart and do nothing. The health check confirms the running slot once per start. | `generation=` in this start's `boot state copies` line | the first `witness: writing` after `booting slot R` |
| Linux, removing | `mirror` must print `slot-sync complete`. Then `record && rauc status mark-bad other`. | `BOOT_GENERATION` printed by `record` | the first `witness: writing` after the command |

Repeat `mirror` before every removal cut: only a listed slot gives a real removal.
`good=01` or `good=10` at the next start shows that the cut fell inside a write and left a
copy torn. `good=11` with fewer attempts or a higher generation shows that it fell after the
first copy was written. Record how many of each. If none of the 60 is torn for a writer, say
so in the record: the cuts then did not test a torn copy.
Sixty counted cuts without a failure only show a failure rate below about 5% for that
writer, board and card. About 300 are needed for 1%.

---

## 4. Build and sign

The release workflow performs the real production build before the hardware
gate on the dedicated organization runner group `image-builder`, with labels
`[self-hosted, ceralive-image-builder]`. PR CI remains DRY_RUN-only on
GitHub-hosted runners without secrets or environments. First-time contributors
need approval; later fork checks run automatically without gaining runner access.
The group must select only this repository and the four master workflows:
`release-candidate-build.yml`, `publish-release.yml`, `real-build-audit.yml`,
and `runner-admission-probe.yml`. Labels alone never authorize access.
The release job fails closed unless production RAUC PKI, the pinned Armbian
archive keyring, and first-party apt GPG/mTLS credentials are supplied as secrets.
The group creation, runner move and live admission proof are separate
owner-confirmed operations; file changes alone do not prove isolation.
See [CI security](agents/ci-security.md) for the exact registration contract,
owner admission conditions, probes and sole-admin checklist.

The production invocation is the protected workflow step, not a local
`./build`. That step sets `CERALIVE_BUILD_MODE=production` and
`CERALIVE_REQUIRE_KERNEL_APT=1`, materializes the release PKI and the first-party
credentials from secrets, and runs `./build "${CERALIVE_RELEASE_BOARD}" --release`
for each matrix board. The `--release` flag alone does not enable production
mode; a bare local `./build <board>` is a development build with development PKI
defaults and is not a release candidate. Do not copy the workflow environment
into an interactive shell.

That command execs [`lib/orchestrate.sh`](../lib/orchestrate.sh) through its
staged pipeline (resolve manifest → fetch `.deb`s → validate → mkosi → assemble
disk → write the bootloader gap → emit the signed `.raucb`). See
[`docs/DEVICE-BRINGUP.md`](DEVICE-BRINGUP.md) §2 for the full stage list and
artifact layout.

### Production builder admission

The owner-started [offline rootfs measurement route](image-measurement.md) is a
local engineering exception: its native Docker daemon lives entirely inside
a disposable no-network guest. The unchanged resource gate reads that guest's
real memory and checkout/Docker-root filesystems. It never targets a workstation
Docker socket or substitutes host meminfo. Its explicit production measurement
purpose preserves approved public device trust and all content/reserve gates
while omitting bundle signing and compression. It produces unsigned measurement
evidence, never a completed production candidate. Hosted release admission and
the normal signer-required build remain unchanged.

The dedicated `ceralive-image-builder` runner must use the host's native Linux
Docker daemon. The candidate job sets `DOCKER_CONTEXT=default`, and
[`check-builder-resources.sh`](../ci/check-builder-resources.sh) runs before
BuildKit. It fails closed unless all of these are true:

- `default` resolves to `unix:///var/run/docker.sock` and the daemon is not
  Docker Desktop;
- Docker reports at least 16 GiB daemon-visible memory;
- the workflow-pinned `/proc/meminfo` reports at least 16 GiB combined
  `MemAvailable` + `SwapFree`;
- the checkout and Docker root each have at least 24 GiB free.

These are admission floors for the production path, not a substitute for the
full build or the operator's hand-test on real hardware. If admission fails, restore native-daemon access or
free the reported resource and start a new candidate from the fixed commit. Do
not increase a timeout, bypass the check, or rerun/move an existing immutable
tag.

The raw disk's large logical size is flash geometry, not transport size. The
assembler creates it sparse and every build-time parity check operates on those
uncompressed bytes. After the build-log census, `release-candidate-build.yml`
runs `preflash-verify.sh` against that uncompressed `.raw`. It checks the actual
FAT selector's v3 ABI and matches its script body to the production source,
separately from decoding both copies of the v3 record and checking the manual recovery script.
For a compact factory
profile the build verifies fit against the declared media floor, not a
measurement. Physical preflash must still use the actual sector count.
Complete the [storage qualification matrix](factory-storage.md) before release.
Only after preflash passes does candidate sealing call `ci/seal-raw-candidate.sh`.
The sealer uses `xz -T0 -6`: level 6 is
a deliberate middle ground between download size and the disproportionate CPU
cost of `-9`, while `-T0` uses the production runner's available cores. It emits
`<timestamp>.raw.xz`, `<timestamp>.raw.xz.sha256`, and `raw.sha256` (the digest of
the bytes obtained after decompression). It also streams the compressed output
back through `xz -dc` and checks that digest before sealing succeeds.
Candidate readers inspect the XZ index before extraction, reject a declared
decompressed size above 16 GiB, require enough temporary space, and apply a
1 GiB XZ decoder-memory ceiling. These bounds cover the frozen RK3588 disk
geometry without allowing an untrusted transport to grow without limit.

The uncompressed `.raw` remains in `images/<board>/` for build-local consumers;
it is not copied into `candidate/`. GitHub artifact upload therefore uses
compression level 0 rather than spending more CPU trying to recompress xz data.
The sealer prints raw/compressed byte counts and elapsed seconds in its own
workflow step. That timing is intentionally outside `candidate-build.log`, whose
frozen build-log census covers the nine image-construction stages rather than
release transport packaging.

### Production build caches

The candidate job persists only reusable build state; it never caches a
candidate image or a trust input. BuildKit loads the canonical
`ci/Dockerfile` builder image and exports its layers through the GitHub
Actions cache with a stable repository/OS/architecture/board/mkosi-tool scope.
The Dockerfile pins the full upstream mkosi commit and verifies the checkout.
It downloads only wheels pinned by version and SHA-256 in
[`ci/mkosi-build-requirements.txt`](../ci/mkosi-build-requirements.txt).
With the package index disabled, pip checks that lock again when installing the
build dependencies into a disposable venv. That venv builds the mkosi wheel with
`--no-build-isolation` so pip uses the dependencies already installed there. A
second `pip install --require-hashes` checks the generated wheel against its
locally recorded SHA-256 before installing it in the runtime venv. The upstream
commit pins the source, and the generated hash verifies the wheel at handoff.

Pipx splits `--pip-args` into argument tokens and forwards them to the outer
`pip install`. Trixie's pip starts its own subprocess to install isolated build
dependencies and does not forward `--require-hashes` to that subprocess. The
builder uses plain venvs so each install receives its own requirements file and
hash flag explicitly. See [pipx 1.7.1](https://github.com/pypa/pipx/tree/1.7.1/src/pipx)
and [pip 25.1.1](https://github.com/pypa/pip/blob/25.1.1/src/pip/_internal/build_env.py).

When updating mkosi, update the commit pin with `MKOSI_VERSION` and
`.mkosi-version`, then re-resolve the build and runtime dependencies for the
builder's Python version. Record each selected wheel's SHA-256 from its versioned
PyPI JSON URL and the UTC retrieval time in the lock. Mkosi 26 has no default
runtime dependencies. If a future pin adds any, include their pinned versions and
hashes in the final install requirements too.
The source hash is carried in the builder tag and label, while BuildKit's
content-addressed Dockerfile/context digests select the reusable layers. The
export uses `mode=min` so the cache contains only layers needed by the loaded
builder image.

The same job restores and saves only the board-specific mkosi package cache at
the manifest-resolved path from `ci/emit-canonical-paths.sh`:
`mkosi/cache/rock-5b-plus` or `mkosi/cache/orangepi5-plus`. The Orange manifest
stem is not its cache ID. Its exact key includes the repository, runner
OS/architecture, board, mkosi pin, and build-source hash; its fallback prefix
keeps those axes fixed. Before saving, the workflow enforces a 2 GiB ceiling,
measures/prunes the tree as root inside the builder container, and normalizes
ownership to the runner so mode-700 mkosi entries remain cacheable. That
normalization is a **cache-transport** step, not a build step: it exists so
`actions/cache/save` can read the tree, and it costs the next job a cold base
layer because mkosi 26 refuses a cache whose owner uid is not its own. Never
copy it into the local build path — `lib/stages/mkosi.sh` deliberately keeps the
cache inside one privilege domain instead (see
[`host-support.md`](host-support.md) "The mkosi cache lives in ONE privilege
domain"). Image outputs,
`.staging`, QEMU state, apt credentials, and release artifacts are not cache
inputs. These steps are guarded to release pushes/tags, and the trust-input
step remains after cache restore and builder preparation; the production build
and candidate contents are unchanged, and neither release workflow runs or calls
a real-hardware job. Candidate sealing uses the post-verification xz step
described above.

Fetching the first-party `.deb`s from `apt.ceralive.tv` needs a GPG-verified,
mTLS-authenticated apt source: the five CeraLive runtime packages
(`libsrt1.5-ceralive`, `cerastream`, `gstreamer1.0-libuvcsrc`,
`ceralive-device`, `srtla`) plus the ModemManager closure and its support and
credentials companions, exactly the set in `FIRST_PARTY_APT_PKGS`. The exact
credential contract is
`APT_GPG_PUBLIC_B64` / `APT_CLIENT_CRT_B64` / `APT_CLIENT_KEY_B64` in
[`lib/fetch-debs.sh`](../lib/fetch-debs.sh) `fetch_first_party()`
(lines ~518-637). **Section 7 below is the full rotation runbook for these
three values** — read it before running an authenticated release build.

### Armbian archive keyring rotation

`ARMBIAN_APT_KEYRING_B64` is a public-key trust input stored as a GitHub Actions
repository secret. During Armbian's current repository-key transition, the
canonical keyring is exactly these two primary keys, with no third primary key:

| Fingerprint | Identity |
|---|---|
| `DF00FAF1C577104B50BF1D0093D6889F9F0E78D5` | `Igor Pecovnik (Ljubljana, Slovenia) <igor.pecovnik@gmail.com>` |
| `8CFA83D13EB2181EEF5843E41EB30FAF236099FE` | `Armbian Repository Signing Key (Repository Key) <info@armbian.com>` |

The authority is Armbian-owned and immutable: current
[`armbian/build` signing code](https://github.com/armbian/build/blob/d14878c7e9f68106b2cde368f1cf576ab9f61e60/tools/repository/repo.sh)
signs with both fingerprints, while the
[`armbian/documentation` key instructions](https://github.com/armbian/documentation/blob/b683e8c2cc30a2a2a05b3b6b347e7437687fc614/docs/User-Guide_Getting-Started.md)
name both. Build the combined keyring only from the SHA-pinned official key files:

- historical key: [`armbian/build@fa9302f…/config/armbian.key`](https://github.com/armbian/build/blob/fa9302f1629409d035d55ff5b41543cf94aa6cf2/config/armbian.key), SHA-256 `45eea660732932370088652b214b85acb426c022529284211d76c12dcb5c9ec3`;
- repository key: [`armbian/build@d14878c…/config/armbian.key`](https://github.com/armbian/build/blob/d14878c7e9f68106b2cde368f1cf576ab9f61e60/config/armbian.key), SHA-256 `c86db754ae38d13aa254e59672d8bb6c0ed9a0eeee9b5440cde69afef995da7a`.

Provision it from a clean checkout with `curl`, `gpg`, `gpgv`, and authenticated
`gh`. The commands compare source bytes, full primary fingerprints, and exact UIDs;
the secret value never appears in argv or terminal output. Run the block as one
compound command: its strict subshell stops before the secret update if any source,
identity, keyring-policy, or live-signature check fails.

```bash
(
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
install -d -m 0700 "${tmp}/gnupg"
export GNUPGHOME="${tmp}/gnupg"

old_fpr=DF00FAF1C577104B50BF1D0093D6889F9F0E78D5
new_fpr=8CFA83D13EB2181EEF5843E41EB30FAF236099FE
curl --proto '=https' --tlsv1.2 -fsSL \
  -o "${tmp}/old.asc" \
  https://raw.githubusercontent.com/armbian/build/fa9302f1629409d035d55ff5b41543cf94aa6cf2/config/armbian.key
curl --proto '=https' --tlsv1.2 -fsSL \
  -o "${tmp}/new.asc" \
  https://raw.githubusercontent.com/armbian/build/d14878c7e9f68106b2cde368f1cf576ab9f61e60/config/armbian.key

test "$(sha256sum "${tmp}/old.asc" | cut -d' ' -f1)" = \
  45eea660732932370088652b214b85acb426c022529284211d76c12dcb5c9ec3
test "$(sha256sum "${tmp}/new.asc" | cut -d' ' -f1)" = \
  c86db754ae38d13aa254e59672d8bb6c0ed9a0eeee9b5440cde69afef995da7a

old_meta="$(gpg --batch --with-colons --show-keys --fingerprint "${tmp}/old.asc")"
new_meta="$(gpg --batch --with-colons --show-keys --fingerprint "${tmp}/new.asc")"
test "$(awk -F: '$1=="fpr"{print $10; exit}' <<<"${old_meta}")" = "${old_fpr}"
test "$(awk -F: '$1=="uid"{print $10; exit}' <<<"${old_meta}")" = \
  'Igor Pecovnik (Ljubljana, Slovenia) <igor.pecovnik@gmail.com>'
test "$(awk -F: '$1=="fpr"{print $10; exit}' <<<"${new_meta}")" = "${new_fpr}"
test "$(awk -F: '$1=="uid"{print $10; exit}' <<<"${new_meta}")" = \
  'Armbian Repository Signing Key (Repository Key) <info@armbian.com>'

gpg --batch --quiet --import "${tmp}/old.asc" "${tmp}/new.asc"
gpg --batch --yes --output "${tmp}/armbian-combined.gpg" \
  --export "${old_fpr}" "${new_fpr}"
bash -c 'source lib/fetch-debs-auth.sh; \
  auth_keyring_has_exact_fingerprints "$1" "$2" "$3"' \
  bash "${tmp}/armbian-combined.gpg" "${old_fpr}" "${new_fpr}"

curl --proto '=https' --tlsv1.2 -fsSL \
  -o "${tmp}/InRelease" https://apt.armbian.com/dists/bookworm/InRelease
gpgv --keyring "${tmp}/armbian-combined.gpg" "${tmp}/InRelease"
base64 -w0 <"${tmp}/armbian-combined.gpg" \
  | gh secret set ARMBIAN_APT_KEYRING_B64 \
      --repo CERALIVE/image-building-pipeline
)
```

`lib/fetch-debs.sh` independently enforces exact primary-fingerprint set
equality before either apt or the curl fallback runs. That check deliberately
rejects old-only, new-only, malformed, revoked, expired, invalid, disabled,
normalization-failed, and expected-plus-unrelated keyrings. Both native apt and
curl paths re-verify the downloaded `InRelease` with `gpgv`; both signatures must
be valid before package download begins.

### Armbian BSP package pin promotion

For image builds, family manifests choose the required BSP package names. The
image lane resolves those names only through the exact Debian versions in
`manifests/armbian-bsp-deb-versions.txt`; it never asks apt for an unqualified
latest package. Both fetch paths verify the dual-signed `InRelease` and require
the configured suite, `main` component, and architecture. The curl path also
verifies the signed `Packages.gz` digest and preflights the complete exact set
before downloading. Each downloaded package is then checked against its
signed-index SHA-256 and its Debian control package/version/architecture.

Native APT, curl and sealed image BSP builds cross-check the firmware version
in the pin list against `manifests/armbian-firmware-content.json` before
downloading or staging the archive. The kernel-only lane takes the
version from that JSON without consulting the BSP pin list. It still validates
the JSON and checks authenticated metadata and staged archive identity, hash,
and sizes. `lib/kernel/only.sh` is a released-kernel fingerprint input; adding
the pin-list cross-check there requires the next owner-approved kernel release.

For an owner-approved review, retain the original official `InRelease` and
`Packages.gz`, the old `.deb` files for replacements without a waiver, and the new `.deb`
files for the entire proposed set, including unchanged tracks. Store each archive
as `<signed-sha256>.deb` in its lane's input directory. Supply
the independently approved SHA-256 of the binary public keyring; the command
checks the exact build signers, Release identity and date, and signed index size
and digest. A retained baseline past its freshness window requires the recorded
`--old-observed-at` timestamp at which it was authenticated, with an explicit
UTC offset. This does not extend freshness or authorize replay for builds.

```bash
inputs=(
  --base "$reviewed_base_sha"
  --keyring "$public_keyring" --keyring-sha256 "$approved_keyring_sha256"
  --snapshot "$new_snapshot_dir" --old-snapshot "$old_snapshot_dir"
  --old-debs "$verified_old_deb_dir" --new-debs "$verified_new_deb_dir"
  --replace "armbian-firmware-full=$reviewed_firmware_version"
)
# Add one --replace 'package=version' for each other reviewed change.
python3 ci/armbian-bsp-pin-diff.py propose "${inputs[@]}" --output "$scratch/proposal"
# After a human copies the reviewed outputs to a separate candidate checkout:
python3 ci/armbian-bsp-pin-diff.py check "${inputs[@]}" --output "$scratch/proposal" \
  --manifests "$candidate_checkout/manifests"
```

The tool has no network, apply, build or publish mode. Use a new output directory
outside Git checkouts, or omit `--output` in `propose` for JSON on stdout and
use a scratch location outside any checkout. Pass only a trusted reviewed
commit: the resolver and its board and family inputs come from `--base`. The
tool proposes the three manifests and `review.json` only after verifying every
archive in the proposed set, including untouched `edge-test` pins. An unchanged
firmware archive or bootloader blob must still match its committed pin.
`check` requires both the saved proposal directory and the actual candidate
Git worktree's tracked `manifests/` directory. Copy only the three pin files
into the candidate; keep `review.json` in the separate proposal bundle.
A missing or stale file, a proposal directory passed as the candidate, or a
linked candidate manifest fails.

On 2026-12-02 the owner approved a baseline waiver for the test-only ROCK 5B+
`edge-test` vendor U-Boot, which never ships. The signed `26.8.3` archive body
was unavailable, so no old/new content diff was possible. For this refresh,
pass `--waive-baseline linux-u-boot-rock-5b-plus-vendor=df85b2ee7d5359adf6fbfae39aa25b0dad266829f4a0c997939e00fa56abbde4`
to both `propose` and `check`.

On 2026-12-08, after Armbian removed more archives, the owner approved the same
waiver for two test-only vendor U-Boot baselines: ROCK 5B+ `26.11.4` and Orange
Pi 5 Plus `26.8.3`. Pass one `--waive-baseline` per replaced package.

Keep each `WAIVED` record in `review.json` and disclose it in the PR. The exact
old signed row and the new signed archive, bootloader layout and member identity
are still required. Both commands require the exact
[committed approval records](../manifests/armbian-baseline-waivers.json), a list
with one record per waived baseline; `check` also requires the same list in the
candidate commit. A `default` or
`edge` consumer rules out a waiver, as does finding the old signed size and
digest under any filename in either supplied archive directory.
Use dedicated archive directories with no symlinks in their paths or contents.
The scan rejects inputs exceeding 4096 entries or 64 MiB hashed across both
directories.
Because the approval record lives in the same repository as the change it
authorizes, the tool can check that the record is consistent, not that the
owner approved it. Changes to `manifests/armbian-baseline-waivers.json` require
the owner's explicit review, and every PR that touches the file must quote
its diff in the PR body. Shipping tracks (`default` and `edge`) can never be
waived, regardless of what the record says; the real gate for record changes
is the owner's merge approval because the repository has no CODEOWNERS and
`master` requires no approving reviews.

Review bootloader layout, FIT contents and provenance, and firmware retention and
compatibility before adopting the proposed files. The tool does not update the
kernel-only `manifests/bsp-baseline.json`. Run `run-tests`, separately verify the
live authenticated fetch, measure both production images and populated slots,
and verify the candidate boot and affected radios on real hardware before
shipping. Retain the authenticated inputs for the next review.

The daily and manually runnable upstream watch only reconciles issues. Armbian
has a separate observation and `armbian-*` reconciliation scope. It uses the
existing digest-pinned public key material from `ci/kernel-runner/keyring.sh`
without secrets. Failed transport, authentication or parsing leaves existing issues open. Firmware archive
re-spins can be detected from the content pin; the index alone cannot confirm
U-Boot member identity or `.deb` availability.

If a tagged candidate fails, merge the fix and follow the §2 repair procedure:
prove the exact merge SHA with an untagged `release/**` production candidate and
physical real-HW pass, then create the next unused CalVer patch tag at that same
commit. Never move or rerun an older tag expecting it to pick up new code.

### Signing (`build-bundle.sh`)

The orchestrator's stage 8 calls [`lib/build-bundle.sh`](../lib/build-bundle.sh)
to produce `images/<board>/<ts>.raucb` (+ `.sha256`), stamped with the
board-specific `COMPATIBLE_STRING` (`ceralive-<board-id>`) and a
`BUNDLE_VERSION` (git short SHA by default). The signing contract:

- **Leaf key only, never root.** The bundle is signed with the injected release
  `leaf-signing.key` + `chain.pem` (the intermediate chain; the leaf certificate is
  passed separately as the signer).
  The root CA key (`root-ca.key`) never touches the signing invocation — it
  stays offline, by design.
- **`assert_no_root_signing()`** is the enforced guard: it greps the *rendered*
  signing command for `root-ca.key` and dies if it's present, then positively
  asserts `leaf-signing.key` IS the signer. This runs on every bundle build,
   native RAUC bundle path; the old OpenSSL plain-format signer is retired.
- **Verification is part of the same step.** After signing, `build-bundle.sh`
  immediately verifies the bundle against the injected `root-ca.pem` (the
   same keyring baked into the device) with `rauc info --keyring`. A bundle
   that fails to verify never leaves the build host.
- **Verity, not bit-identical signed containers.** OS and certificate-rotation
  bundles use `format=verity`; OS bundles also set `adaptive=block-hash-index` on
  the rootfs image (`lib/build-bundle.sh`), while the certificate-rotation bundle
  carries a hook-installed `certs.tar` with no `adaptive=` setting. Native RAUC's
  CMS/verity metadata varies between signings: the signed `.raucb` is **not
  bit-reproducible**. Rootfs reproducibility and its image-version timestamp
  exception are documented in [the README](../README.md#reproducible-builds).
  Never substitute a plain-format OpenSSL bundle to claim determinism.

The RAUC signing PKI itself (root/intermediate/leaf tiers, validity, and how a
leaf or intermediate rotates through the channel without a reflash) is a
**separate** rotation procedure from the apt credentials in §7 — see
[`docs/cert-rotation-policy.md`](../docs/cert-rotation-policy.md) for the
full contract; it isn't duplicated here.

### CI determinism coverage — cross-runner build-plan gate (C6b)

CI cannot run the privileged mkosi build (no network / privileged container /
board under `DRY_RUN`), so it does **not** produce — let alone dual-host-compare —
a real signed `.raucb`. What it CAN prove is that the **build plan / input closure** resolves
host-independently.

- The [`v2-ci.yml`](../.github/workflows/v2-ci.yml) `build-plan-xrunner` +
  `build-plan-xrunner-gate` jobs resolve the `DRY_RUN=1` mkosi plan on **two
  independent GitHub-hosted runners** (`ubuntu-24.04` + `ubuntu-22.04`), hash the
  **normalized** per-board plan ([`ci/emit-build-plan-sha.sh`](../ci/emit-build-plan-sha.sh)
  — the same task-15 normalization: strip the abs repo path → `<REPO>`, sha256 the
  single line), and fail if the two runners disagree on any board's plan sha256
  ([`ci/assert-xrunner-parity.sh`](../ci/assert-xrunner-parity.sh)). It
  extends the `build-matrix` job's **same-host** rebuild-parity into a **cross-host**
  check — catching host-dependence (hostname / arch / toolchain / an un-normalized
  path) a single host can never surface.
- **Runner diversity:** two independent GH runners of different OS images were
  chosen (not cross-OS/arch or two containers) because the DRY_RUN resolution needs
  a Linux container runtime + GNU coreutils — macOS/Windows runners can't run it —
  while `ubuntu-24.04`/`ubuntu-22.04` are guaranteed-available, fast, and ship
  different toolchains (glibc/coreutils/python/docker). It starts **advisory**
  (`continue-on-error` gated on the repo variable `XRUNNER_PARITY_BLOCKING`);
  promote it to a required check after one green in-budget run.
- **SCOPE LIMIT:** this compares the deterministic PLAN / input closure ONLY, **not
  a full `.raucb` image build**. Signed verity containers are not bit-reproducible;
  plan equality does not prove rootfs equality, artifact identity or board
  qualification. Verify the exact candidate bytes and their signatures instead.

---

## 5. R2 upload — legacy bundle pair and signed image channels

The legacy bundle-pair path below remains manual for old consumers. The new
`images.ceralive.tv` OS channel publisher is a separate, environment-gated
workflow described after it. Compare the artifact families:

| Artifact | R2 path | Publisher |
|----------|---------|-----------|
| Feature-sysext add-ons | `addons/{os_version}/{board}/{feature}.raw` | [`lib/upload-addons.sh`](../lib/upload-addons.sh) — **exists, automatable, CI-proven under `DRY_RUN`** (`v2-ci.yml` `addon-publish` job) |
| CeraUI federation UI bundles | `ui-bundle/{ceraui-version}/*.js` | CeraUI's own `publish-release.yml` → `publish-federation` job — **exists in the CeraUI repo** |
| **OS `.raucb` OTA bundles** | `bundles/{channel}/{board}/*.raucb` | manual candidate proof, then [`publish-immutable-r2-pair.sh`](../ci/publish-immutable-r2-pair.sh); **no publishing workflow** |
| **Signed OS image channels** | `releases/{board}/{version}/` plus `channels/{channel}/{board}.json[.sig]` | [`publish-release.sh`](../ci/publish-release.sh) via approved [`publish-release.yml`](../.github/workflows/publish-release.yml) |

`apt-worker/AGENTS.md` and `apt-worker/README.md` both describe the `bundles/`
path as a pure read side (the worker range-serves whatever is already in R2)
and explicitly credit the add-on and federation paths to their respective
publisher scripts. The helper here is operator-invoked and is not a release
workflow or candidate-selection authority.

### Operator steps (today, until this is automated)

For an explicitly authorized legacy consumer, publish a bundle pair manually
from the exact candidate artifact that passed physical hardware. New capable
devices use the signed image-channel publisher below instead.
This is the manual immutable-pair recipe. The GitHub ZIP digest check below
binds the downloaded artifact archive to the candidate run; it is not the
signed-channel workflow. The signed-channel publisher validates the member
hashes it downloads.
Do not select a local build by timestamp or "newest" ordering. The candidate
contains the production bundle's original release filename and checksum; the
GitHub artifact API binds that candidate to the successful run and merge SHA.
After installing `gh`, `jq`, `unzip`, `rauc`, and the AWS CLI:

```bash
set -euo pipefail
repo=CERALIVE/image-building-pipeline
run_id=<successful-untagged-release-run-id>
merge_sha=<full-merge-sha>
board=rock-5b-plus
channel=stable
approved_root=<path-to-operator-approved-production-root-ca.pem>
# The raw-image SHA-256 you recorded while hand-testing these exact bytes on a
# real RK3588 (it must equal the candidate's own raw.sha256). Publishing is gated on it.
hand_tested_raw_sha256=<64-lowercase-hex-you-flashed-and-tested>
artifact_name="rock-5b-plus-${merge_sha}"

# Bind publication to the successful candidate-build workflow at the exact proven merge SHA.
test "$(gh run view "${run_id}" --repo "${repo}" --json headSha --jq .headSha)" = "${merge_sha}"
test "$(gh run view "${run_id}" --repo "${repo}" --json conclusion --jq .conclusion)" = success
run_event="$(gh run view "${run_id}" --repo "${repo}" --json event --jq .event)"
run_branch="$(gh run view "${run_id}" --repo "${repo}" --json headBranch --jq .headBranch)"
run_workflow="$(gh run view "${run_id}" --repo "${repo}" --json workflowName --jq .workflowName)"
workflow_id="$(
  gh run view "${run_id}" --repo "${repo}" --json workflowDatabaseId --jq .workflowDatabaseId
)"
workflow_path="$(gh api "repos/${repo}/actions/workflows/${workflow_id}" --jq .path)"
test "${run_event}" = push
[[ "${run_branch}" == release/* ]]
test "${run_workflow}" = 'Release candidate build'
test "${workflow_path}" = '.github/workflows/release.yml'
master_status="$(gh api "repos/${repo}/compare/${merge_sha}...master" --jq .status)"
[[ "${master_status}" == identical || "${master_status}" == ahead ]]

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
publisher="${tmp}/publish-immutable-r2-pair.sh"
GIT_NO_REPLACE_OBJECTS=1 git show "${merge_sha}:ci/publish-immutable-r2-pair.sh" > "${publisher}"
chmod 0700 "${publisher}"
gh api "repos/${repo}/actions/runs/${run_id}/artifacts" > "${tmp}/artifacts.json"
artifact_id="$(jq -er --arg name "${artifact_name}" '
  [.artifacts[] | select(.name == $name and (.expired | not))]
  | if length == 1 then .[0].id else error("expected exactly one live candidate artifact") end
' "${tmp}/artifacts.json")"
artifact_digest="$(gh api "repos/${repo}/actions/artifacts/${artifact_id}" --jq .digest)"
artifact_sha="$(gh api "repos/${repo}/actions/artifacts/${artifact_id}" --jq .workflow_run.head_sha)"
[[ "${artifact_digest}" =~ ^sha256:[0-9a-f]{64}$ ]]
test "${artifact_sha}" = "${merge_sha}"

# Verify the exact GitHub candidate archive before inspecting the tested bytes.
gh api -H 'Accept: application/vnd.github+json' \
  "repos/${repo}/actions/artifacts/${artifact_id}/zip" > "${tmp}/candidate.zip"
printf '%s  %s\n' "${artifact_digest#sha256:}" "${tmp}/candidate.zip" | sha256sum -c -
mkdir "${tmp}/candidate"
unzip -q "${tmp}/candidate.zip" -d "${tmp}/candidate"

candidate="${tmp}/candidate"
raw_transport="$(find "${candidate}" -maxdepth 1 -type f -name '*.raw.xz' -print -quit)"
test -n "${raw_transport}"
( cd "${candidate}" && sha256sum -c "$(basename "${raw_transport}").sha256" )
expected_raw_sha="$(awk 'NR == 1 { print $1 }' "${candidate}/raw.sha256")"
[[ "${expected_raw_sha}" =~ ^[0-9a-f]{64}$ ]]
[[ "${hand_tested_raw_sha256}" =~ ^[0-9a-f]{64}$ ]]
# Publish ONLY the exact raw image you hand-tested on real hardware: the SHA-256
# you recorded while flashing/validating must equal the candidate's own raw.sha256.
test "${hand_tested_raw_sha256}" = "${expected_raw_sha}"

release_name="$(<"${candidate}/release-bundle-name.txt")"
[[ "${release_name}" =~ ^[0-9]{8}T[0-9]{6}Z\.raucb$ ]]
approved_bundle_sha="$(awk 'NR == 1 { print $1 }' "${candidate}/good.raucb.sha256")"
[[ "${approved_bundle_sha}" =~ ^[0-9a-f]{64}$ ]]
( cd "${candidate}" && sha256sum -c good.raucb.sha256 )
test -f "${approved_root}"
test "$(openssl x509 -in "${approved_root}" -outform DER | sha256sum | cut -d' ' -f1)" = \
  "$(openssl x509 -in "${candidate}/root-ca.pem" -outform DER | sha256sum | cut -d' ' -f1)"
rauc info --keyring "${approved_root}" "${candidate}/good.raucb" >/dev/null

bundle="${candidate}/good.raucb"
sha="${tmp}/${release_name}.sha256"
printf '%s  %s\n' "${approved_bundle_sha}" "${release_name}" > "${sha}"
"${publisher}" \
  --bundle "${bundle}" --sidecar "${sha}" --expected-sha256 "${approved_bundle_sha}" \
  --bucket "${R2_BUCKET}" --endpoint "${R2_ENDPOINT}" \
  --bundle-key "bundles/${channel}/${board}/${release_name}"
```

`R2_BUCKET` / `R2_ENDPOINT` use the same S3-compatible R2 endpoint shape as
`upload-addons.sh`. Do not use a long-lived or prefix-scoped publication token.
Immediately before invoking the helper, a trusted issuer must locally sign an
R2 temporary credential with `actions: ["GetObject", "PutObject"]`, the shortest
practical TTL, and `paths.objectPaths` containing exactly these two keys:
`bundles/${channel}/${board}/${release_name}` and
`bundles/${channel}/${board}/${release_name}.sha256`. Export its access key,
secret, and session token through the standard AWS environment variables. It
must have no `DeleteObject`, list, bucket-administration, or unrelated-key
access and must expire after this one publication attempt; the helper's
conditional PUT enforces create-only writes while that authority exists.
The helper requires an AWS CLI version whose `s3api put-object` supports
`--if-none-match`. It snapshots both inputs privately and requires the snapshot
to match the already-approved candidate SHA-256 before using sidecar-first
create-only writes and exact-byte, idempotent collision recovery. An interrupted
accepted write is resumed only when the existing bytes exactly match. It never
deletes a release key. Any
mismatched collision or unverifiable read aborts before hawkBit registration;
never replace an existing release key.

### Signed channel publishing (CeraUI OS agent)

The manual `Publish signed image release` workflow asks for mode (`publish`,
`promote`, `refresh`, `prune`), comma-separated boards, channel and (for publish
or promote) OS CalVer. Publish additionally requires the **successful** release
candidate run ID. The `release` GitHub environment requires owner approval;
every invocation's publish job joins the non-cancelling shared
`ceralive-kernel-floor` group. This replaces the workflow-level
`image-release-publisher` group while retaining serialization of publish,
promote, refresh and prune. Integration of the owner's separate local
kernel-release command uses this floor contract. Kernel/image builds remain local; this does
not add a kernel tag-triggered build or dispatch workflow. A
workflow `refresh` accepts exactly one board and requires the operator's observed
`expect_serial` and **quoted** JSON `expect_etag`. It fetches that board's JSON
and ETag again in the approved job, refuses stale/missing inputs, and forwards
both as `--expect-serial` / `--expect-etag` to the publisher. Read the current
signed pointer and its R2 ETag using the procedure below before dispatch; do
not enter an unquoted digest or use a serial from another board.

The issue-only upstream watcher opens an advisory within 30 days of a stable or
beta manifest's expiry. Its copyable refresh command includes `expect_serial`
and shell-quoted `expect_etag` from the **same HTTP response**, retaining the
literal double quotes in the ETag value. The public manifest endpoint preserves
the R2 JSON ETag (checked read-only against `head-object` on 2026-10-20).
A missing, weak or malformed ETag stops the watch rather than producing an
unusable command. The advisory is an observation, not approval: review the
signed pointer before dispatch, and re-observe if the workflow refuses drift.

A release-candidate archive must include `good.raucb`, both transport checksums,
`raw.sha256`, `packages.lock.json` and `kernel-artifact.json`. Current `.raw.xz` candidates are copied as they
are; earlier `.raw.zst` candidates are decoded and recompressed to actual xz. In both
cases the bytes after decompression must match the
original raw SHA. The publisher independently rechecks both file hashes and
pins `min_ceraui_version` from the repo-local CeraUI version registry. If the
candidate lacks a package lock (older releases), it is **not** publishable.
The candidate also carries `os-release-version`, the CalVer the build baked into the image
(`CERALIVE_OS_RELEASE_VERSION`); `ci/check-candidate-os-version.sh` refuses to publish a
candidate with no stamp or a stamp that differs from the requested `version`, because
devices report the baked version. Set the variable before building the image.
`ci/check-os-version-month.sh` also refuses a new build or `publish` whose version is not in the
current UTC month (`YYYY.M`), so a stale variable cannot ship a past-month label; rebuild with the
current month instead. `promote`, `refresh` and `prune` are not month-checked.
Before approving, the owner must match the candidate run SHA/artifact and the
real board hand-test; the workflow verifies the successful run and its downloaded
archive, but does not perform a physical board test.

For RK3588, the publisher derives the installed kernel's exact package/version/
digest from the **candidate's** package lock, requires authenticated
`ceralive-kernel` origin, checks it against that version's released artifact,
and cross-checks the candidate artifact identity when present. A newer kernel
manifest in the publishing checkout cannot change this identity. It writes
immutable `releases/<board>/<CalVer>/kernel.json` and `kernel.json.sig`, signed
with the same dedicated channel key. The sidecar has schema 1, board, os_version
and kernel `{package,version,deb_sha256}`. Deterministic, attribute-free CMS
allows exact-byte retries. No field is added to the strict channel manifest.

Both publish and promote inventory **all boards'** published channel membership
markers, authenticate their kernel sidecars with the channel trust root, and
compare against the maximum OS/kernel release floor. A lower candidate fails
`os_kernel_below_floor` before publishing any marker/channel pointer. Missing,
malformed or unsigned historical sidecars stop the gate; they are not treated
as version zero. Historical releases must therefore have reviewed signed
sidecars before a new managed-kernel publication. x86-minipc has no managed
CeraLive source kernel and is outside this RK3588 version floor.
`--floor --os-releases DIR` can inspect an already verified local snapshot;
`CERALIVE_KERNEL_HISTORY_DIR` supplies local immutable kernel metadata, otherwise
the gate reads release metadata through `gh`. Neither path supplies kernel
`.deb` bytes: production image candidates take those only from authenticated
CeraLive APT.

The release is stored under `releases/<board>/<CalVer>/`: 268435456-byte
create-only parts for both `bundle.raucb` and `flash.raw.xz`; one schema-1
`index.json` with both files' complete digests, sizes and ordered parts;
`packages.lock.json`; `SHA256SUMS`; the signed `kernel.json`/`kernel.json.sig`
pair; and create-only
`channels/<channel>` membership marker. All immutable writes use the same
conditional/exact-byte-recovery primitive as the legacy publisher. Only after
they succeed does the publisher sign the strict schema-1 channel manifest with
the dedicated `CeraLive OTA Manifest Signer` (codeSigning only, **not** the
dual-EKU bundle signer), upload the detached DER CMS `.sig`, and put `.json`
**last**, conditional on the previous channel ETag. Its serial increases once
per publish/promotion/refresh on that channel, and the 90-day validity window
starts at that operation. `refresh` retains version and artifact bytes and
uploads **no parts**; it is required before a rarely-released channel expires.
`promote` requires a beta manifest naming the exact version and matching the
immutable index; it uploads no parts. A failed conditional manifest write is a
serial replay refusal, not licence to overwrite a release object.

After chain verification against the root, both the publisher's signing check
and every existing-pointer read pin the CMS leaf's RFC2253 issuer DN exactly to
`CN=CeraLive RAUC Intermediate CA,O=CeraLive` (production) or
`CN=CeraLive RAUC Bench Intermediate CA,O=CeraLive` (non-production bench).
The supplied `intermediate-ca.pem` is an untrusted chain candidate, not a
requirement that OpenSSL use it: a root-direct leaf could otherwise pass the
chain, dedicated CN and EKU checks. A different or near-miss issuer fails even
when its signature chains to the same root. The downloader applies the same
issuer rule with `--keyring`.

**Signed board identity is not the filename stem.** `board` and the release
URL use the product manifest stem (`orange-pi-5-plus`); `compatible` is derived
through the validated board resolver's `BOARD_ID` (`orangepi5-plus`) and equals
the signed RAUC bundle/system.conf value `ceralive-orangepi5-plus`. Rock's
stem and `BOARD_ID` both happen to be `rock-5b-plus`. The publisher reads the
immutable index and every part back from R2, validates part and whole-file
lengths/digests, then runs `rauc info -C keyring:check-purpose=codesign`
against the reconstructed bundle and an explicit `RAUC_BUNDLE_KEYRING`. Missing
root, missing part, invalid signature, wrong compatible, or wrong signed pointer
URL/digest aborts before any channel signature or JSON write. `publish` also
preflights its candidate signature before any immutable write.
`tools/flash-download.sh --board <board> --keyring <reviewed-manifest-root.pem>`
uses the same resolved `BOARD_ID` for compatible, and requires the CMS signer
CN `CeraLive OTA Manifest Signer`, Code Signing EKU, no E-mail Protection, and
one of the two exact intermediate issuer DNs above.
Without `--keyring` the downloader is intentionally **unauthenticated**: SHA-256
checks detect transfer corruption, not a malicious replacement; its output
must not be treated as a trusted release. An invalid pre-existing `flash.raw`
is removed before extraction, so a failed decode cannot leave unverified bytes
under the final raw pathname.

`promote` and `refresh` verify the prior channel CMS under the dedicated manifest signer
root; only refresh accepts the old, demonstrably wrong product-stem compatible
as a source and replaces it with the verified value. It never treats that
legacy claim as install authority. Refresh requires `--expect-serial` and the
quoted, observed `--expect-etag` of the current JSON, checked again before
signature-first/JSON-last ETag CAS. If JSON CAS fails while the old JSON ETag
is still current, a conditional write restores the old signature; a concurrent
change is not overwritten. No immutable release is re-signed or rewritten.

The two channel objects are **not atomic**. Before changing `.json.sig`, the
publisher creates an immutable recovery intent under
`channels/<channel>/<board>.json.recovery/`, keyed by the prior JSON ETag,
operation and version. It contains byte-for-byte copies of the previously
CMS-signed pair (if present) and the new pair; it is not trusted merely because
it exists. On retry after a process dies between the signature and JSON PUT,
the publisher checks the prior JSON against its observed ETag and saved bytes,
verifies **both** CMS signatures and signer identities, checks the new serial,
board/channel/version and indexed artifact identities against the reverified
RAUC bundle, and requires the currently exposed signature to match the saved
new signature exactly. Only then may it commit the saved new JSON with
`If-Match` against the prior ETag and verify the resulting pair by readback.
For an interrupted first publication (no prior JSON), the next identical
`publish` reuses the authenticated intent and commits with `If-None-Match`.
Foreign signatures, changed JSON/ETag, drifted parts/index, absent trust roots
and stale refresh preconditions fail closed: **never re-sign the old JSON** or
delete/rewrite immutable release bytes to bypass the refusal. The intent is
retained as an audit/retry record; ordinary successful operations also create
one. During the interval between the two PUTs readers may still see an
unverifiable pair and must fail closed; this is recoverability, **not** atomic
availability or a guarantee of uninterrupted service. Retry the same reviewed
operation with the same preconditions; if the pair is foreign/drifted, stop and
adjudicate rather than forcing a write.

**Recovery integrity [EXISTS]:** release-index schema/chunk checks, reconstructed
whole-file size/SHA-256 checks and the verified RAUC bundle's exact compatible
are mandatory even when recovery is reached through a conditional channel read.
Each failed check explicitly aborts; Bash `set -e` alone is not a guard inside
functions invoked by `if`, `!`, `&&` or `||`. Both real and dry-run recovery
refuse before the channel JSON PUT or `PLAN recover` on any such failure.
Every authenticated existing pointer must also name the requested schema,
board and channel and carry a valid serial/version identity. A validly signed
beta manifest on the stable key is refused, not re-signed as stable, by publish,
promote, refresh and prune. Publishing may already have attempted create-only
release objects before it reads that existing pointer; the refusal prevents
channel mutation, not those immutable attempts.

**Publisher dry-run [EXISTS]:** `--dry-run` never creates, replaces or deletes
remote objects, in any mode. It still performs the required reads and trust
checks. If publish, promote or refresh finds an authenticated interrupted
signature-first write, it prints `PLAN recover <channel JSON key> by JSON ETag
CAS; stop after recovery plan` and exits successfully without committing the
recovery or continuing the original operation. The pair remains mismatched;
this plan is not evidence of a repaired channel. Retry without `--dry-run` only
under the normal release authorization and preconditions. Invalid or foreign
pairs still fail closed, and prune never attempts recovery. A dry-run selftest
only prints its synthetic round-trip plan; it uploads nothing and installs no
remote-cleanup trap. The recording-stub regression is
`bash tests/publisher-dry-run.test.sh`; the real-mode publication, CMS and RAUC
contracts remain in `bash tests/publish-release.test.sh`.
The recording suite also rejects cross-channel replay in dry-run and real modes,
invalid recovery release metadata, foreign-root next signatures and a mismatched
pair with no recovery intent. Its remote-call allow-list records all AWS calls,
including unsupported non-`s3api` invocations, before deciding whether they are
read-only.

The workflow materializes the RAUC root separately from the CMS manifest
signer: stable/beta (and promotion to stable) use `RAUC_RELEASE_PKI_TAR_B64`'s
production `root-ca.pem`; drill requires the separately provisioned
`RAUC_BENCH_ROOT_CA_B64` (base64 of the bench root certificate). A missing
secret fails closed. For a reviewed **pointer-only Orange drill repair** after
both the publisher and device consumer fixes pass their own reviews, use this
procedure; it is **not authorization to run it during a blocked drill**:

```bash
# Export R2_IMAGES_ENDPOINT, R2_IMAGES_ACCESS_KEY_ID and
# R2_IMAGES_SECRET_ACCESS_KEY through the private credential source first.
export RAUC_BUNDLE_KEYRING=<reviewed-bench-root-ca.pem>
export OTA_MANIFEST_SIGNER_DIR=<reviewed-manifest-signer-directory>
bucket=ceralive-images
endpoint="$R2_IMAGES_ENDPOINT"
key=channels/drill/orange-pi-5-plus.json
work="$(mktemp -d)"    # remove this private directory after verification
aws s3api get-object --bucket "$bucket" --endpoint-url "$endpoint" --key "$key" "$work/old.json"
aws s3api get-object --bucket "$bucket" --endpoint-url "$endpoint" --key "$key.sig" "$work/old.sig"
etag="$(aws s3api head-object --bucket "$bucket" --endpoint-url "$endpoint" --key "$key" --query ETag --output text)"
test "$etag" = "\"$(openssl dgst -md5 "$work/old.json" | cut -d' ' -f2)\""
openssl cms -verify -binary -inform DER -in "$work/old.sig" -content "$work/old.json" \
  -CAfile "$OTA_MANIFEST_SIGNER_DIR/root-ca.pem" -purpose any -signer "$work/old-signer.pem" -out /dev/null
test "$(grep -c '^-----BEGIN CERTIFICATE-----$' "$work/old-signer.pem")" = 1
subject="$(openssl x509 -in "$work/old-signer.pem" -noout -subject -nameopt RFC2253)"
cn_pattern='(^subject=|,)CN=CeraLive OTA Manifest Signer(,|$)'
[[ "$subject" =~ $cn_pattern ]]
eku="$(openssl x509 -in "$work/old-signer.pem" -noout -ext extendedKeyUsage)"
[[ "$eku" == *'Code Signing'* && "$eku" != *'E-mail Protection'* ]]
issuer="$(openssl x509 -in "$work/old-signer.pem" -noout -issuer -nameopt RFC2253)"
case "$issuer" in
  'issuer=CN=CeraLive RAUC Intermediate CA,O=CeraLive'|\
  'issuer=CN=CeraLive RAUC Bench Intermediate CA,O=CeraLive') ;;
  *) printf 'refused manifest signer issuer: %s\n' "$issuer" >&2; exit 1 ;;
esac
python3 - "$work/old.json" <<'PY'
import json,sys
m=json.load(open(sys.argv[1]))
assert (m['schema'],m['board'],m['channel'],m['version'],m['serial'],m['compatible']) == \
       (1,'orange-pi-5-plus','drill','2026.10.6',4,'ceralive-orange-pi-5-plus')
assert m['bundle']['sha256']=='1820b2b0035b1c3cfa9ff04fcce97a38535c21b793db0e49204b74455dc7f46e'
PY
# Re-run only after both repo reviews, device binary verification, and bench approval.
bash ci/publish-release.sh refresh --board orange-pi-5-plus --channel drill \
  --expect-serial 4 --expect-etag "$etag"
```

The command itself re-reads and verifies the immutable 2026.10.6 index,
bundle parts, whole digest and RAUC signature/compatible under the bench root.
It updates `channels/drill/orange-pi-5-plus.json{,.sig}` and creates an immutable
`channels/drill/orange-pi-5-plus.json.recovery/` intent. The existing release
prefix, Rock pointer and stable/beta pointers are untouched. If the
live serial, ETag, bundle digest or signer differs, **stop**, never force a
same-version overwrite. Afterwards fetch both new objects over the public
`https://images.ceralive.tv/channels/drill/orange-pi-5-plus.json{,.sig}` origin
(not just R2), repeat the CMS, signer CN/EKU and exact issuer checks above with
`-content <fetched.json>` and the reviewed manifest root, and confirm signed
`serial:5`, `board:orange-pi-5-plus`, `compatible:ceralive-orangepi5-plus`,
unchanged `version`, bundle/flash URLs, sizes, hashes and lock URL. Verify the
served bundle with `rauc info` under the reviewed bench root and match its
whole-file SHA-256 to the signed pointer. A CMS-valid but false compatible is
not a successful repair.

`prune --board <b> --channel-family` inventories all release keys, protects every
version referenced by **any** of the three current CMS-verified channel pairs,
keeps the three newest marked stable/beta versions across those two channels combined and
one newest drill version, and deletes only eligible keys under that board's
`releases/` prefix. A version with **no channel marker** is never pruned.
The workflow supplies the existing manifest-signer root to prune as well as
publish/refresh. Before planning or deleting any release key, prune requires
every present channel JSON to have a valid `.json.sig` under that root (including
the dedicated signer identity); a missing or mismatched signature refuses the
whole operation. An absent channel remains absent, not a fabricated reference.
`--dry-run` performs the real inventory/read and prints exact planned keys with
no R2 mutations; use it before pruning. `--selftest` publishes a unique synthetic
600 MiB logical file in three parts, compares an HTTP Range crossing the first
part boundary, and cleans up only the unique test prefix. Local stub/CMS contract:
`bash tests/publish-release.test.sh`. Live publishing by this executor is
restricted to `drill`; stable/beta require the owner to approve and dispatch.

### Legacy hawkBit registration (manual/operator-driven, updater dormant)

The retained private hawkBit tooling ([`fleet/hawkbit/`](../fleet/hawkbit/)) can
register an explicitly authorized legacy bundle. It is not part of the unified
orchestrator or a reason to re-enable the dormant updater. For that legacy path:

```bash
cd fleet/hawkbit
set -a; source .env; set +a
EXAMPLE_BUNDLE_FILE="${release_name}" ./provision.sh
```

`provision.sh` creates the RAUC software-module type, registers the artifact
**metadata only** (filename + sha256 — hawkBit never stores the blob; devices
fetch the blob straight from R2 via the artifact-URL rewrite, see
[`fleet/hawkbit/README.md`](../fleet/hawkbit/README.md)), and creates a
`compatible`-filtered distribution set. Triggering the actual rollout to
targets is a separate, deliberate operator action (a fresh rollout is created
**paused** and must be explicitly started) — either via `platform-bridge.sh
trigger_rollout` or the Management API directly. The operator dashboard for
this is deferred to `ceralive-platform` (task 43 in the fleet integration
contract); it does not exist in this repo.

---

## 6. Verification

Two verification passes bracket the whole path, one before ship and one after:

**Pre-flash (build-time, offline, this repo):**
[`tests/preflash-verify.sh`](../tests/preflash-verify.sh) checks GPT
geometry plus `sgdisk -v`, both idblock and parsed second-stage FIT, the compiled
boot selector and board metadata, the seeded boot state, complete arm64
kernel/DTB/initrd sets in A and B, destination capacity, and — the one
relevant to this doc — that the `.raucb` parses and carries the expected
`Compatible=` string. Pass the exact block-device size with
`--target-size-bytes`; see [`docs/DEVICE-BRINGUP.md`](DEVICE-BRINGUP.md) §3 for
the expected nine-green-check output. For FIT images with external data, the gate
separates the FDT metadata `totalsize` from the full payload extent, bounds every
declared payload within the image and 8 MiB bootloader budget, and verifies each
payload against its SHA-256 hash node before authorizing a flash.

**Post-install (on the fielded device):**

```bash
ssh ceralive@<device> 'rauc status'
ssh ceralive@<device> 'systemctl status ceralive-healthcheck.service'
```

`ceralive-healthcheck.service` is the gate that decides whether the newly
booted slot gets `rauc mark-good` — see §8 for the full rollback contract this
feeds into. For the legacy tooling only, hawkBit's Management API reports per-target action status
(`RUNNING` / `FINISHED` / `ERROR`) for anyone tracking a fleet-wide rollout,
per the integration contract in `fleet/integration-contract.md`.

The operator's §3 hand-test on real hardware already proves the rollback and
healthcheck contract against real silicon **before** the bundle ships —
post-install verification on a fielded device is confirming that the same proven
contract held for this specific rollout, not re-deriving it from scratch.

---

## 7. Runbook: rotating the apt.ceralive.tv build credentials

Scope: `APT_GPG_PUBLIC_B64`, `APT_CLIENT_CRT_B64`, `APT_CLIENT_KEY_B64` — the
three secrets `fetch-debs.sh::fetch_first_party()` needs to pull the
first-party `.deb`s from `apt.ceralive.tv` during a real (non-`DRY_RUN`) build:
the five CeraLive runtime packages (`libsrt1.5-ceralive`, `cerastream`,
`gstreamer1.0-libuvcsrc`, `ceralive-device`, `srtla`) plus the ModemManager
closure and its support and credentials companions, exactly the set in
`FIRST_PARTY_APT_PKGS`.
The image's APT-source writer is
[`mkosi/customize/apt-ceralive-repo.sh`](../mkosi/customize/apt-ceralive-repo.sh),
which configures the image's own authenticated source. The new runtime image
gets its fleet mTLS pair from `ceralive-apt-credentials=1.0.1`, not a baked copy
of CI's private APT client key. Build-only credentials and reusable build caches
must not become runtime credential or release-authority inputs.

This is a **distinct** rotation from the RAUC signing PKI in
[`docs/cert-rotation-policy.md`](../docs/cert-rotation-policy.md) — that
doc governs the leaf/intermediate/root chain that signs `.raucb` bundles; this
section governs the mTLS + GPG credential that authenticates a **build host**
to the `apt.ceralive.tv` package feed. Don't conflate the two.

### Where they live today

`v2-ci.yml`'s build-matrix job runs `DRY_RUN=1` specifically so it never needs
these values (its own header comment says so: "No secrets are referenced"). The
protected release candidate workflow (`release.yml` calling
`release-candidate-build.yml`) reads them from repository Actions secrets for
release pushes/tags. The operator's bench flash-and-verify tool
(`verify-and-flash-candidate.sh`) takes the board IP (bench SSH uses port `22`),
stable UART path, approved Maskrom USB identity hash for that board's fixture,
and absolute path to the mode-`0600`
host-local UART signing key as its own inputs. The verifier rejects
that key before USB access unless its derived public key equals the verifier baked
into the candidate. SSH is fixed to root. Loader
bytes travel inside the candidate artifact, and the board-login key is generated
and revoked per run; it is neither a runner variable nor a stored secret.
The release workflow keeps the values env-only and materializes them after cache restore; they are never
part of a cache key or Docker build context.

The current candidate build reads these three values as repository Actions
secrets from the reusable `release-candidate-build.yml` job, which has no
separate approval environment. Publication uses the owner-approved `release`
environment and kernel release uses `kernel-release`. These are distinct scopes: do not describe
build credentials as `production` environment secrets, and do not move them into
an environment without changing the workflow. Any additional authenticated build
path must keep the contract `fetch-debs.sh` expects: env-only, base64-encoded,
never written to disk outside the isolated per-run apt state dir.

### Half-supplied-pair-is-fatal behavior

`APT_CLIENT_CRT_B64` and `APT_CLIENT_KEY_B64` are a **matched pair** — the mTLS
cert and its key. Both `fetch-debs.sh` (`fetch_first_party()`, line ~552-555)
and its device-side twin `apt-ceralive-repo.sh` (`install_mtls_cert()`, line
~63-69) enforce the identical rule:

```bash
if [[ -n "${crt}" && -z "${key}" ]] || [[ -z "${crt}" && -n "${key}" ]]; then
  die "incomplete mTLS pair: set BOTH APT_CLIENT_CRT_B64 and APT_CLIENT_KEY_B64, or neither"
fi
```

Setting only one of the pair is treated as a misconfiguration and **fails the
build loudly** — never a silent skip, never a fallback to an unauthenticated
fetch. Setting **neither** is a valid, supported state (the build proceeds
without mTLS, GPG-only — e.g. for a package feed that doesn't require client
certs); setting **exactly one** is always a hard error. `APT_GPG_PUBLIC_B64` is
independent of the mTLS pair. Without it, a normal fetch defaults to plan-only.
A production fetch or one that requires the APT kernel fails on missing
credentials instead. Neither attempts an unverified download.

### Rotation procedure

1. **Generate the new credential set** at its source of truth (the
   `apt.ceralive.tv` operator side — GPG keypair for repo signing, mTLS
   CA-issued client cert/key for the build-host identity). This is outside
   this repo's scope; whoever operates `apt-worker`'s upstream signing/CA
   process owns key generation.
2. **Base64-encode each value** exactly as the consumers expect (a single
   `base64` pass over the raw PEM/keyring bytes — no PASERK-style double
   wrapping, unlike the PASETO key contract in
   [`docs/paseto-key-provisioning.md`](../docs/paseto-key-provisioning.md)):
   ```bash
   APT_GPG_PUBLIC_B64="$(base64 -w0 < new-ceralive-archive-keyring.asc)"
   APT_CLIENT_CRT_B64="$(base64 -w0 < new-client.crt)"
   APT_CLIENT_KEY_B64="$(base64 -w0 < new-client.key)"
   ```
   The current secret is armored `.asc`; a binary `.gpg` public keyring is also
   accepted for compatibility. Before mkosi runs, the native host or canonical
   builder executes `lib/dearmor-apt-keyring.sh`, verifies the resulting binary
   OpenPGP keyring with `file(1)`, and forwards only the binary payload into the
   runtime postinstall. This is build-only tooling: the device image must not gain
   `gpg` or `file` for this conversion.
3. **Update wherever the current values are stored** — today, that means every
   place a human or private CI job keeps them (local `.env`, a secrets
   manager, or GitHub repository secrets, which the protected release workflow's
   candidate job already reads). Set all three, or leave the mTLS pair both
   unset; never touch only one of
   `APT_CLIENT_CRT_B64`/`APT_CLIENT_KEY_B64` in isolation, or the next build
   fails the half-supplied-pair guard.
4. **Verify with a real (non-`DRY_RUN`) fetch** before relying on the new
   credentials for a release build. An owner-approved standalone fetch is not a
   release gate. If one is needed, set `family_manifest` to the selected family
   manifest and `verification_root` to an approved scratch directory with room
   for the downloads. Use a private destination and scope its cleanup to that run:
   ```bash
   (
     set +x
     umask 077
     : "${APT_GPG_PUBLIC_B64:?load the current repository keyring}" \
       "${family_manifest:?select a family manifest}" \
       "${verification_root:?select an approved scratch directory}"
     dest="$(mktemp -d -- "$verification_root/apt-check.XXXXXXXX")" || exit 1
     trap 'status=$?; if ! rm -rf -- "$dest"; then
       printf "Could not remove private APT scratch: %s\n" "$dest" >&2
       exit 1
     fi; exit "$status"' EXIT
     DRY_RUN= CERALIVE_SEALED_INPUTS= CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR= \
     APT_GPG_PUBLIC_B64="$APT_GPG_PUBLIC_B64" \
     APT_CLIENT_CRT_B64="${APT_CLIENT_CRT_B64:-}" \
     APT_CLIENT_KEY_B64="${APT_CLIENT_KEY_B64:-}" \
     ./lib/fetch-debs.sh --family "$family_manifest" --dest "$dest"
   )
   ```
   Require a successful authenticated fetch against the intended first-party
   origin. A `dry_run=1` run or a sealed/local package replay is not evidence.
   When verifying a new mTLS pair, load both values before running the check.
   `mktemp -d` creates a mode-0700 directory. The fetch decodes the credentials
   under `<DEST>/debs/.apt-state-firstparty/`: `certs/client.crt` (0644),
   `certs/client.key` (0600, or 0400 when the apt sandbox user takes it),
   `ceralive-archive-keyring.gpg` (0644), `ceralive-archive-keyring.raw`,
   `ceralive.sources`, plus its `lists/` and `cache/`. Treat that tree as secret,
   never print or copy those files, and remove it with the scoped trap.
   If cleanup fails, restrict access to the reported scratch path and
   resolve the cleanup failure before treating the check as complete.
   A successful run logs `first-party: staged <count> .deb(s) from
   https://apt.ceralive.tv/...`, where `<count>` is the number of entries in
   `FIRST_PARTY_APT_PKGS` (16 today). Any GPG/mTLS mismatch fails loudly at
   `apt-get update`/`download`, not silently.
5. **Revoke the old credential set** at the source of truth once every build
   host/CI job that used it has confirmed the new one works — there is no
   device-side impact to rotating these (they are build-time only; a fielded
   device never sees `apt.ceralive.tv`'s mTLS client cert).
6. **Never commit or log any of the three raw values.** They must only ever
   exist base64-encoded, in-memory, in an environment variable, or inside a
   secrets manager — the same invariant `fetch-debs.sh`'s own header comment
   states ("NEVER hardcoded, NEVER logged, NEVER committed").

### Rotation cadence recommendation

- **GPG keyring (`APT_GPG_PUBLIC_B64`):** rotate on the same cadence as the
  `apt.ceralive.tv` repo-signing key's own policy (align with whatever
  interval `apt-worker`'s operators set for `Release`/`InRelease` signing) —
  **at minimum annually**, sooner on any suspected compromise.
- **mTLS client cert/key (`APT_CLIENT_CRT_B64` / `APT_CLIENT_KEY_B64`):**
  treat as a **build-host identity credential** — rotate on a **≤1 year**
  cycle, mirroring the RAUC leaf-certificate rotation window (≤2y) but
  tighter, since this credential authenticates every real build rather than
  every OTA bundle. Rotate immediately if a build host is decommissioned or a
  laptop/CI runner holding the credential is lost or compromised.
- In both cases, treat "half-supplied pair" failures during rotation as a
  signal to **stop and check the update**, not to work around it — the guard
  exists precisely to catch a rotation applied to only one side of the pair.

---

## 8. Runbook: fleet response to a bad `.raucb`

Scope: what happens — automatically, on-device — when a published OTA bundle
turns out to be broken, and what an operator does to stop it from spreading
further or to pull it from circulation.

The one-time Bookworm → Trixie/mainline transition has an additional compatibility
profile and an exact two-arm bench drill (deliberate failure → automatic Bookworm
rollback, then healthy apply + `/data` JSON survival). Run
[`ota-bookworm-trixie-transition.md`](ota-bookworm-trixie-transition.md) before
using the generic fleet-response procedure below. Todo 12 establishes the
offline contract; todo 16 executes it on hardware.

### The A/B fallback contract (automatic, on-device, no operator action needed)

RAUC's A/B slot model provides bounded automatic rollback for a bad update when
the factory image passed the A/B preflash gate and the board-specific hardware
cycle has passed. The software contract is exercised by
[`tests/rauc-rollback.sh`](../tests/rauc-rollback.sh) (run live on real
hardware as part of the §3 operator hand-test, and in a MOCK mode that drives the
same shipped scripts without hardware):

1. `rauc install` marks the inactive target bad and writes the new bundle there.
   It does not select it (`activate-installed=false`): arming and activating through
   `ceralive-rauc-activate` makes it primary afterwards. If installation is
   interrupted, the currently-running slot remains primary.
2. On reboot, the device boots the new (now-primary) slot with a **bounded
   bootcount budget** (`BOOT_ATTEMPTS`, default 3).
3. `ceralive-healthcheck.service` runs after boot and decides the slot's fate:
   - **Healthy** (local checks pass, even if the receiver TCP probe
     warns) → `rauc mark-good`. The slot's bootcount resets, and the
     switch to the new slot is now **permanent** — a subsequent reboot does
     **not** revert, even after the confirmation.
   - **Unhealthy** (e.g. a stripped/missing encoder binary, service
     inactive) → the healthcheck does **not** confirm. The slot's bootcount
     bleeds down (3→2→1→0) across repeated boot attempts.
4. Once the bad slot's bootcount is exhausted, the boot selector (U-Boot's
   `boot.scr` on RK3588, GRUB's `grubenv` A/B selector on x86 — see
   `mkosi/platform/x86/README.md` §2 for the x86 mirror of this contract)
   **automatically falls back** to the last-known-good slot. The device
   resumes streaming on the old, still-good software with **zero operator
   intervention**. On RK3588 this also holds if the power fails before the old
   slot is healthy again: when no attempts are left, only a slot that passed its
   health check can start, and a slot that then used up its attempts loses that
   standing once the other slot passes. This does not prove that the chosen slot
   still works: if power cuts used up the attempts of a working slot, the other slot
   passes and a package update breaks it before the mirror runs, the broken slot is
   the last resort ([when the bit goes](../mkosi/platform/boot/README.md#how-rollback-happens)).
5. The [manual stream guard](agents/key-facts.md#manual-stream-guard) prevents
   `ceralive-update` from starting an install while `cerastream.service`,
   `srtla.service` or `srtla-send.service` is active. It does not govern
   [CeraUI updates](../README.md#update-paths--unified-orchestrator-image-qualification-partial).

The A/B contract covers the **ModemManager 1.24 closure** the same way it covers
every other baked package: the nine fork `.deb`s (`modemmanager` +
`libmm-glib0`/`libqmi-*`/`libmbim-*`/`libqrtr-glib0`, all `~ceralive.3`) are
installed into the rootfs, atomic with the RAUC slot, so a bad modem-stack bundle
rolls back with the slot — there is no separately-updatable modem partition to
strand. After a rollback the recovered slot runs whatever modem-stack version it
was built with; a bad closure never leaves a device with a half-installed
cellular stack. The generated `78-mm-ceralive-slot-uid.rules` file is likewise
per-slot rootfs content (absent while `modem_ports.status: unverified`), so it
never diverges from the running slot.

This is the automatic safety net for an already A/B-provisioned device. It does
not convert a legacy single-slot disk: that transition requires backup and a
full re-flash because the old `data` partition overlaps the new B slot. The
fleet-response actions below stop a bad bundle from reaching more devices.

### qemu-x86 fallback-selftest — the proof reference

The **x86** analogue of the RK3588 rollback contract (grubenv-based A/B,
no RAUC-specific tooling) is proven offline, with no board and no qemu, by:

```bash
tests/qemu-x86.sh --fallback-selftest
```

([`tests/qemu-x86.sh`](../tests/qemu-x86.sh) `run_fallback_selftest()`.)
It drives the **real shipped** `x86-boot-state.sh` engine (the same one the
on-device GRUB selector runs), forces a primary-slot failure by never
confirming it, and asserts:

- a single failed boot does **not** roll back yet (the slot still has budget
  — the non-vacuity control);
- once the bootcount is exhausted, the selector **does** fall back to the
  known-good slot, keyed by its `rootfs_b` PARTLABEL;
- the exhausted primary is marked `bad`, the fallback target stays `good`;
- a subsequent `mark-good` makes the recovered slot sticky (no further
  reversion).

This is the harness cited in this repo's [`docs/agents/where-to-look.md`](agents/where-to-look.md) `WHERE TO LOOK` table
as the "forced-primary-failure rollback proof" — treat a passing run of it as
the evidence that the x86 boot-state engine itself has not regressed, the same
way `rauc-rollback.sh`'s MOCK mode is the evidence for the RK3588 engine. Both
are proof of the **engine**, not a substitute for the operator's real-hardware
hand-test in §3 (the operator's RK3588 hand-test is the only accepted proof for
that board — "no qemu/mock result is accepted as the RK3588 rollback proof" per
the harness's own MOCK-mode warning banner).

### Pausing or superseding a published bundle on R2

Immutable bundle objects and their digest sidecars are never deleted or
overwritten.

**Signed image channels (the path capable devices use).** There is no pause or
rollback command for a signed channel. The response to a bad release is to
publish a fixed, **newer** OS CalVer through the same `publish`/`promote` flow
in §5, which moves the channel pointer to the fix with a higher serial. Never
delete, rewrite or reuse the bad release's `releases/<board>/<CalVer>/` prefix;
`prune` only removes versions no current channel references and that fall
outside its retention count. On the device, CeraUI refuses a channel manifest
whose serial is not higher than the one it last accepted, a version that is not
newer than the booted one, and a version on its quarantine list, which it adds
to after an OS rollback. So a device that fell back from the bad release never
retries it, and pointing a channel back at an older release does not move
devices that already run the bad one. That is a limit: a device that booted the
bad release and passed its healthcheck stays on it until the newer fix is
published.

**Legacy hawkBit tooling (dormant).** `rauc-hawkbit-updater` is disabled on new
images, so these steps apply only to a deployment still driven by the retained
hawkBit tooling. If a bundle it distributes is found to be bad:

1. **Pause the hawkBit rollout** so no further devices are offered the bad
   distribution set:
   ```bash
   curl -u "$HAWKBIT_ADMIN_USER:<pass>" \
     -X POST "http://127.0.0.1:8080/rest/v1/rollouts/<rollout-id>/pauseGroup"
   ```
   (or the equivalent `platform-bridge.sh` call once that verb is exposed; see
   `fleet/integration-contract.md` for the rollout-control surface).
2. **Supersede, never delete.** Build a fixed bundle, sign it
   (§4), upload it under a **new** timestamped filename (§5's manual steps),
   and register it with hawkBit as a new artifact/distribution set
   (`provision.sh`). Devices that already pulled the bad bundle self-heal via
   the fallback contract above regardless; devices that haven't updated yet
   get offered the fixed one instead. This avoids ever deleting an artifact a
   device might still be mid-download of.

### Healthcheck interplay

The healthcheck (`ceralive-healthcheck.sh`, gated by
`ceralive-healthcheck.service`) is what makes the fallback contract
**self-driving** rather than requiring an operator to watch every device's
boot log:

- It is the **sole** gate on marking the **booted** slot good — nothing else
  confirms the slot the board is running on. `ceralive-slot-sync.sh` marks only
  the other slot good (`rauc status mark-good other`), and only after it has
  mirrored the healthy running slot into it and verified the copy.
- Confirmation is scoped to the current kernel boot ID, stored beside the
  timestamp in `/data/ceralive/.slot-marked-good`. A previous boot's marker,
  including a legacy timestamp-only one, never suppresses checks. Same-slot
  reboots must replenish the attempt budget just as A/B swaps do; install-time
  marker removal alone cannot provide that guarantee.
- **Hostname recovery:** Hostname recovery restarts
  `ceralive-healthcheck.service` when the hostname service completes, when it
  reclaims or changes the name, or when an earlier restart is still pending.
  A failed health check does not trigger it. If the first check failed and
  recovery then runs, a passing retry confirms the running slot; another
  failure leaves it unconfirmed. Recovery does not start either sync service.
  A slot mirror that is already running is stopped and started again after the
  check passes. If the first failure blocked
  `ceralive-boot-script-sync.service`, a successful retry does not queue it
  again. The next normal boot runs it on images that ship `boot.scr`.
  The slot mirror (`ceralive-slot-sync.service`) runs only on demand.
- **Soft reboot:** A systemd soft reboot restarts userspace but keeps the
  kernel boot ID and `/run`. If the confirmation marker and health record
  still match this boot, the health check skips the streaming probes.
  An earlier confirmation does not tell you whether the restarted services
  are healthy. This image does not use soft reboot.
- The receiver probe is **advisory**, like mDNS and HTTP(S). It runs only
  when `IRL_SERVER_HOST` is set in `/data/ceralive/update.conf` and a
  non-loopback link is up. It tries TCP on `IRL_SERVER_SRT_PORT` (default
  `9000`). SRT and SRTLA use UDP. A refusal can be normal, and a TCP answer
  does not prove the receiver can take a stream.
- The local streaming checks **must pass**. `ceralive.service` must be active
  and both `cerastream` and `srtla_send` must load. The bad bundle test in
  `tests/rauc-rollback.sh` checks that a missing encoder prevents confirmation.

An operator investigating a fleet-wide rollback pattern (many devices falling
back around the same time) should start at `journalctl -u
ceralive-healthcheck.service` on an affected device — the exact failing probe
line tells you which part of the local stack did not come up.

### Resolved finding — mark-good is scoped to one kernel boot [EXISTS]

An older Rock 5B+ image treated `/data/ceralive/.slot-marked-good` as a permanent
existence flag. That allowed a stale marker to skip health checks while the U-Boot
selector decremented the slot's remaining attempts on each reboot, eventually
reporting a healthy slot as `bad`. The historical observation was a marker dated
`2026-07-19T17:06:10Z` and `BOOT_A_LEFT=0` five weeks later; it does not describe
the current healthcheck.

The unit now runs on every boot. The script reads the current kernel boot ID and
accepts a marker only if its `boot-id` matches; a previous boot's marker or an
old timestamp-only marker is ignored. After the local checks pass and RAUC
marks the running slot good, the script writes the current boot ID beside the
timestamp. A receiver TCP warning does not block this. An unreadable boot ID fails
closed. This replenishes the attempt budget on healthy same-slot reboots as well
as after an A/B switch; removal by an installer is compatible but no longer
needed for correctness. `tests/healthcheck-boot-marker.bats` exercises stale
markers and exhausted counters. Inspect the marker's `boot-id` and the current
`/proc/sys/kernel/random/boot_id` when diagnosing a mark-good decision.

---

## See also

- [`docs/DEVICE-BRINGUP.md`](DEVICE-BRINGUP.md) — the developer build/flash/dev-loop guide this doc's §4 and §6 summarize.
- [`docs/cert-rotation-policy.md`](../docs/cert-rotation-policy.md) — RAUC signing-PKI rotation (leaf/intermediate/root) — a distinct procedure from §7.
- [`docs/paseto-key-provisioning.md`](paseto-key-provisioning.md) — the sibling runbook style this doc follows for a different credential (device-token PASETO keys).
- [`fleet/hawkbit/README.md`](../fleet/hawkbit/README.md) + [`fleet/integration-contract.md`](../fleet/integration-contract.md) — the fleet rollout engine referenced in §5 and §8.
- [`docs/DEFERRED.md`](../docs/DEFERRED.md) — index of every other deferred/hardware-gated item in this pipeline.
- [`docs/kernel-release.md`](kernel-release.md) — the local kernel-only release
  runbook: version bump, candidate, gates, refused publication and the device
  records that report success or rollback.

## Candidate host and signer evidence

The protected production-candidate job builds both `rock-5b-plus` and
`orange-pi-5-plus` in production mode with the production RAUC PKI from
`RAUC_RELEASE_PKI_TAR_B64`. Each matrix job uploads `<board>-<commit sha>` and
stamps the OS CalVer from its `vYYYY.M.P` tag or the required
`CERALIVE_OS_RELEASE_VERSION` repository Actions variable on `release/**`
branch pushes. See [section 1](#1-the-path-at-a-glance) for
the cross-channel monthly patch rule. The job has a stricter host contract than local
development: it pins Docker's native Linux `default` context and fails before
BuildKit unless the daemon exposes at least 16 GiB RAM, live memory plus swap
headroom is at least 16 GiB, and both the workspace and Docker root have at
least 24 GiB free. Docker Desktop is not a supported production runner daemon.
On the persistent runner, digest-pinned, network-disabled cleanup runs before checkout and
in an `always()` step after the conditional cache save. Only `mkosi/build`, `mkosi/cache` and
`.mkosi-workspace` are generated cleanup targets. Staging, outputs and trust inputs are excluded;
release secrets and temporary roots have a separate cleanup step.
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

## Candidate identity and slot bytes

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
[storage contract](agents/key-facts.md) describes the host fixture coverage;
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

## Publisher ordering and retry safety

Production RAUC publication follows [section 5](#5-r2-upload--legacy-bundle-pair-and-signed-image-channels). Its low-level `ci/publish-immutable-r2-pair.sh` helper requires the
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
separate modes. Earlier zstd candidates are decoded and re-encoded as xz;
current xz candidates are copied as-is. Both verify the original raw checksum.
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
