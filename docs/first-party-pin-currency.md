# First-party pin currency [EXISTS]

An internally consistent image can still downgrade a board. On 2026-09-15,
the image selected cerastream `2026.9.2` while `2026.9.3` was released and had
been installed through APT. Reflashing restored the stale-format capture
preflight bug. The Rockchip plugin had the same release-versus-pin gap.

## Run the guard

```sh
python3 ci/check-first-party-pins.py
tests/first-party-pin-currency.test.sh -v
```

Requirements: Python 3.12+, Bash and `dpkg` (comparison only; nothing is
installed). The offline tests also use the existing CI dependency PyYAML.
Exit codes: **0** current or explicitly overridden; **1** stale pins;
**2** unverifiable evidence, malformed input, or inconsistent manifests.
Forward versions pass this currency check; existing authenticated package-fetch
and checksum gates still determine whether those exact artifacts exist.

The `v2 Pipeline CI` shellcheck job runs the guard before downstream jobs.
The registered unit suite executes the real CLI and each workflow's actual
guard command against both current and deliberately downgraded fixture trees.
The release candidate and scheduled real-build workflows also check currency
before building, using a tighter evidence-age bound.

## What is authoritative

| Input | What the guard measures |
|---|---|
| `lib/fetch-debs.sh` `FIRST_PARTY_APT_PKGS` | Exact app-package coverage; an added/unmapped or removed package fails closed |
| `manifests/first-party-deb-versions.txt` | Effective exact pin on **each** architecture; arch-specific rows override generic rows as in the fetcher |
| `versions.yaml` | Component provenance, read through `get_pin`; it must agree with selected component package versions |
| `manifests/rk3588-userspace-deb-versions.txt` | Active first-party platform filename version and decoded GitHub URL tag; commented predecessors do not count |
| `manifests/first-party-releases.json` | Independently observed published stable release and package versions, not copied from image pins |

Covered components: `srt`, `cerastream`, `CeraUI`, `srtla`,
`gstlibuvcsrc`, `modem-stack`, `gstreamer-rockchip`, `librga`, and
`apt-credentials` (from the `apt-worker` repository, not its Worker release train).
Component `srtla` is the Rust sender, renamed from `srtla-send-rs` at the 4.1.0
cutover; its GitHub repository was not renamed, so `ci/pin_versions.py`
`COMPONENT_REPOS` — not the component name — resolves the repository for release
lookups, and `CERALIVE/srtla` (the retired C receiver) is never queried.
The modem companion follows its release tag; its nine upstream-versioned
packages are compared individually against the release's package manifest.
Their per-source rebuild counters are **not** inferred from the component tag.
GitHub sanitizes `~` in their asset names, so the release manifest—not the
asset filename—supplies those Debian versions.

Cloud/receiver-only entries in `versions.yaml`, third-party MPP and multimedia
config, and source-commit kernel inputs are not first-party device package
release pins. They keep their existing gates. Neither platform library moves
into `REPOS` or the app layer. `librga-ceralive-dev` is not an image package.

Version comparison uses Debian's numeric comparator after removing an optional
`v`/`srt-v`/`apt-credentials-v` prefix and recognized hash/timestamp build suffixes. In particular,
`+ceralive.10` is **newer** than `+ceralive.9`; that suffix is never discarded
as SemVer build metadata. Unknown version schemes fail closed.

## Release evidence and network policy

PR CI deliberately uses a **committed catalog**, not a live GitHub request (release
builds and the weekly audit refresh it in the job; see below).
The ordinary PR token cannot read private sibling repositories such as
cerastream, and an anonymous 404 is not proof that a newer release is absent.
This keeps PR checks deterministic within an explicitly bounded observation
window and avoids exposing a cross-repository credential to PR code.

Refresh using a local `gh` login with read access to all component repositories:

```sh
python3 ci/check-first-party-pins.py --refresh
```

The refresh enumerates all release pages, excludes drafts/prereleases and
binding-only release trains, and picks the greatest component version, not
GitHub's manually selected `latest` flag or a lexicographic tag maximum.
It requires the selected newest release to carry all image packages. It
never falls back to an older complete release if the newest is incomplete.
Only `apt-credentials-v*` tags in `apt-worker` are considered for the credentials
component; Worker tags cannot substitute for it. The first release,
`apt-credentials-v1.0.0`, is published and served on beta (stable promotion is a
separate step). A previous catalog predating a component may omit it during
refresh's regression comparison, but the newly written catalog must cover every
current component. Previously recorded components still fail on a lower discovered
version. Ordinary catalog checks remain strict. Offline CLI tests pin a synthetic
historical credentials row in their private fixture independently of live releases.
It updates only the catalog, **never the three pin inputs or overrides**.
If pins are stale, a successful catalog refresh still exits **1** after
writing the new evidence; this is the expected signal to review the pins.

