# CeraLive v2 — `platform/boot/` (A/B bootloader integration · Stage 4)

The RAUC `bootloader=custom` integration that gives the device **atomic A/B slot
switch + automatic rollback** on the RK3588 vendor U-Boot. Lives in the **platform**
layer because it is board-specific (console / DTB / board_id come from the manifest)
and the platform layer is the only arch-specific layer (see `../../LAYER-MAP.md`).

> **Why custom and not the stock RAUC `bootloader=uboot` adapter — decision D3.**
> The Rock 5B+ package currently staged by the pipeline reports **U-Boot 2026.04**.
> The contract is capability-based: this vendor build uses `ENV_IS_NOWHERE`, so
> `fw_setenv` does **not** persist across reboot. RAUC's
> standard uboot adapter drives `BOOT_ORDER` + per-slot `BOOT_<name>_LEFT` bootcount
> via `fw_setenv`, so it **cannot work** on this branch. We keep RAUC's exact A/B +
> bootcount *model* but change the *storage*: the state is a checksummed record file on
> the FAT `boot` partition, read+written by both a U-Boot script and userspace.

## The two halves

| Where | Files | Tooling | Installed by |
|---|---|---|---|
| **rootfs slot** (userspace) | `ceralive-boot-state` → `/usr/bin`, `boot-state-core.sh` → `/usr/lib/ceralive`, `ceralive-rauc-boot-adapter` → `/usr/lib/rauc`, `/etc/rauc/system.conf`, explicit p1 `/boot` fstab mount | none | `mkosi.finalize` → `install-boot.sh rootfs` (chroot) |
| **FAT boot partition** (p1) | `boot.scr`, `recovery.scr`, `cera_board.env`, `boot_state.txt` | `mkimage` (u-boot-tools) | disk assembly → `install-boot.sh boot-partition <dir>` |

The split exists because `mkimage` (to compile `boot.scr`) is a **host/runtime** tool,
not present in the platform chroot — so the boot-partition artifacts are produced at
disk-assembly time (where u-boot-tools is available), while the RAUC backend + state
helper + `system.conf` are pure userspace and install straight into the rootfs.

The p1 partition is GPT type XBOOTLDR, but every rootfs has a non-empty `/boot`
containing its kernel. The discoverable-partitions contract therefore suppresses the
automatic XBOOTLDR mount. `install-boot.sh rootfs` writes an explicit writable
`PARTLABEL=boot /boot` fstab entry so userspace and U-Boot share the same state file;
`nodev,nosuid,noexec` limit the shared FAT surface. Linux mounts it only after U-Boot
has already loaded the selected slot's kernel.

## State record format (`boot_state.txt`, version 2) [PARTIAL: host-verified, board gate open]

The file keeps its name but holds a binary block: exactly what U-Boot writes with
`env export -c -s 0x1000 <addr> BOOT_A_LEFT BOOT_B_LEFT BOOT_ORDER BOOT_STATE_VERSION`
and reads with `env import -c <addr> 1000 BOOT_STATE_VERSION BOOT_ORDER BOOT_A_LEFT BOOT_B_LEFT`:

