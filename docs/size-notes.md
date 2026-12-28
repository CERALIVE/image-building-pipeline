# CeraLive v2 — Image Size Notes

**Current full-firmware policy:** RK3588 content ceilings are 3,500,000,000 B;
x86 remains 1,500,000,000 B. The universal 1.5 GB placeholder and vendor-BSP
measurements below are historical. Neither the full archive's Installed-Size
delta nor the ~3.30 GB planning projection is a wet-build measurement. Frozen 4096M RK3588
slots additionally require 536,870,912 **bavail** bytes and
`max(ceil(total_inodes/10),20000)` free inodes after population. The shared gate
subtracts both root-reserved blocks and ext4's internal extent reserve.
See [full-firmware closure and slot contract](bluetooth-firmware-closure.md).
The independently verified 2026-12-11 production rootfs measurements with kernel
`7.2.0-ceralive9` are **2,173,245,440 B** for ROCK 5B+ and **2,171,883,520 B**
for Orange Pi 5+. Both passed the unchanged absolute 3.5 GB gate. Section 4
records their provenance. Neither size result qualifies hardware or a fleet
rollout. Older vendor-BSP measurements remain historical below.

**Why those three numbers are three different numbers.** They are not
alternative spellings of one budget, and treating them as such is how a build
passes a gate and then fails on a board:

- The **4096 MiB slot** is frozen partition geometry
  (`docs/partition-contract.md`), not a size policy. Nothing here may move it.
- The **3.5 GB content ceiling** is an early, cheap *estimate* gate on apparent
  bytes. It sits well under the partition because apparent bytes are not
  filesystem bytes — 4 KiB per-file rounding alone costs ~9.7 MB across the full
  firmware archive's ~4,380 extra files, before ext4 metadata, the inode table,
  the journal and the root-reserved pool. A ceiling at the partition size would
  pass a build the slot cannot hold. x86 keeps 1.5 GB because it selects no
  Armbian firmware package at all, so none of this reasoning transfers to it.
- The **512 MiB `bavail` reserve** is the measured safety property, and it is a
  one-OTA-cycle working margin rather than a fudge factor: apt's cache and lists
  are **not** on `/data`, so every downloaded archive and every dpkg transient
  unpack lands in the active rootfs slot, alongside the journal and normal
  runtime churn. It asserts `bavail`, never `bfree`, because `bfree` counts the
  root-reserved pool an ordinary writer can never obtain.
- The **inode floor `max(ceil(total_inodes/10), 20000)`** takes whichever term is
  larger because the two fail at opposite ends of the size range: the 10% term is
  what scales on a large slot (a fixed count would pass a filesystem nearly out
  of inodes while blocks remain free — ENOSPC with free space), and the 20000
  floor is what holds on a small one, where 10% of a modest inode table is a
  number no real package transaction survives.

A ceiling is never raised to accommodate an overage, and a reserve is never
lowered to accommodate a fixture. When a synthetic fixture could not satisfy the
real reserve it was grown from 16M to 1024M; a fixture small enough to dodge the
assertion proves only that the assertion does not run.

Running record of size-reduction levers applied to the mkosi build and the
rationale behind each. Numbers marked *(estimate)* are derived from Debian
`Installed-Size` metadata and published Armbian package sizes, not from a wet
build on this host (no RK3588 board / full-build budget in the dev environment);
they are upper-bound guidance, not contractual figures.

---

## 1. Documentation strip — `WithDocs=no`

Already set on every layer (`base`, `platform`, `runtime`, `app`). mkosi drops
man pages, `/usr/share/doc`, info pages, and changelogs at install time. No
change needed in Task 19 — verified present.

---

## 2. Locale strip — single-locale C.UTF-8 appliance (Task 19)

### What changed

`mkosi/mkosi.images/{base,platform,runtime,app}/mkosi.conf`:

- `Locale=C.UTF-8` + `LocaleMessages=C.UTF-8` on `base` — pins `/etc/locale.conf`
  to `LANG=C.UTF-8`. glibc 2.41 (trixie) ships **C.UTF-8 built into libc**, so
  no `locale-gen` run and no `/usr/lib/locale/locale-archive` are required for it
  to work. Re-verified on a real trixie arm64 container (todo 10): `locale -a`
  lists `C.utf8` with no `/usr/lib/locale` archive present, so the strip below is
  still safe. This held on bookworm's glibc 2.36 too — the property is not new,
  but it is the one that makes the whole locale strip safe, so it is re-checked
  on every suite bump rather than assumed.
- `RemoveFiles=/usr/share/locale/*,/usr/lib/locale/locale-archive` on **every**
  layer — purges gettext message catalogs (the per-language `.mo` files each
  package ships) and any compiled locale-archive a transitively-pulled `locales`
  package might leave behind. The glob is repeated per layer because mkosi runs
  `RemoveFiles` at the end of *each* image build, so each layer cleans the
  catalogs introduced by *its own* new packages.

### Why it is safe

C.UTF-8 carries **no** `.mo` catalog — programs fall back to their compiled-in
English `msgid` strings, which is exactly the behaviour an unattended appliance
wants. There is no interactive login user choosing a language, and CeraUI is a
self-contained web frontend that does its own i18n. Boot path (systemd / udev /
RAUC) is locale-agnostic and unaffected.

### Size impact *(estimate)*

`/usr/share/locale` is the dominant locale consumer in a server image; typical
Debian minimal + service stacks carry **~80–250 MB** of `.mo` catalogs across all
installed packages (systemd, apt, util-linux, gettext, NetworkManager, the
GStreamer/ffmpeg stack, first-party apps). The compiled `locale-archive`, if a
`locales` dependency ever generates one, adds up to a further **~200 MB** for a
default all-locales build (we never generate it, so this is purely defensive).

Net expected reduction: **~100–250 MB** off the rootfs, with **zero** functional
loss for a C.UTF-8-only device. Confirm the realised figure on the first full
RK3588 build with:

```sh
# inside the built app tree
du -sh usr/share/locale usr/lib/locale 2>/dev/null   # expect near-empty
```

---

## 3. `armbian-firmware` split audit (Task 19)

### Decision: KEEP `armbian-firmware` — do NOT swap to the Debian split

`manifests/families/rk3588.yaml` keeps `firmware_packages: [armbian-firmware]`.

### Context

`armbian-firmware` is the broad Armbian firmware bundle. Task 11 already chose it
to subsume the board WiFi/BT blobs (`rtl8852be-firmware`, `firmware-realtek`) so
boards declare no per-board firmware field. The Task 19 question: can we replace
the monolith with a narrower SoC-specific + board-WiFi-only set on bookworm arm64?

### Why the narrower swap is NOT feasible here

Both rk3588 boards run the Armbian **vendor** kernel (Decision D3), not mainline:

| Board | WiFi/BT part | Driver class |
|---|---|---|
| Radxa Rock 5B+ | Realtek **RTL8852BE** | Armbian out-of-tree vendor driver |
| Orange Pi 5+ | Broadcom **AP6275P** (`brcmfmac`) | vendor / out-of-tree |

Debian's split firmware packages (`firmware-realtek`, `firmware-brcm80211`) are
built for the **mainline in-tree** drivers and ship the generic blobs *without*
the Armbian per-board **NVRAM `.txt`** config files the vendor drivers load at
probe time. Dropping the Armbian bundle for the Debian split therefore risks the
WiFi/BT radio never associating on the vendor kernel — a board-breaking
regression that violates the "do not drop firmware the board needs" constraint.

`armbian-firmware` is also already the **trimmed** Armbian variant — it is *not*
`armbian-firmware-full`. The package still carries firmware for unrelated SoC
families. The RK3588 platform layer keeps the Armbian package installed for
provenance and board WiFi/BT coverage, but prunes firmware directories that are
irrelevant to this platform (`qcom`, `intel`, `ath10k`, `ath11k`, `ath12k`,
`updates`). The architecture-identical app layer prunes only desktop and
documentation payload, so it cannot delete architecture-specific firmware when
a non-Armbian platform path stages it.

### Size impact *(estimate)*

| Option | Approx installed size | WiFi works on vendor kernel? |
|---|---|---|
| `armbian-firmware` (current, trimmed + final RK3588 prune) | ~120–130 MB after prune | ✅ yes — board NVRAM retained |
| `armbian-firmware-full` | ~400–500 MB | ✅ yes (but much larger — rejected) |
| Debian split: `firmware-realtek` (6.7 MB) + `firmware-brcm80211` (17.7 MB) | ~24 MB | ⚠️ **at risk** — no Armbian NVRAM `.txt` |
| Debian split + `firmware-misc-nonfree` (50.5 MB) | ~75 MB | ⚠️ still missing board NVRAM |

(Debian sizes from bookworm `non-free-firmware/binary-arm64` `Installed-Size`.)