Each GitHub command has a 60-second timeout and at most three attempts. Missing
credentials, API/rate-limit errors, malformed responses and incomplete releases
fail closed; a failed discovery leaves the previous catalog untouched. Review
and commit the refreshed catalog in a normal PR. Do not hand-edit release
versions or restamp `checked_at` without re-querying the release sources.

**Freshness bounds:** ordinary CI allows at most **168 hours (seven days)**;
release candidates and scheduled real builds allow **24 hours**. Future-dated
or expired evidence fails, including with a rollback override. Maintain the
catalog with every first-party release and at least weekly; refresh within a
day before a real CI image build. PR CI keeps using the committed snapshot. Release
builds (`release.yml`) and the weekly `real-build-audit.yml` refresh the evidence
themselves in the job (`--refresh --max-age-hours 24`), so they no longer depend on a
manual refresh commit: they use the optional read-only secret
`FIRST_PARTY_RELEASE_READ_TOKEN`, and without it `gh` falls back to the runner user's
login. The refresh never edits pins, so a pin behind a newer first-party release
still fails the build. The committed snapshot used by PR CI still needs a
reviewed refresh at least weekly.

The daily **First-party release catalog expiry warning** workflow checks the
committed snapshot on `master`. With fewer than **48 hours** left in its
**168-hour** freshness window, or after expiry, it opens or updates one
**First-party release catalog needs refresh** issue. Run
`python3 ci/check-first-party-pins.py --refresh` with your local `gh` login and
open the usual refresh PR. Close the issue after the refreshed catalog lands
on `master`. The workflow only files the reminder. The freshness gate still
fails on expired evidence.

An unreadable or invalid catalog fails the scheduled check and reports the
reason in the run log without publishing a freshness result. An invalid
catalog does not open or update the issue. Check the failed run and use the
same refresh procedure. `checked_at` must include a timezone and cannot be
in the future.

**Limit:** a release published after `checked_at` is invisible until refresh,
up to the bounds above. The printed timestamp is the scope of the verdict;
the output never calls a snapshot check a live lookup. This is the deliberate
availability/currency trade-off of the committed-manifest option, not a claim
to catch APT changes or new releases instantaneously. For the freshest manual
pre-build check, run `--refresh --max-age-hours 24` immediately before `./build`.
Direct local `./build` is unchanged; CI is the enforced surface in this change.

## Media pin serving receipt — 2026-09-16

