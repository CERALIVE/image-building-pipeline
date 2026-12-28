# Hardware-Gated Completion Runbook

**Status:** `[PARTIAL]`. Item 1 is resolved; its steps are an optional read-only
recheck. Items 2, 3 and 5 remain open. Items 4 and 6 describe proof to collect
for each release candidate, not a claim that the current candidate is qualified.

**Scope:** image-building-pipeline (all items), with cross-links to
`cerastream/docs/notes/hardware-validation.md` for encoder validation.

**Source of truth for the deferred-item index:** `docs/DEFERRED.md`.
This runbook adds procedures, evidence targets, and acceptance criteria. It
does not replace DEFERRED.md or the linked task-specific checklists.

Do not mark a new hardware result complete without evidence from real hardware.
Record which board and candidate produced it.

---

## How to use this runbook

1. Use the checklist for the work at hand. For release proof, set up the bench
   in Item 6 before doing the A/B checks in Item 4.
2. Capture the named evidence. Fill manifest or documentation placeholders only
   where the open item calls for them; Item 1 has none to fill.
3. Once an open deferred item meets its acceptance criteria, link the evidence
   and update its entry in [DEFERRED.md](DEFERRED.md).

---

## Item 1 — OPi 5+ Interface ID_PATHs [RESOLVED]

**DEFERRED.md ref:** §1 (resolved: both wired NICs were read off a physical board)\
**File:** `manifests/boards/orange-pi-5-plus.yaml` (`interfaces:` block)\
**Re-verify on:** a physical Orange Pi 5+, after a board revision or kernel change

### Background

The OPi 5+ has two onboard r8169 NICs on the same driver and bus. A generic
`Type=ether` udev match races between them. The historical Ethernet bring-up
used two `FIXME-…` placeholders:

```yaml
# historical manifests/boards/orange-pi-5-plus.yaml
interfaces:
  eth0: FIXME-read-from-udevadm-info-on-opi5plus-primary-port
  eth1: FIXME-read-from-udevadm-info-on-opi5plus-secondary-port
```

Both values are now filled from a hardware reading (DEFERRED.md §1), and no
placeholder remains. Wi-Fi is not part of this map, and there is no image Wi-Fi
naming fallback. The steps below re-verify the two values; there is nothing
left to fill in.

### Read-only board recheck (two commands on the booted OPi 5+)

```bash
# For each network interface, read its ID_PATH:
udevadm info /sys/class/net/eth0  | grep ID_PATH
udevadm info /sys/class/net/eth1  | grep ID_PATH
```

Expected output on the mainline (`edge`) kernel, as recorded in DEFERRED.md §1:

```
E: ID_PATH=platform-a40c00000.pcie-pci-0003:31:00.0
E: ID_PATH=platform-a41000000.pcie-pci-0004:41:00.0
```

### Compare with the manifest

Compare the readings with the Ethernet roles in `manifests/boards/orange-pi-5-plus.yaml`:

```yaml
interfaces:
  eth0: platform-a40c00000.pcie-pci-0003:31:00.0
  eth1: platform-a41000000.pcie-pci-0004:41:00.0
```

A reading in the vendor BSP spelling (`fe170000`/`fe180000`) also matches,
because `link_path_match()` adds a controller-agnostic glob; do not rewrite the
manifest to that spelling.

### Checklist

- [ ] Board booted and SSH accessible.
- [ ] `udevadm info /sys/class/net/eth0  | grep ID_PATH` — value recorded.
- [ ] `udevadm info /sys/class/net/eth1  | grep ID_PATH` — value recorded.
- [ ] Both wired ID_PATHs match the manifest's literal or controller-agnostic paths.
- [ ] Evidence saved to `test-results/opi5plus-id-paths-<date>.txt`.

### Acceptance

Both readings match `manifests/boards/orange-pi-5-plus.yaml`, which carries no
FIXME value. The writer emits two Ethernet `Path=` rules and no Wi-Fi rule for
the resolved Orange Pi manifest, as checked by the naming fixture.

### Unblock condition