| Bytes | Content |
|---|---|
| 0-3 | CRC-32 (zlib/IEEE, U-Boot's `crc32()`) of bytes 4-4095, little-endian |
| 4- | NUL-terminated entries sorted by key: `BOOT_A_LEFT=3`, `BOOT_B_LEFT=3`, `BOOT_ORDER=A B`, `BOOT_STATE_VERSION=2` |
| rest | NUL padding to 4096 bytes |

The record is the **only** automatic admission authority. **Membership admits:** a slot
the selector may boot is listed in `BOOT_ORDER`, and an unlisted slot is never tried.
The `*_LEFT` counter only bounds retries. `get-state` keeps RAUC's u-boot-adapter
meaning (`good` = listed with attempts left), so `bad` can also mean an exhausted slot
that is still the last-resort head; writers prove exclusion with `get-order`.

The layout was checked offline against upstream U-Boot v2026.01 and v2026.04
(`cmd/nvedit.c`, `lib/hashtable.c`) and both shipped edge configs (`ENV_REDUNDANT`
unset, so the header is 4 bytes; `CMD_IMPORTENV`, `CMD_EXPORTENV`, `CMD_CRC32`,
`FAT_WRITE`). After `env export -c`, `${filesize}` is the whole env size, never the
`-s` size, so `fatwrite` uses `${cera_state_size}`. A listed name the record lacks
keeps its old value on import, so every name is deleted first. **Board-qualification
gate:** byte interop with the exact Armbian-patched loaders, FAT write durability and
block-cache read-back are unproven until a board run.

### Atomic write + corruption safety

- **Atomic replacement** — the full record is created beside `boot_state.txt`, flushed,
   moved over the destination on the same filesystem, flushed again, and **read back**.
   Each operation must succeed; a rename visible after a failed flush does not prove
   durability. A tmpfs staging
  file is not used because cross-filesystem `mv` degrades into copy-then-unlink.
- **No defaults** — a missing, unreadable, wrong-size, bad-CRC, wrong-version or
  malformed record (including the legacy text format, extra variables or data after
  the entries) is refused by every command except `init`. `init` seeds factory media:
  **do not run it as recovery on an installed device**. It can re-admit unverified slots.
- **One codec, both halves** — Linux computes the CRC from the gzip trailer (the same
  CRC-32; `cksum -a crc32b` needs coreutils 9.6, newer than the CI runners). The
  guarantee covers detectable corruption; an exact replay of an earlier authentic
  record is not detectable. Both readers require the canonical bytes: the selector
  re-exports to separate scratch RAM and runs `cmp.b`, before boot and after read-back.
  Linux compares the same sorted entries and padding. Both require exact orders
  `A`, `B`, `A B`, `B A` and one-digit counters `0` through `3`.

## How rollback happens

1. U-Boot runs `boot.scr` (compiled from `boot.scr.cmd`).
2. It imports `cera_board.env` (console, fdtfile), deletes the four record names and
   imports `boot_state.txt` with `env import -c`.
3. A missing, short, bad-CRC, wrong-version or invalid record loads **no** rootfs and
   writes nothing: automatic selection stops (`exit`, back to the bootflow scan) and
   `recovery.scr` is the manual way out. There is no default and no backup copy.
4. It picks the first slot in `BOOT_ORDER` with `*_LEFT > 0` (the primary),
   **decrements** that slot's counter, persists the record (`env export -c` +
   `fatwrite`) and reads it back. If the write fails or reads back different, that
   unspent attempt is **not** booted.
5. It boots the kernel/DTB/initrd from that slot's `/boot` with
   `root=PARTLABEL=rootfs_a|b rauc.slot=A|B`, so RAUC identifies the booted slot
   explicitly rather than inferring it from the root device.
6. A healthy OS calls **`ceralive-boot-state mark-good <slot>`** (RAUC `set-state good`),
   which resets the counter to the full budget — so a good slot never counts down.
7. A slot that keeps failing never marks itself good: its counter bleeds 3→2→1→0 and
   the next boot selects the other slot only if it is listed with attempts left.
   With no attempts left, v2 selects the first listed slot as a last resort.

### The decrement in step 4 uses NO arithmetic command

This board's U-Boot is built `# CONFIG_CMD_SETEXPR is not set` (read it back from
`u-boot-config-target-1` inside the staged `linux-u-boot-*` package). The selector
originally decremented with `setexpr`, so on real hardware every boot printed
`Unknown command 'setexpr' - try 'help'` and **left the counter untouched** — the
rollback in step 7 could never trigger, and a slot that could not boot retried
forever. Confirmed over UART: 8 consecutive crash-reboots all logged `A=3 B=3`.

The budget is the closed set `0..3` (step 3 already rejects anything else), so the
decrement is a lookup, written across two variables — the branches read `cera_cur`
and assign `cera_next` — because a cascade over a single variable would fall through
`3→2→1→0` in one pass. `itest` exists on this build and `test` string comparison is
enough; do not reintroduce an arithmetic dependency.

### The scratch address in steps 2-4 is DEFINED, never inherited

`env import` / `env export` / `fatwrite` all need a scratch DRAM address, and the
script used to spell it `${loadaddr}` without defining it — inheriting whatever the
board's default U-Boot environment happened to hold. The Rock 5B+ defines `loadaddr`;
the Orange Pi 5 Plus does not (`printenv loadaddr` → `"loadaddr" not defined`), even
though `kernel_addr_r` / `fdt_addr_r` / `ramdisk_addr_r` — used in step 5 for the real
loads — are defined on both. An empty expansion does not make the command a no-op: the
argument vanishes, `env export -t ${loadaddr} BOOT_ORDER …` takes `BOOT_ORDER` as its
destination, and the write faults the memory bus — `esr 0xbe000011`,
`### ERROR ### Please RESET the board ###`, halted until a physical power cycle (not a
crash loop; the board never reaches slot B or eMMC on its own).