> Scope: this receipt covers the plugin pin, which is still current, and the
> engine pin as it stood on 2026-09-16. The engine row in
> `manifests/first-party-deb-versions.txt` advanced to `cerastream=2026.9.5` on
> 2026-09-17 (PR #173); the hashes below do not describe that package.

The plugin `1.14.4+ceralive.6` and engine `2026.9.4` were fetched from the
stable APT indexes **before** their image pins changed. Both architecture
`InRelease` signatures verified with the existing archive key
`3BD975960D38C74A5F06A8044F6501E14003A6B3`; each `Packages.gz` hash matched
its signed Release record. Index URLs:

- `https://apt.ceralive.tv/dists/stable/binary-arm64/Packages.gz`
- `https://apt.ceralive.tv/dists/stable/binary-amd64/Packages.gz`

Each index's `Filename: ./<filename>` resolved against its architecture-qualified
stable directory. Every APT archive was fetched with mTLS and normal TLS
verification, independently hashed with `sha256sum`, and byte-compared with a
separate authenticated GitHub release download using `cmp`.

| Package / architecture | Version | APT SHA-256 = GitHub asset SHA-256 = index SHA-256 |
|---|---|---|
| `gstreamer1.0-rockchip-ceralive` / arm64 | `1.14.4+ceralive.6` | `d131e443dcd88fb7988773b10c9b0125a65536ceb11128f41b3644a0fb41a3b5` |
| `cerastream` / arm64 | `2026.9.4` | `c0c1ab87a07c50c4f3b04da84390273988dff007f1ac628e3cb521a8a1ab5819` |
| `cerastream` / amd64 | `2026.9.4` | `f4ce664356c7a37f6433547590d5bf92f0bd1b922d5c32707740e8b63842f433` |

GitHub sources are `CERALIVE/gstreamer-rockchip` release `1.14.4+ceralive.6`
and private `CERALIVE/cerastream` release `v2026.9.4`, with filenames
`<package>_<version>_<architecture>.deb`. Debian control fields independently
confirmed all three identities. The engine declares the canonical
`gstreamer1.0-libuvcsrc` dependency already pinned by this pipeline.

The plugin's platform manifest uses the checksum **computed from the downloaded
archive**, not a copied sidecar or workflow verdict. Its commented Radxa rollback
row survives unchanged; it remains outside `REPOS` and `FIRST_PARTY_APT_PKGS`.
The engine stays app-layer, with unprefixed Debian version and `v`-prefixed
repo-local provenance tag. The catalog was refreshed through `--refresh`, which
correctly reported the old pins stale before they changed; no guard, test or
rollback override was weakened. No image build, flash or new hardware
qualification is implied by this receipt.

Refreshing the catalog exposed unit fixtures that copied live release values
while hardcoding historical `.3`/`.5` scenarios. The fixture setup now fixes
both sides of those historical inputs explicitly; every existing assertion
remains, including `.2` → `.3` engine and `.2` → `.5` plugin downgrade
rejections. The production CLI and workflow step still check real current pins
against the refreshed catalog, independently of these historical fixtures.

## Engine pin serving receipt — 2026-09-17

The engine `2026.9.5` was fetched from the stable APT indexes **before** its image
pin changed, on both architectures:

- `https://apt.ceralive.tv/dists/stable/binary-arm64/Packages.gz`
- `https://apt.ceralive.tv/dists/stable/binary-amd64/Packages.gz`

Each index's `Filename: ./<filename>` resolved against its architecture-qualified
stable directory. Every APT archive was independently hashed with `sha256sum` and
byte-compared with a separate authenticated GitHub release download using `cmp`;
both comparisons reported the files identical.

| Package / architecture | Version | APT SHA-256 = GitHub asset SHA-256 = index SHA-256 |
|---|---|---|
| `cerastream` / arm64 | `2026.9.5` | `367376cd87912880d4af1ebc4d6b2df50314a072b974ce82803ceb94de42e64d` |
| `cerastream` / amd64 | `2026.9.5` | `495fd58d397b6e5833b0ad84f1d4ff640a7bb27488fb2b58f31c89a2c9d40eab` |

GitHub source is private `CERALIVE/cerastream` release `v2026.9.5`, with filenames
`<package>_<version>_<architecture>.deb`. Debian control fields independently
confirmed both identities; the engine still declares `libc6 (>= 2.41)` and the
canonical `gstreamer1.0-libuvcsrc` dependency already pinned by this pipeline.

The stable index was not immediately current at release time. The `apt-reindex`
`repository_dispatch` fired 9 s after the last asset upload and the reindex run
rewrote `Packages.gz` roughly 100 s later, so a read taken inside that window — or
against an edge cache entry, which the object serves with `cache-control:
public, max-age=3600` — still reported `2026.9.4`. That is publication latency plus
caching, not the historical publisher-provisioning gap: the dispatch was delivered,
the run completed successfully, and no manual re-trigger was performed.

The engine stays app-layer, with unprefixed Debian version and `v`-prefixed
repo-local provenance tag. The catalog was refreshed through `--refresh`; no guard,
test or rollback override was weakened. No image build, flash or new hardware
qualification is implied by this receipt.

## Engine pin receipt — 2026-09-21

At the time of this receipt the pipeline selected `cerastream=2026.9.6` on both
architectures and recorded `v2026.9.6` in its repo-local provenance registry;
the current pin is in `manifests/first-party-deb-versions.txt`. Authenticated `gh release view`
and the tag-ref API independently identify the published release and commit
`b3eb2a0767687415401998353337c3413c09fda9`. Both downloaded Debian assets match
their published sidecars and GitHub asset digests; their control fields confirm
`Package: cerastream`, `Version: 2026.9.6` and the respective architecture.
The pipeline's real first-party curl transport also fetched both exact versions
through the stable GPG-verified architecture indexes. `cmp` proved both APT
archives byte-identical to the separate GitHub downloads.

| Architecture | Release asset | Verified SHA-256 |
|---|---|---|
| arm64 | `cerastream_2026.9.6_arm64.deb` | `75cf2ecbd37957b9bf3d5d2091d670cb0a14a035b0aac7d7d12757b3a2518f3a` |
| amd64 | `cerastream_2026.9.6_amd64.deb` | `22fbcd010ab95d767ef4535701888c25d552321f32e2b1e49b130a0e391cf175` |

This release includes the audio-meter, idle-preview and program-session
teardown-ownership fixes (engine PRs #199–#201). A teardown timeout no longer
permits replacement capture to race unresolved native cleanup. The release keeps
the existing published bindings; this is a binary package bump, not an npm bump.

The image does not build cerastream from a sibling checkout. Its exact Debian
version selects a record in the freshly GPG-verified architecture index, and the
fetcher verifies the archive's SHA-256 and Debian control identity. The producer
tag is therefore checked in the producer repository, not with a cross-repository
Git ancestry test. Image-source ancestry separately proves inclusion of required
pipeline changes. The package-contract test pins both architecture selectors and
the provenance tag independently to this release.

All other component pins, the MPP userspace pin and the HDMI-RX profile policy
remain unchanged. This receipt is not a board soak, flash or OTA authorization.

## CeraUI pin receipt — 2026-10-24

This historical receipt selected stable [CeraUI v2026.10.0](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.10.0),
published 2026-10-24T03:42:10Z, tag commit `7c076c1`. Downloaded release assets
independently passed `sha256sum -c`; `dpkg-deb -f` confirmed `Package:
ceralive-device`, the exact version and the respective architecture.

| Architecture | Debian control version | Release asset SHA-256 = authenticated served-release SHA-256 |
|---|---|---|
| arm64 | `2026.10.0-20261024T034043.7c076c1` | `f69f506e85a28ddc7259732faecb33d2d9a3607c5ba195b7733e71176ee3c398` |
| amd64 | `2026.10.0-20261024T034041.7c076c1` | `0a67dc4d0c812c8b6d0a0941875c8353826f364e01c11ed65efe87d8d4aef9bd` |

The live APT index was **not read directly** during this pin update because it
requires mTLS. The existing authenticated publisher and device receipts were
used instead: [apt-worker reindex run 40059391307](https://github.com/CERALIVE/apt-worker/actions/runs/40059391307)
recorded exactly one `KEEP` and one `Verified served release` for each architecture,
with the versions and hashes above, and completed successfully. Its saved
single-build check passed for both architectures. The Rock 5B+ authenticated
`apt-cache policy` receipt showed the arm64 candidate at priority 990 from the
stable CeraLive index. Subsequent Rock and Orange Pi product-upgrade receipts
recorded that exact arm64 version installed, clean dpkg audits and an active
service. Their verification receipts retain the expected pruned package-doc
notices; they do not supply an archive SHA-256. No amd64 device was tested: its
proof is the publisher receipt plus release asset control and digest checks.

Only the guard's authenticated `--refresh --max-age-hours 24` updated the release
catalog. It first reported the two old device pins and provenance stale (exit 1);
the updated pins must pass the 24-hour and ordinary 168-hour checks. No timestamp
was hand-edited, no rollback exception was added, and no size budget changed.
This is not image build, boot, flash or hardware qualification, or OS publication
authorization. OS 2026.10.97 stays private-drill only; stable/beta pointers remain
untouched.

## CeraUI pin receipt — 2026-10-29

This historical receipt selected stable [CeraUI v2026.10.1](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.10.1),
published 2026-10-29T06:43:44Z, tag commit
`81c16be0a0ff842ab73c6ef8d175c411b746a964`. Both Debian assets and their sidecars
were downloaded with `gh release download v2026.10.1 -R CERALIVE/CeraUI` into
a new empty directory outside the repository. Independent `sha256sum` hashes
matched both sidecars (`sha256sum -c`); `dpkg-deb -f` confirmed package
`ceralive-device`, each exact version and its architecture.

| Architecture | Debian control version | Release asset SHA-256 = authenticated served-release SHA-256 |
|---|---|---|
| arm64 | `2026.10.1-20261029T064207.81c16be` | `b90d912e2bff4ff97358e5a3f4364f3d25ca64ebb28ae3cd441aa5515ffc0f5b` |
| amd64 | `2026.10.1-20261029T064208.81c16be` | `30443d551e80b3d75c30f77684a5b3309b6767b5427f765c95534c5f91251657` |

Direct requests to both stable architecture `InRelease` URLs returned HTTP 403;
no mTLS credentials were read and no local index signature was verified.
As in the previous receipt, serving proof comes from the authenticated
[APT Reindex run 40830981528](https://github.com/CERALIVE/apt-worker/actions/runs/40830981528):
`gh run view 40830981528 -R CERALIVE/apt-worker --log` records both exact versions
as `KEEP` and both hashes as `Verified served release`. The successful run signed
both indexes with archive key `3BD975960D38C74A5F06A8044F6501E14003A6B3` and
its post-publish health check reports `Signature OK`, `by-hash OK` for both
architectures, and `Publication metadata checks passed for channel=stable`.

The catalog was generated by authenticated
`python3 ci/check-first-party-pins.py --refresh --max-age-hours 24 --catalog <temporary-file>`
and copied byte-for-byte into the committed catalog. It initially exited 1 for
the two old device pins and registry provenance. Other component evidence and
all other pins remain unchanged; no timestamp was invented, rollback exception
added or size budget changed. Neither architecture was installed or tested on
hardware. This pin change publishes no image or kernel and changes no channel pointer.

## CeraUI pin receipt — 2026-11-06

The previous image pin selected stable [CeraUI v2026.11.1](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.11.1),
published 2026-11-06T23:58:19Z, tag commit
`77fae5eb21d3e6b7125325dcbc4d1fcbe09638a4`. Authenticated release metadata
confirms a published, non-draft, non-prerelease release. Both Debian assets and
their SHA-256 sidecars were downloaded into an empty directory outside the
repository. Independent `sha256sum -c` checks and GitHub asset digests agree;
`dpkg-deb -f` confirms package `ceralive-device`, the exact versions and their
architectures.

| Architecture | Debian control version | Release asset SHA-256 = sidecar SHA-256 = GitHub asset digest |
|---|---|---|
| arm64 | `2026.11.1-20261106T235641.77fae5e` | `7d61d045de202c082373b7d85c8e481e4b58e02425c8a2880b0239087bcf378b` |
| amd64 | `2026.11.1-20261106T235637.77fae5e` | `8d86a82e3ea511b419fe44816bfc84bd4db1faf3f6300f9bfb057f5a67b82fc3` |

The manifest's architecture selectors and repo-local provenance registry name
these exact release assets. The existing package-contract test independently
checks the registry tag and both fetcher-selected package versions.

The committed release catalog remains unchanged. Its authenticated refresh must
be the final commit after the owner decides which prerequisite PRs land before
this branch; its 168-hour lifetime must cover the subsequent release steps.
APT indexes, serving, installation and hardware were not checked for this pin.
No mTLS credentials were read. This receipt is release-asset identity proof,
not image qualification, kernel publication or a channel-pointer change.

## srtla and CeraUI pin receipt — 2026-11-12

At the time, the pipeline selected `srtla=4.2.0` with provenance `srtla.pin: v4.2.0`.
See the [December 5 receipt](#cerastream-and-srtla-pin-receipt-2026-12-05) for the newer sender pin.
The owner also selected stable CeraUI `v2026.11.2`, which changes the UI version
baked into future images. Its tag points to
`31b06d54ff2e338805d84602a292e9dc95d8de2e`; the release was published
2026-11-10T23:58:58Z.

| Architecture | CeraUI Debian version |
|---|---|
| amd64 | `2026.11.2-20261110T235721.31b06d5` |
| arm64 | `2026.11.2-20261110T235725.31b06d5` |

These versions match the actual release asset names and the authenticated
catalog refresh at `2026-11-12T17:50:18.331926+00:00`. The catalog remains exactly
as generated by `python3 ci/check-first-party-pins.py --refresh`. Before either
pin changed, the offline check exited 1 with `STALE` for CeraUI and srtla on
both architectures and in registry provenance. No other component was stale.
The existing package-contract test retains exact equality for the CeraUI tag
and both architecture versions.

Sender [release notes](https://github.com/CERALIVE/srtla-send-rs/releases/tag/v4.2.0)
retain the approximately one-second slower stall-latch readmission limitation;
the physical-device reconnect path is not qualified. The CeraUI PR pinning this
sender in its own CI is separate. No image was built or flashed, and APT serving,
installation and hardware were not checked for this combined pin change.

## CeraUI pin receipt (2026-11-22)

**Superseded.** See the [November 28 receipt](#ceraui-and-cerastream-pin-receipt-2026-11-28)
for the CeraUI pin and the [December 5 receipt](#cerastream-and-srtla-pin-receipt-2026-12-05)
for the newer engine pin.

On November 22, the image selected stable [CeraUI v2026.11.4](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.11.4),
published 2026-11-22T21:12:28Z at tag commit
`500ab9ef24d39abb2d02947475a38c0b1b8334c9`.

| Architecture | Exact Debian version | Signed index SHA-256 = GitHub asset digest |
|---|---|---|
| arm64 | `2026.11.4-20261122T210830.500ab9e` | `9a98b5cf8fce80c7267aeb75bdf29fcaa8aa8475ea16f8a1cfd0acbea6014efe` |
| amd64 | `2026.11.4-20261122T210926.500ab9e` | `6934a8aa341925c8391d94dff13802a2a9e184dd3a64560fb785b58092b8d8a4` |

After [stable reindex run 45070806957](https://github.com/CERALIVE/apt-worker/actions/runs/45070806957),
the workstation's read-only mTLS reader fetched `InRelease` and `Packages.gz`
for both stable architectures. Both signatures verified with archive key
`3BD975960D38C74A5F06A8044F6501E14003A6B3`. The compressed and decompressed
indexes matched their signed sizes and SHA-256 hashes, and each listed one
exact `ceralive-device` entry matching the corresponding release asset digest.

The authenticated `python3 ci/check-first-party-pins.py --refresh` generated the
catalog without manual edits. It exited 1 before the bump because only the old
CeraUI tag and both Debian pins were stale. The package contract asserted all
three values at the time. No other first-party pin changed in that refresh.

This verifies the repository's signed package listings, not downloaded Debian
payloads or packages installed into a candidate. No image was built, booted or
flashed, and hardware was not checked. The stock USB73 drop-in from #320 was
already on the base branch and unchanged by that pin.

## CeraUI and cerastream pin receipt (2026-11-28)

Both pins below are historical; see the
[December 16 receipt](#ceraui-and-cerastream-pin-receipt-2026-12-16).

The retained signed stable ARM64 index dated 2026-11-27 lists the new
`ceralive-device` build but no longer lists
`2026.11.4-20261122T210830.500ab9e`, blocking ROCK 5B+ Capsule 4.
The archive key, Release identity, and signed index size and SHA-256 were
verified offline. All 16 first-party selections match the retained index
after the refresh. The digests of the four updated builds also match the
published release assets.

| Package | Architecture | Exact Debian version | SHA-256 |
|---|---|---|---|
| `ceralive-device` | arm64 | `2026.11.7-20261127T200436.3c400b3` | `9842f019a2d673f87eaae5d20546cd98c56857631fe2511ef0fdeab30f6b5448` |
| `ceralive-device` | amd64 | `2026.11.7-20261127T200549.3c400b3` | `d477abe6511f277d06a132da0e5145f7dcddfd85ee3d0a91ecd0f8f3fb6f0e6b` |
| `cerastream` | arm64 | `2026.11.1` | `0dd69ae9af5840e53bf184d69fee164a9dc23fcec8c9deab748b82005d86081f` |
| `cerastream` | amd64 | `2026.11.1` | `5e6bc71b18f1192a0687e14d4811ec07becf896e318cc3f3c465bbdf582e0003` |

The stable APT reindex receipts for [CeraUI](https://github.com/CERALIVE/apt-worker/actions/runs/46061678746)
and [cerastream](https://github.com/CERALIVE/apt-worker/actions/runs/46019906928)
verify serving on both architectures. For amd64 the proof is the publisher
receipt, not an independently retained index. The offline package contract
uses fixtures from these receipts to reject exact pins absent from the index.

The authenticated GitHub catalog refresh flagged both old component pins.
[CeraUI v2026.11.7](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.11.7)
uses `@ceralive/cerastream` 2026.11.4 (schema 0.26.0) and calls out
[cerastream v2026.11.1](https://github.com/CERALIVE/cerastream/releases/tag/v2026.11.1)
for preview cleanup and journal severity. The engine retains IPC major 1
and the existing native package dependencies. No kernel or platform pin
changed. This verifies package selection, not a build, boot, or media test.

## cerastream and srtla pin receipt (2026-12-05)

The pipeline selected `cerastream=2026.11.2` and Rust sender `srtla=4.3.0`
on amd64 and arm64, with provenance tags `v2026.11.2` and `v4.3.0`.
The catalog is the byte-for-byte authenticated snapshot checked at
`2026-12-05T16:56:42.427930+00:00`. Before the bump, it reported those two
packages stale on both architectures and in the provenance registry. Other
package and provenance pins, including CeraUI `v2026.11.7`, did not change.

The successful stable APT Reindex runs for [cerastream (November 29)](https://github.com/CERALIVE/apt-worker/actions/runs/46300256438)
and [srtla (November 30)](https://github.com/CERALIVE/apt-worker/actions/runs/46459301985)
verified the served archives and stable index signatures for both architectures.

| Package | Architecture | Exact Debian version | Publisher-verified served SHA-256 |
|---|---|---|---|
| `cerastream` | arm64 | `2026.11.2` | `560afee545a3803703235eb8e692a13a4d8b885a99d1174bb94aa7e2b54fd712` |
| `cerastream` | amd64 | `2026.11.2` | `e22d636e0a2ae56f7093c81f838c45b48a369fe49b89292464b2f4c7c067f546` |
| `srtla` | arm64 | `4.3.0` | `2abf3b078212b4c0e03231d51eac38bc835768c00de218d4870c061a3e1917fe` |
| `srtla` | amd64 | `4.3.0` | `8dd6480f574c6fe5befa49badd4b39b6472c3396d382b76db9de2888469778e8` |

These dated publisher receipts are not an independent read of the live APT
index. No package was installed, no image was built or published, and the
combined runtime was not tested on hardware.

## CeraUI and cerastream pin receipt (2026-12-16)

Both [CeraUI v2026.12.0](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.12.0)
packages require `cerastream (>= 2026.12.0)` and `cerastream-ipc-1`.
Both [cerastream v2026.12.0](https://github.com/CERALIVE/cerastream/releases/tag/v2026.12.0)
packages provide that IPC interface. Debian control fields confirmed the
package names, architectures, versions and dependencies.

| Package | Architecture | Exact Debian version | SHA-256 |
|---|---|---|---|
| `ceralive-device` | arm64 | `2026.12.0-20261216T011108.9f892b2` | `db7b7b6091f3e003d7ca7baebb3426fe3a1d7b7106dab20045d6a17af8ac4c64` |
| `ceralive-device` | amd64 | `2026.12.0-20261216T011218.9f892b2` | `2995decd011dbfc4eed69d31a2017a6d2111522290db74e2d7a75bd89088fb18` |
| `cerastream` | arm64 | `2026.12.0` | `7b5be46d2bee56a22a08f96ee8b41db19eeec798de27277b51651c9eed8572bb` |
| `cerastream` | amd64 | `2026.12.0` | `d0b7826fc784d0195fd72f142333f3fa8f024ea0dbfd3699973ecef1c635dddd` |

The downloaded archives matched their SHA-256 sidecars, GitHub asset digests
and stable APT serving records for [CeraUI](https://github.com/CERALIVE/apt-worker/actions/runs/49691165585)
and [cerastream](https://github.com/CERALIVE/apt-worker/actions/runs/49456584186).
The publisher verified both index signatures. This is not an independent
live index read, an image build or a board test.

## CeraUI pin receipt (2026-12-18)

Both `ceralive-device` packages from [CeraUI v2026.12.2](https://github.com/CERALIVE/CeraUI/releases/tag/v2026.12.2)
require `cerastream (>= 2026.12.0)` and `cerastream-ipc-1`. The engine in the
[December 16 receipt](#ceraui-and-cerastream-pin-receipt-2026-12-16) satisfies both.

| Architecture | Exact Debian version | Bytes | SHA-256 |
|---|---|---:|---|
| arm64 | `2026.12.2-20261218T225431.1881ba7` | 108924856 | `b4bf1a8433bbc9e8d28d79f7223f18ec3e1c745b035edabcdb5c00f91ff59315` |
| amd64 | `2026.12.2-20261218T225550.1881ba7` | 109148216 | `5c136f784faa3501e1b086e2cd23a7a852916ae5098a9fdc697d8dcafa962479` |

The downloaded packages matched their SHA-256 sidecars, GitHub asset digests
and the served hashes in [stable APT reindex run 50406386326](https://github.com/CERALIVE/apt-worker/actions/runs/50406386326).

## srtla pin receipt (2026-12-21)

Both packages from [srtla-send-rs v4.3.1](https://github.com/CERALIVE/srtla-send-rs/releases/tag/v4.3.1)
identify themselves as `srtla` version `4.3.1`. Their sizes match the release
listing. Each downloaded package matches its SHA-256 file and GitHub digest.

| Release asset | Bytes | SHA-256 |
|---|---:|---|
| `srtla_4.3.1_arm64.deb` | 1218448 | `733eb222b611bff39eb288a8efe987ca3dfa0ab55fb5ff04d1162773f7e558ad` |
| `srtla_4.3.1_amd64.deb` | 1321004 | `b5ecb329e27b34218cafee65049899f351d792ed7ac413a54946b396d863b977` |

The catalog refresh used public GitHub release data. Only the sender was
out of date. This check did not verify live APT indexes or test an image.

## Intentional rollback

Edit `manifests/first-party-pin-overrides.json` in the **same reviewed PR** as
the rollback. It is an empty list normally. Each exception binds an exact
subject, exact raw pin, exact observed released version, a non-empty reason,
and an inclusive UTC expiry date:

```json
[
  {
    "subject": "gstreamer1.0-rockchip-ceralive[arm64]",
    "pinned": "1.14.4+ceralive.4",
    "released": "1.14.4+ceralive.5",
    "reason": "Bisect the encoder regression; tracking issue #NNN",
    "expires": "2026-09-22"
  }
]
```

The output becomes `ROLLBACK` and prints the reason and expiry. There is no
environment-variable bypass, wildcard, or waiver for missing evidence.
A different pin or newer release invalidates the exception. Blank reasons,
expired/duplicate/unknown entries and unused exceptions fail. Remove the entry
when restoring currency. Existing artifact identity and qualification rules
remain in force; this exception authorizes only the currency comparison.

An app rollback usually needs three entries: `package[amd64]`,
`package[arm64]`, and `versions.yaml:component`. Copy the exact `pinned=` and
`released=` values from each diagnostic; provenance tags retain their prefix.
This prevents accidentally approving only one architecture or a stale banner.

The commented Radxa predecessor rows remain usable too. Restoring `librga2`
or `gstreamer1.0-rockchip1` is reported as stale **regardless of numeric
ordering**: Radxa's `2.2.0-1` is a packaging label, not a newer CeraLive API.
Use an exception naming the predecessor subject and version, with `released`
set to the CeraLive component tag. Restore the corresponding family/package
wiring as required by the existing gates; this guard does not rewrite it.

## Pinned versus installed: a separate advisory signal

The guard can read an **already captured** inventory without any board access:

```sh
python3 ci/check-first-party-pins.py --installed test-results/installed.tsv
```

The TSV has three columns: Debian package name, architecture, installed
version. An operator can later collect it with
`dpkg-query -W -f='${Package}\t${Architecture}\t${Version}\n'` on the device;
no collection, SSH, service, capture, or hardware command is run by the guard.

It reports `INSTALLED-NEWER`, `INSTALLED-OLDER`, `INSTALLED-MATCH`,
`INSTALLED-BUILD-DRIFT`, `INSTALLED-UNCOMPARABLE`, or `NOT-OBSERVED` per image
package/architecture. Partial inventories are labelled, never assumed matched.
Installed drift is advisory because operator-driven APT updates are legitimate;
it does not waive or strengthen the independent release-pin verdict.
Automated inventory collection or surfacing this in CeraUI belongs in a
separate diagnostics change. No new board observations are claimed here.

## Package migration evidence

The [UVC package migration](uvc-package-migration.md) is [EXISTS]: the pipeline
pins the released, APT-served `gstreamer1.0-libuvcsrc=2026.9.0` on both architectures.
This is an input migration, not a claim that a new image was built or flashed.

The update-system integration branch now selects `ceralive-apt-credentials=1.0.1`
as an app-layer package rather than baking CI's APT client key into the runtime
image. Its `apt-credentials-v1.0.1` GitHub release is published and served on
stable; both bench boards installed `1.0.1` and authenticated through the enforced
mTLS path. Catalog refresh alone does not establish APT-channel availability.
The authenticated release-currency refresh records
the new component even when its previous catalog predates it; it still fails
on a downgrade of any previously recorded component. This is not a shipped-image claim.