A Debian-split swap *could* save more on paper, but only by trading a
guaranteed-working vendor-kernel radio set for an unverified one. The current
compromise keeps the Armbian monolith at package level, then removes unrelated
firmware payload from the sealed appliance image.

### Re-evaluation trigger

Revisit when an RK3588 board is reachable: build a split-firmware image, confirm
`brcmfmac`/`rtw89` associate and that BT enumerates, then measure the real delta.
Until then `armbian-firmware` is the correct, safe choice.

---

## 4. Relative size regression tracking (Task 6)

### Baseline artifact and comparator

On top of the **3,500,000,000 B RK3588 / 1,500,000,000 B x86 absolute gate**
(`lib/measure-size.sh`), `ci/check-size-regression.sh` warns on any growth and
returns 1 above **50 MiB (52,428,800 B)**. Its output labels MiB as "MB".
The real-build caller, `lib/stages/size-gate.sh::compare_size_against_baseline`,
reports exit 1 as an advisory warning; malformed or cross-board baselines are
fatal. The absolute gate remains blocking. This refresh changes neither policy.

**Baseline file format** (`ci/size-baseline.<board>.json`):

```json
{
  "board": "orange-pi-5-plus",
  "bytes": 2813675520,
  "recorded_at": "2026-10-20",
  "artifact": "images/orange-pi-5-plus/20261020T052027Z.rootfs.tar",
  "artifact_sha256": "7cceeae19dd33db74f53c2868731b7aa75e97c6e5ffab3c45272db8fc3a20467",
  "commit": "904e3238c9c945bcd2309dcdd62dfb445bf9e94a",
  "note": "Measured OS 2026.10.95 candidate; growth not attributed, see section 4."
}
```

| Field | Type | Purpose |
|-------|------|---------|
| `board` | string | Board identifier (e.g., `x86-minipc`, `rock-5b-plus`) |
| `bytes` | integer | Measured rootfs size in bytes (from `du --apparent-size -sb`) |
| `recorded_at` | ISO-8601 date | When the baseline was recorded (YYYY-MM-DD) |
| `artifact` | string | Repo-relative path in the candidate checkout |
| `artifact_sha256` | string | SHA-256 of that exact artifact, matched to its sidecar |
| `commit` | string | Full source commit used to build the artifact |
| `note` | string | Candidate scope, measurement method and growth justification |

**Comparator script** (`ci/check-size-regression.sh`):

```bash
./ci/check-size-regression.sh <current-bytes> <baseline-file> <board>
```

- **Input:** current measured size (bytes), baseline JSON and exact board identity
- **Output:** human-readable baseline/current/delta line
- **Behavior:**
  - Warns (stderr) on any growth (delta > 0)
  - Exits 0 if delta ≤ 50 MiB
  - Exits 1 if delta > 50 MiB (advisory in the real-build caller)
  - Exits 2 on bad args / missing file / malformed JSON / board mismatch

### Updating the baseline

The [isolated rootfs measurement purpose](image-measurement.md) measures a
production rootfs without a private RAUC signer: production mode, the exact
approved public device root, original authenticated package inputs and every
current content gate remain required. It retains both real populated 4096 MiB
slot images after boot-payload injection, their clean headers, hashes and
available-byte/inode reserve receipts. Tar length remains the size quantity;
slot reserve is measured from the actual filesystems. A successful transport
or guest completion marker alone is insufficient: the independent offline
verifier must accept each board before its baseline is updated.

When intentional changes cause growth (e.g., adding a new package, enabling a feature):

1. **Measure the same quantity** as the caller: `du --apparent-size -sb` of the
   emitted normalized `.rootfs.tar`, not compressed transport bytes, slot size,
   extracted-tree size or the sum of dpkg `Installed-Size` fields.
2. **Update `ci/size-baseline.<board>.json`** in the SAME PR:
   - Set `bytes` to the new measured value
   - Record the artifact date, source commit, path and recomputed SHA-256
   - Synchronize only the measurement/provenance fields in `manifests/size-budget.json`
3. **Justify the growth** here and in the PR description with:
   - What changed (package, feature, config)
   - Why it was necessary
   - The measured delta and evidence. "Not attributed" is permitted only for an
     explicitly owner-accepted **reference refresh** when the historical
     artifact/lock needed for a file-level comparison is unavailable; cite the
     accepted decision (D481 for this refresh). It is never justification for
     relaxing an absolute ceiling, slot reserve or relative-growth gate.
4. Run the comparator before and after. A matching refreshed baseline returns 0
   with no growth warning; it does not waive absolute-size or slot-reserve gates.

### 2026-12-11 ROCK 5B+ production rootfs measurement [EXISTS]

The isolated production build and independent offline verifier accepted
`images/rock-5b-plus/20261211T082913Z.rootfs.tar`, built from
`ffb532ec1396b3dbc2c278060056eba2097aaae5` with kernel `7.2.0-ceralive9`
and `rauc`/`rauc-service` `1.15.2-2+ceralive.1`. The tar measured
**2,173,245,440 B** by `du --apparent-size -sb`; its recomputed SHA-256,
`9255ac73a53834d3bcf48a9ad7b62115e5fedcd81c876638acc56737918d7219`,
matched the artifact sidecar. This was a rootfs measurement, not a signed
candidate, release, or hardware qualification.

The 3,500,000,000 B content gate passed. Each populated slot passed the
read-only filesystem check and had 1,905,577,984 `bavail` bytes and 242,855 free
inodes, above the required 536,870,912 bytes and 26,215 free inodes per slot.
The tar contained no cached APT archives, and firmware closure reported zero
missing references.

The comparator passed against the previous October ROCK reference and against
the refreshed reference, with zero delta after the refresh. Neither the growth
threshold nor the content and slot-reserve limits changed. Historical
`ceralive8` remains unmeasured for both boards, so this is not a before/after
savings measurement.

### 2026-12-11 Orange Pi 5+ production rootfs measurement [EXISTS]

The isolated production build and independent offline verifier accepted
`images/orange-pi-5-plus/20261211T103505Z.rootfs.tar`, built from
`ffb532ec1396b3dbc2c278060056eba2097aaae5` with kernel `7.2.0-ceralive9`
and `rauc`/`rauc-service` `1.15.2-2+ceralive.1`. The tar measured
**2,171,883,520 B** by `du --apparent-size -sb`; its recomputed SHA-256,
`e34d07ca49ea1bba29b4328dd0a8b4ce4dce491b6c0b03616db386b5a893a45d`,
matched the artifact sidecar. Build and verifier took 54.08 and 3.50 minutes,
respectively, excluding queue time. This was not a signed candidate, release,
or hardware qualification.

The 3,500,000,000 B content gate passed. Each populated slot passed the
read-only filesystem check and had 1,906,925,568 `bavail` bytes and 242,854 free
inodes, above the required 536,870,912 bytes and 26,215 free inodes per slot.
The tar contained no cached APT archives, and firmware closure reported zero
missing references. The comparator passed against the previous October Orange
Pi reference and against the refreshed reference, with zero delta after the
refresh.

The sorted firmware removal lists from the two build logs were identical:
`amdgpu`, `bnx2x`, `i915`, `intel/ipu`, `intel/vsc`, `mellanox`, `netronome`,
`nvidia`, `qcom`, `radeon`, `updates`, `xe`. Under the owner decision for
`ceralive9`, removing `nvidia` passes: neither board had a module reference to
NVIDIA firmware or a `nouveau.ko` module. Neither the growth threshold nor the
content and slot-reserve limits changed.

### 2026-10-20 override-free candidate refresh [EXISTS]

Both candidates were built from `904e3238c9c945bcd2309dcdd62dfb445bf9e94a`,
without first-party local overrides or debug mode, using production PARTLABELs
and a non-production RAUC signer. The rootfs tar files were remeasured directly;
their recomputed SHA-256 values matched adjacent `.rootfs.tar.sha256` sidecars.
Paths below are relative to each candidate checkout, not prerequisites for CI.

| Board / OS candidate | Rootfs artifact | Apparent bytes | Previous baseline bytes | Growth bytes |
|---|---|---:|---:|---:|
| Orange Pi 5+ / 2026.10.95 | `images/orange-pi-5-plus/20261020T052027Z.rootfs.tar` | 2,813,675,520 | 2,729,502,720 | 84,172,800 |
| Rock 5B+ / 2026.10.96 | `images/rock-5b-plus/20261020T070345Z.rootfs.tar` | 2,815,037,440 | 2,730,854,400 | 84,183,040 |