Cleared (DEFERRED.md §1). If a later reading no longer matches, record it and
investigate separately; do not edit the manifest as part of the recheck.

---

## Item 2 — Deterministic Modem Interface Naming (usb0..7) [DEFERRED]

**DEFERRED.md ref:** §2  
**Future change:** board schema, `mkosi/customize/postinst.d/networking.sh`,
the relevant board manifests and the parity naming contract\
**Blocked on:** physical USB or M.2 modem attached to a running CeraLive device

### Background

The manifest-based writer assigns only `eth0` and `eth1`. Modem interfaces use
the existing kernel and udev naming policy; their names can shift across
reboots or when multiple modems are present.

Note: modem **source-routing** is no longer a concern here at all — the SRTLA
source-policy routing layer is RETIRED (bonding pins egress per link with
`SO_BINDTODEVICE`; see `docs/agents/known-issues-deferred.md` → "SRTLA source-policy routing is RETIRED").
This item is about deterministic **rename rules** only, which require reading the
real `ID_PATH` from a physical modem.

Note: deterministic modem **slot-UID naming** is a distinct, also-hardware-gated
mechanism now wired fail-closed via the board `modem_ports` block and the
`mkosi/customize/udev.sh::generate_modem_slot_uid_rules` generator. While
`modem_ports.status: unverified` (the shipped default) NO slot-uid rules are
emitted; the discovery + flip-to-`verified` runbook is in
[`docs/modem-matrix.md §7`](modem-matrix.md). The interface **rename** below
and the slot-**UID** mechanism are independent — either can be verified without
the other.

### Discovery (two commands, plus one ID_PATH read per modem interface)

```bash
# Confirm ModemManager recognizes the attached modems:
mmcli -L

# List modem interfaces (names may vary):
ip link show | grep -E 'usb[0-9]|enx'

# Set modem_iface to each interface found, then read its ID_PATH:
udevadm info "/sys/class/net/${modem_iface}" | grep ID_PATH
```

### What the rename needs

A board manifest cannot carry a modem rename today. The `interfaces:` map
accepts only `eth0` and `eth1` (`manifests/schema/board.schema.json` sets
`additionalProperties: false`), so a `usb0:` key fails schema validation, and
`install_interface_naming()` writes rules for those two roles only. A
deterministic modem rename needs roles in the schema and writer, the measured
`ID_PATH` values in the board manifest, and matching parity expectations.

### Twin-update requirement — NO LONGER APPLIES

