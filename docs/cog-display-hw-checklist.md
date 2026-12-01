# Cog Display Add-On — On-Hardware Render QA Checklist

**Status:** `[GREENFIELD]`: requires a physical RK3588 board and the verified
bench activation input described in §2.
**Scope:** image-building-pipeline (chassis/packaging) + CeraUI (add-on manager runtime).
**Gate:** the SAME hardware gate as kiosk Tasks 26/27/28 (Task 1 spike: NO-GO — no
RK3588 reachable from the dev environment).

This is the concrete, step-by-step checklist an operator runs **once a physical
RK3588 board (Radxa Rock 5B+ or Orange Pi 5+) with an attached display is in
hand** to clear the Cog render-QA gate. Everything provable WITHOUT hardware is
listed in §8. Emulated manager checks do not prove the complete Cog descriptor
or a signed activation.

The packaging spec this validates is `docs/cog-display-addon.md` (acquisition,
GPU strategy, measured size). The render items below are its §7 "hardware-gated
caveats" turned into an executable runbook.

> **Why this is gated, stated plainly:** Cog rendering depends on the real
> Mali-G610 being bound by the `panthor` kernel driver and driven by Mesa's
> `panthor_dri.so`, plus the actual DSI/HDMI display and touch panel. None of
> that exists in an emulator. No claim that "Cog renders" is valid until every
> REQUIRED item below is checked on the board, with the evidence captured.

> **What moved at the trixie/mainline migration** (read this before running the
> list — several steps target different files than they used to):
>
> | | Was (bookworm + vendor BSP) | Now (trixie + mainline `edge`) |
> |---|---|---|
> | Kiosk closure | `cog` 0.16.1, `libwpewebkit-1.1-0` 2.38.6 | `cog` **0.18.4-1+b1**, `libwpewebkit-2.0-1` **2.48.3-1** |
> | GPU kernel driver | Rockchip out-of-tree Mali, `/dev/mali0` | **`panthor`**, `/dev/dri/renderD*` |
> | GPU userspace | `libmali-…-wayland-gbm` from the Platform layer | **Mesa**, carried inside this add-on's own `.raw` |
> | Where to look for it on the board | `/usr/lib/aarch64-linux-gnu/libmali*` | `/usr/lib/aarch64-linux-gnu/dri/panthor_dri.so` |
>
> The software half of §1 is no longer only "proven against a stub": the real
> trixie closure has been downloaded, pruned and squashed, with the transcript in
> `.omo/evidence/cerastream-glibc-pipewire-network-ui/todo14-cog-closure.txt`.
> What is still entirely unproven is everything from §2 onward.

---

## 0. Pre-flight (host + board)

- [ ] Board: Radxa Rock 5B+ **or** Orange Pi 5+ (RK3588), display
      connected (HDMI out **or** DSI panel), touch panel wired if testing touch.
- [ ] A CeraLive image built for the target board boots to login and
      `ceralive`/`ceraui.service` is `active` (run `tests/realhw-smoke.sh`
      LIVE mode first: `BOARD_IP=<ip> BOARD=<board> tests/realhw-smoke.sh`).
- [ ] The board is running the **mainline `edge`** image (this runbook no longer
      targets the vendor track). Confirm `uname -r` reports the `-ceralive-rk3588`
      release, and that the `panthor` driver bound the GPU:
      `ls -l /sys/class/drm/` shows a `renderD*` node whose
      `device/driver` symlink resolves to `panthor`.
- [ ] **`libmali` is ABSENT.** `ls /usr/lib/aarch64-linux-gnu/libmali*` must find
      nothing and `ls /etc/ld.so.conf.d/` must contain no `*-mali.conf`. A
      surviving blob captures `libEGL.so.1`/`libGLESv2.so.2`/`libgbm.so.1`
      image-wide for a driver the mainline kernel cannot serve, so this check is
      a prerequisite, not hygiene — if it fails, stop and fix the image.
- [ ] The Runtime layer provides the GLVND/Mesa front half and it is intact:
      `libEGL.so.1`, `libEGL_mesa.so.0`, `libgbm.so.1` and `gbm/dri_gbm.so` all
      present under `/usr/lib/aarch64-linux-gnu/`. (These are NOT pruned; only
      the four Gallium/LLVM globs are — see `cog-display-addon.md` §5.)
