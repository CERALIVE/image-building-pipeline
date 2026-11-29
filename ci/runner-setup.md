# RK3588 Bench Flash-and-Test Workstation — Setup & Safety Guide

> A bench workstation with a **physical RK3588 board attached** (USB flash +
> serial, starting in Maskrom) used to hand-flash and hand-test a release
> candidate before a manual release. **Images are hand-tested on real hardware
> before a manual release is cut — there is no automated CI job that flashes or
> tests real hardware.**
>
> The tooling that runs here is the bench flash-and-verify tool
> [`verify-and-flash-candidate.sh`](verify-and-flash-candidate.sh) plus the LIVE
> acceptance harnesses [`tests/realhw-smoke.sh`](../tests/realhw-smoke.sh) and
> [`tests/rauc-rollback.sh`](../tests/rauc-rollback.sh) (aggregated by
> [`tests/realhw-suite.sh`](../tests/realhw-suite.sh)). Regular offline CI stays
> on `ubuntu-latest` ([`.github/workflows/v2-ci.yml`](../.github/workflows/v2-ci.yml)).
> This workstation is an operator bench, not a registered CI runner.

---

## 0. Why a dedicated hardware bench

The two LIVE acceptance harnesses need to **boot a real board and talk to it**:

| Harness | What LIVE mode needs from the bench |
|---|---|
| `realhw-smoke.sh` (LIVE) | `BOARD_IP` reachable over SSH (`root@…`, restricted run-local key auth); asserts login, `ceralive`/`ceraui.service` active, `cerastream`/`srtla_send` present + `--version`, manifest-quirk HW (`/dev/video*`, modem, udev rule), and a full `parity-check.sh` over an rsync of the live rootfs. |
| `rauc-rollback.sh` (LIVE) | `BOARD_IP` + signed bundles in `BUNDLE_DIR` (`bad.raucb`, `good.raucb`); does `scp`+`rauc install`, `systemctl reboot`, **re-poll SSH after each reboot**, reads booted slot from `/proc/cmdline` (`root=PARTLABEL=rootfs_a\|b`). Proves a bad slot bleeds bootcount 3→2→1→0 and falls back to A; a good slot mark-goods and persists. |

No cloud VM has USB/serial/board access. Only a machine physically wired to an
RK3588 can satisfy these, so an operator runs them by hand on this bench.
**MUST-NOT (task design): no qemu/mock result is accepted as the RK3588 proof** —
the MOCK mode of `rauc-rollback.sh` proves the engine, not the silicon.

---

## 1. Prerequisites

### 1.1 Host machine

- **Linux host**, Ubuntu **22.04 LTS or newer** (24.04 fine). A small always-on
  box (NUC/mini-PC/spare x86 desktop) is ideal — it must stay powered to service
  candidate-bound release jobs.
- **x86_64** strongly preferred (mkosi/docker tooling, `rkdeveloptool` apt
  package, GH runner are all first-class on amd64).
- ≥ 4 GB RAM, ≥ 40 GB free disk (build artifacts + image staging + runner work
  dir). The downloaded candidate is `.raw.xz`. Candidate verification checks its
  transport sidecar, materializes one private sparse raw snapshot, and later
  replaces it with the exact media readback. It
  never retains both scratch images simultaneously.
- Outbound HTTPS to `github.com` / `api.github.com` / `*.actions.githubusercontent.com`
  (the runner long-polls GitHub; **no inbound** port needs opening).

### 1.2 Attached RK3588 bench fixture

- The release build matrix produces separate artifacts for **Radxa Rock 5B+**
  (`rock-5b-plus`) and **Orange Pi 5 Plus** (`orange-pi-5-plus`), each with its
  own pinned loader. The workflow does not attach, flash, or qualify hardware.
  On the bench, use the approved physical fixture for the board under test.
  Matrix membership does not lift a qualification hold. Do not use an older
  Orange Pi artifact that contains the Rock loader.
