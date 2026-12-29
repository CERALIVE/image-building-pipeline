<!-- Moved verbatim from AGENTS.md on 2026-10-05 by lean-rules-docs-landing-latam -->

## KEY FACTS

**Runtime test timing [EXISTS: host fixtures, not hardware qualification].**
The hostname fixture keeps the production 120-second ownership deadline and
still bounds each candidate to four probes; a four-second deadline incorrectly
treated scheduler delays in synchronous command stubs as Avahi failures.
Hostname values, collision handling and consumer restart assertions are unchanged.
Malformed-response fixtures explicitly retain their existing four-second failure
budget; they must not busy-poll a deliberately unready fake for 120 seconds.

The recent Rock Type-C correction test fixes `date +%s` at marker mtime plus
nine seconds. The existing older-than-ten-seconds case still permits a new
cycle. Time spent scheduling fixture commands cannot change the attachment age.

Fan tests drive fake-governor transitions at the real monitor's poll-sleep
boundary, after priming and after the preceding tick has consumed its state.
They sample the actual `cur_state` file at each sleep boundary, including after
the boost write, and retain the real kick sleep. A mid-kick governor decision
runs after that observation and before the timer returns. No background writer
or sampler can outrun the monitor, miss a transient kick, or outlive the test.
Production discovery, edge detection, writes, timers and restoration are unchanged.

The hung-Git fixture sleeps indefinitely, so only the real `timeout(1)` timer
can terminate it and permit the retry. Both attempts use the normal 30-second
fixture deadline; a one-second deadline also killed healthy stubs on loaded
runners. The test still requires exactly two attempts and the pinned tree.

**Kernel releases [PARTIAL: owner settings/publication pending].**
`ci/kernel-release.py` retains the immutable local candidate engine. Its
`--publish` adapter requires the exact master workflow, first attempt, approved
`kernel-release` deployment, live shared floor lease and matching completed
candidate provenance. `ci/kernel-runner/vm.py` boots one pristine KVM overlay per
job, with host-only JIT registration and RAM-only credential handoff; no host
directory shares or host credentials enter the guest. See
[the runbook](../kernel-release.md) for exact settings, start/stop and release steps.

**Immutable kernel reuse and OS downgrade floors [EXISTS].** Production kernel
image bytes come only from authenticated apt.ceralive.tv; release metadata
supplies identity, config and module inventory. Production images refuse an APT
miss; local unpublished source builds must exceed released versions. Fetch and
final locks retain the APT digest. OS publish/promote derives schema-1 signed
kernel sidecars from candidate payloads and checks the global published floor in
the shared non-cancelling `ceralive-kernel-floor` job group. Strict channel JSON
is unchanged.
See [kernel reuse](../kernel-build-from-source.md#released-kernel-reuse-exists)
and [release admission](../RELEASE-PROCESS.md#signed-channel-publishing-ceraui-os-agent).
The production source revision is `7.2.0-ceralive10`. Kernel-patches PR #35
fixes Rock USB-C camera attachment and FUSB302 Power Delivery handling.
The driver exclusions, nftables reject and Rock sink-first default remain.
Revision 9 was last published to stable APT. Revision 10 still needs a real
firmware capture, a two-board drill and publication.

**Kernel slot roles [PARTIAL: images on beta only; kernels on the stable APT only].** Slot marking stays scoped. The
healthcheck is the only `mark-good` caller for the BOOTED slot, after boot
identity and service checks. Slot-sync marks only the OTHER slot good, after a
verified mirror. Kernel staging verifies OTHER but keeps it unlisted. Only
activation lists a trial, after rechecking both records and fallback attempts.
`armed` survives interruption before selection. Permission ends with the attempt.
Health checks the running overlay before and after service probes. A refused
trial loses eligibility without spending fallback attempts. Recovery on an
unproven root never revokes OTHER. Kernel state, quarantine and per-slot
overlays live in `/data/ceralive/update-state/`; the `kernel-apt-stage`
capability is advertised only by images that carry the stager and pin CeraUI at or
above the default minimum `2026.10.1`; the images that carry it, `2026.10.102` and `2026.11.1`, are published to the beta channel only, and kernels are published to the stable APT channel only. See [staging](../kernel-staging.md) and
[activation](../ota-activation.md#local-kernel-activation-and-recovery-partial).

**Chunked OS publishing [PARTIAL — workflow and local contract complete; candidate and live drill separate].**
`ci/publish-release.sh` uses the extracted `ci/r2-immutable-lib.sh::put_or_verify`
primitive shared with the legacy RAUC pair publisher: release parts, index, lock,
checksum list and per-channel membership markers are create-only and exact-byte
recoverable. A single `index.json` carries `bundle.raucb` and `flash.raw.xz`;
the latter is genuine xz, not the candidate's zstd transport renamed. Channel
manifests carry the strict CeraUI v1 fields and the pinned CeraUI minimum. The
product manifest stem remains the signed `board`/URL key, while `compatible`
is `ceralive-<resolved BOARD_ID>` (Orange: `ceralive-orangepi5-plus`, NOT
`ceralive-orange-pi-5-plus`; Rock coincides). Before signing any publish,
promote or refresh pointer, the publisher verifies a real RAUC signature under
an explicitly provided bundle root, matches its compatible exactly, and
reconstructs the immutable indexed bundle and flash from R2 parts to check
sizes and SHA-256. Existing channel JSON must have a valid dedicated CMS
signature; refresh accepts only the historical product-stem compatible as a
repairable previous claim, with exact board/version/URLs/digests still required.
Refresh needs the observed serial and quoted ETag as explicit preconditions;
the workflow takes one board and both reviewed values, re-reads the JSON/ETag,
rejects drift and forwards those exact values. Before the signature PUT the
publisher creates a create-only recovery intent holding both CMS-signed pairs.
An interrupted write can finish by JSON ETag CAS only after authenticating the
old and new signatures, exact bytes, serial and indexed RAUC identity. Foreign
or drifted inputs are refused; the two PUTs still expose a temporary unverifiable
pair until retry, so recovery does not imply atomic availability.
an old signed Orange pointer can be corrected without changing any release key.
The workflow selects a bench root only for `drill` and the production release
root for stable/beta (including promotion); no implicit trust root is allowed.
This is code/test coverage, not a claim that serial 4 was refreshed live. The
dedicated `cert-work/rauc/ota-manifest-signer` leaf has codeSigning alone, unlike
the dual-EKU bundle leaf. After root-chain verification, signing and reading
require its exact RFC2253 issuer: `CN=CeraLive RAUC Intermediate CA,O=CeraLive`
or the non-production bench `CN=CeraLive RAUC Bench Intermediate CA,O=CeraLive`.
An untrusted intermediate offered to OpenSSL alone does not exclude root-direct
signers. Signatures upload before the channel JSON; the JSON
uses an ETag compare-and-swap and is the commit point. The `release` environment
has a required owner reviewer, and the non-cancelling workflow concurrency group
serializes writers (including refresh and prune). Markers make membership explicit:
prune retains the newest three stable/beta versions combined, newest one drill
version and every version referenced by any channel; it verifies every present
channel's CMS signature with the same manifest root before deriving references
or deleting anything, and refuses on an absent or invalid signature. The workflow
provides that root for prune too. Unmarked versions are never pruned. See
`docs/RELEASE-PROCESS.md` §5. The existing legacy bundle pair remains
available for old consumers; this workflow does not replace it.
The standalone `tools/flash-download.sh` reads the same resolved `BOARD_ID` for
RAUC compatible (not the product manifest stem), checks the CMS leaf CN, exact
issuer above and codeSigning without emailProtection under `--keyring`, and
retires stale raw output before extraction. Without a keyring it is explicitly unauthenticated;
its SHA-256 checks alone cannot establish release identity. The refresh workflow
exports R2 credentials to AWS before its direct JSON/ETag pre-read.

**First-party pin currency is a separate CI gate from artifact integrity** [EXISTS].
`ci/check-first-party-pins.py` checks both app architectures, repo-local
`versions.yaml` provenance and platform URL/filename versions against the
authenticated, committed `manifests/first-party-releases.json` catalog.
It covers the fetcher's complete app set (including capture and modem closure)
plus the CeraLive plugin and librga runtime. Missing/malformed/expired evidence
fails closed. PR evidence is bounded to seven days; real CI builds to 24 hours.
`--refresh` requires authenticated `gh` access to the private component repos,
updates evidence only, and never changes pins. It accepts a previous catalog
missing a newly added component solely for regression comparison; the new catalog
and ordinary checks still require every current component, and any previously
recorded component whose release version regresses still fails. No automatic
refresh bot ships.
Exact-version, reasoned, expiring rollback exceptions live in
`manifests/first-party-pin-overrides.json`; they cannot waive unverifiable inputs.
The registered CLI test includes both incident downgrades and executes the
actual workflow guard commands against positive and negative fixtures.
Its historical engine `.3` and plugin `.5` fixture inputs are explicit, so
refreshing the live catalog cannot invalidate the scenarios or silently turn
their downgrade mutations into no-ops. Production currency still checks the
refreshed catalog against the real pins in the separate workflow step.
`--installed` reports saved inventory drift without connecting to hardware.
Full policy, freshness limitation and rollback procedure:
[`docs/first-party-pin-currency.md`](../first-party-pin-currency.md).

**Health confirmation is boot-scoped, never install-scoped.**
`ceralive-healthcheck.service` always dispatches after CeraUI; it has no persistent
marker existence gate. The script accepts `.slot-marked-good` only when its
`boot-id` line matches the current kernel boot ID, and writes that identity only
after all existing checks and RAUC mark-good succeed. Legacy timestamp-only
markers and previous-boot markers cannot suppress verification, on either an A/B
swap or an ordinary reboot. Boot identity read failure is fail-closed.
The manual OTA marker remover remains compatible but is not required for correctness.
The legacy hawkBit marker-clear path/service are retired: a retained `.raucb`
matched their level-triggered `PathExistsGlob=` after the oneshot had removed only
the marker, causing a start-limit loop and two failed units on both bench boards.
The dormant updater is disabled and masked against first-boot presets; the
boot-aware healthcheck is unchanged.
`tests/healthcheck-boot-marker.bats` replays the stale Rock marker against actual
boot-state helpers, including exhausted counters and unhealthy negative controls.

**A CeraUI package upgrade must not re-run the boot healthcheck.** The CeraUI
postinst correctly restarts `ceralive.service` to load its upgraded binary; a
`Requires=ceralive.service` in our healthcheck unit propagated that restart to the
already-completed healthcheck while dpkg's updates directory was populated (Orange
Pi, 2026-09-28), leaving a failed unit despite an already-good RAUC slot. This
unit now `Wants=` the app and retains `After=`, so it starts on boot but does not
follow the app's install-time restart. The script still checks app activity and
dpkg integrity before mark-good: a dead app or interrupted dpkg at boot fails
closed. The boot ID, marker and RAUC semantics are unchanged. The regression
test holds a live simulated dpkg lock while checking the unit relationship and
explicitly verifies pending dpkg state still refuses confirmation. This is a
source/host-test fix, not a new board receipt.

**Device Debian sources use HTTPS and retain explicit `Signed-By`.** Both
`configure_minimal_apt` writers emit HTTPS for all three suites. A Rock board's
IPv6 HTTP path returned a carrier captive portal, producing apt `NOSPLIT`/`NODATA`
signature failures while IPv4 served the signed index. TLS prevents that content
substitution; it does not repair an unreachable IPv6 path. CeraUI's independent
per-run family probe selects the working family; never bake ForceIPv4 into the
image or disable signature/date/TLS checks. The real-writer payload regression
is in `tests/apt-mtls-and-dedupe.test.sh`. No installed board source is migrated
in place; the source change arrives with a new image.

**HTTPS sources need a CA store, and the runtime layer is the transaction that
creates one — so it bootstraps `ca-certificates` over HTTP first.** The base layer
is deliberately minimal (systemd, udev, openssh-server, dbus) and carries no trust
store, and `ca-certificates` is a member of `shared.list` — i.e. one of the very
packages the runtime postinst is about to install. Against the HTTPS sources that
is unsatisfiable: every fetch fails `SSL routines::certificate verify failed`, and
apt then reports EVERY package in the set as "Unable to locate package", stock ones
like `sudo` and `rsync` included. That is what a real `./build rock-5b-plus` did
from the HTTPS flip (2026-09-08) until this bootstrap landed — **no device image
could be built at all**, masked because `real-build-audit.yml` was already failing
earlier, at its pre-checkout cleanup.
`bootstrap_ca_trust` (`mkosi.images/runtime/mkosi.postinst.chroot`) fetches ONLY
`ca-certificates`, through a throwaway HTTP deb822 source made the sole visible one
for that single transaction via `Dir::Etc::sourcelist=/dev/null` +
`Dir::Etc::sourceparts=<tmpdir>`, then deletes it. Integrity is unchanged: the
bootstrap source carries the same explicit `Signed-By` Debian archive keyring, so
the package is still signature-verified — HTTP drops only transport confidentiality,
which apt never relied on for trust. **Nothing shipped changes**: `configure_minimal_apt`
is untouched and `debian.sources` keeps its HTTPS payload byte-for-byte (still
pinned by `tests/apt-mtls-and-dedupe.test.sh`), and every later transaction — the
rest of `shared.list`, `apt.ceralive.tv`, and the device's own updates — runs over
HTTPS against the store the bootstrap created. A tree that already has
`/etc/ssl/certs/ca-certificates.crt` skips it entirely, so it self-retires the day
the base layer grows a trust store. Do NOT "fix" this by putting the device sources
back on HTTP, by disabling peer verification, or by adding `ca-certificates` to the
base layer's minimal set.

**The real-Avahi harness needs a bounded socket path, not the image TMPDIR.**
`tests/real-avahi-hostname-contract.sh` creates its small, mode-0700 fixture at
`/var/tmp/ceralive-real-avahi.XXXXXX`, independently of the suite's `TMPDIR`.
libdbus rejects socket paths over 99 bytes: a long checkout plus
`images/ceralive-real-avahi.XXXXXX/concurrent/device-a/bus` can exceed that
before any daemon enters a network namespace. Keep disk-heavy tests on their
chosen scratch volume; do not propagate that path into this socket fixture.
D-Bus startup failures print the daemon log before trap cleanup removes it.
The long-TMPDIR regression lives in `tests/runtime-services.bats`; the real
contract still proves concurrent claims, preowned names and late-LAN merges.

**Offline image scans must not follow absolute unit aliases into the host.**
The wait-online contract scans regular unit files under the image's `/etc`,
`/usr/lib` and `/lib` systemd directories with `grep -r`, not `-R`; installed
absolute aliases otherwise cause host-relative missing-file errors. Its synthetic
absolute-alias and injected hard-dependency legs protect both directions.
`tests/mkosi-contract.bats` also requires the intentional device-side apt hygiene
in both writers; the former BUILD-only translation assertion is retired by that
policy. Executable output parity: `tests/apt-mtls-and-dedupe.test.sh`.

**RK3588 full firmware adoption supersedes the trimmed-package/1.5 GB history
below** [EXISTS — Rock candidate built and booted; new-adapter validation separate].
`firmware_packages` selects only `armbian-firmware-full`. The exact version in
`manifests/armbian-bsp-deb-versions.txt` must agree with
`manifests/armbian-firmware-content.json` before any image BSP firmware download.
The kernel-only lane gets its version from the content pin instead. Both
require authenticated metadata and staged bytes to match the content pin.
See the [pin review runbook](../RELEASE-PROCESS.md#armbian-bsp-package-pin-promotion)
for `ci/armbian-bsp-pin-diff.py`.
The production Bluetooth/UHID closure is checked before pruning; runtime roots
and all static objects survive it. Exactly two static references carry closed,
owner-reviewed `reviewed-hardware-gap` exceptions, never runtime misclassification.
Both RK3588 content ceilings are 3.5 GB; x86 stays 1.5 GB. Frozen 4096M slots each
must retain 512 MiB **bavail** and `max(ceil(inodes/10),20000)` free inodes after
population, enforced by assembly, `verify-disk.sh check-slot` and preflash.
The current per-board size baselines are wet v2 mainline/full-firmware development
hardware candidates (2026-09-26), not the historical vendor-BSP measurements.
They carry an unreleased CeraUI PR-head local .deb override and non-production
RAUC signing. Both passed the absolute size gate; neither is a production image
qualification or an installed-board measurement. The 2026-09-15 Rock RGA
candidate separately passed real size and populated-slot reserve checks; that
receipt does not qualify new Bluetooth/Wi-Fi adapters or the later R0 userspace
combination.
Contract, driver/board citations, exact gaps and executable tests:
[`docs/bluetooth-firmware-closure.md`](../bluetooth-firmware-closure.md).

**A patch-series pin update includes the independent test expectations.**
`tests/variant-contract.bats` checks the exact reviewed `patches_commit` in both
the resolver output and the kernel DRY_RUN plan. Update both assertions alongside
the manifest and the production-baseline fixtures when deliberately changing that
pin; do not derive their expected value from the manifest under test. PR #150's
RGA pin update initially left both assertions on the previous MPP-only pin.

**Island `v2026.9.4` passed Rock qualification, not a fleet release.** The
proposed `patches_commit` is kernel-patches PR #24's merged
`9a8be32fe6b54773b01c61119f578bf8cf10b08e`, carrying the approved RGA ownership
repairs. The artifact-bound Rock 5B+ remeasurement passed on 2026-09-15,
including all ten former JOURNAL-ERROR rows and restoration to production B.
Rock qualification is sufficient for this above-4-GiB memory-routing pin;
the separate librga R1 release's both-board evidence bar does not apply here.
There is no separate owner-authorization merge gate. Changes require independent
exact-head review before merge.
Reset failure now retains the faulted core's memory and power until reboot;
unload refuses rather than hangs; fault-injected recovery was not exercised. See
[`docs/kernel-build-from-source.md`](../kernel-build-from-source.md#rga-ownership-candidate--island-v202694)
for the measured tuple and proof boundaries. The post-R0-rebase image is not
claimed as a newly board-tested artifact. No package, Kconfig or layout changes
accompany this kernel pin relative to its updated base.

When diagnosing CI, distinguish expected negative-test output from a failing
suite: `tests/maskrom-first-realhw.test.sh` deliberately executes the release
workflow's immutable-candidate guard with `RUN_ATTEMPT=2`, expects rejection, and
prints `Maskrom-first real-HW contract: PASS` afterwards. Its emitted `::error::`
message is not evidence of a candidate-name collision or a failed contract.
The real release guard must continue to refuse every attempt other than 1.

**The target Debian suite and its os-release VERSION_ID have exactly ONE source
of truth, and a gate — not a convention — is what keeps it that way** [EXISTS]

`manifests/target-release.env` declares `RELEASE`, `OS_VERSION_ID` and the three
derived apt suites (`APT_SUITE`, `APT_SUITE_UPDATES`, `APT_SUITE_SECURITY`).
Before it existed those two facts were spelled out independently in ten places —
the orchestrator, `mkosi/mkosi.conf`, the runtime postinst, the device
apt-source writer, the sysext backend, the add-on builder, both add-on
descriptors, the add-on JSON Schema, `ci/validate-manifests.py` and a
board-preflight fixture. A release bump was a ten-site edit whose only failure
signal was an image that **builds, boots, and is simply wrong**: apt sources
naming the previous suite, or a sysext the kernel silently refuses to merge
because its `VERSION_ID` no longer matches the host os-release.

| Consumer | How it derives |
|---|---|
| `lib/orchestrate.sh` | `target_release_load`, then forwards `RELEASE`/`OS_VERSION_ID`/`APT_SUITE*` through `env_names` **and** `mkosi.conf` `PassEnvironment=` |
| `mkosi/mkosi.conf` | the orchestrator's `--release "${RELEASE}"` CLI flag decides every real build; the `Release=` line is a lockstep-checked MIRROR (see below) |
| `mkosi.images/runtime/mkosi.postinst.chroot` | reads the forwarded `APT_SUITE*`; **fails closed** on an unset `RELEASE` |
| `mkosi/customize/apt-ceralive-repo.sh` | `resolve_target_suites` — env first, then the mapping file; no literal fallback |
| `lib/app-layer/sysext.sh` | `SYSEXT_OS_VERSION_ID` defaults to `OS_VERSION_ID` (the sysext MERGE KEY) |
| `mkosi/app/*.sysext.conf` | `SYSEXT_OS_VERSION_ID="${OS_VERSION_ID:?…}"`, loaded by `sysext-build.lib.sh` before the descriptor is sourced |
| `lib/build-feature-sysext.sh` | `--os-version` defaults to `OS_VERSION_ID` |
| `lib/upload-addons.sh` | `--os-version` defaults to `OS_VERSION_ID` — the `{os_version}` axis of the R2 delivery key |
| `ci/validate-manifests.py` | parses the mapping into `SYSEXT_VERSION_ID` (G1) |
| `ci/capture-board-preflight.sh` | its `--self-test` os-release fixture |
| `.github/workflows/v2-ci.yml` `addon-publish` | sources the reader for its fixture stem and its expected `addons/<ver>/` keys |

Six things are worth knowing before touching any of it:

- **`ARMBIAN_SUITE` IS NOT THIS, and must never be derived from `RELEASE`.** It
  names the archive the kernel/DTB/U-Boot/firmware `.deb`s are fetched from —
  BSP-deb provenance, versioned on Armbian's own schedule. Armbian may keep
  publishing the RK35xx vendor BSP under an older suite long after the rootfs has
  moved on, so collapsing the two would silently repoint the boot stack at a
  suite that does not carry it. Both `lib/orchestrate.sh` and `lib/fetch-debs.sh`
  keep it as its own knob, and `tests/target-release-derivation.test.sh` §E is a
  named regression pin against merging them.
- **mkosi expands `${VAR}` in PATH-typed settings ONLY — never in
  `[Distribution] Release=`.** Verified against the pinned mkosi 26: a
  `Release=${RELEASE}` survives verbatim into `mkosi summary`, so writing one
  would bootstrap a suite literally called `${RELEASE}`. That is why the
  orchestrator passes `--release` on the CLI (the same shape as
  `--cache-directory`) and `mkosi.conf` keeps a mirrored literal instead. Do not
  "clean this up" into a variable.
- **Three sites are MIRRORS because they can read no shell or Python file at
  all** — `mkosi.conf` `Release=`, `addon.schema.json`'s `versionId.const`, and
  the `manifests/addons/*.json` descriptors. `ci/check-suite-literals.sh` check
  [2/2] compares each against what the mapping DECLARES and fails on any
  disagreement, so a half-finished release bump is refused loudly rather than
  shipping a device whose apt sources and whose sysext merge key disagree. That
  is not hypothetical: the todo-9 scratch flip caught exactly 7 of them.
- **The gate accepts a literal only WITH A STATED REASON.**
  `ci/check-suite-literals.sh` check [1/2] sweeps every tracked *and untracked*
  file (so a fresh hardcode is caught before `git add`) and rejects any
  `bookworm` / `VERSION_ID=12` occurrence that is not annotated
  `suite-literal-ok: <reason>` on the line, on the line above (for data rows), or
  `suite-literal-ok(file): <reason>` file-wide. An EMPTY reason is rejected — the
  reason is the point. `--list` prints every accepted occurrence with what
  accepted it; `--self-test` proves the gate can reject, in both directions.
- **The sweep also hunts the ADD-ON DELIVERY spellings, and it did not always.**
  The os-release `VERSION_ID` travels a second route — the `{os_version}` axis of
  the artifact stem and of the R2 key `addons/{os_version}/{board}/{feature}.raw`
  — where it is written `--os-version 12` and `addons/12/`, neither of which
  contains the token `VERSION_ID` or a JSON `versionId` key. The original three
  regex alternatives were structurally blind to both, and `v2-ci.yml`'s
  `addon-publish` job carried six such literals unannotated, asserting the add-on
  publish contract for the retired suite while the gate reported CLEAN. Both forms
  are now alternatives in `SUITE_LITERAL_RE` with their own `--self-test` legs. A
  future value that reaches a THIRD spelling needs the same treatment: ask what the
  fact is called at each site, not only where it is declared.
- **`docs/`, `*.md`, `tests/` and `manifests/packages/` are excluded, each for a
  stated reason.** Documentation naming bookworm is CORRECT (it is the record of
  what the image used to target). **`manifests/packages/` is NO LONGER excluded** —
  todo 9 left it as a marked EXPANSION POINT and todo 10's package-list migration
  landed, so those lists are swept like any other production file and each
  surviving literal carries its own `suite-literal-ok:` reason. Do not re-add a
  blanket exclusion there: a package list is exactly where a stale suite name
  yields an unresolvable package rather than a stale sentence.
  `manifests/packages/removed.md` is still covered by the `.md` rule, as a
  historical removal ledger.
- **`target_release_load` vs `target_release_declared`.** The first gives the
  EFFECTIVE values — the file is a `: "${KEY:=default}"` fragment, so an
  already-set environment variable wins and the derived suites re-expand from it
  (an overridden `RELEASE` yields its OWN `-updates`/`-security`, never the
  mapping's). The second runs under `env -i` and gives what the FILE declares;
  that is the read a lockstep check must use, or an exported override would mask
  a drifted mirror.

Guards: `tests/target-release-derivation.test.sh` (53 assertions, registered
`default-shell`) — the mapping, the gate plus the gate's own self-test, a
per-consumer static contract, an `ARMBIAN_SUITE`-separation pin, and a
**flipped-mapping leg** that resolves every derived value against a different
mapping so a wiring that reads the file but returns a constant fails.

**The gate runs TWICE in CI, and both wirings are deliberate.** It is an explicit
step in `v2-ci.yml`'s `shellcheck` job — the first job, which every other job is
`needs:`-downstream of — running `--self-test` and then the sweep, on nothing but
bash + git. It ALSO runs inside `./run-tests` in the `bats` job, through the guard
above. Neither is redundant: the `bats` job sits three `needs:` hops deep behind an
apt install and a system D-Bus, so without the fast step a one-line hardcode costs
the whole contract suite before it reports; and without the `run-tests` leg the gate
would drop out of every local pre-push run. `--self-test` runs first at both sites,
because a sweep that silently read no files reports a clean tree forever.

**`tests/` is EXCLUDED from the sweep, so test-fixture drift has no gate.** The
exclusion is correct — several suites seed a wrong-suite input precisely to prove a
consumer rejects it — but it means a stale suite name in a FIXTURE is caught only by
someone re-reading the fixtures. Todo 15 did that sweep and classified every
occurrence; three fixtures had genuinely drifted, and the sharpest was
`fetch-debs-apt-sandbox.test.sh` pinning a `debian:bookworm-slim` container, which
proved apt's sandbox contract on the retired suite while the shipped one went
unproven and the suite stayed green. Both it and `realhw-suite.sh`'s mock
`debian.sources` now derive from the mapping. When you bump the suite, re-read
`tests/` by hand; the gate will not do it for you.

**The runtime postinst library is an ENTRY plus per-concern modules — "one source
of truth" now means "one source SET"** [EXISTS]

`mkosi/customize/postinst-lib.sh` is a thin entry (~84 lines): the chroot-safe
`log`/`die`/`resolve_partlabel` fallbacks and an explicit list of the modules under
`mkosi/customize/postinst.d/` that carry the implementation. Sourcing the entry
still yields the COMPLETE API in one `source`, so nothing about how
`mkosi.postinst.chroot`, `customize/services.sh` or `customize/data-persistence.sh`
consume it changed, and `main()`'s call order in the runtime executor is untouched
— including `freeze_boot_packages` running LAST, after every apt transaction in
that layer.

| Module | Holds |
|---|---|
| `postinst.d/networking.sh` | `configure_networking`, `install_interface_naming` + `link_path_match`, `setup_provisioning`, `setup_ingest_firewall`, `setup_uplink_sharing_carrier` |
| `postinst.d/hostname.sh` | `setup_hostname_service` — the Avahi-arbitrated `<hostname>.local` claim |
| `postinst.d/services.sh` | `ensure_group`/`enable_service`/`disable_service`/`mask_service`, `configure_ntp`, `install_console_font_service`, `configure_services`, `suppress_unusable_boot_units`, `setup_boot_healthcheck`, `setup_avahi_restart`, `setup_cerastream_ordering`, `setup_rtmp_gateway` |
| `postinst.d/hardware.sh` | `setup_typec_policy`, `setup_fan_curve`, `setup_fan_kickstart`, `setup_led_status` |
| `postinst.d/persistence.sh` | `setup_data_persistence`, `CERALIVE_NEVER_FREEZE_PKGS` + `freeze_boot_packages` |
| `postinst.d/tls-ssh.sh` | `configure_debug_access`, `configure_ssh_enablement`, `setup_ssh_firstboot`, `setup_tls_proxy`, `setup_cert_rotation`, `setup_paseto_public_key` |

Every `postinst-lib.sh::<fn>` reference elsewhere in this file means "the postinst
library" and still resolves — through the entry, in whichever module now holds it.

**Two rules make the split safe, and both are gated.** First, EVERY module carries
its own `declare -F`-guarded `log()`/`die()` fallbacks: the modules are sourced
inside mkosi SUBIMAGE CHROOTS where the repo's `lib/` is NOT mounted, so a module
may never assume anything else has been sourced. Second, the entry's module list is
EXPLICIT, never a glob — a module that is renamed, missing from the source mount, or
added under `postinst.d/` but never wired up must fail loudly at source time rather
than surface later as a `command not found` in a half-configured image.

`ci/postinst-drift-check.sh` resolves each `CONSOLIDATED_FUNCS` entry across the
entry + `postinst.d/` SET (still exactly one definition, still zero re-inlines into
`mkosi.postinst.chroot`/`services.sh`/`data-persistence.sh`), and CHECK 1c enforces
both rules above. `tests/postinst-module-contract.test.sh` proves, in a scrubbed
`env -i` shell with nothing pre-sourced, that every registry function resolves from a
bare `source postinst-lib.sh` and that each module also sources standalone.

**`manifest.bats` is now SIX concern suites plus one helper file** [EXISTS]

The 7,244-line `tests/manifest.bats` was split with every case moved VERBATIM —
no assertion rewritten, no expected value changed, the pre-split `@test` count
equal to the sum of the six post-split counts:

| Suite | §-sections | Cases |
|---|---:|---:|
| `tests/manifest-schema.bats` | 1-6 | 25 |
| `tests/package-contract.bats` | 13, 14, 14b, 15, 17, 19, 19b, 20, 22, 27, 28, 30, 31 | 109 |
| `tests/postinst-wiring.bats` | 8, 8b, 18, 18b, 18c, 21, 23 | 41 |
| `tests/mkosi-image-contract.bats` | 7, 9, 9b, 10, 11, 12 | 62 |
| `tests/runtime-services.bats` | the hostname/mDNS block, 16, 18d, 18e, 18f, 18g, 29 | 88 |
| `tests/variant-contract.bats` | 26 | 67 |
| `tests/manifest-helpers.bash` | — (shared `setup` + every fixture helper) | 0 |

Four things this split fixes in place, and one it deliberately does not:

- **Every `§NN` marker moved with its section.** The `# ===` / `# NN. title`
  banners are re-emitted at the head of their section in the owning suite, so the
  dozens of `<suite>.bats §NN` citations throughout this file still resolve.
- **ALL helpers live in `manifest-helpers.bash`, not just the "common" ones.**
  Each suite starts with `load manifest-helpers`. Splitting helpers by apparent
  ownership is how a relocated case silently loses a fixture; keeping one helper
  home makes that impossible. **The helper file must never define an `@test`** —
  the acceptance count would stop summing.
- **`manifest-helpers.bash` is a `.bash` file on purpose.** Bats' `load` appends
  `.bash`, and a `.bats` extension would make CI's `bats tests/*.bats` execute it
  as a (case-less) suite.
- **The case bodies embed whole shell scripts in heredocs** — fake `gpg`, in-namespace
  repro harnesses — whose text contains both `foo() {` and a column-one `}`. Any
  future re-split must track heredoc state; a naive "first `}` at column one" scan
  truncates those cases in the middle of a heredoc.
- **It does NOT rebalance the suites by size.** `runtime-services.bats` and
  `package-contract.bats` are the two largest and hold `ci/size-exceptions.txt`
  entries, because they share expensive fixtures (the hostname/mDNS harness, the
  parity-rootfs builder) that a further split would separate from their cases.

**A static test that reads the library by TEXT must read the whole set.** Several
harnesses extract function bodies or generated payloads out of the source
(`real-avahi-hostname-contract.sh`, `systemd-ordering-cycle.test.sh`,
`kernel-freeze-guardrails.test.sh`, `data-persistence-public-symlink.test.sh`, the
`resolv-conf-*` pair, `interface-naming-path-match.test.sh`,
`package-migration-coverage.sh`, the manifest contract suites,
`bench-partlabels.bats`). Pointed
at the entry alone they extract NOTHING, and most of their assertions then pass
vacuously. Each one concatenates the entry + `postinst.d/*.sh` for static reads while
still SOURCING the entry; keep that distinction when adding a new check.

**Three shell profiles, and `lib/shared/{log-lib,args-lib}.sh` are the pieces
that cross them** [EXISTS]

A census of the 185 tracked bash files found exactly three strict-mode shapes,
and each one is a decision rather than an accident. [`docs/shell-profiles.md`](../shell-profiles.md)
is the rulebook; the short form:

| Profile | Shape | Who | Why not the others |
|---|---|---|---|
| `build-strict` | `set -euo pipefail` + `trap err_trap ERR`, via `lib/common.sh` | `build`, `run-tests`, `dev-push`, `dev-sync`, `lib/`, `ci/` | v1's silent `apt`/`dpkg` failures are the reason; hence also the no-`\|\| true` rule, which is the same rule stated twice |
| `device-daemon` | `set -uo pipefail`, no ERR trap, self-contained `log`/`die` | `mkosi/runtime/ceralive-{healthcheck,provision,portal}.sh`, `postinst.d/*` | `-e` turns a probe that legitimately fails into a dead board; and `lib/` is not mounted in a subimage chroot |
| `contract-test` | `set -uo pipefail`, `tests/lib/assertions.sh`, harness owns its exit code | `tests/*.sh`, the two platform `test-*fallback.sh` | under `-e` a change that breaks fifteen contracts reports one, and the next run rediscovers the rest one at a time |

Both shared libraries are **profile-neutral by construction** — they set no shell
options, install no trap and source nothing, so a device or test script can take
the format without inheriting strict mode:

- **`lib/shared/log-lib.sh`** is the ONE `[LEVEL] HH:MM:SS message` formatter
  (five-char padded level, stderr). `common.sh` sources it and adds the strict
  half on top. **The format is a contract**: `ci/check-build-log.sh` matches a
  frozen 34-signature census against it and the 26 `[N/9]` stage lines are
  compared byte-for-byte across builds.
- **`lib/shared/args-lib.sh`** holds the three things all four entry points
  hand-rolled — `--opt=value` splitting (`args_expand_inline`),
  `usage; die "unknown option…"` (`args_usage_die`), and `-h|--help`
  (`args_is_help`), plus `args_has_flag` for `run-tests --list`. It deliberately
  does NOT own the option sets: `--variant` means nothing to `dev-sync` and
  `--frontend` means nothing to `build`, and moving every per-flag error message
  away from the code that produces it would have traded three small duplications
  for one large abstraction.

**Two behaviours were deliberately left alone**, because "consolidate the
parsing" is not a licence to change the CLI. `build` still treats `--help` as an
unknown option (it never accepted one), and `run-tests` still ignores an
unrecognised argument (it never rejected one). Pre/post captures of 25 CLI
invocations across all four entry points — help, invalid option, missing value,
empty inline value, `--` passthrough, and the multi-board/variant refusals — are
byte-identical modulo the clock, a `mktemp` suffix and live `MemAvailable`.

**A staged copy of `common.sh` must carry `shared/log-lib.sh` with it.** The
entry sources its sibling by relative path, so `lib/stages/mkosi.sh` (which
stages `common.sh` into the container's `/work/lib/`) and the resolver stub trees
in `manifest-schema.bats` / `resolve.test.sh` all copy the SET. This is the same
"read/stage the whole module set, never the thin entry" rule the `postinst.d/`
and `lib/stages/` splits already record.

**`tests/registry.tsv` IS the default test set — `run-tests` reads it, it does
not hardcode one** [EXISTS]

`run-tests` used to carry two hardcoded arrays (`SUITES`, `SHELL_SUITES`). It now
reads `tests/registry.tsv`: the `default-bats` rows ARE the bats list and the
`default-shell` rows ARE the shell list, **in registry row order**, so the
registry is the single answer to "what does the gate run". Every tracked file
under `tests/` carries a row — `path`, `kind`, `tier`, `execution`, `reason` —
including fixtures and helpers, so a new test file cannot be added and then
silently run nowhere.

Four things to know before editing it:

- **`./run-tests --list` prints the resolved default set and runs nothing.** That
  output is the machine-readable "did this change what runs by default" answer,
  and it is the artifact a restructure is diffed against. Adding the registry
  changed it by ZERO lines against the pre-change arrays.
- **`tests/test-registry.test.sh` enforces both directions** — every tracked
  `tests/` file registered exactly once with values from the closed vocabularies,
  every registered path present and runnable as its kind claims, and
  `--list` byte-identical to the registry's default rows. It carries a
  non-vacuity leg (a phantom unregistered path MUST be reported) and is run
  standalone, deliberately NOT in the default set it exists to pin.
- **`execution` is descriptive, not aspirational.** `not-executed` rows say why:
  hardware-gated (`realhw-*.sh`, `addon-e2e.sh`), driven by another suite
  (`provision-portal.test.sh`, `preflash-verify.sh`), a separate CI job
  (`qemu-x86.sh`), or an honest unwired gap — `tests/resolve.test.sh` and
  `tests/parametric.sh` are self-contained and passing but reach no gate. Wiring
  either one CHANGES the default executed set; do it as its own deliberate
  change, not as a side effect.
- **A grep of `run-tests` for a suite filename no longer proves it is wired.**
  `package-contract.bats` §31 used to assert exactly that; it now asserts against
  `run-tests --list`, which is both the current source of truth and a stronger
  claim (a text grep would also match a commented-out line).

### Hosted test shards [EXISTS]

`v2-ci.yml` sets `CERALIVE_CI_SHARD` to one digit (`1` through `4`) and all
four real contract flags to `required`. Without a selector the full runner
keeps its local gates. `--list` always lists both default classes in full.
Assign each default path once in `tests/ci-shards.tsv`; registry order wins.
Inspect a slice without executing it: `python3 -I ci/reconcile-shards.py --select 4`.

Each isolated checkout generates its own dev PKI. Leg 1 runs grouped Bats
files, leg 2 only `rk3588-ab-contract.bats`, and legs 3 and 4 run shell files.
Keep `fetch-debs-apt-sandbox` before `apt-first-party-origin` on leg 4 for
the local Debian image. Leg 4 then runs Avahi, mock rollback, real RAUC and
cleanup in sequence. Do not run multiple legs in one working tree.

Only `$RUNNER_TEMP/completed.tsv` travels to the summary. Its header binds
`GITHUB_RUN_ID`, `GITHUB_RUN_ATTEMPT`, `GITHUB_SHA` and shard. Rows record
successful file invocations, not individual TAP results. The summary checks
all four artifacts against the registry and assignments. Rerun the whole
workflow: partial retries cannot reuse receipts from earlier attempts.
`python3 tests/ci_shards_test.py` exercises this offline with inert fixtures.

**A privilege-needing ASSERTION inside an always-run file gets an internal gate,
NOT a registry reclassification** [EXISTS]

`tests/mkosi-package-staging.test.sh` is `default-shell` — part of the hard
always-run gate — and it must stay that way. Most of what it asserts (mkosi
orchestrator source assembly, buildroot structure, staging modes, the
`mkosi-install` call ORDER, the gated firmware prune) needs no privilege at all
and is real always-on coverage. Only THREE of its assertions do: the package-index
probes, which must run `find` as a **different, unprivileged UID** — `runuser -u
nobody` as real root, or `sudo -n -u nobody`.

`CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT` gates exactly those three, in the same
`required` | `skip` | `*`→`exit 2` shape as the `AVAHI`/`RAUC` gates in
`run-tests`, defaulting to `skip` with CI setting `required` in `v2-ci.yml`.

Three things to know before touching it:

- **The semantics are deliberately NARROWER than the two gates it copies.**
  Avahi/RAUC decide whether their suite RUNS; this one only decides what happens
  when the probe is genuinely UNAVAILABLE. Real privilege is exercised whenever it
  is present, whichever value is set — so `skip` can never quietly disable the
  check on a machine that could have run it. Proven by a non-vacuity leg: with a
  working `sudo`, the probe runs and the assertion still fires.
- **Moving the WHOLE FILE to `opt-in` is the wrong fix**, and it is the tempting
  one, because the registry already classifies genuinely-privileged files
  (`real-rauc-contract.sh`, `real-rauc-cleanup-contract.test.sh`) that way. Here it
  would drop every non-privileged assertion above out of every CI run to
  accommodate three.
- **`unshare --user --map-root-user` is a ruled-out dead end.** It is the obvious
  way to fake privilege separation in a sandbox and it does not work: namespace UID
  remapping does not change the real on-disk ownership checks these mode-0700 /
  mode-0755 assertions exist to exercise.

**`serialize <resource>`'s lock name is the RESOURCE — putting the suite filename
in it silently disables the only exclusion that matters** [EXISTS — fixed 2026-08-28]

`tests/manifest-helpers.bash::serialize` guards two shared mutable resources under
`bats --jobs`: `working-tree` (`postinst-wiring.bats` appends a re-inlined twin to
`mkosi.postinst.chroot` and plants a residue file under `mkosi/`, to prove
`ci/postinst-drift-check.sh` is non-vacuous) and `build-plan` (each `build` probe
`rm -rf`s and recreates `mkosi/.staging/<board>`).

It used to open its lock file at
`.serialize.${BATS_TEST_FILENAME##*/}.<resource>.lock`. **That is a per-suite lock,
and cross-suite is the only exclusion there is** — `run-tests` passes
`--no-parallelize-within-files`, so cases inside one file are already serial and an
intra-file lock buys exactly nothing. So every suite took its own lock and none of
them excluded any other: `hdmirx-edid-contract.bats` and `package-contract.bats` ran
the drift gate against a tree `postinst-wiring.bats` was midway through mutating,
and `variant-contract.bats` raced `mkosi-image-contract.bats` for the staging tree.

The symptom was a suite that passed alone and failed under `./run-tests`, which
auto-selects `--jobs` whenever GNU parallel and `flock` are present — i.e. in CI.
The drift gate was right every time; the harness was racing it. Two edits fix it:
the lock path is now `.serialize.<resource>.lock`, and the two suites that read the
working tree through the drift gate call `serialize working-tree` like the mutator
does. **Do not "namespace" the lock per suite again** — it looks like hygiene and it
is the bug.

**`tests/lib/assertions.sh` is the ONE result-bookkeeping library for the
collecting shell harnesses** [EXISTS]

`PASS`/`FAIL` plus `ok`/`bad`/`assert_eq`/`assert_contains` were re-derived
verbatim in `mkosi/platform/boot/test-fallback.sh`,
`mkosi/platform/x86/test-x86-fallback.sh` and `tests/rauc-rollback.sh` — the
three A/B fallback and rollback proofs, one of which even labelled its copy
"mirrors test-fallback.sh". There is now one copy, and the assertion counts are
unchanged across the extraction (92 / 72 / 18).

**The output format is load-bearing.** `'  ok   %s\n'` / `'  FAIL %s\n'` and
`assert_eq`'s "echo the actual value on success" are what make these transcripts
readable as evidence; changing the spacing changes every captured transcript.
`assert_contains` is `grep -F` on a FILE because its needles are literal U-Boot
and GRUB script fragments full of `$`, `{` and `*`.

**Two look-alikes are deliberately NOT folded in.** `tests/resolve.test.sh`
prints `PASS:`/`FAIL:` and its `assert_contains` takes a STRING haystack, not a
file; `qemu-x86.sh`/`realhw-smoke.sh` route their counters through `common.sh`
loggers (stderr, timestamped). Same names, different contracts — merging them
would be a behaviour change wearing a deduplication costume.

**`orchestrate.sh` is an ENTRY plus per-stage modules — the same shape as
`fetch-debs.sh` and `postinst-lib.sh`** [EXISTS]

`lib/orchestrate.sh` is the thin SEQUENCER (397 lines, was 1,045). It keeps the
locations, the env-overridable configuration every stage reads, `usage()`,
`acquire_board_lock`, the mkosi ENVIRONMENT CONTRACT (`run_mkosi_build`'s
`env_names` + exports), and `main()` — which is now a flat list of `stage_*` calls.
Each `[N/9]` stage BODY lives in one module under `lib/stages/`:

| Stage | Module | Also holds |
|---|---|---|
| `[1/9]` | `resolve.sh` | `read_pkg_list`, `resolve_debug_image_flag`, `require_field` |
| `[2/9]` | `fetch.sh` | staging-tree recreation (must be freshly authenticated) |
| `[2b/9]` | `kernel-build.sh` | — |
| `[3/9]` | `partition.sh` | `assert_staged_packages_unique` (its `deb_pkg_name` reader lives in `lib/shared/deb-lib.sh`) |
| `[4/9]` | `bsp-gate.sh` | — |
| `[5/9]` | `mkosi.sh` | `select_build_mode`, `ensure_builder_image`, `mkosi_invoke` |
| `[6/9]` | `tar-emit.sh` | `emit_artifact` |
| `[6b/9]` | `boot-verify.sh` | — |
| `[6c/9]` | `size-gate.sh` | `compare_size_against_baseline` |
| `[6c-firmware/9]` | `firmware-closure-gate.sh` | shared sweep collector via `lib/check-firmware-closure.sh`; [contract](../firmware-closure.md) |
| `[7/9]` | `parity.sh` | — |
| `[8/9]` | `assemble.sh` | both bootloader-adapter branches |

Four rules make the split safe, and each of them is the answer to a real trap:

- **Stage functions read and write `main()`'s locals through bash DYNAMIC
  SCOPING.** `main()` declares the cross-stage state (`kernel_from_source`,
  `family_manifest`, `mkosi_arch`, `ts`, `rootfs_tree`, `build_version`,
  `out_dir`, `artifact`, plus the `staging`/`bsp_dir`/… block) and the modules
  assign into that one frame — which is what makes this a relocation rather than
  a rewrite of the data flow. Those declarations look unused in `main()` and must
  not be "cleaned up". Every module carries a file-level
  `# shellcheck disable=SC2154,SC2034` for exactly this, with the reason stated.
- **The module list is EXPLICIT and ORDERED, never a glob** (the
  `postinst-lib.sh` rule), and the order is PIPELINE order.
- **Three things deliberately did NOT move**: `acquire_board_lock`, the
  `local env_names=( … )` array, and `export CERALIVE_BOARD="${board}"` next to
  the `local staging=` it keys. `env_names` is one half of the
  `env_names` ↔ `mkosi.conf` `PassEnvironment=` lockstep, so it stays in the file
  the guard reads; only mkosi's *invocation* moved out, as `mkosi_invoke`.
- **A static test that reads the orchestrator by TEXT must read the whole SET**,
  concatenated in the entry's own `source` order — the same lesson the
  `postinst.d/` split already records. Pointed at the entry alone,
  `mkosi-image-contract.bats`'s size-gate/x86/env_names extractions and
  `mkosi-package-staging.test.sh`'s greps match NOTHING and pass vacuously. Both
  harnesses build that set into a FILE and grep the file: piping it into `grep -q`
  SIGPIPEs the writer and `set -o pipefail` turns a correct read into a failure.

`stage_size_gate` must stay ABOVE `compare_size_against_baseline` inside
`size-gate.sh`: `mkosi-image-contract.bats` extracts the shipped gate as the FIRST 2-space
`if … fi` mentioning `[6c/9]`, and the comparator's own early-return guards
mention it too, so reordering silently swaps which block the gate's tests execute.

All 26 runtime `[N/9]` log strings are byte-identical to the pre-split file, and
the `DRY_RUN=1` build plan is byte-identical for all three shipped boards.

<a id="build-entry-modules"></a>

**`build-kernel.sh` and `assemble-disk.sh` are ENTRIES plus concern modules —
the same shape again, and the same four rules** [EXISTS]

Both files kept their EXTERNAL interface exactly: same CLI flags, same env
contract, same log strings, same exit codes. Nothing that invokes them changed.
Every relocated function body is byte-identical to the pre-split text.

`lib/build-kernel.sh` (463 lines, was 781) stays the STAGE: the CLI/`usage()`,
the locations (`KERNEL_BUILDER_DOCKERFILE`, `CERALIVE_REL_KERNEL_CCACHE_DIR`),
the `KERNEL_GIT_*`/`KERNEL_BUILD_JOBS` knobs, the injected `container_script`
with its `-e` environment contract, and `main()`.

| Module | Holds |
|---|---|
| `lib/kernel/config.sh` | `require_kernel_source_field`, `validate_kernel_source_inputs`, `resolve_kernel_config_mode` (DEFCONFIG vs CONFIG-FILE) |
| `lib/kernel/checkout.sh` | `fetch_pinned_tree_once`, `fetch_pinned_tree` |
| `lib/kernel/builder.sh` | `derive_kernel_build_jobs` + `KERNEL_BUILD_MEM_PER_JOB_KIB`, `select_container_runtime`, `resolve_kernel_builder_tag`, `ensure_kernel_builder_image` |
| `lib/kernel/package.sh` | `resolve_kernel_package_name`, `deb_control_field`, `deb_data_list`, `deb_lists_path`, `validate_built_kernel_deb` |

`lib/assemble-disk.sh` (340 lines, was 569) stays the SEQUENCER: the CLI, the
FROZEN contract constants, the scratch registry, `build_disk()` and `main()`.

| Module | Holds |
|---|---|
| `lib/disk/repart.sh` | `stage_repart_dir` |
| `lib/disk/slot.sh` | `det_uuid`, `populate_rootfs_slot`, `_populate_rootfs_slot_in_container` |
| `lib/disk/boot.sh` | `populate_boot_partition` |
| `lib/disk/gap.sh` | `write_gap_bootloader` |
| `lib/disk/verify.sh` | `verify_contract` |

The four `orchestrate.sh` rules apply verbatim, and each bit again:

- **Modules read and write the entry's locals through bash DYNAMIC SCOPING.**
  `build-kernel.sh::main()` declares `config_mode`/`config_desc`/`fragment`/
  `absent_list`/`kernel_pkg` and `kernel/{config,package}.sh` assign into that
  frame. Those declarations look unused in `main()` and must not be "cleaned
  up"; every module carries a file-level `# shellcheck disable=SC2154,SC2034`.
- **Both module lists are EXPLICIT and ORDERED, never a glob**, in stage /
  assembly order.
- **Things that deliberately did NOT move.** `assemble-disk.sh` keeps
  `_SCRATCH_PATHS`, `_cleanup_scratch`, `register_scratch`/`discard_scratch` and
  the process-level `trap … EXIT` — owning that trap is only safe in a file that
  is exclusively EXECUTED, and a module could be sourced elsewhere and clobber
  its caller's. It also keeps its header at lines **2-40 verbatim**, because
  `main`'s `-h` prints it with `sed -n '2,40p' "${BASH_SOURCE[0]}"`; inserting a
  line above line 40 silently truncates the help text. `build-kernel.sh` keeps
  the container script (three suites read it by text) and
  `CERALIVE_REL_KERNEL_CCACHE_DIR` (`generated-paths-contract.test.sh` greps for
  it in that exact file).
- **A static test that reads either file by TEXT must read the whole SET.** Three
  checks broke on this and were repaired, not weakened:
  `kernel-build-resilience.bats`'s knob-default agreement (the two spellings now
  sit in *different* files, so `>= 2` can only hold across the set) and
  `variant-contract.bats`'s two `sed`-extracted function bodies
  (`deb_data_list`/`deb_lists_path`, `resolve_kernel_builder_tag`). Each builds
  entry + `lib/kernel/*` into a FILE via `write_build_kernel_source_set`, whose
  module list is parsed out of the entry's OWN `source` lines — so a module
  dropped from the list drops out of the check instead of going quietly vacuous.
  `assemble-disk.sh` has no text-extraction harness: every suite that names it
  (`rk3588-ab-contract.bats`, `bench-partlabels.bats`) drives its CLI.

The `DRY_RUN=1` build plan is byte-identical for all three boards × all three
variants, and `assemble-disk.sh verify` output is identical modulo the random
GPT disk GUID and the `mktemp` path.

**A build-log warning is a defect with a countdown on it — the 34 signatures are
frozen in a census and a lint rejects anything outside it** [EXISTS]

A real `rock-5b-plus --variant edge` build exited 0 while emitting 26 distinct
warning/error signatures. `docs/build-log-census.md` freezes 34 with a
baseline count, stage, owner and a `FIXED` / `ACCEPTED` / `BLOCKING` disposition;
`ci/check-build-log.sh` enforces it against a real build log and is wired into
`release.yml` immediately after the production candidate build (the only place a
real production log exists — the PR gate is `DRY_RUN=1` and never runs the image
layers). 12 were FIXED here, 22 are ACCEPTED with a stated reason, 0 remain
BLOCKING.

**Rows 27-34 came from auditing the ANCHOR VOCABULARY, not the dispositions, and
the method is the reusable part.** Every line of a real 20,016-line trixie build
matching `-iE 'error|warn|fail|denied|permission|cannot|unable'` was classified:
220 matched, 142 were already anchored, and of the remaining 93, **51 are
substring noise no keyword grep can tell from a diagnostic** — the packages
`libgpg-error0`/`liberror-perl`, kernel objects like `net/core/failover.o`,
patch filenames, and this pipeline's own prose ("…additive Restart=on-failure
drop-in…"). The other 42 were real diagnostics in four families the anchors could
not see. All are ACCEPTED; none was a defect.

Three things about that audit are worth carrying forward:

- **The sweep is how gaps are FOUND; it is not what the lint does, and it is
  strictly WEAKER in the other direction.** 35 anchored lines in that same log
  carry none of those keywords at all (`Ign:<N> …`, `invoke-rc.d: could not
  determine current runlevel`, `dir not exist`). Widening coverage means adding
  anchors, never replacing them with the keyword pattern.
- **BuildKit's `#<step> <elapsed> ` prefix is REWRITTEN to `<builder> `, never
  deleted — and deleting it is the obvious simplification that reds every clean
  release build.** The two builder-image builds emit 34 `update-alternatives:
  warning: skip creation of …` lines while installing automake/xz-utils/fakeroot
  into a manpage-less slim base. Row 5 is `FIXED` — any occurrence fails —
  because todo9 removed that cause in the DEVICE IMAGE layers. Same text, two
  subjects, and the marker is what keeps them apart. `--self-test` drives the
  pair on one line of text in both directions.
- **The third find came from ADJACENCY, not from the pattern.** `Running in
  chroot, ignoring request.` (16×) carries none of the sweep's keywords; it was
  found sitting next to the `runit:` denial that does. It is the
  `deb-systemd-invoke` suppression path, and its ABSENCE would be the real
  defect — it would mean units were genuinely being started inside the chroot.

Four of the fixes are worth knowing before touching the files they live in,
because each is a case where the obvious placement is the wrong one:

- **`policy-rc.d` needs the right MODE in THREE places, and a skeleton tree alone
  gets none of them.** It denies service STARTS only: invoke-rc.d treats 101 as
  "do not run, this is fine" and returns success, so dpkg's own exit status is
  untouched and a package that genuinely fails to configure still fails the
  build. The app layer deletes it and **dies** if it survives — a shipped
  `policy-rc.d` gives a device that installs packages and silently never starts
  them. Getting it to actually apply took three findings, each of which looked
  solved before it was (full write-up: `docs/build-log-census.md` "How rows
  8/9/21 are actually fixed"):
  - **Mode, not placement.** invoke-rc.d gates on `test -x "${POLICYHELPER}"`, so
    a non-executable helper is reported as MISSING, not as denying. mkosi 26
    writes its own copy 0644. **A umask cannot repair that** — a umask only
    CLEARS bits and Python's `open(..., "w")` requests base mode 0o666, so
    `umask(~0o644)` and `umask(~0o755)` both yield 0644. `ci/Dockerfile` patches
    mkosi's `apt.py` with an explicit `policyrcd.chmod(0o755)`, drift-guarded.
  - **mkosi UNLINKS it at the end of every `Apt.install()`**, skeleton copy
    included, and only the BASE image declares `Packages=` — `install_distribution()`
    returns early for a `BaseTrees=` image with no packages. So platform, runtime
    and app ran every one of their own apt/dpkg transactions with the path absent.
    Each of those three now installs the helper itself before its first
    transaction (`customize/postinst.d/services.sh::install_chroot_service_policy`
    plus two self-contained twins, one for the non-chroot platform postinst that
    writes into `$BUILDROOT`).
  - **A `SkeletonTrees=` on the upper images is NOT an equivalent fix.**
    `install_skeleton_trees()` sits inside mkosi's `if not cached:` branch while
    `run_postinst_scripts()` runs unconditionally, and this repo builds
    `Incremental=yes` — a cached layer would drop the helper and still run the
    transactions that need it.

  The base skeleton tree is retained (it covers mkosi's own bootstrap before the
  first `Apt.install()`), but it is defence in depth, not the mechanism.

  **Verifying this class of fix needs a COLD BASE LAYER.** `mkosi/cache/<board>/
  *base.cache` must be deleted (root-owned; remove it from a throwaway privileged
  container — see the cache-privilege-domain KEY FACT below for why a `chown` is
  the wrong tool) or mkosi skips `install_distribution()` and row 8's window
  never opens. A log
  with no `‣  Installing Debian` line has not tested row 8 whatever the grep
  says. A plain `./build <board>` reproduces all three signatures in roughly half
  the time of a `--variant edge` build.
- **`WithDocs=no` corrupted the update-alternatives database**, it was not just
  noise. It makes dpkg `--path-exclude=/usr/share/man/*`, which deletes man pages
  BEFORE the maintainer scripts that register them as alternative slaves run: 13
  warnings plus one hard `update-alternatives: error`. Every layer now installs
  docs and the FINAL app layer prunes them
  (`app/mkosi.postinst.chroot::prune_package_docs`, which keeps
  `/usr/share/doc/*/copyright`). Do not re-add `WithDocs=no` to any layer.
- **`zstd` in `shared.list` is too LATE.** The runtime layer installs
  `shared.list` after the platform layer already generated the initrd, so
  initramfs-tools fell back to gzip on every build. `platform/mkosi.postinst`
  installs `zstd` itself, ahead of the kernel package, on both kernel paths.
- **mkosi's workspace must sit on the OUTPUT filesystem, and cannot live under
  `mkosi/`.** mkosi renames each finished subimage out of its workspace into
  `mkosi/build/`, and its `/var/tmp` default is a different device on a normal
  box — all eight renames degraded to full multi-GB copies. The workspace is
  pinned to the repo-root `.mkosi-workspace` (`CERALIVE_REL_MKOSI_WORKSPACE_DIR`
  in `lib/paths.sh`, also on the CI cleanup allowlist) because mkosi's
  `check_workspace_directory()` refuses a workspace inside any `BuildSources=`
  source dir — and the build source IS the `mkosi/` tree.

`dir not exist` is **external and stays ACCEPTED**: it is
`rockchip-multimedia-config` 1.0.2-1's own `DEBIAN/postinst` `echo` when
`/usr/lib64` is neither a symlink nor a directory. Nothing in this repository
emits it, and the package is SHA-256-pinned, so the string is immutable.

Guards: `tests/mkosi-contract.bats` (25 tests, mutation-verified),
`ci/check-build-log.sh --self-test` (clean / known-accepted / novel /
builder-image fixtures, plus generated regression, count-inflation, SGR-stripping
and device-vs-builder `update-alternatives` cases), and
`ci/check-build-log-census.py --expect-count 34`.

**`lib/shared/deb-lib.sh` is the ONE Debian control/extraction library** [EXISTS]

Reading a `.deb` without dpkg (build hosts may be Arch) had been re-derived five
times: twice verbatim inside `deb-lib.sh` itself, once in `lib/stages/partition.sh`,
and as data-tarball extraction in `dev-push` and `lib/dev-sync/build-input-lib.sh`.
The identity check that follows every staged download existed three more times, in
`lib/fetch/{bsp,firstparty,userspace}.sh`. There is now exactly one of each:

| Helper | Role |
|---|---|
| `deb_control_field <deb> <field>` | control-tarball walk (gz/xz/zst); on extraction failure logs ar/tar errors, archive path/size and scratch-filesystem free space, then returns empty for retryable fetch callers |
| `deb_pkg_name` / `deb_pkg_version` / `deb_pkg_arch` | thin wrappers over it |
| `assert_deb_identity <deb> <pkg> <version\|''> <arch> [--arch-all-ok]` | the single package/version/architecture check |
| `explode_deb <deb> <dest>` | the single data-tarball extractor (`dpkg-deb`, else `ar` + `tar`) |

Three consequences worth knowing before touching it:

- **`assert_deb_identity` returns, it never dies.** The fetch families disagree on
  whether a mismatch is fatal (`firstparty`) or retryable (`bsp`, `userspace`), and
  each keeps its own diagnostic wording. It publishes what it found in
  `DEB_ACTUAL_PKG` / `DEB_ACTUAL_VERSION` / `DEB_ACTUAL_ARCH` so the caller's message
  is unchanged from before the consolidation.
- **An empty expected version skips the version leg** (the URL-pinned RK3588
  userspace family has no version to assert), and `--arch-all-ok` is what admits
  `Architecture: all` packages such as `armbian-firmware`.
- **First-party `Architecture: all` is package-specific.**
  `fetch/firstparty.sh::FIRST_PARTY_ARCH_ALL_OK_PKGS` contains only
  `ceralive-modem-support`; its staged validator adds `--arch-all-ok` only for
  that exact package. Do not replace it with a fetch-family-wide allowance.
- **`variant-contract.bats` lifts `assert_staged_packages_unique` out of `partition.sh` by
  TEXT** and must lift `deb_pkg_name` + `deb_control_field` out of `deb-lib.sh` in the
  same read — the "static test that reads by TEXT must read the whole set" rule again.

The kernel-build stage deliberately keeps its own `deb_control_field` (now in
`lib/kernel/package.sh`, sourced by `lib/build-kernel.sh`): it is the
self-contained in-builder leg and is out of this library's scope. The two
parsers cross-reference and mirror the same extraction diagnostics; missing
control content no longer hides an ENOSPC error behind `<unreadable>`. Contract:
`tests/deb-lib.test.sh` (happy, per-axis mismatch, corrupt archive, and the
single-definition property itself).

**Board preflight reads what the device HAS — three of the interfaces the tooling
was specced against are not on a production image, and the trust answer is not
the one the PKI directory advertises** [EXISTS — initial Rock capture described below]

`ci/capture-board-preflight.sh` inventories a bench board over SSH and
`ci/verify-bench-rauc-trust.sh` turns that capture plus a candidate PKI into a
per-board `RAUC` / `PHYSICAL` deployment verdict and a build mode. Both are
READ-ONLY: the capture's remote payload is screened against a forbidden-command
set on every invocation (including `--self-test`), so a future edit cannot add a
write to a board quietly.

Four findings from the first real capture (Rock 5B+, `7.1.7-ceralive-rk3588`),
each of which invalidates an assumption that looked safe on paper:

- **`sfdisk` is NOT installed**, even though `util-linux` 2.38.1-5+deb12u3 is.
  Partition geometry therefore comes from `/sys/class/block/<part>/{start,size}`
  — the same numbers in the same 512-byte sector units, readable unprivileged.
  Do not "fix" this by adding `util-linux`'s full binary set to the image.
- **`blkid` exists but answers nothing unprivileged**, and the capture
  deliberately does not escalate (`sudo` on the bench user needs a password, and
  a read-only inventory must not acquire root to begin with). Filesystem identity
  comes from `lsblk`, which reads udev without privilege. `lspci`, `lsusb`,
  `sgdisk` and `python3` are absent too, so PCI and USB inventory is read
  straight from `/sys/bus/{pci,usb}/devices/*`.
- **The EKU question must be asked of the CERTIFICATE, never of the directory.**
  `cert-work/rauc/README.txt` documents the leaf as `codeSigning` only; the leaf
  in that directory today actually carries `emailProtection, codeSigning`. Both
  the doc and any assumption drawn from it are unreliable — `leaf_eku_list`
  parses the offered leaf and the verdict is computed from what it finds. A leaf
  with NO EKU extension at all is reported as its own distinct finding rather
  than folded into "wrong EKU".
- **A cryptographically perfect chain can still be barred from `production`.**
  The Rock's installed keyring root is `CN=CeraLive CI Test Root CA
  (NON-PRODUCTION)` (`bb:0b:d0:b2:…`), NOT the `cert-work/rauc` production root
  (`b7:ff:3c:7b:…`), so the production PKI fails the chain leg outright and
  selects `PHYSICAL`. The repo's own `.dev-keys` fixture DOES anchor at that
  root and passes every cryptographic leg — and is still refused `production`,
  because a trust anchor that names itself NON-PRODUCTION may never back a
  production claim however valid its signature path is. That board's honest
  verdict is `RAUC` + `development`.

`--env-file` is written ONLY on a RAUC verdict, mode 0600, and holds
`CERALIVE_RAUC_PKI_DIR` + `RAUC_KEYRING_FILE` **paths only** — never key values.
`--candidate-pki` has no default on purpose: this repo is built and tested
standalone (Rule D), so it may never resolve a bench PKI by proximity to its own
checkout.

**A hardware candidate is a build PLUS the four facts that make it evidence —
`ci/build-hardware-candidates.sh` is what refuses to produce one without them**
[EXISTS]

`--only all|rock-edge|orange-edge|rock-edge-test` maps a closed candidate table
(board × variant × debug posture) onto real `./build` runs, captured through
`tee` under `pipefail`. It exists because a hand-run `./build` never asks the
four questions an artifact that is about to be written to a real board has to
answer:

- **WHICH SOURCE.** It refuses a **dirty worktree** — with no override flag —
  and stamps the committed `HEAD` and its **tree hash** into every tuple. The
  tree hash is the one that survives a squash-merge, which is what later lets
  the merged branch be proven to be the thing that was tested (acceptance row 48
  compares `origin/master^{tree}` against exactly this value).
- **WHICH TRUST.** `CERALIVE_BUILD_MODE`, `CERALIVE_RAUC_PKI_DIR` and
  `RAUC_KEYRING_FILE` are exported **explicitly** for every real build, read from
  the `ci/verify-bench-rauc-trust.sh` verdict and a paths-only signing env file.
  A board the verdict could not evaluate (`UNKNOWN`) is refused rather than
  defaulted, a half-specified signing env is refused, and `production` mode is
  refused unless that board's `checks.production_trust_anchor` is true — so a
  NON-PRODUCTION root can never be laundered into a release claim. Anything else
  is labelled `development-hardware-candidate`.
- **WHICH SYMBOLS.** A debug and a non-debug candidate differ by a handful of
  Kconfig symbols and nothing visible in the filename, so the resolved
  `/boot/config-<release>` is read **out of the kernel package that build
  produced** (never a host-side re-resolution) and asserted in BOTH directions:
  the CeraLive test seam must be OFF on `rock-edge` and ON on
  `rock-edge-test`. The non-debug leg additionally runs the real
  `required-symbols.list` + `forbidden-symbols.list` manifests against it.
- **WHICH LABELS.** `--bench-labels 0|1` is **REQUIRED** — there is no default and
  no ambient fallback — and `CERALIVE_BENCH_LABELS` is exported from it for every
  real build. See the KEY FACT immediately below; this is the one input whose
  wrong value yields a *plausible* artifact that then writes A/B recovery state to
  the wrong physical device. Every candidate build logs
  `CERALIVE_BENCH_LABELS=<n> (bench PARTLABEL overlay: …)`, and the tuple carries
  `bench_labels` + `partlabel_set`.

- **WHICH OS RELEASE.** `--os-release-version YYYY.MINOR.PATCH` is REQUIRED for
  every real candidate, debug or non-debug, with no ambient
  `CERALIVE_OS_RELEASE_VERSION` fallback. The wrapper exports exactly the flag's
  value to `./build`, then extracts `./etc/ceralive/os-release-version` from the
  actual emitted `<timestamp>.rootfs.tar` and requires exactly one matching
  newline-terminated CalVer line before writing the schema-4 tuple's additive
  `os_release_version`. Missing, malformed, mismatched or unreadable tar content
  fails the candidate. The six older Todo-44 candidates have no such stamp and
  cannot be published as OS-update drill images: CeraUI refuses them with
  `booted_version_unknown`. Rebuild them with explicit version assignments;
  this does not make them released or board-qualified.

- **WHICH RECOVERY LOADER.** The MaskROM loader is resolved PER BOARD from
  `ci/fetch-rk3588-loader.sh`'s table (`--print-identity <board-id>`), never as one
  constant. It is the path an operator reaches for once a candidate has already
  bricked the board, and it is matched to a board's DDR topology rather than to
  the SoC: the Rock binds Radxa's `rk3588_spl_loader_v1.15.113.bin`, the Orange Pi
  binds `rk3588_spl_loader_v1.16.113.bin` from `armbian/rkbin` — the loader whose
  embedded DDR build (`ddr-v1.16-9fffbe1e78`) is byte-identical to the one that
  board's own running chain reports in `androidboot.fwver`. A board with no pinned
  loader is REFUSED, never defaulted onto another board's artifact. The tuple
  carries `loader_board` / `loader_name` / `loader_url` / `loader_sha256`.

The **eight DRY_RUN probes** (the seven valid board×kernel-track cells plus the
multi-board dispatch probe) run BEFORE any real build, so a plan-level
regression is reported in seconds rather than after a kernel compile.
`--debug-env` is required when a debug candidate is selected and refused when
one is not; it supplies `CERALIVE_DEBUG_PASSWORD_HASH`, and the script sets
`CERALIVE_DEBUG_IMAGE` explicitly on both branches rather than letting an
ambient value decide. `--self-test` (25 legs) drives every refusal — including
the `--bench-labels` one, the per-board loader table and the vendor candidate's
mapping — and both non-vacuity directions of the symbol assertion. The end-to-end
contract (refusal, both exported values observed in the environment `./build`
actually receives, both tuple fields, and the no-collision property below) is
`tests/hardware-candidate-bench-labels.test.sh`.

**Every evidence path carries the bench-labels mode**:
`<candidate>.bench-labels-<0|1>.{log,config,tuple.json}`. The same candidate is
legitimately built once per mode — bench overlay for staging media, frozen
production set for the final medium — and those two artifacts are NOT
interchangeable, so naming by candidate alone let the second run silently
overwrite the first's evidence and leave an operator holding two artifacts and
one artifact's evidence.

**Every candidate is SOURCE-BUILT, and the prebuilt-kernel branch is gone.** The
`rock-vendor` candidate — a comparison/smoke artifact that installed the prebuilt
Armbian vendor BSP kernel — was removed with the vendor kernel track, together
with the recorder's whole prebuilt arm (the BSP-staging package lookup, the
`armbian-bsp-deb-versions.txt` identity check, the payload-read kernel release,
and the vendor `CONFIG_VIDEO_ROCKCHIP_HDMIRX=y` gate that replaced the edge
`required`/`forbidden` closure) and its contract suite. All of it is preserved at
the annotated tag `vendor-kernel-final`. The candidate table is now
`rock-edge` / `orange-edge` / `rock-edge-test`, and `--self-test` carries an
absence guard proving `rock-vendor` is REFUSED rather than silently mapped.

**The artifact tuple is at `schema_version: 4`.** Schema 2 added `bench_labels` +
`partlabel_set`, and it is deliberately not silent: a schema-1 tuple was emitted
by tooling that COULD NOT state which PARTLABEL set built the artifact, which is
precisely the artifact class that is unsafe to deploy on a dual-media bench rig.
Schema 3 makes `loader_sha256` board-specific and adds `loader_name`/`loader_url`
/`loader_board`, `kernel_source`/`kernel_package` and `evidence_stem` — a
schema-2 tuple recorded the RADXA loader's digest for every board, so an Orange
Pi tuple named a loader that board's BootROM cannot be recovered with.
Schema 4 adds `first_party_local_overrides`: the build's own
`first-party-local-override.json` (`package`/`version`/`arch`/`sha256`/`filename`
per entry, `[]` without `--first-party-local-debs`). A bench override's bytes come
from no signed APT index, so the tuple is the only record of what was baked in;
`fetch_first_party` refuses the override under `CERALIVE_BUILD_MODE=production`
or `GITHUB_ACTIONS=true`, never stores it in `.debcache`, and validates the
override's own control version. The candidate tool refuses both
`--first-party-local-debs` and `--debug-image` when any selected board's verdict
is `production`. `--debug-image` sets the debug posture on any variant without
changing the kernel test-seam expectation, which stays keyed on `rock-edge-test`;
`debug_image` records the posture, `ceralive_test_symbols` the seam. Under the
debug marker only, the healthcheck fails on `/etc/ceralive/testing/force-healthcheck-fail`.

Every path is a generic argument: like `verify-bench-rauc-trust.sh`, this tool
resolves no verdict, PKI or evidence root by proximity to its own checkout.

**The mkosi package cache may never cross a privilege domain, and a Docker
Desktop daemon is REFUSED — a `chown` is the wrong tool for both** [EXISTS]

`mkosi/cache/<board>/*base.cache` is a real Debian rootfs snapshot. The
canonical containerized build writes it as **uid 0**; a `MKOSI_NATIVE=1` build writes
it as the **invoking user**. mkosi 26 will not reuse a cache tree whose owner uid
is not its own (`have_cache`, `mkosi/__init__.py`) — with `--force` (which
`lib/orchestrate.sh` always passes) `remove_image_cache` becomes
`not have_cache(config)`, so it DELETES the foreign tree instead, via
`mkosi.tree.rmtree`, whose `rm -rf` runs `check=True`. That deletion succeeds for
a domain with authority over the tree and **fails the build** for one without.

Two guards close it, and both fail loudly:

- **`lib/common.sh::assert_container_daemon_supported <runtime>`** refuses a
  daemon whose `OperatingSystem` contains `Docker Desktop`. Called from
  `lib/stages/mkosi.sh::mkosi_invoke` AND
  `lib/kernel/builder.sh::ensure_kernel_builder_image`, so the refusal lands at
  `[2b/9]`/`[5/9]` instead of after a kernel compile. The launch guard permits
  only the system Docker socket and also refuses standalone Podman.
- **`lib/stages/mkosi.sh::assert_cache_privilege_domain <dir> <uid>`** compares
  the cache's owner against the uid mkosi is about to run as. Absent or matching
  → proceed. Container path (uid 0) meeting a user-owned cache → **warn**, since
  root can discard it and the only cost is a cold base layer, which is stated
  rather than hidden. Native path meeting a root-owned cache → **die**, naming
  `sudo rm -rf <cache>` and the privileged-container equivalent, because mkosi
  cannot remove it and would otherwise fail mid-build.

**Why Docker Desktop specifically, on evidence rather than caution.** Its bind
mount is a VM share whose host-side I/O is performed as the DESKTOP USER, so
even a `--privileged` root container cannot unlink a host-uid-0 file. The
invalidation above then dies in a wall of

```
rm: cannot remove '/work/work/mkosi/cache/rock-5b-plus/debian~bookworm~arm64~base.cache/etc/ucf.conf': Permission denied
```

**Read that path carefully — it exists in no filesystem you can `ls`.** The
LEADING `/work` is mkosi's own sandbox remapping (`mkosi.run.workdir()` =
`"/work"` + the absolute in-container path) and the SECOND is this pipeline's
`-v "${PIPELINE_DIR}:/work"` mount. So a `/work/work/...` prefix is positive
proof the failure happened INSIDE the containerized mkosi, not on the host. The
same share also supports no POSIX ACLs or xattrs, and mkosi extracts every
subimage with `tar --acls --xattrs`, so the base layer independently dies with
`acl_set_file_at: Cannot set POSIX ACLs … Operation not supported` before one
package is installed. Both were observed on a real `rock-edge-test`
hardware-candidate build and both reproduce in three commands.

**`chown -R` on the cache is NOT the repair, and this is the trap.** It is the
obvious reading of "make the ownership consistent", and mkosi's own uid check
turns it into a permanently cold base layer: a cache chowned to the host user is
rejected — and then deleted — by every subsequent containerized run.
`.github/workflows/release.yml` does chown the cache, but that is a **cache
transport** step so `actions/cache/save` can read the tree, not a build step;
never copy it into the local path. `mkosi/cache/kernel-ccache` is a different
tree with a different rule: it is written and read by the kernel builder
container as root every time, so root-owned is its correct steady state.

Guard: `tests/mkosi-cache-privilege-domain.test.sh` (21 checks, mutation-verified
— dropping either call site or softening the warn fails it), which also carries
the negative contract that nothing under `lib/` may chown the mkosi cache.
Host matrix consequence: macOS Apple Silicon moved from "⚠️ container-only,
caveated" to **❌ refused** in [`docs/host-support.md`](../host-support.md),
because the previous verdict reasoned about loop devices and architecture and
never about the file share.

**Build entry point** [EXISTS]

The **container build is the canonical path.** The orchestrator runs mkosi v26
inside a pinned `debian:trixie-slim` builder (`ci/Dockerfile`). The Dockerfile
fetches the full upstream commit behind v26 and verifies `HEAD` before
installation. Pip verifies the wheels from `ci/mkosi-build-requirements.txt`
both at download and when installing them into a disposable build venv. The
runtime venv installs the locally built mkosi wheel against its recorded
SHA-256. Both installs disable the package index. The Dockerfile and lock
both affect builder cache identity.
`.mkosi-version` tracks mkosi. Native mode needs Debian trixie+, mkosi ≥ 26, Python ≥ 3.12, `mksquashfs` and verity-capable host `rauc` for bundle signing and verification.
RAUC package and kernel builders still use Docker. Real RK3588 fetches need `jq`, `gpg` and `gpgv`. See [host tools](../host-support.md#shared-host-tools)
and [plan and build commands](../../README.md#quick-start) before use. A single-board plan replaces
`mkosi/.staging/<board>`; a multi-board preview lists boards only. `--variant` is single-board only.

Entry: `build` → `lib/orchestrate.sh`. A full RK3588 build produces a `.raw` disk and
`.raucb` OTA bundle. See [development](../dev-loop.md).

**x86 disk assembly — full A/B GRUB (Task 12)** [EXISTS]

The offline x86 assembly path implements RAUC **A/B** boot (formerly rootfs.tar only).
Real builds stop earlier at the unimplemented authenticated non-Armbian BSP fetch. x86 boots UEFI → GRUB from an EFI System
Partition with RAUC's **native `bootloader=grub`** backend: `lib/assemble-disk-x86.sh`
(the offline x86 producer, parallel to the RK3588 `assemble-disk.sh`) lays the ESP
(`grub-mkstandalone` removable-path `/EFI/BOOT/BOOTX64.EFI` + `grub.cfg` + `grubenv`)
plus the **FROZEN** `rootfs_a`/`rootfs_b`/`data` slots — `repart/` and the RK3588
assembly stay zero-diff (G3/SC6). The earlier `bootloader=custom` countdown scaffold
is RETAINED, unchanged, only as the offline rollback-contract harness
(`qemu-x86.sh --fallback-selftest`, `test-x86-fallback.sh`). Full rationale +
VERIFY-FIRST finding: [`mkosi/platform/x86/README.md`](../../mkosi/platform/x86/README.md) §2.
If reached, the x86 stage also builds a signed `.raucb`: the `efi`/`grub`
Stage-4 branch calls `build-bundle.sh` after `assemble-disk-x86.sh`, alongside the
`.raw`, stamped with the board-specific `COMPATIBLE_STRING` (`ceralive-<board-id>`).
`build-bundle.sh` is board-agnostic, so the x86 path mirrors the RK3588 `custom`
path verbatim.

**Rock 5B+ production A/B contract** [EXISTS]

`rock-5b-plus.yaml` resolves `single_slot_fallback: false` with RAUC
`bootloader=custom`. The RK3588 assembler defaults to a 10,240 MiB factory A/B image, writes
the same bootable baseline into `rootfs_a` and `rootfs_b`, seeds A as primary, and
passes `rauc.slot=A|B` on every automatic/manual boot path. The custom backend marks
the inactive target bad before installation. With `activate-installed=false`, a
successful write stages the slot but does not make it primary; a later explicit
activation is required before its three-attempt bootcount can roll an unconfirmed
boot back.
Both rootfs slots explicitly mount the shared XBOOTLDR p1 at `/boot`; relying on
automatic discovery would fail because each slot's kernel makes `/boot` non-empty.

`tests/preflash-verify.sh` requires `--keyring` and `--target-size-bytes` and rejects wrong GPT
starts/sizes or labels, a missing idblock or second-stage FIT, external FIT payloads
whose declared extents exceed the image/8 MiB budget or whose SHA-256 nodes mismatch,
malformed compiled boot metadata, either slot missing its arm64 kernel/board DTB/initrd, stale boot
state, incompatible/invalid signed bundles, and a destination smaller than the raw
image. Its `check_rootfs_populated` resolves the real Armbian kernel-package `/boot`
layout — `/boot/Image` is a symlink to `vmlinuz-<ver>` and only the versioned
`/boot/initrd.img-<ver>` exists (no bare `/boot/initrd.img`). `debugfs dump -p` does
NOT dereference a symlink that is the FINAL path component (it writes the link
target, so a fast symlink yields a 0-byte file), so the gate `stat`s each artifact,
follows a terminal-component symlink to the versioned target, and globs the versioned
initrd name when the bare one is absent; plain-file `/boot` layouts still pass. `run-tests` blocks on the actual boot-script sanitizer, fallback engine,
mock rollback, preflash adversarial fixtures, and the four privileged hardware-free
contracts required by CI: `CERALIVE_RUN_REAL_RAUC_CONTRACT=required` exercises
real-RAUC interruption/cleanup,
`CERALIVE_RUN_REAL_AVAHI_CONTRACT=required` exercises real mDNS arbitration in
private namespaces, `CERALIVE_RUN_REAL_KERNEL_STAGE_CONTRACT=required` exercises
the real chroot kernel install against `CERALIVE_KERNEL_STAGE_ROOTFS`, and
`CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT=required`
exercises the real UID-drop package-index probes described in the KEY FACT below.
The RAUC harness uses the supported boot-slot override for
its synthetic file-backed slots, so the service contract does not depend on the
runner's boot device. A v1 single-slot
disk cannot migrate by
OTA because its `data` partition starts where v2 places `rootfs_b`; back up required
state and perform a full re-flash. Physical Rock 5B+ install/reboot/rollback remains
the hardware acceptance gate in `docs/hardware-gated-completion.md` Item 4.

The v2 CI Bats job builds upstream RAUC 1.15.2 from the image's SHA-256-pinned
source, caches the Meson install, and installs its CLI plus systemd/D-Bus service
files and policy instead of Ubuntu's older `rauc`/`rauc-service` pair. It fails
on a version mismatch, provisions the non-root `ceralive-ota` fixture account,
starts a system D-Bus, reloads its installed policy, and
then invokes the real RAUC contract; the harness requires its normal system-bus service
name and does not replace that check with a session bus or a skipped test.
The GPT fixture waits for block nodes and settles udev's queued metadata changes
after formatting, before asserting `lsblk PARTLABEL`; node existence alone does
not mean the udev database is ready. The settle has a ten-second deadline and a
timeout still fails the contract. An inherited ERR trap prints the failed command,
line and status, and the exit trap includes the GPT service/client stderr logs.
The rootless transition contract injects pending metadata, a settle timeout and a
wrong label, and checks failure diagnostics without starting privileged tools.
The real harness's GPT loop detach can prompt udev to delete the last
`/dev/disk/by-partlabel` entry and its directory: it settles those removal events
before making a unique fixture-owned label under `sudo mkdir -p`, never forces a
replacement of a host `rootfs_b` link, and removes its own link and only directories
it created on both normal and trapped exits. The boot-slot-priority assertion still
requires the conflicting `root=PARTLABEL=` link to resolve to slot B while the
custom backend returns A. The rootless fixture check in
`tests/rauc-transition-contract.test.sh` covers creation, cleanup and no-clobber;
its writer discovery reads tracked files rather than traversing root-owned mkosi
build/cache output. The real service and GPT installation remain CI-only privileged
evidence. The standalone DRY_RUN build-plan jobs materialize the same ignored NON-PRODUCTION
fixture before resolving, so build-plan checks are self-contained too.

Production builds require one explicit RAUC PKI contract: signer root, chain,
leaf certificate/key, and baked device keyring must match. The release workflow
builds and preflight-verifies the sparse raw image, then seals the first-flash
download as `.raw.xz`. It uploads that compressed transport, its checksum, the
decompressed-byte `raw.sha256`, bundle, keyring, and loader as one immutable
artifact for an operator to download; there is no automated hardware-flashing
gate. An operator hand-tests that exact artifact on real hardware before a manual
release, using the bench flash-and-verify tool
(`ci/verify-and-flash-candidate.sh`), which verifies the compressed transport,
materializes one private sparse snapshot, verifies it against `raw.sha256`, and
flashes those exact decompressed bytes. While
the board is still in maskrom, the tool reads the exact whole-media sector range
back with `rkdeveloptool rl`, hashes the private readback, and refuses to reset
on mismatch. The candidate artifact also carries the official Radxa Maskrom
loader under an exact SHA-256. The gate starts from Maskrom, derives capacity in
loader mode, and uses UART to enable a bounded, one-shot data-only bootstrap that
installs a restricted, expiring run-local root public key into the empty `/data`
key store. The initial `rkdeveloptool db` runs under a pinned leader in an owned
session/process group with a monotonic 15-second command budget. The leader
stays present until command status and descendant cleanup are proved, preventing
PID/process-group reuse from redirecting cleanup signals. On timeout or
interruption the verifier sends TERM to the whole group, waits one second, sends
KILL to survivors, reaps the leader, and fails unless no live or zombie group
member remains. A clean `db` exit is not readiness: a separate 10-second poll
must observe exactly the same
VID/PID/`LocationID` in `Loader` mode before `rfi`. Zero devices or the same
fixture still in Maskrom are transient; malformed, multiple, changed, or
unexpected-mode listings fail immediately. Neither phase retries `db` or any
later destructive operation, and no `rfi`, identity read, write, readback, or
reset may run after failure. The diagnostics distinguish “rkdeveloptool db
command timed out” from “loader re-enumeration timed out.” Test overrides are
hard-capped at 60 seconds for either phase, 10 seconds for each cleanup grace,
and 5 seconds for the poll interval, so configuration cannot recreate an
unbounded handoff.

The bootstrap accepts no shell commands, does not restart, and binds
an authenticated, one-hour-bounded request containing a device-generated nonce,
the baked candidate commit, and a fresh UART challenge to
the post-boot SSH marker. Consumed nonces and a non-decreasing signed epoch floor
persist on `/data`; the runner private key must derive the public verifier baked
into the candidate before any USB operation. The
image contains only the UART verification public key, never an SSH credential or
password. Only after
the immutable proof does it boot, rotate a run-local SSH host-key record, require
`/` on the booted board to resolve to the flashed eMMC, then run the physical
checks and remove the exact temporary key with a cleanup receipt. Each planned
RAUC reboot consumes a one-use retention marker; any unarmed later boot revokes
leftover CI access before sshd. It never compares mutable post-boot media bytes.
Later `rkdeveloptool` operations retain their existing cancellable-child behavior.
The verifier resets inherited ignored INT/TERM dispositions before Bash starts its
signal traps, so CI shells that launch it asynchronously cannot make SIGINT
cancellation ineffective. The identity record accepts only safe artifact filename
characters so its line-oriented fields cannot be split.
Authenticated BSP fetches require the exact two-key Armbian archive rotation set
(`DF00FAF1…E78D5` + `8CFA83D1…6099FE`, with no extra primary keys) and verify
InRelease, Packages.gz, and every package SHA-256. Manual RK3588 recovery uses
`recovery.scr`, which loads boot artifacts directly from p2 or p3.

**Multi-board dispatch** [EXISTS]

Dispatch is by the **count of resolved boards**, not the flag: a single resolved
board (`<board>`, or `--only`/`--all` that resolves to exactly one) execs the
orchestrator directly; a multi-board selection is handed to the parallel runner
`lib/build-all.sh`. An unknown board in `--only` exits non-zero, names the
offender, and lists the available boards — it is never silently skipped.

**REPOS array — case and order are sacred**
```bash
REPOS=("srt" "cerastream" "CeraUI" "srtla" "modem-stack")
```
`cerastream` is the sole streaming engine — `ceracoder` was retired 2026-06-11
after the generic boot-parity profile passed
(`cerastream/docs/notes/boot-parity-results.md`); RK3588 hardware-gated profiles
now track as cerastream hardware validation, while Jetson profiles are DEFERRED —
not currently planned. `srtla` is the Rust sender, shipped as Debian package
`srtla` from 4.1.0 onwards; it took over the `srtla` package name from the C
implementation at the 4.1.0 cutover, so the REPOS entry that used to carry the
sender repository's own name is now simply `srtla` and there is no separate
receiver entry. The name is a COMPONENT, not a repository: the sender is still
built from the GitHub repository that was never renamed, and `ci/pin_versions.py`
`COMPONENT_REPOS` is the only place that mapping lives. The former
`Conflicts: srtla (<< 2026.6.2)` cutover declaration is retired with it — one
package now owns the name, so there is nothing left to conflict with. REPOS lives
in `lib/fetch-debs.sh`.

**`lib/fetch/apt-lib.sh` + `lib/fetch/index.sh` — one apt transport, one signed
index** [EXISTS]

The BSP and first-party families each had their own copy of two things. Both are
now single definitions, and the fetch path no longer swallows a real failure:

| Module | Owns |
|---|---|
| `lib/fetch/apt-lib.sh` | `apt_isolated_state_init` / `apt_isolated_opts` (the six `Dir::*` + `APT::Architecture` options that keep the build-time fetch out of the host apt configuration) and the privilege-aware `apt_sandbox_*` gate |
| `lib/fetch/index.sh` | `index_release_digest`, `index_verify_digest`, `index_decompress_gz`, `index_lookup_optional` |

- **`index_release_digest` always reads the gpgv-VERIFIED plaintext**, never the
  raw `InRelease`. That is the whole reason it is one function: read it from the
  raw file instead and an attacker-prefixed unsigned `SHA256:` block is trusted.
  Its awk closes the block on any other column-one header, so an `MD5Sum:` entry
  for the same path can never be substituted.
- **`index_lookup_optional` replaced two `|| true` sites.** `auth_lookup_package`
  answers 1 both for "this package is not in the index" (an expected verified-cache
  miss) and for "the index is missing/empty" (a real fault). The wrapper splits
  them — `$INDEX_LOOKUP_NOT_FOUND` (1) vs `$INDEX_LOOKUP_UNUSABLE` (2) — and BOTH
  cache probes now fail closed on 2 instead of continuing on an unverifiable index.
- **The apt sandbox gate moved out of `firstparty.sh` unchanged.** Nothing about it
  was first-party specific. `tests/fetch-debs-apt-sandbox.test.sh` globs
  `lib/fetch/*.sh`, so it still sees the definitions; the mktemp → handover →
  download ORDERING it checks is a within-file property and deliberately stays in
  `firstparty.sh` with the download transaction.

Contract: `tests/apt-lib.test.sh` (isolated-state single definition, digest read
from the verified plaintext only, bad-signature and wrong-digest rejection,
wrong-architecture miss, and the no-`|| true` property itself), plus the existing
`fetch-debs-apt-chain` / `fetch-debs-apt-sandbox` / `bsp-auth-contract` suites.

`fetch-debs-apt-chain` and `fetch-debs-retry` isolate their native and curl
scenarios with private local `.deb` caches and disable the separate remote read
tier. Their fake curl serves only the fixture-backed origins (first-party and,
for the retry signal leg, Armbian): accepting a cache-host URL solely because it ends
in `.deb` bypasses the curl publisher and makes the mode-failure/cleanup test
report success without exercising the failure. The failure leg checks that the
real publisher reached its temporary-file chmod, exited non-zero and left no
temporary or final `.deb` files; the retry suite counts only the real origin
attempt when it checks a checksum verdict is not retried.

**First-party .deb fetch — build-time apt pull from apt.ceralive.tv** [EXISTS]

**CeraUI pin (2026-09-06, superseded by the 2026-09-17 pin below):** the
architecture-qualified `ceralive-device` rows in
`manifests/first-party-deb-versions.txt` selected the checksum-verified v2026.9.1
release assets at `f3c52d5`, with the matching provenance tag in `versions.yaml`.
Both consumers then carried cerastream bindings 2026.9.5/schema 0.17.0, compatible
with the engine 2026.9.3 schema 0.18.0 because the evolution is additive and
CeraUI v2026.9.1 does not consume the new session-switch fields. The accepted
early-import SIGUSR1 residual window remains; the pin alone claims no fresh-image
hardware qualification. The rows have since advanced to v2026.9.2.

The emitted-rootfs wait-online test scans canonical unit files without following
absolute aliases into the build host (`grep -r`, not `-R`). Its fixture includes
an absolute alias, and the existing injected forbidden dependency still fails.
Otherwise a valid image's absolute systemd symlinks produce grep exit 2 on the
host and falsely fail the dependency-absence gate.

**cerastream pin (2026-09-06):** `manifests/first-party-deb-versions.txt` selects
released `2026.9.2` on both architectures; repo-local `versions.yaml` records
the matching tag. Both packages were downloaded through authenticated GitHub
access, checksum-verified and byte-compared with their served APT copies.
`CERALIVE/cerastream` is private; anonymous GitHub URLs return 404, while APT is
the image's package delivery channel. The release fixes capture-probe/live allocation,
hardware-preview recovery and false-positive PLAYING startup. Its Orange Pi
H.265/H.264 receiver trials passed 60 seconds; the earlier unexplained cutoff
is an owner-accepted non-blocking observation, not a claimed transport fix.
This pin does not claim a new image has been built, flashed or hardware-qualified.

**cerastream pin (2026-09-16, superseded by the 2026-09-17 pin below):**
`manifests/first-party-deb-versions.txt` selected released `2026.9.4` on both
architectures; repo-local `versions.yaml` recorded `v2026.9.4`. Both APT
packages were fetched and byte-compared with authenticated GitHub release
downloads before pinning. This release carries the canonical
`gstreamer1.0-libuvcsrc` dependency and forced-IDR delivery through the encoder
src pad with actual acceptance reporting. The release catalog was refreshed
through the existing authenticated command; no guard or override changed.
Exact hashes and serving proof: [`media pin receipt`](../first-party-pin-currency.md#media-pin-serving-receipt--2026-09-16).
This pin does not claim a new image has been built, flashed or hardware-qualified.
The engine row has since advanced to `2026.9.5`.

**cerastream + CeraUI pin receipt (2026-09-21; superseded):** at that time,
`manifests/first-party-deb-versions.txt` selected `cerastream=2026.9.6` on both
architectures and these architecture-qualified `ceralive-device` rows:
`2026.9.3-20260920T155651.ec522ad` (amd64) / `2026.9.3-20260920T155654.ec522ad`
(arm64); repo-local `versions.yaml` records `v2026.9.6` and `v2026.9.3`. Engine
`2026.9.6` retains audio-meter, idle-preview and program-session teardown ownership
across timeouts (engine PRs #199–#201), fencing replacement capture until release
completes. Both architecture assets were independently checksum-verified; see the
[`engine pin receipt`](../first-party-pin-currency.md#engine-pin-receipt--2026-09-21).
The HDMI-RX profile floor remains removed; this pin does not qualify restoring it.
The retained `2026.9.5` fixes repair composition disable (an explicit `change-config.composition:
null` clears composition transactionally) and the switching allocation guard (the
allocation router no longer compares `framerate`, so a capture cadence that
differs from the encode cadence across `videorate` is accepted); its
`gstreamer1.0-libuvcsrc` dependency is unchanged from `2026.9.4`. CeraUI v2026.9.3
repairs source enumeration for multi-node cameras and HDMI audio card identity,
keeps generic raw capture inputs visible and honestly labelled as non-streamable
rather than dropping them, classifies `libuvcsrc` as an application package, and
retains the working address family plus alternate default routes during
connectivity fallback and host-route repair; it consumes the published
`@ceralive/cerastream` 2026.9.10 bindings (schema 0.20.0). Both `ceralive-device`
release assets were downloaded through authenticated GitHub access and
independently hashed against their published sidecars, and the CeraUI release run
verified the same bytes against the stable signed index on both architectures.
Neither pin claimed a new image when it landed. Both have since been built and
booted: on 2026-09-21 the Rock 5B+ and the Orange Pi 5+ each promoted the image
built from these pins to RAUC slot A and read `cerastream 2026.9.6` and
`ceralive-device 2026.9.3-20260920T155654.ec522ad` back through `dpkg-query` on
the booted slot, `systemctl --failed` empty, `ceralive-healthcheck.service`
self-marking the slot good, `apt-get update` exit 0, and the previous production
payload retained good on slot B. That is a boot receipt, not hardware
qualification of every stream path; the drill rows keep their own verdicts.

**Historical release-evidence gap (resolved).** Before the srtla cutover was
recognized, `--refresh` failed closed with
`UNVERIFIABLE: newest release lacks srtla-send-rs[amd64]: v4.1.0`. That is the
srtla cutover: `srtla-send-rs` v4.1.0 publishes `srtla_4.1.0_<arch>.deb`, not
`srtla-send-rs_*.deb`, and the refresh requires the NEWEST release of a component
to carry all of that component's image packages with no fallback to an older
complete one. The committed catalog has since been authenticated and refreshed
(`checked_at=2026-09-25T22:36:50.699356Z`); this is no longer a release gate.

`fetch_first_party` (in `lib/fetch-debs.sh`) pulls the device first-party
`.deb`s from `apt.ceralive.tv` via a GPG-verified, mTLS-authenticated apt source —
this REPLACES the retired R2 `aws s3 sync` (CI) and `gh release download` (local)
paths. It mirrors `mkosi/customize/apt-ceralive-repo.sh`: a deb822 source
(`URIs: …/dists/{CHANNEL}/`, `Suites: ./`, GPG `Signed-By`), the GPG keyring and
the mTLS client cert/key injected from the environment, all in an **isolated apt
state** under the staging dir (the host apt config is never touched).

- **Packages staged** (`FIRST_PARTY_APT_PKGS`): `libsrt1.5-ceralive`,
  `cerastream ceralive-device srtla`, the required capture plugin
  `gstreamer1.0-libuvcsrc`, PLUS the **ModemManager 1.24 closure** — the nine
  ceralive-forked (`~ceralive.3`) modem packages `modemmanager libmm-glib0
  libmbim-glib4 libmbim-proxy libmbim-utils libqmi-glib5 libqmi-proxy libqmi-utils
  libqrtr-glib0` (modem-stack v1.4.0), plus the Architecture-all
  `ceralive-modem-support=1.4.0` companion, and the separately published
  `ceralive-apt-credentials=1.0.1`. All are downloaded into `$DEST/debs/`
  using the pins from `manifests/first-party-deb-versions.txt` (16 packages total). Generic
  `package=version` entries apply to both indexes; an exact
  `package[amd64]=version` / `package[arm64]=version` pair overrides them when a
  release embeds architecture-specific build metadata, as CeraUI v2026.8.3 does.
  `first_party_pinned_version` rejects duplicate keys and the selected exact
  version still has to exist in the GPG-verified architecture index. The modem
  closure is a self-contained dependency set (`modemmanager`→`libmm-glib0`; the
  glib libs bind the qmi/mbim/qrtr transports); external deps (GLib, `libgudev`,
  `polkit`, systemd) come from Debian. The app layer classifies all nine as
  `RUNTIME_APP_PKGS` and their `dpkg -i` **upgrades** the Debian modem packages the
  runtime layer pulled via `shared.list` (`modemmanager`/`libqmi-utils`/`libmbim-utils`
  stay in `shared.list` to resolve that dependency tree; the fork wins on-device via
  the `Package: *` origin-990 pin). `mobile-broadband-provider-info` (ModemManager's
  APN database, a `Recommends:`) is an explicit `shared.list` entry. Debian hosts use isolated `apt-get download`;
  non-Debian hosts use a curl fallback that verifies `InRelease` with `gpgv`,
  checks the `Packages.gz` SHA256 from that signed metadata, then downloads the
  exact package files. Every verified `.deb` is normalized to mode `0644` before
  its atomic staging rename, then copied into explicit mode-`0755` mkosi consumer
  directories as mode `0644` so a restrictive runner umask cannot hide packages
  from mkosi's unprivileged local-repository helper. Containerized builds expose
  only those two consumer leaves through read-only bind mounts; mkosi never has
  to traverse the intentionally mode-`0700` persistent-runner checkout or staging
  ancestors. The platform postinstall is deliberately non-chrooted so mkosi
  exposes its `mkosi-install` wrapper; raw `apt-get` bypasses mkosi's ephemeral
  `file:/repository` package-list state and is forbidden for this path. Mode,
  mount, rename, or local-repository consumption failures fail closed and clean
  private package-temporary artifacts, while package payload modes are
  unaffected. These are Debian **Package** names — a
  deliberate mapping off `REPOS` (the directory/pin names), notably
  `srt → libsrt1.5-ceralive`, `CeraUI → ceralive-device`, and
  `gstlibuvcsrc → gstreamer1.0-libuvcsrc`.

**Retroactive documentation correction (2026-08-29).** PR #125 changed the
installed first-party `cerastream` package pin from `2026.8.0` to `2026.8.1` in
`manifests/first-party-deb-versions.txt`; this note is a backfill and was not
present in that PR. PR #127 added `libv4l-0` to the shipped runtime and added
its regression test so the pinned Rockchip multimedia postinst can find the
legacy library path on Trixie; this note likewise backfills the owning-doc
update that was missing from that PR (later documentation did not satisfy the
same-PR requirement).
- **`srt` provides the device SRT runtime.** Its `libsrt1.5-ceralive` package
  replaces Debian's GnuTLS/OpenSSL variants, so GStreamer and cerastream resolve
  one forked `libsrt.so.1.5` implementation. The
  `gstlibuvcsrc` stays out of `REPOS`, but its Debian binary
  `gstreamer1.0-libuvcsrc` is staged so the app layer can install all
  first-party packages from local `.deb`s with no downloads; `libgstreamer*`
  plugins, including the explicit `gstreamer1.0-alsa` ALSA source plugin (RØDE/ALSA
  capture + always-on audio meter) and `gstreamer1.0-nice` (libnice — the `nicesrc`
  ICE plugin the cerastream WebRTC remote-preview tier requires), come
  from the runtime OS layer (`shared.list`). When that app
  layer installs `ceralive-device`, it explicitly enables `ceralive.service`;
  the runtime layer runs earlier and cannot enable a unit supplied later by the
  CeraUI package.
- **Secrets are env-only, base64-encoded** (same names as the device customize
  script): `APT_GPG_PUBLIC_B64`, `APT_CLIENT_CRT_B64`, `APT_CLIENT_KEY_B64`. They
  are NEVER hardcoded, NEVER logged, NEVER committed; a half-supplied mTLS pair is
  fatal. `APT_GPG_PUBLIC_B64` may encode either the current armored `.asc` public
  key or a binary `.gpg` keyring: `lib/dearmor-apt-keyring.sh` normalizes it
  and checks binary OpenPGP `file(1)` magic in the native/container build context
  before mkosi starts. The runtime postinstall receives only that validated binary
  payload; do not add `gpg` or `file` to the device package set. `APT_CERALIVE_URL`
  (default `https://apt.ceralive.tv`) is overridable.
- **The build-time fetch keeps apt's sandbox, and it is PRIVILEGE-AWARE.** apt
  drops its acquire methods to `_apt` whenever it is invoked as root, so this
  path used to carry an `APT::Sandbox::User=root` override — the same "fix" the
  device-side KEY FACT below forbids, and for the same reason: it disables the
  sandbox rather than repairing a permission. It is gone, and the fetcher now
  branches on whether apt will actually drop privileges. As root with `_apt`
  present it hands `_apt` the mTLS client key (`chown _apt:root` + `chmod 400`,
  mirroring the device mechanism) and gives the isolated apt state tree explicit
  traversable modes; unprivileged it emits nothing at all, because apt keeps the
  invoking user's credentials — orchestrate.sh runs the fetcher on the HOST
  before any container, so unprivileged is the common case. A host with no `_apt`
  at all is non-Debian and already on the curl fallback. **Traversal alone is not
  enough for the download directory**: apt WRITES the `.deb` there as `_apt`, so
  the `mktemp -d` (mode 0700, root-owned) is chowned to `_apt` the way apt chowns
  its own `partial/` dirs — a mode-0755 root-owned download dir still degrades to
  `Download is performed unsandboxed as root`. Guard:
  `tests/fetch-debs-apt-sandbox.test.sh`, which drives the shipped
  `fetch_first_party` with a REAL apt-get against a real GPG-signed fixture
  repository in a container at real UID 0 and unprivileged, asserts the absence
  of that warning under a 0077 umask, and carries a control replay proving the
  assertion is not vacuous.
- **Arch axis only** — the source carries no board axis; `arch` is selected by
  `APT::Architecture` (apt-worker two-axis model: `channel × arch`). Resolved
  mkosi `x86-64` is normalized to Debian `amd64`; RK3588 remains `arm64`.
- **DRY_RUN** logs the exact version-qualified `apt-get … download` plan + source
  and downloads nothing. With no `APT_GPG_PUBLIC_B64` in the env the fetcher
  auto-enables DRY_RUN (no credential for a verified fetch).
- **BSP fetch is authenticated** — kernel/DTB/U-Boot/firmware/GStreamer come
  from signed Armbian metadata, with the exact archive-key fingerprint set and
  all content hashes checked before staging. For image builds, family manifests
  select package names and `manifests/armbian-bsp-deb-versions.txt` supplies the
  exact Debian versions. Kernel-only firmware instead takes its version from
  the content attestation. Both native apt and curl fetches re-verify the
  downloaded InRelease with `gpgv`, require signatures from both pinned archive
  keys, and validate the signed suite/component/architecture identity before
  any package download. The
  curl path parses only that verified Release plaintext and preflights every
  exact spec. The
  current transition set is the
  historical `DF00FAF1C577104B50BF1D0093D6889F9F0E78D5` key plus repository key
  `8CFA83D13EB2181EEF5843E41EB30FAF236099FE`; missing or additional primary keys,
  unusable primary/subkey states, and keyring parsing or normalization failures
  fail before apt runs. Source pins and the stdin-only secret rotation procedure
  are in [`docs/RELEASE-PROCESS.md`](../RELEASE-PROCESS.md) §4.
- **Sealed BSP redirects [EXISTS: fixture-qualified]** — discovery and capsule
  preparation share an optional `bsp.max_redirects` policy (integer 0-3,
  default 0). Only uncredentialed BSP requests may follow manually validated
  HTTPS hops. Keep `https://apt.armbian.com` as the logical origin and retain
  original signed bytes and signed-index hashes/sizes; mirror URLs belong only
  in discovery/capsule receipts, never authenticated inventory rows. Each hop
  shares the object's deadline and size bound. See
  [`image measurement`](../image-measurement.md). Live build transports and
  kernel-scoped `bsp-provenance.json` are separate contracts.
- **Non-Armbian package staging is fail-closed** — a family with
  `armbian_branch: none` emits no Armbian fetch in DRY_RUN and a real `fetch_bsp`
  invocation fails until an authenticated, exact-versioned Debian BSP source is
  implemented. The x86 disk/boot assembly exists, but its production Debian
  kernel/firmware staging path remains [GREENFIELD]; Armbian must not be used as
  an accidental substitute.

**Exact BSP package pins + advisory kernel content drift-guard** [EXISTS]

The kernel is no longer fetched at all — it is built from pinned source — so what
`manifests/armbian-bsp-deb-versions.txt` now pins is the boot stack's REMAINING
prebuilt half: `armbian-firmware` plus each board's `-edge` and `-vendor` U-Boot
packages. (The `-vendor` U-Boot is a BOOTLOADER build, orthogonal to the retired
vendor KERNEL track; `edge-test` still resolves it from the board's top-level
`uboot_packages`.) `fetch_bsp`
authenticates the exact Armbian archive-key fingerprint set, verifies `InRelease`
and its configured suite/`main`/architecture identity, verifies the `Packages.gz`
digest from signed metadata, preflights the complete exact package set, and
verifies every staged package SHA-256. `Architecture: all` is compatible with a
target architecture; a stale version, wrong suite/architecture, ambiguous record,
or partial package set fails closed without fallback. It also makes an upstream
same-version content replacement observable:

- **Provenance capture** — after the real BSP fetch, `bsp_capture_provenance`
  records the kernel package's exact resolved **version string** + **content
  `sha256`** into `bsp-provenance.json` in the image output dir (`$DEST`). Scope is
  the **kernel BSP package only** — provenance is deliberately not widened to the
  rest of the BSP set. The artifact is **gitignored, never committed**, and
  deliberately **excluded from the build-matrix `sha256` determinism comparison**
  (that job hashes the normalized build-plan string, never a file tree).
- **Drift-guard — STRICT ON THE RELEASE PATH, advisory for development** —
  `bsp_drift_check` compares the captured version+hash against the committed
  baseline `manifests/bsp-baseline.json`, and on a mismatch prints a `BSP drift`
  banner to stdout. It compares the **content hash, not just the version**, so a
  same-version re-spin is still caught — which is the whole point, because that
  is the one substitution the exact version pin cannot see.

  `bsp_drift_strict` resolves the exit policy, highest precedence first:
  **`BSP_DRIFT_STRICT=0`** (the documented OPT-OUT — it must outrank the release
  marker or it is not an opt-out, only a default), **`BSP_DRIFT_STRICT=1`**
  (explicit opt-in anywhere), **`CERALIVE_BUILD_MODE=production`** (STRICT BY
  DEFAULT), else advisory. Any other `BSP_DRIFT_STRICT` value is **refused**, not
  read as "off": a typo that quietly disabled a release gate is
  indistinguishable from the gate working. The deciding rule is published in
  `BSP_DRIFT_STRICT_REASON` and named in both the banner and the log line.

  **`CERALIVE_BUILD_MODE=production` IS the release path, and reusing it was the
  point.** `lib/orchestrate.sh` normalizes and exports it, `release.yml` sets it
  on the candidate build, and `ci/build-hardware-candidates.sh` refuses it unless
  that board's `checks.production_trust_anchor` is true — so it already means
  "this artifact is intended for the fleet" and cannot be forgotten when a new
  release path is added, the way a bespoke marker could. The seeding run and a
  clean match stay exit 0 in every mode: a fresh baseline can never fail a
  release build. The promotion criterion this replaces (a fleet manifest run
  clean of drift) is satisfied — the baseline is seeded with a reviewed
  known-good version+sha256 and the 2026-09-01 real trixie build matched it.
  Guards: `tests/package-contract.bats` §15 (13 cases; mutation-verified —
  ignoring the release marker reds two of them).
- **First-run / seeded baseline** — a new scaffold may start with `version` and
  `sha256` as `null`; the first authenticated real build seeds the baseline with
  the actual values, emits an informational note, and exits 0. Commit that seeded
  value to set the known-good content reference. Exact package selection remains
  governed by `armbian-bsp-deb-versions.txt`. Proof:
  `run-tests` section 15.
- **DRY_RUN stages no `.deb`**, so provenance capture is skipped under DRY_RUN — the
  CI build-matrix (DRY_RUN=1) never writes the artifact.

**The PRODUCTION kernel is the mainline source-built track, selected by
`default_variant:` — and that flip retired the `cls_fw` extension outright**
[EXISTS]

`manifests/families/rk3588.yaml` declares `default_variant: edge`. A variant-less
`./build <board>` therefore resolves the `edge` overlay — mainline `v7.2`, built
from source, `linux-image-7.2.0-ceralive-rk3588`, no separate DTB package, the
board's `-edge` U-Boot — **byte-identically to `./build <board> --variant edge`**,
the board's own `variant_overrides.edge` included. The production resolve is
pinned byte-for-byte by the committed
`tests/manifests/fixtures/production-baseline/*.params`, with a non-vacuity leg
requiring the same comparison to FAIL on `edge-test`.

**The prebuilt Armbian vendor 6.1 BSP track is RETIRED** — both the `vendor`
overlay and the source-built `vendor-patched` one, plus their pins, bootloader
rows, allow-absent list, fixtures and tests. Everything is preserved at the
annotated tag `vendor-kernel-final` (`git show vendor-kernel-final:<path>`). The
family's top-level fields now describe the mainline track, which is the only
track there is.

**`default_variant` is a POINTER, not a copy of the pins, and the alternative was
refused on evidence.** Moving `edge`'s block to the family top level would force
`edge-test` (which `extends: edge`) to restate its parent's pins — the exact
byte-for-byte drift `extends` exists to make impossible. (A second reason held
while the source-built vendor overlay existed: the move would have deep-merged
this family's defconfig mode onto that overlay's config-FILE mode, producing the
half-specified config `$defs/kernel_source`'s `oneOf` forbids. That reason died
with the overlay; the `edge-test` one stands alone.) One declaration, one pin
set, one answer.

**Three consequences worth knowing before touching any of it:**

- **The BSP fetch on the production path is U-BOOT AND FIRMWARE ONLY.** The
  kernel and DTB names are suppressed (`kernel_source.suppressed_packages`, still
  derived not authored), so a real default build asks the Armbian archive for
  exactly `armbian-firmware` + `linux-u-boot-<board>-edge`. Pinned by
  `variant-contract.bats` "the BARE DRY_RUN fetches U-BOOT AND FIRMWARE ONLY".
- **A family list may only hold what EVERY track needs.**
  `collect_declared_bsp_pkgs` UNIONS the family FILE's lists with the resolved
  env values, so an overlay that resolves a strict SUBSET cannot remove a name
  that way. The Mali blob sat in the family's `firmware_packages` while the
  `edge` overlay dropped it, so the mainline path still staged the blob's `.deb`
  and would have died at `[3/9]` as an "unclassified staged package". It was
  moved into the vendor overlays, and went with them at the retirement. Let
  overlays ADD; never let one try to subtract.
- **`ceralive-cls-fw` is RETIRED, mechanism included.** The prebuilt vendor
  kernel omitted `NET_CLS_FW`, so the image used to build an ABI-matched
  out-of-tree `cls_fw.ko` beside it. The source-built production kernel declares
  `CONFIG_NET_CLS_FW=y` in-tree (`rk3588-edge.fragment`, pinned in
  `required-symbols.list`), so the package, its pin file
  (`manifests/kernel/vendor-cls-fw.env`), its package list, its builder
  (`lib/build-kernel-extension.sh`, `lib/kernel/build-cls-fw-container.sh`,
  `ci/Dockerfile.kernel-module`), its contract suite and the whole
  `kernel_extension_packages` field — schema, manifest, orchestrator `env_names`,
  mkosi `PassEnvironment=`, platform postinst — are all gone.
  `tests/packaging-hygiene.bats` fails the build if any half returns. **The
  honest historical consequence, stated rather than implied: the retired `vendor`
  overlay had NO `NET_CLS_FW` at all.** History: `docs/notes/sharing-kernel-capability.md`
  §2c (the work) and §7 (its retirement). The hardware gate in `docs/DEFERRED.md`
  item 10 narrowed with it — there is no module to `modprobe`, only a real
  `tc filter … fw classid` classification to prove.

**The uplink-sharing CARRIER is an image artifact, but it is deliberately NOT
enabled — and the reason is the one that also forbids an `[Install]` section**
[EXISTS — static contract complete, on-device behaviour hardware-gated]

CeraUI owns the DECISION (its `uplink-steering` module renders a complete
desired-state nftables ruleset, its `uplink-shaper` module drives `tc`); this
repo owns the CARRIER, the packages and the posture those decisions need in order
to take effect on a real board. Four pieces ship together, and the whole thing is
pinned by `tests/uplink-sharing-carrier.bats` (32 static cases):

| Piece | Where |
|---|---|
| `ceralive-share.service` + its `ExecStop` teardown script + an `After=nftables.service` drop-in for `ceralive.service` | `mkosi/runtime/uplink-sharing/`, staged by `postinst.d/networking.sh::setup_uplink_sharing_carrier` |
| `nftables` (second consumer) + `conntrack-tools` (new) | `manifests/packages/shared.list` |
| `firewall-backend=nftables` | the `[main]` block `configure_networking` writes to `/etc/NetworkManager/conf.d/ceralive.conf` |
| the steering/shaping symbol closure on the **edge** track only | `manifests/kernel/rk3588-edge.fragment` + `required-symbols.list` |

Five things are easy to get wrong here, and each is a real failure rather than a
style preference:

- **The unit carries NO `[Install]` section and is never `enable_service`d.** The
  desired-state ruleset lives at `/run/ceralive/share.nft`, which is tmpfs — at
  boot there is nothing to apply, so an enabled unit fails on every boot reading
  a file that cannot exist yet. Worse, `/etc/machine-id` ships holding
  `uninitialized`, so PID 1 runs `preset-all` on the first boot of every freshly
  flashed board and Debian's default verdict is `enable`: a unit carrying
  `[Install]` would be enabled behind our backs on the one boot nobody watches.
  This is the same first-boot preset mechanism `suppress_unusable_boot_units`
  documents. CeraUI starts, reloads and stops it at RUNTIME and nothing else does.
- **`ExecStart=` is TWO lines, and `ExecReload=` is the same two, apply-only.**
  systemd is not a shell — `ExecStart=/usr/sbin/nft -c -f X && /usr/sbin/nft -f X`
  passes `&&` to `nft` as an argument. Two lines IS the chain, and the order is
  the guarantee: `-c` checks against the running kernel without committing, and
  systemd runs line 2 only if line 1 exited 0. Reload must never tear anything
  down, because a reweight through `restart` would run `ExecStop` first and open
  a window in which client traffic is unsteered and unmasqueraded.
- **The teardown is a committed SCRIPT because of `ip_forward`, not because of
  the table.** An inline `nft delete table` cannot express the one rule that
  matters: forwarding is restored ONLY from a value the script observed, and
  nothing is written when there is no record. An unconditional `ip_forward=0` on
  stop would cut every NetworkManager shared-mode client (hotspot, shared-LAN
  ethernet) off the internet the moment sharing stopped, and NM would not put it
  back because from its point of view nothing changed. The script is also the
  reason `set -e` is absent (device-daemon profile): under `-e`, "the table was
  already deleted" would leave the qdiscs and the rule band behind — exactly the
  state it exists to prevent.
- **`firewall-backend=nftables`, never `none`.** NM's shared-mode NAT is the
  WORKING FLOOR for basic client internet when our steering layer is down or not
  yet reconciled; `none` would make our table load-bearing for plain hotspot
  function. The two coexist because they live in different tables and ours is
  additionally scoped by a conntrack-provenance bit plus a client-zone `ip saddr`
  match. CeraUI's read-only coexistence diagnostic already treats an ABSENT key
  as `firewall_backend_unpinned` — degraded-but-tolerated, the pre-pin fleet
  state — so removing this line does not give a neutral result, it gives a
  degraded one.
- **`ip_forward` is NOT baked, and that is a stated posture shift.** The image
  already ships a LOOSE reverse-path filter (`rp_filter = 2`) because strict RPF
  drops modem return traffic under multi-WAN source-policy routing. Loose RPF on
  a box that never forwards is one thing; loose RPF on a box that CAN forward is
  a different security posture. Forwarding is therefore runtime-managed and
  edge-triggered by CeraUI, and a bats case fails the build if any manifest,
  customize hook or runtime artifact ever bakes `ip_forward=1`.

**`conntrack-tools` is not optional and `nft` cannot substitute for it.** On a
hard-DOWN uplink the steering layer drains that uplink's flows in a fixed order —
transition ruleset → mark-scoped `conntrack -D` → route-support removal → final
ruleset. `nft` removes RULES, never conntrack STATE, so without the flush every
established client flow stays pinned by its saved ct mark to an uplink that is
already gone; and without the `--mark`/`--mask` scoping the same command would
tear down the live SRTLA/engine flows too.

**The edge-fragment additions are on the production track; the vendor kernel
receives no change.** `docs/notes/sharing-qdisc-matrix.md` is the measured record
for both tracks, re-read this session from the same `.deb` whose SHA-256 matches
`manifests/bsp-baseline.json`. Its headline result is worth stating here because
the opposite was expected: **`sch_cake` was present on the retired vendor kernel**
(`=m`, `sch_cake.ko`), alongside `sch_htb`, `sch_fq_codel` and `sch_prio`. That
does NOT retire CeraUI's runtime cake→HTB fallback — the engine cannot assume a
kernel it did not build, `sch_cake` is a module and so subject to autoload, and
nothing in the image forces cake. `NET_CLS_FW` remains the one absent row, which
is what `ceralive-cls-fw` USED to exist for — the production kernel is now the
source-built mainline track where the symbol is in-tree, so that package is
retired and the vendor overlay simply has no `fw` classifier. On the edge track
the whole closure
is declared `=y`, which is the only safe value under an exact-match gate and
matches the fragment's existing `CONFIG_NF_TABLES=y` reasoning.

Behavioural proof is explicitly NOT claimed here: this repo's CI has no
privileged netns and no VM, so every case is config text, package presence,
kernel symbol declarations and unit-file content. The netns half is CeraUI's
required `unshare -rn` job; the on-device half is `docs/DEFERRED.md` item 11.

**Kernel build from source — the PRODUCTION path plus opt-in variants** [PARTIAL]

The family manifest carries a `variants:` map: named overlays on the family
defaults, applied via `./build <board> --variant <name>` (or
`CERALIVE_KERNEL_VARIANT`). Resolver merge order is **family → variant → board**
(board still wins last, so board facts stay authoritative). `default` is the
reserved name meaning "the family's own default"; the schema refuses a variant
literally called that, and `default_variant:` is what says which declared overlay
that name resolves to.

rk3588 ships **two** overlays, and BOTH build the kernel + in-tree DTBs **from
pinned source** by `git am` + `make bindeb-pkg` inside a **digest-pinned** builder
container with a persistent ccache. There is no prebuilt-kernel path left:

| Variant | Track | Source pin | Patch repo | Purpose |
|---|---|---|---|---|
| `edge` | mainline 7.2 | `v7.2` / `8d3ae59288f1` | `CERALIVE/rk3588-kernel-patches` (current pin and receipt in the RGA ownership KEY FACT above) | **the PRODUCTION default** (`default_variant: edge`) |
| `edge-test` | `extends: edge` | inherited | inherited | KASAN/lockdep + fault injection; never released |

The patch commit is an **immutable SHA**, never a branch. Full write-up:
[`docs/kernel-build-from-source.md`](../kernel-build-from-source.md).

Every real source-kernel build also retains `resolved.config`, copied after the
shared `olddefconfig` / `syncconfig` / config-survival gate, and
`built-modules.txt`, the sorted source-relative `.ko` inventory. Both live beside
the staged kernel `.deb` under `mkosi/.staging/<board>/kernel-build/`. A
`DRY_RUN=1` build exits after the fetch and kernel plans; it must not enter
`[3/9]` or the BSP gate because a dry run intentionally stages no archives.

**Hardware encode and decode are the CeraLive MEDIA ISLAND now, not a standalone
V4L2 encoder — and `CONFIG_VIDEO_ROCKCHIP_RKVENC` exists in no Kconfig at this
pin** [EXISTS — artifact-bound Rock RGA qualification passed]

The `patches_commit` bump to `cb491dc16fc1` brought the `island/` lane, which
ingests the `rk3588-media-island` v2026.9.0 release asset byte-preserved and
retires ten superseded rkvenc members with it (`0001` plus `0008`, `0013`-`0016`
and `0019`-`0022`). The pipeline still sees ONE patch repository and ONE pin — the
mechanism is unchanged — but the symbols on the far side of it are entirely
different, and four things about them are easy to get wrong:

- **The three client symbols are `bool`, not `tristate`, so `=m` would be DROPPED
  in silence.** Only `ROCKCHIP_MPP_SERVICE` is a tristate (`=m`, the module
  `rk_vcodec.ko`); `ROCKCHIP_MPP_RKVENC2`, `_RKVDEC2` and `_JPGDEC` are bools
  inside its `if ROCKCHIP_MPP_SERVICE` block whose objects link into that one
  module, so `=y` is the only value kconfig can give them. Same
  declare-the-honest-resolved-value discipline as `CONFIG_TYPEC_FUSB302=m`.
- **Every island row resolves on by its OWN Kconfig default**, so the fragment
  lines are assertions rather than the thing that enables anything. That is the
  stays-true rule, not redundancy: the island owns those defaults and this
  fragment is where the image states that it depends on them.
  `ROCKCHIP_MPP_PROC_FS` is deliberately NOT in the fragment — it is a promptless
  bool, so it is asserted in `required-symbols.list` instead (the BT_INTEL rule),
  and it is load-bearing: `/proc/mpp_service/load` is the island's frozen operator
  telemetry surface.
- **`MEDIA_PLATFORM_DRIVERS` was an UNDECLARED menuconfig parent, and it gated the
  HDMI-RX driver too.** `drivers/media/platform/Kconfig` wraps every `source` line
  in `if MEDIA_PLATFORM_DRIVERS`; the fragment named only
  `MEDIA_PLATFORM_SUPPORT`, which merely gates the `source` of that file. Turning
  the real parent off drops `VIDEO_SYNOPSYS_HDMIRX`, `VIDEO_ROCKCHIP_VDEC`,
  `VIDEO_ROCKCHIP_RGA` and `VIDEO_HANTRO` together — reproduced deliberately. Both
  it and `V4L_MEM2MEM_DRIVERS` (what RGA and Hantro `depends on`) are now declared.
- **Mainline `rkvdec` stays BUILT, and that is the rollback design rather than
  an oversight.** The island owns nodes by device-tree
  `compatible`, so `rockchip-vdec.ko` binds nothing and exists purely so the
  handover is undone by a device-tree change instead of a kernel rebuild. Never
  express that exclusivity in Kconfig — the island's own ANTI-PATTERNS forbid a
  `depends on !VIDEO_ROCKCHIP_VDEC`. RGA was kept built at the MPP-only
  `cb491dc16fc1` pin, but PR #150's `365b24632940` pin moves all three RGA nodes
  to the island. `ROCKCHIP_MULTI_RGA=m` is now declared and required;
  `VIDEO_ROCKCHIP_RGA` is forbidden and explicitly disabled in the fragment.

**Board evidence is artifact-bound.** The full branch-built Rock `edge` candidate
carrying island v2026.9.4 booted and passed the specified RGA/encode workloads on
2026-09-15, with its live module hash and build ID matched to the candidate.
Production B was restored afterwards. This supersedes the former blanket
island-never-built/booted claim, not the untested driver paths or the distinction
between a qualified candidate and a fleet release. See the RGA ownership receipt
in [`docs/kernel-build-from-source.md`](../kernel-build-from-source.md#rga-ownership-candidate--island-v202694).

**The Armbian vendor 6.1 BSP track is RETIRED — both overlays.** The prebuilt
`vendor` one and the source-built one that rebuilt it with
`CERALIVE/rk3588-vendor-kernel-patches` were removed on the mainline cutover,
along with their pins, their bootloader rows, the `libmali` GPU blob they alone
declared, their allow-absent symbol list, their fixtures and their tests. Every
byte is at the annotated tag `vendor-kernel-final` —
`git show vendor-kernel-final:<path>`. Two `build-kernel.sh` generalizations that
track forced deliberately SURVIVE it, because they are general answers rather than
special cases: **commit-only source checkout** (a rolling branch that publishes no
tags) and **config-FILE mode** (start from a complete published `.config`). Both
remain schema-enforced and covered by scratch-family legs in
`variant-contract.bats`; do not delete either as dead code.

**HARDWARE EVIDENCE DOES NOT CROSS A BASE BUMP OR AN ARTIFACT BOUNDARY.** `edge`
moved from `v7.1.7` to `v7.2` with the series rebased (`0007` retired: it LANDED
upstream as `8d4346ecd495` in v7.2). Both supported boards have now booted the
exact released Debian 13 image at `7.2.0-ceralive-rk3588`. The final deterministic
reproduction on released `cerastream 2026.8.6` and `ceralive-device 2026.8.9`
passed on both boards: 60+s streams, clean stops, and 3+ minute post-stop windows
with no watchdog abort. The earlier `start_invalid`, Rock BlueZ, and Orange
no-stimulus findings are historical and superseded for qualification; Orange HDMI
video/audio remain a non-blocking hardware-gated `not-run` coverage gap. The
produced package is:
`linux-image-7.2.0-ceralive-rk3588` (note the `.0` — v7.2 FINAL has
`SUBLEVEL=0`, so a tag-shaped `7.2` would fail `lib/build-kernel.sh`'s own
`kernelrelease` assertion). The `edge-test` sibling inherits every source pin and
differs only in identity: `7.2.0-ceralive-rk3588-test` / `7.2.0-ceralive1+test1`.

**THE RETIRED VENDOR-BSP HDMI-RX AUDIO OVERLAY — what it was, and what survives
it.** It rebuilt the same prebuilt Armbian BSP the image used to install, plus a
five-patch series fixing the board-confirmed regression where
`armbian/linux-rockchip` `78c67d98f221` (PR #430) unconditionally zeroed
`hdmi-audio-codec` capture channels for every instance — a fix for RK3576
HDMI-**TX** that killed RK3588 HDMI-**RX**, because `rk_hdmirx` registers through
that same codec. Its built package was deliberately named differently from the
stock one, because a collision is the one failure that yields a plausible image
rather than an error: the local repository would resolve one of the two by
version and the board could silently boot the UNPATCHED kernel. That naming rule
is general and is restated in ANTI-PATTERNS.

Three things about it are worth carrying forward, and none of them is a claim
about any image this pipeline builds today:

- **`0004` was DIAGNOSTIC and `0005` was the fix it found.** `0001`-`0003`
  restored the capture PCM, yet every `read()` still returned `EIO` while `dmesg`
  — cleared immediately beforehand — stayed completely empty, including against
  an EDID-confirmed audio-capable source. `0004` changed no behaviour; it raised
  the severity of, and added state to, failure reports that path already dropped
  (ALSA's only `-EIO` is at `pcm_dbg()` level, the dmaengine PCM pointer discards
  its status, the i2s-tdm overrun interrupt is optional and its absence unlogged,
  a PL330 channel fault is `dev_info()`). What it exposed is that the PCM
  lifecycle and the HDMI-RX **audio-domain** lifecycle were never connected.
  **Instrument the silent path before arguing about the driver** is the reusable
  lesson.
- **Its evidence was TIER 1 ONLY and must never be read as more.** `0005` was
  board-confirmed on one Radxa ROCK 5B+ on a HAND-BUILT kernel, end-to-end
  through CeraUI's audio meters. No image this pipeline built from that overlay
  was ever booted, and no Orange Pi 5+ evidence existed. That gap is now permanent
  rather than pending.
- **HDMI-RX audio on the PRODUCTION kernel is a DIFFERENT question with its own
  answer** — mainline patches `0005` + `0006`, where `0006` supplies the DT sound
  card `0005` alone does not create. See that KEY FACT; do not conflate the two
  series.

**Adding it required generalizing `build-kernel.sh` in exactly two places**, both
of which are now first-class modes rather than special cases:

- **Commit-only source checkout (`tag` is now OPTIONAL).** `rk-6.1-rkr5.1` is a
  rolling BSP branch that publishes **no tags at all**, so there is no ref to
  clone. When `tag` is absent the build does `git init` + `git fetch --depth 1
  <url> <commit>` + `git checkout FETCH_HEAD` and asserts `HEAD == commit` — the
  same guarantee the tagged path gets from its own assertion. **Do NOT invent a
  synthetic tag** to make it look like `edge` (false provenance) and do NOT clone
  the branch tip (silently builds newer source under an unchanged pin).
- **Config-file mode (`config_git_url` + `config_commit` + `config_path`).** The
  vendor kernel has no usable defconfig story: Armbian publishes a COMPLETE 2,753-
  symbol `.config` (`config/kernel/linux-rk35xx-vendor.config`) that IS the config
  the fleet runs. The build fetches that exact file at a pinned `armbian/build`
  revision and uses it verbatim as the starting `.config`. **Do NOT substitute
  `make defconfig`** — it produces a materially different driver/feature set, so
  the resulting kernel would not be comparable to what the board runs, which
  removes the entire point of a vendor-track source build. The schema's `oneOf`
  enforces exactly one config mode; `build-kernel.sh` re-asserts it, because a
  half-specified config is the one mistake that would still BUILD.

Both modes converge on ONE `olddefconfig` → `syncconfig` → `verify-kernel-config.sh`
sequence. Keep it that way: `variant-contract.bats` statically requires exactly one
occurrence of each of those `make` calls in the file.

- **The PRODUCTION resolve is pinned BYTE-FOR-BYTE.** `variants:` and
  `default_variant:` are both stripped before flattening, so no unselected overlay
  can leak a second kernel pin into the resolved params. The golden fixtures
  (`tests/manifests/fixtures/vendor-baseline/*.params`, captured before variants
  existed) live at `tests/manifests/fixtures/production-baseline/*.params` and are
  compared against the PRODUCTION resolve for the two rk3588 boards, and against
  the bare default for `x86-minipc`, which declares no variants and no
  `default_variant` at all — byte-unchanged, which is what proves the whole
  mechanism is opt-in. The **non-vacuity** leg requires the same comparison to
  FAIL on the `edge-test` resolve.
- **The Armbian framework is NOT the build system.** It is consulted for the
  `edge` → 7.1 mapping only (upstream, in the patches repo's preflight) and never
  invoked. Adopting it would import its patch stack, config and packaging and make
  "what is in this kernel" unanswerable from this repo.
- **Output contract:** exactly ONE `linux-image-*` deb carrying the kernel AND the
  in-tree DTBs; `linux-headers-*`/`linux-libc-dev` are discarded before staging.
  The built deb is validated against the manifest on four axes — control
  `Package:`/`Version:`/`Architecture:` and the presence of the board's own DTB at
  `kernel_source.dtb_deb_dir`.
- **Three integration semantics, active only under a `kernel_source:` variant:**
  (i) remote fetch of the manifest-named kernel/DTB packages is SUPPRESSED
  (`CERALIVE_KERNEL_SOURCE_SUPPRESSED_PKGS` → `collect_declared_bsp_pkgs`;
  **U-Boot and firmware stay prebuilt-fetched**); (ii) the built package names
  REPLACE `kernel_packages`/`dtb_packages` via the ordinary variant merge;
  (iii) a **staged-package uniqueness check** fails the build if any name has BOTH
  a fetched and a built candidate — suppression should make that impossible, this
  proves it did. Stage order: `[2/9] fetch` → `[2b/9] kernel build` → uniqueness →
  `[3/9] partition`.
- **The suppression list is DERIVED, never authored** (pre-overlay family names ∪
  post-merge names). The schema rejects a manifest that declares it, because a
  hand-written list would drift from the replacement list.
- **DTB install mapping:** `bindeb-pkg` puts arm64 DTBs under
  `/usr/lib/linux-image-<REL>/rockchip/`, but the U-Boot script resolves
  `/boot/dtb/rockchip/${fdtfile}`. `ceralive-kernel-boot-staging::install_kernel_source_dtbs`
  copies source → target. Both paths are EMPTY on the vendor path, so the step is a
  strict no-op there; fail-loud when enabled.
- **`/boot` artifact mapping — the DTB copy was NOT enough, and the gap crash-looped
  a board.** The selector's FIRST load is `/boot/Image`, and on the vendor path that
  file existed only because the prebuilt Armbian `linux-image-*` **postinst** ran
  `ln -sfv vmlinuz-<REL> /boot/Image`; the same postinst's
  `run-parts /etc/kernel/postinst.d` emits `initrd.img-<REL>` only because that
  package `Depends: initramfs-tools`. `make bindeb-pkg` does NEITHER — its generated
  postinst creates no `Image` and declares no initramfs dependency, so replacing the
  vendor kernel package also drops `initramfs-tools` from the closure, leaving
  `/etc/kernel/postinst.d` EMPTY and the `run-parts` a no-op. A real `edge` bench
  image therefore shipped a `/boot` holding `vmlinuz-7.1.5-ceralive-rk3588` and
  nothing else; on hardware: `Failed to load '/boot/Image'` → `booti` into unloaded
  DRAM → `"Synchronous Abort"` → reset, forever.
  `ceralive-kernel-boot-staging::install_kernel_source_boot_artifacts` replicates the
  vendor behaviour, and the platform layer installs `initramfs-tools` in its **own
  transaction before** the kernel package — ordering is the mechanism, because the
  hook must be configured when the kernel postinst run-parts. Gated on
  `KERNEL_SOURCE_KERNEL_RELEASE` (empty on the vendor path ⇒ strict no-op), which
  rides the `env_names` ↔ `PassEnvironment=` lockstep. The **DTB layout is
  deliberately NOT made vendor-identical**: vendor ships `/boot/dtb-<REL>/` plus a
  `/boot/dtb` symlink, this path makes `/boot/dtb` a real dir, and U-Boot resolves
  `/boot/dtb/rockchip/${fdtfile}` either way — proven by the very boot that failed,
  which still read the DTB (`106449 bytes read`) off exactly this layout.
  Full write-up: [`docs/kernel-build-from-source.md`](../kernel-build-from-source.md) §4b.
- **`/boot/Image` must also be the RAW Image — `bindeb-pkg` ships `Image.gz`, and
  only ONE of the two boards' U-Boot can cope.** Making the file exist (above) did
  not make it loadable. On a real Orange Pi 5 Plus the selector ran the whole A/B
  sequence cleanly, loaded 15,928,530 bytes of `/boot/Image` and the DTB, and then
  `booti` answered `Bad Linux ARM64 Image magic!`; `md.b 0x00400000 0x40` after a
  hand `ext4load` read `1f 8b 08 00 …` — gzip, deflate. `arch/arm64/Makefile` sets
  `KBUILD_IMAGE := $(boot)/Image.gz` and `scripts/package/builddeb` installs
  `$(make -s image_name)` as `/boot/vmlinuz-<REL>`, so on arm64 **every**
  `bindeb-pkg` kernel — `edge` AND `edge-test` — ships a COMPRESSED vmlinuz.
  Armbian's prebuilt package escaped it only because its framework builds rockchip64
  with `KERNEL_IMAGE_TYPE="Image"`. **The ambiguity this raised is resolved, and it
  is a per-board U-Boot fact, not a per-build artifact difference** — both boards'
  `edge` builds emit the same `Image.gz` (the Rock 5B+ build log says
  `GZIP arch/arm64/boot/Image.gz` in one line), but their staged
  `u-boot-config-target-1` files (both `26.5.1`, SHA-256-verified against todo 44's
  own component manifest) disagree: `rock-5b-plus` ships U-Boot **2026.04** with
  `CONFIG_GZIP=y` / `CONFIG_ZLIB=y` / `CONFIG_CMD_UNZIP=y`, while
  `orange-pi-5-plus` ships the Rockchip **2017.09** fork in which `CONFIG_GZIP`
  does not exist as a symbol at all (`CONFIG_CMD_UNZIP` is `not set`,
  `CONFIG_IMAGE_GZIP` is `not set`). Modern U-Boot's `booti_start()`
  (`cmd/booti.c`) sniffs the compression and runs `image_decomp()` before
  `booti_setup()`; 2017.09 predates that entirely — which is why the SAME kernel
  package booted a Rock 5B+ to userspace and hid this for a release, and why the
  Orange Pi console answers `unzip` with `Unknown command` and has no interactive
  workaround. Same lesson as `setexpr` and `loadaddr`, third instance: **never let
  an artifact contract rest on a board's U-Boot happening to cope.**
  `install_kernel_source_boot_artifacts` now reads the first bytes of
  `vmlinuz-<REL>` and, on gzip, `gzip -dc`s it into `/boot/Image` as a **REAL
  FILE** — a symlink to the still-compressed vmlinuz is the bug, not the fix. An
  already-raw Image keeps the vendor-parity symlink; any other recognised
  container (xz/zstd/bzip2/lz4/lzop/lzma) is FATAL and NAMED, because guessing
  there ships an unbootable slot on every board. It then asserts the magic
  `0x644d5241` (`"ARM\x64"`, little-endian) at **offset 56** of the 64-byte header
  (`Documentation/arm64/booting.rst` §4) on whatever it produced — a `gzip -dc`
  that SUCCEEDS on the wrong payload is still an unbootable slot, so the checked
  property is the resulting magic, never the exit status of the decompressor.
  `verify-boot-artifacts.sh` re-asserts the same magic at `[6b/9]` on the real
  emitted rootfs tar and names the compression it found, so the failure reads as a
  packaging fact rather than a bootloader mystery. The packaged `vmlinuz-<REL>` is
  left exactly as `dpkg` installed it; only `/boot/Image` is materialised, at the
  cost of one extra decompressed kernel in `/boot`. **Invisible to the PR gate**
  like every finding in this class — `DRY_RUN=1` never runs `[6b/9]` — and
  invisible to the previous `[6b/9]` too, which read `tar -tv` metadata only and
  so could see the symlink, its target and its size but never a byte of content.
  Guards: `tests/boot-artifacts.bats` (9 added cases). Full write-up:
  [`docs/kernel-build-from-source.md`](../kernel-build-from-source.md) §4c.
- **BOTH RK3588 boards COMPILED end to end AT THE `v7.1.7` BASE; both booted
  there. Both now also boot the exact released Trixie/v7.2 image.**
  A real (non-`DRY_RUN`) `./build <board> --variant edge` at that base produced
  `linux-image-7.1.7-ceralive-rk3588` (228 `rockchip/*.dtb`), passed all four
  `validate_built_kernel_deb` axes, installed the board DTB to
  `/boot/dtb/rockchip/`, installed all 15 first-party `.deb`s, cleared the `[7/9]`
  parity gate and emitted a flashable `.raw` + signed `.raucb` — proven on
  `rock-5b-plus` first, and on `orange-pi-5-plus` once the DTB-name override and
  the first-party staging key below were both fixed. A Rock 5B+ was then flashed
  with a `v7.1.7` edge image and booted `7.1.7-ceralive-rk3588`, which is what
  cleared the MPP KNOWN ISSUE below AT THAT BASE. Orange Pi 5 Plus subsequently
  booted its own v7.1.7 artifact. At `v7.2`, both boards now run the exact released
  Debian 13 image with cerastream 2026.8.6 and ceralive-device 2026.8.9. The final
  deterministic product lifecycle passed on both; its earlier product, Bluetooth,
  and HDMI-stimulus failures are retained as superseded history in
  `docs/kernel-build-from-source.md` §7.
- **A board fact that differs per variant is declared BY THE BOARD, in
  `variant_overrides:`.** The merge order is family → variant → board and the board
  wins last, so a variant can never restate a board fact — which is also why a
  variant could not fix the one thing that legitimately differs per variant AND per
  board: the DTB filename, which comes from whichever kernel tree built it.
  `orange-pi-5-plus.yaml` therefore carries
  `variant_overrides.edge.dtb_name: rk3588-orangepi-5-plus.dtb`. The override is
  applied AFTER
  the board merge — board-wins-last is strengthened, not weakened — is stripped
  before flattening whether or not a variant is selected (so the vendor path stays
  byte-identical, pinned by the same golden `.params` fixtures, now
  `production-baseline/*.params`), permits
  ONLY `dtb_name`, and is FATAL when it names a variant the family does not
  declare. `rock-5b-plus` needs none: mainline and vendor agree on its spelling.
  With this, a real `./build orange-pi-5-plus --variant edge` compiles and passes
  all four validation axes. Full write-up:
  [`docs/kernel-build-from-source.md`](../kernel-build-from-source.md) §8.
- **CORRECTION (2026-08-02) — the vendor BSP does NOT ship an `rk3588s-` spelling
  for the Orange Pi 5+, and never did.** The KEY FACT above previously read
  "mainline spells it without the `s`; the vendor BSP ships `rk3588s-`". That
  premise was wrong, and it was the board's DEFAULT `dtb_name` — the production,
  vendor-kernel path — that carried the bad value from the manifest's very first
  commit. `linux-dtb-vendor-rk35xx` 26.5.1 contains `rk3588-orangepi-5-plus.dtb`
  and NO `rk3588s-orangepi-5-plus.dtb`, and that holds for every version in the
  Armbian archive back to 24.5.1, so this is a manifest error rather than archive
  drift (and the BSP drift-guard, whose subject is the KERNEL package's
  version+hash, was correctly silent — nothing upstream changed). Armbian's own
  `config/boards/orangepi5-plus.conf` agrees: `BOOT_SOC="rk3588"`,
  `BOOT_FDT_FILE="rockchip/rk3588-orangepi-5-plus.dtb"`. The `rk3588s-` prefix
  belongs to the genuinely-RK3588S parts (OPi 5 / 5B / 5 Pro), which the same
  package ships separately — the "5 Plus (RK3588S)" board name is the trap. The
  production `dtb_name` is now `rk3588-orangepi-5-plus.dtb`; a real
  `./build orange-pi-5-plus` clears `[6b/9]` and emits `.raw` + `.raucb`. PR
  #84's `variant_overrides.edge.dtb_name` was and is correct — it is retained as
  an explicit per-tree assertion rather than deleted as redundant. **This class of
  defect is invisible to the PR gate**, which is `DRY_RUN=1` plan-only and never
  runs `[6b/9]`, so the static guards in `variant-contract.bats §26` pin both boards'
  resolved `DTB_NAME` on both kernel paths and forbid an `rk3588s-` prefix on
  either shipped RK3588 board.
- **The first-party staging key is `CERALIVE_BOARD` (the board manifest stem),
  NOT `BOARD_ID` — and the source-mount fallback is the ONLY live delivery
  route.** mkosi's CLI `--extra-tree …:/opt/ceralive-staging` does not reach the
  `app` subimage (the same subimage-isolation trap as `PassEnvironment=`), so on
  every board the 15 first-party `.deb`s are actually delivered by the fallback
  `stage_first_party_from_source_mount` in `app/mkosi.postinst.chroot`. It
  rebuilds the orchestrator's staging path from inside its chroot, so producer
  and consumer must agree on the key. They did not: the consumer read
  `${SRCDIR}/.staging/${BOARD_ID}/firstparty` while `orchestrate.sh` stages into
  `.staging/<board-manifest-stem>/`, and those coincide only on `rock-5b-plus`
  (`board_id: rock-5b-plus`). On `orange-pi-5-plus` (`board_id: orangepi5-plus`)
  the path did not exist, the function returned silently, ZERO first-party
  packages installed, and the build ran to `[7/9]` before failing with
  `first-party packages MISSING from rootfs` — board-specific, variant-independent
  and identical on the vendor path. **FIXED:** `orchestrate.sh` now exports the
  stem as `CERALIVE_BOARD` right where it computes the staging dir (`env_names`
  + `mkosi.conf` `PassEnvironment=`, per the subimage env-propagation contract
  below) and the consumer keys off that. The stem is used rather than `BOARD_ID`
  because it is unique by construction and is the same key `acquire_board_lock()`
  serialises on — keying a tree that gets `rm -rf`'d on the Armbian `BOARD=` value
  would let two manifests sharing a `board_id` clobber each other under different
  locks. `cache/${BOARD_ID}` is a DIFFERENT tree for a different purpose and is
  deliberately not aliased onto this. A miss now LOGS the probed path instead of
  returning silently. Guards: `package-contract.bats` §27 (7 tests, incl. the real shipped
  stager driven against every shipped manifest with its real `board_id`, and the
  inverse leg proving a `BOARD_ID`-keyed tree is NOT picked up).
- **The `DRY_RUN` PR gate cannot see this stage — so every fix needs a STATIC
  guard.** The first real build hit four independent, board-independent, fatal
  defects that a plan-only gate had passed for a whole release: `make kernelrelease`
  reading a stale `include/config/auto.conf` (fixed by an explicit `make syncconfig`
  after `olddefconfig` — `kernelrelease` is in the kernel's `no-sync-config-targets`,
  so it never syncs it itself); two missing cross build-deps in `Dockerfile.kernel`
  (`libdw-dev`, plus arm64-multiarch `libssl-dev:arm64` and `libc6-dev:arm64` —
  `install-extmod-build` rebuilds the headers package host tools with the CROSS gcc);
  a constant builder-image tag that made `ensure_kernel_builder_image`'s
  already-present short-circuit permanent (now content-addressed over the Dockerfile
  + `builder_image` pin); and a `deb_lists_path` that reported EVERY present path as
  absent because `grep -q` closed the pipe, `tar` died of `SIGPIPE`, and
  `set -o pipefail` turned that into failure. **An empty "DTBs actually present"
  list in that error means the listing is broken, not that the DTB is missing.**
- **The `edge` `.deb` is NOT byte-reproducible** — `git am` restamps committer dates,
  versions, rootfs file lists and `/boot/config-*`); archive bytes are not. This is
  precisely why `CONFIG_LOCALVERSION_AUTO=n` plus the exact `kernelrelease` assertion
  matter — without them the package NAME inherits that nondeterminism.
- **The builder APT CLOSURE is pinned to one Debian snapshot timestamp**
  (`20260925T000000Z`: `trixie`, `trixie-updates`, `trixie-security`, each source
  carrying its own `check-valid-until=no` — no global apt.conf bypass) in
  `ci/Dockerfile.kernel`, because those package
  versions are an INPUT: `kernel_input_fingerprint` hashes the image's
  `dpkg-query -W`. Without the pin, rebuilding the image after any Debian point
  release changed `builder_packages` -> `input_fingerprint` ->
  `kernel-artifact.json` -> `SHA256SUMS` while the compiled `.deb` stayed
  byte-identical, and `released.sh:50` would have refused to reuse a released
  kernel for a fingerprint that moved under an unchanged toolchain. The
  timestamp is a literal (not an ARG, so a build cannot override it) and the
  file's digest is frozen in `tests/fixtures/kernel-producer.sha256`;
  `variant-contract.bats` asserts the pin precedes `apt-get update`, that no
  `deb.debian.org` source survives, and that stripping the pin fails.
- **D3's KERNEL half is now answered, and its other half is untouched.** The
  shipped kernel is the mainline source-built track (`default_variant: edge`);
  `rauc_bootloader_adapter: custom` is unchanged and still locked. See
  `docs/kernel-currency-watch.md` and `docs/kernel-tracks.md`.

- **The three pinned fetches retry into ATTEMPT-PRIVATE dirs, and a PIN MISMATCH
  is never one of the retries.** `build-kernel.sh` performs three network fetches
  back to back (kernel source, patch series, kernel config); a blip on any of
  them used to abort a build that had already paid for the builder image, the
  container and a multi-minute checkout. All three now go through
  `fetch_pinned_tree`: up to 3 attempts, each wrapped in `timeout(1)` (1800s
  default — a git that has stopped making progress does not exit on its own),
  linear backoff. **The load-bearing half is that each attempt's directory is
  destroyed BEFORE the attempt, not merely after it fails** — a tree half-written
  by a killed clone makes attempt 2 fail deterministically with `destination path
  already exists` (or a stale `.git/index.lock` on the fetch shape), so one blip
  presents as a total outage and every manual re-run fails identically. The
  `HEAD == commit` assertion runs **after** the loop and fails immediately: a
  moved tag or a squash-merge-orphaned SHA is PERMANENT, and retrying it
  re-fetches the same wrong tree three times before reporting a *network*
  problem. Only a pin-verified tree is renamed into the path the build reads.
  Knobs: `CERALIVE_KERNEL_GIT_{ATTEMPTS,TIMEOUT,BACKOFF}`. The helper is defined
  host-side and **injected** into the container script with `declare -f`, so the
  shipped loop is the same text the tests drive against a stubbed `git`.
- **`make -j` is DERIVED from memory, not from `nproc`, and BOTH inputs are
  CGROUP-AWARE.** A kernel compile job peaks around 1-2 GiB RSS, so `-j$(nproc)`
  on a core-rich, memory-thin host does not build slowly — it gets OOM-killed deep
  inside `bindeb-pkg`, after every pin has already verified. The width is
  `min(cpus, memory budget / 2 GiB)`, floor 1, ceiling `cpus`, logged on every run
  with the constraint that bound it NAMED. Both inputs come from
  `lib/shared/resource-lib.sh` — see the KEY FACT below for the cgroup walk and
  the three ways to get it wrong. `CERALIVE_KERNEL_BUILD_JOBS` is now **CLAMPED to
  the memory-derived ceiling** rather than obeyed unconditionally;
  `CERALIVE_KERNEL_BUILD_JOBS_FORCE=1` is the explicit way to override upward, and
  a `FORCE` value that is neither `0` nor `1` is REFUSED rather than read as
  "off". `CERALIVE_RESOURCE_MEMINFO_FILE` (the same knob
  `ci/check-builder-resources.sh` uses) redirects the meminfo read. All of these
  are **invisible to the PR gate** like everything else in `[2b/9]` — it is
  `DRY_RUN=1` and never fetches or compiles. Guards:
  `tests/kernel-build-resilience.bats` (32 tests, mutation-verified: removing
  the pre-attempt `rm -rf`, folding the pin check into the retry condition,
  publishing before verifying, dropping the final-attempt cleanup, and dropping
  the memory ceiling each fail the suite) plus
  `tests/build-parallelism.test.sh` for the cgroup half. Write-up:
  [`docs/kernel-build-from-source.md`](../kernel-build-from-source.md) §3b.

Guards: `variant-contract.bats` §26 (67 tests) + `kernel-build-resilience.bats` (32 tests).

**Every parallelism knob is CGROUP-AWARE, and reading only the LEAF cgroup is the
way to get that wrong** [EXISTS]

`nproc` and `MemAvailable` describe the MACHINE. Every build this pipeline runs in
CI executes inside a cgroup that constrains it to a fraction of that machine, and
neither reader can see the constraint: `make -j$(nproc)` inside a 4-CPU container
on a 32-core host spawns 32 compilers that timeshare 4 CPUs, and — worse — a
memory-thin cgroup answers a generous `MemAvailable` (which reports the HOST's
reclaimable memory) right up to the moment its own limit is hit, at which point the
kernel OOM-kills the compile rather than reclaiming. That is the same "dead build,
half an hour in, after every pin has already verified" failure the memory ceiling
above exists for, arriving through a door it could not see.

`lib/shared/resource-lib.sh` is the ONE reader. It is standalone (sets no shell
options, sources nothing) like `log-lib.sh` and `target-release-lib.sh`, and three
consumers read it: `lib/kernel/builder.sh` (the `make -j` width),
`lib/build-all.sh` (the multi-board cap) and `lib/fetch-debs.sh` (`FETCH_JOBS`).

Four rules, each of which is a way to get this wrong that still passes a
one-level test:

- **WALK EVERY ANCESTOR, LEAF TO ROOT.** A cgroup v2 limit is inherited, so the
  effective limit is the MINIMUM over the whole chain. A leaf whose own `cpu.max`
  reads `max` is NOT unlimited when a parent slice caps it — reading the leaf and
  stopping reports the machine's cores and reintroduces the defect under a name
  that claims to have fixed it.
- **CPU is a minimum of quotas.** `cpu.max` is `<quota> <period>` in µs; the
  ceiling in whole CPUs is **ceil**(quota/period), and truncating silently
  under-builds every fractional-quota cgroup.
- **Memory headroom is computed PER ANCESTOR and only THEN minimised** — never by
  picking the smallest absolute `memory.max` first. What a build can allocate at
  level *i* is `memory.max_i − memory.current_i`, and a **higher**-limit parent
  that SIBLING processes have nearly exhausted has LESS room left than a
  lower-limit leaf that is empty. The committed fixture is exactly this shape
  (leaf 16 GiB/0 used, parent 64 GiB/58 used): the correct answer is 2 jobs and
  the smallest-limit-first version answers 7.
- **Every step saturates.** `memory.current` can legitimately exceed `memory.max`
  (the limit is enforced by reclaim/OOM, not by refusing the accounting), so an
  unguarded subtraction underflows to a gigantic value in precisely the state that
  must answer "one job".

Two further properties are load-bearing and easy to remove by accident:

- **The result channel is the `RESOURCE_*` GLOBALS, not stdout.** A derivation has
  to report the number AND which constraint produced it, and `x="$(fn)"` runs `fn`
  in a subshell that discards every explanatory variable it set. Do not "clean
  this up" back into command substitution — the log line then loses the basis and
  the operator is back to an unexplained `-j`.
- **A namespaced container mount is the normal case, not an edge case.** Inside a
  container `/proc/self/cgroup` still reports the HOST-relative path while the
  mount exposes the leaf AT the mount root, so `<root><rel>` does not exist. That
  means "the mount IS the leaf", not "there is no cgroup"; falling through to the
  root is what keeps the walk working in the containerized build, which is the
  case that matters most. A v1-only host (no `0::` line) correctly reads as "no v2
  hierarchy" rather than being guessed at from a v1 controller path.

**Absence is unlimited, and that is the fail-safe direction.** No cgroup v2
hierarchy, a v1-only host and an unconstrained cgroup all resolve to "no limit
found", so the answer collapses to exactly the pre-cgroup one and an unconfigured
host sees **no behaviour change at all** — pinned by its own test legs. Every read
is fixture-overridable: `CERALIVE_RESOURCE_MEMINFO_FILE`,
`CERALIVE_RESOURCE_CGROUP_ROOT`, `CERALIVE_RESOURCE_CGROUP_PROC_FILE`, and
`CERALIVE_RESOURCE_MEM_SAFETY_MARGIN_KIB` (default 256 MiB).

**The safety margin applies to the CGROUP headroom only, never to
`MemAvailable`.** `MemAvailable` is already a conservative kernel ESTIMATE of what
can be handed out without swapping; `memory.max − memory.current` is a HARD WALL
whose far side is an OOM kill, and the build is never the only thing in its cgroup.
Applying the margin to both would change the answer on an unconstrained host, which
this library must not do.

**The two other consumers keep their existing defaults.** `lib/build-all.sh`'s cap
is still `min(nproc, 4)` when nothing is set — deliberately NOT cgroup-adaptive,
because the cap of 4 already bounds a many-core host far below anything a cgroup
would, and a zero-configuration `build --all` must produce the number it always
did. `CERALIVE_BUILD_BOARD_JOBS` is the explicit raise knob: validated FATALLY (a
typo that quietly resolved to 4 would be indistinguishable from it working) and
clamped to what memory can feed at 4 GiB per concurrent board. The pre-existing
`JOBS` knob keeps absolute precedence and its exact prior semantics.
`FETCH_JOBS` moved from a flat `4` to `min(cpus, 8)` — a verified fetch is IO-bound
and wants more width than a compile, but an unbounded fan-out just gets
rate-limited. This is the ONE default that changes on an unconfigured host.

Guard: `tests/build-parallelism.test.sh` (53 assertions, `default-shell`) — the
chain walk and its namespaced/v1 fallbacks, the three required fixtures above, the
unconstrained-host no-change legs, the clamp and its `FORCE` escape, and the board
and fetch knobs, each driven against the REAL shipped entry point rather than a
transcription of it.

**The `edge` config is ROCKCHIP-ONLY, and two closure manifests keep it that
way** [EXISTS]

**Forbidding a driver does not disable it.** PR #150 removed the fragment's
`CONFIG_VIDEO_ROCKCHIP_RGA=m` override but left arm64 `defconfig`'s own `=m`
intact. At v7.2 the driver's prompted tristate has no Kconfig default; its
`V4L_MEM2MEM_DRIVERS`, `VIDEO_DEV`, and `ARCH_ROCKCHIP` dependencies remain on.
The fragment now explicitly declares `# CONFIG_VIDEO_ROCKCHIP_RGA is not set`
beside `CONFIG_ROCKCHIP_MULTI_RGA=m`, with the forbidden entry unchanged.
`tests/kernel-config-fragment.bats` requires that disable directive, not merely
the absence of an enable line. The builder's positional survival check does
not read the closure manifests: use the full resolved-config invocation in
[`docs/kernel-build-from-source.md`](../kernel-build-from-source.md) §6b
before accepting a candidate. No driver or device-tree change is implied.

arm64 `defconfig` is a MULTI-PLATFORM config: at the `v7.2` pin it enables all
**56** SoC platforms `arch/arm64/Kconfig.platforms` offers (55 at `v7.1.7`, before
`ARCH_ASPEED` gained its prompt), and each one drags in its own clock, pinctrl,
PHY, DMA, thermal, mailbox and media drivers. `rk3588-edge.fragment` now disables
every one of them except `CONFIG_ARCH_ROCKCHIP` — **55** `# CONFIG_ARCH_* is not
set` rows, matched one-for-one by 55 `CONFIG_ARCH_*` rows in
`forbidden-symbols.list`. The module-count effect was measured once, against a
real resolved `.config` at the **`v7.1.7`** base (that base + the then-pinned
patch series + defconfig + the fragment + `olddefconfig`): **1416 modules before,
793 after**, and all 624 dropped modules were reviewed individually — every one is
a foreign-platform driver or a select-only helper of one (Qualcomm
clock/LPASS/QDSP6, Apple SMC, Broadcom VC4/V3D, i.MX, Tegra, Renesas, MediaTek,
TI, Xilinx…). Zero Rockchip drivers are dropped. Those counts are a historical
measurement and have not been re-taken at `v7.2`; what HAS been re-run there is
the survival + forbidden + required gate against the v7.2 resolved `.config`
(178/178 declared symbols survived, 0 forbidden violations, at the `cb491dc16fc1`
patch pin).

Three things to know before touching it:

- **The disabled list is ENUMERATED from `Kconfig.platforms`, and enumerating it
  is MANDATORY on every base bump.** This list used to claim that a platform
  upstream adds later is simply absent from the fragment rather than silently
  re-enabled. `ARCH_ASPEED` retired that claim at the `v7.2` bump: upstream added
  its prompt to `arch/arm64/Kconfig.platforms` **and** set it `=y` in arm64
  defconfig in the SAME release, so absence from the list left defconfig's own
  `=y` standing. The failure mode of a stale list is therefore a **missing row**,
  which a diff of the existing rows can never find. Re-enumerate the platform
  block from `Kconfig.platforms` at every base bump.
- **`CONFIG_ARCH_REALTEK` is NOT the Wi-Fi adapter.** It is Realtek's RTD12xx SoC
  platform. The Rock 5B+ RTL8852BE is `CONFIG_RTW89_8852BE`, which the required
  manifest pins as PRESENT. Disabling the platform does not touch Wi-Fi and
  re-enabling it would not fix a Wi-Fi problem.
- **The per-SoC leaves** (`ARCH_TEGRA_*_SOC`, `ARCH_R8A*`/`R9A*`, …) live inside
  their parent's `if` block and need no entry — the same select/leaf rule as
  `RTW89_CORE` and `NF_TABLES_IPV4`.

`manifests/kernel/required-symbols.list` (216 symbols) and
`manifests/kernel/forbidden-symbols.list` (97) are the contract, and they are
NOT a duplicate of the fragment. The fragment declares what CeraLive ADDS to
defconfig; the manifests declare what the finished kernel must CARRY, including
everything defconfig is expected to supply on its own. Only the second claim
survives a fragment that turns 55 platforms off — a driver defconfig used to
provide can stop being visible, and the fragment gate cannot notice because the
fragment never named it.

Every required entry is a dependency closure WITH ITS `menuconfig` PARENT, across
MMC, PCIe, USB, Wi-Fi/BT, DRM, audio, rkvenc/HDMI-RX, dma-heaps, IOMMU,
thermal/fan, LEDs and nftables — because four capabilities have already shipped
broken here for exactly the missing-parent reason (`RTW89`, `DMABUF_HEAPS`,
`TYPEC_FUSB302`, `NF_TABLES`), and a fifth (`IP_MULTIPLE_TABLES`, whose parent
`IP_ADVANCED_ROUTER` was undeclared) was caught by this gate at the `v7.2` bump
before it ever shipped. Two entry forms: `CONFIG_X=<value>` is exact, a
bare `CONFIG_X` means "set to anything" and is used for a parent whose own y/m
value is defconfig's business but whose PRESENCE keeps its leaves visible. A bare
parent is deliberately not pinned to a value, so an upstream y->m change does not
fail the build for a difference the device cannot observe.

**IPv6 policy routing is also required on production `edge` (2026-09-27 fix).**
The boot-time CeraUI update-route sweep inventories `ip -4 rule show` AND
`ip -6 rule show`; the latter returned exit 255 on a real Rock 5B+ with
`CONFIG_IPV6=y` but `# CONFIG_IPV6_MULTIPLE_TABLES is not set`, leaving the
one-shot sweep incomplete and transport-pinned OS operations blocked for that
backend lifetime. At pinned `v7.2` commit `8d3ae59288f1`,
`net/ipv6/Kconfig:6-19,237-241` puts `IPV6_MULTIPLE_TABLES` under `if IPV6`,
with no additional `depends on`, and selects `FIB_RULES`. Therefore the fragment
declares only `CONFIG_IPV6_MULTIPLE_TABLES=y` beside the existing IPv4 lines;
`required-symbols.list` independently gates that resolved value. Candidate build
and bench results are recorded in the dated update-system decisions log.

The forbidden manifest holds four classes: the 55 foreign platforms, the
test/debug symbols production `edge` must resolve OFF (the island's
`CONFIG_ROCKCHIP_MPP_CERALIVE_TEST` seam plus KASAN/lockdep/KUnit/KMEMLEAK — those
belong to the opt-in `edge-test` variant), the island's thirteen NON-COMPILED MPP
clients (the MNH-23 gate: exactly `RKVENC2`, `RKVDEC2` and `JPGDEC` are compiled
and every other client is source-only behind `depends on BROKEN`, so these rows
make a lifted `BROKEN` fail HERE rather than only in the island's own review), and
`CONFIG_NFT_COUNTER`, which does not exist at this pin. Entries are
BARE symbol names; `CONFIG_X=<value>` is refused as a usage error rather than
reinterpreted, because "this value is banned, another is fine" is a weaker claim
than the manifest makes.

`lib/verify-kernel-config.sh` grew the option form these need —
`--config` / `--declared` / `--allow-absent` / `--required` / `--forbidden` —
while the POSITIONAL in-builder invocation is unchanged and still what
`build-kernel.sh` uses. Both spellings are the same checker, and the suite proves
they agree on a pass and on a failure. Non-vacuity: the same forbidden list
applied to the PRE-trim config reports 50 violations. Guards:
`tests/kernel-config-fragment.bats` (41 tests).

**Board-only device trees in the installed rootfs — BOTH locations, on BOTH
kernel paths** [EXISTS]

`make bindeb-pkg` ships every in-tree arm64 DTB inside the linux-image deb (228
`rockchip/*.dtb` on edge) and Armbian's `linux-dtb-vendor-rk35xx` does the same
for the vendor path, while a board boots exactly ONE: `boot.scr.cmd` and
`recovery.scr.cmd` load `/boot/dtb/rockchip/${fdtfile}` and nothing else. There
is no overlay load anywhere in the CeraLive boot path.

`prune_dtb_dir` in `mkosi/runtime/ceralive-kernel-boot-staging.sh` reduces a directory to the board DTB
plus an explicit overlay allowlist; `install_kernel_source_dtbs` applies it to
BOTH the package-payload directory and the `/boot` copy. Measured on a real edge
build: 34,646,582 B -> 213,660 B per rootfs, i.e. **34,432,922 B saved**, doubled
in a factory `.raw` because the kernel rides inside a RAUC slot.

`prune_vendor_dtbs`, the sibling that applied the same trim to a PREBUILT Armbian
kernel/DTB package pair, is RETIRED with the vendor kernel track (recoverable at
the annotated tag `vendor-kernel-final`). Its cases went with it; every property
they pinned that is still reachable is pinned by the `prune_dtb_dir` primitive
and the source-built section of `tests/dtb-prune-contract.bats`, which drive the
same primitive on the path that still exists.

- **Both locations, not one.** The package-payload directory stays in the rootfs
  after installation, so trimming only `/boot` would leave the full set shipping.
- **The retired PREBUILT path honoured that rule for `/boot` only, for three
  releases**, and the lesson is why the rule is stated so loudly here. That BSP
  shipped the blob set TWICE and the two packages disagreed about where: the DTB
  package put 813 files under `/boot/dtb-<REL>/rockchip/` while the kernel package
  carried its own 813 under `/usr/lib/linux-image-<REL>/rockchip/`. The prune
  searched `${root}/boot` alone, so the build log truthfully read
  `vendor DTB payload: kept 1 device-tree file(s) … removed 810` while
  **814 files / 91,117,943 B** sat untouched in the package payload — in both
  slots of every image and inside every bundle. The log line reporting a
  successful prune is exactly what made this invisible; read it as "the copy it
  looked at", not "the image".
- **Neither directory is fatal in the same way.** A board DTB missing under
  `/boot` is an unbootable slot and stays FATAL; a kernel package that ships no
  device trees of its own is a legitimate packaging shape, so an absent payload
  directory logs and continues. `-mindepth 2` on the `/boot` search is
  load-bearing for a different reason: a bare DTB at the root of `/boot` would
  otherwise nominate the directory holding `vmlinuz`, the initrd and `boot.scr`
  as a prune target.
- **Verify BEFORE deleting, and again after.** A prune that removes first and
  finds the board DTB missing second has already produced an unbootable slot, and
  that failure surfaces at the far end of a flash cycle.
- **Both vendor directories are DISCOVERED, never composed from a release
  string.** `/boot/dtb-<REL>` and `/usr/lib/linux-image-<REL>` are both named by
  the Armbian packages, not by anything this repo resolves, so a hardcoded path
  would silently no-op on the next version bump. `find` does not descend the
  `/boot/dtb` symlink, so the real directory is pruned once and the symlink keeps
  resolving.
- **`armbian_overlays` is NOT the keep-list.** The board schema documents it as
  inert, unconsumed provenance metadata; using it would fail the existence check
  for blobs that were never in any kernel tree. The real knob is
  `CERALIVE_DTB_KEEP_OVERLAYS`, empty on both shipped boards and on the
  `env_names` <-> `PassEnvironment=` lockstep.
- **The source `.deb` is untouched.** Nothing is repacked; the suite pins the
  staged package's member listing AND its sha256 as unchanged across a real
  prune.
- **Persistence is the EXISTING kernel freeze.** The DTB package is in
  `DTB_PACKAGES`, so `freeze_boot_packages` already holds and pins it, and the
  boot BSP has no apt origin on the device to reinstall FROM. No second hold, no
  dpkg path-exclude. The suite proves the prune is deliberately NOT
  self-defending — re-unpacking the package DOES restore every blob — so the
  argument rests on the freeze rather than on the prune.

Guards: `tests/dtb-prune-contract.bats` (14 tests, with 0 active `vendor`-tagged
cases; the vendor cases were removed with the retired track).

**Firmware is pruned only where an installed-module sweep proves no consumer**
[EXISTS]

`mkosi/customize/firmware-sweep.sh::firmware_sweep <root>` reads the resolver's
`FIRMWARE_SWEEP_PREFIXES`, `FIRMWARE_SWEEP_FILES` and `FIRMWARE_PRESERVED_ROOTS`.
Its `firmware_sweep_module_refs` reads `modinfo -F firmware` on every installed
module and the NUL-separated `firmware=` entries in `modules.builtin.modinfo`.
That is a second reader on purpose: the device stager's copy is a hashed kernel
build input, so changing it under the released package version fails the
immutable candidate-identity gate; the next kernel revision bump owns the move.
The scan is all-or-nothing: both `find` walks must complete, every discovered
module must answer `modinfo`, and every built-in metadata file must be read.
`modules.builtin.modinfo` is parsed as the kernel emits it — NUL-terminated
`<module>.<key>=<value>` records from the vmlinux `.modinfo` section, ending in
one NUL. Truncated or malformed records, and a driver listed in
`modules.builtin` without a matching record, void the proof; non-firmware
records such as `license` are normal. Any failure leaves the consumer set
unprovable, prints the warning and removes NOTHING. An explicit empty
`modules.builtin` is a valid empty inventory; an orphan empty metadata file is
absence of proof.
A kept candidate names its driver and reference;
nested candidates such as `intel/ipu` are checked independently of their parent.
Preserved candidates fail before any deletion. Bluetooth candidate and retained
object assertions still surround the sweep.

The call remains after the platform firmware-package install. The function has
no architecture gate: an empty prefix list logs `no sweep candidates for this
family` before inspecting the root and leaves all files intact. **x86 bring-up
must install its firmware in this platform layer and call `firmware_sweep` after
that install.** Today's non-arm64 pass-through is unchanged; no x86 image is
qualified by the synthetic i915 consumer test.

The device stager's `firmware-refs` output is unchanged: sorted, deduplicated
paths from the installed modules of the selected release.

- **`brcm/`, `rtl_bt/`, `rtw88/`, `rtw89/` and `rockchip/` are never candidates** —
  they carry the two boards' own Wi-Fi, Bluetooth and SoC blobs. `mediatek/` and
  `iwlwifi` are preserved for a different reason: no dual-board module/firmware
  inventory exists yet to judge them.
- **`iwlwifi` is NOT a directory.** It is ~50 top-level `iwlwifi-*.ucode` files
  (17,427,620 B) at the firmware root, so a directory-shaped prune would no-op on
  it. `mediatek/` is 8,452,632 B. Together 26.1% of the 99,179,459 B firmware
  tree. Both have REAL consumers in the edge module set (55 and 15 references),
  so neither is prunable on this evidence — whether those drivers should be built
  at all is a config question and a dual-board question, and stays out of scope.
- **A static source grep cannot answer this.** `MODULE_FIRMWARE()` names are
  frequently macro-composed: a literal grep of the v7.1.7 tree finds ZERO
  `iwlwifi`/`mediatek`/`mt76`/`rtw89` firmware strings while those drivers
  demonstrably request firmware. Only `modinfo` against BUILT modules is truthful.
- **The sweep already overturned the obvious answer, on real data.** Against a
  REAL 928-module edge build (`modinfo -F firmware` over every `.ko`, 788
  distinct references), `nvidia/` has **519 references — all from `nouveau.ko`**,
  the mainline open-source NVIDIA GPU driver, which is a PCI driver and so
  survives the Rockchip-only platform trim untouched. Deleting `nvidia/` by NAME
  would have removed firmware a built, installed module can request. Four of the
  SIX PRE-EXISTING candidates are in the same position — `intel/` (btintel),
  `ath10k/`, `ath11k/`, `ath12k/` — so the old unconditional `rm -rf` was already
  deleting referenced families and was only accidentally harmless, because
  `armbian-firmware` does not ship those directories at the pinned version. All
  five are now KEPT with the blocking reference named. Only `qcom/`, `updates/`,
  `microchip/`, `tegra/`, `renesas/` and `r8a779x_usb3_rom.mem` have zero
  consumers.
- **CORRECTION (2026-08-13) — it had never run at all, and it now saves 331 MB.**
  The claim this bullet used to make ("saves 0 bytes at the current pin, on
  purpose — `armbian-firmware` is already the trimmed variant and ships none of
  the new candidates") was never measured against a real build, and both halves
  are false at `armbian-firmware 26.8.1`. `platform/mkosi.postinst` is a
  NON-chroot script, so it resolves `modinfo` from the **builder image** — and
  `ci/Dockerfile` did not install `kmod`. Every real build log therefore carried
  `WARNING: modinfo is unavailable — cannot prove a firmware family has no
  consumer, so NOTHING is pruned` and the sweep authorised zero deletions from
  the day it landed. The fail-safe worked exactly as designed; what was missing
  was the capability it depends on. `kmod` is now in the builder image and its
  presence is asserted in the same `RUN` block as the mkosi/pefile pin checks.
  Run for real against the `rock-5b-plus` vendor rootfs the sweep prunes
  `qcom/` (309,034,126 B), `ath12k/` (16,290,021 B) and `updates/`
  (6,405,446 B) — **331,729,593 B** — while correctly KEEPING `intel/`
  (`intel/ibt-11-5.ddc`), `ath10k/` (`ath10k/QCA6174/hw2.1/board-2.bin`) and
  `ath11k/` (`ath11k/QCA6390/hw2.0/amss.bin`), each with its blocking reference
  named. `updates/` is safe to lose because it is the loader's override
  directory and every file it carries (`regulatory.db`, `regulatory.db.p7s`, the
  ath11k WCN6855 hw2.0 board file) has a base counterpart the search then
  resolves — `wireless-regdb` supplies `regulatory.db` through
  update-alternatives, which is why that package is an explicit `shared.list`
  entry. **`modinfo` is arch-agnostic** (it parses ELF), so the x86_64 builder
  reads the arm64 `.ko` set correctly; do NOT "fix" a future failure here by
  adding `kmod` to the device package set.
- **Two failure modes are closed.** Batching through `xargs modinfo` made ONE
  unparseable `.ko` abort the whole postinstall under `set -e`; swallowing every
  failure is worse, because an empty consumer set authorises deleting everything.
  The sweep tolerates an individual failure, returns non-zero when NOTHING
  parsed, and the caller then declines and says so. Same direction when `modinfo`
  is missing entirely: no proof, no deletion.
- **Nothing is removed as a PACKAGE by this firmware prune.** The independent
  Todo-48 AP drill removes `hostapd` from the future image package list, not here.

Guards: `tests/firmware-prune.test.sh` and
`tests/full-firmware-bluetooth-closure.test.sh`. The firmware suite also pins builder
`modinfo` provisioning and rejects a scratch postinst with the sweep moved
before the firmware install.

**A Kconfig fragment SYMBOL is not a Kconfig fragment RESULT — `merge_config.sh -m`
will not tell you the difference** [EXISTS]

`scripts/kconfig/merge_config.sh -m` merges TEXT and reports only symbols the
fragment REDEFINES. It says nothing about a symbol the following
`make olddefconfig` DROPS for an unmet visibility condition — and `-m` is exactly
the flag that skips merge_config's own post-merge validation pass. So a fragment
line can vanish in total silence: the build succeeds, `validate_built_kernel_deb`
passes all four axes, `/boot` is complete, the image boots, and the driver is
simply not there.

Confirmed on a live Rock 5B+ running the `edge` 7.1.5 kernel: the RTL8852BE WiFi
enumerated at PCI level (`0x10ec`/`0xb852`, class `0x028000`) with **no driver
bound, no `wl*` interface, and zero `rtw89*` modules under
`/lib/modules/7.1.5-ceralive-rk3588`** — while `/lib/firmware/rtw89/rtw8852b_fw.bin`
(from `armbian-firmware`) was present and `cfg80211` was loaded. `/proc/config.gz`
read `# CONFIG_RTW89 is not set`. The fragment DID name the adapter
(`CONFIG_RTW89_8852BE=m`) but not the `menuconfig RTW89` that gates the family —
a tristate, `depends on MAC80211`, defaulting off — so the leaf was invisible and
discarded. Three releases of build logs said nothing.

`lib/verify-kernel-config.sh` closes it, running **inside the builder container
right after `make syncconfig` and before `bindeb-pkg`** (mounted read-only at
`/in/verify-kernel-config.sh`), asserting every declared symbol against the
RESOLVED `.config`: `=y`/`=m`/`="str"` must match verbatim, `=n` and
`# … is not set` must resolve to not-set (absent counts). Value matching is EXACT
on purpose, and that is what caught the second instance nobody was looking for —
`CONFIG_TYPEC_FUSB302=y` had been resolving to `=m` for three releases because
FUSB302 carries `depends on DRM || DRM=n` and arm64 defconfig builds DRM as a
module. The board proved `=m` is fine (`/sys/class/typec/port0` exists,
`port_type` reads `[dual] source sink`, `fusb302` in `lsmod`) because udev
auto-loads it off the OF modalias and the Type-C role policy is driven by udev
`add` events rather than by a fixed boot-time settle — so the fragment now
declares the honest `=m`. **Do NOT
"fix" that one by setting `CONFIG_DRM=y`.**

When the gate fires, do NOT silence it by deleting the line: read the symbol's
Kconfig entry, find the `menuconfig` block it sits inside and its `depends on`,
and declare those too. A `select`ed helper (`RTW89_CORE`/`RTW89_PCI`/`RTW89_8852B`)
needs no entry; a `menuconfig` parent always does. Guards:
`tests/kernel-config-fragment.bats` (26 tests, incl. a red/green pair driving
the REAL fragment against a reproduction of the broken 7.1.5 answer). Full
write-up: `docs/kernel-build-from-source.md` §6b.

**A `.link` `Path=` captured on the vendor BSP does NOT match on mainline — the
platform-device name moves, and the rename silently stops** [EXISTS]

`install_interface_naming()` wrote `Path=` with the board manifest's ID_PATH
verbatim. An ID_PATH for a PCIe NIC is
`platform-<controller>-pci-<domain:bus:device.function>`, and `<controller>` is
the **platform device** name, which Linux derives from the **first `reg` entry**
of the DT node. The vendor BSP DTS lists the APB window first (`fe190000.pcie`);
mainline lists the ECAM window first (`a41000000.pcie`). Same silicon, same slot,
different name — so the manifest values, captured on a vendor board, matched
NOTHING on the `edge` kernel. Confirmed live on a Rock 5B+ running 7.1.5: the
`.link` files were present and correct, and yet

```
ID_PATH=platform-a41000000.pcie-pci-0004:41:00.0   # manifest says fe190000
udevadm test-builtin net_setup_link /sys/class/net/enP4p65s0
  -> ID_NET_LINK_FILE=/usr/lib/systemd/network/99-default.link   # ours never matched
ip -o link show -> lo, enP4p65s0                   # never became eth0
```

Historically, when SRTLA used name globs, the wired uplink also dropped out of
bonding. That routing is [retired](known-issues-deferred.md). `systemd.link(5)` `Path=`
takes a **whitespace-separated list of globs**, so `link_path_match()` now emits
the literal manifest value AND a controller-agnostic
`platform-*.<devtype>-pci-<bdf>` glob. The PCI domain:bus:device.function is the
part that is stable across kernels (it comes from `linux,pci-domain` and physical
topology, not node naming), and two controllers cannot host the same PCI domain,
so the glob cannot over-match. A non-PCI ID_PATH (an onboard MAC such as
`platform-fe1c0000.ethernet`) is emitted verbatim. **Do NOT "fix" a future
mismatch by rewriting the manifest to the mainline spelling** — that just breaks
the vendor path instead. Guard:
`tests/interface-naming-path-match.test.sh` (static contract + the real
function driven against BOTH kernels' real ID_PATHs, with over-match legs).

### Wi-Fi interface names: what the image guarantees and who reads them [EXISTS]

The image ships no rule that assigns a Wi-Fi name. The former PCIe slot rule
could rename non-Wi-Fi hardware fitted in that slot, and the generic `Type=wlan`
fallback made multiple radios race for `wlan0`. Under `/etc/systemd/network`,
parity checks `.link` files and their drop-ins against the board's Ethernet
rules and the existing USB73 override; this is not a check of unrelated network files.

Stock policy can retain a kernel name such as `wlan<N>`, use a path or slot name
for PCIe radios (for example `wlp…` or `wlP…`), or use `wlx<mac>` on USB if the
stock USB rule has a MAC name. Layout or systemd naming-scheme changes can change
these names. Stock `99-default.link` starts with `keep`, and our unchanged
`73-usb-net-by-mac.link.d/10-ceralive-keep.conf` sets `NamePolicy=keep mac`
without changing the USB matches. Both keep userspace names such as `clap-*`.
USB Ethernet and ECM/RNDIS modem behavior is unchanged: USB73 keeps an already
assigned name, including `uplink0`, `modem0` or `rndis0`, and can choose a
MAC-based name on first naming.

Same-MAC USB radios can still collide; multiple netdevs on one PCIe device
can share a stock path name. The second netdev may remain unmanaged.
`net.ifnames=0` is outside the contract. Booting an older slot restores that
slot's old naming rule, and thus can restore the old names.

In the combined naming and provisioning change, setup chooses a managed,
hotspot-capable radio by evidence, not its name. CeraUI classifies by kernel
evidence; its [Wi-Fi identity contract](https://github.com/CERALIVE/CeraUI/blob/main/apps/backend/docs/agents/wifi-adapter-identity-is-the-permanent-mac.md)
defines radio identity and display labels. The naming fixtures cover the source
contract, including replays and absence of both old rules; the actual names
and coldplug results still require candidate qualification on both boards.

**The SoC HDMI-RX driver is named `rk_hdmirx` on the vendor BSP and
`snps_hdmirx` on mainline — and the symlink rule only ever shipped in DEAD
CODE** [EXISTS]

Two independent defects stacked on the `/dev/hdmi-in` symlink, both confirmed on
a live Rock 5B+ running 7.1.5 (neither symlink existed on the board):

1. **Wrong writer.** The rule lived only in `mkosi/customize/udev.sh`, but
   `./build` runs `mkosi.images/runtime/mkosi.postinst.chroot` — `run-all.sh`'s
   RUNTIME modules are NOT executed by it (only `run-all.sh base`, a fact this
   repo already records in `tests/apt-preferences-baked.test.sh`). The shipped
   `99-ceralive-hardware.rules` was the postinst twin, which had no symlink rule
   at all. The rule is now in the live writer too.
2. **Wrong driver name.** Mainline ships the upstream Synopsys DesignWare HDMI-RX
   driver, whose platform driver name is `snps_hdmirx` (module `synopsys_hdmirx`;
   DT compatible `snps,dw-hdmi-rx` + `rockchip,rk3588-hdmirx-ctrler`), so an
   `rk_hdmirx`-only `DRIVERS==` match produces nothing on an edge image. Both
   spellings are now matched: `DRIVERS=="rk_hdmirx|snps_hdmirx"`.

`snps_hdmirx` is the CORRECT upstream name, not a bug in itself — but it also
leaks into the CeraUI source list as the row's `displayName`, because CeraUI's
`onboard-display-names.ts` friendly-name map only knows the vendor spellings.
That half is a CeraUI change, not a pipeline one. Guards: `postinst-wiring.bats`
"hdmi-in: …" × 3 (driver-keyed rule, present in the LIVE writer, both names).

**HDMI-RX audio needs BOTH patch `0005` and patch `0006` — `0005` alone gives a
bound codec and NO ALSA card** [EXISTS]

Same shape as the `DMABUF_HEAPS` finding below: the driver half was fine and
proved nothing. Upstream `0005` makes `snps_hdmirx` register an ASoC
`hdmi-audio-codec` child, and on an edge board that device is **bound** with no
cable attached — `/sys/devices/platform/fdee0000.hdmi_receiver/hdmi-audio-codec.7.auto`.
It is also the entire story: `0005` touches no device tree, and ALSA does not
create a card for a bare codec, so `/proc/asound/cards` showed only `usbaudio`,
`rk3588es8316`, `hdmi0` and `hdmi1` — and the last two are the HDMI
**transmitters**, not the receiver. HDMI-IN embedded audio was uncapturable, with
nothing anywhere reporting an error.

Three DT facts were missing, now supplied by `0006`
(`CERALIVE/rk3588-kernel-patches@9c1cb385098d`, PR #2): `#sound-dai-cells` on
`hdmi_receiver`, an `hdmirx-sound` `simple-audio-card`, and `&hdmirx_sound` +
`&i2s7_8ch` (the capture-only I2S the receiver feeds) enabled per board. The
pipeline authors **no** device tree, so the fix was correctly a patches-repo
change plus this pin bump — but the *diagnosis* belongs here, because the symptom
is a pipeline-shaped one ("the image has no HDMI-IN audio").

Two traps worth naming:

- `hdmi0`/`hdmi1` in `/proc/asound/cards` look like they might be the HDMI input
  miscounted. They are not. They are `simple-card` nodes for the SoC's two HDMI
  **outputs**, and a correct fix adds a **fifth** card, it does not repair those.
- The obvious suspect — `armbian/linux-rockchip` `78c67d98f221`, which zeroes
  `capture.channels_min/max` for every `hdmi-audio-codec` with no TX/RX
  discrimination — is **vendor-BSP only**. Mainline (`v7.1.7` when this was
  written, `v7.2` at the current pin) carries the
  upstream `no_i2s_capture` / `no_spdif_capture` pdata flags and only clears a
  direction when the registering driver asks. A parked branch in this repo
  (`fix/hdmi-rx-audio-capture-kernel-patch`, tip `5a51e2f`, deleted after todo 8)
  backported that vendor fix; it was correct for the retired vendor BSP and
  **does not apply to the edge kernel at all**. Do not resurrect it for `edge`.

**MPP hardware encode needs `CONFIG_DMABUF_HEAPS` — without it `/dev/dma_heap`
does not exist and `mpph264enc` produces ZERO bytes** [EXISTS]

Third instance of the `menuconfig`-parent class that `CONFIG_RTW89` opened.
`DMABUF_HEAPS` is a `menuconfig bool` defaulting OFF, so arm64 defconfig never
enables it and the fragment never named it. Rockchip MPP userspace
(`librockchip_mpp`, which backs `mpph264enc`/`mpph265enc`) allocates every frame
and stream buffer through its `dma_heap` allocator, which opens
`/dev/dma_heap/<name>` — a directory that simply did not exist. A real functional
test on the board (not an element-presence check) confirmed it:

```
gst-launch-1.0 videotestsrc ! mpph264enc ! filesink   ->  0 bytes, stream error
zcat /proc/config.gz | grep DMABUF_HEAPS  ->  # CONFIG_DMABUF_HEAPS is not set
ls /dev/dma_heap                          ->  No such file or directory
```

The kernel driver half was fine — the CeraLive patch series' `rkvenc` driver was
built and bound to `fdbd0000/fdbe0000.rkvenc-core` + `rkvenc-ccu` + `mpp-srv`,
with `/dev/mpp_service` present. The image also already CONTRADICTED itself:
`rockchip-multimedia-config`'s shipped `99-rk-device-permissions.rules` matches
`KERNEL=="system-dma32"`/`"system-uncached"`/`"system-uncached-dma32"` and runs
`chmod a+rw /dev/dma_heap`. The fragment now declares `CONFIG_DMABUF_HEAPS=y` +
`_SYSTEM=y` + `_CMA=y` (`DMA_CMA` was already `=y`).

**HONEST LIMIT — necessary, PROVEN not sufficient, and now COMPLETED by a fourth
symbol.** The heap names MPP asks for are ROCKCHIP-BSP heaps; stock mainline
registers only `system` and the CMA heaps, and MPP does **not** fall back to
`system` — it fails the allocation and the element never registers. That is why
the fragment also declares `CONFIG_DMABUF_HEAPS_SYSTEM_UNCACHED=y`, the symbol
patch `0009` of the series adds for a mainline `system-uncached` heap. See the
resolved KNOWN ISSUE immediately below. A second, harder gap sits behind it: `librga` wants
the vendor `/dev/rga` char device, and mainline exposes RGA only as a V4L2 M2M
node (`rockchip-rga` → `/dev/video1`). Full analysis:
`.omo/evidence/device-platform-wave4/task-hardware-audit-followup.md` §5.

**MPP hardware video encode was broken on the `edge` 7.1.5 kernel by three
stacked defects — three defects fixed by `0008`/`0009` (+`0022`),
board-confirmed AT `v7.1.7`; v7.2 released-image MPP is now proven on both boards**
[RESOLVED AT v7.1.7 AND v7.2]

Read the status line literally. `0008` and `0009` are the two fixes, `0022`
rides with them as the rkvenc ioctl request-coverage/element-bounds hardening,
and `0009` is present in the 22-member series the `v7.2` pin
(`cb491dc16fc1`) carries — while `0008` and `0022` were RETIRED into
`rk3588-media-island` source by the `island/` lane, which supersedes the
standalone rkvenc driver they hardened. What is scoped to `v7.1.7` and does NOT travel is the
BOARD evidence: the 2026-08-09 Rock 5B+ run below was measured on a `v7.1.7`
image. At `v7.2` the series applies clean (22/22 `git am`), cross-compiles to
`Image` + modules + dtbs with zero errors, and `CONFIG_DMABUF_HEAPS_SYSTEM_UNCACHED=y`
survives the config gate. Both boards have additionally completed direct
60-second MPP encodes while running a kernel reporting
`7.2.0-ceralive-rk3588`; the final released-image rerun additionally produced
decode-verified 1080p/4K output, concurrent 600-buffer pipelines and 20 teardown
cycles on each board. This is exact Trixie/v7.2 artifact evidence, not merely a
kernel-version observation.

Root-caused on a Rock 5B+ on 2026-08-02, and the fixes landed in
`CERALIVE/rk3588-kernel-patches` rather than here — which is why the repair
arrived as a `patches_commit` bump (`acb519c101fe`, at the `v7.1.7` base) rather
than a pipeline change. The one thing this repo did owe is the Kconfig line that
switches the new heap on; without it `0009` compiles and its `dma_heap_add()`
never runs. The diagnosis below is kept in full because it is what a future
regression would look like. The three defects are independent and stack:

1. **`mpph264enc` does not register at all.** `librockchip-mpp`'s dma-heap
   allocator table hard-codes `system-uncached` as the heap for an uncached
   allocation. Mainline registers `system`, `default_cma_region`, `reserved` —
   there is no `system-uncached`, so the H.264 HAL's init-time buffer allocation
   fails, `mpp_init(MPP_CTX_ENC, AVC)` fails, and the plugin's registration probe
   skips the element. MPP's own log names it:
   `mpp_dma_heap: os_allocator_dma_heap_open open dma heap type 0 system-uncached
   failed!` → `hal_h264e_vepu580_init init vepu buffer failed ret: -1`. SoC
   detection is fine (`mpp_soc: match chip name: rk3588`), so the earlier
   "MPP answers no AVC encoder" reading was wrong. H.265 allocates later, which
   is why `mpph265enc` registers and then dies at PLAYING instead.
2. **The `rkvenc` IOVA guardrail fires because imported buffer lengths are
   truncated to 64 KiB.** `rkvenc_dma_import_fd()` records
   `buffer->size = sg_dma_len(sgt->sgl)` — the FIRST DMA segment only — and the
   patch series never calls `dma_set_max_seg_size()`, so
   `dma_get_max_seg_size()` returns the `SZ_64K` default and `__finalise_sg()`
   stops coalescing there. The reported window is always exactly `0x10000`, and
   the rejected register is the source frame's NV12 chroma-plane offset. The
   guardrail is correct and must NOT be silenced — it is catching a real
   out-of-range register produced by a bookkeeping bug one layer below it.
3. **Mainline has no uncached dma-heap, so even a corrected mapping encodes
   garbage.** MPP does no CPU cache maintenance on the heap it believes is
   uncached. Given cached memory it produces different output sizes for identical
   input (1280×720 ×60: 231047 bytes, then 161997 bytes) and intermittent CABAC
   decode failures.

Both real fixes are kernel changes in `CERALIVE/rk3588-kernel-patches`, not here,
and both are now IN the pinned series: patch `0008` sets the rkvenc DMA max
segment size for (2), and patch `0009` adds a mainline `system-uncached` dma-heap
for (1)+(3). There is no userspace escape hatch — MPP's heap-name table has no
environment override and the shipped `librockchip-mpp1 1.5.0-1` lacks the newer
upstream cached-heap fallback — so the heap had to exist under that exact name.

`0009` deliberately did NOT port the ACK/Rockchip heap: its one-time cache flush
goes through `dma_heap_get_dev()`, an ACK-only helper that mainline's
`dma-heap.h` does not export at all. It extends the pinned tree's own
`system_heap.c` (which already registers two heaps off one `system_heap_priv`)
with a third instance and uses `arch_dma_prep_coherent()` — the primitive
`dma_direct_alloc()` already uses — so it introduces no new cache-maintenance
policy. `depends on ARCH_HAS_DMA_PREP_COHERENT` is the no-silent-cached-fallback
contract expressed at build time: on an arch that stubs the clean out, the heap
would hand back ordinary cached memory under an uncached name.

**Board-confirmed on a Rock 5B+ (2026-08-09) AT THE `v7.1.7` BASE, all three
defects cleared there.** The detailed soak, determinism and guardrail claims
below remain scoped to that artifact; the later v7.2 runs were bounded direct
encode checks, not repetitions of this campaign.
`mpph264enc` registers (`gst-inspect-1.0` exit 0, was `No such element`); a real
1080p encode produced 1,854,524 bytes (was 0 bytes + stream error);
`/dev/dma_heap/system-uncached` is a REAL heap with its own minor (`250,1` vs
`system`'s `250,0`), not an alias; the IOVA guardrail never fired across 1080p,
4K, dual-core and a 10-minute soak while BOTH guardrail strings remain present in
the shipped `rkvenc.ko`, so the silence is a real negative; and output was
byte-identical across 5 repeats, three resolutions, a reboot and 5.2 GiB of
memory pressure, decoding clean with CABAC in use.

**A `/dev/dma_heap/system-uncached` symlink or `mknod` alias is NOT a workaround.**
It makes the element register and the guardrail stop firing, which is exactly why
it is tempting — but it hands MPP cached memory it will not synchronise, and
pointing it at the CMA heap instead caps out below 1080p (32 MiB CMA, fragmented
to a ~1.9 MiB largest run; a 1080p NV12 frame needs ~3.1 MiB contiguous). It was
used here as a diagnostic instrument only.

The MPP guard now protects the production build default: mainline/`edge` 7.2
must provide all three pieces. The exact released Trixie image is now boot- and
MPP-proven on both supported boards. Full historical evidence and the experiment
that isolated each layer:
`.omo/evidence/device-platform-wave4/task-rauc-ota-validation.md` §6.4a; the
clearing run is `.omo/evidence/image-pipeline-quality/hardware-validation-round1.md`.

**Current-image MPP qualification is complete.** The detailed soak above remains
one Rock 5B+ on v7.1.7, but the final released Trixie/v7.2 image passed the bounded
MPP matrix and the final product lifecycle on both supported boards. Todo-16 is a
two-board PASS on released `cerastream 2026.8.6` / `ceralive-device 2026.8.9`;
the preceding lifecycle, BlueZ, and HDMI-stimulus failures remain historical,
superseded investigation evidence. Orange HDMI remains a non-blocking
hardware-gated `not-run` coverage gap.

**eMMC HS400 negotiation is inconsistent under the `edge` 7.1.5 kernel — upstream
behaviour, NOT a pipeline defect, and deliberately unfixed** [KNOWN ISSUE]

Two real-hardware observations now exist on the same board and kernel/patch pins.
The earlier task-28 run observed `sdhci-dwcmshc fe2e0000.mmc: Can't reduce the
clock below 52MHz in HS200/HS400 mode` (×3) → `mmc0: switch to hs400 failed,
err:-110` → `mmc0: Failed to initialize a non-removable card`, and `/dev/mmcblk0`
did not appear. A fresh bench build from commit `7c98213` on 2026-08-02 printed
the same warning (×4), but then successfully negotiated HS400:
`mmc0: new HS400 MMC card at address 0001`, `mmcblk0: mmc0:0001 HCG8e 58.3 GiB`,
and `mmcblk0: p1 p2 p3 p4` (with the boot and RPMB areas also enumerated).
The warning therefore remains real, but eMMC reachability is not deterministic
enough to claim that `/dev/mmcblk0` never appears. Whether the difference is
board-unit-specific controller tuning, boot-order timing, or something else is
not established; it needs a dedicated investigation and is not being fixed here.

Everything this repo controls is correct: the board DTS
(`rk3588-rock-5b-5bp-5t.dtsi`, straight out of the pinned tree) already declares
`mmc-hs400-1_8v` + `mmc-hs400-enhanced-strobe`, the base node carries all five
clocks/resets + `supports-cqe`, the config has `MMC_SDHCI_OF_DWCMSHC=y` /
`MMC_CQHCI=y` / `ROCKCHIP_IODOMAIN=y`, and `sdhci_dwcmshc_rk3588_pdata.revision`
is `1`. Linux **v7.0** added a guard to `dwcmshc_rk3568_set_clock()` that
`goto enable_clk`s past the DLL bypass/reset whenever the requested clock is
≤52 MHz while `ios.timing` still reads HS200/HS400; through v6.17 that block ran
unconditionally, and the guard is still in mainline `master` — current upstream
behaviour, not a regression already fixed. The pipeline authors NO device tree
(zero `.dts`/`.dtsi`/`.dtbo` files in the repo), so it cannot express a repair:
that is a driver patch or a board DT patch in `CERALIVE/rk3588-kernel-patches`,
bench-validated on a spare board, **never** guessed at against a production eMMC.
This remains a qualification concern for the mainline/`edge` 7.2 production
build default, not a vendor-BSP fallback: the vendor track is retired. Do **not**
use eMMC being unreachable as proof that a bench boot did not touch it; prove
non-interference from the mount table and disjoint `PARTLABEL` namespaces
instead. Full historical analysis and the failure observation:
`.omo/evidence/device-platform-wave4/task-28-wifi-emmc-findings.md`.
The succeeding observation is recorded in
`.omo/evidence/device-platform-wave4/task-rauc-ota-validation.md` §8a.

**The LAN-ingest firewall needs `CONFIG_NF_TABLES` — the `edge` kernel had no
nftables at all, so the WAN-side ingest boundary silently never applied** [EXISTS]

Fourth instance of the `menuconfig`-parent class `CONFIG_RTW89` opened, and the
first one that is a SECURITY regression rather than a missing feature.
`ceralive-ingest-firewall.service` is what keeps the UNAUTHENTICATED MediaMTX
ingest gateway (RTMP :1935 + SRT :4001, no publish password and no SRT passphrase
in v1) off the WAN: it `nft -f`s a ruleset that DROPs both ports when they arrive
on a `usb*`/`enx*`/`ww*`/`ppp*` uplink. On the `edge` 7.1.5 kernel that unit
failed on EVERY boot and the boundary was simply not there — a publisher on a
modem's public or CGNAT address could reach the anonymous ingest. Confirmed live
on a Rock 5B+ running a fresh bench build:

```
systemctl status ceralive-ingest-firewall.service
  Active: failed (Result: exit-code)
  Process: 182 ExecStart=/usr/sbin/nft -f /etc/ceralive/ingest-firewall.nft (code=exited, status=3)
  nft[182]: mnl.c:60: Unable to initialize Netlink socket: Protocol not supported

modprobe nfnetlink
  FATAL: Module nfnetlink not found in directory /lib/modules/7.1.5-ceralive-rk3588

zcat /proc/config.gz | grep -iE "NFNETLINK|NF_TABLES|NETFILTER"
  # CONFIG_NF_TABLES is not set
  CONFIG_NETFILTER=y
  CONFIG_NETFILTER_ADVANCED=y
  CONFIG_IPV6=y
```

`CONFIG_NF_TABLES` is a tristate with a prompt and **no `default`**, and the
entire family — `NF_TABLES_INET`, every `nft_*` expression module, the IPv4/IPv6
halves — lives inside its `if NF_TABLES` block, so arm64 `defconfig` never turns
it on and `rk3588-edge.fragment` never named it. Everything netfilter-shaped that
WAS in the config (`NETFILTER=y`, `NETFILTER_ADVANCED=y`) is the legacy
`{ip,ip6}_tables` scaffolding and buys nftables nothing.

**Do not chase `nfnetlink` as the missing module.** The error `nft` reports is a
missing netlink PROTOCOL, not a missing table, because the `NETLINK_NETFILTER`
protocol comes from `CONFIG_NETFILTER_NETLINK` — a promptless tristate that
NOTHING selects until `NF_TABLES` is on. `modprobe nfnetlink` therefore fails
with "module not found", which reads like a packaging or firmware gap and is
neither. Fixing the parent makes the protocol appear built-in and the `modprobe`
question moot.

The fragment now declares exactly two symbols: `CONFIG_NF_TABLES=y` (`=y`, not
`=m` — the unit is a `DefaultDependencies=no` oneshot ordered `Before=` the
gateway opens its listeners, so the boundary must exist before any modular
autoload could have run) and `CONFIG_NF_TABLES_INET=y` (the ruleset's table is
`inet`; the symbol is a bool `depends on IPV6`, already `=y` from defconfig, and
it `select`s `NF_TABLES_IPV4`/`NF_TABLES_IPV6`, which therefore need no entry —
same `select`ed-helper rule as `RTW89_CORE`/`RTW89_PCI`).

**`CONFIG_NFT_COUNTER` is deliberately NOT declared, and adding it would fail the
build.** The ruleset's `counter` statement is real and load-bearing, so the
symbol looks obligatory — but the pinned tree has no such symbol at all. Verified
again at `v7.2` (zero hits across every `Kconfig`/`Kconfig.*`/`Makefile`, as at
`v7.1.7` before it): `net/netfilter/Makefile` compiles `nft_counter.o` unconditionally into
`nf_tables-objs`, alongside `nft_meta.o` (the `iifname` match) and
`nft_chain_filter.o` (the `type filter hook input` base chain). Declared, it
would resolve to nothing and `verify-kernel-config.sh` would correctly reject the
build. This is the same declare-the-honest-resolved-value discipline as
`CONFIG_TYPEC_FUSB302=m`, arrived at the same way — read the symbol's own Kconfig
and Makefile at the pinned tag instead of arguing with the gate.

**Invisible to the PR gate**, like every finding in this class: the gate is
`DRY_RUN=1` and never runs `[2b/9]`, and the unit fails at BOOT, not at build —
the `.deb` validated on all four axes, `/boot` was complete, and the image booted.
Guard: `tests/kernel-config-fragment.bats` — both symbols pinned in the real
fragment with the parent declared ahead of the `inet` child, `=m` rejected,
`CONFIG_NFT_COUNTER` forbidden, and the real fragment driven against a
reproduction of the board's own `# CONFIG_NF_TABLES is not set` answer.

**One A/B slot-state core, two persistence adapters** [EXISTS]

RK3588 and x86 run the SAME A/B + bootcount model (`BOOT_ORDER` + per-slot
`BOOT_<n>_LEFT` countdown), the same RAUC custom-backend surface and the same CLI
— and they now run the same CODE. Everything above the storage line lives in
`mkosi/platform/boot-state-core.sh`:

| Layer | File | Holds |
|---|---|---|
| shared core | `mkosi/platform/boot-state-core.sh` | `VALID_SLOTS`, `slot_partlabel`, `is_valid_slot`, the counter accessors, every `cmd_*` subcommand (including `boot-select`), and `boot_state_main` |
| RK3588 adapter | `mkosi/platform/boot/ceralive-boot-state.sh` | the version-3 record, kept twice as `boot_state.1` and `boot_state.2` (U-Boot `env export -c` blocks, no defaults), on the FAT boot partition (the pinned loaders share no saved environment: none on the Orange Pi 5 Plus, SPI flash on the Rock 5B+; decision D3) |
| x86 adapter | `mkosi/platform/x86/x86-boot-state.sh` | the `grubenv` block on the ESP, `grub-editenv` with a self-contained bash fallback |

An adapter sets `BOOT_STATE_TOOL`, `BOOT_ATTEMPTS` and
`BOOT_STATE_OK_BITS` (1 only on RK3588, whose record keeps a proven bit per slot),
then defines exactly four hooks — `load_state`, `store_state`,
`boot_state_dump_backend`, `boot_state_usage` — and calls `boot_state_main "$@"`.
Four things to know before touching any of it:

- **The core ships ON the device**, installed to `/usr/lib/ceralive/boot-state-core.sh`
  by BOTH `install-boot.sh rootfs` and `install-x86-boot.sh rootfs`. Add an
  installer path and you must stage the core with it, or `/usr/bin/ceralive-boot-state`
  refuses to run (loudly — it never proceeds on a half-defined state machine).
  Resolution order is `$CERALIVE_BOOT_STATE_CORE`, then the repo-relative sibling,
  then the device path.
- **RK3588 keeps a proven fallback.** `set-state bad` refuses to remove the only
  listed slot and leaves both copies unchanged. `set-primary` tries to restore the
  old record only if the spare write fails. If the second write fails, the spare
  may be the last good copy. The new slot can start as a trial despite the error.
  The old slot keeps its attempts and proven bit. x86 has no proven bits.
- **The two offline platform suites grep the installed helper's own text.**
  `test-fallback.sh` requires the literal `A/B boot-state` and `test-x86-fallback.sh`
  the literal `x86 A/B boot-state` inside `/usr/bin/ceralive-boot-state`, and
  `tests/rk3588-ab-contract.bats` greps it for the exact
  `STATE_FILE="${CERALIVE_BOOT_STATE_FILE:-/boot/boot_state}"` default. Those
  strings must stay in the ADAPTER; moving them into the core makes the assertions
  pass vacuously or fail outright.
- **`boot_state_command_lines` is shared on purpose.** RAUC treats the two
  platforms' command surface as identical, so the command half of `--help` comes
  from the core; only the backend/env lines are per-adapter.

Contract: `tests/boot-state-core.test.sh` — single-definition parity, a
cross-backend equivalence diff over one command sequence, invalid-slot refusal on
every slot-taking verb, the counter boundaries (0 budget, last attempt, exhaustion
with no negative decrement, above-budget heal), and the staging of an identical
core into both images. The existing `test-fallback.sh` / `test-x86-fallback.sh` /
`tests/rk3588-ab-contract.bats` / `tests/x86-raucb-bundle.bats` /
`tests/boot-artifacts.bats` contracts are unchanged and still pass.

**The A/B selector may use NO arithmetic command, and must ABANDON a slot it cannot
load — both were real infinite-crash-loop defects** [EXISTS]

Two independent bugs in `mkosi/platform/boot/boot.scr.cmd`, both found on a live
Rock 5B+ over UART, both of which made a failing slot retry forever instead of
rolling back.

- **`setexpr` does not exist on this board.** The staged U-Boot is built
  `# CONFIG_CMD_SETEXPR is not set` — read it back from `u-boot-config-target-1`
  inside `linux-u-boot-vendor-rock-5b-plus`. The bootcount decrement called
  `setexpr`, so every boot printed `Unknown command 'setexpr' - try 'help'` and left
  the counter UNCHANGED; 8 consecutive crash-reboots all logged `A=3 B=3`, so the
  documented `3→2→1→0` rollback could never fire. The decrement is now a lookup over
  the closed `0..3` budget the sanitizer already enforces, written across two
  variables (branches read `cera_cur`, assign `cera_next`) because a cascade over one
  variable falls through `3→2→1→0` in a single pass. `itest` and `test` are
  available; **do not reintroduce an arithmetic dependency.**
- **A failed `ext4load` used to reach `booti` anyway.** The kernel/DTB loads were
  unguarded, so on failure the load address still held whatever was in DRAM and
  `booti` jumped into it — `"Synchronous Abort" handler, esr 0x02000000` → reset →
  same slot. A failed kernel or DTB load, or a `booti` that returns (it rejected the
  image, e.g. `Bad Linux ARM64 Image magic!`), now `reset`s while any attempt budget
  remains, so the next run spends the next attempt and rolls over to the other slot
  unattended (at most six resets). Once every budget is spent it `exit`s to the
  bootflow scan, never a hot reset loop. Before this, the Rock 5B+ stopped at the
  `=>` prompt and the Orange Pi 5 Plus hung in the USB scan after a rejected image
  (7.2.0-ceralive6 forced-rollback drill), so rollback needed a human. The **initrd
  load stays optional** — the vendor package ships only `/boot/initrd.img-<REL>`, so
  the bare-name load legitimately fails on the known-good path.

Guard: `tests/boot-script-sanitize.test.sh` stubs `setexpr` as **absent**, the way
the board really answers, and executes the real script through U-Boot command stubs —
so a decrement that depends on it fails the suite, not the fleet. It walks the whole
budget, proves rollover to B and B's own decrement, proves an unloadable kernel/DTB
or a `booti` that rejects the image RESETs while attempts remain, and proves the
exhausted case still abandons the device. `test-fallback.sh` §7 additionally forbids the token
`setexpr` outside comments.

**A selector fix reaches already-deployed boards through `ceralive-boot-script-sync`, not
through the RAUC bundle** [EXISTS, hardware drill pending]. `boot.scr` is on the FAT boot
partition (p1), written when a disk image is assembled; a bundle carries one rootfs image
and never touches p1. `stage_assemble` therefore compiles `boot.scr` once on the host
(`install-boot.sh boot-payload`; `mkimage` is not in the image) and `make_slot_image`
injects it with its SHA-256 at `/usr/lib/ceralive/boot/` in every rootfs slot image and in
the bundle (`debugfs`, fixed owner/mode/time, then readback and `e2fsck`). On the device
`ceralive-boot-script-sync.service` (`Requires=` and `After=` the healthcheck, inert
without the payload) replaces `/boot/boot.scr` only when the bytes after the 64-byte uImage
header differ (mkimage stamps a time in the header), no kernel activation is armed and
`/boot` is a writable vfat mount. It holds the activation lock (the one `--arm` takes)
from the armed check to the last write. It never creates `boot.scr`, keeps `boot.scr.prev`,
writes `boot.scr.new`, verifies by `cmp`, renames and verifies again, and restores the
previous file if that check fails, verifying the restore too (exit 2 = restore failed).
A failing `mkimage` fails both `boot-partition` and `boot-payload`. The booted, confirmed OS decides the selector, so a
RAUC rollback to an older image also restores that image's script. A power cut during the
FAT rename is the residual risk; a board with a damaged `boot.scr` needs Maskrom recovery
(`recovery.scr` is manual). Guard: `tests/boot-script-sync.test.sh`.

**The A/B selector must define its OWN scratch address — an inherited `loadaddr`
is a per-board default, and an empty one HALTS the board with an SError** [EXISTS]

Third defect in the same `mkosi/platform/boot/boot.scr.cmd`, found the same way
(live interactive U-Boot over UART) but on the OTHER board, and it is worse than the
two above: it does not crash-loop, it stops the board dead until someone pulls power.

The script used `${loadaddr}` as an implicit scratch DRAM address at all eight of its
`env import` / `env export` / `fatwrite` sites without ever defining it, i.e. it
assumed the board's default U-Boot environment supplies one. **That is a per-board
fact, not a U-Boot guarantee.** On a real Orange Pi 5 Plus:

```
=> printenv loadaddr
## Error: "loadaddr" not defined
=> printenv kernel_addr_r fdt_addr_r ramdisk_addr_r
kernel_addr_r=0x00400000
fdt_addr_r=0x08300000
ramdisk_addr_r=0x0a200000
```

The three addresses the selector uses for the REAL kernel/DTB/initrd loads are fine
on both boards; only the scratch one is absent, and only on this board — which is
exactly why the fix above was authored and validated on a Rock 5B+ and shipped
looking correct. With `${loadaddr}` empty the address argument does not become
"invalid", it **disappears**: `env export -t ${loadaddr} BOOT_ORDER …` becomes
`env export -t BOOT_ORDER …`, U-Boot parses `BOOT_ORDER` as the destination address,
and writing the env blob there faults the SoC memory bus. The board printed the
selector's own `BOOT_ORDER=A B A_LEFT=3 B_LEFT=3` line and then:

```
"Error" handler, esr 0xbe000011

* Reason:        Exception from SError interrupt
...
### ERROR ### Please RESET the board ###
```

Note the handler name: this is an **SError**, a DIFFERENT exception class from the
`"Synchronous Abort" handler, esr 0x02000000` of the unguarded-`ext4load` defect
above. Same script, same board family, two separate signatures — do not conflate
them when reading a UART capture.

No reset loop, no fall-through to the other slot or to eMMC — UART silent across
repeated polls, physical power cycle required. Isolated outside the script by
replaying that single command by hand (identical PC and ESR).

The selector now `setenv loadaddr 0x00c00000` before its first use, so all eight
sites resolve to a fixed address regardless of what the board shipped. **12 MiB is
not an arbitrary pick** — it is clear of `kernel_addr_r` (4 MiB) and far below
`fdt_addr_r` (131 MiB) / `ramdisk_addr_r` (162 MiB), and it was proven on that board
with a full `env export` → `fatwrite` → `fatload` → `env import` round trip that
returned all three variables byte-for-byte with no exception. `recovery.scr.cmd` has
never had this defect — it only ever uses the three `*_addr_r` variables.

Guard: `tests/boot-script-sanitize.test.sh` runs the real script against a stubbed
default environment with **no `loadaddr` at all**, the same way it stubs `setexpr` as
absent, and its stubs treat a vanished address argument as the terminal `SERROR` the
board actually produced rather than a silent no-op — so this fails the suite, not the
fleet. A static leg additionally requires the `setenv` to precede the first use.
**Do not reintroduce a dependency on any board default-environment variable here**;
if another scratch address is ever needed, define it in the script too.

**Before ANY bench reboot into a freshly-installed slot, the OTHER slot MUST be
confirmed-good first — otherwise automatic rollback is already disabled** [KNOWN ISSUE /
SAFETY RULE]

This is an operational precondition, not optional hygiene. Boot record version 3 closes the
worst case but does not remove the rule. When **both** `BOOT_A_LEFT` and `BOOT_B_LEFT` are
`0`, `mkosi/platform/boot/boot.scr.cmd` starts the first slot in `BOOT_ORDER` whose
`BOOT_<slot>_OK` bit is 1, spends nothing and starts it again on every reboot. A new OS or
kernel update has no bit until it is healthy, and `ceralive-boot-state` refuses to select an update or drop a
slot when no slot with the bit would remain listed. Version 2 and older chose the head of
`BOOT_ORDER`, even an update that never worked. Confirming a slot also clears the other
slot's bit when that slot has no attempts left, so a confirmed slot that a package update
broke, and that then used up its attempts while the other slot passed, is not the last resort
either. One narrower case remains: if power cuts used up the attempts of a working slot and a
package update breaks the other slot after it passed and before the mirror runs, that broken
slot is the last resort
([when the bit goes](../../mkosi/platform/boot/README.md#how-rollback-happens)). What still cannot happen automatically: if the slot
with the bit has itself become unbootable, no other slot is tried. The A/B safety net
therefore still requires **a confirmed-good, bootable other slot**. The executable proof is
`tests/boot-record-pair.test.sh` and `tests/boot-script-sanitize.test.sh`.

A slot can reach `_LEFT=0` and never regain its normal budget of 3 when its booted OS
never completes the mark-good path. This can happen after a manual reset or
power-cycle outside the normal flow, or during bench RAUC installs when
`ceralive-healthcheck.service` / the mark-good mechanism never runs. That was the real
incident: immediately before the 2026-08-03 bench reboot, the running B state was
`BOOT_ORDER=A B`, `BOOT_A_LEFT=3`, `BOOT_B_LEFT=0`; the board did not return after A
was selected and did not return to the network; whether A failed to boot or booted
without network remained undetermined, and automatic rollback to B was unavailable.
Historical source: `task-hdmirx-audio-fix-boot-proof.md`, sections 3 and 4
(private evidence, not distributed in this checkout). Do not infer recovery or hardware state from this incident; the lesson is the
precondition.

**Mandatory rule:** before initiating **any** reboot into a freshly RAUC-installed slot
during bench/dev work, inspect the raw boot state and confirm that the OTHER,
currently-running slot has a nonzero counter and is confirmed-good. If it is not,
let it finish a healthy boot **before** rebooting, so that its healthcheck confirms it. Do
not run `ceralive-boot-state set-state <slot> good` by hand: it also marks the slot as
proven, which makes it the last resort. Skipping this check can
strand the board and require physical recovery.

Follow-up recommendation: a bench-reboot wrapper that checks the other slot and warns or
refuses when its counter is zero.

**`/boot` completeness is a BUILD gate (`[6b/9]`), because the two kernel paths fill
it by different mechanisms** [EXISTS]

`lib/verify-boot-artifacts.sh` asserts the emitted rootfs tar carries a resolvable
`/boot/Image`, `/boot/dtb/<soc-vendor>/${fdtfile}` and a versioned
`/boot/initrd.img-<REL>`; `orchestrate.sh` runs it on every arm64 boot-BSP build
right after the tar is emitted, and fails the build if anything is missing.

- **Layout-agnostic ON PURPOSE.** `Image` may be a symlink or a real file; `dtb` may
  be a symlink to `dtb-<REL>/` or a real directory. It checks what U-Boot can load,
  not which packaging mechanism produced it — the vendor and source-built layouts
  legitimately differ (see the kernel-from-source `/boot` artifact mapping above).
- **Layout-agnostic, but NOT content-agnostic.** It also reads the first 64 bytes of
  the resolved `/boot/Image` and requires the raw ARM64 Image magic at offset 56,
  naming the compression when it finds one. Metadata alone passed a gzip `Image.gz`
  that `booti` refused on a real board — see the `bindeb-pkg` ships `Image.gz` KEY
  FACT above. The member is extracted to a temp file rather than piped through
  `head`: closing that pipe kills `tar` with `SIGPIPE`, and `set -o pipefail` turns
  a correct read into a build failure — the exact bug `deb_lists_path` already
  shipped once.
- **Why it is not left to `tests/preflash-verify.sh`,** whose `check_rootfs_populated`
  already checks these artifacts: that tool runs on a **production-labelled `.raw` an
  operator is about to flash**, and it asserts the frozen PARTLABEL set FIRST — so a
  `CERALIVE_BENCH_LABELS=1` bench image fails there and never reaches its artifact
  checks. Combined with a `DRY_RUN`-only PR gate that never executes the layers which
  populate `/boot`, that is precisely how an `edge` image with no `/boot/Image`
  reached a board. Do not delete this as duplicated coverage.
- **Root-free and fast:** the subject is the normalized rootfs tar, so symlinks and
  sizes are readable with no loop device, no `debugfs` and no privileges — ~1 s on a
  1.5 GB tar, and it runs identically in CI.

Guards: `tests/boot-artifacts.bats` (27 tests — both layouts pass, the exact
pre-fix layout is rejected, each artifact is driven out of BOTH layouts one at a
time, the Image FORMAT is asserted in both the verifier and the real shipped
staging function, plus the producing mechanisms and the orchestrator wiring).

**Bench PARTLABEL overlay — OPT-IN, bench media only, production path byte-identical** [EXISTS]

`CERALIVE_BENCH_LABELS=1 ./build <board>` renames the frozen label set to
`xboot`/`xrootfs_a`/`xrootfs_b`/`xdata`. It exists because a bench microSD is
booted on a board whose **eMMC already carries a production image**, and the
frozen contract selects every slot and mount by `PARTLABEL`
(`docs/partition-contract.md` §3, lines 65/75) — duplicate labels across the two
media make `PARTLABEL=rootfs_a` ambiguous on the running kernel.

- **It is NOT a contract change.** Sizes, roles, partition order and geometry are
  untouched; `docs/partition-contract.md` stays FROZEN and unedited. This is
  additive tooling behaviour layered on top of it. The committed
  `mkosi/repart/*.conf` are never edited either — the `Label=` rewrite happens
  on the STAGED COPY inside `stage_repart_dir`.
- **Every reference site is renamed together, or the card does not boot.** GPT
  labels (`lib/assemble-disk.sh`), the contract verifier (`lib/verify-disk.sh`),
  the `/boot` fstab entry + RAUC `system.conf` slot devices + the compiled U-Boot
  `boot.scr`/`recovery.scr` (`platform/boot/install-boot.sh`), the `/data` fstab
  entry (`customize/postinst-lib.sh`), and the fallback RAUC `system.conf` on both
  dual-track twins (`customize/rauc-setup.sh` + the runtime `mkosi.postinst.chroot`).
  A relabelled GPT whose fstab still says `PARTLABEL=boot` fails on first mount —
  strictly worse than the collision it was meant to prevent.
- **One resolver, three copies by necessity:** `lib/common.sh::resolve_partlabel`
  is canonical; `customize/postinst-lib.sh` carries a `declare -F`-guarded fallback
  (same idiom as its `log`/`die`) and `platform/boot/install-boot.sh` a
  self-contained twin — both run in chroots where `lib/` is not mounted.
- **Subimage propagation.** `CERALIVE_BENCH_LABELS` is in `orchestrate.sh`
  `env_names` AND `mkosi.conf` `PassEnvironment=` — the runtime chroot writes the
  `/data` fstab entry, so skipping `PassEnvironment=` would silently read it empty
  (the exact drift that shipped the eth0/eth1 and add-on-keyring bugs).
- **Also isolates the ext4 filesystem UUIDs.** The slot label seeds `det_uuid`, so
  the bench slots do not carry byte-identical UUIDs to the eMMC beside them.
- **Unflagged is byte-identical to before this existed**, pinned by the committed
  pre-overlay GPT fixtures `tests/fixtures/gpt-baseline/*.gpt` (captured at
  `1af9116`) plus a non-vacuity leg proving the same comparison fails on a bench
  build. Guards: `tests/bench-partlabels.bats` (13 tests).
- **Bench-only, never released.** No `release.yml` job and no apt/R2 publish path
  sets it; the orchestrator logs a loud warning while it is active, and a bench
  image deliberately FAILS `tests/preflash-verify.sh` (which asserts the
  production label set), so the eMMC flash gate refuses it.
- **A hardware CANDIDATE must state the mode explicitly — the AMBIENT default is a
  confirmed real-hardware defect.** `lib/orchestrate.sh`'s
  `export CERALIVE_BENCH_LABELS="${CERALIVE_BENCH_LABELS:-0}"` is correct and stays
  as it is for a DIRECT `./build`: a hand-run build is a production build unless
  the operator says otherwise. `ci/build-hardware-candidates.sh` is the one caller
  that may never inherit it, and until 2026-08-10 it did — see the KEY FACT below.

**A hardware candidate that does not STATE its PARTLABEL set wrote A/B recovery
state to the wrong physical device — `--bench-labels` is therefore REQUIRED, with
no default and no ambient fallback** [EXISTS — fixed 2026-08-10]

`ci/build-hardware-candidates.sh` never threaded `CERALIVE_BENCH_LABELS` through to
its `./build` invocation, so the value came from whatever the invoking shell
exported. Orchestrator dispatches are **stateless and fresh**, so the flag was
present in some dispatches and silently absent in others, where
`lib/orchestrate.sh`'s own `:-0` default then took over.

**The failure this produced is the dangerous shape: a PLAUSIBLE artifact.** A
`rock-edge-test` debug candidate was built with the FROZEN PRODUCTION label set and
run from the bench microSD of a Rock 5B+ that ALSO carries an onboard eMMC holding
an unrelated, plain-labelled image. U-Boot resolved `root=PARTLABEL=xrootfs_a` off
the medium it was booting from, so the board came up looking entirely healthy — but
the candidate's own `/etc/fstab` asked for plain `boot` and `data`, which on that
rig resolve to the **eMMC**. Every `/boot` operation therefore addressed the wrong
device, including `rauc status mark-bad` and the boot record (then `boot_state.txt`) it persists
through: the microSD's real A/B state was never updated, U-Boot correctly re-picked
the same slot on the next boot, and the board required a careful manual recovery
(mounting `xboot` by hand and rewriting the boot state). The eMMC's own unrelated
A/B state was mutated as a side effect.

The fix, and the reasoning behind each half:

- **`--bench-labels 0|1` is REQUIRED and takes an explicit value.** Not
  `${CERALIVE_BENCH_LABELS:-0}`, not a bare flag, not an env fallback. A value that
  lives only in an ambient environment is invisible to anyone reviewing the dispatch
  afterwards, and this input's wrong value cannot be caught by any later gate — the
  artifact builds, boots and passes everything else. The refusal names the flag and
  the incident. `--bench-labels` is validated to be exactly `0` or `1`; `yes`,
  `true`, `on`, `2` and an empty value are all refused rather than coerced.
- **`CERALIVE_BENCH_LABELS` is exported from it in `build_candidate`**, next to the
  existing explicit `CERALIVE_BUILD_MODE` / `CERALIVE_DEBUG_IMAGE` exports and for
  the same reason: an implicit value here is the one failure that still produces a
  plausible artifact.
- **Every candidate build logs the active mode** —
  `CERALIVE_BENCH_LABELS=<n> (bench PARTLABEL overlay: ON — xboot/… | OFF — frozen
  production label set)` — so a human reading a build log sees it without knowing to
  look for it.
- **The tuple records `bench_labels` (bool) + `partlabel_set`**, at
  `schema_version: 2`. This is what makes "is this artifact safe on an
  eMMC+microSD bench rig, or on eMMC-only/production hardware?" answerable from the
  evidence trail rather than from memory of the dispatch.

Guard: `tests/hardware-candidate-bench-labels.test.sh` drives the REAL shipped
script inside a throwaway pipeline tree whose `./build` is a stub that dumps its own
environment — so the exported value is observed at the only place that matters.
Mutation-verified: reintroducing `BENCH_LABELS="${BENCH_LABELS:-${CERALIVE_BENCH_LABELS:-0}}"`
fails four of its assertions. `--self-test` carries the refusal legs too, and every
pre-existing refusal leg was updated to pass `--bench-labels` so it still fails for
the reason it claims.

**RK3588 HW-accel userspace .deb fetch — pinned upstream URLs + SHA-256** [EXISTS]

The RK3588 GPU/video **userspace** (Mali-G610 blob, Rockchip MPP encode/decode lib,
RGA 2D accelerator, the GStreamer MPP plugin, and the multimedia udev config) is NOT
in Debian or the Armbian arm64 feed, so it is baked from **exact upstream release-asset
URLs verified by SHA-256** — the same fail-closed, no-fallback discipline as the BSP
fetch, but URL-pinned (a pinned URL + SHA-256 needs no rotating apt index or GPG trust
root). This is what makes `mpph264enc`/`mpph265enc`/`mppjpegenc`/`mppvp8enc` register —
proven on real Rock 5B+ hardware (ffprobe-verified H.264/H.265 HW encode).

**The MPP subset is mainline-7.2/Trixie-compatible; the source pool name is not a
suite constraint.** Before the pin swap, todo 17 inventoried both supported boards while they ran
`7.2.0-ceralive-rk3588`: each had exactly `gstreamer1.0-rockchip1=1.14-4`,
`librockchip-mpp1=1.5.0-1` and `librga2=2.2.0-1`; the plugin's `ldd` resolved
`librockchip_mpp.so.1` and `librga.so.2`, `gst-inspect-1.0 mpph264enc` succeeded,
and each board completed todo 16's direct 60-second encode. Separately, a real
Debian 13 arm64 index contained none of those package names (expected for this
URL-pinned family) but resolved and installed the exact three `.deb`s against
GStreamer 1.26.2 with no missing dependency. Kill-switch verdict: **PROCEED**;
no replacement userspace build is needed.

- **Pin file:** `manifests/rk3588-userspace-deb-versions.txt` — one record per
  package (`package  filename  sha256  url`). Four packages:
  `gstreamer1.0-rockchip-ceralive` 1.14.4+ceralive.8 (hw_accel_gstreamer_plugins), and
  `rockchip-multimedia-config` 1.0.2-1 / `librga2-ceralive` 1.10.5+ceralive.1 / `librockchip-mpp1` 1.5.0-1
  (gstreamer_runtime_packages). `librockchip-mpp-dev` 1.5.0-1 was a sixth and is
  RETIRED — verdict `REMOVE`, evidence in `manifests/packages/removed.md`, guard
  `tests/mpp-dev-runtime-contract.test.sh`. It is a libdevel package whose whole
  payload is 25 headers, two `.pc` files and docs; `librockchip-mpp1` ships the
  entire soname chain including the unversioned `librockchip_mpp.so` link, and
  `gstreamer1.0-rockchip-ceralive` links the VERSIONED `librockchip_mpp.so.1` and depends
  on the runtime package alone. Do not re-add it to "mirror the proven asset
  set" — that is why it was there, and the proven half is `librockchip-mpp1`,
  which is untouched. The original Radxa plugin is the second rollback choice
  after the previous CeraLive release. Sources:
  CERALIVE/gstreamer-rockchip for the plugin, tsukumijima for MPP and multimedia
  config, and CERALIVE/librga for the R1 RGA release.
  The `.2` plugin release adds `libgstrockchiprga.so` with `rgaconvert` and
  `rgacompositor`; `.1` predates those factories. The superseded `.6` release
  carried compositor pre-scale, bt709 colorimetry, pool-reference and
  allocator-lifetime fixes; `.7` added the C6b explicit-colour and
  im2d compatibility boundary, a bounded `rgaconvert` stop with independent fence
  quarantine, a bounded DMA-BUF handle cache, real RKVENC fault detection driving
  the existing encoder restart, an encoder teardown-admission fix, and support
  for a delayed `rgacompositor` primary without killing composition. Its checksum
  was independently computed from the downloaded release bytes and matched its
  published `.sha256` sidecar before pinning. The active `.8` pin adds
  `rgaconvert` fit mode. The `.7` row immediately above it is commented out
  for rollback.
  It stays platform-layer only, never in `REPOS` or `FIRST_PARTY_APT_PKGS`.
  The 2026-09-21 installed-package receipt covers `.7`, not `.8`.
  The Rock 5B+ and the Orange
  Pi 5+ each promoted the image built from this manifest (PR #183 pins plus the
  PR #187 cerastream `2026.9.6` pin) to RAUC slot A, booted it, and read
  `gstreamer1.0-rockchip-ceralive 1.14.4+ceralive.7` back through `dpkg-query`
  on the booted slot with `ceralive-healthcheck.service` self-marking the slot
  good. That boot is the installed-package receipt; the per-element drill
  verdicts stay in the fork's `tests/board/DRILL-RESULTS.md` and root
  `docs/COMPLETENESS-MATRIX.md` §2.2. The MPP pin is unchanged; the RGA R1 pin
  is described below.
- **Fetcher:** `fetch_rk3588_userspace` in `lib/fetch-debs.sh` stages only the
  pinned packages the resolved family declares (intersection of
  `collect_declared_bsp_pkgs` and the pin file's names); `fetch_bsp` EXCLUDES exactly
  this set from the Armbian fetch. An x86 family declares none. DRY_RUN logs the exact
  URLs + hashes and downloads nothing.
- **Trixie `libv4l-0` compatibility is a generated package, not a patched upstream
  asset.** `libv4l-0t64` provides the old name to apt but dpkg records only the t64
  name, while the pinned `rockchip-multimedia-config` postinst runs
  `dpkg -L libv4l-0 | grep libv4l2.so.0.0.0` and then plain `cp`. A fileless package
  cannot satisfy that grep. `fetch_rk3588_userspace` therefore builds a real arm64
  `libv4l-0` depending on `libv4l-0t64`, with exactly one payload: a collision-free
  `/usr/share/libv4l-0-compat/libv4l2.so.0.0.0` symlink to the t64-owned library.
  The platform layer explicitly installs it first in the SAME `mkosi-install`
  transaction as the Rockchip package. Never move the payload onto either
  `/usr/lib/aarch64-linux-gnu/libv4l2.so.0*` path; both belong to `libv4l-0t64`.
- **DO NOT** convert any of these into a `deb [signed-by=...] https://...` apt line —
  that is a new live trust root, exactly what the pinned-URL + SHA-256 approach avoids.
  **DO NOT** bump a pinned VERSION without re-proving HW encode (the versions are
  empirically proven). See `docs/kernel-currency-watch.md` and
  `docs/cog-display-addon.md`.

**CeraLive librga stays a platform-layer URL+SHA swap, permanently** [EXISTS]

R0's coordinated rename landed in PR #166. The runtime now pins released R1
`1.10.5+ceralive.1`; both Radxa and R0 rows remain commented above the active
pin. Downloaded R1 control fields retain `Provides: librga2 (= 2.2.0)`,
`Conflicts: librga2`, `Replaces: librga2`, ELF SONAME `librga.so.2`. The
runtime-contract test uses dpkg's resolver to prove the unchanged GStreamer
dependency works through Provides and fails when Provides is removed.

Neither librga package belongs in `REPOS`, `FIRST_PARTY_APT_PKGS`, or the
app-layer fetch path. The matching `librga-ceralive-dev` release artifact is
indexed, retained and protected alongside its runtime, but its headers,
`librga.pc` and unversioned link are build dependencies, not device-image
additions. Its paired URL+SHA pin lives in `manifests/librga-dev-deb-versions.txt`,
checked by the runtime-contract test but not consumed by the image fetcher.
Both published archives were independently hashed and byte-compared against
stable APT downloads; the published hashes differ from the local R1 candidates.
See [`docs/librga-r1-pin.md`](../librga-r1-pin.md) for exact identities.
Neither package contains maintainer scripts or triggers: installation alone
does not prove `ldconfig` ran or the normal loader uses R1. The pin itself
claimed no image build or board delivery when it landed; both have since
happened. On 2026-09-21 both bench boards booted the image built from this
manifest from RAUC slot A and read `librga2-ceralive 1.10.5+ceralive.1` back
through `dpkg-query` on the booted slot, healthcheck self-marked good. PiP or
composition success is still not claimed by that boot; those rows keep their
own verdicts in root `docs/COMPLETENESS-MATRIX.md` §2.2. Kernel, plugin and
engine pins moved separately (island `v2026.9.5`, fork `.7`, cerastream
`2026.9.6`) and are described in their own sections.

**versions.yaml** [EXISTS]
`fetch-debs.sh` and `resolve.sh` read pin versions from the repo-local `versions.yaml`.
Don't hardcode versions in the script.

**CI and release build caches** [EXISTS]
PR CI (`v2-ci.yml`) caches pip's download/wheel store (`~/.cache/pip`) for
the manifest-validation and build-plan jobs and the Bats job's compiled RAUC
install, keyed by the pinned upstream version and source SHA-256. Image outputs,
mkosi caches, QEMU state, and release artifacts remain uncached there.

The protected release candidate (`.github/workflows/release.yml`) builds a
`[rock-5b-plus, orange-pi-5-plus]` production matrix with the existing production
RAUC PKI, uploading `<board>-<commit sha>` per job. It stamps the validated OS
CalVer from a `vYYYY.M.P` tag or the required `CERALIVE_OS_RELEASE_VERSION`
repository Actions variable for release-branch pushes; the monthly patch
allocation rule lives in `docs/RELEASE-PROCESS.md` §1. It persists the two
build-state stores that materially shorten a production rebuild:

- BuildKit's GitHub Actions cache reuses layers from the canonical
  `ci/Dockerfile`. The scope is stable per repository, runner OS/architecture,
  board, and mkosi tool pin, so old commits do not create an unbounded cache
  family. The source hash is carried in the builder image tag and label; the
  Dockerfile/context digests remain BuildKit's layer keys. `mode=min` exports
  only layers needed by the loaded builder image.
- The board cache path is resolved by `ci/emit-canonical-paths.sh` from the
  manifest's `board_id`: `mkosi/cache/rock-5b-plus` or
  `mkosi/cache/orangepi5-plus`, not the Orange manifest stem. It is restored
  and saved with a key containing the
  repository, runner OS/architecture, board, mkosi pin, and build-source hash.
  Its restore prefix retains those collision boundaries. The cache is capped at
  2 GiB; size measurement, over-limit clearing, and runner-UID/GID
  normalization all happen as root inside the builder container before the save
  step, because mkosi may create mode-700 root-owned entries.

The persistent self-hosted runner also clears exactly the ignored generated
paths `mkosi/build`, `mkosi/cache` and `.mkosi-workspace` in a digest-pinned, network-disabled
cleanup container before checkout and in an `always()` step after the job. The
post-run cleanup follows the conditional cache-save step. Secret cleanup is separate. This bounded allowlist
lets `actions/checkout` keep its normal clean checkout while recovering from a
host interruption that skipped post-run cleanup; it never deletes the checkout,
staging inputs, image outputs, QEMU state, release artifacts, or trust material.

Both cache paths are build state only: image outputs, `.staging`, QEMU state,
apt credentials, and release artifacts are excluded. Cache steps are guarded to
release pushes/tags (the workflow has no pull-request trigger), and all
production trust inputs are materialized after cache restore/build, so an
untrusted PR cannot populate or consume this release cache path and secrets
never enter a cache key or build context.

**Production builder resource contract** [EXISTS]
The protected candidate job pins `DOCKER_CONTEXT=default`; the context must
resolve to the native Linux socket `unix:///var/run/docker.sock`, and the daemon
must not identify as Docker Desktop. Before BuildKit or trust materialization,
`ci/check-builder-resources.sh` requires at least 16 GiB daemon-visible RAM,
16 GiB combined `MemAvailable` + `SwapFree` from the workflow-pinned
`/proc/meminfo`, and 24 GiB free on both the workspace and Docker-root
filesystems. A pressure or topology failure aborts before package fetch/build
instead of risking a kernel OOM and runner restart.

After a failed immutable candidate exposes a release-path defect, merge its fix
before proving it: push an untagged `release/**` branch at the exact merge SHA,
require the production candidate and physical real-HW jobs to pass, then create
the next unused patch tag at that same proven commit. Never use a new tag as the
first production execution of the repair, and never move or rerun the failed tag.

The historical Rock 5B+ raw was 14,800 MiB. The sparse factory A/B default is now 10,240 MiB.
Every construction/parity check and the release workflow's `preflash-verify.sh`
gate reads that uncompressed raw. Both a local full build and candidate sealing run
`ci/seal-raw-candidate.sh`, which deliberately uses `xz -T0 -6` and verifies the
decompressed stream against the original raw SHA-256. Local output keeps the raw,
adds `<timestamp>.raw.xz` plus its SHA-256 sidecar, and uses an artifact-specific
`<timestamp>.raw.sha256` so successive local builds do not collide. Candidate output
retains its release contract: only `.raw.xz`, its compressed SHA-256 sidecar, and
`raw.sha256` in `candidate/`. The `.raucb` is untouched. Artifact upload uses
compression level 0 because recompressing xz wastes time. Regression coverage is in
`tests/raw-candidate-compression.test.sh`, `tests/local-raw-compression.test.sh`,
`tests/release-candidate-contract.test.sh`, and `tests/release-cache-contract.test.sh`.

**Reproducible builds** [PARTIAL — verity producer on integration branch]
The shared host/container ext4 slot writer sets mke2fs's own
`E2FSPROGS_FAKE_TIME` from `SOURCE_DATE_EPOCH`. An older CI mke2fs ignored the
generic epoch and stamped different superblock times into two otherwise
identical 4096 MiB test slots; `mkosi-image-contract.bats` now forces distinct
ambient clocks under a shim that models that version and still requires byte
equality. The image's `/etc/ceralive/image-version` remains a deliberate
wall-clock exception to whole-image reproducibility.
The `[6d/9]` package lock is [PARTIAL — fixture verified, real image pending]:
base/platform/runtime/app apt receipts read their own apt-verified Packages
indexes before cleanup; staged first-party/BSP/userspace digests reuse the
fetcher's verified metadata/pins; only generated `libv4l-0` hashes its own
freshly created bytes. The final dpkg-status reconciliation fails on any
unaccounted package. Source-built kernel entries carry commit pins and an
artifact hash map, not an apt origin. `docs/build-reproducibility.md` records
the real apt 3.0.3 snapshot TLS failure; there is no snapshot override.
Bench-only local first-party `.deb`s are the explicit exception: the fetch lock
reads their recorded filename/version/architecture/SHA-256 from
`first-party-local-override.json`, verifies staged bytes, and emits
`first-party-local-override` rather than falsely claiming signed-index
`first-party` provenance. All other first-party names still require the index.
The ext4 rootfs image CONTENT is reproducible with fixed inputs and
`SOURCE_DATE_EPOCH` (env override → HEAD commit time → frozen fallback, via
`common.sh::resolve_source_date_epoch`). RK3588 and x86 factory assembly and the shared
OS-bundle producer use `lib/disk/slot-image.sh::make_slot_image`: frozen 4096 MiB geometry,
deterministic UUID/hash seed, `mkfs.ext4 -d`, and the 512 MiB/inode reserve check.
Images made through that writer use ONE label-independent checksum and hash seed
(`slot_image_seed_uuid`, `metadata_csum_seed`) and get their label-derived UUID from
`tune2fs -U` afterwards, so factory slots and the OTA image of one tree differ only
in superblock blocks (`tests/slot-image-identity.test.sh`); that is what lets RAUC
adaptive `block-hash-index` updates reuse the slot's inode tables and directories.
The x86 factory assembler uses that same writer for its frozen 4096 MiB rootfs_a
partition, including the host and unreadable-tree container paths.
`tests/lib/x86-slot-image-identity.sh` compares the real GPT partition with OTA
bytes and checks its label, UUID and surrounding disk bytes. This is host fixture
coverage; x86 hardware and real adaptive-transfer qualification remain pending.
Factory slots start with their own labels; the bundle's neutral-labelled image is
relabelled after install from the written partition's own GPT PARTLABEL. The signed
verity `.raucb` container is **not bit-reproducible**: native RAUC signing produces
variable CMS/verity metadata. The OpenSSL plain-format signer and `REPRODUCIBLE=0`
branch are retired. `rauc bundle` signs with leaf and intermediate in the canonical
builder container; `rauc info --keyring` verifies against the root. Section 11
and `tests/verity-bundle.test.sh` cover this boundary; no boot is claimed.

The rootfs also carries `/etc/ceralive/image-build-commit` (git SHA identity)
and `/etc/ceralive/image-version` (wall-clock `YYYYMMDDTHHMMSSZ` build-recency
diagnostic, outside `SOURCE_DATE_EPOCH`); neither is an OS release version.
Only an explicit `CERALIVE_OS_RELEASE_VERSION=YYYY.MINOR.PATCH` on a real build
adds `/etc/ceralive/os-release-version` as one newline-terminated, mode-0444
CalVer line. With the variable absent, ordinary CI/dev builds write no such
file. Production candidates set it from the validated release version; publishing
remains a separate owner-approved operation. This conditional stamp
addresses the dpkg-comparability gap found by the CeraUI OS-update-agent consumer:
only this CalVer can be compared with the channel manifest's CalVer `version`.

**RAUC test trust fixture** [EXISTS]

The canonical `run-tests` entrypoint invokes
`tests/generate-dev-rauc-pki.sh` before any RAUC contract suite. The generator
creates or validates only the ignored `.dev-keys/` NON-PRODUCTION fixture
(including the leaf → intermediate → root chain and leaf key pairing); it never
provides a production default. Production image builds still require an explicit
`CERALIVE_RAUC_PKI_DIR` and matching `RAUC_KEYRING_FILE`.
The `v2-ci.yml` pinned RAUC build reads `manifests/rauc-deb-versions.txt` and
rejects a malformed version, SHA-256 or release URL with a named `::error::`
before caching/building; `tests/rauc-transition-contract.test.sh` executes that
actual step against valid and malformed pins.

**RAUC `bootloader=custom` must NOT carry RAUC-native `boot-attempts` — the
custom backend owns the counters** [EXISTS — fixed 2026-08-29]

Trixie's RAUC 1.13 rejects `bootloader=custom` plus `boot-attempts=<N>` while
loading `system.conf`: `Configuring boot attempts is valid for uboot or barebox
only (not for custom)`. On both RK3588 images this made `rauc.service` exit 1
before acquiring `de.pengutronix.rauc`; every `rauc status` then waited for the
system bus's 25-second activation timeout, and the board stayed `degraded`.

All custom writers omit the key: the authoritative
`mkosi/platform/boot/install-boot.sh`, the committed
`mkosi/runtime/rauc/system.conf`, `mkosi/customize/rauc-setup.sh`'s
self-contained fallback, the runtime postinst fallback, and the retained x86
custom harness writer. No substitute RAUC key is required. Attempt counting
remains entirely in the FAT boot record, U-Boot selector,
`ceralive-boot-state`, and `ceralive-rauc-boot-adapter`; those mechanisms are
unchanged and still default to three attempts. All six system.conf writers,
including x86 GRUB, declare the persistent raw cert-rotation slot; the contract
discovers them by active `bootloader=` and rejects an absent cert slot, missing
rootfs slots, custom boot attempts, or persistent ForceIPv4 by filename.
`tests/real-rauc-contract.sh` installs a signed cert-rotation payload into a
file-backed fixture with a re-signed, host-safe hook; it does not rotate host
certificates or touch a board. The existing negative control still proves real
RAUC rejects custom `boot-attempts`.

**Update-system carrier [PARTIAL — integration branch, not a shipped image].**
All six system.conf writers keep the Todo-17 rootfs/cert-rotation/custom-backend
contract and additionally set persistent `data-directory=/data/ceralive/rauc`,
`activate-installed=false`, and `[streaming] sandbox-user=ceralive-ota` with
`send-headers=boot-id;transaction-id`. Base `users.sh` installs the sysusers
declaration and creates the no-home/nologin account; runtime installs tmpfiles
for RAUC metadata (0700 root) and update state (0750 root:ceralive). The
build-generated `/usr/lib/ceralive/update-capabilities.json` records the real
OTA and `_apt` UIDs and advertises all eight schema-1 features only after the
complete origin-protection pin file passes the independent authority check:
`rauc-verity-streaming`, `rauc-activate-on-shutdown`, `slot-sync`,
`origin-protection`, `apt-all-packages`, `reprune-hook`, `apt-credentials`,
`transport-uidrange`. The matching image mechanisms and CeraUI consumers have
landed on their integration branches; earlier built drill candidates still carry
the old empty array and are not qualified by this source change. Both new OS and
cert-rotation bundle producers now emit verity; the OS image is adaptive
(`block-hash-index`) and exactly 4096 MiB.
All six system.conf writers install and wire `/usr/lib/rauc/ceralive-post-install`:
each written rootfs gets its ext4 label from that partition's own live GPT
PARTLABEL, and a missing label aborts the installation. The certs slot is skipped.
`bundle-formats=-plain` remains absent for historical local-bundle compatibility,
not as a fallback producer path. Manual
`ceralive-update` remains a bench/recovery path only: HTTPS requires a verity
bundle, installs under the shared lock with the stream guard, and leaves the
inactive slot staged (not automatically boot-selected). New images built from
this branch carry the complete advertised contract; release/board verification
remains separate.
Guards: `tests/rauc-transition-contract.test.sh`,
`tests/update-capabilities.test.sh`, `tests/kernel-config-fragment.bats`, and
the file-backed real-RAUC service contract.

<a id="verified-local-slot-mirror"></a>

**Verified local slot mirror (`ceralive-slot-sync`, task 26) — a local rsync
mirror of the healthy booted slot onto the other, lagged one, entirely outside
`rauc install`** [EXISTS — artifact code-complete; the original later-task note referred to
CeraUI orchestration, now covered by [Update Paths](../../README.md#update-paths--unified-orchestrator-image-qualification-partial)]

`/usr/libexec/ceralive/ceralive-slot-sync` closes a gap RAUC's own A/B model
cannot see: RAUC only knows about a slot it wrote through `rauc install`, so an
apt package update on the BOOTED slot (the software-update path CeraUI's
`system.startUpdate()` drives) leaves the OTHER slot silently stale — and if
that stale slot is ever activated (rollback, a bench A/B flip, an operator
mistake), it boots an old, unpatched image. `check` is read-only and takes no locks. Exit 0 means it
reported a diagnostic, not that a copy can proceed. Inspect `would_refuse` and
`refuse_reason` (first reason); network and selector checks have no separate JSON fields.
A later `run` can refuse with exit 75 even after a successful diagnostic.

`run` takes `/run/lock/ceralive-update.lock`, then
`/var/lib/dpkg/lock-frontend`, then `/run/lock/ceralive-rauc-activate.lock`
(all nonblocking, in that order, held for the
whole operation). Busy locks refuse admission. Core refusals include: `/run/ceralive/partlabel-guard.failed` present, `dpkg --audit`
non-empty, RAUC `Operation` != idle (`busctl get-property … Installer
Operation`), the OTHER rootfs-class slot installed-but-not-activated (a genuine
pending OTA must never be silently overwritten), `rauc-hawkbit-updater.service`
active, or `healthy-state.json` (todo 27) not matching the current boot_id +
dpkg status sha256 + build_id — the G3 lagged-mirror gate: only a state that has
already survived a reboot and the boot healthcheck may ever be mirrored.
Invalid kernel state or a kernel in `staging`, `staged`, `armed`, `activating` or
`activated` also blocks the mirror. Unreadable network evidence fails closed.
With a saved autoconnect Wi-Fi station, require a usable IPv4 default route on an
up link other than a hotspot, mesh or ad hoc interface. Ethernet can qualify.
Without such a saved station the route is not required.

Outside native GRUB, `boot.scr` must import the version-3 record, the record must
be readable as version 3 and BOOTED must appear in its order. Slot-sync rechecks
that order after marking OTHER bad and refuses to write while OTHER remains listed.
Native GRUB instead clears the target OK bit; its order need not change. This exception
does not relax the kernel stager's selector requirements.

The receipt must identify the booted slot. If a booted overlay exists it must
carry a complete, consistent confirmed identity matching the running release
and installed version before either writer revokes OTHER.

The OTHER slot's device and name are resolved from `rauc status --detailed
--output-format=json`, never a hardcoded PARTLABEL — RAUC's JSON shape nests
each slot as `{"<name>":{"class",...,["bundle"],["installed"],["activated"],
"status"}}`. A missing activation, an activation older than the install, or
an outstanding kernel marker prevents copying over a waiting update. Locked
writers can retire a named OS marker once RAUC shows no waiting install.
RAUC 1.15.2 also emits `slot_status.bundle` within each slot: the parser first
isolates the `slots` array, enumerates only its immediate slot keys, and uses
recursive balanced-object matching to retain complete slot objects at any depth.
The verbatim Rock 5B+ RAUC 1.15.2 capture in
`tests/fixtures/rauc-1.15.2-rock-status.json` pins this alongside the older flat
fixture; neither nested `bundle` nor another sub-object key is a slot name.
The mirror itself is `rauc status mark-bad other`, best-effort unmount of the
source and target mountpoints left by a killed run, refuse if the target device
is still mounted or findmnt cannot be executed; e2fsck's own mounted-device
refusal is the second guard. Before repair, retire the previous receipt and
adaptive index and persist an invalid target overlay. Repair the unmounted target with `e2fsck -fy`, then mount the other slot rw,
`mount --bind` (never `--rbind`) the running root onto a source mountpoint,
`rsync -aHAXS --checksum --numeric-ids --delete --exclude-from=/usr/lib/ceralive/
slot-sync.exclude`, `sync`, a `dpkg --root=<target> --verify` vs `--root=<source>
--verify` comparison (IDENTICAL, not empty — this image legitimately modifies
conffiles) filtered through `/usr/lib/ceralive/prune-paths.list` when that
todo-29 file exists, unmount, `e2fsck -fn`, copy the confirmed overlay or its absence,
write `sync-receipt.json` (RAUC's own slot status keeps the OLD bundle version
for a slot this script wrote, so the UI and drills read the mirrored version
from this receipt instead), recheck both overlays and the journal, then
`rauc status mark-good other`.

Slot-sync and kernel staging load the mirror library and check for
`slot_mirror_copy_verify` before changing OTHER. A failed mirror stops the
transaction before receipt publication, kernel installation or mark-good.
Both roots must complete `dpkg --verify`. Compare sorted, pruned stdout only. Status 0
succeeds. Accept status 1 only with empty stderr and nonempty stdout made
up of RPM-format file findings (missing, mode or digest differences).
Check this before pruning. Any other status aborts, even if both roots
produce the same output. The target stays bad after a failed copy or check.

Pre-mirror repair accepts only e2fsck rc 0 or 1 (corrected); every other result
aborts before mounting or copying and leaves the target bad. This repairs the
orphan-list metadata left by a crash during dpkg that rsync cannot clear (F-B3,
Orange Pi Drill B). Both fsck phases log their outcomes; the final read-only `-fn` check
requires rc 0. SIGTERM during pre-repair terminates its process group and exits
143, just as during rsync, without marking the slot good. This correction is
host-tested only; re-running the physical drill on the fixed script is separate.
In e2fsprogs 1.47.2, rc 2/3's reboot bit is set only for a mounted root; it is
unexpected for this unmounted non-root target and must not permit mirroring.
findmnt also uses rc 1 for some inspection failures, not only an absent mount;
the guard does not promise to distinguish those cases.

The receipt's existing `image_version` reports the booted OS release from
`/etc/ceralive/os-release-version` (test seam: `CERALIVE_OS_RELEASE_VERSION_FILE`).
Only exactly one newline-terminated `YYYY.MINOR.PATCH` CalVer line is accepted;
absent, unreadable or malformed content falls back to the booted slot's RAUC
bundle version, never an invented version. The five keys, key order and two-space
format are unchanged: CeraUI's strict reader rejects additive keys. The receipt
file and its parent directory are fsynced across the atomic rename before
mark-good; persistence failures leave the target bad.

**The non-recursive bind mount is load-bearing for a second reason beyond
`/boot`.** `mount --bind` (never `--rbind`) exposes whatever is on the running
root filesystem's OWN ext4-level tree at a path a live submount currently
shadows — the FAT `/boot` (`mkosi/platform/boot/install-boot.sh:171-180`) is the
documented case, but the exact same mechanism is why the exclude list can safely
list `/dev/*` and still admit a handful of static device special files by
`--include=` (placed before `--exclude-from=` on the command line, since a plain
exclude-from file cannot itself express an include override): the non-recursive
bind never carries devtmpfs's LIVE population into the source view either, so
what rsync actually sees under `.../source/dev` is the same disk-backed content
`.../source/boot` exposes, not the running system's ephemeral device nodes.

**SIGTERM must kill the fsck/rsync child's whole PROCESS GROUP, not just its PID —
this was a real bug, found by the privileged test leg, not merely a review
finding.** `cmd_run` runs `rsync` under `set -m` specifically so the
backgrounded job becomes its own process-group leader; `on_sigterm` then sends
`TERM` to `-WORKER_PID` (the group), unmounts, and exits 143 leaving the target
slot exactly as bad as `mark-bad other` left it at the start. Killing only the
single PID looked correct in review and in a fast unprivileged stub test, but
real `rsync` (and the test's own sleep-based stub) forks a child that inherits
the script's open flock'd lock fd — killing only the parent orphans that child,
which then keeps the lock held for as long as it happens to keep running,
producing a spurious `update-lock-busy` refusal on the very next invocation.

Tests: `tests/slot-sync.test.sh` — core, kernel, network, selector and three-lock refusals,
the `check` JSON shape, the dpkg-verify comparison (either check failing or
a mismatch aborts, identical
non-empty passes, a prune-paths.list-matched difference is a non-issue), the
mark-bad-before-mark-good ordering, target repair (rc 1 recovery, rc 2/3/4/8
failure, mounted/command-error refusal), stale-mount recovery and busy-mount
refusal, SIGTERM during repair and rsync, and the shipped
`--checksum` invocation proven against a same-size/same-mtime/different-content
file — all unprivileged, `default-shell`. A second, internally-gated leg
(`CERALIVE_RUN_REAL_SLOT_SYNC_CONTRACT=required|skip`, default `skip`, same
shape as this repo's other real-* contracts) drives a REAL loop-mounted ext4
target left mounted by a previous run through the real script with real
`mount`/`rsync`/`e2fsck`/`findmnt`, proving stale-mount recovery,
xattr/ACL/file-capability/hardlink/sparse-file preservation and the
hidden-ext4-under-a-non-recursive-bind trick in isolation first. It needs root
or passwordless sudo plus `losetup`/`mkfs.ext4`/`setfacl`/`setcap`/etc, which
this repo's own dev host lacks (`sudo -n true` fails here too, same as the
Todo-17/21 precedent) — it was run and passed inside a disposable privileged
Debian trixie container, the same technique `tests/real-rauc-contract.sh` uses.

**RAUC 1.8 needs a DUAL-EKU signing leaf, `unsquashfs`, and `mkfs.ext4` on the
device — else OTA is 100% broken** [EXISTS]

The device runs Debian bookworm's `rauc 1.8-2`. `rauc install` (the config-driven
path the MANUAL `ceralive-update` script uses — NOT CeraUI's
`system.startUpdate()`, which is the apt package path; see the OTA-during-stream
guard KEY FACT for the three separate update paths) failed on real
Rock 5B+ hardware in three stacked ways, all fixed here. A REAL, complete,
end-to-end OTA install with all three fixes combined has now been PROVEN on
physical Rock 5B+ hardware: signature verified, manifest checked, slot B was
written, the bootloader switched to it, and the new slot rebooted healthy.

- **Signing leaf EKU.** RAUC's `check-purpose=codesign` / X.509 key-usage support
  landed in **rauc 1.9** (March 2023); 1.8 predates it entirely — its
  `-C`/`--confopt` CLI flag does not exist and a `[keyring] check-purpose=codesign`
  line in `system.conf` is ignored. So 1.8's `CMS_verify()` falls back to OpenSSL's
  default `smime_sign` purpose, which rejects a **codeSigning-only** leaf with
  `Verify error: unsuitable certificate purpose`. The dev/CI leaf
  (`tests/generate-dev-rauc-pki.sh`) now carries a **dual EKU**
  `emailProtection,codeSigning`: `emailProtection` satisfies 1.8's unconfigured
  `smime_sign` default (install succeeds), `codeSigning` keeps forward-compat with a
  future rauc ≥1.9 `check-purpose=codesign` upgrade (and the modern CI/local `rauc`
  1.15.2 strict path). CA certs (root/intermediate) intentionally carry NO EKU per
  RAUC's own docs — do not add one. The build-time self-check in
  `build-bundle.sh::verify_openssl_bundle()` was `openssl cms -verify -purpose any`
  (accepts anything) — materially weaker than the device, which is why the bug
  shipped silently; it is now `-purpose smimesign`, reproducing rauc 1.8's default
  purpose (same OpenSSL error) so a single-purpose leaf fails at build time.
  Structural guards: `generate-dev-rauc-pki.sh`'s `validate_fixture()` asserts the
  leaf carries both EKUs, and `verify_openssl_bundle()` now fails a single-purpose
  leaf.
- **`unsquashfs` runtime gap.** Even with a verified signature, `rauc info`/`install`
  next fails `Failed to start unsquashfs: ... No such file or directory` — `rauc`
  shells out to `unsquashfs` to extract the plain-format bundle manifest. Build-time
  `mksquashfs` runs on the HOST/CI, so this runtime-only gap was invisible.
  `squashfs-tools` is now in `shared.list` (standard bookworm `main` — no new trust
  source). Guard: `mkosi-image-contract.bats` "squashfs-tools is installed so rauc can unsquashfs
  bundles".
- **`mkfs.ext4` runtime gap.** After signature and manifest checks pass, RAUC's
  slot-write phase shells out to `/sbin/mkfs.ext4` from `e2fsprogs` to format the
  target ext4 slot before copying in the new rootfs image. Without it, the real
  Rock 5B+ install reported exactly: `LastError: Installation error: Failed updating slot rootfs.1: failed to start mkfs.ext4: Failed to execute child process 'mkfs.ext4' (No such file or directory)`. Build-time tooling never needed
  `mkfs.ext4`, so this runtime-only gap was invisible. Adding `e2fsprogs` made the
  REAL end-to-end install complete successfully, activate slot B, and boot the
  fresh slot healthy; guard: `mkosi-image-contract.bats` "e2fsprogs is installed so rauc can
  format ext4 slots".

**Origin protection is PER PACKAGE NAME, one manifest drives build-time
RemoveFiles= AND the on-device reprune hook; stable-channel credentials delivery
is done (2026-10-19, update-system-overhaul)** [PARTIAL — integration
branch, not a shipped image]

The former `Package: * / Pin: origin apt.ceralive.tv / Pin-Priority: 990`
wildcard — which pinned every future apt.ceralive.tv publication sight-unseen —
is retired. `manifests/first-party-apt-names.txt` is the single list of every
package name CeraLive publishes; both apt-preferences writers
(`mkosi/customize/apt-ceralive-repo.sh::install_apt_preferences` and its
dual-track twin `mkosi.images/runtime/mkosi.postinst.chroot::
setup_ceralive_repository`, the one `./build` actually runs) generate
`/etc/apt/preferences.d/ceralive-origin` from it: per name, `Pin: origin
apt.ceralive.tv / Pin-Priority: 990` FIRST, then `Pin: origin * /
Pin-Priority: -1`. APT uses the first matching specific stanza: our archive
gets 990 when present, while Debian AND every other origin's same-name version
gets -1 even if ours has no candidate. The origin wildcard matches archive
hosts, not the installed version (`Pin: version *` AND `Pin: release *` both
pinned the installed 10.0 to -1 in the real offline APT fixture, leaving
`Candidate: (none)` despite our 2.0 at 990). This does not scope a wildcard package
name or affect unrelated Debian packages. A priority below 1000 never silently
downgrades a newer installed version. The name list is forwarded
base64 (`CERALIVE_FIRST_PARTY_NAMES_B64`, `PassEnvironment=`) — a subimage
chroot cannot read a path above `$SRCDIR`, the same constraint documented for
`manifests/target-release.env` above.
Both writers normalize whitespace-prefixed blank/comment lines identically for
validation and emission. They compare the forwarded input against an independent,
reviewed `mkosi/runtime/first-party-origin-names.txt` set; the Docker APT contract
also derives that authority from the first-party .deb pins plus every active
RK3588 row whose source URL is a `github.com/CERALIVE/<repo>/releases/download/`
asset. Package-name prefixes do not establish ownership: tsukumijima/Radxa
rows stay third-party, even when named `rockchip-*`; commented rollback rows
are not active. A scratch-manifest mutation adds a new CeraLive package without
updating the authority and requires rejection, while a new third-party row
must pass. Missing, extra, duplicate, malformed and empty names fail before
the pin is published, with the offending name in the diagnostic. The capability
writer verifies the complete 990/-1 pin file before advertising
`origin-protection`/`apt-all-packages`. Adding a package requires updating its pin,
the forwarded list and the reviewed authority together; the valid 18-name pin
payload remains byte-identical.

**The RemoveFiles= single-source mechanism — the central design decision.**
`manifests/prune-paths.list` (one glob per line, `#` comments) is the ONE
source for three consumers, and getting the FIRST one working was the actual
hard problem: `RemoveFiles=` is a plain mkosi `[Content]` setting with no
script hook and no `${VAR}` expansion (PATH-typed settings expand `${VAR}`;
`RemoveFiles=`, metavar `GLOB`, is a bare string list and does not — verified
against mkosi's own `config_make_list_parser()`, `parse=str`, no
`expandvars`). So a subimage's `RemoveFiles=` cannot be made to read a file
`AT PARSE TIME` by any mkosi-native mechanism. The resolution is mkosi's own
documented "local configuration" convention: `lib/stages/mkosi.sh::
generate_prune_local_conf()` runs at the top of `stage_mkosi()` (real builds
only — `DRY_RUN` exits before this stage), reads the manifest via
`lib/shared/prune-paths-lib.sh`, and writes a GITIGNORED
`mkosi.images/runtime/mkosi.local.conf` with `[Content]\nRemoveFiles=<csv>`.
The CSV reader propagates a missing-manifest error, and generation returns
non-zero before creating either the output or a temporary file. An existing
empty manifest remains a valid empty policy.
The file exists ONLY while the owning mkosi invocation runs: before any fetch
or DRY_RUN, the orchestrator removes a stale copy only if its complete four-line
generated signature matches; a symlink, malformed file or operator config is
refused untouched. A shared lock serializes this config across board builds.
EXIT/INT/TERM cleanup and post-invocation cleanup remove only the owned inode
with unchanged content, including on a failed mkosi invocation. The existing
ERR trap remains responsible for reporting build failures. A standalone mkosi
call after any completed build sees no generated config.
mkosi's own cascade rule for list-type settings is "merged by appending the
new values to the previously configured values" (mkosi.1.md), verified against
the REAL pinned mkosi (`tests/prune-paths-removefiles.test.sh` Part C, with a
mutation-proof leg: a RemoveFiles= key mis-sectioned into `[Match]` is
correctly NOT merged) — so this file ADDS the manifest's globs to, and can
NEVER replace, the runtime layer's hand-maintained Mesa/LLVM globs.

**Deliberately narrow content, for a reason `tests/mkosi-contract.bats` already
enforces.** `manifests/prune-paths.list` carries ONLY the locale/i18n strip
(`/usr/share/locale/*`, `/usr/lib/locale/locale-archive`) — safe at ANY layer,
including base/platform/runtime, because it is not update-alternatives
registered. The existing "the deferred prune runs at the final app layer only"
test refuses any `RemoveFiles=`/`rm -rf`/`find` touching `/usr/share/(doc|man)`
in base/platform/runtime — the doc/man appliance-payload strip stays exactly
where it already was, in the APP layer's own hardcoded
`prune_final_image_payload()`/`prune_package_docs()` (unchanged), which is
deliberately excluded from that same grep. Putting doc/man globs into the
runtime layer's generated `RemoveFiles=` would have reopened the exact
update-alternatives corruption bug documented above ("`WithDocs=no` corrupted
the update-alternatives database").

**Two more consumers, one on-device and one build-time, both reading the SAME
manifest rather than duplicating its content.** The runtime executor's new
`setup_prune_reprune_and_cache()` (called right after `setup_ceralive_repository`
in `main()`) decodes `CERALIVE_PRUNE_PATHS_B64` (same base64-forwarding idiom)
into `/usr/lib/ceralive/prune-paths.list` on the device — the exact path
`ceralive-slot-sync.sh`'s dpkg-verify filter (task 26, above) already reads —
and installs `/usr/libexec/ceralive/ceralive-reprune` (`mkosi/runtime/
ceralive-reprune.sh`) as a `DPkg::Post-Invoke` hook
(`/etc/apt/apt.conf.d/80ceralive-reprune`), so a future apt transaction that
reintroduces a pruned path (e.g. locale files shipped by an upgraded
dependency, once Todo 35's apt-all-packages capability lands) gets re-pruned —
"keeps prunes across upgrades" without ever using `dpkg --path-exclude` (which
this project cannot use, for the exact reason `WithDocs=no` above already
documents). The hook NEVER fails the apt transaction it rides on: every step is
best-effort, logged, and the script always exits 0
(`tests/reprune-hook.test.sh` Part B4 drives an unremovable/nonexistent target
through it and asserts exit 0). The app layer's `prune_package_docs()`
ADDITIONALLY applies the same on-device `/usr/lib/ceralive/prune-paths.list`
(read directly — the app layer already inherited the runtime layer's rootfs via
`BaseTrees=%O/runtime`, so no env var is needed at that layer) — redundant with
the runtime layer's own build-time prune at that point, which is exactly the
proof that one manifest drives every consumer rather than three copies of the
same glob list.

`/etc/apt/apt.conf.d/81ceralive-cache` sets `Dir::Cache::archives
"/data/ceralive/apt-archives/"` (+ tmpfiles.d creating that dir and its
`partial/` subdir), so downloaded `.deb`s persist across reboots and future
software updates instead of the rootfs slot's own (small, RAUC-swapped)
`/var/cache/apt/archives`.
The runtime layer downloads `shared.list` BEFORE it writes that file, so those
packages land in the slot's `/var/cache/apt/archives`, and the app layer inherits the
redirect: a bare `apt-get clean` there cleans the `/data` path and exits 0. The app
layer's `clean_apt_archives` therefore names `/var/cache/apt/archives` explicitly and
fails the build if a `.deb` remains (`tests/app-apt-archives-clean.test.sh`).
The same layer removes the build's apt/dpkg/alternatives logs from `/var/log` after its
last transaction (`drop_build_package_logs`, `tests/app-build-logs-dropped.test.sh`):
nothing reads them, and first boot would otherwise seed them onto `/data/log`.

**Third-party RK3588 MPP runtime joins the kernel-freeze hold set — gated on
RESOLVED package membership, never a blind architecture check.**
`freeze_boot_packages` (the Kernel Freeze KEY FACT below) now also holds
`librockchip-mpp1`, `rockchip-multimedia-config` and `libv4l-0` — third-party,
never CeraLive-owned, so this does not touch `CERALIVE_NEVER_FREEZE_PKGS`.
Deliberately NOT gated on `ARCH` (every existing fixture in
`tests/kernel-freeze-guardrails.test.sh` never sets `ARCH`, so an `ARCH`-based
gate would have silently added these names to EVERY existing test's `declared`
set and broken the whole 700-line suite under its own
"declared-but-not-installed dies when `INSTALL_BOOT_BSP=1`" fail-closed rule —
found and fixed before it shipped). The real gate is membership: `[[ "
${GSTREAMER_RUNTIME_PACKAGES:-} " == *" rockchip-multimedia-config "* ]]`,
checking the SAME family-manifest-resolved env var `bsp_names`
(`lib/stages/partition.sh`) already keys its own MPP classification on — so the
hold only ever fires on a build that actually resolved these packages into its
platform-layer install set, and is a clean no-op (never a false die) on any
build (including x86, and every pre-existing test fixture) that did not.
`librga2-ceralive` is deliberately EXCLUDED from this set even though it is
ALSO in `gstreamer_runtime_packages` — it is OUR OWN fork (platform-layer
URL+SHA pin, see the "CeraLive librga stays a platform-layer URL+SHA swap"
section) and must stay apt-updatable, unlike the genuinely third-party MPP
runtime/config-glue/generated-compat trio.

**`ceralive-apt-credentials` — wired; channel availability is a separate gate.** Its exact
`1.0.1` package pin, Architecture: all fetch allowance, partition classification,
and app-layer `RUNTIME_APP_PKGS` install are now present. The separate
`apt-credentials:` registry block pins `apt-credentials-v1.0.1` from the
`apt-worker` repository; the Worker's own `apt-worker: pin: latest` block is
unchanged. `DRY_RUN` can list the pinned package without fetching it. The
GitHub release is published. The earlier `1.0.0` was served on beta. The
authenticated catalog refresh still does not verify APT-channel availability on
its own; that was established separately. **Stable credentials receipt
(2026-10-19):** `1.0.1` was promoted to stable and the stable index reindexed
(apt-worker workflow runs 39205229168 promote and 39205527486 reindex, both
success; the reindex verified the served `ceralive-apt-credentials_1.0.1_all.deb`
on both architectures). Both bench boards then had `ceralive-apt-credentials
1.0.1` installed, the `/__tls-probe` check with the installed certificate
returned `certVerified:true`, and a request without a certificate was refused
with 403 (the Rock 5B+ probe needed IPv4, it has no IPv6 route). This is a
package install on the running boards, not a fresh image build. The
runtime executor no longer decodes CI's `APT_CLIENT_*` key into the image;
build-time first-party fetch authentication still uses those CI inputs. The
package's postinst owns the device APT TLS config and `_apt`-readable key under
`/usr/share/ceralive/apt-credentials/`. hawkBit provisioning prefers that pair,
using `/etc/apt/certs/client.{crt,key}` only if both package files are absent.
The authenticated `--refresh` now records the release as the ninth component;
previous catalogs without its row remain valid only for regression comparison.
The refreshed catalog and selected pins passed the currency check while CeraUI
was at its released `v2026.9.4` pin (superseded 2026-11-05: the tree now pins
CeraUI `v2026.11.0`; its release catalog refresh remains a separate final
commit). Historical credentials fixtures remain
at `1.0.0`; only the live DRY_RUN expectation follows the new image pin.
No new image built from these pins is claimed by this paragraph.

Guards: `tests/prune-paths-removefiles.test.sh` (the central RemoveFiles=
mechanism, proven against real mkosi with a mutation leg),
`tests/reprune-hook.test.sh` (device script + writer wiring),
`tests/kernel-freeze-guardrails.test.sh` Parts B3b/B3c (MPP hold, both
directions), `tests/apt-preferences-baked.test.sh` +
`tests/package-contract.bats` §22 (per-name origin pin, both tracks),
`tests/mkosi-contract.bats` (prune_package_docs manifest consumption; the
final-app-layer-only doc/man exclusion is unaffected).

**Production source PKI and the Actions secret are distinct copies, and the
secret has been rotated to match.** The locally provisioned
`cert-work/rauc/leaf-signing.pem` already carried both EKUs and chained under its
existing root for `smimesign`, so no new leaf or CA was needed. The scheduled
audit reads `RAUC_RELEASE_PKI_TAR_B64` from Actions, and run 35902300468 failed
its S/MIME check because that secret still held a pre-2026-07-18 codeSigning-only
leaf. The audit now checks the supplied signer before the expensive build; the
pre-rotation secret was rejected by that gate in run 35908288341 with the same
`unsuitable certificate purpose`. `RAUC_RELEASE_PKI_TAR_B64` was then rotated to
the current production PKI — root and intermediate byte-unchanged, leaf
reissued with `emailProtection, codeSigning` — and the audit passed twice
consecutively (runs 35908389533 and 35911623365 at `6614ada`).

**The debug package delta is VARIANT-keyed, and it shares a filename suffix with
the FAMILY deltas — so every directory glob had to be taught the difference** [EXISTS]

`CERALIVE_DEBUG_IMAGE=1` now selects a package set as well as an access posture.
`manifests/packages/development.delta.list` carries 18 packages including `ffmpeg`,
not PulseAudio. `lib/orchestrate.sh` appends the delta to `$SHARED_PACKAGES` **only**
on the debug branch. With the flag unset or `0`, production uses `shared.list` plus
`<family>.delta.list`. The 48-package count was the historical Todo 31 baseline.

**The trap, and it is the whole reason this is a KEY FACT.** The file is keyed on
the BUILD VARIANT, not on a board family, but it keeps the `.delta.list` suffix
because it is literally the same format. Three places globbed
`manifests/packages/*.delta.list` as a DIRECTORY — `lib/parity-check.sh`'s expected
set, `tests/realhw-suite.sh`'s synthesized dpkg status, and the contract suites' own
`make_parity_rootfs` fixture. Left alone, each would have folded the 18 debug
packages into the PRODUCTION contract, so `parity-check.sh` would `die` at the
`[7/9]` gate on a **correct** production image for "Debian packages MISSING:
python3 strace tcpdump …" — and the fixture would have hidden it by declaring
those same packages installed in the synthetic rootfs, which is how a leak like
this passes its own test suite.

All three now select their files through `lib/common.sh::runtime_pkg_list_files`,
which skips the debug delta by name and re-appends it only when the flag is set.
**A new consumer must use that helper**; a fresh `*.delta.list` glob silently
reintroduces the leak. `tests/parametric.sh` names `rk3588.delta.list` and
`x86_64.delta.list` explicitly and is unaffected;
`tests/package-migration-coverage.sh` globs deliberately, because it builds an
ACCOUNTING set (does a legacy package have *a* v2 home?) rather than an install
set.

Two ordering/naming facts that are load-bearing:

- **The flag is normalized and validated in `main()`, before `[1/9]` resolves the
  package set** — not in `run_mkosi_build()` at `[6/9]`, where it used to live. The
  package set now depends on it, so `CERALIVE_DEBUG_IMAGE=yes` must abort rather
  than quietly resolve a PRODUCTION set and fail three stages later at mkosi.
- **`development` must never become a board family.** The family lookup is
  `${FAMILY}.delta.list`; a `manifests/families/development.yaml` would let a board
  pull the debug set through the ordinary production path.

**Both diagnostic routes stay, and they are not redundant.** The `debug-toolset`
sysext add-on is untouched and remains the FIELD route — installed at runtime, over
the network, on an ordinary production image, no reflash. The delta is the BENCH
route — baked in so a developer debugging the boot / first-boot window has the tools
before any network or add-on manager exists. `lib/build-feature-sysext.sh` reads a
`--deb-staging` tree and no package `.list` at all, so it is completely unaffected.
The original goal of matching toolsets does not override the PipeWire exclusion.

**On-device BUILD tooling is still refused, in both variants.** `removed.md` §(e)'s
compiler/VCS/runtime entries (`build-essential`, `cmake`, `gdb`, `git`, `nodejs`,
`valgrind`, `linux-headers-*`, …) are deliberately NOT in the delta: nothing is
compiled on a CeraLive board, and a debug image whose only difference from
production should be diagnostic must not become a materially different system.

**Historical Bookworm delta:** `pulseaudio` was included for compatibility with
the add-on and stayed inert without a user session. Do not enable it system-wide.
The current Trixie delta excludes it because it conflicts with `pipewire-alsa`.

Guards: `tests/package-contract.bats` §30 (15 tests — the exact 18-package content, zero
duplication against `shared.list` or either family delta, the production selection
pinned to shared+family only, the debug selection adding *exactly* the delta and
removing nothing, a real `parity-check.sh` run against a production-modelled rootfs
plus the inverse leg proving it DEMANDS the delta under the flag, the
no-bare-glob structural guard, the validate-before-resolve ordering, the
PassEnvironment propagation, the retained password/ssh/marker behaviour, the
untouched add-on, and the absent `development` family). Mutation-verified: deleting
the name-skip in `runtime_pkg_list_files` fails 5 of them.

**Image size gate — BLOCKING at 3.5 GB on RK3588 (1.5 GB on x86), at `[6c/9]`** [EXISTS]

`lib/measure-size.sh` runs at `[6c/9]` between tar emit and parity for full device builds.
Dry runs never reach it; parity without boot BSP warns and skips. Non-shipping kernel variants
report only. A debug package delta alone skips only the relative comparison. Exceeding the absolute
limit on a releasable kernel aborts before `.raw` or `.raucb` output. The threshold is post-slim (locale strip, final apt-cache cleanup,
appliance payload pruning, and the Mesa software-GL prune below already applied).
See [`docs/size-notes.md`](../size-notes.md) §10 for the wiring and the
levers used to reach it.

The v2 non-debug, production-label candidates measured `rock-5b-plus`
2,730,854,400 B and `orange-pi-5-plus` 2,729,502,720 B from real rootfs tars,
both under 3,500,000,000 B. These are **development hardware candidates** with
an unreleased CeraUI PR-head override, not production image qualification.
The old wet vendor-BSP builds measured 1,412,259,840 B and 1,418,792,960 B
against the retired 1.5 GB RK3588 ceiling; they were ~70-76 MB over before
the Mesa software-GL prune. That ceiling was never raised to accommodate an
overage; the later 3.5 GB policy is for full-firmware adoption.

**For three releases this "blocking" gate had never once run against a real
image** — and that is why the overage shipped. `orchestrate.sh` had no measurement
stage at all, and the only live caller was `v2-ci.yml`'s *"rootfs size gate
(blocking)"* job, which measures a **synthetic 4 KB tree**. A job that can only ever
measure 4 KB cannot fail on a 1.57 GB image, so the README/AGENTS claim that the
gate "runs after every build" was aspirational until `[6c/9]` landed. Properties
worth knowing before editing it:

- **Not arch-gated.** Every shipped board carries a non-null `rootfs_bytes_max`,
  `x86-minipc` included. Gating on `arm64` would exempt the one board whose size has
  never been measured — the exact shape of the original defect.
- **`INSTALL_BOOT_BSP=0` is skipped, LOUDLY.** A kernel-less parity rootfs is not
  the shipped image, so measuring it is a vacuous pass; the skip logs a `log_warn`
  naming the reason rather than passing quietly.
- **`DRY_RUN=1` never reaches it** — the orchestrator `exit 0`s at `[5/9]`. This is
  placement, not a condition, so the PR gate (which is DRY_RUN plan-only) still
  cannot see this stage. Same blind spot as `[6b/9]`: every fix here needs a static
  guard.
- **A NON-SHIPPING kernel variant is MEASURED and REPORTED, never aborted — and the
  test is the release guard, not a name.** The ceiling governs a shippable artifact,
  and `ci/check-release-variant.sh` is the existing authority on whether a variant
  can ever be released (it decides by PROPERTY — the variant's fragments turn on a
  `forbidden-symbols.list` symbol — so a renamed or future debug variant is covered
  automatically). When that guard REFUSES the resolved `KERNEL_VARIANT`, `[6c/9]`
  still runs `measure-size.sh` and still prints the number, but withholds the abort.
  This is not hypothetical slack: the first real `--variant edge-test` build measured
  **1,665,290,240 B** against the 1.5 GB ceiling — production `edge` on the same
  commit was 1,435,555,840 B, so KASAN + lockdep + the debug package delta account
  for ~219 MiB — and failing it would have blocked the whole Wave-8 negative-path QA
  campaign to protect a fleet the artifact is structurally barred from reaching.
  **It FAILS CLOSED**: an unset guard path or an unset variant enforces the budget,
  so the production path is untouched and cannot be exempted by omission. This is
  narrower than, and does NOT extend, the `CERALIVE_DEBUG_IMAGE=1` exemption on the
  RELATIVE baseline below — a debug image on a *releasable* kernel track is still
  held to the ceiling, exactly as that note says.
- **The budget rule has exactly one implementation.** The stage invokes
  `measure-size.sh` and propagates its exit status through `die`; it does not
  re-derive the comparison. The CI synthetic-fixture job is retained unchanged as an
  independent fast proof of the gate's own pass/fail legs — `[6c/9]` complements it,
  it does not replace it.

Guards: `mkosi-image-contract.bats` §10 "size-gate wiring:" — the shipped `[6c/9]` block is
extracted from `orchestrate.sh` and EXECUTED against synthetic KB-sized trees
(pass leg, abort leg, spy-proven silent-skip refusal, stage ordering, DRY_RUN
unreachability), plus a policy guard that RK3588 ceilings stay at or below
3,500,000,000 and x86 at or below 1,500,000,000.

**185.3 MB of Mesa software-GL is `RemoveFiles=`d — and the trixie migration
proved a version-PINNED prune glob fails SILENTLY** [EXISTS]

`gstreamer1.0-plugins-bad` hard-`Depends:` its way to `libgl1-mesa-dri`, whose
Gallium software rasterizer links LLVM's JIT, which links Z3. On trixie
(Mesa 25.0.7 / LLVM 19), measured in a real trixie arm64 container:
`libLLVM.so.19.1` (123,242,120 B) + `libgallium-25.0.7-2+deb13u1.so`
(35,012,296 B) + `libz3.so.4` (26,875,248 B) + `dri/libdril_dri.so` (133,304 B)
= **185,262,968 B** the device can never execute. `apt remove` is off the table —
it cascades into the plugin set cerastream needs — so
`mkosi.images/runtime/mkosi.conf` strips the files instead, on the same
`RemoveFiles=` key as the Task-19 locale strip, in the layer that installs
`shared.list`.

**The bookworm globs matched almost nothing on trixie, and nothing failed.** This
is the migration's sharpest finding, because the failure mode is a green build:
`libLLVM-15.so*` matched **0 files** (trixie's `libllvm19` names the real object
`libLLVM.so.19.1`; `libLLVM-19.so` is a 15 B symlink), and the Gallium megadriver
**left `libgl1-mesa-dri` entirely** for a NEW `mesa-libgallium` package as
`libgallium-<version>.so` at the library root, which no glob covered. The prune
would have recovered ~27 MB instead of ~185 MB, leaving ~158 MB of unreachable
payload and pushing both RK3588 boards (1,412,259,840 B / 1,418,792,960 B)
straight through the 1.5 GB `[6c/9]` gate.

- **The LLVM and Gallium globs are VERSION-WILDCARDED, and must stay that way.**
  `libLLVM*.so*` and `libgallium-*.so`, never a pinned version. Pinning is what
  broke them; and for `libgallium` wildcarding is mandatory rather than merely
  prudent, because its filename embeds the **full Debian revision**
  (`25.0.7-2+deb13u1`) — so any Mesa point release renames the file and a pinned
  name stops matching on a routine security update, silently.
  `package-contract.bats` §28 fails the build on any digit in an LLVM/Gallium
  prune glob's basename.
- **Unreachable, four ways — ON THE VENDOR TRACK. Read the scope, because the
  mainline track retired the first of the four reasons.** `libmali-valhall-g610-*`
  ships
  `/etc/ld.so.conf.d/00-aarch64-mali.conf`; the `00-` prefix sorts first, so
  `ld.so.cache` resolves `libEGL.so.1` / `libGLESv2.so.2` / `libgbm.so.1` to the
  Mali vendor stubs and Mesa's `libEGL_mesa`/`libgbm` — the two libraries that
  `dlopen` a DRI driver — are never reached. **On the `edge` variant libmali is
  no longer installed at all** (its `firmware_packages` drops it — see the KIOSK
  STACK entry), so Mesa IS reachable there and `dri/panthor_dri.so` is a real
  driver for a real GPU rather than a software rasterizer. The prune nonetheless
  stays exactly as it is on both tracks, for a reason that survives the change:
  **no base-image component consumes GL on either track** (cerastream
  instantiates no GL element; of 263 shipped plugins only `libgstnvcodec.so`
  links `libgstgl`, and `libgstopengl.so` is not installed). The one component
  that DOES want GL is the optional, inert-by-default Cog kiosk add-on, and it
  therefore carries its own copy of precisely these four globs inside its
  `.raw` — nothing is shadowed, because the base has no file at those paths.
  Un-pruning on the mainline path instead was measured and rejected: +185 MB puts
  the `edge` image near 1.62 GB against a ceiling no board may raise. The one
  soname Mali does NOT override,
  `libGL.so.1`, loads its driver inside `libGLX_mesa` at GLX context creation, and
  the image ships no X server or Xwayland. The `objdump -p` chain is still closed
  end to end, with one NEW hop on trixie:
  `dri/libdril_dri.so` + `gbm/dri_gbm.so` -> `libgallium-*.so` ->
  `libLLVM.so.19.1` -> `libz3.so.4`, and nothing else needs any of the three.
  cerastream instantiates no GL element (its WebRTC preview tier is
  `webrtcbin`+`nicesrc`); of 263 shipped plugins only `libgstnvcodec.so` links
  `libgstgl`, and `libgstopengl.so` is not installed at all.
- **The DRI directory is no longer where the bytes are.** On bookworm it was ONE
  inode hardlinked 43 ways (the megadriver, 23.9 MB), so the glob had to cover
  the whole set or free zero bytes. On trixie those 56 entries are 55 real
  SYMLINKS plus a 133 KB `libdril_dri.so` loader shim, and the mass moved to
  `libgallium-*.so`. The `*_dri.so` glob is retained because it is still correct,
  but it is no longer the lever that matters.
- **The glob is `dri/*_dri.so`, NEVER `dri/*`.** `libva` resolves VA-API drivers as
  `<name>_drv_video.so` out of that same directory, so widening it would delete a
  future hardware video driver — exactly the `intel-media-va-driver-non-free` the
  x86 path needs. The `aarch64-linux-gnu` prefix additionally makes the entry a
  strict no-op on non-arm64 families.
- **Board-proven, during a LIVE stream.** On a Rock 5B+ the same paths were deleted
  from the running bench rootfs and the board rebooted: it boots, CeraUI answers on
  :80 and :443, a stream starts/stops cleanly with the same bonded-link count and
  the same uplink byte volume, `gst-inspect-1.0` still reports 264 plugins / 1548
  features, and no process maps `libLLVM`/`libz3`/a DRI driver/any GL object. `df`
  on that real ext4 rootfs dropped 157,634,560 B — a third independent measurement
  agreeing with the tar sums.

Guards: `package-contract.bats` §28 (entries present; the `dri/*` widening rejected; the
locale strip not clobbered by sharing the key; the packages never `apt remove`d).
Full ledger: [`docs/size-notes.md`](../size-notes.md) §9.

<a id="manual-stream-guard"></a>

**OTA-during-stream guard — refuses to update while a stream is live** [EXISTS]

**There are three defined update paths: CeraUI apt, capability-gated CeraUI OS,
and manual RAUC; this guard belongs to the manual path.** The legacy CeraUI button is the
**apt package** path: its `system.startUpdate` RPC reaches `startSoftwareUpdate()`,
which launches a detached `systemd-run` unit executing `/usr/bin/apt-get`. It does
**not** invoke `ceralive-update`; no caller of that script exists anywhere in the
workspace. On capable images CeraUI's OS agent also calls `rauc install` to
stage the inactive slot; released legacy images have no such capability.
`rauc-hawkbit-updater` is disabled and masked with no server configured, not
an automatic trigger. `/usr/local/bin/ceralive-update` is the MANUAL path, and it is
**inert by default** because `persistence.sh` seeds `update.conf` with an empty
`BUNDLE_URL` and the script refuses to run without one.

The pinned `rauc` 1.15.2 has streaming support, so a remote `plain` bundle is
rejected (`Bundle format 'plain' not supported in streaming mode`). The manual
script now admits HTTPS URLs for **verity** bundles, while retaining absolute
local paths for the existing plain OS and cert-rotation bundles. It holds
`/run/lock/ceralive-update.lock` across the guarded install and does NOT activate
the staged slot; activation belongs to the later idle-shutdown orchestration.
This is not an automatic update route or a CeraUI shortcut.

`/usr/local/bin/ceralive-update` (generated by
`postinst-lib.sh::setup_data_persistence`, run MANUALLY by an operator) installs
the RAUC bundle named by `BUNDLE_URL` in
`/data/ceralive/update.conf`. Before it touches RAUC it bails if any active unit
in its stream-guard list is running — `systemctl is-active --quiet` (so a
stopped OR not-installed unit reads `inactive` and never blocks). The list
**must** cover all three live-media units:
`cerastream.service` (encoder), `srtla.service` (bonding RECEIVER), and
`srtla-send.service` (bonding SENDER). The sender unit was missing — a device
mid-broadcast through the bonding sender could be updated out from under the
stream; the guard now checks `srtla-send.service` too. Don't drop the receiver
check: a single image runs either role. Unit proof: [runtime-services.bats](../../tests/runtime-services.bats) section 16 reconstructs this guard with stubbed `systemctl`, not an image boot.

**`/data` migration MUST seed the `public` frontend symlink — else `/` 404s** [EXISTS]

`postinst-lib.sh::setup_data_persistence` generates `ceralive-migrate-data`, whose
first-boot seeding loop copies the CeraUI working dir (`/opt/ceralive`) onto
`/data/ceralive` BEFORE the `/data/ceralive:/opt/ceralive` bind mount shadows it.
The CeraUI `.deb` ships the frontend static tree at `/var/www/ceralive` and an
ABSOLUTE symlink `/opt/ceralive/public -> /var/www/ceralive`
(`CeraUI` `build-debian-package.sh`). The loop MUST seed `public` alongside
`*.json`/`revision`: once the bind mount activates, `/opt/ceralive/public` is the
`/data/ceralive/public` entry, so if `/data` never got one the symlink is gone and
CeraUI serves the frontend from a missing dir — `curl http://<device>/` returns 404
while `/status` stays healthy (confirmed on real hardware). `cp -a` copies the
symlink ITSELF (never the `/var/www` asset tree — those stay on the rootfs so
image/OTA updates keep tracking); the loop's `[ -L ]` guards keep it symlink-aware
(a target-absent link isn't skipped as a source, an existing `/data` entry isn't
clobbered on a re-run / A-B swap). Because the link is absolute and `/opt/ceralive`
and `/data/ceralive` sit at the same depth, it resolves identically post-bind. This
is DISTINCT from the systemd ordering-cycle fixes — a content bug the graph check
cannot see. Offline guard: `tests/data-persistence-public-symlink.test.sh`
(static contract on the seeding block + a runtime reproduction that seeds a
synthetic tree and proves the symlink is preserved, resolves after the bind mount,
is idempotent, and never clobbers an existing entry). Wired into `run-tests`.

**`/etc/resolv.conf` MUST be the systemd-resolved stub symlink — else DNS is
totally dead** [EXISTS]

`postinst-lib.sh::configure_networking` writes
`/etc/NetworkManager/conf.d/ceralive.conf` with `dns=systemd-resolved`, so
NetworkManager DELEGATES DNS to systemd-resolved (forwards the DHCP-received
servers over D-Bus, never writing `/etc/resolv.conf` itself). systemd-resolved
only manages `/etc/resolv.conf` when that path IS the symlink to its stub
`/run/systemd/resolve/stub-resolv.conf`; on a plain regular file it reports
`resolv.conf mode: foreign` and stands down (its designed safety behavior). This
minimal mkosi rootfs never ran systemd-resolved's postinst trigger /
`dpkg-reconfigure`, so it ships `/etc/resolv.conf` as an empty 0-byte REGULAR
file — with delegation on and resolved refusing a foreign file, NOTHING ever
populates it and every glibc/`getent`/`curl` lookup fails with zero working DNS
despite a valid IP, gateway, and DHCP-supplied server (confirmed live on
hardware: `resolvectl status` shows the server + `mode: foreign`, `getent hosts
www.google.com` exits 2, and CeraUI logs constant `DNS timeout for
wellknown.belabox.net` / `Failed to resolve www.gstatic.com` health-check
failures). `configure_networking` now runs `ln -sf
/run/systemd/resolve/stub-resolv.conf /etc/resolv.conf` right after the
`dns=systemd-resolved` drop-in (same delegation contract); `-sf` is
force+idempotent, so it fixes the empty file, a stale link, or an
already-correct link, safe on every build and A/B slot swap. This is a content
bug the `systemd-ordering-cycle` graph check cannot see. Offline guard:
`tests/resolv-conf-symlink.test.sh` (static contract on the
`configure_networking()` body + a rootless-namespace runtime reproduction that
seeds the exact 0-byte-regular-file bug state, runs the real function, and proves
the result is the stub symlink — resolves through it, is idempotent, and
force-replaces a stale link). Wired into `run-tests`.

<a id="ceraui-build-stamps"></a>

**CeraUI's `revision`/`version` stamps follow the booted slot** [EXISTS]

CeraUI reads `revision` (its commit) and `version` (its CalVer) from
`/opt/ceralive`, which the `/data/ceralive` bind replaces on the device. Seeding
`revision` once left the first image's commit on screen after every OTA, next to
the new package version, and `version` was never seeded. The app layer
(`mkosi.images/app/mkosi.postinst.chroot::keep_ceraui_build_stamps`) keeps both in
`/usr/libexec/ceralive/ceraui-stamps/` with the `ceralive-device` version they came
from (`package-version`). Each capture removes the old marker, then every old
copy, and writes the new marker last, so a new marker only covers that capture's
copies. Failures log a warning and the build goes on; a failed capture leaves no
new marker, and if an old marker cannot be removed it stays and capture is
skipped. On every boot `ceralive-migrate-data` checks `revision` and `version`
independently. It links each name under `/data/ceralive` to its kept copy only
if that copy exists and the slot's installed `ceralive-device` matches the marker.
Both slots use the same link targets. For a missing copy or a package mismatch
(such as an in-place upgrade), migration removes links into the stamp directory
and checks regular files against
the md5sums of the installed package instance (`dpkg-query --control-show
ceralive-device md5sums`): the package's own file stays, a different one (a stale
seed, another slot's upgrade) goes. A stale file with the same bytes stays, which
is harmless. If a query fails, dpkg cannot name one installed instance, or its
md5sums have no single valid entry for the exact path, regular files are left alone and the row may
still show an older stamp. With that metadata present, the row shows the
installed build or falls back to the dpkg version. The boot side is non-fatal.
After rollback removes a stale revision, the next boot can try the legacy
`revision` seed again. A failed revision copy warns and continues to `public`
and stamp reconciliation. A failed JSON or `public` copy still stops migration.
Limit: rolling back to an image without this change leaves the links dangling
there (its seed loop keeps an existing link), and CeraUI falls back to the dpkg
version.
Offline guard: `tests/ceraui-build-stamps.test.sh`.

**Seven stock units must be MASKED (never merely disabled) — wait-online is not
boot readiness for an appliance that may establish links later** [EXISTS]

Root-caused on a shipped Rock 5B+ running the PRODUCTION vendor-BSP image on
2026-08-04. `systemd-analyze time` read **`3.925s (kernel) + 2min 2.744s
(userspace)`**, and the userspace half was almost entirely one unit that can never
succeed. Two more units failed on every single boot for structural reasons, and a
fourth blocked `multi-user.target` on an NTP convergence nothing waits for. All
four defects are stock-Debian defaults this repo never asked for; none is fixable
by a package removal, and — the trap that makes this its own KEY FACT — **none is
fixable by `disable_service` either.**

**The 2-minute stall: `systemd-networkd-wait-online.service`.** NetworkManager is
this image's only network stack; no `.network` file ships anywhere, so
`systemd-networkd` manages **zero** links while NM owns everything:

```
networkctl list       ->  lo / eth0 / wlan0 — all "unmanaged"
nmcli device status   ->  eth0  ethernet  connected

journalctl -u systemd-networkd-wait-online.service -b
  16:40:42  Starting systemd-networkd-wait-online.service...
  16:42:42  Timeout occurred while waiting for network connectivity.
  16:42:42  Failed to start systemd-networkd-wait-online.service
```

Exactly 2:00 — the binary's hardcoded default `--timeout=120s` — with the network
fully up. The cost is not the unit, it is `network-online.target`:
`systemctl list-dependencies network-online.target` shows BOTH
`NetworkManager-wait-online.service` and `systemd-networkd-wait-online.service`,
and a target only becomes active once EVERY ordering dependency has reached a
terminal state — **failure counts**. So the target waited on the slower of the two:

```
systemd-analyze critical-chain graphical.target
graphical.target @2min 2.707s
└─multi-user.target @2min 2.707s
  └─nginx.service @2min 2.593s +112ms
    └─ceralive-tls-firstboot.service @2min 2.357s +225ms
      └─ceralive-hostname.service @2min 1.366s +983ms
        └─network-online.target @2min 1.362s
          └─NetworkManager-wait-online.service @11.026s +8.261s
            └─NetworkManager.service @10.307s +714ms
```

The ~100-second gap between `NetworkManager-wait-online` finishing at **19.3s** and
the target activating at **2min 1.362s** IS the hidden networkd timeout — it does
not appear in the chain because the chain prints the slowest *reached* edge, not the
failed one. **This delayed the product itself, not just SSH:**
`systemctl show ceralive.service -p After -p Wants` carries
`ceralive-hostname.service`, which cannot START until `network-online.target`, so
the operator could not reach the CeraUI web UI on port 80 AT ALL for two minutes
after power-on.

**Why `disable` is the WRONG tool, and this is the load-bearing part.** Nothing in
this repo enables networkd. `/etc/machine-id` ships holding the literal string
`uninitialized` (14 bytes, confirmed in the built rootfs), so **every freshly
flashed board is a systemd FIRST BOOT and PID 1 runs `preset-all`** — which
re-applies the vendor presets over anything the build merely disabled. Worse,
Debian's own `90-systemd.preset` contradicts itself and loses:

```
enable systemd-networkd.service              # line 20
disable systemd-networkd-wait-online.service # line 38
```

The `disable` verdict is overridden, because `systemd-networkd.service`'s
`[Install]` carries `Also=systemd-networkd-wait-online.service` and `Also=` is
applied **unconditionally** by `enable`. That is why a preset that explicitly
disables wait-online still ships it enabled. `systemctl enable` REFUSES to act on a
masked unit, so a mask is the only build-time suppression that survives first boot —
and masking `systemd-networkd.service` **itself** (not just wait-online) is what
makes that `Also=` unreachable at the source. This is the same class of trap as
`configure_ssh_enablement` (where the base-layer preset means a production image must
actively disable, not merely skip the enable) — one notch worse, because here even an
active disable is not enough.

**Masking networkd does NOT touch interface naming.** The `.link` files
`install_interface_naming` writes are consumed by udev's **built-in
`net_setup_link`**, which lives in `systemd-udevd` and is a completely separate
mechanism from whether the networkd daemon runs. Wired roles and stock Wi-Fi
naming are unaffected. Do NOT widen this
to `NetworkManager.service`, `systemd-resolved` or `systemd-udevd`.

**The seventh mask is `NetworkManager-wait-online.service` itself.** Replacing
`nm-online -s` with `nm-online -q` fixed the optional-modem case but retained the
same structural defect for a board with no uplink at boot: the unit still waits
60 seconds and fails even though starting offline and connecting later is normal.
Debian's `NetworkManager.service` carries
`Also=NetworkManager-wait-online.service`, so merely disabling the waiter is not
durable; enabling NetworkManager or running first-boot presets can resurrect it.
The waiter is masked to `/dev/null`, while `NetworkManager.service` stays enabled.

**`systemd-machine-id-commit.service` fails forever because of OUR OWN bind mount.**
The obvious reading — "this image's `/etc/machine-id` is a plain file on the real
rootfs, so the unit is inert" — is wrong, and the unit's own condition proves it:

```
[Unit]
ConditionPathIsReadWrite=/etc
ConditionPathIsMountPoint=/etc/machine-id
```

A plain file would SKIP the unit silently. It ran and failed:

```
16:40:47  Starting systemd-machine-id-commit.service...
16:40:49  Main process exited, code=exited, status=1/FAILURE
16:40:50  systemd-machine-id-setup[426]: /etc/machine-id is not on a temporary file system.
```

…because `postinst-lib.sh::setup_data_persistence`'s generated
`ceralive-migrate-data` did `mount --bind "$DATA/ceralive/machine-id"
/etc/machine-id` to keep host identity stable across A/B slots. That bind mount
SATISFIED `ConditionPathIsMountPoint`, the unit started, and
`systemd-machine-id-setup --commit` then correctly refused because the bind SOURCE
is real ext4 on `/data`, not a tmpfs. The unit exists solely to persist a machine-id
an initrd generated on tmpfs.

**That bind is GONE** — the machine-id is now COMMITTED to the rootfs file by
`ceralive-machine-id.service` (see the machine-id KEY FACT below), so
`ConditionPathIsMountPoint` no longer holds and the unit would skip silently on its
own. **The mask stays anyway**, and deliberately: it costs nothing, and it is what
keeps this true if any future mechanism reintroduces a mount at that path. Note
`ceralive-hostname.service` keeps its historical
`After=systemd-machine-id-commit.service` — that edge was ALREADY vacuous (it was
ordering after a unit that always failed) — while the real machine-id guarantee is
now `ceralive-machine-id.service`, which is ordered `Before=` it.

**`dnsmasq.service` is the STANDALONE Debian unit, and it is NOT the hotspot's
dnsmasq.** It always loses port 53 to `systemd-resolved`, which owns it by design
(the `/etc/resolv.conf` stub-symlink architecture directly above):

```
Loaded: loaded (/lib/systemd/system/dnsmasq.service; enabled; preset: enabled)
Active: failed (Result: exit-code)
dnsmasq: failed to create listening socket for port 53: Address already in use
```

The first-boot WiFi provisioning portal is unaffected: NetworkManager spawns its
**own dnsmasq CHILD PROCESS** for `802-11-wireless.mode ap` + `ipv4.method shared`,
reading `/etc/NetworkManager/dnsmasq-shared.d` — it never starts this unit. The
`dnsmasq` package stays in `shared.list` precisely so that child still has its
binary; masking the unit is deliberately NOT a package removal. **Do not "restore"
`dnsmasq.service` believing it drives the hotspot.**

**`chrony-wait.service` blocks `multi-user.target` for 21s on a wait nothing needs.**
`systemd-analyze blame` put it at `21.092s`, the second-largest single unit and the
tallest remaining pole once the networkd stall is gone:

```
16:40:52  Starting chrony-wait.service - Wait for chrony to synchronize system clock...
16:41:13  Finished chrony-wait.service
```

Its `ExecStart` is `chronyc waitsync 0 0.1 0.0 1` (`TimeoutStartSec=180`) and it is
`WantedBy=multi-user.target`. **Nothing on this device orders itself after
`time-sync.target` or `chrony-wait.service`** — verified across the whole tracked
tree: not `ceralive-tls-firstboot.service` (which generates the per-device
self-signed cert with a plain `openssl req -x509 -days 3650`, no `-not_before`), not
`ceralive-healthcheck.service`, not `cert-rotation.service`, not
`rauc-hawkbit-updater.service`, not `nginx.service`, not `ceralive.service`. Be
precise about what is being given up: the cert today *happens* to be generated after
the clock synced ONLY because the 2-minute networkd stall pushed
`ceralive-tls-firstboot` out to 2min 2.357s — an ACCIDENT of the very defect being
fixed here, not a contract, since there is no ordering edge between the two units.
Masking therefore removes no guarantee that ever existed. `chronyd` itself is
untouched, still enabled by `configure_services`, and still steps the clock
(`makestep 1 3` in `customize/ceralive-ntp.conf`). **Never mask `chrony.service`** —
only its boot-blocking `chrony-wait` sibling. RAUC bundle signature verification IS
time-sensitive, but it is an on-demand OTA operation, not a boot one.

**The fix.** `postinst-lib.sh::suppress_unusable_boot_units` (called from
`configure_services`, via a new `mask_service` helper beside
`enable_service`/`disable_service`) masks all seven:
`systemd-networkd.service`, `systemd-networkd.socket`,
`systemd-networkd-wait-online.service`, `NetworkManager-wait-online.service`,
`systemd-machine-id-commit.service`, `dnsmasq.service`, `chrony-wait.service`.
`mask_service` then **verifies** the
resulting `/etc/systemd/system/<unit> -> /dev/null` symlink and `die`s if it is
absent — a mask that silently did not land would put the defect straight back into
the fleet on an image that otherwise builds, boots and passes every other gate. No
`mkosi.postinst.chroot` line is added (it stays at 925 against the drift gate's 950
ceiling); `suppress_unusable_boot_units` + `mask_service` are registered in
`postinst-drift-check.sh`'s `CONSOLIDATED_FUNCS`.

Expected improvement: both structural wait-online paths and the 21s chrony-wait
leave the boot path. First-party services start after the NetworkManager daemon,
not after connectivity, so a normal no-uplink boot does not create a failed unit.
The QEMU acceptance engine now requires `systemctl is-system-running` to be exactly
`running`; its deliberate `degraded` transcript is a required negative case.
**Boot evidence is narrower than offline-first acceptance.** The 2026-09-15 Rock
RGA candidate completed boot and automatic health confirmation with these
artifacts. Its receipt does not exercise a no-uplink cold boot, late-link
reconciliation or the matched boot-budget matrix; those specific scenarios
remain separate coverage, not an unrun RGA kernel-pin gate.

Guards: `runtime-services.bats` §18e (all seven masks, both `Also=` resurrection
paths, mask-not-disable, fail-closed landing, exact scope, configure wiring, and an
emitted-unit scan rejecting direct `Requires=`/`Requisite=`/`BindsTo=` on the
NetworkManager waiter). The scan also rejects any first-party unit edge to
`network-online.target` and runs against a real emitted rootfs whenever one is
available.

**A shipped board's journal held ~100 SECONDS of per-unit history — the machine-id
persistence that was supposed to prevent that had shipped, and was broken in two
specific places** [EXISTS — carried by a booted candidate; retention checks separate]

Measured on a shipped Rock 5B+ on 2026-08-30 (evidence
`.omo/evidence/board-diag-20260830-netmodem-192.168.78.132.md` §5.4):

```
journalctl --list-boots        ->  ONE boot
journalctl -u NetworkManager   ->  6 lines  (08:54:03 .. 08:55:42 — ~100 seconds)
journalctl -u wpa_supplicant   ->  EMPTY
/data                          ->  98 % full
ls -d /var/log/journal/*/      ->  20 directories   (largest 176 MB)
/etc/machine-id                ->  f2346da8af8f48fdb339d17e8c21a25e
/opt/ceralive/machine-id       ->  69eae157d96657b5f7af5a096a736fba   ← different!
```

A device that cannot answer "what happened an hour ago" turns every field report
into "reproduce it while I watch". Three independent defects compounded, so there
are three fixes, all installed from `mkosi/runtime/` by `postinst.d/persistence.sh`.

**THE MACHINE-ID MECHANISM WAS ALREADY THERE. READ THIS BEFORE "ADDING" ONE.** The
last two lines above are the whole diagnosis: a persistent copy existed on `/data`
and the running system was not using it. `ceralive-migrate-data` carried

```sh
if [ -s /etc/machine-id ] && [ ! -s "$DATA/ceralive/machine-id" ]; then
    cp -a /etc/machine-id "$DATA/ceralive/machine-id"
fi
if [ -s "$DATA/ceralive/machine-id" ] && ! mountpoint -q /etc/machine-id; then
    mount --bind "$DATA/ceralive/machine-id" /etc/machine-id 2>/dev/null || true
fi
```

and both halves fail in ways that look like success:

- **`-s` is "non-empty", not "valid".** The image ships `/etc/machine-id` holding
  the literal `uninitialized` — systemd's own first-boot marker, 14 bytes, very
  much non-empty — so the seeder would happily promote it to the board's permanent
  identity. A truncated write, an uppercase id or a stray second line were equally
  acceptable.
- **The bind is SKIPPED whenever `/etc/machine-id` is already a mountpoint**, which
  is exactly the state PID 1 leaves when it takes the transient machine-id path,
  and `2>/dev/null || true` swallows a failing bind as well. Either way the
  persistent copy is never consumed — the two-different-values state above.

**THERE IS NO INITRAMFS TO HOOK, AND THAT IS A PROPERTY OF THIS IMAGE.** The
obvious "supply it earlier than PID 1" fix is an initramfs hook, and it cannot work
here: `mkosi/platform/boot/boot.scr.cmd` loads the bare name `/boot/initrd.img`
while the kernel package installs only `/boot/initrd.img-<REL>`, and that load is
**optional by design** — the selector falls through to `booti ${kernel_addr_r} -
${fdt_addr_r}`. The board boots with no initramfs at all, so nothing runs before
PID 1 reads the file. Do not "fix" that by materialising `/boot/initrd.img`; that
is a boot-contract change with real bricking risk, not a diagnosability change.

**So the earliest supply that actually survives is a COMMIT, not a mount.**
`ceralive-machine-id.service` writes the validated id into the rootfs
`/etc/machine-id`, which means PID 1 — and therefore journald, NetworkManager and
`ceralive-hostname.service` — resolves the persistent value on every subsequent
boot of that slot, with no mount to be skipped, hidden or lost. Four rules:

1. **ONE valid id, generated exactly once.** 32 lowercase hex on a single line,
   stored at `/data/ceralive/machine-id`, which is the only partition an A/B slot
   swap preserves.
2. **Validated, and `uninitialized` is rejected BY NAME** as well as by shape, so
   the journal line says which defect was found. Regeneration happens **only** then.
3. **A valid existing id is NEVER rotated** — not on a slot swap, not on a re-run,
   not when `/etc/machine-id` disagrees. `/data` is the identity; `/etc` is
   reconciled TO it. A fresh board with no `/data` copy **adopts** the id PID 1
   generated rather than inventing a second one, so the journal directory journald
   already opened IS the permanent one.
4. **Ordering is the point of the unit, and it is proven rather than asserted.**
   `DefaultDependencies=no` + `Before=local-fs.target` keeps it in the same
   early phase as `ceralive-migrate-data.service` (a normal service inherits
   `After=basic.target`, which is after `local-fs.target` — the exact cycle that
   unit's own header documents). `RequiresMountsFor=/data /var/log` orders it after
   the **`/var/log` bind**, which is not cosmetic: journald caches the machine-id at
   startup, so the restart this unit issues when the id CHANGED must happen once
   `/var/log` is the `/data/log` bind, or the reopened journal lands in the rootfs
   slot and dies with the next OTA. `tests/systemd-ordering-cycle.test.sh` Part D
   proves both edges with `systemd-analyze verify` probes, and B1 proves the
   assembled set is still acyclic.

   **The restart and the stock journal flush are one serialized transaction.**
   Trixie's `systemd-journal-flush.service` already carries
   `RequiresMountsFor=/var/log/journal`, so early journald correctly starts on
   `/run` and the flush cannot precede `var-log.mount`; journald itself must stay
   early and gets no mount dependency. What the stock unit cannot know is that
   `ceralive-machine-id.service` may restart journald in the same early-boot
   window. Without an edge between them, `journalctl --flush` and that restart
   could run concurrently. The installed
   `systemd-journal-flush.service.d/10-ceralive-persistence.conf` therefore adds
   `Requires=` + `After=ceralive-machine-id.service` and restates
   `RequiresMountsFor=/var/log/journal`: mount → machine-id reconciliation and
   possible restart → one persistent flush. Part D dynamically proves all three
   edges and the assembled graph remains cycle-free.

   This investigation also re-proved the separate application chain rather than
   changing it: `ceralive.service` has
   `RequiresMountsFor=/opt/ceralive /var/log`, each bind mount has
   `Requires=ceralive-migrate-data.service`, and migration has
   `RequiresMountsFor=/data`. The lost boot log cannot prove what wrote slot A's
   anomalous password, but CeraUI starting against a pre-bind `config.json` is
   not permitted by the generated graph and the wait-online mask changes none of
   these edges.

**The journald budget is against `/data`, not the rootfs.** `/var/log` is bind-mounted
from `/data/log`, so `10-ceralive-journal.conf` states `Storage=persistent` plus an
explicit `SystemMaxUse=256M` / `SystemKeepFree=1G` / `SystemMaxFiles=16` — a journal
that fills `/data` does not merely lose logs, it breaks OTA downloads, the cert
store and CeraUI config writes. `RateLimitIntervalSec=`/`RateLimitBurst=` are journald's
**per-service** limits (`systemd-journald.conf(5)`: "this rate limiting is applied
per-service"), set five times below the upstream default so one runaway unit can no
longer evict every other unit's history — which is how NetworkManager ended up with
six lines. `Audit=no` stops journald asking the kernel for the audit stream that was
144 of the last ~350 records on the board; `auditd` is not installed, so nothing reads it.

**The journal-directory cleanup is a ONE-TIME MIGRATION and must never become a
collector.** `ceralive-journal-gc` retains the live machine-id's directory plus **at
most one predecessor** (the most recently *modified* other directory — a machine-id
is random, so name order carries no chronology) and stamps
`/data/ceralive/.journal-dir-gc-done`, which lives on `/data` precisely so a slot
swap does not re-arm it. It only ever removes DIRECTORIES that are direct children
of the journal root AND named 32 lowercase hex digits, so a `remote-*` journal, a
file or a symlink is untouched, and it refuses to act at all when the current
machine-id is invalid rather than guessing which directory is live. **Do not make it
periodic or unstamped**: a fault that quietly cleans up after itself is a fault
nobody fixes, and the point of the machine-id work above is that there is nothing
left to collect.

Guards: `tests/journal-diagnosability.bats` (22 cases — installers and their
fail-closed legs, both audited defects as absence guards, every malformed shape,
byte-equality across a simulated reboot AND a simulated A/B slot flip, the adopt
path, the restart-only-when-changed rule, the unit ordering, and the GC's
retention/one-time/candidate-shape/refusal legs) plus
`tests/systemd-ordering-cycle.test.sh` Part D. Mutation-verified: accepting any
non-empty id, rotating a valid one, dropping the predecessor retention and dropping
`/var/log` from `RequiresMountsFor=` each fail the suite.

**Retention behaviour is not proved by a successful boot.** The Rock RGA candidate
booted with these artifacts on 2026-09-15, but its receipt does not confirm
`/etc/machine-id` equals `/data/ceralive/machine-id`
after an OTA slot swap, that `journalctl -u NetworkManager` spans more than one
boot, and that the GC stamped once and left the live directory plus one predecessor.

**NetworkManager wait-online is masked; first-party startup is network-tolerant.**
The stock Trixie unit executes `nm-online -s -q`, which waits for every autoconnect
profile to settle. A released Rock 5B+ therefore failed the unit after exactly 60
seconds while Ethernet already provided `CONNECTED_GLOBAL`: one optional modem was
still legitimately searching. Replacing `-s` with ordinary `nm-online -q` proved
that diagnosis, but it was not the final contract — a device with no uplink at all
would still wait and fail. Offline boot is normal, so the drop-in and its installer
are removed and `NetworkManager-wait-online.service` is the seventh permanent mask.

Every first-party pipeline unit now orders only after and wants
`NetworkManager.service`; none depends on `network-online.target`. The hostname
allocator persists `ceralive` (or its already-selected deterministic index) as a
provisional local identity and exits successfully when no publishable address
exists. Its reconciliation timer claims that same candidate after a link appears.
The healthcheck already treats an absent uplink as a non-fatal SRT-reach skip.
hawkBit URL enrollment writes a mode-0600 pending marker and returns success when
the endpoint is unreachable; a 30-second retry timer clears the marker and starts
the updater only after rendering the effective config.

Two downstream reorder expectations are recorded here rather than edited across
repository boundaries: cerastream should carry
`After=NetworkManager.service srtla-send.service` plus
`Wants=NetworkManager.service`; CeraUI's add-on reconciler should carry
`After=ceralive.service NetworkManager.service` plus
`Wants=NetworkManager.service`. These are the exact Todo 14/22 follow-ups for the
same shared branch/board-health rerun; neither downstream repository is modified by
this pipeline change.

**The boot-budget gate enforces matched cold boots; QEMU is parser evidence only.**

`ci/check-boot-budget.sh` consumes a versioned TSV of cold-boot samples and
requires at least three rows for one board with artifact, slot, peripheral fixture,
and uplink state held constant. It reports kernel/userspace median + range and
fails when the userspace median exceeds the explicitly supplied threshold.
`--basis` is mandatory and there is deliberately no default RK3588 threshold:
the number must come from privileged board measurements, never from a source-level
estimate or the old unmatched Rock-offline/Orange-live diagnostic pair.

`tests/qemu-x86.sh` now records systemd manager monotonic userspace timing in its
transcript. SELFTEST applies a synthetic threshold and requires an intentionally
slowed transcript to fail. This is labelled an auxiliary x86 parser-level guard
at every output site; it is not a substitute for either RK3588 board and may never
be copied into a board budget. Contract: `tests/boot-budget.test.sh`; operator
procedure: [`docs/boot-performance.md`](../boot-performance.md).

**PASETO device-token PUBLIC key provisioning (ADR-0006 D2)** [EXISTS]

`setup_paseto_public_key` (in `customize/postinst-lib.sh`, called by the runtime
`mkosi.postinst.chroot`) bakes the device-token verification key into the CeraUI
backend runtime env so the device can VERIFY device-control / relay-config tokens.

- **What it writes** — an ADDITIVE systemd drop-in
  `/etc/systemd/system/ceralive.service.d/20-paseto-public-key.conf` with
  `Environment=PASETO_PUBLIC_KEY=<raw-base64 Ed25519 public key>`. The drop-in is
  additive to the `ceralive.service` unit shipped by the CeraUI `.deb`, exactly
  like `10-data-persistence.conf`. CeraUI reads `PASETO_PUBLIC_KEY` at startup
  (`apps/backend` `device-token.ts` `DEVICE_TOKEN_PUBLIC_KEY_ENV`); its **presence**
  gates real Ed25519 verification (absent → CeraUI runs the MVP opaque-token path,
  so a key-less dev/local build still boots).
- **Secret is env-only, base64-encoded** — `PASETO_PUBLIC_KEY_B64`, mirroring the
  `APT_*_B64` / `ADDON_KEYRING_B64` pattern: orchestrator-forwarded
  (`lib/orchestrate.sh` `env_names` + `PassEnvironment` in `mkosi.conf`), decoded
  once at chroot time. The decoded payload is the raw-32-byte Ed25519 PUBLIC key in
  standard base64 — the `paseto.public.raw.b64` form `cert-work/paseto/gen-keys.sh`
  emits and CeraUI's `importEd25519PublicKey()` consumes. There is **NO committed
  default**; CI injects it. With no env var the step is a graceful no-op.
- **PUBLIC ONLY** — a `k4.secret` (PASERK private) or any PEM `PRIVATE KEY` slipped
  into `PASETO_PUBLIC_KEY_B64` **FAILS the build**. The device only ever verifies;
  baking a private key would let a compromised device FORGE tokens. Proof:
  `run-tests` section 18 (bakes the key, refuses k4.secret/PEM, no-env skip,
  and the cross-repo env-name lockstep against CeraUI's gate).
- **Operator runbook + encoding verifier** — the end-to-end provisioning procedure
  (generate one Ed25519 keypair per environment; route the THREE values — `(a)`
  PASERK `k4.secret` → platform `PASETO_SIGNING_KEY`, `(b)` PASERK `k4.public` →
  platform `PASETO_PUBLIC_KEY`, `(c)` raw-base64 → image-build `PASETO_PUBLIC_KEY_B64`)
  lives in [`docs/paseto-key-provisioning.md`](../paseto-key-provisioning.md).
  `lib/verify-paseto-key-encodings.sh` proves `(b)` and `(c)` decode to the **same**
  32-byte public key AND that `setup_paseto_public_key` bakes the build input into the
  drop-in with zero drift (reading PUBLIC files only; never the `k4.secret`).
  `--self-test` (ephemeral keypair, no secrets) is the `run-tests` section-21 gate.

**avahi-daemon restart hardening — else a single mDNS crash kills `<hostname>.local`
until reboot** [EXISTS]

Stock Debian's `avahi-daemon.service` ships **NO `Restart=` directive**, so ANY
signal or crash leaves `avahi-daemon` — and therefore `<hostname>.local` mDNS —
permanently dead until the next reboot. Confirmed live on real hardware
(`journalctl -u avahi-daemon`): the daemon was killed by SIGUSR2 (`Main process
exited, code=killed, status=12/USR2` → `Failed with result 'signal'`), and
`systemctl show avahi-daemon -p NRestarts` read `NRestarts=0` — no restart policy
was active. Operators reach the device by `<hostname>.local` (`docs/FIRST-BOOT.md`
+ the deterministic first-boot unique-hostname service), so mDNS staying up is a
device-reliability requirement. `setup_avahi_restart` (in `customize/postinst-lib.sh`,
called from the runtime `mkosi.postinst.chroot`) bakes an ADDITIVE drop-in
`/etc/systemd/system/avahi-daemon.service.d/10-ceralive-restart.conf` with
`Restart=on-failure` + `RestartSec=2`, installed from the committed standalone
artifact `mkosi/runtime/avahi-daemon-restart.dropin.conf` (the SAME
standalone-artifact + `postinst-lib.sh` setup-function idiom as the nginx TLS
drop-in, never inlined in `mkosi.postinst.chroot` per the drift-gate ceiling).
`on-failure` (not `always`) so a deliberate `systemctl stop` still stops it. This
is the systemd-level **defense-in-depth** layer only — the signal SOURCE (a CeraUI
udev rule's overly-broad `pkill -f ceralive` catching avahi-daemon) is the
ROOT-CAUSE fix, handled separately in the CeraUI repo. Guard: `postinst-wiring.bats`
"avahi restart: an additive Restart=on-failure drop-in is baked …" (+ fail-closed
+ executor-wiring cases).

**`net-tools` in `shared.list` — else the CeraUI Network destination is TOTALLY
empty** [EXISTS]

CeraUI's backend (`ceralive.service`) shells out to the legacy `ifconfig` binary
every ~5s (`apps/backend/src/modules/network/network-interfaces.ts`
`run("ifconfig", [])`) to build the `netif` broadcast
(WiFi/Ethernet/cellular/bonded-link status shown on the Network destination). This
minimal Debian bookworm image ships only modern `iproute2`, NOT `net-tools`, so
every poll tick failed since boot (`{"level":"error","msg":"Error getting ifconfig:
Executable not found in $PATH: \"ifconfig\""}`, confirmed live on real Rock 5B+
hardware). That is the root cause of the Network destination rendering completely
empty ("No WiFi interfaces found", "No wired interfaces found", "No SIM cards
detected", "No active links yet") AND the missing Ethernet row in "Bonded Links"
(`BondedLinksSection.svelte` renders an `ethernet`-typed link fine — its input array
is just empty upstream) despite a live, connected Ethernet + WiFi. The fix is one
line — `net-tools` in `manifests/packages/shared.list` (next to `iproute2`,
arch-independent, every board), NOT a rewrite of `network-interfaces.ts` onto `ip`:
CeraUI's `ifconfig` text-parsing is deeply embedded across its test suite
(`MONITOR-NOTES.md`, `netif-migration`/`netif-same-subnet` tests, `mocks/providers/
network.ts`), so swapping binaries is a large unrelated risk — adding the one legacy
binary is correctly scoped. Guards: `mkosi-image-contract.bats` "runtime packages: net-tools is
installed …" + "… reaches the resolved runtime package set …".

**`bluez` in `shared.list` — the Bluetooth KERNEL half already worked; the whole
gap was userspace** [EXISTS]

Same class as the `net-tools` and `iw` entries below: one missing userspace
package silently disabled a whole hardware feature, and the kernel-side
investigation that "found nothing" was a false negative. On a Rock 5B+ the
RTL8852BE's Bluetooth radio enumerates as **USB `13d3:3572`**, `btusb`+`btrtl`
bind it, `/sys/class/bluetooth/hci0` exists and `rfkill` lists it — all correct,
with `CONFIG_BT_HCIBTUSB=m` + `CONFIG_BT_RTL=m` already in the resolved config.
What was missing is entirely userspace: with no `bluez` there is no
`bluetoothd`, `systemctl status bluetooth.service` answers *"Unit
bluetooth.service could not be found"*, and there is no `bluetoothctl`/`btmgmt`,
so the adapter can never be powered up or paired. `libbluetooth3` was present
only as an unrelated package's transitive dependency, which is why
`dpkg -l | grep blue` looked deceptively non-empty.

**This is NOT an edge-kernel regression** — the vendor-BSP images have the same
gap, because `shared.list` never carried `bluez` on any board.

**Beware the dmesg false negative that hid this.** `dmesg | grep -i bluetooth`
returning nothing was NOT evidence of absence: `CONFIG_LOG_BUF_SHIFT=17` (128 KiB)
and the HDMI-RX driver `dev_err`s `hdmirx_query_dv_timings: port has no link`
every 5 s whenever no HDMI cable is attached, so after a few hours **1638 of 1638
lines in the ring buffer were that one message** and every boot-time line had been
evicted. Use `journalctl -k`, `/sys/class/bluetooth/`, and `lsmod` — never a bare
`dmesg` grep — to decide whether a driver bound on this board. Guard:
`postinst-wiring.bats` "runtime packages: bluez is installed so the Bluetooth adapter is
usable".

<a id="system-audio"></a>

**SYSTEM-MODE PIPEWIRE IS THE AUDIO SERVER, AND IT RETIRED BlueALSA IN THE SAME
RELEASE — the two BT managers are exclusive by construction, not by preference**
[EXISTS — released-stack evidence below; Bluetooth B4 remains separate]

`bluez` above gets the adapter powered and paired. It does not get a single sample
of audio off it. Until todo 28 that second half was BlueALSA — `bluez-alsa-utils`
published a paired headset's SCO/HFP leg as the opaque ALSA PCM
`bluealsa:DEV=<MAC>,PROFILE=sco` and `libasound2-plugin-bluez` was the plugin that
let a plain `alsasrc` open it. Both packages are **REMOVED**, and their replacement
is PipeWire's own BlueZ backend (`libspa-0.2-bluetooth`).

**NEVER BOTH, and this repository is where that is enforced.** BlueZ permits exactly
ONE service to register as the provider of a given Bluetooth audio profile, so a
second one simply loses; bluez-alsa's own TROUBLESHOOTING §6 says running it
alongside PipeWire with its Bluetooth modules enabled "is not advisable", and the
observable failure is WirePlumber logging `Properties changed in unknown transport …`
plus an explicit multiple-sound-server warning. cerastream's
[`docs/adr/ADR-0010-pipewire-capture.md`](https://github.com/CERALIVE/cerastream/blob/main/docs/adr/ADR-0010-pipewire-capture.md)
"BT manager exclusivity" states the rule and hands enforcement HERE, because the
engine has deliberately no Bluetooth vocabulary at all — it receives an opaque PCM
or a node address and nothing more, so it cannot police this. **There is no
supported "both installed, one disabled" configuration**: a masked-unit arrangement
is one `apt` upgrade away from unmasking itself, which is why the packages are
removed rather than left present and suppressed.

**Debian ships NO SYSTEM UNIT for either daemon, so the system instances are
first-party.** `dpkg-deb -c` on the real trixie arm64 packages: `pipewire` carries
`/usr/lib/systemd/user/{pipewire.service,pipewire.socket,filter-chain.service}` and
`wireplumber` carries `/usr/lib/systemd/user/wireplumber.service` — user units only,
nothing to enable and nothing to drop in over. This board has no login session, no
seat and no `XDG_RUNTIME_DIR`, so `postinst-lib.sh::setup_pipewire_system_mode`
installs the whole stack from `mkosi/runtime/pipewire/`:

| Artifact | Lands at | Job |
|---|---|---|
| `pipewire.socket` | `/etc/systemd/system/` | binds `/run/pipewire/pipewire-0` **before** the daemon execs — the only ordering edge that genuinely means "connectable" |
| `pipewire.service` | `/etc/systemd/system/` | the daemon, as the `pipewire` user |
| `wireplumber.service` | `/etc/systemd/system/` | the session manager, `BindsTo=pipewire.service` |
| `10-ceralive-system.conf` | `/etc/pipewire/pipewire.conf.d/` | `core.name`, 48 kHz pin, `support.dbus = false` |
| `10-ceralive-headless.conf` | `/etc/wireplumber/wireplumber.conf.d/` | the headless profile |
| `ceralive-pipewire.tmpfiles.conf` | `/etc/tmpfiles.d/` | `d /run/pipewire 0750 pipewire pipewire` |
| `ceralive-pipewire-bluez.dbus.conf` | `/etc/dbus-1/system.d/` | narrow `org.bluez` access for the non-root daemon |
| `ceralive-cerastream-pipewire.dropin.conf` | `…/cerastream.service.d/40-pipewire.conf` | `PIPEWIRE_RUNTIME_DIR` + ordering |

**Six things here are decisions, and each is the answer to a way this goes wrong:**

- **A DEDICATED system user, never root.** The Debian `pipewire` postinst creates
  the `pipewire` GROUP only (for its packaged `limits.d` file); the matching USER
  does not exist until the installer makes it. The installer FAILS THE BUILD if the
  user resolves to uid 0, because a root audio daemon would work perfectly and
  silently discard the whole posture. `/dev/snd/*` is `GROUP="audio" MODE="0664"`
  (`mkosi/customize/udev.sh`), so capture is reached with `SupplementaryGroups=audio`
  and no capability at all.
- **THE `limits.d` FILE IS A DEAD WRITER for a systemd service.** `pipewire-bin`
  ships `/etc/security/limits.d/25-pw-rlimits.conf` granting `@pipewire` rtprio 95 /
  nice -19 / memlock — through **pam_limits**, which a systemd service is not
  subject to. Reading that file and concluding RT is handled is wrong. The units'
  own `LimitRTPRIO=88` / `LimitRTTIME=200000` / `LimitMEMLOCK=infinity` /
  `LimitNICE=-11` are what apply, and they match `libpipewire-module-rt`'s own
  defaults so the module never asks for more than it is granted. Same trap class as
  todo 10's `cpufrequtils` → `linux-cpupower` config-with-no-reader.
- **rtkit is NOT installed** and must not be. It is a D-Bus service wanting polkit
  and a session; module-rt falls back to a direct `pthread_setschedparam` when the
  process's rlimits allow, which is what the bullet above arranges.
- **The socket boundary is `0750` dir + `0660` socket, group `pipewire`.**
  `cerastream.service` runs as root and is admitted by construction; the group is
  what would admit a non-root client, and the non-world modes are what keep every
  other unprivileged process on the board out of a graph that can enumerate and open
  the operator's capture devices. The directory's mode is declared exactly ONCE, in
  tmpfiles.d, because three units with their own `RuntimeDirectoryMode=` is three
  places for it to drift.
- **No network or zeroconf modules, STRUCTURALLY.** Not installing `pipewire-pulse`
  / `-jack` / `-zeroconf` and naming no such module in the drop-in is the
  configuration half. `RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_BLUETOOTH` plus
  `IPAddressDeny=any` on both units is the half that holds even if a config drifts.
  **`AF_BLUETOOTH` is load-bearing and easy to drop**: the BlueZ backend's SCO/A2DP
  transports are `PF_BLUETOOTH` sockets, and removing it does not fail loudly, it
  just makes Bluetooth capture silently never work. Equally: **never
  `PrivateDevices=yes`** — that hides `/dev/snd`, which is the entire job.
- **The session manager gets its own unit, never `context.exec`.** `pipewire.conf(5)`
  says starting it that way "has been demoted to development aid" and must be avoided
  in production; ADR-0010 §3 pins it. Related drop-in trap: `.conf.d` **array**
  sections are APPENDED, not merged, so a `context.modules` block added to
  reconfigure `module-rt` would load it a SECOND time. RT config therefore lives in
  the unit, not the config.

**The WirePlumber profile is headless on upstream's own advice.** Of `support.dbus`,
the WirePlumber docs say: "On a system where WirePlumber is configured to run
system-wide (headless, embedded, etc), this will most likely fail to load … On such
systems it makes sense to disable this feature explicitly." So `support.dbus`,
`support.reserve-device`, `support.logind`, `support.portal-permissionstore`,
`monitor.bluez.seat-monitoring` and `monitor.alsa.reserve-device` are all `disabled`,
and V4L2/libcamera monitoring is disabled too because cerastream owns capture nodes
directly. `monitor.alsa`, `monitor.bluez` and `policy.standard` stay on — they are
the point. **`disabled` is also the fail-safe verdict across versions**: a profile
entry naming a feature this WirePlumber does not have is inert, whereas `required` on
a missing feature is fatal, so the fragment cannot break a future version by naming
one feature too many.

**`bluetooth.service` must keep its IMAGE enable state**, unchanged by any of this:
it was removed from the `services.sh` disable loop rather than repaired at runtime,
because a runtime-only `systemctl enable` is replaced along with the rest of `/etc`
on the next RAUC A/B OTA and would silently un-Bluetooth every field board on the
update after the one that fixed it.

**The ALSA rollback hatch is narrowed, not removed, and the difference matters.**
`[audio] backend = "alsa"` still reaches a physical `hw:CARD=<id>` capture card
through `alsasrc`/`gstreamer1.0-alsa`, and `pipewire-alsa`'s
`/usr/share/alsa/alsa.conf.d/50-pipewire.conf` only redirects the ALSA **default**
pcm, never an explicit `hw:` address. What the ALSA arm loses with these two packages
is the `bluealsa:` opaque-PCM route to a BLUETOOTH microphone specifically. That
hardware is reached on the PipeWire arm instead, as an ordinary node.

**One package had to leave the DEBUG delta, and it was forced.** `pipewire-alsa`
declares `Conflicts: pulseaudio`, and the runtime layer installs `shared.list` plus
`development.delta.list` as ONE `apt-get install`, so `pulseaudio` was removed from
the delta AND from `manifests/addons/debug-toolset.json` (the two sets are documented
as identical). Verified against the real index, not reasoned about — see
[`docs/trixie-package-resolution.md`](../trixie-package-resolution.md). The
diagnostic capability broadened rather than narrowed: `pipewire-bin`'s
`pw-cli`/`pw-dump`/`pw-top` ship on EVERY image now, production included.

**Measured cost: +20.9 MiB net** (18 packages added, 2 removed; 464 → 480 in a real
`apt-get install -s` solve against the trixie arm64 index). ~7.9 MB of that is
FireWire and roc-toolkit network-audio payload inside `libpipewire-0.3-modules` that
this image can never reach — known, named, and deliberately NOT pruned at this
headroom. Full ledger: [`docs/size-notes.md`](../size-notes.md) §15.

**Hardware validation — released and board-proven.** Todo 31 passed on the exact
Trixie/mainline/PipeWire image. The release chain then shipped cerastream v2026.8.4
and ceralive-device v2026.8.8, and both bench boards OTA-booted that stack healthy;
the Orange Pi also completed the deliberate-failure fallback and restoration arm.
`backend = "pipewire"` is now the engine default, while `backend = "alsa"` remains
the documented one-release rollback hatch. Bluetooth B4 validation remains a separate
hardware-gated gap and is not claimed complete here.

Guards: `tests/runtime-services.bats` §30 (14 cases — the package set and its
exclusivity, every artifact installed, the non-root user with a fail-closed uid-0
leg, the socket/dir mode boundary, the RT limits with a no-`limits.d`-dependency
assertion, the structural no-network rule, the own-unit session manager, the headless
profile in both directions, the masked user units, the `Before=cerastream.service`
ordering from both sides, fail-closed missing/partial sources, and the
`configure_services` + drift-gate wiring) plus the retargeted BT-policy case in the
same file and in `tests/mkosi-image-contract.bats`.

**The HDMI-RX profile rule may name `input:stereo-fallback` and NOTHING ELSE — the
`pro-audio` floor published a node that can never start, and the engine leaked one
whole capture pipeline every 30 s against it** [EXISTS — board-measured 2026-09-20]

PR #180 gave `alsa_card.platform-hdmi-receiver-sound` a
`device.profile.priority.rules` entry so `find-preferred-profile.lua` selects a real
input profile deterministically instead of letting `find-best-profile.lua`'s
`pro-audio` exclusion park the card at `off`. That half is correct and is kept. Its
SECOND entry — `pro-audio`, as a floor for the degraded profile set a board probed
with no HDMI audio enumerates — is **removed**, because it killed the engine on any
board left idle for an hour.

The chain, measured end to end on a Rock 5B+ with no HDMI source attached, which is
the normal idle state of a device waiting for a camera:

1. The floor selects `pro-audio`, publishing
   `alsa_input.platform-hdmi-receiver-sound.pro-input-0` as an `Audio/Source`.
2. With no signal the I2S capture PCM cannot `set_hw_params`: the driver answers
   ENOLINK, `spa.alsa` logs `set_hw_params: Link has been severed`, and the node goes
   `suspended -> error (Start error: Link has been severed)`. **It is a node that
   exists and can never start** — visibility without function.
3. cerastream enumerates it as a third audio device (`device enumeration settled …
   (3 device(s))` vs 2 without it) and its always-on meter targets it. The link fails
   (`pw.link: one of the nodes is in error out:error in:suspended`), the sidecar never
   delivers a sample, and the engine builds a NEW `Stream/Input/Audio` node every
   **30.2 s** and never destroys the previous one.
4. The leak is thread-visible: `meter_alsasrc:src` GStreamer task threads accumulate
   one per cycle, all parked in `futex_do_wait`, so that sidecar pipeline never
   reaches NULL and is abandoned with its PipeWire stream. **+1 node, +1 thread and
   +8..9 fds every 30 s — +15.6 fds/min idle**, against the unit's default soft
   `RLIMIT_NOFILE` of 1024. At ~66 min MPP's `dma_heap` allocation hits `EMFILE`, the
   pipeline errors `not-negotiated`, frames stop, and the 90 s watchdog SIGABRTs
   `cerastream`. That is exactly how todo 35's 3 h soak died.

**Three arms isolate it to this list and nothing else** — one board, one engine
binary (`cerastream 2026.9.5`), one image:

| arm | HDMI-RX node | fd rate |
|---|---|---|
| rule WITH the `pro-audio` floor | `pro-input-0`, `state: error` | **+15.6/min** |
| rule WITHOUT it (what ships now) | absent — card at `off` | **0.0/min, flat** |
| rule without it + profile forced to `pro-audio` by hand (`pw-cli set-param`) | `pro-input-0`, `state: error` | **+18.3/min** |

The third arm is what makes this a MECHANISM rather than a correlation: the leak
follows the ERRORED NODE, not the text of the config file. Production slot B, which
has never carried this rule, sat flat at 49 fds for 2 h 30 m on the same engine.

**The trade is stated rather than buried.** Removing the floor restores PR #180's
original defect IN THE DEGRADED SET ONLY — a board probed with no HDMI audio parks
the card at `off` and `hw:CARD=HDMIIN` leaves `list-devices` until something
re-enumerates it. The image now installs
`/usr/libexec/ceralive/ceralive-audio-reprobe` from
`mkosi/runtime/ceralive-audio-reprobe.sh` during `setup_pipewire_system_mode`.
The root-run installer gives it mode 0755. The coordinated engine caller requests
one re-enumeration only when a selected kernel card has no live PipeWire node.
For passive discovery, `ceralive-hdmi-audio.service` uses the same helper
with `--passive HDMIIN`. See [HDMI input profile](../device-services.md#hdmi-input-profile)
for its signal and idle checks. `tests/runtime-services.bats` runs the installed
watcher and helper against simulated receiver, PipeWire and udev responses.
The helper accepts one `^[A-Za-z0-9_-]{1,32}$` id, matches it exactly against
`/sys/class/sound/card*/id`, and sends sound remove, add and change events for that
card alone. The change is what brings the card back: systemd's `78-sound-card.rules`
sets `SOUND_INITIALIZED=1` only on a card change event, and PipeWire's ALSA monitor
(`alsa-udev.c`, `get_card_nr`) ignores a card without it, so remove/add alone drops
the card from PipeWire until its next change event, normally the next boot.
An exclusive nonblocking card lock serializes triggers. A separate HDMIIN
Start lock distinguishes competing Starts from passive work already in flight.
`/run/ceralive/audio-reprobe-<id>.stamp` limits Start attempts to one per
30 seconds, including failures. Passive discovery respects this stamp but
writes only `audio-reprobe-HDMIIN.stamp.passive` for its own 30-second limit.
Malformed or future stamps refuse the corresponding request.
Each udev command is bounded to one second; a failed remove never sends add, and a
failed add never sends change.
`CERALIVE_AUDIO_SYSFS_ROOT`, `CERALIVE_AUDIO_RUN_DIR`, and installer destination
`CERALIVE_LIBEXEC_DIR` support offline fixtures. The helper and installer are
host-tested; physical no-signal-boot recovery still needs receiver qualification.

This keeps the safe profile policy: the floor's benefit in the degraded set was never
demonstrated (the node it publishes cannot start without a signal), while its cost is
a proven fleet-wide engine death.

**The floor may come back only when BOTH of these are true**, and this is a
cerastream-side debt rather than a pipeline one: (a) the engine bounds or quarantines
a `MeterSidecarPipeline` whose release does not complete instead of abandoning it,
and stops re-creating a sidecar for a target that has repeatedly failed, so an
errored capture node costs a CONSTANT rather than a linear number of descriptors;
and (b) somebody measures that a `pro-audio` HDMI-RX node actually starts and
delivers once a signal arrives, which has never been done.

Guards: `tests/runtime-services.bats` "pipewire: the HDMI-RX profile rule selects the
real input profile and NEVER pro-audio" — the single-entry list plus a
`priorities = … pro-audio` absence check in ANY position, mutation-verified (restoring
the two-entry form reds it). Evidence:
`.omo/evidence/task-35-rock-fd-leak-fix-*` in the workspace root.

**Edge-kernel wireless + Bluetooth enablement — the shipped fragment covered the
soldered-on parts and almost nothing an operator might fit** [EXISTS]

`manifests/kernel/rk3588-edge.fragment` now enumerates mt76 (MT7921E/**MT7925E**/
MT7915E/MT7996E), iwlwifi (+IWLMVM), the whole rtw88 tree, two more rtw89 leaves,
brcmfmac's PCIe/USB bus interfaces, ath11k (+`_PCI`) and ath12k, plus the Bluetooth
USB and UART transports. Every symbol carries its own rationale and **every tristate
parent is explicit** — `RTW88`/`RTW89` are `menuconfig` parents with no default, and
omitting them silently discards their leaves, which is a failure this fragment has
already shipped once.

<a id="fitted-orange-mt7925"></a>

**The MT7925 case is the whole justification.** On the Orange Pi 5 Plus the fitted card
enumerates cleanly at `0002:21:00.0` / `14c3:0717` and its firmware was already on the
board — the *only* reason it had zero wiphys was that `CONFIG_MT7925E` was never
enabled, so `modules.alias` had no entry for the device. This is worth remembering
because it was misdiagnosed as a dead PCIe half for a long time. With the module
closure installed, a plain reboot binds the driver and creates `phy0`/`wlan0` with
Bands 1/2/4, AP mode, 160 MHz and non-zero EHT.

**Promptless bools belong in `required-symbols.list`, never in the fragment.**
`BT_INTEL`/`BT_BCM`/`BT_RTL`/`BT_MTK`/`BT_QCA` can only be set by a `select`
(`BT_HCIBTUSB` selects `BT_INTEL` directly — there is no `BT_HCIBTUSB_INTEL` bool),
and `ATH12K_PCI` does not exist at all: `pci.o` is unconditional in `ath12k-y`.
`SERIAL_DEV_BUS=y` + `SERIAL_DEV_CTRL_TTYPORT=y` are also pinned there, because with
`ACPI=y` on arm64 `BT_HCIUART_BCM` survives only through that pair and nothing at the
point of use says so.

**A naive `modinfo -F firmware ⊆ /lib/firmware` audit produces FALSE failures.** Three
rules, each forced by evidence: rtw88/rtw89 declare only the newest format revision and
fall back at runtime (the live Rock's own dmesg shows `rtw8852b_fw-2.bin` failing then
`-1.bin` loading, on the adapter that demonstrably works); ath12k declares literal
globs (`ath12k/WCN7850/hw2.0/*`) that never match a path verbatim; btbcm/btqca declare
**zero** static refs and compose names at runtime, so check their blob directory
instead. The refs also live in the chip/core modules rather than the bus leaf, so the
audit must walk the recursive dependency closure.

Cost: kernel `.deb` 22,925,760 → 23,364,668 B (**+1.91%**, well under the 25% ceiling);
modules 928 → 960; firmware footprint **unchanged** (delta 0 — this change adds no
blobs). Leaf selection followed the firmware rather than the other way round: rtw89
8851BE/8852BTE/8922AE and Intel's IWLMLD are deliberately **not** declared because no
blob ships for them, and MT7996E is the single documented exception with its gap stated
in the comment. Guards: `lib/verify-kernel-config.sh` (zero DROPPED symbols) +
`tests/kernel-config-fragment.bats`.

**A fast iteration harness exists and you should use it.** Applying the pinned patch
series to a shallow checkout of the pinned tag (`v7.2` today) and running `defconfig`
+ `merge_config.sh -m` + `olddefconfig` reproduces the real build's module count
exactly, so the fragment can be iterated in seconds instead of a ~13-minute compile.
The `793 → 826` figure quoted above was measured that way at the **`v7.1.7`** base
and is kept as the historical record of that change; it has not been re-taken at
`v7.2`.

**Known image-construction defect, OWED and not fixed here:** `wireless-regdb` being
installed is not enough. Its alternatives give `regulatory.db-debian` priority 100, and
the custom edge kernel **rejects** that signature (`cfg80211: loaded regulatory.db is
malformed or signature is missing/invalid`), leaving the board stuck at country `00`
with Band 4 disabled. `update-alternatives --set regulatory.db
/lib/firmware/regulatory.db-upstream` fixes it on a live board, but the built rootfs
still points at the Debian pair, so this reproduces on every custom-kernel board. A
pipeline change must select the upstream alternative (and test it) or align the
kernel's trust configuration. Recorded in `docs/RELIABILITY-FINDINGS.md` → W3.

**`iw` in `shared.list` — `wireless-tools` is NOT the same package** [EXISTS]

The same class of gap as `net-tools` above, one layer over. `wireless-regdb` was
already an explicit entry (so the kernel loads `/lib/firmware/regulatory.db`), but
nothing could ever SELECT a regulatory domain: CeraUI applies the operator's
country with `iw reg set <CC>` and then reads the AP-usable hotspot channels back
out of `iw phy` (`apps/backend/src/modules/wifi/regdomain.ts` — the channel list is
derived from the kernel, never from a country→channel table). `iw` is the nl80211
tool and is its OWN Debian package.

The trap is the name: `wireless-tools` reads like it covers this and does not — it
ships only the legacy WEXT binaries (`iwconfig`, `iwlist`, `iwgetid`, `iwpriv`,
`iwspy`, `iwevent`), which was confirmed against the built rootfs
(`mkosi/build/app/usr/sbin/`). Nothing else in `shared.list` depends on `iw`
either, so absent an explicit entry the regulatory country silently cannot be
applied and the hotspot stays on the conservative world domain (2.4 GHz channels
1-11 only — no channel 12/13 in ETSI countries). Guard: `mkosi-image-contract.bats` "runtime
packages: iw is installed so the regulatory domain can be applied".

**`login` in `shared.list` — without `/bin/login`, UART/serial getty can NEVER
produce a recovery shell** [EXISTS]

Confirmed directly on a real bench board's SD card: chroots of BOTH RAUC slots
(`rootfs.0` and `rootfs.1`) reported `dpkg -l login` as `un` — never installed.
That leaves `serial-getty@ttyFIQ0.service` / `agetty` able to render a login
banner but unable to execute `/bin/login`, so no password can ever produce a
shell; the console simply returns to its banner forever. This is a permanent,
structural package-graph gap, not slot corruption or a one-off: `login` was in
neither `shared.list` nor any delta list, and no installed package pulled it in.

Installing Debian trixie-security `login` **1:4.16.0-2+really2.41.5-0+deb13u1**
inside each chroot immediately restored `/bin/login` and `/usr/bin/login` (133560
bytes) with zero broken or new dependencies beyond the already-installed `libc6`,
`libpam0g`, `libpam-modules` and `debconf`. `shared.list` now names `login`
explicitly in its Console section so every future RK3588 and x86 image has a
functional UART recovery path. Guards: `mkosi-image-contract.bats` "runtime
packages: login is installed so UART/serial console recovery works" and "runtime
packages: login reaches the resolved runtime package set (rk3588 + x86)".

**Historical baked-key ownership contract (superseded for new images):** the
following incident explains why numeric `_apt` ownership remains necessary for
the packaged key after tar/ext4 assembly. The runtime executor no longer bakes
`APT_CLIENT_*` into `/etc/apt/certs`; `ceralive-apt-credentials` supplies the key
under `/usr/share/ceralive/apt-credentials` from the app layer instead. The
Debian-source deduplication and arch-qualified source constraints still apply.

**Baked mTLS client key MUST be `_apt`-owned, exactly ONE Debian source, AND an
arch-qualified apt.ceralive.tv URI — else on-device `apt-get update` is 100% broken** [EXISTS]

The normalized rootfs tar preserves numeric uid/gid metadata. It must never use
`tar --owner=0 --group=0`: that would undo the `_apt:root` handoff after the
mkosi tree passed its checks, so the RAUC payload would install the private key
as unreadable `root:root 0400` while every build-tree assertion remained green.
The same rule applies to `lib/build-bundle.sh`'s supported directory-input path;
both rootfs-tar producers are covered by the APT ownership contract test.

The device apt config (`mkosi.postinst.chroot::setup_ceralive_repository` +
`configure_minimal_apt`, twinned in `customize/apt-ceralive-repo.sh`) had three
device-runtime bugs, confirmed live on real Rock 5B+ hardware:

- **mTLS client KEY unreadable by apt's sandbox.** The key was baked
  `root:root` mode `0600`, but apt runs its https fetcher as the sandbox user
  `_apt` (`APT::Sandbox::User "_apt"`, uid 42/group nogroup) — which cannot read a
  root-owned `0600` file. `apt-get update` failed `Err … apt.ceralive.tv … Could
  not load client certificate (/etc/apt/certs/client.crt, SslCert option) or key
  (…client.key, SslKey option): Error while reading file` (the cert/key PAIR was
  valid + matched — a pure permission bug, not missing/corrupt/wrong-path). Fix:
  `chown _apt:root /etc/apt/certs/client.key` + `chmod 400` (owner-read only); the
  public `client.crt` stays `644 root:root`. Do NOT weaken `APT::Sandbox::User` to
  `root` — that disables apt sandboxing fleet-wide. The BUILD-time fetcher
  (`lib/fetch-debs.sh::fetch_first_party`) carried exactly that override and no
  longer does; see the build-time apt-sandbox bullet in the "First-party .deb
  fetch" KEY FACT above for the privilege-aware replacement.
- **Duplicate Debian source.** mkosi's own release-named bootstrap source
  (`/etc/apt/sources.list.d/${RELEASE}.sources` = `bookworm.sources`, with
  `deb-src` + `bookworm-debug`) leaks into the base rootfs and is inherited down
  base→platform→runtime→app, duplicating the canonical `debian.sources` and making
  apt warn `Target Packages … is configured multiple times`. `configure_minimal_apt`
  now `rm -f`s `${RELEASE}.sources` (+ `armbian.sources` + legacy `sources.list`)
  before writing `debian.sources`, so the device ships EXACTLY ONE Debian source.
  Runtime-layer removal suffices: the app layer inherits the runtime tree
  (`BaseTrees=%O/runtime`) and installs first-party `.deb`s with local `dpkg`
  WITHOUT re-bootstrapping apt repo metadata (`app/mkosi.conf`), so it never
  regenerates the stray. The apt.ceralive.tv origin-990 pin is untouched.
- **Non-arch-qualified apt.ceralive.tv URI (404 on Release).** `setup_ceralive_repository`
  wrote `ceralive.sources` `URIs: …/dists/${CHANNEL}/` — but apt-worker serves the
  first-party repo at `…/dists/${CHANNEL}/binary-${arch}/` (flat `Suites: ./`).
  The bare URI made apt fetch `dists/stable/./Release` → `404 Not Found` → `E: The
  repository … does not have a Release file`, so no origin-990 index ever loaded
  (masked until the mTLS fix let the request reach the origin). The URI is now
  `…/dists/${CHANNEL}/binary-$(dpkg --print-architecture)/`, matching the
  known-working `fetch-debs.sh::fetch_first_party` and the customize module twin
  (which already carried the arch axis — a postinst-vs-module drift, same class as
  the origin-pin drift the `apt-preferences-baked` guard catches).

Guard: `tests/apt-mtls-and-dedupe.test.sh` (Part A static: BOTH tracks
`chown _apt` the key + `rm` the `${RELEASE}.sources` dupe + arch-qualified
`binary-<arch>/` URI + no lingering root-owned `0600` key; Part B rootless-namespace
runtime: the real `configure_minimal_apt` leaves exactly one Debian source), wired
into `run-tests` and `package-contract.bats §22` "the build path makes client.key
_apt-readable and dedupes Debian sources".

**The boot stack is frozen against on-device apt — dpkg holds are PRIMARY, the apt
pin is supplementary, and RAUC consults NEITHER** [EXISTS]

`docs/partition-contract.md` §1 rule 3 ("Kernel rides with the rootfs") makes
kernel/DTB/initrd part of a RAUC **slot**, so the only sanctioned way to change them
is writing a whole new slot. Nothing enforced that: the shipped image carried **zero
dpkg holds**, so an `apt-get upgrade` on a running device would replace the kernel
underneath a slot the A/B selector had already committed to — leaving the rollback
target a slot whose kernel nobody tested, with modules, DTBs and the initramfs hook
output all half-swapped mid-uptime.

`postinst-lib.sh::freeze_boot_packages` (called LAST in the runtime executor's
`main()`, after every apt transaction that layer performs) bakes two layers:

- **`apt-mark hold`** on each package — the primary mechanism. It lands in
  `/var/lib/dpkg/status` as `Status: hold ok installed`, and it is the only one of
  the two that also blocks the **explicit** `apt-get install <pkg>` form. The build
  VERIFIES each hold against `apt-mark showhold` and `die`s if one did not land —
  same fail-closed discipline as `mask_service`, for the same reason (a silently
  unapplied hold ships an apt-upgradable kernel on an image that passes every other
  gate).
- **`/etc/apt/preferences.d/ceralive-kernel-freeze`** — one `Package:` / `Pin:
  version <installed>` / `Pin-Priority: 1001` stanza per package.

**The pin is name+version, NOT origin, and that is forced rather than chosen.** The
boot BSP is installed from mkosi's LOCAL, build-time-only `file:/repository`, which
does not exist on the shipped device — those packages carry no apt-origin identity
there at all, so no `Pin: origin …`/`Pin: release …` expression can designate "the
staged local set". Do not "improve" this into an origin pin like the
`apt.ceralive.tv` 990 one; it would match nothing. **The pin is bypassable and that
limitation is documented in the generated file itself**: `apt-get install
<pkg>=<version>`, `--allow-downgrades`, `-o Dir::Etc::Preferences=`, and `dpkg -i`
all ignore apt preferences. That is exactly why the hold is primary.

**RAUC does not consult dpkg holds, and must not be expected to.** It never runs
dpkg or apt — it `mkfs`es and writes the whole **inactive** slot, so the running
slot's holds are not on its code path and a held kernel neither blocks nor filters
an install. Because the kernel rides inside the rootfs, the new slot arrives with
its OWN `/var/lib/dpkg/status` carrying the holds ITS build baked, and those govern
that slot's apt from its first boot. **Each image freezes itself** — the freeze is
not fleet state an update has to preserve, migrate or re-apply, and there is nothing
to unhold before an update or re-hold after one.

**The freeze set is manifest-resolved (`KERNEL_PACKAGES`/`DTB_PACKAGES`/
`UBOOT_PACKAGES`/`FIRMWARE_PACKAGES`), never hardcoded** — the U-Boot package name
differs per board (`linux-u-boot-rock-5b-plus-vendor` vs
`linux-u-boot-orangepi5-plus-vendor`), so a literal list would freeze one board
only, and a `--variant` build's source-built kernel package is picked up
automatically. Those four names are already on the `orchestrate.sh` `env_names` ↔
`mkosi.conf` `PassEnvironment=` lockstep; read empty in the subimage the freeze
would be silently vacuous.

**First-party CeraLive packages are NEVER held** — `cerastream`, `ceralive-device`,
`srtla`, `libsrt1.5-ceralive`, `gstreamer1.0-libuvcsrc`,
`rauc-hawkbit-updater` and the nine ModemManager closure packages must stay
apt-updatable, because that is the update path CeraUI's `system.startUpdate()`
drives. `CERALIVE_NEVER_FREEZE_PKGS` refuses them **by name before any hold runs**
(a manifest that routed one into a boot-BSP field fails the build), and the function
re-checks the hold list afterwards. **No `unattended-upgrades` is installed**, and
adding one is forbidden: the OS updates through RAUC and the app layer through an
operator-driven apt transaction.

Guards: `tests/kernel-freeze-guardrails.test.sh` (static contract; the real
function against stubbed dpkg/apt-mark for both boards' U-Boot names; four
fail-closed legs — first-party in the set, a hold that does not land, a partial
freeze on a full build, a clean parity-build no-op; and a **real `apt-get -s
upgrade`** against a synthetic apt root offering a newer kernel, with a non-vacuity
leg proving the unfrozen fixture DOES offer it, the hold and the pin each blocking
it independently, and `cerastream` still upgrading with the whole freeze in place)
plus `package-contract.bats` §31 (9 structural tests, mutation-verified). Full contract:
[`docs/kernel-freeze-contract.md`](../kernel-freeze-contract.md).

**`ceralive.service` ordered `After=cerastream.service` — soft boot-race hint (never
`Requires=`)** [EXISTS]

`ceralive.service`'s boot step `initPipelines()` connects to cerastream's control
socket **exactly once**, so if cerastream isn't up yet the connection fails
permanently for that boot. Confirmed live: `cerastream.service` started ~2 minutes
AFTER `ceralive.service` in one boot instance, and `systemctl show ceralive -p
After` had NO mention of `cerastream.service`. `setup_cerastream_ordering` (in
`customize/postinst-lib.sh`, called from the runtime `mkosi.postinst.chroot`) bakes
an ADDITIVE drop-in
`/etc/systemd/system/ceralive.service.d/30-cerastream-ordering.conf` with
`After=cerastream.service`, installed from the committed standalone artifact
`mkosi/runtime/ceralive-cerastream-ordering.dropin.conf` (the SAME
standalone-artifact + `postinst-lib.sh` setup-function idiom as the avahi/TLS
drop-ins; additive to the `ceralive.service` unit shipped by the CeraUI `.deb`, like
`10-data-persistence.conf` / `20-paseto-public-key.conf`). **ORDERING-ONLY — never
`Requires=`**: `ceralive.service` MUST still boot and serve its "engine unavailable"
degraded state (CeraUI `helpers/boot-guard.ts::guardNonCritical` fail-soft boot
design) if cerastream is ever genuinely absent/masked, and `After=` on an
out-of-transaction unit is a harmless no-op. This is the systemd-level ordering half
only — a CeraUI-side retry/resilience fix for the one-shot connect lands separately
in that repo. Guards: `postinst-wiring.bats` "cerastream ordering: an additive
After=cerastream.service drop-in is baked …" + "… is ordering-ONLY (no
Requires=/Requisite=/BindsTo= hard dependency)" (+ fail-closed + executor-wiring
cases).

**Supported-modem matrix + the WWAN module-presence check, which is FAIL-CLOSED
on the USB datapath and advisory only on MHI** [EXISTS — severity split 2026-09]

The cellular stack (ModemManager + libqmi/libmbim + usb-modeswitch, SRTLA modem
source-routing, the M.2 SIM quirk, and the known-good modem table) is documented
as-is in [`docs/modem-matrix.md`](../modem-matrix.md). That runtime stack
is **not** touched here — the doc only describes it.

`lib/check-wwan-modules.sh` inspects a kernel `.deb` (or an extracted module
tree) and reports each modem module as loadable (`=m`, a `<mod>.ko` file),
built-in (`=y`, in `modules.builtin`), or present via `modules.alias`. It answers
a question **no other gate in this repo answers**: `lib/verify-kernel-config.sh`
proves a SYMBOL RESOLVED in the built `.config`, while this proves a `.ko`
actually SHIPPED in the built package. A config gate can be green while the
`.deb` is missing the module.

**Severity is split, and the two halves are different claims:**

| Class | Modules | On a miss |
|---|---|---|
| **REQUIRED** (9) | `qmi_wwan` `cdc_mbim` `cdc_wdm` `option` `cdc_ether` `cdc_ncm` `cdc_acm` `qcserial` `usb_wwan` | names the module and **EXITS NON-ZERO** |
| **ADVISORY** (4) | `mhi` `mhi_wwan_ctrl` `mhi_wwan_mbim` `rndis_host` | prints an `ADVISORY` line, still exits 0 |

The required nine are the USB datapath both shipped boards' modems bind through,
so a drop is a fleet-visible "no modem" rather than a risk — which is exactly why
being advisory was the wrong severity for them. **The check used to be advisory
in its entirety**, mirroring the BSP drift-guard, and that is what let PR #144's
gap sit open: a warning nobody has to act on is not a gate. The advisory four are
advisory for stated, per-class reasons rather than caution — the MHI three are
the PCIe/M.2 transport and **no CeraLive board has qualified a PCIe modem**, and
`rndis_host` is the fallback path QMI/MBIM already cover for every modem in the
known-good table. Promoting any of them needs a board that proves it.

**`CERALIVE_WWAN_CHECK_ADVISORY=1` restores the pre-split behaviour exactly** —
every module, required ones included, is reported ADVISORY and the check exits 0.
It exists for bisecting a kernel change or probing a deliberately narrow tree,
never for a release build, and it announces itself in the log so a transcript
cannot hide it. Any value other than `0`/`1` is **refused**, not guessed at:
`=true` silently reading as "off" would be a gate an operator believes they
disabled and a build believes is armed.

**The module set is written down exactly ONCE, and that is enforced rather than
asked for.** `WWAN_MODULE_TABLE` carries `<CONFIG symbol>|<module>|<severity>`
rows; `WWAN_REQUIRED_MODULES`/`WWAN_ADVISORY_MODULES` are DERIVED from it and a
test fails on any literal re-list. The module NAME cannot be derived from the
symbol — `CONFIG_USB_WDM` builds `cdc-wdm.ko`, `CONFIG_USB_ACM` builds
`cdc-acm.ko`, `CONFIG_USB_SERIAL_QUALCOMM` builds `qcserial.ko` — so the binding
has to be written somewhere; keeping the symbol beside it is what makes that one
write CHECKABLE against `manifests/kernel/required-symbols.list` **in both
directions**:

1. every symbol in the table must be pinned in the manifest, and
2. every valued (`=y`/`=m`) `CONFIG_USB_NET_*` / `CONFIG_USB_SERIAL_*` /
   `CONFIG_MHI_*` row in the manifest must reach the table. That candidate set is
   DERIVED, not a third hardcoded list — bare rows are `menuconfig` PARENTS
   (`CONFIG_USB_SERIAL`, `CONFIG_USB_NET_DRIVERS`) that build no module of their
   own, so "has a value" is what separates a leaf from its gate.

Direction 2 is the regression that already happened: **PR #144 declared
`CONFIG_USB_NET_RNDIS_HOST` in `manifests/kernel/rk3588-edge.fragment` and
nothing told the checker**, so the only signal for a shipped-`.ko` drop skipped
it in silence for three releases (todo-50 finding D1). Deleting that table row
now fails the suite.

**`mtk_t7xx` is deliberately NOT a table row.** `CONFIG_MTK_T7XX` is in neither
the fragment nor `required-symbols.list`, so it has no manifest row to be
cross-checked against and adding it would break the lockstep gate in the exact
direction the gate protects. It keeps its own separate native-M.2 probe, which is
advisory and runs on every tree. It joins the table the day the symbol is
declared — the same hardware-evidence decision, not an extra one.

- Hyphen/underscore aware (the `cdc_wdm` module ships on disk as `cdc-wdm.ko`,
  and `cdc_acm` as `cdc-acm.ko`).
- The `option` module is matched by an exact `option.ko` basename, a
  `…/option.ko` `modules.builtin` entry, or a `modules.alias` module token —
  **never** a bare `option` substring (a known false-positive trap).
- Asserts a `.deb` extractor (`dpkg-deb`, or `ar`+`tar`) before opening a `.deb`.
  An input it cannot inspect at all stays a warn-and-pass: that is a statement
  about the host's tooling, not about the kernel's modules.
- It still edits nothing — not `shared.list`, not the kernel config. The only
  thing it changes is its own exit status.
- **The FAIL path `exit`s rather than returning non-zero, and that is not
  interchangeable.** A non-zero RETURN from the top-level call trips
  `common.sh`'s ERR trap, which prints `ERROR at …: return "${rc}"` UNDER the
  verdict and reads as the checker having crashed — sending a reader to this file
  instead of to the module it just named. Disarming the trap from inside the
  function cannot work either: with `errtrace` unset, bash removes the ERR trap
  for the duration of a function and restores it on return.

Guards: `tests/package-contract.bats` §17 (16 cases — the three scenarios, each
newly-required module driven out one at a time, both lockstep directions, the
single-source rule, the opt-out and its refused-value leg, and `--help`).
Mutation-verified: deleting the `rndis_host` row, demoting `cdc_acm` to advisory,
accepting a bad opt-out value, adding an unpinned table row, and dropping the
fail-closed return each fail the suite.

**KNOWN DOC GAP, deliberately not fixed here:** the WWAN block comment in
`manifests/kernel/rk3588-edge.fragment` still says "the six modules
lib/check-wwan-modules.sh binds the modem stack to". It is now nine required plus
four advisory. The sentence was left alone because that file was another change's
territory; the lockstep it describes is enforced by the two gates above rather
than by the comment, so this is a stale sentence and not a stale contract.

**The board-gated M.2 SIM quirk rows now SHIP — `CERALIVE_BOARD_QUIRKS` is how a
board-manifest fact crosses the subimage boundary** [EXISTS — fixed 2026-08-19]

`customize/quirks.sh` is (like `udev.sh` before it) a `run-all.sh` RUNTIME module,
and `run-all.sh` is invoked from exactly one site (`mkosi.images/base/mkosi.conf`)
as `run-all.sh base`. `run-all.sh runtime` — the selector that includes `quirks` —
is invoked nowhere in the real build, so `dispatch_quirks` /
`handle_m2_modem_sim_workaround` were correct, unit-tested
(`mkosi/customize/test-quirks.sh`) and reached NO emitted image, for the life of
the feature. Another instance of the dead-writer trap.

**It could not be a one-line row-port into `setup_hardware_access`.** That writer
is UNCONDITIONAL (every board); the M.2 SIM rows are board-GATED, and a mkosi
SUBIMAGE CHROOT has no board manifest and no way to resolve one —
`quirks.sh::resolve_manifest` needs a real file path or `CERALIVE_BOARD_MANIFEST`,
and neither exists on that side of the env boundary. Hardcoding the rows into the
unconditional writer would have destroyed the gating.

**The precedent that solved it already existed: `CERALIVE_MODEM_PORTS_SLOTS`.**
The fix follows it exactly rather than inventing a mechanism.

```
manifests/boards/<b>.yaml  quirks: {m2_modem_sim_workaround: required, …}
  └─ resolve.py flatten            -> QUIRKS_M2_MODEM_SIM_WORKAROUND='required'
     └─ orchestrate.sh collapse    -> CERALIVE_BOARD_QUIRKS="name=value name=value"
        └─ env_names + mkosi.conf PassEnvironment=
           └─ postinst.d/hardware.sh::apply_board_quirks   (LIVE ./build writer)
              └─ /etc/udev/rules.d/99-ceralive-hardware.rules
```

Five things worth knowing before touching it:

- **The resolver already flattened `quirks:`** — `QUIRKS_<NAME>` params existed
  and were simply never consumed. Nothing in `resolve.py`, the schema or any
  manifest changed; only the collapse + forward + consume half is new.
- **`apply_board_quirks` lives in `postinst.d/hardware.sh`, not in
  `setup_hardware_access`, and it is called immediately AFTER it.** That writer
  `cat >`-TRUNCATES the rules file, so a gated append has to follow it — and
  keeping it a separate function is also what kept `mkosi.postinst.chroot` well
  under `ci/postinst-drift-check.sh`'s ceiling (one call line, not a rule block).
  The ordering is asserted by line number in the guard, not left to review.
- **EMPTY is the fail-closed state, and it is also the PassEnvironment-drift
  state.** A board with no `quirks:` block resolves no `QUIRKS_*` params at all,
  so the value is empty and NOTHING is emitted — which is exactly what a dropped
  `PassEnvironment=` entry would also produce. That is the safe direction (a
  board silently loses a workaround, never silently gains one), but it is why the
  lockstep guard in `mkosi-image-contract.bats` matters here as much as anywhere.
- **Value semantics are one notch STRICTER than `quirks.sh`.** That module parses
  KEYS and ignores values, so `m2_modem_sim_workaround: false` would still apply;
  `apply_board_quirks` refuses a falsey value (`false`/`0`/`no`/`off`) because the
  schema admits booleans. Absent/empty value still applies (declaration by
  presence). Unknown quirks warn and continue, as `quirks.sh` does.
- **`usb_power_optimization` is deliberately NOT ported.** Its handler turns USB
  autosuspend on for every USB device, which is a real runtime behaviour change on
  a board whose job is holding several cellular modems up. It has never shipped,
  so there is no regression to preserve, and enabling it needs its own change with
  its own hardware evidence. The live dispatch LOGS it as declared-but-not-applied
  rather than dropping it silently. `hdmi_input_emi_shield` stays DEFERRED
  (DT-level), same verdict `quirks.sh` records.

Guard: `tests/board-quirk-udev-rules.test.sh` (29 checks, registered
`default-shell`). It executes every arrow above rather than grepping any of them:
the REAL resolver runs against the REAL board manifests, the REAL collapse block
is lifted out of `orchestrate.sh` by its own markers and run on that output, and
the REAL `apply_board_quirks` writes into a scratch sysroot seeded with the LIVE
writer's own rules heredoc. Both directions are proven — `rock-5b-plus` gets
exactly two `ID_MM` rows, `orange-pi-5-plus` gets a file byte-identical to the
live writer's payload. Mutation-verified: dropping the call site, dropping the
`PassEnvironment=` entry, ungating the falsey check, moving the call ahead of
`setup_hardware_access`, and dropping the drift-gate registration each fail it.

**ModemManager 1.24 closure + support companion — first-party app-layer install** [EXISTS]

The device's core cellular stack is the **CeraLive ModemManager 1.24 fork**
(`~ceralive.3`, modem-stack v1.4.0), not Debian's ModemManager. Nine
ELF-shipping packages — `modemmanager` + `libmm-glib0` + `libmbim-glib4`/`-proxy`/
`-utils` + `libqmi-glib5`/`-proxy`/`-utils` + `libqrtr-glib0` — are staged
first-party (`FIRST_PARTY_APT_PKGS`), exact-pinned in
`manifests/first-party-deb-versions.txt`, and classified `RUNTIME_APP_PKGS` by
the app postinst (`app/mkosi.postinst.chroot`). Their local `dpkg -i` **upgrades**
the Debian modem packages the runtime layer pulled transitively via `shared.list`
(`modemmanager`/`libqmi-utils`/`libmbim-utils` stay there to resolve the full
dependency tree; external deps — GLib/`libgudev`/`polkit`/systemd — come from
Debian). `ceralive-modem-support=1.4.0` is the Architecture: all companion from
modem-stack v1.4.0; it is staged exactly once and classified `RUNTIME_APP_PKGS`,
never added to `shared.list`. `modem-stack` is in `REPOS` only for fetch-banner
provenance; its pin does not select a downloaded package version. The `Package: *`
origin-990 pin keeps the fork winning on-device.
`mobile-broadband-provider-info` (ModemManager's APN database, a `Recommends:`) is
an explicit `shared.list` entry. Full source-of-truth: `docs/modem-matrix.md §1`.
Guards: `postinst-wiring.bats §23` (closure membership, RUNTIME_APP_PKGS classification,
exact pins, origin-990 wildcard coverage, DRY_RUN resolution) +
`tests/app-layer-modem-closure.test.sh` (executable install/classification).

**Packaged modem files have two image-level ownership gates.** udev resolves
rules by basename and gives `/etc` precedence over `/usr/lib`, so a same-named
image rule can silently replace a packaged rule while dpkg still reports the
package intact. `lib/shared/modem-support-lib.sh` detects that shadowing and
checks every path in `manifests/modem-support-ownership.txt` has exactly one
package owner. `lib/parity-check.sh` runs both at `[7/9]`; the two registered
offline suites inject a basename collision, an orphan, and duplicate ownership.

**`uhubctl` is a manual recovery tool, never an automatic policy.** It ships from
Debian `shared.list` so an operator can power-cycle a physically wedged USB modem
on a remote board. No service, timer, udev rule, or modem provider invokes it:
an automatic port power cut during a live stream would drop that bond link.

**The native FM350 check runs on EVERY tree, and it is advisory.**
`lib/check-wwan-modules.sh` reports `mtk_t7xx` for whatever module tree it is
pointed at. It used to be scoped to a `*-vendor-rk35xx` release, because the
interesting subject then was a prebuilt Armbian package's own bytes; that track
is retired, every kernel is now built from pinned source, and a source-built
module set is exactly as inspectable — so the scoping is gone and an absence is
said out loud instead of skipped. `tests/package-contract.bats` §17 carries an
absence guard against the release-marker branch returning. The USB `0e8d:7127`
bench personality remains no evidence that native PCIe `14c3:4d75` support
exists, and this probe stays advisory in every case: it is separate from the
required/advisory `WWAN_MODULE_TABLE` split above precisely because
`CONFIG_MTK_T7XX` is declared nowhere, so there is no manifest row to hold it to.

**`orchestrate.sh` `[3/9]` partitioner allowlist MUST cover every
`FIRST_PARTY_APT_PKGS` entry.** After the fetcher stages all 15 first-party `.deb`s
into `<staging>/debs/`, the `[3/9]` step in `lib/orchestrate.sh` partitions each
staged `.deb` into BSP vs first-party by an exact package-name allowlist
(`firstparty_names`). A REAL (non-`DRY_RUN`) build `die`s with `unclassified staged
package` if a fetched first-party package is missing from that allowlist. The 9
ModemManager-closure packages were added to `FIRST_PARTY_APT_PKGS` (fetcher) but not
to `firstparty_names` (partitioner), so the first full build after that landed blew
up at `[3/9]` — invisible to CI because the PR gate only runs `DRY_RUN=1` plan-only
builds (the partitioner never runs there). `firstparty_names` now lists all 15. Guard:
`tests/firstparty-classification.test.sh` (sources `FIRST_PARTY_APT_PKGS` from the
fetcher and asserts the partitioner allowlist is a superset). Wired into `run-tests`.

**Fail-closed modem slot-UID naming (`modem_ports`)** [EXISTS]

The board manifest carries an optional `modem_ports` block that gates a udev
generator, `mkosi/customize/udev.sh::generate_modem_slot_uid_rules`. It is
**fail-closed**: while `status: unverified` (the shipped default on every board —
verifying a slot map needs a physical modem on that exact board to read each
slot's real `ID_PATH`) the generator emits **NO** generated
`78-mm-ceralive-slot-uid.rules` and removes any stale one — **no permissive
fallback**. The **permanent generic modem rules** in `setup_hardware_access` (the
"USB Modem Devices (4G/5G)" `dialout` group-tag block) always ship and are NOT
touched. Only when a board is `status: verified` with `slots:` (`modemN` → `ID_PATH`)
does the generator emit one `ENV{ID_MM_PHYSDEV_UID}` rule per slot. The status/slots
reach the runtime subimage chroot via `CERALIVE_MODEM_PORTS_STATUS`/`_SLOTS`
(orchestrate.sh `env_names` ↔ `mkosi.conf` `PassEnvironment=`, same lockstep the
interface-naming vars use). Flipping to `verified` is a separate, hardware-gated
step (`docs/modem-matrix.md §7` discovery runbook) — **do NOT flip it without
reading real hardware ID_PATHs**. Guards: `postinst-wiring.bats §23` generator matrix
(unverified ⇒ zero rules; unset ⇒ unverified; verified fixture ⇒ rules emitted;
verified-with-no-slots ⇒ fail-closed; stale-file cleanup; generic-rules-untouched;
env lockstep).

**Stable HDMI-IN capture symlink (`/dev/hdmi-in` + `/dev/hdmirx`)** [EXISTS]

`mkosi/customize/udev.sh::setup_hardware_access` gives the RK3588 SoC HDMI-RX
capture node a persistent, collision-proof name via a `SYMLINK+=` rule keyed on the
parent platform **driver** (`DRIVERS=="rk_hdmirx"`), NOT on the `/dev/videoN` index.
This matters because a USB capture card can grab `/dev/video0` and renumber the SoC
HDMI-RX to a higher index — the enumeration-order conflict a bare node index cannot
avoid. The rule emits BOTH `/dev/hdmi-in` (human-readable) and `/dev/hdmirx`
(cerastream's canonical default HDMI device string, so the engine default resolves to
a real node). It is ADDITIVE: the two existing name-matched HDMI `GROUP="video"`
permission rules are untouched, and the engine still finds the HDMI device by driver
substring (`cerastream driver_is_hdmi_rx`), so the symlink is a stable
operator/diagnostic handle, not a new required routing dependency.

**Why `DRIVERS==`, not `ATTRS{name}==` (#74).** PR #73 first shipped the rule as
`ATTRS{name}=="rk_hdmirx"`. That never matches on real RK3588 hardware: the V4L2
node's sysfs `name` attribute is `stream_hdmirx`, while `rk_hdmirx` is the *driver*
bound to the parent platform device (`fdee0000.hdmirx-controller`). `DRIVERS==`
matches up the parent chain and is the correct key. Verified on device — both
symlinks resolve to the live HDMI-RX node:

```
/dev/hdmi-in -> video0     /dev/hdmirx -> video0
v4l2-ctl -d /dev/video0 --info  →  Driver name: rk_hdmirx
```

Guard: `postinst-wiring.bats` "hdmi-in: a driver-keyed SYMLINK rule gives the SoC HDMI-RX a
stable /dev/hdmi-in node" — asserts `DRIVERS==` (and explicitly rejects a re-slip to
`ATTRS{name}==`), not `video0`-pinned, both symlink tokens, and the original
permission rules preserved.

**The HDMI-RX EDID ships as TWO profiles, one of which is selected per DEVICE on
`/data` — and Y420CMDB vs Y420VDB is the byte that decides whether the choice
means anything** [EXISTS — offline-verified, NOT board-proven]

The receiver has no EDID of its own, so `ceralive-hdmirx-edid.service` writes one
at boot. The image now carries **both** committed blobs and programs exactly one:

| Profile | Advertises | For |
|---|---|---|
| `full` (default) | 4K60 at 594 MHz over RGB/4:2:2, HF-VSDB with SCDC Present + 600 MHz Max_TMDS_Character_Rate, plus a **Y420CMDB** marking VIC 97/96 as ALSO 4:2:0 | the permissive posture — everything the receiver can take |
| `robust-4k60` | an HDMI 1.4-class posture: **no HF-VSDB at all** (so no SCDC, 300 MHz ceiling), 4K60 offered ONLY through a **Y420VDB**, preferred DTD 4K30 @ 297 MHz with 1080p60 second | a source that cannot hold a clean 594 MHz link, so it falls back to safer signalling instead of failing |

Six things here are decisions rather than detail, and each is a way to get this
wrong that still produces a structurally valid EDID:

- **Y420CMDB (ext tag 0x0F) and Y420VDB (0x0E) differ by ONE BYTE and mean
  opposite things.** A Y420VDB lists VICs supported **only** in 4:2:0; a Y420CMDB
  is a bitmap over the ordinary Video Data Block saying already-listed modes are
  **additionally** 4:2:0-capable. `full`'s 4K60 modes are genuinely RGB/4:2:2, so
  it must use the capability map — a Y420VDB there would delete the RGB path.
  `robust-4k60` makes the 4:2:0-only claim, so it must use the Y420VDB **and**
  remove VIC 97/96 from the ordinary VDB, because a VIC in both blocks is not
  4:2:0-only. `edid-decode --check` accepts the swap in either direction, which
  is exactly why each profile asserts its own block AND the absence of the other,
  and why `y420-block-swap` is a committed negative fixture.
- **The Y420CMDB bitmap indexes SVD POSITIONS, not VICs**, LSB-first per byte. It
  is derived from the live SVD list in the generator rather than hardcoded:
  reordering the VDB silently repoints a hardcoded bitmap at the wrong modes.
- **YCbCr 4:4:4 is dropped from BOTH profiles**, deliberately. The engine cannot
  consume NV24, so advertising 4:4:4 invites a format the pipeline would have to
  discard. That is a claim about the ENGINE; re-adding the bit belongs with the
  change that teaches the engine NV24, not with a receiver change.
- **The legacy HDMI VSDB reads 300 MHz in both profiles and that is not a typo
  for 340.** 300 MHz is what the HDMI 1.4b VSDB field expresses here; the 340 MHz
  figure people reach for is HDMI 2.0's SCRAMBLING THRESHOLD, a different field
  of a different block (the HF-VSDB). In `full` the >300 claim is the HF-VSDB's;
  in `robust-4k60` there is no HF-VSDB, so this 300 MHz IS the advertised ceiling.
- **Each profile carries its OWN product code** (`full` 0x0002, `robust-4k60`
  0x0003; the pre-profile 0x0001 is retired, not reused). A source caches an EDID
  on manufacturer + product code + serial, so two different advertisements under
  one code is how a camera keeps negotiating against last week's profile.
- **Whether a real source actually picks 4:2:0 when offered `robust-4k60` is an
  EMPIRICAL, per-source question.** Nothing here claims it does. This work
  produces a correct, spec-conformant blob; the behaviour of any given camera is
  a bench matrix that has not been run.

**The selector is ONE file with ONE key, on `/data`.**
`/data/ceralive/hdmirx.conf`, key `hdmirx.edid_profile`, value `full` or
`robust-4k60`. `/data` because that is the only partition an A/B OTA preserves
(`docs/partition-contract.md`) — a rootfs-slot path would drop the operator's
choice on the next update, silently, and the board would come back on the
default. The file is **parsed, never sourced**: the key contains a dot so it is
not a shell identifier, and sourcing a device-writable file is root code
execution at boot. Every unhappy path resolves to `full` and LOGS why — absent
file, absent key, non-regular/unreadable file, a file larger than 64 KiB, an
unrecognised value (quoted verbatim in the warning), or a known profile whose
blob is missing. Only a missing `full` blob is fatal, because there is then
nothing to fall back to.

**`After=data.mount`, and NEVER `RequiresMountsFor=/data`.** The ordering is what
stops a board that selected `robust-4k60` being programmed with `full` because
the selector had not been mounted yet. `RequiresMountsFor=` would add a
`Requires=` too, so a board whose `/data` failed to mount would get **no EDID at
all** instead of the default one — strictly worse than losing the selection. An
`After=` onto a unit that does not exist is a no-op, so it is equally safe on a
board with no `/data`. The unit's existing no-hard-dependency contract with
`cerastream.service` is unchanged.

**WRITING AN EDID IS A LIVE RENEGOTIATION, so the kernel's `-EBUSY` is honoured,
never worked around.** `VIDIOC_S_EDID` drops HPD, writes, and raises HPD again;
under a live capture that is a source-side mode renegotiation mid-broadcast. The
HDMI-RX driver rejects the write with `-EBUSY` while the node is streaming, and
the script treats that as a TERMINAL, NON-RETRIED refusal: it is deliberately not
folded into the bounded retry (a stream lasts minutes, the budget is two attempts
a second apart), and it exits NON-ZERO, because `Type=oneshot` +
`RemainAfterExit=yes` would otherwise render an unapplied EDID as
`active (exited)`. Nothing on that path unbinds, forces or stops a stream, and a
test scans the script's executable lines to keep it that way. Boot is safe by
construction — nothing has opened the capture device yet.

**The profile list is written down THREE times and cannot be deduplicated**: a
subimage chroot can source neither `tools/gen-hdmirx-edid.py` nor the runtime
script, so the set appears in the generator's `PROFILES`, the runtime script's
`KNOWN_PROFILES`, and `postinst.d/hardware.sh`'s `HDMIRX_EDID_PROFILES`. A test
pins all three against `gen-hdmirx-edid.py --list-profiles`, so adding a profile
in one place is a red test rather than a blob nothing installs.

Guards: `tests/hdmirx-edid-contract.bats` (38 cases — install/enable/modes for
both blobs, the pinned per-profile SHA-256s, the three-copy profile lockstep, the
full runtime resolution matrix driven against the REAL shipped script with a fake
sysfs and a stub `v4l2-ctl` (default / selected / other-key / unknown / corrupt /
oversized / not-a-file / missing-blob / missing-default), the EBUSY refusal, the
`After=data.mount`-without-`RequiresMountsFor` pair, each blob passing its own
profile check and FAILING the other's, and four negative fixtures) plus the
`edid-conformance` CI job, which now runs drift, decoded-text currency,
conformity and a both-directions content table over every declared profile.

**Profile behaviour is not qualified by image inclusion.** The 2026-09-15 Rock
RGA candidate built and booted with these blobs. Generated-byte, `edid-decode`
and synthetic-script checks are proven offline, but that RGA receipt does not
exercise `robust-4k60` negotiation or profile switching. The `-EBUSY` half assumes a
kernel guard that is being implemented separately in `rk3588-kernel-patches`; the
script's handling is written to that contract and exercised against a stub, not
against a driver that has returned it.

**`snps_hdmirx` fails to PROBE at boot on Orange Pi 5+ — a TF-A/BL31 gap, no
`/dev/video*` HDMI-RX node exists on that board at all** [FINDING — not fixed]

Confirmed live on an Orange Pi 5+ this session (2026-08-08): `snps_hdmirx` never
binds, independent of any HDMI cable or signal being connected, so there is no
HDMI-RX capture node for cerastream or anything else to open. `dmesg` on the
board:

```
snps_hdmirx fdee0000.hdmi_receiver: assigned reserved memory node hdmi-receiver-cma
snps_hdmirx fdee0000.hdmi_receiver: hdmirx_phy_register_read wait cr read done failed
snps_hdmirx fdee0000.hdmi_receiver: error -ETIMEDOUT: interrupt not functioning, open-source TF-A is required by this driver
snps_hdmirx fdee0000.hdmi_receiver: probe with driver snps_hdmirx failed with error -110
```

The driver's own message names the cause: the interrupt path it needs is routed
through an SMC call into ARM Trusted Firmware (BL31), and the board's running
BL31 — `v2.13.0(release):armbian` — apparently does not carry or expose the
support `snps_hdmirx` expects. This is a firmware gap, not a kernel or DT
defect, and it sits upstream of anything in this repo's udev/manifest layer
(the `DRIVERS=="rk_hdmirx|snps_hdmirx"` symlink rule above is correct and
irrelevant here — there is no bound device for it to match).

The same session confirmed the SAME kernel/image family's `snps_hdmirx` probes
and polls **successfully** on a Rock 5B+ — `hdmirx_query_dv_timings port has no
link!` on that board is the expected/healthy "no signal" message, not a probe
failure. Per this file's boot-artifact documentation, each board's ATF/BL31 is
embedded in its own bootloader payload separately (Rock 5B+ ships
`u-boot-rockchip.bin`; Orange Pi ships `idbloader.img` + `u-boot.itb`), with no
shared `trust.bin` — so this narrows the gap to Orange Pi 5+'s own TF-A/BL31
build specifically, not a universal RK3588 or vendor-kernel issue.

This is a FINDING, not a fix: rebuilding ARM Trusted Firmware with the
SMC/interrupt-routing support `snps_hdmirx` requires is out of scope here and
has not been attempted.

**The USB-C connector stays DUAL-ROLE and the board ADAPTS to whatever the peer
turns out to be — the old force-source pin is RETIRED, it deadlocked against the
camera and broke charging** [EXISTS — board-validated on both RK3588 boards on
2026-08-27; NOT in any shipped release]

`/sys/class/typec/port0` is an FUSB302 TCPM connector (`feac0000.i2c/i2c-4/4-0022`)
that drives the DWC3 controller `fc000000.usb` through a `usb-role-switch`. The
device tree describes it as a **DRP** (dual-role) port, so every fresh boot comes up
reading `port_type = [dual] source sink`. A DRP port does not *choose* a role — it
toggles, and Try.SRC/Try.SNK arbitration on the CC lines settles it against whatever
is at the other end of the cable. When that arbitration lands the board in the
**SNK/device** role, the SoC's own controller is a USB *peripheral*: an attached
capture camera is not "slow to be detected", it is *undetectable*, because its bus
(`usb9`/`9-1`) is entirely absent from `/sys/bus/usb/devices/`. That is the mechanism
behind the long-standing operator complaint that the camera *sometimes* isn't
detected over USB-C.

The mechanism of record is `ceralive-typec-policy` — a udev-triggered, serialized
systemd oneshot installed by `postinst-lib.sh::setup_typec_policy` (called from
`configure_services`) from three committed artifacts under `mkosi/runtime/`:
`ceralive-typec-policy.sh` → `/usr/local/sbin/ceralive-typec-policy`,
`ceralive-typec-policy.service`, and `99-ceralive-typec-policy.rules`. It inspects
the port's CURRENT settled state and, when the port has settled `power_role=sink`
AND `data_role=device`, requests a bounded (≤2 attempt) **DR_SWAP** to `host`. That
is the whole generic write surface. The recheck service and timer are installed
on all boards but run only on Rock.

- **`port_type` normally stays dual.** Only a rear-powered Rock may briefly
  select source and then restore dual. See [Rock camera recovery](#rock-camera-recovery).
- **`power_role` is NEVER written** — the script contains no PR_SWAP path at all,
  omitted entirely rather than left dormant behind a flag. A PR_SWAP is a runtime
  role-swap *request*, and the campaign's own pre-registered rule routes a `MIXED`
  verdict down the same conservative branch as a flat rejection. Measured on the
  Rock 5B+ on 2026-08-27 against a healthy (88%) DJI Osmo Pocket 3, on a patched
  edge kernel that had already been given the PD dual-role capability bit: **4
  attempts across the whole session — 1 clean success, 1 timeout into
  `ERROR_RECOVERY`, 2 rejected** with `EPROTO` on the sysfs write. Capable, not
  reliable, so the shipped policy never asks.
- **`preferred_role=source` is requested on Rock with confirmed rear power**
  since #227, even without a partner. The boot device tree stays sink-first.

**Why udev + a policy oneshot now WINS the argument that the boot oneshot used to
win.** The retired `ceralive-typec-source.service` was a plain boot oneshot, and the
reasoning that chose it over a udev rule was sound *for a one-shot write of a static
attribute*: a unit can say `Before=cerastream.service` where a rule can only hope
coldplug wins the race, a rejected `ATTR{}` write is a log line rather than a failed
unit, and the kernel prints `port_type` as the whole bracketed menu (`[dual] source
sink`), so the obvious `ATTR{port_type}=="dual"` idempotency guard never matches and
silently does nothing. All three of those observations remain true and the bracket
parse is still carried by the shipped script. What retired the conclusion is that
the requirement changed from *write one attribute once* to *react to an attach*:

1. **A cold boot with the camera already attached settles BEFORE the boot oneshot
   would run.** There is no transition left to observe — the port is simply already
   sink/device by the time userspace is up. That exact scenario failed on
   2026-08-26 and is arm (1) of the validation below; a state-inspecting,
   udev-triggered policy passes it because it reads current state instead of
   assuming a fresh event.
2. **The peer is Rp-only, so forcing source cannot form an attachment at all.**
   Under a forced-source port the Osmo never presents Rd: **3/3 physical replicates
   scored `RD_ABSENT` — no attach formed** — each cycle hardware-confirmed by a real
   IRQ transition, so none was a stale read. Two Rp-presenting ends is an Rp↔Rp
   deadlock, and no amount of ordering fixes it.

The unit still owns the asynchronous-probe race the old one did: `port0` is created
by an asynchronous fusb302/TCPM probe, so a board with no Type-C class at all (x86)
and a port that never appears are both clean no-ops. The udev rules match
`ACTION=="add"` only, on the partner and the port, and hand off via `TAG+="systemd"`
+ `SYSTEMD_WANTS+=` to a single serialized oneshot — no blocking `RUN=` payload, and
no `ACTION=="change"`, because a DR_SWAP emits its own `KOBJ_CHANGE` on the same
device and an unguarded rule would retrigger itself forever. The unit keeps the
retired one's `Before=cerastream.service ceralive.service` ordering.

**Do NOT re-gate the DR_SWAP on identifying the camera.** An early revision required
seeing `idVendor 2ca3` on the USB bus before swapping, which is a circular
dependency: the camera can only appear on the board's bus *after* `data_role`
becomes host. It could never succeed for the real camera, and it was found and
removed during live validation. A charge-only peer's refusal is already safely
bounded by the 2-attempt cap — proven by arm (5) below, where a plain PD charger's
swap was refused with `Operation not supported` and nothing else was touched.

**Validation status, per board, 2026-08-27** (live migration off the legacy
mechanism, then per-arm verdicts; both boards on locally-built edge kernels, nothing
published):

| Arm | Result |
|---|---|
| (1) cold boot with camera attached from power-on | **PASS** — `data_role` swapped automatically with no manual command; `v4l2-ctl --list-devices` shows `DJIPocket3: OsmoPocket3` as a real capture device. The exact 2026-08-26 failure, now clean. |
| (2) hot-plug camera on a live board | **PASS** — `DR_SWAP attempt 1/2 succeeded: port0 data_role=host`; `/dev/video6`+`/dev/video7` bound to `uvcvideo`. |
| (3) reboot persistence | **PASS** — `port_type` read `[dual] source sink` immediately post-boot and stayed there through the swap; never contaminated by a force-source write. |
| (4) charging truth, Rock 5B+ | **RECORDED** — see the charging section below. |
| (5) charger/power-bank peer | **PASS** — board attached as SINK (`power_role: source [sink]`), the bounded DR_SWAP was refused `Operation not supported` twice and stopped, and `power_role` was never a write target. Dual use preserved with **no peer-type special-casing** in the script. |
| (6) Orange Pi 5 Plus re-check | **PASS** — migration clean, `port_type` `[dual]`, and the port settled `power_role=source data_role=host` on first attach with **no swap needed at all** (`no data-role swap needed` in the journal). |

**Historical charging results before the runtime preference.** Arms (4) and (6) are the same camera, the same
policy script (byte-identical sha256), and opposite outcomes, which isolates the
variable to the boards' DT `try-power-role`:

- **Orange Pi 5 Plus** carries `try-power-role = "source"` as its own pre-existing
  mainline default, unrelated to and unchanged by CeraLive. Natural DRP arbitration
  lands it source/host on first attach and charging worked immediately and reliably
  (operator-confirmed, 2026-08-27, kernel `7.1.7-ceralive-rk3588`). No software
  change was needed on that board.
- **Rock 5B+** shipped `try-power-role = "sink"`. With that value, the same camera
  landed mostly sink — no charge, with repeated `SNK_WAIT_CAPABILITIES_TIMEOUT` and
  no completed PD contract. That is the honest `MIXED`/no-in-band-charging outcome
  recorded in arm (4), and it is what an **unpatched** Rock does.
- **With the `try-power-role = "source"` edge-kernel patch applied** (Rock 5B+ only,
  mainline v7.2 series, `rk3588-kernel-patches` patch `0029`), the Rock's behaviour
  changed measurably. After a RAUC deploy of the patched kernel on 2026-08-27,
  `/sys/class/typec/port0/preferred_role` read `source` where it read `sink` before,
  and **every observed attach cycle landed the board as source with zero failures**:
  one fully instrumented cycle captured a textbook-clean PD source contract
  (`TOGGLING → SRC_ATTACH_WAIT → SRC_ATTACHED`, `VBUS on`, camera requesting
  `5000 mV, 3000 mA for 2000/2000 mA`, `SRC_NEGOTIATE_CAPABILITIES →
  SRC_TRANSITION_SUPPLY → SRC_READY` with no reset, timeout or reject, and the
  `vbus5v0_typec` regulator `enabled`), followed by multiple operator-driven
  unplug/replug cycles in which every `PRESENT` sample read `power_role: [source]
  sink` / `data_role: [host] device`.

Read that last bullet with its scope attached, because the scope is most of the
claim. It is a **qualitative multi-cycle improvement, not a numeric reliability
guarantee**; it is **Rock 5B+ only**; it requires the **patched EDGE (mainline v7.2)
kernel** and the **vendor 6.1 production track gains none of it**; and it is a
soft Try.SRC *preference* that still completes the normal CC-toggle handshake — the
opposite of the hard `port_type=source` pin that broke attachment 3/3. No delivered
wattage figure exists for either board: there is no VBUS current-sense part on the
i2c bus and the FUSB302 has no VBUS ADC, so the `tcpm_source_psy_*` hwmon
`curr1_input`/`in0_input` nodes read `0` even mid-contract. The proof here is
protocol-level throughout — VBUS enabled, PD contract accepted to `SRC_READY`,
regulator enabled — and `tcpm-source-psy-*/online` reads `0` while sourcing and is
never asserted as sourcing proof.

### Polling services

**[PARTIAL: host fixtures].** Only the periodic hostname reconcile and
Rock Type-C recheck services cap logging at notice and default untagged
output to notice. Keep failures visible and leave boot units uncapped.
The hostname helper records registration deferrals in
`/run/ceralive-hostname/registering-since` under the hostname lock.
Warn once after 300 seconds. Before that warning, a missing or invalid
clock gets one notice and timing restarts on recovery. After the warning,
retain `reported` through clock failures so going offline or observing
a non-registering state still logs the end of the deferral.

### Rock camera recovery

**Rock 5B+, back power confirmed [PARTIAL].** A camera
that advertises Rp but never drives VBUS leaves TCPM waiting in `SNK_DEBOUNCED`; no
partner object is ever created, so the partner-keyed correction never ran. The ten-second
recheck (first tick 8 s after boot) now performs the same `port_type=source` then `dual`
cycle when the back input is confirmed and no partner exists, at most
`CERALIVE_TYPEC_NOPARTNER_MAX` (3) times at empty boot and `CERALIVE_TYPEC_NOPARTNER_SPACING`
(30 s) apart. Normal mode never cycles blind. Only two confirmed back-input
samples permit correction. Never use a camera to power Rock or switch supplies.

Both Rock units hold the same lock through the last write. A blind probe
cannot mark a sink that arrives during settlement as failed. An attached
failure suppresses the registration that returns during the reset unless
both PD identity headers are nonzero and differ. An ambiguous replacement
within that window may therefore need a replug for charging.

The last correction receipt spaces attempts for the same peer by 10 s and
imposes a five-minute cooldown after three failures. A nonzero PD header
groups consecutive reattachments of a flapping charger; without one, use
the sysfs generation. Headers are not serial numbers. Correcting another
peer replaces the receipt.
Only 60 s of the same registration resets the separate blind budget.
A late IRQ never refills it. Spend it only after the final safety checks.

Normal mode checks the current partner after sampling power and again before
host work because systemd can coalesce adds. A lock timeout queues the add
separately from the lock holder's work. On confirmed rear power the timer
may finish a pending request within 60 s. Each request allows two writes,
with fresh partner, role and USB checks. On front or uncertain power only
normal mode may request host, with one extra quiet check after a deferral.
Neither mode writes `power_role`. Only repeated source preference errors
and swap refusals are throttled. Switch loss and recovery log on transition.

Write `dual` immediately after `source`, without another ADC wait. If interrupted,
repair source-only state under the lock before power or USB checks. In v7.2
TCPM, restoring dual does not reset a connected port. A disconnected port
resumes toggling. This exception does not authorize a new source cycle.

Before either a timer probe or a sink correction, check for a USB device under
`/sys/devices/platform/fc000000.usb/xhci-hcd.*/usb*/`. On Rock the DJI receiver
appeared as `usb9/9-1` before `port0-partner` appeared. A child on a nonzero
port blocks the cycle without spending a try. Bus numbers can change. Neither
a root hub interface (`9-0:1.0`) nor a device on another controller counts.

The host can start before a child appears. Require `device` from
`/sys/class/usb_role/fc000000.usb-role-switch/role` and no child both before
and after a 500 ms wait. The switch showed `device` at idle even when Type-C
still reported `host`. On one replug the policy reset xHCI 106 ms after it
started. After restart, enumeration began about 251 ms later. Defer if the
switch is unreadable or the IRQ total changes during the wait. This narrows
the race but cannot make a sysfs check and a role write atomic.

The port and partner add rules inspect current sysfs roles. A partner ends blind
probing. TCPM does not expose `SNK_DEBOUNCED` in Rock's Type-C class. The timer
compares the FUSB302 `fsc_interrupt_int_n` total in `/proc/interrupts` with
the last partner or reset sample. Activity with no partner allows one more
cycle, not a fresh series. After three tries, wait at least 60 s from the last
try. Time alone earns no cycle. Pending interrupts coalesce during cooldown.
An IRQ-gated retry needs two valid, equal counts and both USB checks to pass.
An unreadable switch or incomplete sample leaves the edge pending. The next
healthy tick can use it without another interrupt. A counter decrease at
either reading sets a new baseline without cycling. Only a later increase
can re-arm recovery. If both readings are absent, only bounded boot probes
and attached sink corrections remain possible, still subject to both USB
checks. Never drain the TCPM debug log.

An IRQ can mean detach or noise, not necessarily a plug. Activity during
the half-second reset settling window can coalesce with the reset itself.
No CC signal means no detectable connection. Test empty boot past the last
retry, late attach and repeated unplug/replug on back power; check source/host,
camera USB identity and UVC separately. This ships only in a new OS image.
Whether the camera then offers its webcam personality is the camera's own USB-mode
setting (the Pocket 3 enumerates `2ca3:0020` RNDIS/storage by default and `2ca3:0023` UVC
in webcam mode); nothing in the image switches it.

Guards: `runtime-services.bats` §18d "typec policy" covers installer +
enablement with the legacy script/unit asserted ABSENT, the udev handoff (both
`typec_partner` and `typec_port` add events, exactly two `SYSTEMD_WANTS+=`, zero
`RUN=`, zero `ACTION=="change"`), `Before=` ordering onto both media consumers, the
settled sink/device coldplug swap (driven with NO camera fixture present, which is
what disproves the retired camera-ID gate), bracket-parse idempotency against an
already-`[host]` port, the bounded two-attempt retry, the **no-write-capability**
assertion on `power_role` and outside the Rock guard on `port_type`/`preferred_role`, absent-partner and
unsettled-role no-ops, fail-closed missing source, and the `configure_services`
wiring. `setup_typec_policy` is registered in `postinst-drift-check.sh`'s
`CONSOLIDATED_FUNCS`. `tests/realhw-typec-matrix.sh` is the hardware-only drill that
produced the peer/DR_SWAP/PR_SWAP/charge verdicts above; it is never run by CI.

**What is still open, and what this work does NOT touch.** The **F19** electrical
item — spontaneous CC-line dropout, which can escalate into a full xHCI
host-controller teardown (`xhci-hcd.N.auto: remove, state 4` → `USB disconnect` →
`USB bus N deregistered`) — remains a **separate, still-open, never-root-caused**
problem. It was independently confirmed on this board class before any of this work,
firing spontaneously even at complete idle. On 2026-08-27 it was observed for the
first time *correlated* with a PR_SWAP write attempt, 2 of 2; whether the
role-transition transient causes the dropout or the timing is coincidental is **not
established** and is recorded as an open finding, not a conclusion. Role policy is
about which end wins arbitration; it does not and cannot fix CC lines dropping out
later. Separately, none of this changes the production kernel track: the shipped
 image now defaults to source-built mainline/`edge` 7.2; the vendor track and D3
 machinery were retired and preserved at `vendor-kernel-final`. This describes
 the build default, not fleet deployment or board qualification.

**The `pwm-fan` cooling device is never ASKED to run below 55 °C — so the fix is to
move ONE trip point, not to take over the fan** [EXISTS — code merged-ready, NOT in
any shipped release yet]

The RK3588 package thermal zone comes out of the device tree with two `active` trips
at 55 °C and 65 °C plus one `critical` trip at 115 °C, and its `pwm-fan` cooling
device (backed by hwmon `pwmfan`) declares
`cooling-levels = <0 120 150 180 210 240 255>`. Read on a live Rock 5B+ on 2026-08-05:
`thermal_zone0` (`package-thermal`) drives `cooling_device4` (`pwm-fan`, `hwmon7`),
and `trip_point_1_temp` is runtime-writable — a live round-trip `55000 → 40000 →
55000` succeeded cleanly. Idle SoC temperature on the same board measured **46-52 °C
at rest**, reaching the low 50s under light load.

So the board is silent through its entire normal operating range and the first thing
an operator hears is the fan snapping on at 55 °C, after heat has already
accumulated. **This is NOT the well-known "cooling-levels start too low to overcome
fan stiction" community defect** — an upstream Rockchip kernel maintainer confirmed
that PWM range reliably spins this fan, and the board's own behaviour agrees. The fan
works. It is simply not asked to run.

`ceralive-fan-curve.service` (a oneshot, installed by
`postinst-lib.sh::setup_fan_curve` from the committed standalone artifacts
`mkosi/runtime/ceralive-fan-curve.{sh,service}`) lowers the FIRST `active` trip of
the zone bound to the `pwm-fan` cooling device to **45000 m°C (45 °C)** — one named,
documented, env-overridable constant (`CERALIVE_FAN_TRIP_MILLIC`), checked against a
20-90 °C band so a retune can never push a trip up next to `critical`. 45 °C sits just
under the measured idle band on purpose: the fan idles at its lowest cooling level and
keeps a little air moving, instead of staying silent and then becoming audible. Be
honest about the trade — at the bottom of that idle band the fan will be turning most
of the time. That is the intent, and it is why the threshold is a constant rather than
a literal buried in the write.

**The safety property is that the fix reduces to a single sysfs write.** It does NOT
write `thermal_zone*/mode` (disabling a zone would ALSO disable the 115 °C critical
trip — categorically unacceptable), does NOT write `cooling_device*/cur_state` or the
hwmon `pwm1` node, does NOT touch `critical`/`hot`/`passive` trips, and runs no
polling or monitoring loop. It exits, and the kernel's `step_wise` governor does 100 %
of the fan control from that point on — which was live-proven correct on this board:
`cur_state` auto-steps `0 → 1` exactly at a real trip crossing and auto-reverts to `0`
when the temperature falls back. **Move the goalpost; do not replace the referee.**
Re-implementing a working kernel governor in userspace would be strictly more code and
strictly more risk for no gain.

**Discovery is generic, and hardcoding an index is the trap.** `thermal_zoneN` and
`cooling_deviceN` are registration-order artefacts — they differ per board, differ
between the vendor 6.1 BSP and the mainline/`edge` tree, and were confirmed
differently-numbered on real hardware this session. So the script scans
`/sys/class/thermal/cooling_device*/type` for the exact string `pwm-fan`, resolves
every `thermal_zone*/cdevN` symlink to find the binding zone (falling back to reading
`<cdevN>/type` directly), then walks `trip_point_0..` in **numeric** order — a glob
would sort `trip_point_10` before `trip_point_2` — and takes the first whose
`trip_point_N_type` reads exactly `active`. Kernel ABI reference:
`Documentation/ABI/testing/sysfs-class-thermal`.

**Board-agnostic and fail-soft by construction.** No thermal class, no `pwm-fan`
cooling device (x86-minipc, whose ACPI thermal tree is populated but has no such
device), no zone bound to one, or no `active` trip in that zone: informational log,
exit 0. Only ever LOWERS, so re-running is a no-op and a board someone already tuned
cooler keeps its value. A refused write is a **warning**, not a failure — the ABI
documents `trip_point_Y_temp` as "RO, Optional", so a zone with no trip-temperature
setter is a legal configuration and the board simply keeps its stock curve. A write
the kernel **accepts and then ignores** is a different thing and fails loudly, because
by then the exact hardware shape has already been proven present.

Like the Type-C unit, the cooling device is created by an asynchronous platform-driver
probe, so the script polls to a deadline rather than sleeping a fixed amount — but the
deadline is deliberately short (10 s, vs 30 s for Type-C) and the unit is
**deliberately not `Before=` anything**, because a board that will never have a
`pwm-fan` would otherwise pay that wait on the boot critical path.

Guards: `tests/runtime-services.bats` §18f "fan curve: …" (12 tests). The fixture
deliberately numbers everything DIFFERENTLY from the reference board — `pwm-fan` is
`cooling_device7` (not 4), the zone is `thermal_zone3` (not 0), it hangs off that
zone's `cdev1` behind a CPUFreq `cdev0`, and the first `active` trip is index 1 behind
a `critical` at index 0 — so any hardcoded index fails the suite. It also pins the
critical-never-touched property, a decoy CPUFreq-only zone whose own `active` trip
must not move, the no-`pwm-fan` no-op, idempotency/never-raise, out-of-band refusal, the
loud read-back failure, and the `configure_services` wiring. `setup_fan_curve` is
registered in `postinst-drift-check.sh`'s `CONSOLIDATED_FUNCS`; nothing was added to
`mkosi.postinst.chroot`, which stays at 925 lines against the 950 ceiling.

**Image inclusion is not a fan-policy qualification.** The 2026-09-15 Rock RGA
candidate built and booted with this unit; its receipt is not a fleet release or
a measurement of the trip and fan response. The trip write was separately proven
by hand. An artifact-bound lowered-trip and audible-idle result is still needed
to qualify the automatic policy, not to repeat the RGA kernel-pin acceptance.

**The fan's FIRST active state is 70/255 (~27.5 %) — enough to keep a spinning rotor
spinning, not enough to start a stopped one — and a userspace `cur_state` write is
STICKY, so the nudge MUST hand the governor's own state back** [EXISTS — code
merged-ready, NOT in any shipped release yet]

`setup_fan_curve` above fixed **when** the fan is asked to run. This is the next
problem, and it is a different one: the state it is asked **into** cannot start it
from a dead stop. Read on a live Orange Pi 5 Plus:

```
cooling_device4/type                    -> pwm-fan
cooling_device4/max_state               -> 4
pwm-fan/of_node/cooling-levels          -> 0 70 75 80 100     (out of 255)
hwmon7/name                             -> pwmfan
thermal_zone0/trip_point_1_temp         -> 45000              (fan-curve's fix, active)
```

Five states (0-4), so the FIRST active state — the one the governor enters when the
zone crosses the now-45 °C trip — is `70/255 ≈ 27.5 %` duty. That is a classic
DC-motor stiction asymmetry: sufficient to sustain rotation, insufficient to break
static friction from rest. The fan sits energised and stalled until a fingertip
nudges it, which is exactly the operator's report ("gets stuck, needs a push, then
runs fine").

**This is a real, upstream-acknowledged hardware behaviour with an upstream fix this
kernel does not have.** Current Linux `pwm-fan` grew `fan-stop-to-start-percent` /
`fan-stop-to-start-us` (`Documentation/devicetree/bindings/hwmon/pwm-fan.yaml`),
implemented in `__set_pwm()` as *boost → `usleep_range()` → apply the real target*,
with `ctx->pwm_usec_from_stopped` defaulting to **250 000 µs**. Those properties are
a DEVICE-TREE knob, and this pipeline authors no device tree, so a board DTS that
does not declare them gets no boost — and neither shipped board's does. (They were
also absent from both v6.1 and v6.6 outright, which is what the measurement below
was taken against.) The equivalent therefore has to come from userspace.
`ceralive-fan-kickstart.service` is a faithful userspace port of that mechanism —
**including the restore attempt when the final readback equals the discovered maximum**. Kick success is not a prerequisite.

**THE LOAD-BEARING KERNEL FACT — DO NOT "SIMPLIFY" THE RESTORE AWAY.** The obvious
design is "write `max_state`, then stop writing and let the governor's next
scheduled poll overwrite it with whatever the real temperature calls for."
**That was proven FALSE**, and shipping it would leave the fan at 100 %
indefinitely. Verified by reading the tree the board ran at the time
(`armbian/linux-rockchip` @ `95e85f6cb496` — the retired vendor BSP; the same
three functions have NOT been re-read against mainline v7.2, so treat the
mechanism as proven there and unverified here), three facts that compose:

- `drivers/thermal/thermal_sysfs.c` `cur_state_store()` calls
  `cdev->ops->set_cur_state()` and **does NOT clear `cdev->updated`**.
- `drivers/thermal/thermal_helpers.c` is
  `thermal_cdev_update() { if (!cdev->updated) { __thermal_cdev_update(cdev); … } }`
  — while `updated` is set it re-asserts **nothing at all**.
- `drivers/thermal/gov_step_wise.c` clears `updated` **only when its newly computed
  target differs**: `if (instance->initialized && old_target == instance->target) continue;`.

So while the temperature stays inside one trip band the governor's target does not
change, `updated` stays true, and the governor never writes again — the kick would
persist, unbounded. Worse, `get_target_state()` derives its next step from the REAL
current state (`clamp(cur_state + 1, lower, upper)`), so on a rising trend the
governor **reads back the kicked value and adopts `max_state` as its own target**:
the nudge latches itself in. Both failure modes were confirmed by source reading, and
the kernel's own `cur_state` write path is what makes them possible.

The service handles each selected edge in three phases:
**(1)** Try writing the device's `max_state`. A failure warns but does not remove the device from the restore list.
**(2)** Wait `CERALIVE_FAN_KICK_MS` (default **1000**). All selected fans share that wait.
**(3)** Read `cur_state` once. A value other than the maximum, including an empty reading, skips restoration.
If it reads maximum, try writing the saved edge state even if the first write failed or the state changed and returned.
A successful restore lets `step_wise` resume from the saved rung. Failure warns and can leave the fan at maximum
until the governor's next decision. The wait is bounded, not the duration of full PWM.
There is no continuous check that the fan remained at maximum.

**Why 1000 ms and not upstream's 250 ms.** Upstream boosts inside the same
`pwm_apply` that first energises the fan, so its clock starts at power-on. A polled
userspace watcher necessarily applies the boost up to one poll interval later, by
which point the rotor is not *about to start* but already energised and stalled —
breaking a stall wants more margin than avoiding one. 1000 ms also clears the top of
the ~300-800 ms spin-up band of the 40-80 mm 5 V fans these SBCs use while still
reading as a brief transient. A shorter wait may leave the rotor stalled. Only a final
reading at maximum triggers a restore attempt. A missing or different reading skips it;
a failed write can leave the fan at maximum. Timing alone cannot establish thermal safety. The value
is one named constant (values outside 100-5000 ms are rejected) so it can be retuned on the bench.

**THE FIRST RESIDENT UNIT IN THIS FAMILY, and necessarily so.** Unlike
`ceralive-fan-curve` / `-led-status` / `-typec-policy`, this cannot be a boot
oneshot: the fan drops back to state 0 whenever the board cools below the trip and
re-enters an active state when it warms again, many times over a device's uptime, and
**every** re-entry is a fresh dead start. `Type=exec` + `Restart=on-failure` +
`RestartSec=5s` follows this repo's existing long-running precedent
(`ceralive-rtmp-gateway.service`); `Type=exec` over the bare `simple` default so a
missing or non-executable script is a start failure rather than a unit that silently
"succeeds" and watches nothing. **`Restart=always` is deliberately WRONG here** — the
script exits 0 on purpose on a board with no fan, and `always` would respawn that in a
hot loop forever. It runs `Nice=10` / `CPUWeight=20` / `IOSchedulingClass=idle`,
because it runs for the life of the device and must never compete with the media path;
the work per tick is one small sysfs read at 4 Hz. **`ProtectKernelTunables=` is
deliberately left at its default (`no`)** — enabling it remounts `/sys` read-only and
would break the one write this unit exists to make.

**Fires ONLY on a genuine 0 → nonzero edge.** `nonzero → nonzero` (the governor
climbing or descending under its own control) and `anything → 0` never fire, and a
governor that jumped straight to `max_state` is already commanding full PWM so there
is nothing to kick above — the same skip condition upstream uses (`update = duty <
from_stopped`). At startup the script reads the previous state from the device. A missing
or nonnumeric reading defaults to 0, so the next intermediate state can trigger a spurious kick.

**Discovery is generic, and hardcoding is the trap — same lesson as `setup_fan_curve`.**
`cooling_device4`/`hwmon7` are registration-order artefacts. The script scans
`cooling_device*/type` for the exact string `pwm-fan` and takes BOTH the kick value
and the skip decision from that device's **own `max_state`**, never a hand-invented
"100 %" and never this board's particular `0 70 75 80 100` levels, which it does not
read at all — it works purely in cooling-state space, so it is independent of whatever
duty cycles a given board's DT maps those states onto.

**Board-agnostic and fail-soft:** no thermal class, no `pwm-fan` cooling device
(x86-minipc), or `max_state < 2` are informational log-and-exit-0 outcomes.
`max_state < 2` is its own explicit case: if the only active state IS `max_state`,
entering it already commands full PWM and there is no room to kick above the target,
so kicking would be a pointless write. Like the fan curve it polls to a short deadline
(10 s) for the asynchronous driver probe rather than sleeping a fixed amount, and it is
deliberately **not `Before=` anything**.

**It does NOT write `pwm1`/`pwm1_enable`** (the cooling device's own `cur_state` is
this board's sanctioned control surface; driving the hwmon node means owning the fan
forever, including across suspend and shutdown), does NOT write `thermal_zone*/mode`,
and does NOT touch any trip point — that is `setup_fan_curve`'s job and this unit
deliberately does not overlap with it. `setup_fan_curve` and its two artifacts are
byte-untouched by this change.

Guards: `tests/runtime-services.bats` §29 "fan kickstart: …" (17 tests). The fixture
deliberately puts `pwm-fan` at `cooling_device6` with `max_state` **6** — not the
reference board's `cooling_device4`/`max_state 4` — behind a decoy CPUFreq
`cooling_device2` that must never be written, so any hardcoded index and any
hand-invented kick value fails the suite. It pins the kick→restore round trip against
a `cur_state` timeline sampled at the monitor's sleep boundaries, the configured wait, all three
never-fire edges, startup priming, the mid-kick governor-re-assert race, a
second cooldown/reheat cycle firing again (the property that makes a oneshot wrong),
the `max_state`-is-READ-never-a-literal contract, the no-`pwm1`/`mode`/trip rule, the
restore write plus its `STICKY`/`cdev->updated` rationale being present, the
no-`pwm-fan` and single-active-state no-ops, the resident-unit contract, fail-closed
missing source, and the `configure_services` wiring. All 17 were mutation-verified:
deleting the restore, widening the edge test, hardcoding the kick to `4`, dropping the
single-state skip, priming to 0, and dropping the race guard each fail the suite.
`setup_fan_kickstart` is registered in `postinst-drift-check.sh`'s
`CONSOLIDATED_FUNCS`; nothing was added to `mkosi.postinst.chroot`.

**Kick-start behaviour needs its own measurement.** The stiction diagnosis
rests on live-hardware readings and the sticky-write mechanism on the pinned kernel
sources. The unit was carried by the booted 2026-09-15 Rock RGA candidate, but
that receipt did not measure kick-start behaviour and is not a fleet release.
The remaining on-hardware step is to confirm that a real 0 → 1 crossing produces an
audible full-speed burst that settles back within ~1 s and that the fan starts every
time without a manual push. It can be logic-verified without root the same way the LED
fix was — mirror the real `/sys/class/thermal` into a writable `/tmp` tree
(`cp -r --dereference` the `cooling_device*` dirs, keeping `type`/`cur_state`/`max_state`)
and point `CERALIVE_FAN_KICK_THERMAL_DIR` at it, then drive `cur_state` 0 → 1 by hand
and watch the monitor's journal lines and the mirrored file.

**The board's indicator LEDs are registered by the kernel and then never
configured — they sit at `trigger=none`, `brightness=0`, dark, forever** [EXISTS —
code merged-ready, NOT in any shipped release yet]

Read on a live Orange Pi 5 Plus. The kernel's LED class holds exactly three
entries, and the two that an operator would actually read as status are doing
nothing at all:

```
/sys/class/leds/blue:indicator-1   -> /sys/devices/platform/gpio-leds/leds/blue:indicator-1
/sys/class/leds/green:indicator-2  -> /sys/devices/platform/pwm-leds/leds/green:indicator-2
/sys/class/leds/mmc0::             -> /sys/devices/platform/fe2e0000.mmc/leds/mmc0::
```

`blue:indicator-1` and `green:indicator-2` both read `trigger = [none]` and
`brightness = 0`. They are wired, the drivers bound, and nothing in the image or
the device tree ever asks them to do anything — so a headless streaming
appliance with no screen gives its operator **zero** visual evidence that it
booted, that the kernel is alive, or that it is doing any work. This is not a
broken LED; it is an unclaimed one, exactly like the `pwm-fan` above was a
working fan that was never asked to run.

`ceralive-led-status.service` (a boot oneshot, installed by
`postinst-lib.sh::setup_led_status` from the committed standalone artifacts
`mkosi/runtime/ceralive-led-status.{sh,service}`) assigns an ORDERED policy
to the discovered indicator LEDs: the **first** gets `heartbeat` (the stock
load-modulated "the kernel is scheduling" blink — meaningful on every board and
in every state), the **second** gets `mmc1` (removable-card activity, so a
second glance says "the board is doing I/O" and reads differently from the
heartbeat's double-blink). Both names are confirmed present in this board's own
trigger menu, and the script re-verifies each against that LED's `trigger`
attribute before writing — a kernel that does not offer one is logged and
skipped, never forced.

**It never writes `brightness`, and that is the safety argument.** Installing a
trigger hands the LED to the kernel; writing `brightness` afterwards fights the
very trigger just installed. Same principle as the fan curve's refusal to write
`cur_state`: set the policy, then get out of the way. The script constructs no
`brightness` path at all, and exactly one sysfs write exists in it — the
`trigger` attribute.

**`mmc0::` is NOT one of the indicator LEDs and is deliberately untouched.** It
is the MMC host controller's own activity LED, registered by the mmc core and
already driven by the kernel — a separate, already-working thing. Do not "fix"
it, and do not read its presence as evidence that the other two are configured.

**There is NO red LED anywhere in the kernel's LED class on this board.** The red
LED an operator can see next to the others is, on the evidence, a hardwired
power-rail indicator with no software visibility whatsoever. Nothing in this
repo — no udev rule, no sysfs write, no DT property this pipeline owns — can
address it. It is recorded here specifically so the next person does not spend
an afternoon looking for it in `/sys`.

**THE EXCLUSION RULE, AND WHY IT IS SHAPED THIS WAY.** An LED's class name IS its
identity (the directory basename; there is no separate `name` attribute), and
Linux spells it `devicename:colour:function`
(`Documentation/leds/leds-class.rst`). Real boards fill those fields
inconsistently — this board's vendor DTS emits `blue:indicator-1` (colour first,
no devicename) while the mmc core emits `mmc0::` (devicename first, no colour,
no function) — so keying on field POSITION is not portable. The rule is
therefore: split the name on `:` and reject the LED if **any** field matches
`mmc[0-9]*` (a kernel-managed MMC activity LED) or `power` (a power-rail
indicator must keep meaning "powered"; repurposing it destroys information
rather than adding it). That is the entire list on purpose. A name-based
ALLOWLIST would be worse than useless here: `indicator-1`/`indicator-2` carry no
semantics at all — they are not `status`/`activity`/`power` — so there is
nothing meaningful to match on, and anything surviving the two exclusions is by
construction an unclaimed indicator.

The script additionally **never re-points an LED that already has a trigger**,
whether from a DT `default-trigger`, a previous run, or an operator. That is
both the right policy (an LED that already means something keeps meaning it) and
what makes the unit idempotent across reboots and A/B slot swaps. Reading the
current trigger goes through the same bracket parse
`ceralive-typec-policy` documents for `port_type`: the attribute prints the
WHOLE menu with the active entry bracketed (`[none] rfkill-any heartbeat mmc0
mmc1 …`), so a naive literal compare is never true.

**Board-agnostic and fail-soft by construction.** No LED class, an empty one,
only reserved LEDs, exactly one free LED, or five of them are all informational
log-and-exit-0 outcomes — the surplus beyond the policy's two triggers is logged
and left exactly as the kernel set it. A refused write is a WARNING (the board
keeps a dark LED, which is the state it shipped in) and the run continues to the
next LED; only a write the kernel ACCEPTS and then does not honour is fatal,
because by then the hardware shape has already been proven present. Like the fan
curve it polls to a short deadline (10 s) rather than sleeping — `gpio-leds` and
`pwm-leds` probe asynchronously — and it is **deliberately not `Before=`
anything**, because nothing consumes an LED trigger and a board with no LEDs
must not pay that wait on the boot critical path.

Guards: `tests/runtime-services.bats` §18g "led status: …" (11 tests). The fixture
deliberately uses LED names the reference board does not have —
`amber:status-a`, `white:status-b`, a `red:power` decoy, and the kernel LED at
`mmc2::` rather than `mmc0::` — so any hardcoded LED name, and any `mmc0`-literal
exclusion, fails the suite. It also pins the never-write-`brightness` property
(both statically and by asserting the fixture's `brightness` nodes are unchanged
after a real run), the zero/one/two/three-LED matrix, idempotency against the
bracketed already-set form, the not-offered-trigger skip, the loud read-back
failure, the RO-node warning, fail-closed missing source, and the
`configure_services` wiring. `setup_led_status` is registered in
`postinst-drift-check.sh`'s `CONSOLIDATED_FUNCS`; nothing was added to
`mkosi.postinst.chroot`, which stays at 925 lines against the 950 ceiling.

**LED behaviour needs its own measurement.** The discovery and policy are proven
against synthetic fixtures, and the inventory above was read off a real board.
The 2026-09-15 Rock RGA candidate booted with the unit, but that receipt does not
record heartbeat blink or card-activity flicker. Those visual checks remain
separate from kernel-pin acceptance; no fleet release is inferred.