- [ ] Confirm the base image is missing the four paths named by the Runtime
      layer's `RemoveFiles` BEFORE merging the sysext, so §2's overlay claim is
      falsifiable. Use those globs, not the target's resolved version names:
      `ls /usr/lib/aarch64-linux-gnu/libgallium-*.so
      /usr/lib/aarch64-linux-gnu/libLLVM*.so*
      /usr/lib/aarch64-linux-gnu/libz3.so*
      /usr/lib/aarch64-linux-gnu/dri/*_dri.so` → no match.
      The exact `libLLVM` and `libz3` filenames depend on the target closure and
      belong in the artifact check, not this base check.
- [ ] Add-on signing public keyring baked at
      `/usr/share/ceralive/addon-keyring.gpg`.
- [ ] Record the signed digests from §1 for the descriptor that §2's baked
      activation path must carry. The checked-in values are placeholders, and a
      repo-only edit does not reach the device.

---

## 1. Build + sign the real Cog sysext (REQUIRED — needs an arm64 build)

The software-path QA proved the build+sign pipeline against a STUB staging tree
(`test-results/task-36-cog-sysext.txt`), and the trixie closure itself has since
been downloaded, pruned and squashed for real (`todo14-cog-closure.txt`). What is
still owed here is the SIGNED per-board artifact, which needs the add-on signing
key.

**Blocked prerequisites:** an already-provisioned approved add-on signing GnuPG
home; an image build whose `ADDON_KEYRING_B64` carries that approved public
keyring; and a baked `cog-display` descriptor for §2. Without the signer, the
build produces dev-signed artifacts. Without the approved keyring and baked
descriptor, activation and render QA stay open. The builder creates a throwaway
dev key when the signing home holds no secret key, even if `--keyring` points at
an empty directory. With `ADDON_KEYRING_B64`
unset, the build forwards the committed dev public key (or an empty keyring when
that file is absent), so the image does not trust the approved signer.

- [ ] Before building, require the approved secret key already provisioned in
      `$approved_addon_signing_home`: `gpg --homedir
      "$approved_addon_signing_home" --with-colons --list-secret-keys` must show
      the key whose public half is in the target's baked keyring. Do not create,
      import or enroll a key for this gate.

- [ ] In the emulated-arm64 **trixie** build chroot, download the closure per
      `cog-display-addon.md §4.1`:
      `apt-get install -y --no-install-recommends --download-only -o Dir::Cache::archives="$staging" cog cage mesa-libgallium libgl1-mesa-dri`
- [ ] Extract the `.deb`s in scratch and prepare a separate `$staging_root`
      containing only the needed `/usr` and `/opt` payload. Do not pass the
      unrestricted extraction: the builder refuses top-level `/etc` or `/var`.
      If the add-on depends on configuration or state there, account for it
      outside the sysext before proceeding. Build a signed `.raw` for EACH
      board variant in `cog-display.sysext.conf`
      (`SYSEXT_BOARD_VARIANTS="rock-5b-plus orange-pi-5-plus"`). Do NOT pass a
      literal `--os-version` — it defaults from `manifests/target-release.env`:
      ```
      lib/build-feature-sysext.sh \
        --feature cog-display --board rock-5b-plus \
        --deb-staging "$staging_root" --out dist/ \
        --keyring "$approved_addon_signing_home"
      ```
      Repeat with `--board orange-pi-5-plus`. `staging_root` is the prepared
      payload, not the `.deb` download directory.
      `$approved_addon_signing_home` is the operator's already-provisioned
      approved add-on signing GnuPG home, whose public half must match the
      target image's `/usr/share/ceralive/addon-keyring.gpg`. Without
      `--keyring` the builder uses its dev home (default `.dev-addon-keys/gnupg`).
      If the chosen home holds no secret key, it generates a throwaway key in
      that home, including an explicitly supplied empty home. Stop before
      building if the approved key is missing; a dev-signed artifact is not
      activation material.
- [ ] Confirm the three artifacts per board exist:
      `cog-display-<board>-<os_version>.raw`, `.raw.sha256`, `.raw.sig`. The
      builder self-verifies only against the public keyring it exported from
      `--keyring`, so also verify each `.raw.sig` against a read-only copy of the
      actual target image's `/usr/share/ceralive/addon-keyring.gpg`
      (`gpgv --keyring <copy> <raw>.sig <raw>`). Do not import or enroll
      anything. If that verification fails or the target keyring is unavailable,
      the artifact has no activation proof.