- **USB-OTG / Type-C** cable from the board's OTG port to a host USB port
  (used for maskrom-mode flashing — section 4).
- **USB-UART (serial)** adapter on the board's debug UART → host
  `/dev/ttyUSB0` or `/dev/ttyACM0` (section 5). RK3588 debug UART is physical
  **UART2 @ 1500000 baud** on-device. U-Boot/early-kernel drive it as raw `ttyS2`
  (`family rk3588.yaml: serial_console: ttyS2:1500000` → `console=ttyS2,1500000`);
  once Linux boots, the Rockchip FIQ debugger claims UART2 and the live console is
  **`/dev/ttyFIQ0`** (`serial-getty@ttyFIQ0.service`, no `/dev/ttyS2` node).
- **Network**: board on the same LAN as the host, with a **stable IP** (DHCP
  reservation by MAC, or static). This is the `BOARD_IP` the LIVE harnesses use.
- **Starting state**: the operator's bench verifier requires exactly one
  Rockchip target in `Maskrom` at the approved USB fixture location. A relay
  is optional recovery equipment, not a workflow input.
- **eMMC** is the whole-media flash target. SD boot is not accepted by this gate.

### 1.3 Host packages

```bash
sudo apt-get update
sudo apt-get install -y \
  rkdeveloptool android-tools-adb minicom screen \
  openssh-client openssl rsync xz-utils gdisk util-linux \
  device-tree-compiler u-boot-tools
```

`device-tree-compiler` supplies `fdtget`/`fdtput`, and `u-boot-tools` supplies
`dumpimage`; the offline preflash gate and its blocking adversarial contract require
them to bound and hash-check U-Boot FIT payloads before any USB operation.

> `rkdeveloptool` ships in Ubuntu 22.04+ `universe`. If your distro lacks it,
> build that exact tool from source (`github.com/rockchip-linux/rkdeveloptool`).
> No alternate flasher is accepted by the production gate (section 4.3).

---

## 2. Image builder runner admission [PARTIAL: owner cutover pending]

The operator bench needs no runner registration. The production image builder
is a separate CI role, admitted through the organization group `image-builder`,
never through a repository registration or a default group. Outside pull
request checks run on GitHub-hosted runners with read-only permissions, no
secrets and no environments. First-time contributors need approval; later
checks run automatically without gaining access to this workstation.

The group selects only this repository and exactly four workflow paths at
`refs/heads/master`: `release-candidate-build.yml`, `publish-release.yml`,
`real-build-audit.yml`, and `runner-admission-probe.yml`. Image jobs use:

```yaml
runs-on:
  group: image-builder
  labels: [self-hosted, ceralive-image-builder]
```

The group restriction and job admission conditions are both required.
`release.yml` calls the build at master; caller repository, event/ref and
`github.triggering_actor == 'andrescera'` are checked before runner assignment.
Manual audit starts require that actor too; scheduled audits remain automatic.
Publication additionally uses the `release` approval environment.

Group creation and moving the idle runner are separate owner-confirmed steps.
After stopping its service and removing its repository registration, re-register
against the organization URL with `--runnergroup image-builder` and
`--labels ceralive-image-builder`, preserving the name, work directory and
service configuration. Obtain short-lived tokens privately and never log them.
Read back workflow restrictions, membership, online/idle state and zero
repository-level runners before running owner-confirmed admission probes.
No hardware-flashing job or board runner is registered by this procedure.

The [CI security contract](../docs/agents/ci-security.md) owns exact group paths,
registration, probe outcomes and the sole-admin checklist required before
granting anyone else write access. The image builder can reach the runner
user's stored GitHub login, Docker and the workspace; labels alone do not
protect these capabilities.

---

## 3. Starting-state and reset contract

The bench verifier owns the transition from Maskrom to the candidate. Before
running it, put the approved fixture for the board under test in Maskrom and
verify that `rkdeveloptool ld` reports exactly one device with the trailing
`Maskrom` mode token. The verifier fails closed on zero, multiple, or loader-mode
targets; it does not try to power-cycle or recover an unexpected board state.