- Orange artifact SHA-256: `7cceeae19dd33db74f53c2868731b7aa75e97c6e5ffab3c45272db8fc3a20467`.
- Rock artifact SHA-256: `b1151d7a429025b548a1d6cc545d6e316792052d8676cde76eb1c03b187ee245`.
- Previous references at `d49f75c3335075282f88920f78a9dabf7acf7ecf`:
  Orange `20260926T212336Z.rootfs.tar`, SHA-256
  `d0af8d19eb8dd074bad2a7c5e3921acc161deae2a979d3a9ebbc68e8daf798f1`;
  Rock `20260926T224052Z.rootfs.tar`, SHA-256
  `f9af2b4e32d4872b80bf8519d38911b58d4efb90d8373847ae0dd1ebe6c16e95`.
  These recorded baselines used an unreleased CeraUI local override. Their tars
  and package locks were not recovered, so historical installed-byte comparisons
  cannot be made from the available evidence.

**What changed, and what is not attributed:** the manifest diff
`d49f75c3..904e3238` adds `gpgv` to `manifests/packages/shared.list` for the
update selector, and `manifests/first-party-deb-versions.txt` advances CeraUI
2026.9.3 → 2026.9.5 (released unified update orchestrator), cerastream
2026.9.6 → 2026.9.8 and APT credentials 1.0.0 → 1.0.1. Neither
`manifests/rauc-deb-versions.txt` nor `manifests/families/rk3588.yaml` changes
over that interval: RAUC 1.15.2 source inputs and kernel 7.2 were already declared
at the old baseline. Curl was already in the package list. Do not label their
presence, or the capability file, as a measured new cost. The interval also adds
`CONFIG_IPV6_MULTIPLE_TABLES=y` to `manifests/kernel/rk3588-edge.fragment` and
`manifests/kernel/required-symbols.list`; its size effect is negligible, not a
measured attribution of the growth below.

The adjacent `20261020T052027Z.packages.lock.json` and
`20261020T070345Z.packages.lock.json` record CeraUI
`2026.9.5-20261020T030724.23ee67a`, RAUC/rauc-service `1.15.2-1+ceralive.1`,
curl `8.14.1-2+deb13u7`, gpgv `2.4.7-21+deb13u1+b5` and source-built kernel
`7.2.0-ceralive1`. Both tars' `var/lib/dpkg/status` record `Installed-Size`
values of 169,550 / 641 / 62 / 503 / 620 / 101,680 KiB respectively. Those are
inventory metadata, not surviving rootfs byte deltas, and are not summed here.
The measured growth remains **not attributed** to individual contents.

**Justification:** replace the unreleased/local-override reference with the
measured override-free candidate selecting the released update stack, while
retaining this explicit accounting gap. This is a reference refresh, not a
claim that the growth is optimized or fully explained. Both artifacts remain
below 3,500,000,000 B; the absolute ceiling and populated-slot reserve are
unchanged. Before refresh, both comparator runs returned 1 above 50 MiB; against
these refreshed references, both return 0 with delta 0 and no growth warning.

### Integration with CI

The comparator is wired into CI jobs after `measure-size.sh` runs:

```bash
# After building the image and measuring its size:
./lib/measure-size.sh <board> <rootfs-artifact>  # emits measured=<N> bytes
./ci/check-size-regression.sh <measured-bytes> ci/size-baseline.<board>.json <board>
```

The absolute per-board ceiling must pass before assembly. Relative growth over
50 MiB is reported for review by the real-build caller; malformed or cross-board
baseline data is fatal. Neither comparison substitutes for the populated-slot
`bavail` and inode-reserve checks.

---

## 5. CeraUI TLS front — `nginx-light` + `openssl` (Task 15)

### What changed

`manifests/packages/shared.list` gains two packages so the device can serve the
CeraUI control plane over HTTPS on 443 (SC3):

- `nginx-light` — terminates TLS on 443 and reverse-proxies to the CeraUI backend
  on `127.0.0.1:80` (WebSocket-upgrade aware). Port 80 is left to the backend; no
  redirect. `nginx-light` is the **smallest** nginx flavour that still carries the
  `http_proxy` + `http_ssl` modules — `nginx-full`/`nginx-extras` add mail, stream,
  and a large extra-module set we do not use.
- `openssl` — the CLI used by `ceralive-tls-firstboot` to mint the per-device
  self-signed cert. On Debian it is `Priority: important` (almost always already
  present); pinned explicitly so cert generation never relies on a transitive pull.

### Size impact *(estimate)*

Figures from bookworm `arm64` `Installed-Size` metadata (not a wet build on this
host — upper-bound guidance, consistent with §1–§4).

| Package | Approx installed size | Notes |
|---|---|---|
| `nginx-light` | ~1.3 MB | binary + light module set |
| `nginx-common` (dep) | ~0.7 MB | shared config/init; pulled by nginx-light |
| `libnginx-mod-*` (deps) | ~0.5 MB | http modules nginx-light links |
| `openssl` | ~1.5 MB | usually already present (Priority: important) → often **0** net |

**Net expected delta: ~+3–4 MB** (≈ +2.5 MB if `openssl` is already in the base).
This is comfortably inside both the **1.5 GB absolute gate** and the **+50 MB
relative regression gate** (§4). The self-signed cert + key live on `/data`
(runtime artifact, not in the rootfs slot), so they add **nothing** to the image.

### Re-evaluation / baseline note

When the first full build measures the realised rootfs size, bump
`ci/size-baseline.json` by the observed delta in the same PR (per §4 procedure)
and note "Added nginx TLS front: +~N MB" in the description. Until a wet build runs
this is a paper estimate; the absolute gate remains the hard backstop.

---

## 6. SRT ingest gateway — served by MediaMTX (Todo 14 B2, no extra package)

### What changed

The LAN SRT ingest leg is served by MediaMTX's built-in SRT server, on the same
single MediaMTX process as the RTMP leg (`ceralive-rtmp-gateway.service`, Todo 14):
`srt: yes` + `srtAddress: :4001` in `mediamtx.yml` open the SRT listener on `:4001`,
and cerastream pulls the SRT read stream on loopback
(`srt://127.0.0.1:4001?streamid=read:publish/live`). No separate SRT gateway process
and no separate apt package are involved.

- The former `srt-tools` package (which shipped `/usr/bin/srt-live-transmit` for the
  now-retired standalone SRT gateway) is **removed from
  `manifests/packages/shared.list`** — nothing else in the image references it.

### Size impact *(estimate)*

The SRT leg now adds **0 bytes** beyond what Todo 14 already counts: it rides the same
pinned MediaMTX binary (recorded in `manifests/size-budget.json` /
`/usr/local/bin/mediamtx`). Removing `srt-tools` reclaims the space it previously
occupied.

| Package | Approx installed size | Direction |
|---|---|---|
| `srt-tools` | ~3.05 MB (3122 KiB) | **REMOVED** (reclaimed) |
| `libsrt1.5-gnutls` (was a `srt-tools` dep) | ~0.85 MB (875 KiB) | **REMOVED** (no longer pulled) |

**Net expected delta: ~−3.9 MB** vs the previous topology before the first-party SRT
runtime is added. The release image instead installs `libsrt1.5-ceralive` from the
CeraLive apt repository; it replaces both Debian TLS flavors and is accounted with
the App-layer first-party artifacts, not the shared runtime manifest.

### Re-evaluation / baseline note

When the first full build measures the realised rootfs size, fold this reclaim
together with §5 (nginx) and Todo 14 (MediaMTX, fetched to `/usr/local/bin`) when
bumping `ci/size-baseline.json`, and note "Removed srt-tools; MediaMTX now serves
SRT: −~4 MB" in the description. Until a wet build runs this is a paper estimate; the
absolute gate remains the hard backstop.

## 7. LAN-ingest ingress firewall — `nftables` (Todo 14/15 INGRESS BOUNDARY)

### What changed

`manifests/packages/shared.list` gains one package so the device can load the LAN
ingest ingress firewall (`ceralive-ingest-firewall.service`): the ruleset
`/etc/ceralive/ingest-firewall.nft` DROPs inbound `:1935` (RTMP) + `:4001` (SRT) —
both served by the single MediaMTX gateway (Todo 14 B2) — on the WAN/modem/WWAN/ppp
uplink classes so the UNAUTHENTICATED v1 ingest gateway is reachable from LAN/hotspot
ONLY (see `docs/DEFERRED.md` items 7 & 8).

- `nftables` — ships `/usr/sbin/nft` (the ruleset loader). The oneshot unit runs
  `nft -f /etc/ceralive/ingest-firewall.nft` at boot into a dedicated
  `inet ceralive_ingest_fw` table (policy-accept chain; only the two ingest ports on
  the WAN classes are dropped — no default-deny, so no other service is affected).

### Size impact *(estimate)*

Figures from bookworm `arm64` `Installed-Size` metadata (not a wet build on this host
— upper-bound guidance, consistent with §1–§6).

| Package | Approx installed size | Notes |
|---|---|---|
| `nftables` | ~0.9 MB (the `nft` binary) | the ruleset loader |
| `libnftnl11` / `libmnl0` (deps) | ~0.4 MB | netlink helpers |
| `libnftables1` (dep) | **0 net** | already present in the base layer (pulled by NetworkManager — confirmed in the built app tree `libnftables.so.1`) |