The script therefore does `setenv loadaddr 0x00c00000` before first use. 12 MiB is
clear of `kernel_addr_r` (4 MiB) and far below `fdt_addr_r` (131 MiB); a full
`env export` → `fatwrite` → `fatload` → `env import` round trip at that address was
proven on the real Orange Pi 5 Plus. `recovery.scr.cmd` never had this defect — it
uses only the three `*_addr_r` variables.

### A slot that cannot be loaded or booted RESETS (attempts left) or ABANDONS the device

Steps 5's kernel and DTB loads are checked. An unguarded `ext4load` failure left the
load address holding whatever was already in DRAM, and `booti` jumped into it:
`"Synchronous Abort" handler` → reset → the same slot again. Combined with the dead
counter above, that is an infinite crash loop that never reaches the other slot or
the other boot medium.

A failed kernel/DTB load, or a `booti` that returns because it rejected the image
(`Bad Linux ARM64 Image magic!`; a good kernel never returns), used to just `exit` /
fall off the end. That handed control to the bootflow scan, and on the real boards that
is not a rollback: the Rock 5B+ stopped at the `=>` prompt and the Orange Pi 5 Plus hung
in the USB scan, so a headless device stayed dark until someone typed `reset` or
pulled power (observed in the 7.2.0-ceralive6 forced-rollback drill).

While any attempt budget remains (`cera_exhausted=0`) the script now `reset`s. The next
run spends the next attempt and, once this slot's budget is 0, picks the other slot, so
the rollback is unattended and bounded to at most six resets. When every budget is
spent it keeps the old behaviour (`exit`, bootflow scan to the next boot device), never
a hot reset loop.

An existing board only gets the v2 selector and record together by fresh-flashing
the board-matched image. Do not copy either boot artifact onto legacy media by hand.

### Same-medium boot paths besides `boot.scr` [PARTIAL: source inventory only]

Both edge configs boot with `bootflow scan -lb` (script, extlinux, EFI, EFI boot manager,
VBE, PXE). `-b` scans only partitions flagged bootable, and the assembled GPT flags none
of `rootfs_a`/`rootfs_b`. The FAT p1 carries only `boot.scr`, `recovery.scr`,
`cera_board.env` and `boot_state.txt`: no `boot.scr.uimg`, `extlinux/`, `EFI/` or
`ubootefi.var`, and no bootmeth loads `recovery.scr` by name. When `boot.scr` stops,
the scan moves to other media, and on the Rock 5B+ a saved SPI-flash environment
could override `bootcmd`. None of this is board-proven.

### Legacy media and rollback [PARTIAL]