- [ ] **Exclusions checked by hand, all eight scaffold basenames:** the generic
      `lib/build-feature-sysext.sh` copies `/usr` and `/opt` verbatim; it does
      not read `SYSEXT_EXCLUDE_NAMES` or `SYSEXT_FORBID_PACKAGES`, so a build can
      carry an excluded blob. Set `raw` to that board's `.raw` file and check
      the complete listing for
      `libmali.so*`, `libmali-*.so*`, `libEGL.so*`, `libgbm.so*`,
      `librockchip_mpp.so*`, `librockchip_vpu.so*`, `libgstrockchip*.so*`, or
      `gstreamer1.0-rockchip*` basenames:

      ```bash
      listing="$(unsquashfs -l "$raw")" || exit 1
      if grep -E '/(libmali\.so|libmali-.*\.so|libEGL\.so|libgbm\.so|librockchip_mpp\.so|librockchip_vpu\.so|libgstrockchip.*\.so|gstreamer1\.0-rockchip)[^/]*/?$' <<<"$listing"; then
        exit 1
      elif [ "$?" -ne 1 ]; then
        exit 1
      fi
      ```

      Only a successful listing with no matches passes. If a basename matches,
      rebuild the staging tree without that file.
- [ ] **The GPU half IS present, from the actual extracted tree:** choose a
      new scratch destination `$verify_root` for each board, never a reused
      extraction. Require `unsquashfs -no-progress -d "$verify_root" "$raw"` to
      succeed on that board's raw,
      then require executable `usr/bin/cog` and `usr/bin/cage`, and a resolvable
      chain to `libgallium-*.so`, `libLLVM.so.*`, `libz3.so.*` and
      `dri/panthor_dri.so` inside `$verify_root`. Follow each symlink to its
      final target inside the tree. If any required file or final target is
      missing, mark artifact proof blocked and stop; do not claim the GPU half
      from a listing alone.
- [ ] **Forbidden packages checked from the deb inventory:** require a
      nonempty set of downloaded `.deb`s for the board and a successful
      `dpkg-deb -f "$deb" Package` with a nonempty name for every file. If a
      read fails, stop; an empty or partial report proves nothing. From the
      complete inventory, confirm none is `chromium`, `chromium-common` or
      `libmali-valhall-g610`. The `.raw` path scan does not prove package
      inventory, and the builder does not enforce `SYSEXT_FORBID_PACKAGES`.