**Net expected delta: ~+1.3 MB** (`nft` + libnftnl/libmnl; `libnftables1` already
present). Comfortably inside both the **1.5 GB absolute gate** and the **+50 MB
relative regression gate** (§4). The firewall holds no state and writes nothing to the
rootfs beyond the ruleset + unit + apt payload.

### Re-evaluation / baseline note

Fold this delta together with §5 (nginx), §6 (srt-tools reclaim) and Todo 14 (MediaMTX)
when bumping `ci/size-baseline.json`, and note "Added nftables LAN-ingest firewall:
+~1.3 MB" in the description. Until a wet build runs this is a paper estimate; the
absolute gate remains the hard backstop.

---

## 8. First REAL measurement — the wet build (2026-08-02)

Every "*(estimate)*" above was a paper figure. This section records the first
committed measurement from actual wet vendor-BSP production builds, and it
supersedes those estimates as the reference for the absolute and relative gates.

### What was measured

Both RK3588 boards, built from `01975f6` on the **production path** — vendor BSP
kernel, no `--variant`, no `CERALIVE_BENCH_LABELS` — then measured with
`lib/measure-size.sh` against the emitted normalized `rootfs.tar`:

| board | measured (bytes) | vs the 1.5 GB ceiling |
|---|---:|---:|
| `rock-5b-plus` | 1,569,914,880 | **+69,914,880 over** |
| `orange-pi-5-plus` | 1,576,458,240 | **+76,458,240 over** |

The two boards differ by exactly 6,543,360 B, which is board-specific U-Boot and
firmware payload — the OS content is otherwise identical.

### The ceiling stays at 1.5 GB

`rootfs_bytes_max` is deliberately **NOT** raised to match. Raising it would
launder a real overage into a passing gate. The recorded `measured` value in
`manifests/size-budget.json` is the honest number; closing the ~70 MB gap is
package/file-level slimming work tracked separately.

At the time of this measurement nothing in `orchestrate.sh` invoked
`measure-size.sh`, so a real build did not fail on it. The only live caller was
the `v2-ci.yml` size job, which measures a synthetic 4 KB tree — which is exactly
how a 65-76 MB overage shipped while the docs claimed the gate ran after every
build. Wiring it in was held back deliberately: turning it on that day would have
failed every RK3588 build. §9 (the Mesa prune) removed that blocker and §10
records the wiring.

### Where the bytes are (rock-5b-plus, summed from `tar -tvf` by path prefix)

| prefix | bytes |
|---|---:|
| `/usr` | 1,380,532,159 |
| `/boot` | 156,107,754 |
| `/var` | 17,558,206 |
| `/etc` | 1,652,044 |
| everything else | 5,490 |

Measure shipped bytes this way — **never** dpkg `Installed-Size`, which is
unreliable here: `adwaita-icon-theme` reports ~20 MB to dpkg and ships **0 bytes**,
because the app layer already deletes `/usr/share/icons`.

### Growth since the previous (uncommitted) 2026-07-31 measurement

`rock-5b-plus` went 1,565,081,600 → 1,569,914,880, i.e. **+4,833,280 B**, and
`orange-pi-5-plus` moved by the same amount. That entire drift is one package:
`bluez` + `libbluetooth3` ship 4,829,217 B of files, added to `shared.list` in
PR #90. No other size-relevant change landed in between.

### Full methodology and the live-board delta attribution

The complete write-up — build environment, both artifact SHA-256s, the
`du`-vs-`du` comparison against a real board, and the category breakdown
explaining why a dev board's rootfs reads 3.77 GB when the image is 1.57 GB —
is in `.omo/evidence/device-platform-wave4/task-31-measurement.md` (workspace
evidence tree, outside this repo).

---

## 9. Mesa software-GL prune — the 157.6 MB the device cannot execute (2026-08-02)

The single largest item in §8's composition is not multimedia. It is LLVM.

### The dependency chain, and why `apt remove` is not the lever

`gstreamer1.0-plugins-bad` hard-`Depends:` its way to `libgl1-mesa-dri`, whose
Gallium software rasterizer links LLVM's JIT — and LLVM in turn links the Z3 SMT
solver.

**These baselines were re-measured against trixie (todo 10), and the shape
changed enough to break the previous globs.** Trixie ships Mesa 25.0.7 and
LLVM 19, where bookworm shipped Mesa 22.3 and LLVM 15. Measured on a real
`debian:trixie-slim` **arm64** container with the packages installed:

| file | package | bytes |
|---|---|---:|
| `/usr/lib/aarch64-linux-gnu/libLLVM.so.19.1` | `libllvm19` | 123,242,120 |
| `/usr/lib/aarch64-linux-gnu/libgallium-25.0.7-2+deb13u1.so` | `mesa-libgallium` | 35,012,296 |
| `/usr/lib/aarch64-linux-gnu/libz3.so.4` | `libz3-4` | 26,875,248 |
| `/usr/lib/aarch64-linux-gnu/dri/libdril_dri.so` (+ 55 symlinks) | `libgl1-mesa-dri` | 133,304 |
| **total** | | **185,262,968** |

For comparison, the bookworm ledger this replaces was `libLLVM-15.so.1`
(111,631,520) + `libz3.so.4` (22,090,928) + `dri/*_dri.so` (23,915,168) =
**157,637,616**.

### Two structural changes, and why the old globs silently missed them

1. **The Gallium megadriver LEFT `libgl1-mesa-dri`.** It now ships in a
   separate package, `mesa-libgallium`, as `libgallium-<version>.so` at the
   library root — a path **no previous glob matched**. What remains under
   `dri/` is 55 symlinks plus a 133 KB `libdril_dri.so` loader shim, so the
   `dri/*_dri.so` glob still matches but now recovers almost nothing.
2. **`libLLVM-15.so*` matched zero files.** Trixie's `libllvm19` ships the real
   object as `libLLVM.so.19.1`; `libLLVM-19.so` is only a 15-byte symlink. The
   version-pinned glob missed the entire 123 MB.

Left unfixed, the prune would have recovered **~27 MB instead of ~185 MB**,
leaving ~158 MB of unreachable payload in the image — enough to push both RK3588
boards (1,412,259,840 B and 1,418,792,960 B) straight through the 1.5 GB `[6c/9]`
size gate, which is exactly the failure mode §10 records from the last time this
prune was absent.

**The replacement globs are version-wildcarded on purpose.**
`libLLVM*.so*` and `libgallium-*.so` are not pinned to 19 / 25.0.7, because
pinning is what broke them: `libgallium`'s filename embeds the **full Debian
revision** (`25.0.7-2+deb13u1`), so any Mesa point release renames the file and a
pinned name would stop matching on a routine security update — silently, with the
build still green.

`apt remove libgl1-mesa-dri` cascades into the plugin set cerastream needs, so
the lever is file-level `RemoveFiles=` in the runtime layer — the same technique
as the §2 locale strip. The packages stay installed and their dpkg metadata stays
intact; only the payload files go.

**On bookworm the DRI directory held ONE file, hardlinked 43 ways** — `swrast_dri.so`,
`rockchip_dri.so`, `panfrost_dri.so` and 40 more were all the same inode, so
removing "just the software rasterizer" recovered zero bytes and the glob had to
cover the whole `*_dri.so` set. **On trixie that is no longer where the bytes
are**: the 56 `dri/` entries are 55 real symlinks pointing at one 133 KB shim,
and the mass moved to `libgallium-*.so`. The `*_dri.so` glob is retained (it is
still correct, and still deliberately not a bare `dri/*` — see below), but it is
no longer the lever that matters.

### Why these files are unreachable on this device

Four independent checks, all run against a real built rootfs and a real board.

> **Scope, added at the trixie/mainline migration:** check 1 below is
> VENDOR-TRACK ONLY. The mainline `edge` variant drops `libmali` from its
> `firmware_packages` (it is ABI-bound to Rockchip's out-of-tree module and would
> otherwise capture the EGL/GLES/GBM sonames image-wide for a driver the mainline
> kernel cannot serve), so on that track Mesa IS reachable and
> `dri/panthor_dri.so` is a real driver for a real GPU. **The prune stays on both
> tracks anyway**, because checks 2-4 are unaffected: no base-image component
> instantiates a GL element on either kernel track. The only component that wants
> GL is the optional, inert-by-default Cog kiosk add-on, and it carries its own
> copy of these four globs inside its own `.raw` — so the base image is
> byte-unchanged and this ledger's 185.3 MB stands. Un-pruning on the mainline
> path instead was measured and rejected: it would put the `edge` image near
> 1.62 GB against the 1.5 GB `[6c/9]` ceiling. Detail:
> [`cog-display-addon.md`](cog-display-addon.md) §5.