The version-2 guarantee is **fresh flash only**, with no legacy migration. The
signed bundle refuses unless the actual boot FAT on the running rootfs disk carries
both a v2 selector and a valid v2 record. A fresh v2 root refuses pre-v2 OS bundles
before RAUC writes. `ceralive-boot-script-sync` cannot cross the generation boundary
in either direction. See [OTA admission](../../../docs/ota-activation.md#rk3588-boot-generation-admission)
for refusal reasons and the single-slot limit.

The **initrd load stays optional**: the Armbian vendor package ships only the
versioned `/boot/initrd.img-<release>`, so the bare-name load legitimately fails on
the known-good path and the board boots `root=PARTLABEL=` directly.

### Updating `boot.scr` on boards that only take RAUC bundles

`boot.scr` lives on p1 and is written at disk assembly; a bundle contains only a rootfs
image. So the build also ships the compiled script inside the rootfs
(`install-boot.sh boot-payload <dir>` → `/usr/lib/ceralive/boot/boot.scr` + `.sha256`,
injected into every slot image and the bundle by `lib/disk/slot-image.sh`).
Before signing, `lib/build-bundle.sh` checks the packaged ext4: the RAUC slot
devices and the `/boot` and `/data` fstab mounts must match the build's production
or bench label policy. These checks still apply if the bundle omits `boot.scr`
and leaves the live selector in place. When present, the packaged selector
must match the same policy.

After a health-confirmed boot, `ceralive-boot-script-sync.service` replaces `/boot/boot.scr` when
its body (everything after the 64-byte uImage header, which carries a build time) differs
from the shipped one. It writes `boot.scr.new`, verifies it, renames it into place,
verifies again and restores `boot.scr.prev` if the final check fails (and verifies the
restore; exit 2 means it failed). It never creates `boot.scr`, does nothing while a kernel
activation is armed or holds the activation lock, and requires a writable vfat `/boot`. Test seams and the safety argument are in the script header; the guard is
`tests/boot-script-sync.test.sh`.

### What must be in the slot's `/boot`

`/boot/Image` and `/boot/dtb/<soc-vendor>/${fdtfile}` must both resolve — as a
symlink or as a real file/dir; the selector does not care which, and the two kernel
paths legitimately differ. `lib/verify-boot-artifacts.sh` asserts exactly this
against the emitted rootfs tar and the orchestrator runs it on every arm64 build
(`[6b/9]`), because the two paths populate `/boot` by different mechanisms and one
being complete says nothing about the other. See
[`docs/kernel-build-from-source.md`](../../docs/kernel-build-from-source.md).

## RAUC custom backend interface (`ceralive-rauc-boot-adapter`)

RAUC (`bootloader=custom`, `[handlers] bootloader-custom-backend=`) invokes the script
with the operation as `$1` and the slot `bootname` (A/B) as the trailing argument:

| RAUC op | CeraLive action |
|---|---|
| `get-current` | read the running slot from the required kernel argument `rauc.slot=A|B`; fail closed if absent |
| `get-primary` | first slot in `BOOT_ORDER` with attempts left (the one that boots next) |
| `set-primary <name>` | move `<name>` to the head of `BOOT_ORDER` + reset its attempts (activate a freshly-installed slot) |
| `get-state <name>` | `good` / `bad` |
| `set-state <name> good\|bad` | `good`: reset attempts; `bad`: zero attempts + drop from `BOOT_ORDER` |

Debian bookworm's RAUC 1.8 reads `rauc.slot=` natively and invokes the four
state/primary operations. RAUC 1.11+ prefers the optional `get-current` operation,
which deliberately reads the same kernel argument because primary can change while
the old slot is still running. State mutations delegate to `ceralive-boot-state`.

The generated `system.conf` deliberately has **no `boot-attempts=` key**. RAUC
1.13 accepts that setting only with its native `uboot` or `barebox` backends and
rejects it with `bootloader=custom` before the daemon can acquire its D-Bus name.
No replacement setting is needed: the FAT `boot_state.txt` counters and this
custom backend are the sole attempt-counting mechanism, with their existing
three-attempt default unchanged.

## Board specifics come from the manifest — never hardcoded

`install-boot.sh` reads `SERIAL_CONSOLE`, `DTB_NAME`, `BOARD_ID`,
`SINGLE_SLOT_FALLBACK` and `COMPATIBLE_STRING` from the environment (resolved from the
board+family manifest by `lib/resolve.sh`, forwarded by `lib/orchestrate.sh` via mkosi
`--environment`). It renders `cera_board.env` and compiles the automatic and recovery scripts
(the manifest's `ttyS2:1500000` becomes the kernel `console=ttyS2,1500000`) and writes
the RAUC `compatible` **verbatim from `COMPATIBLE_STRING`** — `ceralive-<board-slug>`
(e.g. `ceralive-rock-5b-plus`), the **board-specific** string the orchestrator derives
once from `board_id` (T12). It is NOT family-wide (`ceralive-rk3588`): a family default
would let one board's signed bundle install on another. `install-boot.sh` keeps **no**
local default — an empty `COMPATIBLE_STRING` is a hard error, so the on-device
`system.conf` and the signed `.raucb` can never disagree. Adding a board never edits any
file here.

## Single-slot fallback (storage < 16 GB — contract §4)

When `SINGLE_SLOT_FALLBACK=true`: `boot_state.txt` is seeded `BOOT_ORDER=A` /
`BOOT_B_LEFT=0`, and `system.conf` omits `[slot.rootfs.1]` so RAUC never targets a
non-existent partition. There is no field rollback (only one slot), and the selector
last-resort boots A.

## Files

| File | Role |
|---|---|
| `../boot-state-core.sh` | the SHARED A/B slot-state core (model, CLI, `boot-select`), identical on x86 (ships as `/usr/lib/ceralive/boot-state-core.sh`) |
| `ceralive-boot-state.sh` | the RK3588 persistence adapter over that core — the version-2 `boot_state.txt` record codec (the factory seed is its `init`); the userspace twin of `boot.scr` (ships as `/usr/bin/ceralive-boot-state`) |
| `ceralive-rauc-boot-adapter.sh` | RAUC custom backend (`/usr/lib/rauc/ceralive-rauc-boot-adapter`) |
| `boot.scr.cmd` | U-Boot selector source (compiled to `boot.scr`) |
| `cera_board.env.tmpl` | board specifics template (`@CONSOLE@`/`@DTB_NAME@`/`@BOARD_ID@`) |
| `recovery.scr.cmd` | manual A/B recovery source; explicitly loads Image, DTB, and initrd from p2 or p3 |
| `install-boot.sh` | build-time installer (`rootfs`, `boot-partition` and `boot-payload` targets) |
| `test-fallback.sh` | offline proof of decrement→rollback + backend + render (no HW/root) |
| `tests/boot-script-sanitize.test.sh` | faithful execution of the actual selector source with malformed imported state |
| `lib/verify-boot-artifacts.sh` | asserts a built rootfs carries what the selector loads, on either kernel path |
| `tests/boot-artifacts.bats` | `/boot` contract for BOTH kernel paths + the producing mechanisms |

## Test

```
mkosi/platform/boot/test-fallback.sh
tests/boot-script-sanitize.test.sh
bats tests/boot-artifacts.bats
```

Proves: fresh A/B state; 3 failed boots of A → counter 3→2→1→0 → **fallback to B**;
RAUC backend roundtrip including fail-closed `get-current`; `mark-good` reset;
single-slot has no phantom B; board
specifics differ per board (not hardcoded); `system.conf` shape; that
`boot.scr.cmd` matches the tested engine (decrement + fatwrite + manifest
  console/fdtfile + PARTLABEL slot select); the actual script is also executed through
  U-Boot command stubs against missing and malformed imported state. Corruption resilience —
  missing, unreadable, truncated, empty, bad-CRC, legacy-text, duplicate and
  out-of-budget records fail loudly rather than fabricating state, and `init` writes
  the record U-Boot's `env import -c` accepts. It also rejects
duplicate/out-of-budget stale state, preserves a deterministic all-bad last resort,
and proves userspace state replacement stays on one filesystem.
The offline health cases execute the unchanged production healthcheck with a
synthetic clean dpkg database, boot slot and build identity. Both no-receiver
and no-link cases must mark good; a dead encoder must fail at its loader probe,
and a missing dpkg status must refuse confirmation. Failed probes print their
healthcheck log so an unrelated precondition cannot make a negative pass vacuously.

`boot-script-sanitize.test.sh` additionally stubs `setexpr` as **absent** — the way
this board's U-Boot really answers — so a decrement that depends on it fails the
suite instead of the fleet. It walks the whole budget (`3→2→1→0`), proves an
exhausted A rolls over to B and that B's budget then moves too, and proves an
unloadable kernel or DTB abandons the device rather than reaching `booti`. It stubs
the board default environment the same way: a run with **no `loadaddr` defined** must
still complete the selector, and a vanished address argument is modelled as the
terminal `SERROR` the Orange Pi really produced, never as a silent no-op.
It runs the selector over a stand-in FAT directory holding real record bytes
(`tests/lib/boot-scr-sim.sh`, with `env -c` modelled by `tests/lib/uboot-env-c.py`). It
proves that every missing, short, bad-CRC, wrong-version, legacy or malformed record,
and a stale valid copy beside a damaged one, loads no rootfs and writes nothing. It also
proves that a failed, lost or torn decrement write boots nothing, and that the factory
seed and Linux-written records interoperate both ways.

`boot-artifacts.bats` proves the `/boot` contract holds for the Armbian vendor
layout (`Image`/`dtb` symlinks, versioned initrd) AND the source-built layout (real
`dtb/` dir), rejects the exact pre-fix state that shipped, and drives each artifact
out of both layouts one at a time so no single case carries the suite.

## Related

- `lib/assemble-disk.sh` writes these artifacts into the factory image and populates
  both A/B rootfs filesystems.
- `lib/build-bundle.sh` emits the signed verity/adaptive `.raucb`; the immutable root CA
  is installed as `/etc/rauc/keyring.pem`.
- The system-level post-install handler relabels the inactive ext4 slot from its
  own GPT PARTLABEL; missing labels fail OTA instead of guessing a boot label.
