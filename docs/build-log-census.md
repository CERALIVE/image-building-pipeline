# Build-log signature census

Frozen inventory of every warning/error signature a real device build emits, with
a disposition for each. This is the data file `ci/check-build-log.sh` enforces: a
build log may contain an `ACCEPTED` signature up to its recorded baseline count,
may contain a `POST-FIX` signature up to its recorded ceiling, and may contain
nothing else.

## Baseline

| field | value |
|---|---|
| Baseline log | real `rock-5b-plus --variant edge` build, `INSTALL_BOOT_BSP=1`, 2026-08-09 (`12:33:34`–`12:52:52`) |
| Evidence copy | `test-results/pipeline-restructure-kernel-backports/wave2/baseline-real-edge-build-f3.log` |
| Evidence SHA-256 | `615feb5e48c8b970cd2645033a8c95dbbe77cdceb5cdf220839642e8eb3c2bd5` |
| Lines | 26,404 |
| Outcome | build completed (`.raw` + signed `.raucb` emitted) |
| Signatures | 34 (26 frozen at the original freeze + 8 from the coverage sweep below) |

The evidence copy lives under the gitignored `test-results/` tree, so a fresh
checkout will not have it. It is reproduced by re-running the same board/variant
build; the SHA-256 above identifies the exact bytes this census was frozen from.

### Coverage sweep (rows 27-34)

Rows 1-26 are unchanged and still describe the 2026-08-09 bookworm/vendor
baseline log. Rows 27-34 come from auditing the ANCHOR VOCABULARY — not the
dispositions — against a second, later artifact:

| field | value |
|---|---|
| Sweep log | real `rock-5b-plus` (default `edge`) Debian 13 build, `INSTALL_BOOT_BSP=1`, 2026-09-01 |
| Evidence copy | `.omo/evidence/task-12-trixie-pipewire-build-audit/build-complete.log` |
| Lines | 20,016 |
| Outcome | build completed, exit 0 (`.raw` + `.raw.xz` + signed `.raucb` emitted) |

**Unreconciled historical survey.** The recorded counts below cannot form a partition:
142 + 93 = 235 and 204 + 51 = 255, neither 220. The original log is not in this checkout.
These figures are not fresh measurements or corrections to the 34 signature rows.

The original report said every line of that log matching `-iE 'error|warn|fail|denied|permission|cannot|
unable'` was classified. 220 matched; 142 were already anchored; of the 93 that
were not, 51 are substring noise no keyword grep can distinguish from a
diagnostic (`libgpg-error0`, `liberror-perl`, `net/core/failover.o`,
`0015-rkvenc-resource-error-observability.patch`, and this pipeline's own log
prose) and 42 were real diagnostics in the eight families now recorded as rows
27-34. After the widening, 204 of the same 220 lines are anchored and the
residue is exactly those 51 noise lines.

The sweep is how the gaps were FOUND; it is not what the lint does, and it is
strictly weaker in the other direction — 35 anchored lines in that same log
carry none of those keywords at all (`Ign:<N> …`, `invoke-rc.d: could not
determine current runlevel`, `dir not exist`). Do not replace the anchors with
the keyword pattern.

None of the eight is a defect. Six are external maintainer scripts or the base
image's own tooling; two (`<builder-image lint: …>`, and the builder-image
`update-alternatives` pair) report deliberate design decisions this repository
documents elsewhere. The full triage table is in
`.omo/evidence/task-13-trixie-pipewire-build-audit.md`.

## Diagnostic surface

