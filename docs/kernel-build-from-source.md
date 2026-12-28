# Kernel build from source (the production path, plus opt-in variants)

The device image builds its kernel and in-tree DTBs **from pinned source**, with
the CeraLive RK3588 patch series applied, and installs the resulting `.deb`. That
is the `edge` overlay, and `manifests/families/rk3588.yaml` names it
`default_variant: edge` — so a variant-less `./build <board>` resolves it
byte-identically to `./build <board> --variant edge`.

**The prebuilt Armbian vendor 6.1 BSP track is RETIRED, and so is the
source-built overlay that rebuilt it.** Decision D3's kernel half is answered
(the mainline source-built track ships); its `rauc_bootloader_adapter: custom`
half is unchanged. Both retired overlays and everything they carried are
preserved at the annotated tag `vendor-kernel-final`
(`git show vendor-kernel-final:<path>`), and their patch series lives on in the
still-active [`CERALIVE/rk3588-vendor-kernel-patches`](https://github.com/CERALIVE/rk3588-vendor-kernel-patches),
kept as a reference for custom vendor-kernel builds. Full retirement note:
[`kernel-tracks.md`](kernel-tracks.md).

Two overlays exist, and both build from pinned source:

| Variant | Track | Source | Patch series | Why it exists |
|---|---|---|---|---|
| `edge` | mainline 7.2 | `linux-stable` `v7.2` | [`CERALIVE/rk3588-kernel-patches`](https://github.com/CERALIVE/rk3588-kernel-patches) | **the production default** (VEPU580 encoder + HDMI-RX) |
| `edge-test` | `extends: edge` | inherited | inherited | KASAN/lockdep + deterministic fault injection; never released |

> **THE MECHANISMS THE RETIRED VENDOR OVERLAY FORCED ARE STILL HERE, AND STILL
> GATED.** It needed two generalizations of `build-kernel.sh` that the mainline
> track does not exercise: a commit-only source checkout ([§2b](#2b-two-source-checkout-shapes),
> for a branch that publishes no tags) and config-FILE mode ([§2c](#2c-two-config-modes),
> starting from a complete published `.config` rather than a defconfig). Both are
> first-class modes, both are schema-enforced, and both keep their coverage in
> `variant-contract.bats` through scratch-family fixtures rather than a shipped
> pin. Do not delete either as dead code: they are the reason a future BSP track
> can be added without special-casing.

> **`variants:` and `default_variant:` are both stripped before flattening**, so
> no unselected overlay leaks a pin into the resolved params. The committed
> golden fixtures now live at `tests/manifests/fixtures/production-baseline/` and
> compare against the PRODUCTION resolve — see
> [§6](#6-how-the-production-path-is-proven-unmoved).

---

## 1. The variant model

### Current pin: USB-C camera attachment and Power Delivery, island v2026.9.5

`manifests/families/rk3588.yaml` pins `patches_commit`
`60101cd43be6c622a627246a75c259e0eeb171eb`, the merged
[kernel-patches PR #35](https://github.com/CERALIVE/rk3588-kernel-patches/pull/35).
The series has 39 active patches across 58 slots. Patches 0052 and 0053
address Rock 5B+ camera attachment in both plug orientations. Patches 0054
through 0058 drain FUSB302 Power Delivery messages on both boards.
Rock still defaults to sink and Orange Pi 5 Plus to source.
Resolved-config and DTB-only proof do not qualify a kernel build or board boot.

### Previous pin — island v2026.9.5

The previous pin was `6996f96bc883f637ddac11f81871a256632f3f48`, the merged
[kernel-patches PR #25](https://github.com/CERALIVE/rk3588-kernel-patches/pull/25),
carrying [island v2026.9.5](https://github.com/CERALIVE/rk3588-media-island/releases/tag/v2026.9.5)
— the RGA job-lifecycle race fix (an admitted job's allocation could be released
by completion while the submitting path still read it; the `rga_job_commit`
KASAN use-after-free seen on the Rock `edge-test` slot on 2026-09-18). Landed by
[image PR #179](https://github.com/CERALIVE/image-building-pipeline/pull/179),
pin-only, with the Rock `edge-test` qualification recorded in its body: 8 clean
composition cycles, 8 engine-restart cycles and a 300 s soak with encoder, decoder
and RGA loaded, no kernel fault report, board restored to its production slot.
On 2026-09-21 both bench boards booted an image built from this pin from a
production slot (RAUC slot A, promoted by `set-primary`, healthcheck self-marked
good, `linux-image-7.2.0-ceralive-rk3588 7.2.0-ceralive1` installed); the
`v2026.9.4` receipt below is the last artifact-bound production-candidate
qualification before that boot.

### RGA ownership candidate — island v2026.9.4

The proposed patch-series pin is
`9a8be32fe6b54773b01c61119f578bf8cf10b08e`, the merged
[kernel-patches PR #24](https://github.com/CERALIVE/rk3588-kernel-patches/pull/24).
It carries [island v2026.9.4](https://github.com/CERALIVE/rk3588-media-island/releases/tag/v2026.9.4)
at `e23dae264ae91811730f79c12bc8527a98435774`; the generated mailbox asset's
SHA-256 is `f64bebb369afa13e1fa37c733e7fa69021ff14f4be2da8d88235ba8d66488820`.

**Rock 5B+ qualification passed on 2026-09-15.** The
[artifact-bound qualification receipt](https://github.com/CERALIVE/image-building-pipeline/pull/165#issuecomment-5676910668)
records a full branch-built `edge` image, boot, workload remeasurement and
restoration to production B. The measured image head was
`cedca351778ee4ee66f99e193a6ce212aef096c0`, tree
`4f7ef7192a8d9d3e6503dc400cee9442f83dff61`; bundle
`20260915T070833Z.raucb` SHA-256
`a6380d0d1bf72f9e945f717ebe45e6df68563807bf61578f07480a1a364a0c83`.
The live RGA module matched the candidate's SHA-256
`33d750e2e37a99302d97a47378bdf358256b7c0caa1c2f3c6f918732b2ed8560`
and GNU build ID `6c24e0a11be06900bf113556d88b6f3bad565e3d`.

- All ten former JOURNAL-ERROR rows passed: seven forced-RGA2 operations,
  H.264/H.265 four-stream rows and H.264 eight-stream conservation.
- The separate H.265 eight-stream deficit was **not reproduced**: all eight
  branches accepted/emitted 1,021/1,021, versus the prior 1,021/1,020 deficit
  on two branches. This is not proof that the mapping repair caused it to vanish.
- All **32/32 `mm_flag` observations were `0x2`**, with UNDER_4G clear;
  these are repeated mapping observations, not 32 independent allocations.
  Forced RGA2 staging completed **8/8 attempts**, with zero failures and active
  staging count/bytes returning to zero.
- The trace captured **306 real USB/MMC swiotlb bounces and zero RGA bounces**,
  with 346/346 events retained and no lost events on any of eight CPUs. This
  positive control proves the RGA absence was not a disabled or broken trace.

**Single-Rock qualification is sufficient for this kernel pin.** Rock exercises
the observed above-4-GiB addressability failure, with approximately 4.25 GiB above
that line versus Orange Pi's 256 MiB. The both-board requirement belongs to the
separate **librga R1 release**, not this kernel pin. There is **no separate
owner-authorization merge gate**. Changes require independent exact-head review
before merge. Host CI remains software evidence, not board evidence.

The branch was subsequently rebased onto the independently merged R0 librga pin
(PR #166). The Rock receipt qualifies the unchanged kernel fix on the measured
tuple above, not a newly built or board-tested post-rebase image. `edge-test`
inherits the same kernel pin; this change does not enable the optional RGA
fault-injection configuration.

The release replaces the shared RGA page-table ring with job-owned tables,
requires RGA2-owned execution DMA mappings and DMA-address PTEs, and bounds
queue admission/expiry/cancellation with an explicit 1,000 ms deadline. A reset
failure retains the faulted core's memory, mappings and power until reboot;
unload refuses rather than hangs. Normal return to production B passed, but
failed-reset injection, faulted-core retention/unload refusal and simultaneous
live-PTE occupancy beyond the former ring capacity were not stress-qualified.
Low-buffer/USERPTR execution-map ownership and PTE addresses were not directly
observed through public board telemetry. Bounded re-reset is future work.
The producer's pre-existing MPP hardening checker stale-wrapper failure remains
documented and untouched in the linked release; it is not a clock-leak claim.

Relative to the post-#166 base, only the kernel pin, its independent test
expectations and documentation change. Both production-baseline fixtures change
only that pin field. Qualification and restoration evidence remain attached to
PR #165. The previous pin `087b440ffcb1676be1f35a6dccd9b2c46edebbd6`
is the rollback coordinate, with its matching test expectations. This records a
qualified branch-built candidate, not a released fleet image.

`manifests/schema/family.schema.json` gives a family an optional `variants:`
map. Its keys are variant names; each value is a **narrow** overlay that may set
only `armbian_branch`, `kernel_packages`, `dtb_packages` and `kernel_source`.

Resolver merge order becomes:

```
family defaults  ->  variant overlay  ->  board overrides      (board wins last)
```

A board fact can never be overridden by a family variant, which is what keeps
per-board data (DTB name, U-Boot package, interface map) authoritative.

`default` is a **reserved** name meaning "apply no overlay". The schema refuses a
variant literally called `default`, because a family that could override the
default path from inside its own variants map would make the production build
silently configurable.

### Selecting one

```bash
build rock-5b-plus --variant edge
CERALIVE_KERNEL_VARIANT=edge build rock-5b-plus     # same thing
lib/resolve.sh rock-5b-plus --variant edge          # resolve only
```

Selection is **explicit only**. Nothing infers a variant from the board, the
host, the git branch or the environment beyond that one variable, and `--variant`
is refused for a multi-board selection (`--all` / `--only`): an rk3588 kernel
overlay applied to an x86 board is not a thing anyone means.

---

## 2. What `kernel_source:` pins

Every input is exact-pinned, and each pin is **verified after checkout** rather
than trusted:

| Field | What it pins |
|---|---|
| `git_url` + *(optional)* `tag` + **`commit`** | the kernel source. `commit` is always the real pin; when a `tag` is declared the build fails if it does not resolve to that commit, so a moved tag is caught instead of silently building different source. See [§2b](#2b-two-source-checkout-shapes) |
| `patches_git_url` + **`patches_commit`** + `patches_series` | the CeraLive patch series. `patches_commit` must be a 40-hex SHA — the schema and the build stage both refuse a branch name. `CERALIVE_KERNEL_PATCHES_LOCAL_REPO` can redirect the *fetch* to a local clone for bench work; it is a mirror override, never a pin override (see [§2e](#2e-bench-only-local-patch-clone)) |
| `defconfig_base` + `defconfig_fragment` | **defconfig mode.** Repo-local fragment, merged onto the in-tree defconfig |
| `config_git_url` + `config_commit` + `config_path` *(+ optional `config_absent_symbols`)* | **config-file mode.** A complete `.config` fetched as a plain file at a pinned revision. See [§2c](#2c-two-config-modes) |
| `builder_image` | the toolchain, as a `repo:tag@sha256:<digest>` |
| `local_version` + `kernel_release` + `package_version` | the produced package's identity |
| `dtb_deb_dir` + `dtb_boot_dir` | the platform-layer DTB install mapping ([§4](#4-the-dtb-install-mapping)) |

Exactly one config mode must be declared; the schema's `oneOf` refuses both and
refuses neither.

**Why the patches repo is pinned like a BSP input.** It is one. It contributes
maintained driver source to the kernel the device runs. A floating `main` there
would leave the build reproducible in appearance and not in fact. The historical
MPP-island introduction pin was
`CERALIVE/rk3588-kernel-patches@cb491dc16fc102649c7d4c003ea954cfa9e3c494` — the
`main` commit produced by the squash-merge of PR #13, which added the `island/`
lane. At it, `patches/series` carries **22 active members** in four lanes:
three `upstream/` (`0002` HDMI-RX EDID, `0003` HDMI-RX plugout, `0005` HDMI-RX
audio), three `backports/` (`0010` combphy, `0011`+`0012` dw-hdmi-qp), nine
`ceralive/` (`0006`, `0009`, `0017`, `0018`, `0026`, `0027`, `0028`-`0030`), and
seven `island/` (`0031`-`0037` — the `rk3588-media-island` v2026.9.0 release asset,
ingested byte-preserved).

The current RGA repair pin and its artifact-bound qualification are recorded in
§1 above; the following member counts describe the MPP-island introduction only.

**22 members at that pin and 22 at the previous one is arithmetic, not
continuity.** The `island/` lane contributes seven and ten are retired at the same
commit: `0001` — the standalone VEPU580 V4L2 encoder — plus its nine rkvenc
siblings `0008`, `0013`-`0016` and `0019`-`0022`, each superseded by island source.
Hardware encode is therefore a client of the Rockchip MPP service at this pin and
not a driver of its own, which is why `CONFIG_VIDEO_ROCKCHIP_RKVENC` exists in no
Kconfig here and `manifests/kernel/rk3588-edge.fragment` declares
`CONFIG_ROCKCHIP_MPP_SERVICE=m` plus its three `=y` client bools instead. The same
retirement removed all three old `*_CERALIVE_TEST` symbols — retired `0013`
declared them together — so `edge-test` now enables the single
`CONFIG_ROCKCHIP_MPP_CERALIVE_TEST`.

**The ordinals are slot numbers, not a count.** Those 22 members occupy a 37-slot
space and every gap is deliberate: `0004` was never published, `0007`
(iommu-rockchip fetch-dte time limit) is RETIRED because it LANDED UPSTREAM as
`8d4346ecd495` in v7.2 — the v7.2 base bump is what retired it — and `0023`/`0024`/
`0025` were folded into `0021`, which is itself now retired. A retired ordinal is
never reused, which is why the island lane starts at `0031` rather than reclaiming
`0001`. Per-patch history lives in that repo's `retired/REGISTRY.md` and
`docs/UPSTREAM-STATUS.md`.

Two predecessor pins, kept for lineage only: `5a272f46019ed6cc6bd67b16f556e2e8afa280fe`
was the nineteen-patch `v7.1.7`-anchored series the Wave-8 hardware candidates
were built from, and `acb519c101fefa31f51300779f3a139bcabf6a1c` before it was the
nine-patch commit that landed on `main` from PR #4.

**HARDWARE EVIDENCE DOES NOT CROSS A BASE BUMP OR AN UNPROVEN ARTIFACT
BOUNDARY.** That boundary is now crossed: both supported boards booted the exact
released Debian 13 image at `7.2.0-ceralive-rk3588`. The final deterministic
reproduction used released cerastream 2026.8.6 and ceralive-device 2026.8.9:
both boards streamed for 60+s, stopped cleanly, and completed 3+ minute post-stop
observations with zero watchdog aborts. Those released artifacts are
**compile-proven, boot-proven, and qualified by the two-board lifecycle PASS**;
that result does not transfer to later pin combinations.
The earlier `start_invalid`, Rock BlueZ, and Orange no-stimulus findings are
superseded history; Orange HDMI remains a non-blocking hardware-gated `not-run`
coverage gap. Scoped results and history are in §7.

**Pin the landed SHA, never a PR-head SHA.** A squash-merge creates a new commit
and orphans the branch head: #4's pre-merge head `2e195f2d36db` is no longer
reachable from any ref, so a build pinned to it would fail its own fetch. Verify
with `git fetch --depth 1 <patches_git_url> <sha>` from a scratch clone before
committing the bump — the PR gate is `DRY_RUN=1` and never fetches the series.

PR #4 re-anchored the whole series on `v7.1.7` and grew it to nine patches. Two of
them are what make MPP hardware encode work on this track, and both were confirmed
on a real Rock 5B+ **at that `v7.1.7` base**. The later released Trixie/v7.2 MPP
qualification passed on both boards (§7); it is separate evidence, not a transfer
of the v7.1.7 result. Historically, `0008` set the rkvenc DMA max segment size
(imported buffer lengths were truncated to 64 KiB, so the IOVA guardrail rejected
every encode) and `0009` adds the mainline `system-uncached` dma-heap
`librockchip_mpp` opens by name. `0008` was subsequently retired into island source;
`0009` remains and needs `CONFIG_DMABUF_HEAPS_SYSTEM_UNCACHED=y` in
`rk3588-edge.fragment` — without it the code compiles and `dma_heap_add()` for
that heap simply never runs, which is precisely the silent no-op §6b's gate exists
to catch.

The predecessor pin `9c1cb385098d` was the merge of PR #2, which added patch
`0006`, the **device-tree half of HDMI-RX audio capture**. Upstream's `0005` gives
`snps_hdmirx` its driver
half — it registers an ASoC `hdmi-audio-codec` child under
`hdmi_receiver@fdee0000` — but touches no device tree, and ALSA does not create a
card for a bare codec. Every image built on the previous pin therefore shipped a
**bound** codec device and no HDMI-IN capture card at all: `/proc/asound/cards`
listed the USB dongle, the onboard es8316, and `hdmi0`/`hdmi1` (the two HDMI
*transmitters*), and nothing errored. `0006` adds `#sound-dai-cells` to
`hdmi_receiver`, an `hdmirx-sound` `simple-audio-card`, and `&hdmirx_sound` +
`&i2s7_8ch` enabled on both CeraLive boards. No `rk3588-edge.fragment` change was
needed — `CONFIG_SND_SIMPLE_CARD`, `CONFIG_SND_SOC_ROCKCHIP_I2S_TDM` and
`CONFIG_SND_SOC_HDMI_CODEC` were already enabled and verified present in the
running board's config.

**Why we pin a tag when Armbian tracks a branch.** Armbian maps rk3588
`BRANCH=edge` to `KERNEL_MAJOR_MINOR=7.1` and then follows the **rolling** branch
`linux-7.1.y`. "Verified against linux-7.1.y" is not a reproducible claim, so the
`edge` pin has always named a real tag: `v7.1.7` = `c7ba9d6de43e` when the 7.1
track was its tip at import, and today `v7.2` = `8d3ae59288f1` — a FINAL release
tag rather than a branch tip. Note that Armbian's own 7.2 mapping still reads
`tag:v7.2-rc7`; that rc is simply stale (v7.2 was tagged one day BEFORE the
`armbian/build` revision the mapping was read from), and pinning a release
candidate would gate this track on a kernel nobody will run. The MAJOR.MINOR is
identical either way, which is what makes the substitution safe, and `commit`
remains the real pin. That mapping
is re-derived from `armbian/build` by the patches repo's `scripts/preflight.sh`
and recorded in its `kernel-pin.env`.

---

## 2b. Two source-checkout shapes

`commit` is always THE pin. `tag` is **optional**, and exists only so a tagged
upstream can be proven to still resolve to that commit.

| Shape | When | What `build-kernel.sh` runs |
|---|---|---|
| tagged | the source publishes a tag for the pin (`edge`, `v7.2`) | `git clone --depth 1 --branch <tag>`, then assert `HEAD == commit` |
| commit-only | the source publishes **no tag on the pinned branch** — a rolling BSP branch such as Armbian's `rk-6.1-rkr5.1`. **No shipped variant uses this today**; the mode is retained and schema-gated for the next one | `git init` + `git fetch --depth 1 <url> <commit>` + `git checkout FETCH_HEAD`, then assert `HEAD == commit` |

Both shapes end at the same assertion, so the guarantee is identical: the tree
that gets built is the pinned commit or the build dies.

**Do not fabricate a tag to make a commit-only source look tagged.** A rolling BSP
branch that genuinely publishes none is the case this shape exists for; a
synthetic tag would be a false provenance claim, and cloning the branch **tip**
instead would silently build newer source under an unchanged pin. GitHub serves
an arbitrary reachable SHA to a shallow fetch, so the commit-only shape costs the
same single fetch as a tagged clone.

---

## 2c. Two config modes

The kernel config is as load-bearing as the source, and the two shipped variants
get theirs from structurally different places.

**defconfig mode** (`edge`) — `make <defconfig_base>`, then
`scripts/kconfig/merge_config.sh -m` the repo-local `defconfig_fragment` on top.
Correct for a mainline-track kernel, where no upstream publishes a board config
and the fragment is CeraLive's own reviewed statement of intent.

**config-file mode** — fetch a **complete `.config`** as a plain file from
`config_git_url` at `config_commit`, path `config_path`, and use it verbatim as
the starting `.config`. **No shipped variant uses this today**: it existed for the
retired Armbian 6.1 BSP overlay, which started from that vendor's own published
2,753-symbol config — the exact config that fleet was running. Retirement history:
[`kernel-tracks.md`](kernel-tracks.md). The mode is retained and schema-gated
because it is the only correct answer whenever an upstream publishes the real
board config and a bare defconfig would not be comparable to it.

**Never substitute `make defconfig` in config-file mode.** A bare arm64
`defconfig` yields a materially different driver and feature set, so the result
stops being comparable to the kernel it is meant to reproduce — which removes the
entire point of such a build.

Both modes then converge on **one** sequence — `make olddefconfig` →
`make syncconfig` → `verify-kernel-config.sh` — so [§6b](#6b-the-fragment-survival-gate--what-the-fragment-asks-for-must-be-what-ships)'s
survival gate covers them identically. `build-kernel.sh` deliberately keeps a
single occurrence of each of those `make` calls; duplicating them per-branch
breaks the static ordering guard in `variant-contract.bats`.

### `config_absent_symbols` — the reviewed exception list

A published upstream config can name symbols the pinned source tree **cannot**
provide. Armbian's `EXTRAWIFI` step
(`lib/functions/compilation/patch/drivers_network.sh` — `driver_rtw88`,
`driver_rtl8852bs`, `driver_uwe5622`, …) copies whole **out-of-tree** WiFi/BT
driver trees into `drivers/net/wireless/` and appends their Kconfig entries at
build time, before configuring. This pipeline never invokes that framework
([§3](#3-the-build-backend--and-what-it-is-not)), so 24 of that config's symbols
have no Kconfig entry here and `olddefconfig` correctly discards them.

`config_absent_symbols` names a repo-local file listing exactly those symbols,
each justified in the file itself. **No such file is committed today** — the one
that existed belonged to the retired vendor-BSP overlay and is preserved at the
`vendor-kernel-final` tag — but the mechanism is live and gated
(`kernel-config-fragment.bats` still drives `verify-kernel-config.sh`'s
`--allow-absent` arm, including the unreadable-list fail-loud leg). It is **not**
an escape hatch:

- a symbol listed there that **did** survive fails the build as a `STALE
  EXCEPTION`, so the list cannot rot into a blanket opt-out;
- a dropped symbol **not** on the list still fails exactly as before;
- both boards' real WiFi adapters are in-tree (`CONFIG_RTW89=m` for the Rock 5B+
  RTL8852BE, `CONFIG_BRCMFMAC=m` for the OPi 5+ AP6275P), so a list that excepted
  either would be silencing the gate on a symbol the fleet needs.

Real result on the first (now retired) config-file build:
`ok: 2729 of 2753 declared symbol(s) survived into the resolved kernel .config
(24 reviewed exception(s))`.

---

## 2d. The vendor patch series: `0004` instruments, `0005` fixes  **[HISTORICAL]**

> **Short pointer only.** This series belonged to the RETIRED Armbian 6.1 BSP
> overlay; no build in this pipeline applies it. It is **not** the answer to
> HDMI-RX audio on the production mainline kernel — that is mainline patches
> `0005` + `0006`, where `0006` supplies the DT sound card `0005` alone does not
> create. Do not conflate the two series. The overlay is preserved at the
> annotated tag `vendor-kernel-final`; the series itself lives on in the
> still-active
> [`CERALIVE/rk3588-vendor-kernel-patches`](https://github.com/CERALIVE/rk3588-vendor-kernel-patches),
> whose commit messages carry the full diagnosis.

Summarised rather than deleted, because three of its lessons generalise to any
track:

- **Instrument the silent path before arguing about the driver.** `0001`-`0003`
  restored the capture PCM and every `read()` still returned `EIO` with a
  `dmesg` — cleared immediately beforehand — staying completely empty, because
  every failure report on that path sits at `pcm_dbg()` level or is discarded
  outright. `0004` changed no behaviour; it raised the severity of, and added
  state to, exactly those reports, and that is what exposed the real defect: the
  PCM lifecycle and the HDMI-RX **audio-domain** lifecycle were never connected,
  so the domain stayed off and nothing ever clocked into i2s7_8ch. `0005` is the
  fix that instrumentation led to.
- **A correct fix can deadlock where the broken path could not.** `0005`'s first
  version waited on the audio *work item* from a callback ASoC invokes with
  hdmi-codec's `hcp->lock` held, while that work calls back into `plugged_cb()`,
  which takes the same lock — a hard deadlock that fires **only once the fix
  starts working**. Wait on a `completion` the work signals *before* that
  callback; statement order is load-bearing.
- **Do not answer a fresh EIO with another burst/buffer guess.** `0003` already
  did, and it was not sufficient.

Its evidence never went past **Tier 1** and now never will: `0005` was confirmed
on one Radxa ROCK 5B+ running a HAND-BUILT kernel, end-to-end through CeraUI's
audio meters. No image this pipeline built from that overlay was ever booted and
no Orange Pi 5+ evidence exists, so that gap is permanent rather than pending —
do not read the Tier 1 result as evidence about any shipped image.

---

## 2e. Bench-only local patch clone

`CERALIVE_KERNEL_PATCHES_LOCAL_REPO=/abs/path/to/clone` bind-mounts that clone
read-only into the builder and fetches the series from it over `file://` instead
of `patches_git_url`.

It exists for one situation: iterating on a patch series whose commit is not
pushed yet, which is exactly how `0004` above was first built. It is a **mirror**
override, not a pin override — the manifest keeps its real `https://` URL and its
real SHA, `patches_commit` still selects the content, and the post-checkout
`have_p != PATCHES_COMMIT` assertion still runs — so it cannot build different
patches, only obtain the same immutable SHA from somewhere the manifest URL
cannot serve it yet. The build logs two `WARN` lines whenever it is active.

It writes a generated gitconfig and points `GIT_CONFIG_GLOBAL` at it. That is not
decoration and must not be "simplified" into `-c safe.directory=...` or
`GIT_CONFIG_COUNT`: git deliberately honours `safe.directory` **only** from the
system or global config, and the mounted clone is owned by the invoking user
while git in the container runs as root. Doing it the other way fails the fetch
with `detected dubious ownership`.

**Never set it on a release path.** A published artifact must be reproducible
from the manifest alone.

---

## Kernel-only build lane [EXISTS]

`./build <family|board> --kernel-only` resolves the selected board's family,
builds one kernel and validates a fresh extraction for **every** board manifest
in that family, including resolved variant DTB overrides. It runs shared boot
staging with `--no-initrd`, the root-directory boot verifier with `--skip-initrd`,
and the read-only firmware check against the extracted, authenticated pinned
firmware archive. Initrd generation remains a device/image install gate.
Kernel-only takes the firmware version from the strict JSON content attestation,
not the BSP pin list. It verifies the authenticated index and the staged
archive against that attestation. See the [firmware provenance contract](bluetooth-firmware-closure.md#the-double-check-contract-and-why-one-check-is-not-enough)
for the image-lane comparison and why adding it to the released-kernel input
`lib/kernel/only.sh` requires an owner-approved kernel release.

Native APT firmware fetches select exactly one target-architecture Packages
index before applying the unchanged archive content pin; APT's separate
`binary-all` index is not a substitute. Missing or ambiguous target indexes
fail before any package download. Non-Debian hosts use the authenticated curl
transport against the same live target-architecture index.
No image, RAUC bundle or release is produced. `--release` runs the production
variant guard; the debug kernel cannot pass it.

Only a successful family gate publishes `mkosi/build/kernel-only/<family>/`:
one named `.deb`, `resolved.config`, `built-modules.txt`, `kernel-artifact.json`,
and `SHA256SUMS`. Metadata records package/version/architecture/release, archive
digest, kernel epoch, family input fingerprint, resolved builder closure and
the boards actually validated. Failures leave any previous complete output intact.

The kernel epoch comes from the pinned kernel commit's **committer** time in
the verified clone, before patches are applied, for image and kernel-only
builds alike. It does not use image-repository HEAD or an ambient epoch override.
Debian packaging timestamps, including its changelog, use that same pinned epoch.
The production source pin is `7.2.0-ceralive10`, disabling the RK3588 family's
excluded discrete GPU, Intel integrated GPU, datacenter NIC and Intel IPU drivers.
Every symbol from `HARDWARE_EXCLUDED_KCONFIG` is explicitly off in the fragment
and independently forbidden by the production config gate. All 18 names exist
in upstream v7.2. Only the patch pin changes from revision 9.
Bluetooth drivers and firmware roots are unchanged. Revisions 1 to 9 must never
be reissued with changed bytes.
The family fingerprint excludes DTB paths and local container image IDs, but
includes Dockerfile bytes, base digest, sorted package/version/architecture
closure, compiler version, kernel scripts, config fragments and closure gates.
The local artifact-cache key additionally includes board DTB and local image ID.

Installed `/usr/lib/ceralive/ceralive-kernel-boot-staging firmware-check
<rootdir> --kernel-release R --firmware-root <dir>` uses the same board identity
and `/usr/lib/ceralive/kernel-firmware-rules.{sh,txt}` as the scratch gate.
It calls the image's `bluetooth_firmware_prepare` implementation: the same
Bluetooth/UHID module selection, recursive dependency traversal, manifest parser,
static references, runtime roots and exactly two reviewed hardware gaps.
Other modules' firmware is **not gated by this kernel-only check**. Full image
builds additionally enforce [final-rootfs firmware closure](firmware-closure.md)
after the size gate. Neither input tree is changed. Exit 0 means satisfied, exit 1 prints
`missing: <relative-path-or-glob>` for an unmet reference, and exit 2
means invalid usage, identity or unprovable module metadata. The device caller
checks the target slot's existing firmware, never upgrades it.

The checker shares the image Bluetooth checker's complete closure-object
traversal: every matching object must resolve to a regular file inside the
firmware root, including non-first symlinks. The manifest and its two exact
module/path-bound exceptions remain the reviewed image policy, not a new
all-module compatibility allowlist.

`tests/fixtures/kernel-firmware-v7.2.json` records real module metadata,
built-in dependencies, and the pinned archive's file/link names and
targets, not payload blobs. Its module provenance must match the current source,
patch, kernel release and package revision exactly. The regression also rejects
excluded module paths and any remaining `nvidia/` consumer. It reconstructs
the namespace, checks the image-equivalent closure and removes required
Bluetooth payloads to prove the gate still rejects them.
The build-inventory checksum includes both source-tree module paths and
`bindeb-pkg` staging copies; those copies are not additional drivers.

Refresh the kernel metadata only from a successful local kernel-only build. Extract its
named `.deb` with `dpkg-deb -x` into private scratch, collect sorted module paths
with `modinfo -F depends` and `modinfo -F firmware`, and copy that package's
`modules.builtin`. Record the actual package SHA-256 and `built-modules.txt`
SHA-256 with the resolved source/patch/version pins. Retain the firmware namespace
only when its package, version and archive SHA-256 still match
`manifests/armbian-firmware-content.json`; otherwise recapture the authenticated
archive's names and link targets. If only firmware changed, keep the existing
kernel provenance, modules and built-in records unchanged. Never remove fixture
rows by policy alone.
Run `bash tests/kernel-only-build.test.sh` against the refreshed fixture.

## 3. The build backend — and what it is not

**Backend: plain kernel `make bindeb-pkg`.** `lib/build-kernel.sh` clones the
pinned source, applies the series with `git am`, merges the defconfig fragment,
and runs `make bindeb-pkg` — all inside the digest-pinned builder container
(`ci/Dockerfile.kernel`), cross-compiling with `aarch64-linux-gnu-` and a
persistent `ccache`. The container's APT CLOSURE is pinned too: the image sources
are replaced with one Debian snapshot timestamp (`20260925T000000Z` for `trixie`,
`trixie-updates` and `trixie-security`, each carrying its own
`check-valid-until=no`; there is no global apt.conf bypass) before
`apt-get update`, so a rebuild cannot pick up a later point release behind the
same Dockerfile digest. That closure is an input — `kernel_input_fingerprint`
hashes `dpkg-query -W` of the image — and the file's digest is frozen in
`tests/fixtures/kernel-producer.sha256`, so moving the timestamp is a reviewed
change.

**The Armbian build framework is NOT the build system here.** It is consulted for
exactly one thing — the `edge` → kernel-version mapping, upstream in the patches
repo's preflight — and is never invoked. Adopting Armbian's framework would bring
its own patch stack, kernel config, packaging and userspace assumptions, and
would make "what exactly is in this kernel" unanswerable from this repo. The
whole point of this stage is that the answer is three pinned SHAs and one
reviewed fragment.

**Output contract:** exactly **one** `linux-image-*` `.deb`, containing the
kernel and the in-tree DTBs. `bindeb-pkg` also emits `linux-headers-*` and
`linux-libc-dev`; both are **discarded before staging** (the device image
installs neither). The build fails if the expected `linux-image` deb is missing
or if more than one matches. The stage additionally retains two audit artifacts
beside that `.deb`: `resolved.config`, copied after `olddefconfig`, `syncconfig`,
and the config-survival gate; and `built-modules.txt`, a sorted inventory of the
`.ko` files the compile actually produced.

For repeat builds on the same host, `CERALIVE_KERNEL_ARTIFACT_CACHE=auto` stores
those three successful outputs under `mkosi/cache/kernel-artifacts/<sha256>/`.
The key includes the exact source and patch pins, both config modes (ordered
fragment content in defconfig mode), output variant/identity, build timestamp,
actual builder image identity, Dockerfile and kernel build/verifier script bytes;
mtimes never participate. Every hit verifies the manifest's three SHA-256 values,
the package identity and board DTB, and the config-survival/required/forbidden
symbol checks. A corrupt or invalid entry is deleted and rebuilt. `=0` disables
lookup and store; other values are rejected. The per-key flock protects both
copy-out and atomic publication. `tests/kernel-artifact-cache.test.sh` pins the
offline contract; a runner cache-hit time remains unmeasured because the current
audit workflow deletes `mkosi/cache` before and after every run.

**Validated, not assumed.** Before staging, the built `.deb` is checked on four
axes against the manifest: control `Package:`, control `Version:`, control
`Architecture:`, and the presence of the board's own DTB at
`dtb_deb_dir/<dtb_name>`. A mismatch on any of them is fatal — the orchestrator's
package-name replacement and the boot script's `fdtfile` lookup both depend on
these being true, and a mismatch would otherwise surface as an unbootable board.

---

## 3b. Fetch resilience, and the build-job preflight

Two failure modes of this stage have nothing to do with the kernel, and both are
invisible to the PR gate (`DRY_RUN=1` never fetches and never runs `make`).

**All three pinned fetches go through `fetch_pinned_tree`** (`lib/kernel/checkout.sh`,
sourced by `lib/build-kernel.sh` and also injected into the container). The stage performs
three network fetches back to back — kernel source, patch series, kernel config
— and a blip on any of them used to abort a build that had already paid for the
builder image, the container and (for fetches 2 and 3) a multi-minute kernel
checkout. Each fetch now gets up to `CERALIVE_KERNEL_GIT_ATTEMPTS` (3) attempts,
each wrapped in `timeout(1)` (`CERALIVE_KERNEL_GIT_TIMEOUT`, 1800s — a git that
has stopped making progress does not exit on its own), with a linear backoff
(`CERALIVE_KERNEL_GIT_BACKOFF`, 5s × attempt).

**Every attempt runs in a private directory that is destroyed BEFORE it starts,
not merely after it fails.** This is the load-bearing half. A tree half-written
by a killed clone, left where the next attempt wants to write, turns attempt 2
into a deterministic `destination path already exists` (or a stale
`.git/index.lock` on the fetch shape) — so one transient blip presents as a
total outage, and the manual re-run fails the same way for the same reason.

**A PIN MISMATCH IS NEVER RETRIED.** The `HEAD == commit` assertion runs *after*
the retry loop and fails immediately. A moved tag or a SHA orphaned by a
squash-merge (see §7's pin-hygiene note) is a PERMANENT fact about the remote:
retrying it re-fetches the same wrong tree three times and then reports three
failed attempts, which reads as a network problem and sends the next person to
the wrong layer. Only a fully pin-verified tree is renamed into the path the
build reads, so no later stage can ever see a partial or wrong checkout.

The helper is defined host-side in `build-kernel.sh` and **injected** into the
container script with `declare -f`, so the loop the real build runs is the same
text the test suite drives against a stubbed `git`.

**Build jobs are derived, not assumed.** `make -j$(nproc)` is the obvious default
and it is the one that gets a builder OOM-killed: a kernel compile job peaks
around 1-2 GiB RSS, so a core-rich, memory-thin host dies deep inside
`bindeb-pkg`, after every pin has already verified. The width is
`min(cpus, memory budget / 2 GiB)`, floored at 1 (a serial build beats no build)
and ceilinged at `cpus` (spare memory buys no extra cores). The derivation is
logged on every run, with the constraint that bound it named.

**Both inputs are CGROUP-AWARE**, via `lib/shared/resource-lib.sh`. `nproc` and
`MemAvailable` describe the MACHINE, and this stage runs inside a container in CI:
a 4-CPU cgroup on a 32-core host answers 32 cores, and a memory-thin cgroup answers
the HOST's generous `MemAvailable` right up to the moment its own limit triggers an
OOM kill rather than reclaim. The derivation therefore walks the whole cgroup v2
chain leaf-to-root and takes the minimum — a leaf whose `cpu.max`/`memory.max`
reads `max` is not unlimited when an ancestor caps it — and computes memory
headroom **per ancestor** (`memory.max_i − memory.current_i`, saturating) before
minimising, because a higher-limit parent that sibling processes have nearly
exhausted has less room left than an empty lower-limit leaf. A host with no cgroup
limits finds nothing and collapses to exactly the pre-cgroup answer.

`CERALIVE_KERNEL_BUILD_JOBS` is **clamped to the memory-derived ceiling**. It used
to win unconditionally in both directions; it no longer wins upward by default,
because the upward direction is precisely the one that produces the dead build this
preflight exists to prevent — typically a stale `-j16` inherited from a roomier
machine, or a CI variable set before the job was containerized.
`CERALIVE_KERNEL_BUILD_JOBS_FORCE=1` restores the unconditional override for an
operator who has measured their own host; a `FORCE` value that is neither `0` nor
`1` is refused rather than silently read as "off". Every read is
fixture-overridable — `CERALIVE_RESOURCE_MEMINFO_FILE` (the same knob
`ci/check-builder-resources.sh` uses), `CERALIVE_RESOURCE_CGROUP_ROOT`,
`CERALIVE_RESOURCE_CGROUP_PROC_FILE` and
`CERALIVE_RESOURCE_MEM_SAFETY_MARGIN_KIB` (default 256 MiB, applied to the cgroup
headroom only and never to `MemAvailable`).

Guards: `tests/kernel-build-resilience.bats` (32 tests — the job-derivation
fixtures, floor/ceiling/override/clamp/FORCE/fallback legs, transient-retry
and its non-vacuity twin, both partial-debris shapes, pre-attempt and
final-attempt cleanup, a real `timeout(1)` leg, the never-retried pin mismatch,
the nothing-is-published-unverified legs, and the wiring including a `bash -n`
of the assembled container script). Mutation-verified: removing the pre-attempt
`rm -rf`, folding the pin check into the retry condition, publishing before
verifying, dropping the final cleanup, and dropping the memory ceiling each
fail the suite. The cgroup half is `tests/build-parallelism.test.sh`, which drives
the shipped derivation against fixture hierarchies covering the ancestor-limited,
nearly-exhausted and sibling-exhausted-parent shapes.

---

## 3c. The retired kernel extension (`ceralive-cls-fw`)  **[HISTORICAL]**

While the prebuilt Armbian 6.1 BSP kernel was production, the build ALSO produced
a small `ceralive-cls-fw` package: an ABI-matched out-of-tree `cls_fw.ko`, because
that kernel's config omitted `NET_CLS_FW` — the classifier the uplink shaper needs
to map an nftables skb mark onto its client band.

**It is retired, mechanism included.** The production kernel is source-built with
`CONFIG_NET_CLS_FW=y` in `manifests/kernel/rk3588-edge.fragment` (pinned in
`required-symbols.list`), so the classifier is built into the kernel image: no
module, no `modules-load.d` entry, no vermagic to match. The package, its pin
file, its package list, its builder and builder image, its contract suite and the
whole `kernel_extension_packages` field — schema, manifest, orchestrator
`env_names`, mkosi `PassEnvironment=`, platform postinst — are deleted, and
`tests/packaging-hygiene.bats` fails the build if any half returns. Every kernel
this pipeline builds today carries the classifier in-tree. Input and ABI evidence
for the retired work, plus what the flip changed, are in
[`notes/sharing-kernel-capability.md`](notes/sharing-kernel-capability.md) §2c
and §7.

---

## 4. The DTB install mapping

An Armbian `linux-dtb-*` package lands the board DTBs exactly where the U-Boot
boot script looks them up. `make bindeb-pkg` does not — it ships in-tree arm64
DTBs **inside** the `linux-image` deb:

```
/usr/lib/linux-image-<KERNELRELEASE>/<vendor>/   (kernel_source.dtb_deb_dir)
        -> copied by ceralive-kernel-boot-staging to ->
/boot/dtb/<vendor>/                              (kernel_source.dtb_boot_dir)
```

`/boot/dtb/rockchip/${fdtfile}` is precisely what
`mkosi/platform/boot/boot.scr.cmd` resolves, so a source-built kernel
satisfies the **same** board `dtb_name` expectation with no change to the boot
script, the board manifest or the disk assembler.

Both paths are empty on a prebuilt-BSP resolve, so the copy step is a strict no-op
there. When enabled it is fail-loud: a missing source directory, a half-specified
mapping, or a missing board DTB aborts the build rather than producing an image
that boots to a device-tree-less kernel.

**Reusable staging [EXISTS].** The platform layer installs
`mkosi/runtime/ceralive-kernel-boot-staging.sh` as
`/usr/lib/ceralive/ceralive-kernel-boot-staging`, and calls that exact payload.
It writes `/usr/lib/ceralive/board-boot.json` from the resolved manifest:
`dtb_name`, `dtb_deb_dir_template`, `dtb_boot_dir`, and `kernel_package_regex`.
The package path replaces the manifest's release with `{kernel_release}`, so
a new upstream release uses its own DTB directory, not the image's original one.
The CLI takes board identity from this file, never environment overrides:

```bash
/usr/lib/ceralive/ceralive-kernel-boot-staging <rootdir> --kernel-release <release>
/usr/lib/ceralive/ceralive-kernel-boot-staging <rootdir> --kernel-release <release> --no-initrd
/usr/lib/ceralive/ceralive-kernel-boot-staging firmware-refs <rootdir> --kernel-release <release>
```

`--no-initrd` is for an extracted-package scratch root only: DTB and Image
checks still run. `firmware-refs` selects modules for that candidate release;
the build's sourced function still sweeps every installed module for pruning.
These helpers neither install nor purge packages and do not activate a slot.

Note the layouts differ and that is FINE: the retired prebuilt Armbian package
shipped `/boot/dtb-<release>/<vendor>/` with a `/boot/dtb` symlink onto it, while this copy
makes `/boot/dtb` a real directory. The selector resolves
`/boot/dtb/<vendor>/${fdtfile}` either way — U-Boot's ext4 driver follows an
intermediate symlink — so no versioned directory is synthesised here. Proven on
hardware: the failing boot that motivated §4b still read the DTB correctly
(`106449 bytes read`) off exactly this layout.

---

## 4b. The rest of `/boot` — `Image` and the initrd

The DTB mapping above was not enough, and the gap put a board into an infinite
crash-reboot loop. **Read this before adding any other kernel packaging.**

The selector's first load is `/boot/Image`. On a PREBUILT-kernel path that file
exists because the Armbian `linux-image-*` **postinst** creates it (shown here
with the release string that path used, as the historical record of what this
step had to replicate):

```sh
ln -sfv vmlinuz-<REL> /boot/Image
touch /boot/.next
linux-update-symlinks install "<REL>" "boot/vmlinuz-…"
```

and, because that package `Depends: initramfs-tools`, the `run-parts
/etc/kernel/postinst.d` at the top of the same postinst also emits
`/boot/initrd.img-<release>`. Neither is done by the kernel; both are done by
**Armbian's maintainer script and its dependency closure**.

`make bindeb-pkg` generates a postinst that does only the `run-parts`, creates no
`Image`, and declares no initramfs dependency. Replacing the prebuilt Armbian kernel
package with the built one therefore also removed `initramfs-tools` from the closure, so
`/etc/kernel/postinst.d` is EMPTY and the `run-parts` is a no-op. The resulting
`/boot` had `vmlinuz-<release>` and nothing else:

```
Failed to load '/boot/Image'
106449 bytes read in 21 ms          <- the DTB, correctly resolved
Failed to load '/boot/initrd.img'
Starting kernel ...
"Synchronous Abort" handler, esr 0x02000000
```

`install_kernel_source_boot_artifacts` in the shipped staging script
replicates that Armbian behaviour for this
path, and the platform layer installs `initramfs-tools` in its **own transaction
before** the kernel package so the hook is configured when the kernel postinst runs.
Ordering is the mechanism — in one apt invocation it is incidental, and a prebuilt
Armbian package only got it for free because of that hard dependency.

Deliberately NOT replicated: the root-level `/vmlinuz` and `/initrd.img` symlinks
`linux-update-symlinks` (from `linux-base`) maintains. Nothing on the boot path
reads them, and `linux-base` is not in this closure.

The step is gated on `KERNEL_SOURCE_KERNEL_RELEASE`, which resolves empty unless a
`kernel_source:` block was resolved, so a prebuilt-BSP path is untouched. That
variable rides the `env_names` ↔ `PassEnvironment=` lockstep like every other
subimage input.

**The build now gates on the result.** `lib/verify-boot-artifacts.sh` asserts the
emitted rootfs tar carries a resolvable `Image`, board DTB and versioned initrd, and
the orchestrator runs it at `[6b/9]` on every arm64 build. It is layout-agnostic on
purpose — symlink or real file, versioned dtb dir or not — because it checks what
U-Boot can load, not which packaging mechanism produced it. This exists because
`DRY_RUN` CI never executes the layers that populate `/boot`, and
`tests/preflash-verify.sh` (which does check) asserts the production PARTLABEL set
first, so a bench image fails there and never reaches its artifact checks.

The same verifier ships as `/usr/lib/ceralive/verify-boot-artifacts.sh`.
`--root-dir <dir> --dtb-name <name.dtb>` checks an installed or extracted root
using the same path resolution, size floors and Image magic as tar mode.
`--skip-initrd` omits only the initrd check, for scratch roots before the
initramfs hook runs. Tar invocation and its default checks are unchanged.

---

## 4c. `/boot/Image` must also be the RAW Image — `bindeb-pkg` ships `Image.gz`

§4b made `/boot/Image` **exist**. It did not make it **loadable**, and the same
path failed a second time on the other board — this time with every artifact
present, resolvable and the right size.

On a real Orange Pi 5 Plus the selector ran cleanly through the whole A/B
sequence, loaded 15,928,530 bytes of `/boot/Image` and 106,234 bytes of DTB, then:

```
15928530 bytes read in 1421 ms
106234 bytes read in 21 ms
Bad Linux ARM64 Image magic!
SCRIPT FAILED: continuing...
```

Re-loading the file by hand and dumping its first bytes named the cause outright:

```
=> ext4load mmc 1:2 0x00400000 /boot/Image
=> md.b 0x00400000 0x40
00400000: 1f 8b 08 00 00 00 00 00 02 03 ...
```

`1f 8b` is the gzip magic and `08` is deflate. `/boot/Image` was **gzip**, and
`booti` needs the raw, self-decompressing ARM64 Image — magic `0x644d5241`
(`"ARM\x64"`, little-endian) at **offset 56** of its 64-byte header
(`Documentation/arm64/booting.rst` §4). That document also states the constraint
explicitly: *"The AArch64 kernel does not currently provide a decompressor and
therefore requires decompression (gzip etc.) to be performed by the boot loader
if a compressed Image target (e.g. Image.gz) is used."*

**Where the gzip comes from.** `arch/arm64/Makefile` sets
`KBUILD_IMAGE := $(boot)/Image.gz`, and `scripts/package/builddeb` installs
`$(make -s image_name)` as `/boot/vmlinuz-<KERNELRELEASE>`. So on arm64 the
`bindeb-pkg` `vmlinuz` is `Image.gz` by default, for **both** variants — the
`edge` build log says so in one line: `GZIP arch/arm64/boot/Image.gz`. The retired
prebuilt Armbian package did not have the problem, because its framework builds
the rockchip64 family with `KERNEL_IMAGE_TYPE="Image"`.

**Why it booted on one board and not the other — the ambiguity, resolved.** It
was not a per-build artifact difference: both boards' `edge` builds emit the same
`Image.gz`. It is a per-board **U-Boot capability** difference, read straight out
of each board's staged `u-boot-config-target-1` (both packages `26.5.1`, both
SHA-256-verified):

| Symbol | `rock-5b-plus` (U-Boot **2026.04**) | `orange-pi-5-plus` (U-Boot **2017.09**) |
|---|---|---|
| `CONFIG_GZIP` | `=y` | **symbol absent entirely** |
| `CONFIG_ZLIB` | `=y` | absent |
| `CONFIG_CMD_UNZIP` | `=y` | `# … is not set` |
| `CONFIG_CMD_BOOTI` | `=y` | `=y` |
| `CONFIG_IMAGE_GZIP` | — | `# … is not set` |

Modern U-Boot's `booti_start()` (`cmd/booti.c`) sniffs the compression type and
calls `image_decomp()` before `booti_setup()`, which is why the Rock 5B+ booted a
gzip Image all the way to userspace and hid this defect for a whole release. The
Orange Pi ships the Rockchip **2017.09** vendor fork, which predates that support
entirely and has no gzip anywhere — hence `unzip` answering `Unknown command`
on its console, with no interactive workaround available at all.

That is the third instance of the same lesson in this file's neighbourhood
(`setexpr`, `loadaddr`, now gzip): **an artifact contract may not be satisfied by
a board's U-Boot happening to be able to cope.** So the raw Image is produced at
staging time:

- `install_kernel_source_boot_artifacts` reads the first bytes of
  `vmlinuz-<REL>`. On gzip it `gzip -dc`s into `/boot/Image` as a **real file** —
  a symlink to the still-compressed vmlinuz is the bug, not the fix. On an
  already-raw Image it keeps the vendor-parity symlink. Any other recognised
  container (xz / zstd / bzip2 / lz4 / lzop / lzma) is **fatal and named**,
  because guessing there ships an unbootable slot on every board.
- It then asserts the ARM64 magic on whatever it just produced. A decompression
  that *succeeds* on the wrong payload is still an unbootable slot, so success of
  `gzip` is not the property checked — the resulting magic is.
- `verify-boot-artifacts.sh` re-asserts the same magic at `[6b/9]` against the
  real emitted rootfs tar, and names the compression when it finds one, so the
  failure reads as a packaging fact rather than a bootloader mystery.

The packaged `vmlinuz-<REL>` is deliberately left exactly as `dpkg` installed it
(compressed, dpkg-owned); only `/boot/Image` is materialised. The cost is one
extra decompressed kernel in `/boot`.

Guards: `tests/boot-artifacts.bats` — gzip/xz/no-magic rejections through the
verifier on both layouts, and the real shipped staging function driven against a
gzip vmlinuz (real decompressed file, byte-identical to the source Image, vmlinuz
untouched), a raw vmlinuz (symlink preserved), an xz vmlinuz (fatal), a gzip of a
non-Image payload (fatal), and a re-run (idempotent).

---

## Released kernel reuse [EXISTS]

Kernels and images are built locally on the owner's workstation. These gates
consume artifacts; they do not authorize publication or add a kernel workflow.
See the [kernel release runbook](kernel-release.md) for the production source
pin and signed APT availability requirements. Publication remains owner-gated.

Release admission, `--fingerprint-from` and `--reuse-deb` live in the separate
`lib/kernel/released.sh` entrypoint, selected by the orchestration layer.
It sources the unchanged producer's validators/fingerprint function and calls
the producer for actual compilation. It never overrides or edits that function.
`lib/build-kernel.sh` and the other fingerprinted inputs remain byte-identical
to stack `9b89e6f`, except for the revision-5 nftables-reject fragment and
required-list changes: release orchestration cannot change a kernel's identity.
`tests/fixtures/kernel-producer.sha256` freezes that baseline and the coverage
function; `tests/kernel-producer-identity.test.sh` also proves that changes to
release-only files leave the computed fingerprint unchanged.

`ci/check-kernel-version-monotonic.py` uses system `dpkg --compare-versions`,
so revision 10 sorts after revision 9:

- `--candidate` compares the manifest with full local `kernel/v*` tag history.
  Equal released versions must retain their family fingerprint; changed
  fragments, epoch inputs or builder closure require `bump package_version`.
  `--artifact FILE` checks a built candidate's actual closure/epoch too.
  Pre-build checks use the released closure/epoch with current pins/source files.
- `--published` requires a source-build/publication candidate to exceed every
  released kernel version. Debug `-test` kernels remain local and unpublishable.
- `--floor` prints the maximum released kernel and published OS sidecar version
  (`--os-releases DIR`), or `none` before any publication. `--version V` also
  refuses `os_kernel_below_floor` when V is lower.

For local history, set `CERALIVE_KERNEL_HISTORY_DIR`: each `<version>/` contains
`kernel-artifact.json`, `resolved.config`, `built-modules.txt` and `SHA256SUMS`.
The gate checks metadata, checksum identity and closure. Otherwise it reads
release metadata with `gh`, requesting those four names only, never a `.deb`.
Every workflow job using the gates fetches full tags. Tests use fixtures/stubs.

Image fetch selects exactly `<package>=<version>`/arm64 from the existing
GPG-verified first-party APT index with build mTLS inputs. Selection lives in
`lib/fetch/bsp.sh`, outside REPOS and FIRST_PARTY_APT_PKGS. The configured origin
and signed Filename must stay at `https://apt.ceralive.tv`; the kernel download
does not follow redirects. Digest and control fields are checked before staging.

At `[2b/9]`, an APT selection bypasses compilation and the local/remote kernel
artifact cache. Release **metadata only** must match the APT archive's SHA-256
and family fingerprint, and include the board in `validated_boards`. The stage
restores the `.deb`, config and module inventory. The board's own four-axis
package/DTB validation, config survival/closure, staged-name uniqueness and
installed boot-artifact gates still run. The final lock keeps the authenticated
`ceralive-kernel` APT digest; only an unpublished local kernel gets source-built
commit/artifact provenance.

A signed-index miss permits a higher unpublished local version to compile.
An unusable index, bad signature, origin or digest is fatal, never a fallback.
Production candidates and `--release` image builds refuse `kernel_not_on_apt`
on a miss. The separate `--kernel-only --release` command remains a local build.

## 5. Integration semantics

Three things change when a `kernel_source:` block resolves, and only then:

1. **Armbian fetch is suppressed** for the kernel/DTB package names.
   `resolve.py` derives `KERNEL_SOURCE_SUPPRESSED_PACKAGES` as the union of the
   *pre-overlay* family names (still present in the family file, which
   `fetch-debs.sh` reads directly) and the *post-merge* built names.
   The orchestrator forwards it as
   `CERALIVE_KERNEL_SOURCE_SUPPRESSED_PKGS`, and `collect_declared_bsp_pkgs`
   filters it out. After authenticated APT selection, `resolve.sh --kernel-apt`
   removes the selected kernel name from suppression; BSP code still excludes
   it from Armbian and obtains its bytes only from CeraLive APT.
   **U-Boot and firmware are never in that set** and stay
   prebuilt-fetched.

   The list is *derived*, never authored: the schema rejects a manifest that
   tries to declare it, because a hand-written suppression list would drift from
   the replacement list the moment either changed.

2. **The built package names replace the family's** for resolver and orchestrator
   purposes. That falls out of the ordinary variant merge — the overlay's
   `kernel_packages` replaces the family array — and the names are validated
   against the real built control fields ([§3](#3-the-build-backend--and-what-it-is-not)).

3. **A staged-package uniqueness check** fails the build if any package name has
   **both** a fetched and a locally-built candidate. Suppression is what should
   make that impossible; this check is what proves it did. Without it, mkosi's
   local repository would silently pick one by version and the image would ship a
   kernel nobody chose — a plausible-looking image instead of an error, which is
   the worst failure mode available here.

Stage order in `lib/orchestrate.sh` is `[2/9] fetch` → `[2b/9] kernel build` →
uniqueness check → `[3/9] partition`. The build sits after the fetch so the check
sees the complete fetched set, and before partitioning so the built `.deb` flows
through exactly the same classification and staging path as a fetched one.

---

## 6. How the production path is proven unmoved

`tests/manifests/fixtures/production-baseline/<board>.params` holds the
resolver's full output for all three shipped boards. `variant-contract.bats` diffs
the live resolver against those fixtures for `rock-5b-plus`, `orange-pi-5-plus`
and `x86-minipc`, with no variant, with an explicit `--variant default`, and with
`CERALIVE_KERNEL_VARIANT=default`.

The directory was `vendor-baseline/` while the prebuilt Armbian BSP was the bare
default. When that track was retired the two rk3588 files were re-captured from
the mainline `edge` default and the directory renamed to say what it holds;
`x86-minipc.params` is byte-unchanged, because its family declares no variants
and no `default_variant`, so "the bare default" still means "apply no overlay"
there — which is what makes it the proof that the whole mechanism is opt-in.

The comparison carries an explicit **non-vacuity** leg: the same diff run against
the `edge-test` resolve must **fail**. A golden-file check that silently compares
nothing is worse than no check, so the suite proves the check can fail.

Alongside it: `VARIANTS_*` must never appear in any flattened param set, the
suppression set arithmetic is proven in both directions by the two
`fetch suppression:` legs (with and without the suppression list, the declared
BSP set must differ), and the x86 dry-run must be untouched by any of this.

---

## 6b. The fragment-survival gate — what the fragment ASKS FOR must be what ships

`scripts/kconfig/merge_config.sh -m` merges text and reports only symbols the
fragment *redefines*. It says nothing about a symbol that the following
`make olddefconfig` then **drops**, and `-m` is precisely the flag that skips
merge_config's own post-merge validation pass. So a fragment line can be
discarded in total silence: the build succeeds, the four-axis `.deb` validation
passes, `/boot` is complete, the image boots, and the driver is simply absent.

That is not hypothetical. `rk3588-edge.fragment` declared

```
CONFIG_RTW89_8852BE=m      # RTL8852BE WiFi (Rock 5B+)
```

without `CONFIG_RTW89`, the `menuconfig` that gates the whole rtw89 family
(`tristate`, `depends on MAC80211`, defaults off). `olddefconfig` discarded the
leaf. The shipped `7.1.5-ceralive-rk3588` carried `# CONFIG_RTW89 is not set`,
and a real Rock 5B+ enumerated the radio at PCI level (`10ec:b852`, class
`0x028000`) with **no driver bound, no `wl*` interface and no `rtw89*` in
`lsmod`** — while the firmware it needed (`/lib/firmware/rtw89/rtw8852b_fw.bin`,
from `armbian-firmware`) was present the whole time and `cfg80211` was loaded.
Nothing in three releases of build logs suggested anything had been lost.

`lib/verify-kernel-config.sh` closes it. It runs **inside the builder
container, immediately after `make syncconfig` and before `bindeb-pkg`** (so the
failure is fast, not one cross-compile later), mounted read-only at
`/in/verify-kernel-config.sh`, and asserts every symbol the fragment declares
against the resolved `.config`:

| Fragment line | Requirement |
|---|---|
| `CONFIG_X=y` / `=m` / `="str"` | must appear **verbatim** in the resolved config |
| `CONFIG_X=n` | must resolve to not-set (absent counts) |
| `# CONFIG_X is not set` | must resolve to not-set (absent counts) |

Exact value matching is deliberate, and it immediately found a second, quieter
instance of the same class: `CONFIG_TYPEC_FUSB302=y` had been resolving to `=m`
for three releases, because FUSB302 carries `depends on DRM || DRM=n` and arm64
`defconfig` builds DRM as a module — so kconfig caps it at `=m` however loudly
the fragment asks. Built-in versus loadable module is a real difference in what
ships, so the gate reports it rather than tolerating it; the fragment now
declares the honest `=m`.

The gate only sees symbols the fragment *names*, so the same class keeps
resurfacing wherever the fragment was silent. `CONFIG_DMABUF_HEAPS` was the third
instance (no `/dev/dma_heap`, so `mpph264enc` produced zero bytes), and
`CONFIG_NF_TABLES` the fourth — and that one is a security regression rather than
a missing feature. The `edge` kernel had **no nftables at all**, so
`ceralive-ingest-firewall.service` failed on every boot with

```
nft[182]: mnl.c:60: Unable to initialize Netlink socket: Protocol not supported
```

and the WAN-side drop of the unauthenticated RTMP `:1935` / SRT `:4001` ingest
ports was silently never applied. `CONFIG_NF_TABLES` is a tristate with a prompt
and no `default`, and the whole family (`NF_TABLES_INET`, every `nft_*`
expression, the v4/v6 halves) sits inside its `if NF_TABLES` block, so
`defconfig` never enabled it. The `NETLINK_NETFILTER` protocol `nft` opens comes
from `CONFIG_NETFILTER_NETLINK`, a promptless tristate nothing selects until
`NF_TABLES` is on — which is why the board reports a missing netlink *protocol*
and `modprobe nfnetlink` answers "module not found"; neither is the real subject.

**When the gate fires, do not silence it by deleting the line.** A dropped symbol
means its Kconfig visibility condition is unmet. Read the symbol's own Kconfig
entry, find the `menuconfig` block it sits inside and its `depends on` line, and
declare those too — a `select`ed helper symbol (`RTW89_CORE`, `RTW89_PCI`,
`RTW89_8852B`; `NF_TABLES_IPV4`, `NF_TABLES_IPV6`) needs no entry, but a
`menuconfig` parent always does.

**And read the Makefile as well as the Kconfig before you add a symbol.** The
ingest ruleset uses a `counter` statement, so `CONFIG_NFT_COUNTER` looks
obligatory — but no such symbol exists in the pinned tree (re-verified at `v7.2`,
as at `v7.1.7` before it): `net/netfilter/Makefile`
compiles `nft_counter.o` unconditionally into `nf_tables-objs`, next to
`nft_meta.o` (`iifname`) and `nft_chain_filter.o` (`type filter hook input`).
Declaring it would resolve to nothing and this gate would reject the build. The
rule is symmetric with the FUSB302 case: declare the value kconfig can actually
give, whether that is a downgrade or an omission.

Coverage: `tests/kernel-config-fragment.bats` (16 tests — the verifier's
drop/downgrade/off/absence table, the real fragment's repaired symbols (rtw89,
FUSB302, nftables) plus the `NFT_COUNTER` absence guard, a red/green pair driving
the real fragment against a reproduction of the broken 7.1.5 answer and against a
fully-honoured one, and the build-stage wiring order).

### Required/forbidden closure — stronger than declared-symbol survival

The positional invocation inside `lib/build-kernel.sh` checks only declared
symbols. To audit the complete production `edge` closure, run this from the
pipeline checkout against the **resolved** config, never against the fragment
as a substitute for that config:

```bash
lib/verify-kernel-config.sh \
  --config <resolved.config> \
  --declared manifests/kernel/rk3588-edge.fragment \
  --required manifests/kernel/required-symbols.list \
  --forbidden manifests/kernel/forbidden-symbols.list
```

For a config-only check, apply the manifest's pinned patch series to its pinned
kernel source, then run `make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
defconfig`, `scripts/kconfig/merge_config.sh -m .config <absolute-fragment-path>`,
`make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- olddefconfig`, and
`make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- syncconfig`. Supply that
`.config` to the invocation above. A full build retains the same artifact at
`mkosi/.staging/<board>/kernel-build/resolved.config`.

**PR #150 exposed the inverse of the missing-parent failure:** removing
`CONFIG_VIDEO_ROCKCHIP_RGA=m` from the fragment did not disable the driver.
At kernel `8d3ae59288f1` with patch series `365b24632940`,
`arch/arm64/configs/defconfig` explicitly sets it to `m`. Its Kconfig entry in
`drivers/media/platform/rockchip/rga/Kconfig` is a prompted tristate with no
default, depending on `V4L_MEM2MEM_DRIVERS`, `VIDEO_DEV`, and
`ARCH_ROCKCHIP || COMPILE_TEST`; the media-platform parent gates also remain
enabled. The inherited module therefore survives `olddefconfig`, and only the
full closure audit rejects it when the fragment says nothing about it.

The fix is `# CONFIG_VIDEO_ROCKCHIP_RGA is not set` beside the island's
`CONFIG_ROCKCHIP_MULTI_RGA=m`. The existing forbidden entry stays unchanged.
The ownership contract test requires the explicit disable so a future deletion
cannot pass the text-only PR gate again. This proves config policy, not a
hardware ownership or boot result. The separate artifact-bound Rock candidate
result in §1 supplies the RGA kernel-pin evidence, not this static assertion.

---

## 7. Known gaps — read before using this

Honest status requires separating kernel-on-silicon evidence from exact-image
qualification:

- **At the `v7.1.7` pin, `rock-5b-plus --variant edge` was built end to end** — a
  real cross-compile producing `linux-image-7.1.7-ceralive-rk3588` and a flashable
  `.raw` — **and flashed and booted on a real Rock 5B+.** That run cleared the MPP
  hardware-encode KNOWN ISSUE (see the pipeline `docs/agents/known-issues-deferred.md`) at that base.
- **At `v7.2`, both Rock 5B+ and Orange Pi 5 Plus booted the exact released
  Debian 13 image** reporting `7.2.0-ceralive-rk3588`. The final qualification
  used released cerastream 2026.8.6 and ceralive-device 2026.8.9; required
  product and PipeWire services are active.
- **MPP is board-proven on both.** Decode-verified 1080p and 4K outputs, concurrent
  600-buffer pipelines, and 20 teardown cycles passed. Orange passed all five
  repository smoke cases. Rock's earlier Bluetooth failure despite
  `/sys/class/bluetooth/hci0` was a disabled `bluetooth.service`, remediated before
  the final PASS; it remains superseded investigation history.
- **The final required product lifecycle rerun passes on both boards.** Each
  deterministic reproduction ran for 60+s, acknowledged a clean stop, and retained
  a healthy same-PID engine through a 3+ minute post-stop observation with zero
  watchdog aborts or restarts.
- **HDMI-RX is split by board.** Rock locked 1920×1080p59.94; todo 31 already
  records its released-stack PipeWire HDMI-audio pass. Orange returned `No locks
  available`, so its video and audio cells are `not-run`, never silent passes.
- **Kernel support checks pass on both.** `CONFIG_NET_CLS_FW=y`, the required WWAN
  module set, `pwm-fan`, and responsive thermal zones are present. Vendor
  percentage-load files are absent as expected on mainline; readable rkvenc clock
  counters provide binary idle/use evidence only.

The final v7.2 qualification verdict is therefore **PASS**, without changing the
already-shipped production-kernel decision. The earlier persisted-start,
optional-codec, BlueZ-service, and watchdog-scheduler failures are retained above
as superseded investigation history. Orange HDMI video/audio remain a non-blocking
hardware-gated `not-run` coverage gap until a source is attached. Command-backed
detail is in the todo-16 qualification record maintained by the workspace
orchestrator.

**Retired Armbian 6.1 BSP overlay status: gap never closed, and now permanent.**
Its kernel `.deb` built and validated on all four axes, but no image was ever
assembled or booted from it; the overlay is gone (tag `vendor-kernel-final`), so
the gap is closed by retirement rather than by evidence. **None of that run is
evidence about the production mainline kernel** — see §2d for the summarised
history and its Tier-1-only limits.

1. **Kernel compilation stays on the owner's workstation.** The owner-approved
   `kernel-release.yml` uses a single-job KVM runner here, never GitHub-hosted
   compute or a remote builder. It calls `ci/kernel-release.py`, the same local
   immutable candidate engine; see [`kernel-release.md`](kernel-release.md).
   The PR gate runs `DRY_RUN=1`, which
   emits the plan and touches no network, container or compiler, plus the offline
   fixture tests for that command. A real kernel build is a multi-GB clone and a
   long cross-compile; it is not part of the PR gate.

   That gap is not free, and it has been paid for once already: the first real
   build of this path hit **four** independent, board-independent defects, each
   invisible to a plan-only gate and each fatal — a stale `include/config/auto.conf`
   making the `kernelrelease` assertion unsatisfiable, two missing cross build
   dependencies in the builder image, a builder-image tag that could never be
   invalidated, and a `deb_lists_path` that reported every present DTB as absent
   (`grep -q` closing the pipe, `tar` dying of `SIGPIPE`, `set -o pipefail`
   turning that into "not found"). All four now carry static/executable guards in
   `variant-contract.bats` §26, because a static guard is the only thing a `DRY_RUN` gate
   can enforce. **Add a guard whenever you touch this path.**
2. **Config survival is not exhaustive per-symbol hardware proof.** The fragment
   resolves and compiles, and the released Trixie/v7.2 artifacts passed the bounded
   board matrix above. §6b also records hardware-confirmed missing-parent defects.
   Neither result proves every symbol individually necessary or every possible
   peripheral/workload supported; do not turn this narrower limit into a claim
   that the complete image has never been qualified.

   Worse, until §6b's gate existed the built config did not even carry what the
   fragment ASKED for: two symbols were being silently dropped or downgraded, and
   the `v7.2` bump caught a third the same way (`IP_MULTIPLE_TABLES`, parent
   `IP_ADVANCED_ROUTER` undeclared). The
   gate now makes "the fragment is honoured" a build invariant, but that is a
   weaker claim than "the fragment is right for this board" — which still needs a
   bench run per symbol.
3. **eMMC HS400 negotiation is inconsistent under this kernel, and no fix is
   staged.** On a real Rock 5B+ one `edge` 7.1.5 run logged
   `sdhci-dwcmshc fe2e0000.mmc: Can't reduce the clock below 52MHz in HS200/HS400
   mode` (×3) → `mmc0: switch to hs400 failed, err:-110` → `mmc0: Failed to
   initialize a non-removable card`, and `/dev/mmcblk0` did not appear. A fresh
   2026-08-02 bench build from the same kernel/patch pins at commit `7c98213`
   printed the warning (×4) but then initialized successfully:
   `mmc0: new HS400 MMC card at address 0001`, `mmcblk0: mmc0:0001 HCG8e 58.3
   GiB`, and `mmcblk0: p1 p2 p3 p4`. The warning and upstream driver mechanics
   are real, but the outcome is not deterministic across these builds; the
   cause of the inconsistency is not established and needs a dedicated
   investigation. This is **not** a pipeline misconfiguration: the DT node is upstream-complete
   (`mmc-hs400-1_8v`, `mmc-hs400-enhanced-strobe`, all five clocks + resets,
   `supports-cqe`), the config carries `MMC_SDHCI_OF_DWCMSHC=y` / `MMC_CQHCI=y` /
   `ROCKCHIP_IODOMAIN=y`, and the driver's `rk3588_pdata.revision = 1` selection
   is correct. Linux **v7.0** added a guard to `dwcmshc_rk3568_set_clock()` that
   `goto enable_clk`s past the DLL bypass/reset block whenever the requested clock
   is ≤52 MHz while `ios.timing` still reads HS200/HS400; through v6.17 that block
   ran unconditionally. The guard is still present in mainline `master`, so this
   is current upstream behaviour, not a regression somebody has already fixed.
   Any repair is a real kernel change (a driver patch, or a board DT patch
   dropping `mmc-hs400-*` to settle the part at HS200) carried in
   `CERALIVE/rk3588-kernel-patches` and validated on a bench board — never
   guessed at against a production eMMC. Full analysis:
   `.omo/evidence/device-platform-wave4/task-28-wifi-emmc-findings.md`; the
   later successful enumeration is recorded in
   `.omo/evidence/device-platform-wave4/task-rauc-ota-validation.md` §8a.
4. **A board's DTB filename comes from whichever kernel tree built it — RESOLVED,
   via a board-declared per-variant override.** Two kernel trees need not agree on
   a given board's DTB name — the retired Armbian BSP and the mainline source are
   the worked example. Because the board always wins the merge, a family
   variant cannot restate that name — so the **board** declares it, scoped to the
   variant. See §9 below for the mechanism; the short version is
   `variant_overrides.edge.dtb_name` in `orange-pi-5-plus.yaml`.

   **Both trees agreed on the Orange Pi 5+** — it is
   `rk3588-orangepi-5-plus.dtb` in mainline and was in the Armbian BSP too. The board was
   originally declared as `rk3588s-orangepi-5-plus.dtb`, inferred from the
   "5 Plus (RK3588S)" marketing name; the 5 Plus in fact carries the full RK3588,
   and no version of `linux-dtb-vendor-rk35xx` in the Armbian archive has ever
   shipped an `rk3588s-` spelling for it. That was corrected on the production
   path; the override is retained as an explicit assertion so a future divergence
   in either tree moves exactly one line.

   `rock-5b-plus` never needed it: it declares `rk3588-rock-5b-plus.dtb`,
   mainline builds exactly that name at both bases (the `v7.2` cross-compile
   emitted `DTC arch/arm64/boot/dts/rockchip/rk3588-rock-5b-plus.dtb`), and the
   `v7.1.7` `.deb` shipped it (228
   `rockchip/*.dtb` entries in total). Note that until the `deb_lists_path` fix in
   item 1, this board *also* failed the DTB check — with the divergence wording
   above and an empty "DTBs actually present" list. **An empty list there means the
   listing is broken, not that the DTB is missing.**
5. **The build stage never publishes, and APT publication is owner-gated and not
   available yet.** The kernel-only stage uploads nothing to apt or R2; its
   `.deb` is a build output. A version reaches `apt.ceralive.tv` only through the
   release path in [`kernel-release.md`](kernel-release.md), whose publish mode
   currently refuses pending an owner decision on apt-worker authorization.
   Production image candidates and `--release` image builds take kernel bytes
   only from authenticated CeraLive APT; a local, non-release build of an
   unpublished higher version still compiles from source. Both rules are stated
   under [released kernel reuse](#released-kernel-reuse-exists).
6. **D3 is not reopened.** The shipped kernel is the source-built mainline
   `edge` track. Its custom RAUC bootloader adapter is unchanged; see
   [`kernel-currency-watch.md`](kernel-currency-watch.md) for its remaining
   maintenance criteria.
7. **The `edge` `.deb` is byte-reproducible from the pins.** Debian packaging
   timestamps come from the pinned kernel commit's committer time, exported as
   `SOURCE_DATE_EPOCH`/`KBUILD_BUILD_TIMESTAMP`, and `scripts/package/mkdebian`'s
   wall-clock `date -R` is rewritten to that epoch before `bindeb-pkg`. Two
   independent local builds of `7.2.0-ceralive1` and one Orange Pi 5+ build
   produced identical bytes for the `.deb`, `kernel-artifact.json`,
   `resolved.config`, `built-modules.txt` and `SHA256SUMS`. `git am` still creates
   commits whose IDs are not reproducible, and that is why
   `CONFIG_LOCALVERSION_AUTO=n` and the `kernelrelease` assertion matter: nothing
   in the package may consume them. Byte identity is a build property, not a
   publication or a hardware result.

---

## 8. Board variant overrides — when a board fact differs per variant

The merge order is `family -> variant -> board`, and **the board wins last**. That
is intentional and tested: a variant must never be able to restate a
board-specific fact. It also means a variant cannot fix the one thing that
genuinely differs per variant *and* per board — the DTB filename, which follows
whichever kernel tree the DTB came from.

So the **board** (never the family) may declare a `variant_overrides:` map:

```yaml
# manifests/boards/orange-pi-5-plus.yaml
dtb_name: rk3588-orangepi-5-plus.dtb         # production `edge` default

variant_overrides:
  edge:
    dtb_name: rk3588-orangepi-5-plus.dtb     # mainline (same name at v7.1.7 and v7.2)
```

The rules, all enforced:

* **It is applied AFTER the board**, so board-wins-last is strengthened, not
  weakened — the override is a board fact that happens to be scoped to a variant.
  A plain family-variant overlay still loses to the board exactly as before.
* **The key is stripped before flattening whether or not a variant is selected**,
  the same discipline as the family's `variants:`. A board that declares one
  resolves byte-identically on the default path to a board that never did — pinned
  by the same `production-baseline/*.params` golden fixtures.
* **It is deliberately narrow**: `dtb_name` is the only permitted field. This is a
  DTB-naming mechanism, not a general board-overrides-the-variant escape hatch.
  The schema rejects anything else, and `default` is reserved exactly as it is for
  `variants:`.
* **An override naming a variant the family does not declare is FATAL on every
  resolve**, including the default path. A typo'd name that silently never applied
  would be the worst possible outcome for a mechanism whose entire job is to
  change one filename.

Because `DTB_NAME` is a single resolved parameter, one override moves every
consumer together — the U-Boot `fdtfile`, the disk assembler, the platform DTB
install mapping, and `build-kernel.sh`'s validation of the built `.deb`. There is
no second place to keep in sync.

`rock-5b-plus` declares no override and needs none.

---

## 9. Files

| Path | Role |
|---|---|
| `manifests/schema/family.schema.json` | `variants:` map + `kernel_source:` `$defs` |
| `manifests/schema/board.schema.json` | `variant_overrides:` map + its `$defs` |
| `manifests/boards/orange-pi-5-plus.yaml` | the `edge` DTB-name override |
| `manifests/families/rk3588.yaml` | the `edge` + `edge-test` variant declarations + every pin |
| `manifests/kernel/rk3588-edge.fragment` | the `edge` Kconfig fragment (defconfig mode) |
| `lib/resolve.py` | variant merge, `variants:`/`variant_overrides:` stripping, derived suppression set |
| `lib/resolve.sh` | `--variant` / `CERALIVE_KERNEL_VARIANT` |
| `lib/build-kernel.sh` | the build stage ENTRY: CLI, knobs, the injected container script, `main()` |
| `lib/kernel/config.sh` | input validation + DEFCONFIG vs CONFIG-FILE resolution (§2c) |
| `lib/kernel/checkout.sh` | `fetch_pinned_tree` — bounded retry, pin assertion, publish (§3) |
| `lib/kernel/builder.sh` | builder-container management + the build-job preflight (§3b) |
| `lib/kernel/package.sh` | built-`.deb` identity + `deb_lists_path` DTB proof (§4) |
| `ci/Dockerfile.kernel` | the builder image (base digest comes from the manifest; apt closure pinned to the Debian snapshot `20260925T000000Z`) |
| `lib/orchestrate.sh` | stage wiring, suppression export, uniqueness check |
| `lib/fetch-debs.sh` | suppression filter in `collect_declared_bsp_pkgs` |
| `mkosi/mkosi.images/platform/mkosi.postinst` | the DTB install mapping + the `/boot` artifact mapping (§4b) |
| `lib/verify-boot-artifacts.sh` | the `[6b/9]` build gate on `/boot` completeness |
| `mkosi/runtime/ceralive-kernel-boot-staging.sh` | shipped DTB/Image staging and release-scoped firmware references |
| `lib/verify-kernel-config.sh` | the in-container config-survival gate, both modes (§2c, §6b) |
| `tests/boot-artifacts.bats` | the `/boot` contract for BOTH kernel paths |
| `tests/kernel-config-fragment.bats` | the fragment-survival contract (§6b) |
| `tests/kernel-build-resilience.bats` | fetch retry, never-retried pin mismatch, build-job preflight (§3b) |
| `tests/variant-contract.bats` §26 | 36 tests, incl. the byte-identity proof and its teeth |
| `tests/manifests/fixtures/production-baseline/` | the golden resolver output for the PRODUCTION resolve |

## Family outputs and reuse limits

The kernel-only build lane is [EXISTS]:
`./build rk3588 --kernel-only` (or either board name) builds one family artifact,
then extracts and gates it separately for every board in that family. It emits
the `.deb`, `resolved.config`, `built-modules.txt`, `kernel-artifact.json` and
`SHA256SUMS` under `mkosi/build/kernel-only/rk3588/` only after all boot and
pinned-firmware checks pass. Firmware uses exactly the image's Bluetooth/UHID
closure and its two reviewed hardware gaps; other modules' firmware is not
gated in this kernel-only lane. Full image builds additionally enforce
[final-rootfs firmware closure](firmware-closure.md) after the size gate.
`DRY_RUN=1` prints only resolution and kernel work;
`--release` rejects debug variants. This does not publish or qualify hardware.
See [kernel build details](kernel-build-from-source.md#kernel-only-build-lane-exists).

Released kernel reuse is [EXISTS]. When the pinned version is published, image
builds select it from the authenticated `apt.ceralive.tv` index, verify its bytes
against immutable release metadata and restore its config/module inventory
without compiling. `--release` image builds and production candidates refuse
`kernel_not_on_apt`; local builds may compile only an unpublished version above
all released kernels.
The production source pin is `7.2.0-ceralive10`. Kernel-patches PR #35 fixes
Rock 5B+ USB-C camera attachment in both plug orientations and handles queued
FUSB302 Power Delivery messages on both boards. Revision 9 was last published
to stable APT. Revision 10 still needs a build, a two-board drill and publication.
See [identity and version gates](kernel-build-from-source.md#released-kernel-reuse-exists).
The non-fingerprinted `lib/kernel/released.sh` entrypoint owns release admission
and reuse; the fingerprinted producer and its inputs stay byte-identical to the
verified stack except for the revision-5 reject fragment and required list.
A digest and exclusion regression protects that boundary.

## Local and remote artifact checks

A source-kernel dry run exits after emitting the fetch and kernel plans; it does
not send the intentionally empty staging tree through package or BSP validation.
A real source-kernel build retains `resolved.config` (the exact post-
`olddefconfig` configuration) and `built-modules.txt` (the sorted `.ko`
inventory) beside the kernel `.deb` under
`mkosi/.staging/<board>/kernel-build/`.
With `CERALIVE_KERNEL_ARTIFACT_CACHE=auto` (the default), a successful build also
stores these three files with per-file SHA-256 in
`mkosi/cache/kernel-artifacts/<input-key>/`. A subsequent exact-input build
reuses them only after validating the checksums, Debian identity/board DTB and
resolved Kconfig survival plus required/forbidden symbols. A corrupt entry is
discarded and rebuilt. `CERALIVE_KERNEL_ARTIFACT_CACHE=0` disables both lookup
and storage; any other value is refused. The input key includes source/patch/config
pins, ordered fragment bytes, variant, output identity and timestamp, the actual
builder image ID and build/verifier code bytes. It does not use mtimes. This is a
local build cache, not an image or board qualification receipt.

With `CERALIVE_REMOTE_CACHE=auto` (default), a local kernel miss can fetch
`https://build-cache.ceralive.tv/kernel/<input-key>/` before compiling. The four
files must pass `manifest.json` digests, Debian identity/board DTB checks and
resolved Kconfig survival plus required/forbidden closure before local reuse.
A bad or unavailable remote entry falls back to the source build. The separate
real-CI-runner cache-hit timing proof remains open.

## Kernel Build From Source (the production path)

The island `v2026.9.4` RGA ownership pin **passed artifact-bound Rock 5B+
qualification on 2026-09-15**, including restoration to production B. This is
sufficient for this memory-routing pin, not a fleet-release or post-rebase
image-qualification claim. Changes require independent exact-head review before
merge; there is no separate owner-authorization merge gate. The fail-closed reset behavior retains
memory and power until reboot and refuses unload; fault-injected recovery was
not exercised. Release coordinates, rollback pin and qualification scope are in
[`kernel-build-from-source.md`](kernel-build-from-source.md#rga-ownership-candidate--island-v202694).

**RK3588 kernels come from pinned source.** The old prebuilt Armbian kernel path is retired.
Image builds reuse authenticated APT releases. Production and `--release` image builds refuse a miss;
they never compile a replacement. The x86 Debian kernel is separate. RK3588 declares two variants:

```bash
./build rock-5b-plus                            # the PRODUCTION default (= edge)
./build rock-5b-plus --variant edge             # the same thing, named explicitly
./build rock-5b-plus --variant edge-test        # debug sibling; NEVER released
```

`rk3588` declares `default_variant: edge`, so the mainline source-built kernel is
what a variant-less build produces. That key is a POINTER, not a copy of the
pins: copying the `edge` block to the family top level would force `edge-test`
(which `extends: edge`) to restate its parent's pins — the exact byte-for-byte
drift `extends` exists to prevent.

| Variant | Kernel | Patch series | Built package |
|---|---|---|---|
| `edge` | mainline `v7.2` | `CERALIVE/rk3588-kernel-patches` | `linux-image-7.2.0-ceralive-rk3588` |
| `edge-test` | `extends: edge` — same source, plus KASAN/lockdep and fault injection | (inherited) | `linux-image-7.2.0-ceralive-rk3588-test` |

**The Armbian vendor 6.1 BSP track is RETIRED** — both the prebuilt overlay and
the source-built one that rebuilt it with the HDMI-RX audio-capture series. Their
overlays, pins, bootloader rows, fixtures and tests were all removed and are
preserved at the annotated tag `vendor-kernel-final`
(`git show vendor-kernel-final:<path>`). Two mechanisms that track forced into
`build-kernel.sh` deliberately SURVIVE it, because they are the general answer to
a general problem and the next BSP track will need them: a commit-only source
checkout (for a branch that publishes no tags) and config-FILE mode (start from a
complete published `.config` instead of a defconfig). Both stay schema-gated and
tested. See
[checkout](#2b-two-source-checkout-shapes) and [configuration](#2c-two-config-modes).

Every input is exact-pinned — the kernel commit, the patch-series commit (an
immutable SHA, never a branch), the kernel config's source revision, and the
builder container digest — and each pin is verified after checkout, so a moved
tag or a moved branch fails the build instead of silently building different
source. A source whose branch publishes no tags at all is fetched by exact commit
rather than given a fabricated tag. The backend is plain
kernel `make bindeb-pkg`; the Armbian build framework is consulted for the
branch→version mapping and for the plain `.config` file it publishes, and is
never invoked as the build system.

Each of the three network fetches has three total attempts by default under a
`timeout(1)`, and every attempt runs in a private directory destroyed *before*
it starts — a tree half-written by a killed clone would otherwise make each
retry fail deterministically, so one blip would present as a total outage. A
**pin mismatch is never retried**: it is checked after the retry loop and fails
on the spot, because a moved tag or a squash-merge-orphaned SHA is permanent and
re-fetching it three times only misreports it as a network fault. Nothing is
published at the path the build reads until it has verified.

`make -j` is derived as `min(cpus, memory budget / 2 GiB)` rather than plain
`nproc`, because a kernel compile job peaks around 1-2 GiB and a core-rich,
memory-thin builder gets OOM-killed deep inside `bindeb-pkg` after every pin has
already passed. Both inputs are **cgroup-aware** (see [build parallelism](image-reference.md#build-parallelism--cgroup-aware-and-configurable)),
so a containerized build plans against the CPUs and memory it actually has.
`CERALIVE_KERNEL_BUILD_JOBS` still overrides it, but is clamped to the
memory-derived ceiling unless `CERALIVE_KERNEL_BUILD_JOBS_FORCE=1` says otherwise.

Selecting the variant suppresses the Armbian fetch of kernel/DTB packages
(U-Boot and firmware stay prebuilt-fetched), replaces their names with the built
ones, and fails the build if any package name ends up with both a fetched and a
built candidate.

Both variants use arm64 `defconfig` plus
[`manifests/kernel/rk3588-edge.fragment`](../manifests/kernel/rk3588-edge.fragment)
(`edge-test` merges a second, debug fragment on top of it, in that order). The
alternative — config-FILE mode, starting from a complete published `.config` —
is still supported and schema-gated, but no shipped variant uses it since the
vendor BSP track was retired.

Either way `lib/verify-kernel-config.sh` asserts inside the builder that every
symbol the declared config names survived `olddefconfig` — a leaf whose
`menuconfig` parent is off is otherwise dropped in complete silence. Four real
defects have been found that way, each disabling a whole capability on a booting,
validating image: no RTL8852BE WiFi (`CONFIG_RTW89`), no `/dev/dma_heap` for MPP
encode (`CONFIG_DMABUF_HEAPS`), a `=y` that had been resolving to `=m` for three
releases (`CONFIG_TYPEC_FUSB302`), and no nftables at all — which failed
`ceralive-ingest-firewall.service` every boot and left the WAN-side drop of the
unauthenticated RTMP/SRT ingest ports unapplied (`CONFIG_NF_TABLES`). A fifth was
caught at the `v7.2` base bump before it shipped: `CONFIG_IP_MULTIPLE_TABLES` was
declared without its `depends on` parent `CONFIG_IP_ADVANCED_ROUTER`, so the
`ip rule` band CeraUI's uplink steering selects into would have been dropped in
silence.

A config-file-mode variant may additionally name a small, reviewed
`config_absent_symbols` list — the symbols a published upstream config names for
**out-of-tree** drivers its own build framework copies in and this pipeline
deliberately does not. No such list is committed today (the one that existed
belonged to the retired vendor BSP track), but the mechanism is live and gated,
and it is not an escape hatch: a listed symbol that *did* survive fails the build
as a stale exception.

**The production resolve is pinned byte-for-byte** by the committed golden
fixtures at `tests/manifests/fixtures/production-baseline/`, with a non-vacuity
leg proving the same comparison fails on `edge-test`. The historical released
Trixie/mainline artifacts were built and OTA-validated on both RK3588 bench
boards; this does not qualify every later pin combination. That two-board PASS used cerastream v2026.8.6 /
ceralive-device v2026.8.9: both deterministic reproductions streamed for 60+s,
stopped cleanly, and observed 3+ post-stop minutes with zero watchdog aborts. The
earlier `start_invalid`, BlueZ, and Orange HDMI-stimulus findings are superseded
investigation history; Orange HDMI remains a non-blocking hardware-gated `not-run`
coverage gap. Full detail:
[known gaps](#7-known-gaps--read-before-using-this);
remaining independent hardware gaps: [`docs/DEFERRED.md`](DEFERRED.md).

## Kernel Tracks

Which patch repository feeds the default `edge` and optional `edge-test` variants, the pin chain from each
repo's `kernel-pin.env` through to `rk3588.yaml`, and where each track's
retire-on-merge status is tracked — a thin index, not a restatement — lives in
[`docs/kernel-tracks.md`](kernel-tracks.md).

## Kernel Currency Watch

The historical decision allowed the Trixie migration to proceed to **mainline 7.2 + Rockchip MPP**. Both
supported boards proved the existing MPP userspace ABI against the mainline
kernel, and a real Debian 13 arm64 install resolved the exact URL/SHA-pinned
`.deb`s unchanged. The explicit W3/W4 kill-switch verdict is **PROCEED** in
[`docs/kernel-currency-watch.md`](kernel-currency-watch.md).

The MPP **userspace** that makes either kernel track's HW encoders reachable from
GStreamer (`gstreamer1.0-rockchip-ceralive` + `librockchip-mpp1` + `librga2-ceralive`) is not in
Debian or the Armbian feed. It is baked from exact pinned upstream release assets,
verified by SHA-256, in
[`manifests/rk3588-userspace-deb-versions.txt`](../manifests/rk3588-userspace-deb-versions.txt)
(fetched by `fetch_rk3588_userspace`) — no live third-party apt source is added.

The RGA pin selects released CeraLive **R1 `1.10.5+ceralive.1`**, including the
YUV-destination blend-validation fix needed by composition. The runtime provides
the old `librga2 (= 2.2.0)` dependency and retains SONAME `librga.so.2`. Both
Radxa and R0 rows are commented above it for rollback. This remains a platform-layer
URL+SHA swap, never a `REPOS` or `FIRST_PARTY_APT_PKGS` addition. The matching
`librga-ceralive-dev` artifact remains a separately distributed build dependency,
indexed, retained and protected alongside the runtime; it is not installed in
the device image. Its matching URL+SHA coordinate is pinned separately in
`manifests/librga-dev-deb-versions.txt` and checked alongside the runtime.
Exact artifacts, stable-index serving proof and the missing-`ldconfig` trigger
caveat: [`R1 librga pin`](librga-r1-pin.md). This pin claims no image build,
fresh-image board result, normal-loader activation or working PiP.

**`libmali` is RETIRED, with the vendor kernel track.** No variant declares it
and its URL/SHA pin is deleted (recoverable at the `vendor-kernel-final` tag).
The production kernel drives the same Mali-G610 through the in-tree open
`panthor` DRM driver with Mesa userspace. Re-adding the blob would not merely
fail to help: it is ABI-bound to Rockchip's out-of-tree module and its
`/dev/mali0`, which a mainline kernel never creates, and its `ld.so.conf.d`
drop-in would capture `libEGL`/`libGLESv2`/`libgbm` image-wide for a driver that
cannot work — removing GL rather than degrading it.