- [ ] Record the MEASURED `.raw` size and compare it to the `cog-display-addon.md §6`
      figures (**353 172 379 B installed / 111 521 792 B squashed**, measured
      off-hardware with the scaffold's zstd-19 packer). The installed figure is
      comparable; the generic builder's default compression will differ from the
      squashed figure. A large installed-size deviation means the closure
      resolved differently from the recorded index, so investigate before
      proceeding.
- [ ] Before activation, record `artifact.sha256` and both board entries'
      `sha256` values under `boardVariants` in `manifests/addons/cog-display.json`
      from the signed outputs. Run `python3 ci/validate-manifests.py`. These
      digests are bench prerequisites; record the tested package pins in
      workspace `versions.yaml` only after QA passes (§7).

---

## 2. Stage + activate on the board (REQUIRED)

The pinned CeraUI v2026.11.7 manager discovers descriptors under
`/usr/share/ceralive/addons`. It rejects the repository Cog descriptor's
`conditions` and `boardVariants` fields. Its URL resolver substitutes
`{os_version}` but not `{board}`. This repository does not install
`manifests/addons/*.json` into that runtime directory, and validating the
repository manifest cannot prove activation.

- [ ] Inspect each prepared target's actual baked
      `/usr/share/ceralive/addons/cog-display.json`. It must match the pinned
      manager's runtime schema. `artifact.urlTemplate` and
      `artifact.gpgSigRef` must resolve to that board's exact raw
      and signature without a `{board}` token. The top-level `artifact.sha256`
      must match that raw's bytes.
- [ ] Verify that board's detached signature against the baked
      `/usr/share/ceralive/addon-keyring.gpg`, not the builder's exported
      keyring. If the descriptor is missing or invalid for discovery, the RPC
      returns `addon_not_found`. A direct helper invocation with no baked
      descriptor reports `add-on not in baked registry: cog-display`. Neither
      is a bench pass; keep activation and render QA open.

- [ ] Do not use the direct `install ... /data/extensions` plus
      `systemd-sysext refresh` recipe in `docs/cog-display-addon.md` for this
      gate. It bypasses the manager and helper and cannot produce activation
      evidence.
- [ ] On the real device, verify the matching staged artifact's digest and
      signature through the add-on manager and helper before sysext refresh
      and service startup.
- [ ] `systemd-sysext status` lists the `cog-display` extension as merged.
- [ ] `/usr/bin/cog` and `/usr/bin/cage` resolve on the merged `/usr`
      (`command -v cog cage`), and `cog --version` prints `0.18.x`.
- [ ] **The overlay supplied the GPU half.** The four paths that were absent in
      §0 must now resolve on the merged `/usr`:
      `ls -l /usr/lib/aarch64-linux-gnu/{libgallium-*.so,libLLVM.so.*,libz3.so.4,dri/panthor_dri.so}`.
      This is the single check that distinguishes "the sysext merged" from "the
      sysext merged and the GPU stack is actually complete".

---

## 3. Render correctness (REQUIRED — the actual gate)

This is the core of the gate. None of it is provable off-hardware.

- [ ] **Cog starts and renders at all** via **Panthor + Mesa** EGL/GBM. Choose
      the platform per `cog-display-addon.md §8`:
      - direct-DRM/KMS: run `cog --platform=drm http://127.0.0.1/`
        on the `card0` display node (NOT the render node — DRM node
        mapping is the Task 28 hardware item).
      - under cage: `cage -- cog http://127.0.0.1/`.
      Capture the EGL init log. **The pass condition is that it binds the
      `panthor` Gallium driver, NOT `llvmpipe`** — with the megadriver present,
      a Mesa that cannot reach the GPU falls back to the software rasterizer and
      renders *correctly but slowly*, which is the failure mode most likely to be
      mistaken for success. Check it explicitly rather than inferring it from a
      picture appearing: `MESA_LOADER_DRIVER_OVERRIDE` unset, and
      `EGL_LOG_LEVEL=debug` (or `eglinfo`, if present) naming `panthor`.
      A `renderD*` node the kiosk user cannot open produces exactly the same
      llvmpipe fallback, so check node permissions before blaming the driver.
- [ ] **CeraUI loads** end-to-end: the on-device URL
      (`http://127.0.0.1:80/?mode=touch&display=lcd&kiosk_token=…`) renders the
      live UI, not a blank/`about:blank` page.
- [ ] **OKLCH + Tailwind v4 CSS correctness on WebKit 2.48.3** (TD-C3). The
      trixie engine is far newer than the 2.38.6 that made this the *deciding*
      item, so this is now expected to pass on specification grounds — which is
      precisely why it must still be checked on pixels rather than assumed:
      - [ ] Brand OKLCH colors render at the correct hue/lightness (side-by-side
            screenshot vs a Chromium ≥111 reference of the same page).
      - [ ] Tailwind v4 layout (container queries, `color-mix()`, nested CSS)
            matches the reference — no collapsed/unstyled regions.
      - [ ] If 2.48.3 still proves insufficient: the SAME Option-A recipe applies
            against a newer apt snapshot (`cog-display-addon.md §2`). Rebuild,
            sign, update the bench digests and repeat verified activation before
            re-running render QA. Change the workspace pins only at sign-off.
- [ ] **Capture screenshots** of the rendered UI (brand screen + a colored
      control surface) into `test-results/` as the render evidence.

---

## 4. Input + touch (REQUIRED if a touch panel is fitted)

- [ ] Touch events reach Cog through the WPE/Wayland seat: tapping a control in
      the UI actuates it (toggle a switch, open a dialog).
- [ ] **Touch calibration** (Task 28): touch coordinates map to display geometry
      — taps land on the element under the finger across all four corners +
      center. Record the calibration matrix / `libinput` config used.
- [ ] On-screen keyboard (if the kiosk OSK is in scope): a text input focus
      brings up the keyboard and typed characters reach the field.

---

## 5. Resource + stability (RECOMMENDED)

- [ ] Memory: Cog + (optional) cage RSS under load is within the OOM budget in
      `kiosk-display.md §4` — the engine (`cerastream`, oom_score_adj −500) must
      never be the first OOM victim; Cog is the expendable process.
- [ ] **No stream regression:** start a live SRTLA stream with Cog running and
      confirm bitrate/stability is unchanged vs Cog-off (the display engine must
      not steal GPU/CPU/mem from the encode path).
- [ ] Soak: leave Cog rendering the UI for ≥1 h; no crash-loop
      (`systemctl show cog.service -p NRestarts` stays < 3, the manager's
      auto-disable threshold), no GPU hang, no memory creep.

---

## 6. Disable + cleanup (REQUIRED)

- [ ] Disable via the add-on manager. Confirm the service stops, the extension
      unmerges, and the activated artifact and enabled state are removed.
- [ ] After disable the device returns to headless operation; `/usr/bin/cog` no
      longer resolves (the sysext unmerged), and a fresh boot does not
      re-materialise it unless still `enabled` in config.
- [ ] **The GPU half goes with it.** `/usr/lib/aarch64-linux-gnu/libgallium-*.so`
      and `dri/panthor_dri.so` are absent again, i.e. back to the pruned base
      state observed in §0. This is what proves the add-on is genuinely additive
      and inert-by-default rather than having mutated the base image.

---

## 7. Sign-off

The gate clears **only** when preflight and every applicable REQUIRED item
(§0–§4, §6) pass on a real RK3588 with evidence captured. After QA passes:

- [ ] Write the on-hardware evidence (logs + screenshots + measured size) to
      `test-results/` and reference it here.
- [ ] Record the tested `cog` and `wpewebkit` pins, package names and suite in
      workspace `versions.yaml` (`DEFERRED.md` item 5).
- [ ] Flip `cog-display-addon.md` and `kiosk-display.md` Cog status from
      `[PARTIAL]`/hardware-gated to `[EXISTS]`; resolve TD-C1/TD-C3/TD-C4.
- [ ] Wire `cog-display.sysext.conf` from inert scaffold into the build/CI
      `addon-publish` path.
- [ ] Mirror the descriptor `conditions` + `boardVariants` into the CeraUI
      `AddonDescriptorSchema` and extend `ADDON_PHASES` with `unsupported` (T37
      follow-up, locked by a test in `CeraUI/apps/backend/src/tests/cog-addon-qa.test.ts`).

---

## 8. What is ALREADY proven (software path — no hardware)

For completeness, the gate does NOT block on any of these — they are green and
recorded in `test-results/task-39-cog-qa.txt`:

| Check | Result |
|---|---|
| `cog-display.json` validates against `addon.schema.json` (+ G1/G2/E6) | PASS |
| Reconciler skips gracefully in emulated mode (no fetch/refresh/write, never throws) | PASS |
| `enableAddon(cog-display)` returns `addon_unavailable_in_emulated_mode` (G6) | PASS |
| `disableAddon(cog-display)` gated symmetrically | PASS |
| Compatible subset parses under the CeraUI `AddonDescriptorSchema` | PASS; full `conditions` + `boardVariants` shape is the open T37 follow-up |
| Build+sign pipeline against a stub staging tree (`task-36-cog-sysext.txt`) | PASS |
| `run-tests` bats suite | GREEN |
| Trixie closure resolves + downloads (`cog` 0.18.4-1+b1, `libwpewebkit-2.0-1` 2.48.3-1) | PASS — `todo14-cog-closure.txt` |
| The RETIRED bookworm pins fail to resolve on trixie (apt exit 100, 0 debs) | PASS — `todo14-old-pins-negative.txt` |
| Real extract → prune → squashfs: both required binaries resolve, every exclusion glob clean, `libmali` absent | PASS — `todo14-cog-closure.txt` |
| Payload carries the Panthor userspace (`dri/panthor_dri.so` → `libdril_dri.so` → `libgallium` → `libLLVM`) | PASS — `todo14-cog-closure.txt` |
| `CONFIG_DRM_PANTHOR=m` survives in the real resolved v7.2 `edge` config | PASS — `rk3588-kernel-patches` v72-rebase evidence |

---

## 9. Related documents

(Plain references — no workspace-external relative links, per root Rule D.)

| Document | Scope |
|---|---|
| `docs/cog-display-addon.md` | W4 packaging recipe, libmali exclusion, size estimate, §7 hardware caveats |
| `docs/kiosk-display.md` | cage + Chromium kiosk chassis (units, OOM, DRM node notes), Phase-3 register |
| `docs/addon-sysext-refresh.md` | sysext refresh → service restart protocol |
| `mkosi/app/cog-display.sysext.conf` | inert build scaffold (apt closure, exclusions, board variants) |
| `lib/build-feature-sysext.sh` | the signed per-board/per-OS sysext builder |
| `tests/realhw-smoke.sh` | RK3588 LIVE-mode boot/service smoke harness (run before §1) |
| CeraUI repo — `apps/backend/src/modules/addons/{manager,reconciler}.ts` | runtime enable/disable + post-boot reconcile (G6-gated) |