1. **Mali wins the loader path.** `libmali-valhall-g610-g24p0-wayland-gbm` ships
   `/etc/ld.so.conf.d/00-aarch64-mali.conf` (`/usr/lib/aarch64-linux-gnu/mali`).
   The `00-` prefix sorts before `aarch64-linux-gnu.conf`, so `ldconfig` records
   the Mali entry FIRST and `ld.so` takes it. On the board:

   ```
   libEGL.so.1    => /usr/lib/aarch64-linux-gnu/mali/libEGL.so.1
   libEGL.so.1    => /lib/aarch64-linux-gnu/libEGL.so.1
   libGLESv2.so.2 => /usr/lib/aarch64-linux-gnu/mali/libGLESv2.so.2
   libgbm.so.1    => /usr/lib/aarch64-linux-gnu/mali/libgbm.so.1
   ```

   Mesa's `libEGL_mesa` and `libgbm` — the two libraries that `dlopen` a DRI
   driver — are therefore never reached.
2. **The one un-overridden entry point needs an X server.** `libGL.so.1` has no
   Mali counterpart and still resolves to Mesa, but its DRI load happens inside
   `libGLX_mesa` at GLX context creation. The image ships no X server and no
   Xwayland, so there is no display for it to open. The kiosk stack
   (`kiosk-display.md`) is documented-but-unimplemented and, when it lands, is
   specced on cage/Wayland over **Mali** EGL/GBM — not Mesa.
3. **The DT_NEEDED graph is closed — with one NEW hop on trixie.** Re-scanned
   with `objdump -p` over every installed ELF in a real trixie arm64 container:

   ```
   dri/libdril_dri.so, gbm/dri_gbm.so  ->  libgallium-25.0.7-2+deb13u1.so
   libgallium-25.0.7-2+deb13u1.so      ->  libLLVM.so.19.1
   libLLVM.so.19.1                     ->  libz3.so.4
   ```

   `libgallium-*.so` is needed only by the two Mesa loader shims, `libLLVM` only
   by `libgallium`, and `libz3` only by `libLLVM` — nothing else DT_NEEDEDs any
   of the three. The chain is still closed end to end; bookworm's version was the
   same graph minus the `libgallium` node (there, the DRI megadriver linked
   `libLLVM-15.so.1` directly).
4. **Nothing GL-shaped runs.** cerastream's element vocabulary contains no
   `glimagesink` / `glupload` / `kmssink` / `waylandsink`; its WebRTC preview tier
   is `webrtcbin` + `nicesrc`, neither of which links `libgstgl`. The only shipped
   plugin that does is `libgstnvcodec.so` (NVIDIA, inert on RK3588), and
   `libgstopengl.so` is not installed at all.

### The glob is `dri/*_dri.so`, never `dri/*`

`libva` resolves VA-API drivers as `<name>_drv_video.so` out of that same
directory. A bare `dri/*` would delete a future hardware video driver — exactly
the `intel-media-va-driver-non-free` the x86 family notes in
`x86_64.delta.list`. The `aarch64-linux-gnu` path prefix additionally makes the
whole entry a no-op on non-arm64 families. Both properties are pinned by
`package-contract.bats` §28.

### Measured result

| board | before | after | delta |
|---|---:|---:|---:|
| `rock-5b-plus` | 1,569,914,880 | **1,412,259,840** | −157,655,040 |
| `orange-pi-5-plus` | 1,576,458,240 | **1,418,792,960** | −157,665,280 |

Both boards now pass the 1.5 GB gate — `rock-5b-plus` with 87,740,160 B of
headroom, `orange-pi-5-plus` with 81,207,040 B. The two deltas differ by 10,240 B,
which is one tar block; each is within ~28 KB of the 157,637,616 B file-content
total, the rest being the 46 tar headers that went with the files. An independent
third measurement agrees: on a real board, `df` on the rootfs dropped
157,634,560 B when exactly these paths were deleted.

**The ceiling is still 1,500,000,000.** It was not moved in either direction —
not raised while the image was over, and not lowered now that it is under.

### Board proof

Behaviour was verified on a Rock 5B+ booted from the bench microSD by removing
exactly these paths from the live rootfs, rebooting, and re-running the same
measurements. Every observable is unchanged: the board boots, CeraUI answers on
both :80 and :443, a stream starts and stops cleanly with the same bonded-link
count and the same uplink byte volume, the GStreamer registry still reports
264 plugins / 1548 features, and no process on the board maps `libLLVM`,
`libz3`, a DRI driver, or any GL/EGL/GBM library — during a **live stream**, not
just at idle. Full transcript:
`.omo/evidence/device-platform-wave4/task-31-slim-attempt1.md`.

---

## 10. The gate is now wired into the build — `[6c/9]` (2026-08-04)

§8 recorded the real defect behind the whole overage: the budget was documented as
blocking, and **nothing enforced it on a real artifact**. `orchestrate.sh` had no
measurement stage, and the sole live caller was `v2-ci.yml`'s "rootfs size gate
(blocking)" job, which measures a synthetic 4 KB tree. A CI job that can only ever
measure 4 KB cannot fail on a 1.57 GB image.

§9 removed the reason to keep it unwired. With both RK3588 boards under the ceiling
with real headroom (87.7 MB / 81.2 MB), the orchestrator now runs the gate on every
real build:

```
[6/9]  emitting normalized artifact images/<board>/<ts>.rootfs.tar
[6b/9] verifying boot artifacts in <artifact>          (arm64 boot-BSP builds)
[6c/9] enforcing the rootfs size budget for <artifact> ← this
[7/9]  verifying parity vs v2 package manifests
[8/9]  Stage-4 disk assembly → <ts>.raw   +  Stage-4 RAUC bundle → <ts>.raucb
```

Position is the contract. Measuring before `[6/9]` has nothing to measure;
measuring after `[8/9]` would already have cut a flashable `.raw` and a signed
`.raucb` from an over-budget image. Sitting between emit and parity, an overage
fails the build with **no disk artifact produced at all**.

| Property | Behaviour | Why |
|---|---|---|
| `DRY_RUN=1` | never reached | the orchestrator `exit 0`s at `[5/9]`; a plan-only run ships no rootfs |
| `INSTALL_BOOT_BSP=0` | skipped, with a `log_warn` naming the reason | a kernel-less parity rootfs is not the shipped image, so measuring it is a vacuous pass — but the skip is loud, never silent |
| architecture | **not** gated | every shipped board carries a non-null `rootfs_bytes_max`, including `x86-minipc`; gating on arm64 would exempt the one board whose size has never been measured |
| over budget | `die` → build aborts | the budget check itself is not reimplemented — `measure-size.sh` is invoked and its exit status propagates, so there is exactly one implementation of the rule |
| non-shipping kernel variant | measured and **reported**, not aborted | the ceiling governs a *shippable* artifact; when `ci/check-release-variant.sh` refuses the resolved `KERNEL_VARIANT` the number is still printed but the abort is withheld. The test is that guard's PROPERTY (fragments turning on a `forbidden-symbols.list` symbol), never a variant name, so a future debug variant is covered and a rename gains nothing. **Fails closed**: an unset guard path or variant enforces the budget |

The non-shipping exemption is not slack anybody wanted. The first real
`--variant edge-test` build (2026-08-10, `rock-5b-plus`) measured
**1,665,290,240 B** — production `edge` on the same commit was **1,435,555,840 B**,
so KASAN + lockdep + the debug package delta cost ~219 MiB and no amount of slimming
brings a fault-injection kernel under a ceiling written for the shipped image.
Aborting there would have blocked the Wave-8 negative-path QA campaign in order to
protect a fleet that `ci/check-release-variant.sh` already bars the artifact from.
It is strictly narrower than the `CERALIVE_DEBUG_IMAGE=1` exemption on the RELATIVE
baseline (§4): a debug image on a *releasable* kernel track is still held to the
absolute ceiling.

The existing `v2-ci.yml` synthetic-fixture job is **retained unchanged**. It is a
fast, hardware-free proof that the gate's own pass and fail legs work at all
(including a sparse 2 GiB negative leg); `[6c/9]` is the second, complementary
check that the gate meets a real artifact. Neither replaces the other.

Guards: `mkosi-image-contract.bats` §10 — the shipped `[6c/9]` block is extracted from
`orchestrate.sh` and executed against synthetic KB-sized trees, proving the pass
leg, the abort leg, the loud `INSTALL_BOOT_BSP=0` skip (with a spy proving
`measure-size.sh` is not invoked), the stage ordering, DRY_RUN unreachability, and
that no board's ceiling has been raised above 1,500,000,000.

---

## 11. The RELATIVE gate now runs against the REAL baseline too (todo 31)