The verifier transfers the pinned loader with one owned `rkdeveloptool db`
process group whose leader remains pinned. The command has a monotonic 15-second
budget; timeout or cancellation sends whole-group TERM, waits one second,
escalates survivors to KILL, reaps the leader, and fails unless cleanup is
complete. Command exit begins a separate
10-second USB phase. Capacity probing is forbidden until exactly one device with
the original VID/PID/`LocationID` appears in `Loader` mode. Zero devices or that
same fixture still in Maskrom may be transient. Malformed, multiple, changed, or
unexpected-mode listings fail immediately. The verifier never retries `db`, and
neither handoff failure may reach `rfi`, identity reads, media write/readback, or
reset. Logs distinguish the `db` command timeout from Loader re-enumeration
timeout.

After exact write/readback verification, `rkdeveloptool rd` is the required
reset mechanism. Later A/B checks reboot through the authenticated OS. A relay or
smart PDU remains useful for lab recovery, but it is deliberately outside the
release workflow and no power-helper repository variable is defined.

---

## 4. Flash tooling

The **Maskrom/USB-OTG** path in sections 4.1–4.2 is the only production flash
path. It works even when the eMMC is empty or bricked and preserves the fixture
identity, cancellation, full-readback, and evidence contracts.

### 4.1 Enter maskrom mode (the key safety claim)