This item used to require twin-updating the drift-gated SRTLA source-policy
routing payloads whenever the modem interface naming block changed. That layer is
RETIRED (see [`docs/agents/known-issues-deferred.md`](agents/known-issues-deferred.md) → "SRTLA source-policy routing is
RETIRED"). Do not restore or update those payloads for a future rename.

### Checklist

- [ ] Modem attached and recognized by ModemManager (`mmcli -L`).
- [ ] Modem interface name(s) identified (`ip link show`).
- [ ] `udevadm info /sys/class/net/<modem-iface> | grep ID_PATH` — value(s) recorded.
- [ ] Schema, writer, board manifests, and parity agree on the new rules for
      the measured paths; `./run-tests` passes on the maintainer host.
- [ ] Evidence saved to `test-results/modem-naming-<date>.txt`.
- [ ] Verified on hardware: after a reboot with two modems attached, each
      interface resolves to its pinned name (one `ip link show`).

### Acceptance

After a reboot with two modems attached, each modem interface resolves to its
pinned name (not a kernel-assigned `usb0`/`usb1` that could swap).

### Unblock condition

Attach a supported USB or M.2 modem to a running CeraLive device. Read
`udevadm info /sys/class/net/<iface> | grep ID_PATH` for each modem interface.
Then add modem rename support and verify the candidate with two modems attached.

---

## Item 3 — Cog + WPEWebKit Render QA [DEFERRED]

**DEFERRED.md ref:** §4 (Cog render QA) and §5 (versions.yaml null pins)  
**Blocked on:** physical RK3588 board (Radxa Rock 5B+ or Orange Pi 5+) with display

### Background

The Cog + WPEWebKit display add-on packaging is fully proven in software
(apt index, layer contract, build+sign pipeline, descriptor schema). The
`cog-display.sysext.conf` descriptor and build wrapper exist as inert scaffolds. They
are not wired into the build or CI `addon-publish` path until a physical RK3588
board validates render.

### Procedure

Use the [Cog hardware checklist](cog-display-hw-checklist.md) for the commands:

1. **Before activation:** run preflight (§0), then build and sign both board
   variants with the already-provisioned approved add-on signing home (§1).
   Record `artifact.sha256` and both board entries'
   `sha256` values under `boardVariants` in `manifests/addons/cog-display.json`
   from the signed outputs. Run `python3 ci/validate-manifests.py` before
   staging the matching variant. This is for verified bench activation, not
   publication. The starting trixie closure is `cog` `0.18.4-1+b1` and
   `libwpewebkit-2.0-1` `2.48.3-1`.
2. **Bench QA:** use the reviewed bench input in §2 to verify and activate
   the matching signed artifact, then render and remove it (§2–§6). Leave
   QA open if the bench input is unavailable; do not bypass verification.
   Run the input checks only if a touch panel is fitted.
3. **After QA passes:** save the evidence, pin the versions actually tested
   (package names and suite in workspace `versions.yaml`, per DEFERRED.md §5),
   update the Cog status docs and close the tracked debt. Only then wire the
   scaffold into the build and CI `addon-publish` path (§7).

### Checklist

- [ ] Pre-flight complete (cog-display-hw-checklist.md §0).
- [ ] `libmali` absent and `panthor` bound (§0), before activation.
- [ ] Real Cog sysext built and signed with the already-provisioned approved
      add-on signing home for each board variant (§1).
- [ ] All eight scaffold exclusion basenames confirmed absent after a successful
      `unsquashfs` listing; the generic builder does not apply the scaffold lists
      (§1).
- [ ] Measured `.raw` size and `/data` impact recorded in the add-on QA record;
      `manifests/size-budget.json` is the factory rootfs ceiling and stays
      unchanged.
- [ ] Descriptor digests filled from the signed outputs and
      `python3 ci/validate-manifests.py` passes (§1), before activation.
- [ ] Activation blocked unless the image bakes a `cog-display` descriptor whose
      `.artifact.sha256` matches the tested artifact and whose baked keyring
      trusts its signer. A side-loaded descriptor or a `/data/extensions` copy is
      not activation proof (§2).
- [ ] Add-on activated on the board; `systemd-sysext status` shows merged (§2).
- [ ] Panthor/Mesa GPU half present inside the `.raw` (§1) and resolving on the
      merged `/usr` (§2).
- [ ] Cog renders via **Panthor + Mesa** EGL/GBM — **NOT llvmpipe fallback** (§3).
      Check the bound driver by name: llvmpipe renders *correctly* and is the
      failure most easily mistaken for success.
- [ ] CeraUI loads end-to-end in Cog (§3).
- [ ] OKLCH + Tailwind v4 CSS correctness on WebKit 2.48.3 confirmed (§3).
- [ ] Screenshots captured to `test-results/` (§3).
- [ ] Touch input confirmed if panel fitted (§4).
- [ ] Disable + cleanup confirmed (§6).
- [ ] Evidence saved to `test-results/cog-render-<date>-*.{txt,png}`.
- [ ] `cog` and `wpewebkit` entries updated to the tested trixie packages.
- [ ] `cog-display-addon.md` and `kiosk-display.md` status flipped to `[EXISTS]`.
- [ ] TD-C1/TD-C3/TD-C4 resolved.
- [ ] `cog-display.sysext.conf` wired into build and CI `addon-publish` path.

### Acceptance

Every applicable required item in the hardware checklist passes with evidence.
`cog --version` prints `0.18.x` for the trixie closure. Graphics diagnostics
confirm Panthor + Mesa EGL/GBM, not the retired vendor Mali blob or llvmpipe.
Screenshots show correct OKLCH colors and Tailwind v4 layout.

### Unblock condition

Run the full checklist on a physical Radxa Rock 5B+ or Orange Pi 5+ with a
display attached, save evidence under `test-results/`, and follow the
checklist's §7 for sign-off. The image must also bake the tested descriptor and
trust its signer; a repository-only descriptor edit does not reach the device.

---

## Item 4 — Rock 5B+ A/B Hardware Validation [PER CANDIDATE]

**DEFERRED.md ref:** not a separate DEFERRED.md item — this is a build-system
gate tracked in `docs/agents/kiosk-stack.md` (KIOSK STACK / hardware-blocked) and in the OTA
validation path.  
**Software prerequisite:** `[EXISTS]` — the Rock manifest enables A/B, the factory
image populates both slots, and the custom backend/bootcount contract is covered
offline.
**Physical proof:** required for the exact candidate on the operator bench.
See [Item 6](#item-6--rk3588-bench-workstation-per-candidate) for the bench
procedure, and [Release process §3](RELEASE-PROCESS.md#3-manual-hand-test-on-real-hardware)
for both supported boards.

### Background

The Rock 5B+ production image uses symmetric RAUC A/B slots. The manifest resolves
`single_slot_fallback: false`; `assemble-disk.sh` populates A and B from the same
factory tree; and kernel arguments carry `rauc.slot=A|B`. RK3588 uses RAUC
`bootloader=custom` because the vendor U-Boot has no persistent environment. Its
`boot.scr` selector and FAT-backed boot state implement the three-attempt rollback.
The release workflow builds the candidate; an operator owns the remaining
hand-test on real hardware: Maskrom flash and readback, UART-observed first boot,
ephemeral SSH provisioning, and the real arm64 bundle switch/rollback cycle on
silicon. There is no automated CI job that flashes or tests real hardware.

> **SAFETY GATE — DO NOT CLAIM PRODUCTION HARDWARE VALIDATION YET.**
>
> A/B must be enabled and both slots populated to run this validation, but no
> offline/mock result substitutes for the physical cycle. Do not ship the board
> as hardware-validated until every acceptance item below passes.

### Procedure

Use the Rock artifact from a successful first-attempt release candidate build.
The operator runs the bench sequence in Item 6 once for that artifact. The
live suite performs the slot switch and provokes boot-attempt exhaustion;
the board must fall back without an operator editing slot state.

### Checklist

- [ ] Approved fixture starts in Maskrom; exactly one matching USB device is present.
- [ ] The downloaded Rock artifact is from the successful first build attempt
      at the approved commit.
- [ ] Loader `db` and same-fixture Loader re-enumeration complete inside their
      separate budgets with no retry.
- [ ] Bench verifier capacity preflight, flash, and full readback pass.
- [ ] Signed UART identity matches the candidate commit and the per-run boot
      nonce. The signed envelope carries no SoC or board-model field.
- [ ] Bench verifier provisions temporary SSH; operator runs revocation after
      the suite and records the receipt.
- [ ] `rauc status` shows both A and B slots.
- [ ] `/boot` is the shared `PARTLABEL=boot` vfat mounted read-write.
- [ ] Both slots contain the factory baseline before the first OTA.
- [ ] RAUC bundle installed into inactive slot without error.
- [ ] Board rebooted into the new slot (slot-switch confirmed).
- [ ] Suite-driven bootcount exhaustion leaves the unconfirmed slot and rolls
      back to the previously confirmed slot without an attended state mutation.
- [ ] `tests/realhw-suite.sh` reports exactly `4 PASS / 0 FAIL / 0 SKIP`.
- [ ] Candidate, UART, readback, hardware-suite, and cleanup evidence is retained
      in the operator's bench record.

### Acceptance

The first-attempt build succeeded, the live suite records a successful slot
switch and rollback on the physical board with `4 PASS / 0 FAIL / 0 SKIP`,
and the bench evidence identifies the same raw SHA-256 as the candidate.
An unrelated image or offline suite cannot substitute.

### Unblock condition

Complete the operator-run Maskrom-first bench validation on a Radxa Rock 5B+.
Only evidence tied to the candidate confirms A/B for that release. Do not
change the manifest back to single-slot; that would make the required test
impossible and would not provide a migration path for existing disks.

---

## Item 5 — DEVICE-BRINGUP.md Evidence Placeholders [DEFERRED]

**DEFERRED.md ref:** §6  
**File to edit:** [`docs/DEVICE-BRINGUP.md`](DEVICE-BRINGUP.md) (four
“Pending hardware run” notes)\
**Blocked on:** incorporating topic-specific bring-up evidence into the guide

### Background

Four "**Pending hardware run**" placeholders in the public device bring-up guide
need topic-specific transcripts. Each placeholder names
`test-results/boot-log-<date>.txt` as its evidence target. This is not an unrun
kernel qualification: the released Trixie/v7.2 images and the 2026-09-15 Rock
RGA candidate have separate passed receipts in
[`kernel-build-from-source.md`](kernel-build-from-source.md). Those receipts
do not supply every console excerpt or dev-sync timing this guide requests.

| Bring-up guide section | Evidence needed |
|------------------------|-----------------|
| Option B: rkdeveloptool to eMMC (maskrom mode) | Rock 5B+ button location and `rkdeveloptool ld` output |
| First boot | U-Boot, kernel, health gate, and CeraUI timestamps |
| Sync the frontend | `dev-sync --frontend` invocation and timing |
| First boot: board does not appear on the network | Observed troubleshooting steps and timing |

### Commands (run during the first bring-up session)

```bash
# After entering Maskrom, record this output and the button location.
rkdeveloptool ld

# After the approved flash, save the operator's verifier log (its --uart-log
# path). Do not open a second UART reader while the verifier owns the port.
test -s "$uart_log" &&
  cp -- "$uart_log" "test-results/boot-log-$(date +%Y%m%d).txt"

# On the configured development bench, record one frontend sync and its timing.
./dev-sync --frontend
```

### Fill-in targets

After the bring-up session, replace each "**Pending hardware run**" note in
`docs/DEVICE-BRINGUP.md` with the observed procedure and output:

- **Maskrom:** Replace with the exact Maskrom button location, the
  `rkdeveloptool ld` output, and any board-specific quirks observed.
- **First boot:** Replace with the actual boot-log timestamps and exact console
  output for each first-boot service.
- **Frontend sync:** Replace with the confirmed `dev-sync --frontend` invocation,
  timing, and output.
- **Network troubleshooting:** Replace with the observed troubleshooting steps and
  timing for the specific failure mode.

### Checklist

- [ ] Maskrom mode entered; `rkdeveloptool ld` output recorded.
- [ ] Verifier owned UART before the first boot and its output was saved to
      `test-results/boot-log-<date>.txt`.
- [ ] Image flashed successfully.
- [ ] First-boot sequence observed; timestamps and console output recorded.
- [ ] `dev-sync --frontend` invoked and timing confirmed.
- [ ] Network troubleshooting observed and recorded. If not triggered, leave
      its note open rather than substituting a successful boot.
- [ ] All four "**Pending hardware run**" notes in `docs/DEVICE-BRINGUP.md`
      replaced with real observed output.
- [ ] Evidence saved to `test-results/boot-log-<date>.txt`.

### Acceptance

No "**Pending hardware run**" text remains in `docs/DEVICE-BRINGUP.md`. Each
replaced section contains the actual observed procedure, timestamps, and console
output from a real board run. The evidence file `test-results/boot-log-<date>.txt`
exists and is referenced from the updated sections.

### Unblock condition

Use a Rock 5B+ for the Rock-specific Maskrom note. Use either supported board
for the other notes, identifying the board in the evidence. Save logs to
`test-results/boot-log-<date>.txt` and replace each note only after observing
its procedure and output.

---

## Item 6 — RK3588 Bench Workstation [PER CANDIDATE]

**DEFERRED.md ref:** not a separate DEFERRED.md item — this is the bench
workstation an operator uses to hand-test a release candidate on real hardware.  
**Tooling:** `ci/verify-and-flash-candidate.sh` + `tests/realhw-suite.sh`
(there is no automated hardware-flashing workflow)  
**Blocked on:** a Linux host with a physical RK3588 board attached (see
[`ci/runner-setup.md`](../ci/runner-setup.md)). For Orange Pi 5 Plus, the
[board-specific loader blocker](RELEASE-PROCESS.md#3-manual-hand-test-on-real-hardware)
must also be resolved before flashing.

### Background

Images are hand-tested on real hardware before a manual release is cut — there is
no automated CI job that flashes or tests real hardware. The release workflow
builds and uploads the exact raw image, signed good and rollback probe bundles,
keyring, and digests; an operator downloads that immutable candidate and flashes
it with the bench flash-and-verify tool.

In addition to the sealed artifact and per-run access inputs, the bench needs
the following operator inputs:

| Input | Purpose |
|----------|---------|
| board IP | IP address of the attached RK3588 board |
| SSH port | The live suite and revoker use port `22` for the production bench |
| serial device | Stable `/dev/serial/by-id/...` path for the debug UART |
| `--expected-maskrom-id-sha256` | Approved canonical hash for the fixture matching `--board`, not a hash from the other board's fixture |
| UART signing key | Absolute mode-`0600` path to the host-local request-signing key |
| Board and local flash target | Matching `--board` manifest and `--flash-device`; require the physical confirmation described in runner setup §8 |

**Orange Pi 5 Plus: stop before any loader transfer, including recovery.**
An older Orange artifact with Rock loader bytes is ineligible even if its
checksum matches. Continue only with a fresh exact Orange candidate and an
independent verifier check of the approved Orange pin before transfer. A
matching USB fixture does not identify the board model or qualify the image.

The board must already be in Maskrom. Use the approved Rock 5B+ fixture for
`rock-5b-plus`; use the approved Orange Pi 5 Plus fixture for
`orange-pi-5-plus` only once its loader prerequisite above is met.
The verifier accepts exactly one target at the shared RK3588 VID/PID
(`0x2207`/`0x350b`) and hashes `Vid=0x2207,Pid=0x350b,LocationID=<id> Maskrom`
before loader transfer. The hash checks the approved USB location, not the
board model; the verifier checks the artifact's board ID, DTB and RAUC
compatible string separately against the selected manifest. The loader bytes
must independently match the approved board pin. The production bench uses SSH as
root on port `22`; the access key is generated, UART-provisioned, and revoked
per run. The long-lived host key is preflight-matched
to the candidate's baked public verifier before USB access. The device contributes
a fresh signed-request nonce and persists consumed nonces plus a non-decreasing
epoch floor, so a captured envelope cannot restore expired SSH access. That
long-lived key is only an envelope signer and cannot log in to the board.

### Bench steps

```bash
# After installing the host packages and connecting USB-C, UART and network,
# put the approved board in Maskrom and verify its starting state.
rkdeveloptool ld # require exactly one device in Maskrom

# Identify the successful first-attempt build at the exact approved commit.
gh run list --workflow=release.yml --limit 5

# Download only the selected board and commit from that run.
gh run download "$run_id" -n "${board}-${candidate_commit}" -D "$candidate_dir"
```

### Verifying the hand-test end-to-end

The operator runs these steps in order:

1. **Candidate preflash** — verify the exact raw digest, A/B media, production
   bundle/keyring contract and independently pinned board loader before
   transfer. After admission into Loader mode, verify destination capacity.
2. **Required flash** — digest a private candidate snapshot, use that same file
   for preflight and the maskrom write, then read and SHA-256 the exact candidate
   sector range before reset. The tool requires one Maskrom Rockchip target,
   bounds the initial `db` command to 15 seconds in an owned process group, and
   requires the same VID/PID/`LocationID` in `Loader` mode within a separate
   10-second phase before `rfi`. Timeout cleanup is whole-group TERM then KILL
   and reap; malformed, multiple, stale, changed, or wrong-mode transitions fail
   without retry or downstream operations. The tool then applies a volatile
   one-boot, data-only UART bootstrap and provisions a restricted,
   expiring run-local root public key without modifying the artifact. The
   bootstrap verifies an authenticated, one-hour-bounded envelope containing the
   baked candidate commit and a fresh challenge, and `/` must resolve to the
   flashed eMMC parent. The bootstrap has a
   180-second timeout, no shell, and no restart. Its run-local SSH
   host-key record is rotated only after the immutable
   readback succeeds. Later `rkdeveloptool` operations retain their existing
   cancellable-child cleanup so an interruption cannot leave a flash/readback
   child or scratch candidate behind. Post-boot mutable bytes are not compared
   to the factory raw, and identity
   artifact filenames are validated before entering the line-oriented record.
3. **realhw-suite.sh** — the consolidated acceptance suite: boot+service smoke,
   encode-path init, required candidate-bound dev-loop sanity, RAUC A/B rollback.
   Acceptance requires `RESULT: 4 PASS / 0 FAIL / 0 SKIP`.
4. **Revoke and clean up** — run `ci/revoke-ephemeral-ssh.sh` after the suite
   even if it fails, using the same access ID, authorized line and connection
   inputs. Record its proof that the key and markers are absent, then delete
   the run-local private key. If revocation cannot reach the board, record the
   failure; key expiry is a fallback, not a cleanup pass.

### Checklist

- [ ] Bench host provisioned with the tools in [runner setup](../ci/runner-setup.md#13-host-packages).
- [ ] RK3588 board attached (USB-C Maskrom, stable USB-UART, network) and left in Maskrom.
- [ ] Bench inputs configured for `verify-and-flash-candidate.sh` (see table above).
- [ ] A release branch or tag produced the immutable candidate artifact.
- [ ] For Orange Pi 5 Plus, a fresh exact Orange artifact carried the approved
      Orange loader, and the verifier independently matched its bytes before
      any loader transfer. An earlier run with a Rock loader cannot count.
- [ ] Operator flashed the candidate with `verify-and-flash-candidate.sh` (exit 0).
- [ ] Live `realhw-suite.sh` exits 0 and reports `4 PASS / 0 FAIL / 0 SKIP`.
- [ ] Temporary access revoked and its cleanup receipt saved.
- [ ] Evidence saved to `test-results/ceralive-rk3588-runner-<date>.txt`.

### Acceptance

The named build run succeeded on its first attempt. The bench record ties the
live suite and revocation receipt to the verifier's matching raw SHA-256,
candidate commit, and access ID.

### Unblock condition

Provision a Linux host with a physical RK3588 board attached (see
[`ci/runner-setup.md`](../ci/runner-setup.md)). Build a release candidate,
download the immutable artifact, hand-flash it with
`ci/verify-and-flash-candidate.sh`, and confirm `tests/realhw-suite.sh`
passes end-to-end on the flashed board. Revoke the temporary access and
retain the receipt.
For Orange Pi 5 Plus, the loader hold above applies first. A repaired source
tree does not release the hold for an old artifact, and only fresh physical
qualification with matching cleanup proof completes the board gate.

---

## Cross-links

| Document | Scope |
|----------|-------|
| `docs/DEFERRED.md` | Authoritative deferred-item index |
| `docs/cog-display-hw-checklist.md` | Full step-by-step Cog render QA runbook (Item 3) |
| `docs/cog-display-addon.md` | Cog packaging, Panthor/Mesa strategy, §7 hardware caveats |
| `docs/DEVICE-BRINGUP.md` | Public bring-up guide with hardware-evidence placeholders (Item 5) |
| `manifests/boards/orange-pi-5-plus.yaml` | OPi 5+ board manifest; Ethernet ID_PATHs read off hardware (Item 1, resolved) |
| `ci/verify-and-flash-candidate.sh` | Bench flash-and-verify tool (Item 6) |
| [Release process §3](RELEASE-PROCESS.md#3-manual-hand-test-on-real-hardware) | Operator hand-test and release proof (Items 4 and 6) |
| [Candidate build](../.github/workflows/release.yml) | Builds and uploads candidate artifacts; does not flash or run the live suite |
| `tests/realhw-suite.sh` | Consolidated real-HW acceptance suite |
| `cerastream/docs/notes/hardware-validation.md` | cerastream per-platform encoder validation matrix |

The cerastream hardware-gated encoder validation (RK3588 now; x86/N100 when in hand;
Jetson DEFERRED — not currently planned) is tracked separately in
`cerastream/docs/notes/hardware-validation.md`. That runbook is the authoritative
checklist for encoder validation; this document does not duplicate it. The RK3588
bench workstation (Item 6) is the shared hardware that supports both the
image-pipeline manual hand-test and the cerastream encoder validation on the same
physical board.

---

## Evidence capture summary

| Item | Evidence file |
|------|--------------|
| 1 — OPi 5+ ID_PATHs | `test-results/opi5plus-id-paths-<date>.txt` |
| 2 — Modem naming | `test-results/modem-naming-<date>.txt` |
| 3 — Cog render QA | `test-results/cog-render-<date>-*.{txt,png}` |
| 4 — Rock 5B+ A/B | `test-results/rock5b-ab-rollback-<date>.txt` and the operator's Item 6 suite logs |
| 5 — DEVICE-BRINGUP | `test-results/boot-log-<date>.txt` |
| 6 — Bench validation | `test-results/ceralive-rk3588-runner-<date>.txt`, identity record, readback digest, UART and suite logs, and cleanup receipt |

All evidence files go to `test-results/` inside the `image-building-pipeline`
repo (Rule D — never a `../`-escaping path, never a root-repo path).

## Rock candidate verification boundaries

Rock 5B+ production images use a populated A/B factory layout: both 4096 MiB
rootfs slots carry the baseline OS, slot A starts primary, and RAUC uses the
RK3588 custom bootcount backend with explicit `rauc.slot=A|B` kernel arguments.
Before flashing, use the [preflash gate](DEVICE-BRINGUP.md#3-pre-flash-verification) with `--keyring` (matching public device root) and `--target-size-bytes`. Never substitute a development root for production. The gate
requires exact GPT geometry, both RK3588 bootloader stages, bounded and SHA-256-valid
embedded/external FIT payloads, a compiled selector, complete kernel/DTB/initrd sets
in both slots, and a real compatible signed bundle.
Images are hand-tested on real hardware before a manual release is cut — there
is no automated CI job that flashes or tests real hardware. The bench
flash-and-verify tool (`ci/verify-and-flash-candidate.sh`, run by an operator)
starts with one Rock 5B+ in Maskrom, carries a SHA-256-pinned loader in the
candidate artifact, checks loader-mode eMMC capacity, and verifies a full readback
before reset. A canonical hash approves the Maskrom USB port before loader
transfer. The initial `rkdeveloptool db` runs under a pinned leader in an owned
process group with a monotonic 15-second budget and bounded one-second
TERM-to-KILL cleanup. Returning from `db` is not treated as success: for up to 10
seconds the tool requires the same VID/PID/`LocationID` to reappear in exact
`Loader` mode before it can query capacity or identity. A timeout, malformed or
multiple listing, changed fixture, or unexpected mode fails with no retry and
before `rfi`, write, readback, or reset. Command timeout and USB re-enumeration
timeout have separate diagnostics. After flashing and readback, `/` on the booted
board must resolve to the flashed eMMC. UART observes first boot through a bounded
one-shot bootstrap that emits a fresh device nonce. Its request is signed by a
host-local key, bound to that nonce and the baked candidate commit, protected by
consumed-nonce and non-decreasing epoch records on `/data`, and provisions only a
restricted, expiring per-run root SSH public key into `/data`; the immutable image
contains no CI SSH credential or password (only the UART verification public key).
The runner key is matched to that public key before USB access, and cleanup proves
the exact key and marker were removed after the physical checks. Planned RAUC
reboots consume a one-use retention marker; any unarmed later boot revokes
leftover CI access before sshd starts. Legacy single-slot images require a full
re-flash because their data partition overlaps the new B-slot extent; they cannot
be converted by OTA.