§10 wired the **absolute** ceiling into the build and left the **relative** one
where it was. That was half a fix, and the leftover half had exactly the defect
§10 describes: `check-size-regression.sh` was reachable only from the same
`v2-ci.yml` job, fed the same synthetic 4 KB tree, and therefore compared 4096
bytes against a ~1.4 GB baseline — it could only ever report an enormous shrink.
`ci/size-baseline.json` was, in practice, data no real build ever read.

### What changed

- `orchestrate.sh` gained `compare_size_against_baseline()`, invoked from
  `[6c/9]` immediately **after** the absolute gate passes, against the same
  emitted tar.
- Baselines are now resolved **per board** as `ci/size-baseline.<board>.json`.
  `ci/size-baseline.json` is retained as a **symlink** to the `rock-5b-plus`
  file so the existing `v2-ci.yml` step keeps working with no duplication and no
  second copy of the number to drift.
- `check-size-regression.sh` takes an optional third argument, the expected
  board, and exits 2 if the baseline's own `board` field disagrees. Baselines
  differ between boards by tens of MB, so an unchecked file argument produces a
  confident and meaningless delta.

### Exit policy (deliberately not the same as the absolute gate's)

| Comparator exit | `[6c/9]` behaviour | Why |
|---|---|---|
| 0 | `log_success` | within threshold |
| 1 (growth beyond threshold) | loud `log_warn` | the **blocking** size rule is the absolute ceiling in `size-budget.json`; an intentional feature addition must not fail a build that is still comfortably under it. This matches what `v2-ci.yml` already does with exit 1. |
| 2 (missing/malformed/**wrong board**) | `die` | a repository misconfiguration, not a size event |
| no baseline for this board | `log_warn`, pass | the same newly-added-board allowance `measure-size.sh` makes for a null ceiling. There is deliberately **no** un-suffixed fallback: `size-baseline.json` is `rock-5b-plus`'s file, so a fallback would hand it to every board that lacks one. |

Guards: `mkosi-image-contract.bats` §10 gains five cases — the `[6c/9]` block actually calls
the comparison and calls it *after* the absolute gate; every shipped RK3588 board
carries a real per-board baseline with full provenance (`artifact`,
`artifact_sha256`, `commit`, ISO `recorded_at`) that is under its own ceiling and
is not a placeholder; `size-budget.json`'s `measured*` fields agree byte-for-byte
with the baseline file; the comparator refuses a cross-board baseline; and the
shipped function skips a missing baseline but dies on a mismatched one.

### Console-font readability was never real — `fonts-terminus` removed

Auditing `shared.list` against the built rootfs (and then against a live board)
turned up an annotation that does not survive contact with the package.
`fonts-terminus` was carried as *"large bitmap fonts (ter-v32n etc.) readable at
4K on fbcon"*. On bookworm it ships **exactly one file**, a TrueType face
(`/usr/share/fonts/truetype/terminus/TerminusTTF-4.46.0.ttf`, 440,944 B), and no
console PSF font at all — the PSF set lives in `xfonts-terminus` /
`console-setup`, neither of which is installed. So:

```
# built rootfs:              /usr/share/consolefonts/  -> 0 entries
# live Orange Pi 5+:         ls /usr/share/consolefonts/ -> No such file or directory
# live Orange Pi 5+:         dpkg -L fonts-terminus      -> only the .ttf
# live Orange Pi 5+:         systemctl status ceralive-console-font.service
#                              Active: active (exited) ... status=0/SUCCESS
```

`ceralive-console-font.service` runs
`setfont …Lat15-TerminusBold32x16.psf.gz || setfont …Uni3-TerminusBold32x16.psf.gz || true`,
and the trailing `|| true` turns both misses into a clean success. The unit has
therefore reported SUCCESS while doing nothing, on every boot of every image.

`fonts-terminus` is removed (a TTF has no fbcon consumer and the production image
ships no X/Wayland; `fonts-dejavu-core` remains as the font any future GUI/kiosk
payload would resolve). **`kbd` is KEPT** — `systemd-vconsole-setup` shells out to
its `setfont`/`loadkeys`, which is independent of the dead path above.

This is a correctness fix, not a size lever: the recovered payload is ~441 KB.
**Restoring genuine HDMI console readability is a separate, still-open decision** —
it requires shipping a real PSF provider (which *adds* bytes) or retiring the unit.
Do not read this removal as having fixed the feature.

## 12. The debug variant costs 58.11 MiB — measured, and it does NOT move the baseline (todo 32)

`CERALIVE_DEBUG_IMAGE=1` now selects a package set as well as an access posture:
the orchestrator appends `manifests/packages/development.delta.list` to
`$SHARED_PACKAGES`. Both variants were built wet for `rock-5b-plus` on the same
tree, same day, same BSP pins:

| Variant | rootfs tar bytes | installed packages | sha256 |
|---|---|---|---|
| production (`CERALIVE_DEBUG_IMAGE` unset) | 1,416,232,960 | 553 | `63a7c0ff…8e8341` |
| debug (`=1`) | 1,477,160,960 | 595 | `862415a5…a650e3` |
| **delta** | **+60,928,000 (+58.11 MiB)** | **+42** | |

42 packages added — the 18 named in the delta plus 24 transitive dependencies
(`python3.11`/`-minimal`, `libpython3.11-stdlib`, `libpcap0.8`, `libpci3`,
`pci.ids`, `libasound2-plugins`, `pulseaudio-utils`, `libiperf0`, …) — and **zero
removed**: `comm -23 prod debug` is empty, which is the property that makes
"debug == production + exactly this delta" a fact rather than a claim.

Exactly two systemd units differ, and both are accounted for: `ssh.service` (the
seam's documented behaviour) and `vnstat.service` (Debian's preset for the
`vnstat` package — kept, because a traffic accumulator collects nothing without
its daemon). `pulseaudio` adds **no** system unit; bookworm ships only user units
and this appliance has no user session, so it never autostarts and never contends
with `alsasrc` for the capture device.

### Both gates, and why only one of them runs for a debug build

- **The absolute ceiling runs for BOTH variants.** The debug image measured
  1,477,160,960 B against the 1,500,000,000 B ceiling — it passes, with
  **22,839,040 B (21.78 MiB) of headroom**. That is tight on purpose being
  recorded here: the delta is not free to grow without re-measuring, and the
  answer to a future overflow is to shrink the delta, never to raise
  `rootfs_bytes_max`.
- **The relative baseline comparison is SKIPPED for a debug build.** §4/§11's
  comparator warns past 50 MB of growth, and a debug image clears that threshold
  *by construction*. The first debug build duly emitted
  `size baseline: … GREW beyond the regression threshold … justify the growth and
  update the baseline in the same PR` — advice that is actively harmful here,
  because the committed `ci/size-baseline.<board>.json` is a PRODUCTION artifact.
  Updating it from a debug build would record a number no production image can
  reproduce and desync it from `size-budget.json`, which §11's own agreement test
  fails on. `compare_size_against_baseline` therefore returns early under the
  flag with a log line saying so.

The committed production baselines are UNCHANGED by this work. The production
build above (1,416,232,960 B) is +1,044,480 B against the recorded 1,415,188,480 B
— ordinary upstream Debian churn, inside the comparator's threshold, and not a
reason to re-record.

Guards: `package-contract.bats` §30 — 16 tests, including the skip being scoped to the
relative check only (the absolute stage must not grow a debug branch).

## 13. Wave-3 payload trim — DTBs, firmware and `librockchip-mpp-dev` (todos 14-17)

Three reductions land together. All figures below are MEASURED from real
artifacts — the built rootfs trees of a real `rock-5b-plus --variant edge` build
and the SHA-256-verified pinned `.deb`s — not estimated. The full itemized
ledger, including the per-family firmware inventory, is regenerated at
`test-results/pipeline-restructure-kernel-backports/wave3/size-ledger.md`.

### The DTB trim is the whole story: 34,432,922 B per rootfs

| Location | Before | After | Saved |
|---|---:|---:|---:|
| `/usr/lib/linux-image-<REL>/rockchip` (kernel-package payload) | 17,323,291 | 106,830 | 17,216,461 |
| `/boot/dtb/rockchip` | 17,323,291 | 106,830 | 17,216,461 |
| **per rootfs** | 34,646,582 | 213,660 | **34,432,922** |

228 device trees before, one after — the board's own, at 106,830 B. Both
locations matter: the package-payload directory stays in the rootfs after
installation, so trimming only the `/boot` copy would have halved the saving and
left the full set shipping regardless. Because the kernel rides inside a RAUC
slot, a factory `.raw` carries this twice (68,865,844 B across A and B).

### The firmware prune saves ZERO bytes today, and that is the point

`armbian-firmware` is already the trimmed Armbian variant, and the families this
wave added as candidates — `microchip/`, `nvidia/`, `tegra/`, `renesas/` and the
top-level `r8a779x_usb3_rom.mem` — are all ABSENT from the real built rootfs, as
are the six that were already on the list. The prune is therefore a forward
guard rather than a reduction: if a future `armbian-firmware` re-spin starts
shipping one of them it is removed automatically, and only after a
`modinfo -F firmware` sweep of every installed module proves nothing can ask for
it. Do not "optimise" it away for saving nothing — the same re-spin risk is why
the BSP drift-guard exists.

And the gate is not decorative. Run against a REAL 928-module edge build, the
sweep KEEPS five of the eleven candidates because installed modules reference
them: `nvidia/` (519 references, all from `nouveau.ko` — a PCI driver that
survives the platform trim), `intel/` (btintel), `ath10k/`, `ath11k/` and
`ath12k/`. Four of those five were on the PRE-EXISTING candidate list, so the old
unconditional `rm -rf` was already deleting referenced families and was only
accidentally harmless. Full inventory:
`test-results/pipeline-restructure-kernel-backports/wave3/firmware-inventory.md`.

### `librockchip-mpp-dev`: 223,231 B, and a verdict rather than a guess

Extracted payload 223,231 B (`Installed-Size: 246` KiB): 25 headers, two
pkg-config files, four doc files, no ELF. Verdict `REMOVE`, with the reverse-
dependency and soname evidence, in
[`../manifests/packages/removed.md`](../manifests/packages/removed.md).

### Total, and what is deliberately NOT updated

34,656,153 B per rootfs (~33.1 MiB), ~66.1 MiB per factory `.raw`.

**`manifests/size-budget.json` `measured` and `ci/size-baseline.<board>.json` are
NOT edited by this wave.** `_measurement_note` defines `measured` as the real
`du --apparent-size -sb` of a WET vendor-BSP production build, and
`mkosi-image-contract.bats` fails when the two registries disagree. This wave
produced no wet build, so writing a computed figure there would substitute an
estimate for a measurement and quietly hollow out the contract those registries
exist to enforce. The next real production build re-measures both boards, and
the delta above is what it should show.

---

## 11. The vendor path was 164.9 MB over, and both causes were prunes that never reached (2026-08-13)

`./build rock-5b-plus` — the PRODUCTION vendor path — measured **1,664,911,360 B**
against the 1,500,000,000 B ceiling and was refused at `[6c/9]`, twice, on two
different commits, byte-identically. Neither cause was new content. Both were
existing, reviewed, documented prunes that silently did not reach the bytes they
were written to remove, and in both cases the build log read as if they had.

`rootfs_bytes_max` was not raised. The two fixes below took the same artifact to
well under the ceiling.

### Lever 1 — the prebuilt DTB payload: 91,117,943 B  **[HISTORICAL]**

> **Historical.** `prune_vendor_dtbs` and the prebuilt Armbian kernel/DTB package
> pair it trimmed are RETIRED with the vendor kernel track (preserved at the
> annotated tag `vendor-kernel-final`). The LESSON below is not historical and is
> still enforced on the source-built path by `install_kernel_source_dtbs`: prune
> BOTH installed locations, discover each directory rather than composing it from
> a release string, and verify before and after deleting.

The prebuilt BSP shipped the RK35xx device-tree set **twice**, and the two
packages disagreed about where:

| directory | shipped by | files | bytes | pruned before |
|---|---|---:|---:|---|
| `/boot/dtb-6.1.115-vendor-rk35xx/rockchip` | `linux-dtb-vendor-rk35xx` | 813 | 91,110,000-ish | yes |
| `/usr/lib/linux-image-6.1.115-vendor-rk35xx/rockchip` | `linux-image-vendor-rk35xx` | 813 | 91,117,943 | **no** |

`docs/agents/key-facts.md` has said "BOTH locations, not one" since the prune landed, and
`install_kernel_source_dtbs` does exactly that on the source-built path — it calls
`prune_dtb_dir` twice. `prune_vendor_dtbs` searched `${root}/boot` alone, so the
package payload was never touched. The log line
`vendor DTB payload: kept 1 device-tree file(s) … removed 810` is what hid it: it
is a true statement about the copy the function looked at.

Both directories are now discovered the same way — by locating the board's own
DTB, never by composing a release string — and both keep the verify-before-delete
and verify-after-delete discipline. `/boot` missing the board DTB stays FATAL (it
is an unbootable slot); a kernel package that ships no device trees of its own is
a legitimate shape and is logged, not fatal.

### Lever 2 — the firmware sweep had never once run: 331,729,593 B

`platform/mkosi.postinst` is a NON-chroot script, so `prune_irrelevant_rk3588_firmware`
resolves `modinfo` from the **builder image** — and `ci/Dockerfile` never installed
`kmod`. Every real build log carried:

```
[platform] WARNING: modinfo is unavailable — cannot prove a firmware family has no
consumer, so NOTHING is pruned
```

That fail-safe is correct and must stay: no proof, no deletion. What was missing
is the capability it depends on. §9's sibling claim in this file — "the firmware
prune saves ZERO bytes today, and that is the point" — was written from the
package's contents at an older `armbian-firmware` pin and never verified against a
built rootfs; at the current `26.8.1` pin it is simply false.

`kmod` is now in the builder image, asserted by `command -v modinfo` in the same
`RUN` block as the mkosi and pefile pin checks. Run for real against the emitted
`rock-5b-plus` vendor rootfs, the sweep's verdicts are:

| family | bytes | verdict | reason |
|---|---:|---|---|
| `qcom/` | 309,034,126 | PRUNE | no installed module references it |
| `ath12k/` | 16,290,021 | PRUNE | no `ath12k` module in the vendor kernel |
| `updates/` | 6,405,446 | PRUNE | every file has a base counterpart |
| `intel/` | 3,131,936 | KEEP | `intel/ibt-11-5.ddc` |
| `ath10k/` | 9,153,792 | KEEP | `ath10k/QCA6174/hw2.1/board-2.bin` |
| `ath11k/` | 11,977,545 | KEEP | `ath11k/QCA6390/hw2.0/amss.bin` |
| **pruned total** | **331,729,593** | | |

`updates/` deserves its own line because it is the firmware loader's **override**
directory — the kernel searches it before `/lib/firmware`. Removing it is safe
here only because each of its files resolves to a base counterpart afterwards:
`regulatory.db` and `regulatory.db.p7s` (supplied by `wireless-regdb` through
update-alternatives, which is why that package is an explicit `shared.list`
entry) and the ath11k WCN6855 hw2.0 board file. Check that property again if a
future `armbian-firmware` starts shipping something under `updates/` with no base
copy.

### The lesson, which is the same one twice

A prune that logs a plausible success is indistinguishable from a prune that
works, and neither of these was visible to the PR gate — it is `DRY_RUN=1` and
never runs the layers that install a kernel or firmware. Both defects were found
by measuring the emitted rootfs tar, not by reading the build log. When a size
number does not move after a prune lands, measure the artifact.

### Registries are NOT edited here

`manifests/size-budget.json` `measured` and `ci/size-baseline.<board>.json` keep
the same rule as §10: they record a real `du --apparent-size -sb` of a wet
production build, and a computed figure written there would substitute an estimate
for a measurement.

---

## 14. Uplink sharing — `conntrack-tools` (todo 12)

### What changed

`manifests/packages/shared.list` gains ONE package for the internet-sharing
subsystem. `nftables` was already present (§7) and simply acquires a second
consumer — `ceralive-share.service`, which applies the `inet ceralive_share`
table CeraUI renders to `/run/ceralive/share.nft` — so it costs nothing new.

- `conntrack-tools` — ships `/usr/sbin/conntrack`, the only way to delete
  conntrack entries by MARK. On a hard-DOWN uplink the steering layer runs a
  mark-scoped `conntrack -D` between the transition ruleset and the route-support
  removal; `nft` removes rules, never conntrack state, so there is no substitute
  already in the image.

The other three deliverables of that work add no packages at all: the systemd
carrier unit, its teardown script and the `ceralive.service` drop-in are text
artifacts staged from `mkosi/runtime/uplink-sharing/`, and the
`firewall-backend=nftables` pin is one line in a config file this repo already
writes.

### Size impact *(estimate)*

Figures from bookworm `arm64` `Installed-Size` metadata — a paper estimate, the
same basis as §7 and consistent with §1–§6.

| Package | Approx installed size | Notes |
|---|---|---|
| `conntrack-tools` | ~0.6 MB | `conntrack`, `nfct`, `conntrackd` |
| `libnetfilter-conntrack3` / `libnetfilter-cttimeout1` / `libnetfilter-cthelper0` / `libnetfilter-queue1` (deps) | ~0.3 MB | netfilter helper libs |
| `libmnl0` / `libnfnetlink0` (deps) | **0 net** | already pulled by `nftables` (§7) |

**Net expected delta: ~+0.9 MB.** Comfortably inside both the **1.5 GB absolute
gate** and the **+50 MB relative regression gate** (§4). The sharing layer holds
no persistent state: its ruleset, its shaper root record and its conntrack
entries all live in kernel memory or on `/run`, so nothing it does grows the
rootfs after install.

### Re-evaluation / baseline note

Fold this into the next wet-build baseline bump with a description naming it
("Added conntrack-tools for mark-scoped uplink-sharing flush: +~0.9 MB"). As in
§10 and §11, `manifests/size-budget.json` and `ci/size-baseline.<board>.json` are
NOT edited here — they record a real `du --apparent-size -sb` of a wet production
build, and writing a computed figure there would substitute an estimate for a
measurement.

---

## 15. System-mode PipeWire replaces BlueALSA — measured, +20.4 MiB net (todo 28)

The heading preserves the historical task label. The measured net in the table below is **+21,405 KiB (about 20.9 MiB)**.
Do not use the label as a second measurement or as an estimate for a new image.

### What changed

`manifests/packages/shared.list` gains the five-package PipeWire audio stack and
loses the two BlueALSA packages, in the SAME image release. The pairing is not a
coincidence of timing: cerastream's `docs/adr/ADR-0010-pipewire-capture.md` "BT
manager exclusivity" makes them mutually exclusive by construction — BlueZ permits
exactly one service to register as the provider of a given Bluetooth audio profile
— and states that there is no supported "both installed, one disabled" arrangement,
because a masked unit is one `apt` upgrade away from unmasking itself.

| | Package | Trixie arm64 version |
|---|---|---|
| **+** | `pipewire` | 1.4.2-1 |
| **+** | `wireplumber` | **0.5.8-2** |
| **+** | `pipewire-alsa` | 1.4.2-1 |
| **+** | `gstreamer1.0-pipewire` | 1.4.2-1 |
| **+** | `libspa-0.2-bluetooth` | 1.4.2-1 |
| **−** | `bluez-alsa-utils` | 4.3.1-3 |
| **−** | `libasound2-plugin-bluez` | 4.3.1-3 |

`bluez` stays: the adapter still needs `bluetoothd` powered up whichever userspace
consumes it. The systemd units, the two config drop-ins, the tmpfiles entry, the
D-Bus policy and the `cerastream.service` drop-in are text artifacts staged from
`mkosi/runtime/pipewire/` and add no packages at all.

### Size impact *(MEASURED, not estimated)*

Unlike §7 and §14 this is a real solve rather than a paper sum. Both sides were
resolved with `apt-get install -s --no-install-recommends` against the **real
trixie arm64 index** in a `debian:trixie-slim` container, using the ACTUAL
`shared.list` set as the baseline, and the delta is `comm`'d between the two
resolved package lists — so a package that was already present through some other
dependency contributes zero rather than being double-counted.

| | Packages | Installed size |
|---|---:|---:|
| before (`shared.list` as it was, with BlueALSA) | 464 | — |
| after (BlueALSA out, PipeWire in) | 480 | — |
| **added** (18 packages) | +18 | **+22,292 KiB** |
| **removed** (2 packages) | −2 | **−887 KiB** |
| **net** | **+16** | **+21,405 KiB = 21,918,720 B ≈ 20.9 MiB** |

Against the **historical 1.5 GB absolute gate** that placed the two RK3588 boards at roughly
1,434,178,560 B (`rock-5b-plus`) and 1,440,711,680 B (`orange-pi-5-plus`), i.e.
~66 MB of headroom remaining. It is also inside the **+50 MB relative regression
gate** (§4) on its own, though it is the largest single addition since the Wave-3
trim and should not be stacked with another 20 MB item without re-measuring.

### The dead weight inside it, measured and DELIBERATELY not pruned

`libpipewire-0.3-modules` (5,475 KiB) is the bulk of the addition and it drags two
payloads this image can never reach:

| Transitive package | Size | Why it is unreachable here |
|---|---:|---|
| `libffado2` + `libglibmm-2.4-1t64` + `libxml++2.6-2v5` + `libsigc++-2.0-0v5` + `libconfig++11` | ~6.0 MB | FireWire audio. No CeraLive board has a FireWire port. |
| `libroc0.4` + `libopenfec1` | ~1.9 MB | roc-toolkit NETWORK audio, for `module-roc-sink/source` — modules this image never loads, and which `pipewire.service`'s `RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_BLUETOOTH` + `IPAddressDeny=any` would refuse a socket to anyway. |

That is ~7.9 MB of the 20.9 MB, and the Mesa prune in §9 is the precedent for
removing exactly this class of payload with a `RemoveFiles=` glob.

**It is deliberately NOT pruned, and the reason is the ratio rather than the
principle.** §9's prune was worth its risk because it recovered 185 MB against a
gate the image was otherwise 70-76 MB over; here the same technique recovers ~7.9 MB
against ~66 MB of remaining headroom, on a stack that has never been exercised on
this hardware. Pruning a library out from under a module that `dlopen`s it is safe
only while the module is genuinely never loaded, and "genuinely never loaded" is
exactly the claim the board drill has not yet tested. Revisit it if a later
addition pushes a board within ~15 MB of the ceiling; until then the honest
position is that the bytes are known, named and accepted.

### The debug variant, and the package that had to leave

`development.delta.list` lost `pulseaudio`, and it is a HARD removal rather than a
size decision: `pipewire-alsa` declares `Conflicts: pulseaudio`, and the runtime
layer installs `shared.list` plus the delta as one `apt-get install`, so a debug
build carrying both fails outright. That was verified against the real index, not
reasoned about — see `docs/trixie-package-resolution.md`.

This matters for the budget as well as for correctness. §12 measured the debug
variant at +58.11 MiB with only **21.78 MiB** of headroom under the absolute
ceiling, and this change adds ~20.9 MiB to BOTH variants. Dropping `pulseaudio`
recovers part of that, but **how much is genuinely unmeasured, and the obvious
number is a trap.** Resolved on its own against a bare `debian:trixie-slim`,
`pulseaudio` pulls a **110-package, ~171 MiB** closure — and almost all of it
(`libglib2.0-0t64`, `libgstreamer-plugins-base1.0-0`, `iso-codes`, `fontconfig`,
`libavcodec61`, …) is already in this image through unrelated entries, so the real
recovery is a small fraction of that and cannot be read off a bare-container solve.
Measuring it properly needs the same `comm`-against-the-real-baseline method the
production figure above uses, run for the debug set.

So: **a real wet DEBUG build on trixie is owed before anyone relies on the debug
variant fitting.** The production variant is not at risk. The debug one has not
been measured since the suite flip, and §12's figure is a bookworm-era measurement
that this note deliberately does not carry forward as if it were current.

### Re-evaluation / baseline note

Fold into the next wet-build baseline bump with a description naming it ("Adopted
system-mode PipeWire, retired BlueALSA: +20.9 MiB"). As in §10, §11 and §14,
`manifests/size-budget.json` and `ci/size-baseline.<board>.json` are NOT edited
here — they record a real `du --apparent-size -sb` of a wet production build, and
the figure above is a resolved-index measurement, which is a stronger basis than
§7/§14's paper estimates but still not an emitted rootfs.

### Historical slim-package measurements (retired RK3588 1.5 GB placeholder)

Both RK3588 boards were under the old ceiling: `rock-5b-plus` 1,412,259,840 B and
`orange-pi-5-plus` 1,418,792,960 B. The largest single lever is the Mesa
software-GL prune — `libgl1-mesa-dri` drags Mesa's Gallium megadriver, LLVM's JIT
and the Z3 solver into the image for a rasterizer no base-image component ever
asks for. On the vendor track the Mali blob additionally wins the EGL/GLES/GBM
lookup, so none of it is even reachable; on the mainline `edge` track the blob is
gone and Mesa *is* reachable, but the conclusion is unchanged because nothing in
the base image instantiates a GL element on either track. The metapackage stays
installed (removing it would cascade into the GStreamer plugins cerastream needs);
only its 185.3 MB of payload is stripped.

The one component that does want GL — the optional, inert-by-default Cog kiosk
add-on — therefore carries its own copy of exactly those four pruned globs inside
its own `.raw`, so the base image is byte-unchanged and the size gate is
untouched. Under the retired 1.5 GB RK3588 policy, un-pruning on the mainline
path was measured and rejected: +185 MB would have put that historical `edge`
image near 1.62 GB. The current RK3588 ceiling is 3.5 GB.

Those prune globs are **version-wildcarded on purpose**. The trixie migration
found that the previous version-pinned ones matched almost nothing — Debian moved
to LLVM 19 (`libLLVM.so.19.1`) and Mesa 25 moved the Gallium megadriver into a
separate `mesa-libgallium` package — and a prune that matches nothing does not
fail, it just silently ships ~158 MB and blows the size gate. See
[`docs/trixie-package-resolution.md`](trixie-package-resolution.md).