A log line is a *diagnostic* when, after the two normalization steps below, it
matches one of the anchors in `ci/check-build-log.sh`'s `DIAGNOSTIC_ANCHORS`. The
anchor set is deliberately tool-prefix based (`dpkg:`, `update-alternatives:`,
`invoke-rc.d:`, `W:`, `Ign:`/`Err:`, mkosi's `‣`, …) rather than a bare
`grep -i warn|error`, because the kernel build alone emits hundreds of
`CC drivers/.../error.o` object-file lines that are not diagnostics at all.

Normalization, in order:

1. Strip a trailing `\r` (the mkosi/dpkg legs of the log are CRLF), BuildKit's
   SGR colour codes, and the pipeline's own `[LEVEL] HH:MM:SS ` prefix; then
   collapse BuildKit's per-line `#<step> <elapsed> ` prefix to the fixed marker
   `<builder> `. That last one is a REWRITE rather than a deletion on purpose:
   the two builder-image builds emit some of the same tool diagnostics as the
   device-image layers, and rows 5 and 6 are `FIXED` — i.e. any occurrence
   fails — about the device image alone, so deleting the prefix would fail every
   clean release build. The marker is what keeps the two subjects apart, and it
   is also what the `Stage`/`Owner` columns record.
2. Apply the ordered rule table in `ci/check-build-log.sh::normalize_log`, which
   replaces variable substrings with the placeholders `<PATH>`, `<N>`,
   `<DRIVER>`, `<ACTION>`, `<GROUP>`, `<VALUE>`, `<SERVICE>`, `<COMMAND>`, and
   collapses three multi-line diagnostics (dpkg's four-line merged-usr advisory,
   systemd-resolved's four-line `/etc/resolv.conf` block, BuildKit's three-line
   Dockerfile-lint report) onto one signature each by exact-line match.

Every rule is an exact string or an exact-line mapping. There are no wildcard
allowlist entries: a signature either normalizes to a string that appears
verbatim in the tables below, or it is novel and rejected.

## Dispositions

| disposition | meaning | lint behaviour |
|---|---|---|
| `FIXED` | this effort removed the cause; the signature must not reappear | any occurrence fails |
| `ACCEPTED` | caused by an external package or an inherent property of the build; recorded, not fixed | allowed up to `Baseline`; more fails |
| `BLOCKING` | must be fixed by the named todo before the effort closes | any occurrence fails |

`BLOCKING` count at freeze time: **0**. Every avoidable signature is dispositioned
`FIXED` against the todo that removes it, so the lint rejects a regression rather
than tolerating a known-bad state.

## Census (34 signatures)

| # | Signature | Baseline | Stage | Owner | Disposition | Note |
|---:|---|---:|---|---|---|---|
| 1 | `dpkg: warning: package architecture (arm64) does not match system (amd64)` | 145 | mkosi:base | external:dpkg | ACCEPTED | Inherent to the arm64-on-amd64 foreign build; mkosi passes `--force-architecture` on purpose. Removing it would mean dropping cross-arch builds. |
| 2 | `dpkg: warning: overriding problem because --force enabled:` | 145 | mkosi:base | external:dpkg | ACCEPTED | The companion line to signature 1 — dpkg announces each `--force-architecture` override. Same cause, same inherent scope. |
| 3 | `dpkg: warning: <merged-usr-via-aliased-dirs advisory>` | 4 | mkosi:base | external:dpkg | ACCEPTED | Debian ships merged-`/usr` via aliased dirs and dpkg advises about it on every bootstrap. Four consecutive lines of one advisory, collapsed to one signature. Not actionable from this repo. (Trixie completed the merged-`/usr` transition, so this advisory may also fall below its baseline — the baseline is a ceiling, so that passes.) |
| 4 | `dpkg-statoverride: warning: --update given but /var/log/chrony does not exist` | 1 | mkosi:runtime | external:chrony | ACCEPTED | Emitted by chrony's own postinst, which statoverrides a log directory systemd-tmpfiles creates at boot. External maintainer script; harmless in a chroot. |
| 5 | `update-alternatives: warning: skip creation of <PATH> because associated file <PATH> (of link group <GROUP>) doesn't exist` | 13 | mkosi:base | ceralive:image | FIXED | todo9 — caused by `WithDocs=no` path-excluding `/usr/share/man/*` before alternatives registration ran. Manpages are now present through the postinst phase and pruned at the final app layer. |
| 6 | `update-alternatives: error: alternative path <PATH> doesn't exist` | 1 | mkosi:base | ceralive:image | FIXED | todo9 — same cause as signature 5, escalated to `error` for `/usr/share/man/man7/bash-builtins.7.gz`. Removed by the same manpage-ordering fix. |
| 7 | `update-rc.d: warning: start and stop actions are no longer supported; falling back to defaults` | 2 | mkosi:runtime | external:cpufrequtils | ACCEPTED | `cpufrequtils`' postinst called `update-rc.d` with legacy start/stop arguments. Not suppressible by `policy-rc.d` (update-rc.d is the enable path, not the invoke path) and not our maintainer script. **Expected to fall to 0 on trixie**: Debian removed `cpufrequtils` and the trixie migration replaced it with `linux-cpupower`, which ships no init script at all. The baseline is a CEILING, not a floor, so 0 occurrences passes and the row is retained rather than deleted — a signature that stops occurring is not the same as one that was never real, and a row is only ever retired deliberately, never because a later log happened not to emit it. Confirmed at 0 on the 2026-09-01 trixie sweep log; retained pending a deliberate retirement decision. |
| 8 | `invoke-rc.d: WARNING: No init system and policy-rc.d missing! Defaulting to block.` | 2 | mkosi:base | ceralive:image | FIXED | todo10, completed 2026-08-10 — the build chroot has no `/sbin/init`, so invoke-rc.d complained about the absent policy file on every service-start attempt. An EXECUTABLE `policy-rc.d` returning 101 now covers the whole package-configuration phase; see "How rows 8/9/21 are actually fixed" below for the two halves that took. |
| 9 | `invoke-rc.d: initscript dbus, action "<ACTION>" failed.` | 3 | mkosi:runtime | ceralive:image | FIXED | todo10, completed 2026-08-10 — packages asked invoke-rc.d to `reload`/`force-reload` dbus inside the chroot. With `policy-rc.d` denying, the initscript is never run and cannot fail. |
| 10 | `invoke-rc.d: could not determine current runlevel` | 2 | mkosi:base | external:sysvinit | ACCEPTED | invoke-rc.d prints this from `get_runlevel` at line ~297, BEFORE `querypolicy` consults `policy-rc.d` at all — verified against the shipped `/usr/sbin/invoke-rc.d`. A policy file therefore cannot suppress it, and Debian's own comment marks the failure as expected in a chroot (`#823611`). |
| 11 | `start-stop-daemon: unable to stat /usr/libexec/polkitd (No such file or directory)` | 1 | mkosi:runtime | external:policykit-1 | ACCEPTED | polkit's postinst calls `start-stop-daemon` directly rather than through invoke-rc.d, so `policy-rc.d` does not apply. External maintainer script. |
| 12 | `W: No zstd in /usr/bin:/sbin:/bin, using gzip` | 1 | mkosi:platform | ceralive:image | FIXED | todo9 — `initramfs-tools` defaults to zstd compression but the `zstd` binary was not installed when the kernel postinst generated the initrd. `zstd` is now installed in the same transaction as `initramfs-tools`, before the kernel package. |
| 13 | `W: Possible missing firmware <PATH> for built-in driver <DRIVER>` | 16 | mkosi:platform | ceralive:kernel | ACCEPTED | `mkinitramfs` warning for foreign-platform drivers (tegra xhci, renesas xhci, microchip mscc, …) that arm64 `defconfig` builds in. Recorded here rather than fixed: the edge Kconfig trim that removes those drivers is todo13 (Wave 3), which will lower this count. A count INCREASE fails the lint. |
| 14 | `Ign:<N> file:/repository ./ InRelease` | 4 | mkosi:base | external:apt | ACCEPTED | mkosi's local package repository is a flat, unsigned directory, so apt probes for `InRelease` and correctly ignores its absence. Signing a build-time-only local repo would add a trust root for no gain. |
| 15 | `Ign:<N> file:/repository ./ Release` | 4 | mkosi:base | external:apt | ACCEPTED | Same cause as signature 14 — the second release-metadata probe of the same flat local repository. |
| 16 | `Ign:<N> file:/repository ./ Translation-en` | 4 | mkosi:base | ceralive:image | FIXED | todo8 — apt probed the local repository for translation catalogues. `Acquire::Languages "none"` in the build sandbox stops the probe; the appliance is single-locale C.UTF-8 and strips every catalogue anyway. |
| 17 | `Err:<N> file:/repository ./ Translation-en` | 24 | mkosi:base | ceralive:image | FIXED | todo8 — the `Err:` half of signature 16, emitted once per apt transaction. Same fix. |
| 18 | `‣ <PATH>: Setting FinalizeScript is deprecated, please use FinalizeScripts instead.` | 2 | mkosi:config | ceralive:image | FIXED | todo8 — `base/mkosi.conf` and `platform/mkosi.conf` used the singular key. Both now use `FinalizeScripts=`. |
| 19 | `‣ <PATH>: Setting RepartDirectories should be configured in [Output], not [Content].` | 1 | mkosi:config | ceralive:image | FIXED | todo8 — `disk/mkosi.conf` declared `RepartDirectories=` under `[Content]`. Moved to `[Output]`. |
| 20 | `‣ Could not rename <PATH> to <PATH> as they are located on different devices, falling back to copying` | 8 | mkosi:staging | ceralive:image | FIXED | todo11 — mkosi's workspace defaulted to `/var/tmp`, a different filesystem from the repo-local output tree, so every finished layer was copied instead of renamed. The workspace is now pinned beside the output. |
| 21 | `Reloading system message bus config...Failed to open connection to "system" message bus: Failed to connect to socket /run/dbus/system_bus_socket: No such file or directory` | 3 | mkosi:runtime | ceralive:image | FIXED | todo10, completed 2026-08-10 — printed by the dbus init script when invoke-rc.d ran it in a chroot with no running bus. With `policy-rc.d` denying, the init script is never invoked. |
| 22 | `/usr/lib/tmpfiles.d/dbus.conf:13: Failed to resolve user 'messagebus': No such process` | 1 | mkosi:base | external:dbus | ACCEPTED | dbus' tmpfiles snippet is evaluated before its own sysusers entry has been applied in the chroot. Emitted by the package's own tooling; the user exists in the finished image. |
| 23 | `<systemd-resolved postinst: /etc/resolv.conf busy (builder bind-mount)>` | 4 | mkosi:runtime | ceralive:image | ACCEPTED | Four consecutive lines (`mv: cannot move …`, `Cannot take a backup …`, `ln: failed to create symbolic link …`, `Cannot install symlink …`), collapsed to one signature. The builder bind-mounts `/etc/resolv.conf` so the chroot has DNS, which makes systemd-resolved's postinst unable to replace it. The image's own resolv.conf contract is applied later by `configure_networking` (see `tests/resolv-conf-symlink.test.sh`), so the postinst failing here is expected and inert. Unmounting during package configuration would break DNS for the rest of the layer. |
| 24 | `Cannot open netlink socket: Protocol not supported` | 1 | mkosi:runtime | external:nftables | ACCEPTED | `nftables`' postinst tries to talk to `NETLINK_NETFILTER` inside the build chroot, which has no netfilter netlink. External maintainer script; the ruleset is applied on the device by `ceralive-ingest-firewall.service`. |
| 25 | `dir not exist` | 1 | mkosi:platform | external:rockchip-multimedia-config | ACCEPTED | Diagnosed in todo11 and confirmed EXTERNAL. `rockchip-multimedia-config` 1.0.2-1's `DEBIAN/postinst` `configure` branch reads `else echo "dir not exist"; ln -s /lib /usr/lib64; …` when `/usr/lib64` is neither a symlink nor a directory. It is that package's own unconditional `echo`, not a diagnostic and not ours; the branch it announces does exactly what it should. The package is pinned by SHA-256 in `manifests/rk3588-userspace-deb-versions.txt`, so this string is immutable at that pin. |
| 26 | `Configured GrowFileSystem=<VALUE> for partition type 'linux-generic' that doesn't support it, ignoring.` | 3 | assemble:repart | ceralive:image | FIXED | todo8 — `repart/{20-rootfs_a,30-rootfs_b,40-data}.conf` set `GrowFileSystem=` on `Type=linux-generic` partitions, which systemd-repart does not support and ignores. The keys are removed; `/data` still grows on first boot via the `x-systemd.growfs` fstab option that was already doing the work. |
| 27 | `<builder> update-alternatives: warning: skip creation of <PATH> because associated file <PATH> (of link group <GROUP>) doesn't exist` | 48 | builder-image | external:dpkg | ACCEPTED | Emitted while `ci/Dockerfile` and `ci/Dockerfile.kernel` install their own toolchains (automake, xz-utils, fakeroot, bison, sysvinit's `mt`) into `debian:trixie-slim`, which ships no manpages. Read the `<builder>` marker literally: this is a BUILDER-IMAGE signature and is deliberately NOT the same signature as row 5, which is `FIXED` about the DEVICE IMAGE layers. Merging them would fail every clean release build. 34 observed; the ceiling carries headroom for a builder toolchain that grows a few alternatives, and a runaway still fails. |
| 28 | `<builder> update-alternatives: warning: forcing reinstallation of alternative <PATH> because link group <GROUP> is broken` | 4 | builder-image | external:dpkg | ACCEPTED | The `pager` link group arrives half-registered in the slim base (`/bin/more` present, its manpage absent), so `util-linux`' postinst re-registers it. Same builder-image scope and same manpage-less cause as row 27; not reachable from this repository, which does not choose the base image's file set. 2 observed. |
| 29 | `<builder> invoke-rc.d: policy-rc.d denied execution of <ACTION>.` | 8 | builder-image | external:debian | ACCEPTED | The official `debian:*-slim` images ship their own `/usr/sbin/policy-rc.d` returning 101, so a package that tries to start a service during the builder-image build is correctly refused. Positive evidence, exactly as the post-fix row below is for the device image — and a SEPARATE signature from it, because that row's ceiling governs the image layers this repository controls. 2 observed. |
| 30 | `<builder> invoke-rc.d: could not determine current runlevel` | 4 | builder-image | external:sysvinit | ACCEPTED | The builder-image half of row 10, with the same cause: invoke-rc.d's `get_runlevel` runs before `querypolicy` consults `policy-rc.d`, so no policy file can suppress it in a container with no init. 2 observed. |
| 31 | `<builder-image lint: InvalidDefaultArgInFrom on the required BASE_IMAGE arg>` | 3 | builder-image | ceralive:image | ACCEPTED | BuildKit's Dockerfile linter observing that `ci/Dockerfile.kernel`'s `ARG BASE_IMAGE` has no default, which is the documented design: the builder digest is pinned in the board manifest's `kernel_source.builder_image` so it is reviewed beside the kernel and patch pins, and `lib/build-kernel.sh` fails the build when `BASE_IMAGE` is unset. Giving it a default would move a reviewed pin into a Dockerfile line nobody reads. Three lines of one diagnostic (`#<n> WARN: …`, the `N warning(s) found …` summary, its ` - <Rule>: … (line <n>)` bullet) collapse onto this signature. The summary line is rule-agnostic and so rides this signature whichever rule fires, but a second lint rule still fails the lint through its own two NOVEL lines. |
| 32 | `runit: <SERVICE>: start action denied by policy-rc.d` | 8 | mkosi:runtime | external:debian | ACCEPTED | Debian's `runit-helper`, invoked by the `openssh-server` and `dnsmasq` postinsts alongside `invoke-rc.d`, announcing the same `policy-rc.d` denial in its own words. Positive evidence that service starts are suppressed in the build chroot, on a second code path from the post-fix row below. 2 observed. |
| 33 | `Running in chroot, ignoring request.` | 32 | mkosi:runtime | external:systemd | ACCEPTED | `deb-systemd-invoke` declining a start/restart because `systemd_running_in_chroot` is true. A third independent suppression path — it needs no `policy-rc.d` at all — and the one whose ABSENCE would mean units were really being started inside the chroot. 16 observed; the ceiling carries headroom because the count tracks the number of service-owning packages in `shared.list`. |
| 34 | `Running in chroot, ignoring command '<COMMAND>'` | 4 | mkosi:runtime | external:systemd | ACCEPTED | The `deb-systemd-helper` sibling of row 33, for a `daemon-reload` rather than a unit start. Same chroot detection, same inert outcome: unit enablement symlinks are still written, only the reload is skipped. 1 observed. |

## Post-fix expected signatures

Enumerated exactly, like the census above, and introduced by this effort's own
fixes. These are NOT part of the frozen 26 — they have no baseline count because
they do not exist in the baseline log. `ci/check-build-log.sh` allows each up to
its recorded ceiling and rejects anything above it.

| Signature | Max | Stage | Introduced by | Rationale |
|---|---:|---|---|---|
| `invoke-rc.d: policy-rc.d denied execution of <ACTION>.` | 40 | mkosi:* | todo10 | invoke-rc.d prints this (`querypolicy`, the `101)` case) every time the build-time `policy-rc.d` correctly denies a service start inside the build chroot. It is the positive evidence that the suppression is working, and it replaces signatures 8, 9 and 21. A real `rock-5b-plus --variant edge` build emits **15** (11 `start`, 2 `force-reload`, 1 `reload`, 1 `restart`); the ceiling is set well above that so a package set that grows a few service-starting packages does not fail the lint, while a runaway still does. It was 16 before the fix actually took effect, which was a guess against a log in which the denial had never once fired — the number above is measured. |

## How rows 8/9/21 are actually fixed

Rows 8, 9 and 21 were dispositioned `FIXED` at census freeze on the strength of
the base layer's `policy-rc.d` skeleton tree, but Wave 8's real `--variant edge`
build was the **first log that ever tested that claim** and it emitted all three
at exactly their baseline counts. Two independent causes were found; both are
closed, and neither one alone is sufficient.

**1. Mode, not placement — and a umask cannot fix it.** Debian's `invoke-rc.d`
gates the helper on `test -x "${POLICYHELPER}"` (`/usr/sbin/invoke-rc.d` line
138), so a non-executable helper is reported as **missing** rather than as
denying. mkosi 26's `Apt.install()` writes its own `/usr/sbin/policy-rc.d` with
`Path.write_text()` inside `with umask(~0o644):`, producing mode 0644. The
obvious repair — widening that umask to `~0o755` — is a **complete no-op**, and
it shipped for a day looking plausible: a umask only ever CLEARS permission bits,
and Python's `open(..., "w")` requests base mode 0o666, which carries no execute
bit to keep. Both umasks land on 0644. `ci/Dockerfile` therefore inserts an
explicit `policyrcd.chmod(0o755)` after the write, with apply-or-fail drift
guards and a `py_compile` check.

**2. mkosi unlinks the helper, and only the base image declares `Packages=`.**
`Apt.install()` `unlink()`s the path when its transaction ends — including the
skeleton tree's copy, because the unlink does not care who put the file there.
`platform`, `runtime` and `app` set `BaseTrees=` with no `Packages=`, so mkosi's
`install_distribution()` returns early for them and never calls `Apt.install()`
at all. Every package transaction those layers run is one this repository drives
itself (`runtime`'s `shared.list` install, `platform`'s BSP via `mkosi-install`,
`app`'s first-party `dpkg -i` plus its `apt-get install -f`), and all of them ran
with the path absent. That is precisely where rows 9 and 21 came from — inside
the runtime layer's `‣ Running postinstall script …` step, not the base layer's
`‣ Installing Debian`. Those three layers now install the helper themselves
(`customize/postinst.d/services.sh::install_chroot_service_policy` plus two
self-contained twins), before their first package transaction. The app layer's
existing `remove_chroot_service_policy` still strips it, fail-loud, before the
rootfs is sealed.

**A skeleton tree cannot substitute for the postinst call.** `SkeletonTrees=` on
the upper images looks equivalent and is not: `install_skeleton_trees()` runs
inside mkosi's `if not cached:` branch while `run_postinst_scripts()` runs
unconditionally, and this repo builds with `Incremental=yes`. A cached layer
would silently drop the helper while still running the transactions that need it.

**Verification.** A real `rock-5b-plus --variant edge` build with a deliberately
purged base cache (so the base layer's own `‣ Installing Debian` really re-ran):
rows 8/9/21 go from 2/3/3 to **0/0/0**, replaced by 15 `policy-rc.d denied
execution` lines, and the final `app` tree carries no `/usr/sbin/policy-rc.d`.
The base half alone was independently confirmed first on a vendor-path build,
where the two `invoke-rc.d: WARNING` lines became two
`policy-rc.d denied execution of start.` denials.

**Faster reproduction, for the next investigation of this class.** These three
signatures do not need the `--variant edge` kernel-from-source build: a plain
`./build rock-5b-plus` exercises the same four layers in roughly half the time.
What it DOES need is a cold base layer — `mkosi/cache/<board>/*base.cache` and
`*base.manifest` must be deleted first (they are root-owned, so remove them from
a throwaway container), otherwise mkosi skips `install_distribution()` entirely
and row 8's window never opens. A build log with no `‣  Installing Debian` line
in it has not tested row 8, whatever the grep says.

## Provenance of each count

Counts are the output of `ci/check-build-log.sh --census-report <log>` against
the baseline evidence copy. Re-derive them with:

```bash
ci/check-build-log.sh --census-report \
  test-results/pipeline-restructure-kernel-backports/wave2/baseline-real-edge-build-f3.log
```

## Changing this file

- A new avoidable signature is `BLOCKING` and names the todo that will remove it.
- A new unavoidable signature is `ACCEPTED` and states WHY it cannot be removed
  from this repository, naming the external package where applicable.
- A count may be lowered freely. Raising an `ACCEPTED` count requires the same
  justification as adding a row.
- Never add a wildcard, a regex, or a prefix match to either table.

## Build-Log Census

A build that exits 0 is not the same as a build that is clean. A real
`rock-5b-plus --variant edge` build emitted 26 distinct warning/error signatures
on its way to a successful `.raw` + `.raucb` — among them two mkosi deprecation
notices, three `GrowFileSystem=` keys systemd-repart silently ignored, an
`update-alternatives: error`, an initrd that quietly fell back to gzip, and eight
multi-GB cross-filesystem copies.

[The census](#census-34-signatures) freezes 34 signatures with
a baseline count, build stage, owner and a disposition — `FIXED` (removed; must
never reappear), `ACCEPTED` (external or inherent, allowed up to its baseline
count) or `BLOCKING`. 12 are FIXED, 22 ACCEPTED, 0 BLOCKING.

```bash
ci/check-build-log-census.py --expect-count 34 docs/build-log-census.md  # schema
ci/check-build-log.sh --self-test                                        # non-vacuity
ci/check-build-log.sh <build.log>                                        # the gate
ci/check-build-log.sh --census-report <build.log>                        # counts only
```

The lint rejects a `BLOCKING` signature, a `FIXED` regression, a signature in no
table at all, and an `ACCEPTED` signature that appears more often than its
baseline. There are no wildcard exceptions: every entry is compared with `==`
against a normalized line. Both [candidate builds](../.github/workflows/release-candidate-build.yml)
(called by `release.yml`) and the [scheduled real-build audit](../.github/workflows/real-build-audit.yml)
enforce the census against production logs. PR build plans use `DRY_RUN=1` and do not execute image layers.

Rows 27-34 are the result of auditing the anchor VOCABULARY rather than the
dispositions. The [historical sweep](#coverage-sweep-rows-27-34) records the 20,016-line Debian 13 log,
keyword pattern, substring noise and unreconciled totals. The missing diagnostics included the two builder-image
builds' own `update-alternatives`/`invoke-rc.d` output behind BuildKit's
`#<step> <elapsed> ` prefix, its Dockerfile-lint report, and the `runit:` and
`Running in chroot, …` service-suppression paths that sit beside the
`invoke-rc.d` denial the census already knew about. All eight are `ACCEPTED`; none
was a defect.

The keyword sweep is how the gaps were found and is **not** what the lint does.
The report also recorded 35 anchored lines without those keywords (`Ign:<N> …`, `invoke-rc.d: could not
determine current runlevel`, `dir not exist`).