**Maskrom is ROM, not flash.** It lives in the SoC's mask ROM and is **always
reachable regardless of what is (or isn't) on the eMMC**. This is *why a bad
flash is always recoverable* — there is no flash content that can prevent
entering maskrom. To enter:

1. Power the board **off**.
2. Hold the **MASKROM / recovery button** (on RK3588 boards this is a small
   tactile switch; on some it is the "volume-down"-style recovery pad — check the
   board's silk/manual).
3. While holding it, connect the **USB-OTG/Type-C** cable to the host (or apply
   power via the relay).
4. Release the button. The host should now enumerate a **Rockchip USB device**
   in maskrom.

### 4.2 Verify the launch state

```bash
# 1. Confirm the SoC is in maskrom and the host sees it:
rkdeveloptool ld           # lists loader/maskrom devices; "Maskrom" = ready

# Do not issue db, wl, rl, or rd manually. Leave the fixture in Maskrom.
```

- `ld` is the only attended launch-state command. The bench verifier
  owns `db`, `rfi`, `rid`, `rci`, `wl`, `rl`, and `rd`, and records their
  candidate-bound evidence.
- `udev` rule so non-root can flash (file
  `/etc/udev/rules.d/99-rockchip-rk3588.rules`):
  ```
  # Rockchip RK3588 maskrom + loader (USB VID 2207)
  SUBSYSTEM=="usb", ATTR{idVendor}=="2207", MODE="0660", GROUP="plugdev"
  ```
  Then `sudo udevadm control --reload && sudo udevadm trigger`. `ghrunner` is in
  `plugdev`, so flashing needs no `sudo`.

### 4.3 No alternate production flasher

Do not use `upgrade_tool` or SSH-to-`dd` for a release candidate. Both bypass the
verifier's fixture identity, cancellation, full-readback, and evidence contracts.

---

## 5. Serial access

The RK3588 debug UART is physical **UART2 @ 1500000 baud on-device**. U-Boot and
the early kernel drive it as raw `ttyS2` (`family rk3588.yaml: serial_console:
ttyS2:1500000`); under Linux the Rockchip FIQ debugger owns UART2 and the live
console is **`/dev/ttyFIQ0`** (there is no runtime `/dev/ttyS2` node). On the host
it appears as `/dev/ttyUSB0` (FTDI/CP210x adapter) or `/dev/ttyACM0` (CDC-ACM).

### 5.1 Interactive

```bash
# screen
screen /dev/ttyUSB0 1500000        # Ctrl-a k to quit

# or minicom (one-time: minicom -s to set 1500000 8N1, no flow control)
minicom -D /dev/ttyUSB0 -b 1500000
```

### 5.2 Operator bench serial capture (non-interactive)

On the bench, run [the verifier](verify-and-flash-candidate.sh) with
`--serial-dev` set to the stable device path and `--uart-log` set to a local
evidence path outside the verifier's temporary directory. The
[UART helper](uart-provision-ssh.sh) opens and locks the
serial port before the media write. Its ready file confirms the lock, not that
capture has started. After the write and verified readback, the verifier
creates a separate start file just before issuing `rkdeveloptool rd`, so the
helper can observe the new boot and perform the signed one-shot bootstrap.

Keep the local UART log even if SSH never connects. The release workflow does
not capture or upload it.

Do not start `screen`, `minicom`, or a second background reader while the verifier
is running. A competing reader can consume the boot nonce or prompt bytes and
make the signed bootstrap fail nondeterministically. Interactive access from
section 5.1 is permitted only when no bench process owns the port.

The bench user needs read/write access to the port without `sudo`. Later RAUC
reboot diagnostics use SSH and the local bench evidence, not a second UART reader.

---

## 6. Ephemeral SSH access for the LIVE harnesses

No SSH private key or password is embedded in the image, stored as a GitHub
secret, or retained on the bench. The operator generates one Ed25519 key in a
temporary directory. As the board boots following `rkdeveloptool rd`,
`uart-provision-ssh.sh` interrupts U-Boot and supplies the volatile kernel arguments
`ceralive.ci_uart=1 systemd.mask=serial-getty@ttyFIQ0.service` (the mask targets
the FIQ-debugger live console `ttyFIQ0`, which is where systemd actually spawns
the serial getty, so it cannot contend with the one-shot bootstrap's
`TTYPath=/dev/ttyFIQ0`). A non-restarting,
180-second UART oneshot emits a fresh 256-bit boot nonce, accepts one signed data
record bound to that nonce, verifies the candidate commit, and appends a root
public-key line constrained with `restrict` and an absolute `expiry-time`. It
records consumed nonces and a non-decreasing signed epoch floor on `/data`, so a
captured request cannot restore an expired key. It never exposes a shell.

Before loader transfer, the tool normalizes the single Maskrom device's
VID/PID and stable `LocationID`, then requires its SHA-256 to match the approved
fixture. This identity is readable while the board remains in Maskrom. A return
from `db` alone is insufficient: the bounded handoff described in section 3 must
positively observe the same fixture in `Loader` mode before the write.
The UART request is signed with a mode-0600, host-local Ed25519 key; before any
USB operation, the verifier derives its public key and requires it to equal the
public key in the candidate source. The image contains only that public
verification key. The signed request includes the device nonce, the baked
candidate commit, and a maximum one-hour expiry window, so the UART service
rejects a crossed cable or forged long-lived key before changing the
authorized-key store. After SSH starts, the tool requires the running root
filesystem's parent to be the flashed eMMC device before its checks. The UART
challenge binds the SSH endpoint to the candidate that was written and read back.

The key lives in `/data/ceralive/ssh/root_authorized_keys`, so it remains available
through each explicitly armed RAUC slot reboot in the same run. Each arm is
one-use and consumed before sshd; an unarmed later boot revokes the CI key before
network access, independently of wall-clock expiry. After the suite,
`revoke-ephemeral-ssh.sh` removes the exact line and marker and emits a cleanup
receipt. The operator then deletes the local private key. If cleanup is
interrupted, OpenSSH enforces the expiry as a backstop.

---

## 7. Recovery from a bricked flash

A "brick" here means **the eMMC content won't boot** (bad image, interrupted
write, broken bootloader). Because **maskrom is ROM**, this is *always*
recoverable — there is no eMMC state that blocks maskrom entry. Runbook:

1. Use the board's physical Maskrom button and normal power input to return it
   to Maskrom; a relay is optional and is not part of the flash-and-verify contract.
2. Confirm exactly one approved fixture is detected:
   ```bash
   rkdeveloptool ld          # expect a "Maskrom" device line
   ```
3. Leave the board in Maskrom and re-run the bench flash-and-verify tool against
   the exact approved candidate. The tool owns the bounded, no-retry loader
   transfer and same-fixture Loader proof, capacity preflight, fixture identity,
   write, full readback, UART-observed boot, and ephemeral SSH.
   Do not use a raw attended `wl`/`rd` sequence, because it bypasses candidate
   binding and leaves no cleanup receipt.

Recovery uses the same path as release proof: rebuild the exact approved commit's
candidate, then hand-flash and verify it with the tool before it touches the
fixture. A retained raw image must not bypass candidate binding, readback, UART
identity, or cleanup evidence.

### Failure budget (don't thrash a board)

- **Bound each bench run** — a hung board must not block indefinitely; the tool's
  own per-phase timeouts (section 3) cap the loader handoff and re-enumeration.
- **Never re-flash the same candidate twice on one board without a fresh arm.**
  Diagnose the first run, land any repair, rebuild the candidate, and hand-flash
  the new candidate.
- On failure, keep the available UART and verifier logs locally. Collect
  `rauc status` and `journalctl` only if the board is reachable.
- If the board is unbootable, return it to Maskrom deliberately before the
  next separately approved manual bench run.

---

## 8. Bench configuration

The bench flash-and-verify tool (`verify-and-flash-candidate.sh`) is run by an
operator against the exact immutable candidate artifact downloaded from a
`release.yml` build. For candidate identity, the verifier takes the extracted
`--image`, its raw digest (`--image-sha256`), `--bundle`, `--keyring`, `--loader`,
`--loader-sha256`, `--board`, and `--candidate-commit`. It verifies the adjacent
SHA-256 sidecar for the compressed `.raw.xz` before decompression and records
both transport and raw identities. It does not take the GitHub candidate ZIP
digest.

The [manual immutable-pair recipe](../docs/RELEASE-PROCESS.md#operator-steps-today-until-this-is-automated)
verifies the candidate ZIP against GitHub's artifact digest before unpacking it.
The [signed-channel workflow](../.github/workflows/publish-release.yml)
separately checks the downloaded bundle and compressed image against their
member checksum files. Neither is an automated hardware-flashing job.

Set these operator inputs only after the host checks below pass:

| Input | Value |
|---|---|
| board IP | stable board address used after first boot |
| SSH port | `22` |
| serial device | stable `/dev/serial/by-id/...` path, never a transient `ttyUSBN` |
| approved Maskrom USB id SHA-256 | SHA-256 of `Vid=<vid>,Pid=<pid>,LocationID=<id> Maskrom` from the approved USB port; the VID/PID come from the board's own family manifest |
| UART signing key | absolute path to the mode-`0600` host-local Ed25519 private key |
| `--board` | a `manifests/boards/<board>.yaml` stem; every identity fact is derived from it |
| `--confirm-physical-write` | `I-AM-AT-THE-BENCH:<local block device>`, typed by the operator standing at the board |

SSH is fixed to `root`. Each release matrix artifact carries the loader pinned
for its board by `ci/fetch-rk3588-loader.sh`. The verifier requires both the
supplied loader SHA-256 and the actual loader bytes to match that board's pin.
A matching checksum from an artifact containing the other board's loader does
not authorize its use. There are no board SSH-key, password, loader-override,
or power-helper inputs.

### Board parameterization and the cross-board gate

Nothing in the tool is hardcoded to one board. `--board` selects the manifest,
and `ci/board-identity.sh` derives the `board_id`, DTB filename, RAUC
`compatible=` string and Maskrom USB VID/PID from it. Before any USB operation,
the tool reads what the candidate artifact set actually carries — `board_id` and
`fdtfile` from `cera_board.env` on the FAT boot partition, `compatible=` from the
bundle manifest, plus the artifact digests — and REFUSES a candidate that does not
match on every axis. Pointing a Rock 5B+ candidate at Orange Pi identity data (or
the reverse) fails with the media untouched. `--check-identity-only` runs exactly
that comparison, writes the evidence tuple and performs no write, which is how the
gate is exercised without a board (`tests/preflash-cross-board.test.sh`).

### The remote-destructive-write contract

A destructive write requires a LOCAL block-device path plus a physical
confirmation naming that exact device. Every remote spelling of a target — SCP
`user@host:/dev/...`, bare `host:/dev/...`, `ssh://`, a UNC share, a relative
path, a `..` traversal — is refused, and so is a writer program that is a remote
transport, whether named directly or hidden behind a same-named wrapper script.
There is no flag and no environment variable that pushes a raw whole-media write
down an SSH pipe. Guard: `ci/destructive-target-guard.sh`; contract:
`tests/flash-remote-guard.test.sh`. `ci/backup-data.sh --mode restore` obeys the
same contract for the `/data` partition.

Provision the already-approved signing private key through the host's secure
configuration channel as the operator's user; it is never stored in GitHub.
Its derived public key must be byte-equivalent to the verifier committed at
`mkosi/runtime/ceralive-ci-uart-bootstrap-public.pem`:

```bash
chmod 0600 /absolute/host-local/key-directory/uart-bootstrap-ed25519.pem
cmp \
  <(openssl pkey -in /absolute/host-local/key-directory/uart-bootstrap-ed25519.pem -pubout -outform DER) \
  <(openssl pkey -pubin -in mkosi/runtime/ceralive-ci-uart-bootstrap-public.pem -pubout -outform DER)
```

For rotation, generate a new host-local private key, commit only its derived
public key in the path above, merge that change, then point the operator input at
the new key after the comparison passes. Never retain the old private key as a
fallback.

### Where hardware testing happens

| Trigger | Who | Runs on HW? |
|---|---|---|
| `pull_request` (normal) | everyone | **No** — offline `v2-ci.yml` on `ubuntu-latest` only |
| release branch or tag | `release.yml` builds and seals the candidate | **No** — an operator hand-tests it on the bench |

Scarce, slow, physical hardware **must not** sit in the critical path of every
PR, and there is no automated hardware-flashing gate. Release validation is the
operator hand-testing the exact candidate that can ship.

---

## 9. Quick verification checklist

Run these on the host as the operator before declaring the bench ready:

```bash
# maskrom path works and is the expected launch state
rkdeveloptool ld            # must print a Maskrom device

# stable UART is readable and writable; signing key is private to the operator
test -r /dev/serial/by-id/<adapter-id> && test -w /dev/serial/by-id/<adapter-id>
test "$(stat -c %a /absolute/path/to/uart-bootstrap-ed25519.pem)" = 600
cmp \
  <(openssl pkey -in /absolute/path/to/uart-bootstrap-ed25519.pem -pubout -outform DER) \
  <(openssl pkey -pubin -in mkosi/runtime/ceralive-ci-uart-bootstrap-public.pem -pubout -outform DER)
```

All green ⇒ the bench is ready to hand-flash and verify a candidate.

---

## Appendix A — Bill of materials (cheap → optional)

| Item | Why | Cost | Required? |
|---|---|---|---|
| Rock 5B+ | the DUT | $$ | **yes** |
| USB-C/OTG cable | maskrom flashing | $ | **yes** |
| USB-UART adapter (CP210x/FTDI) | serial console | $ | **yes** |
| Linux host (NUC/mini-PC) | the operator bench that flashes/tests the board | $$ | **yes** |
| **USB relay (1–2 ch)** | optional recovery power + recovery-button | ~$10 | optional |
| Smart PDU / local smart plug | rack-scale / high-draw power | $$ | optional (alt to relay) |
| eMMC module | flash target | $ | **yes** |

The **cheap** release path is USB-OTG flash + USB-UART serial; a relay and PDU
are optional recovery upgrades. (MUST-NOT:
don't require expensive flash hardware — maskrom over a plain USB cable is the
baseline.)
