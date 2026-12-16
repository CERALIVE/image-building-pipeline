# CeraLive v2 — `repart/` (Stage 4 disk partition layout)

systemd-repart partition definitions that implement the **FROZEN** A/B layout from
[`../../docs/partition-contract.md`](../../docs/partition-contract.md) §3 (contract
**v2**). One `*.conf` per GPT partition; files are applied in sort order.

> These numbers are FROZEN. Changing a size, label, FS, or the partition count is a
> breaking, fleet-wide **re-flash** event for installed layouts. See §8 for
> the v3 factory exception: only the staged data minimum changes to 1,775 MiB.
> A factory-only marker authorizes expansion. Unmarked OTA disks never run repart.

## Layout (A/B, storage ≥ 16 GB — the default for both current boards)

| sort key | file | PARTLABEL | role | FS | size |
|---|---|---|---|---|---|
| — | *(no file — see "16 MB gap")* | *(none)* | idbloader + U-Boot + ATF (raw) | raw | **16 MB** |
| 10 | `10-boot.conf` | `boot` | U-Boot scripts + durable selector state | vfat | **256 MB** |
| 20 | `20-rootfs_a.conf` | `rootfs_a` | RAUC slot A | ext4 | **4096 MB** |
| 30 | `30-rootfs_b.conf` | `rootfs_b` | RAUC slot B | ext4 | **4096 MB** |
| 40 | `40-data.conf` | `data` | persistent mutable state | ext4 | **remainder ≥ 2048 MB** |

Fixed OS subtotal (16 + 256 + 4096 + 4096) = **8464 MB**. The raw image also
reserves a 1 MiB backup-GPT tail, so `data` = raw capacity − 8465 MiB.

## Bench media: `CERALIVE_BENCH_LABELS=1`

These files are the frozen production source of truth and are **never edited** by
the bench overlay. `lib/disk/repart.sh::stage_repart_dir` (sourced by
`lib/assemble-disk.sh`) rewrites `Label=` on
the STAGED COPY only, producing `xboot`/`xrootfs_a`/`xrootfs_b`/`xdata` so a bench
microSD cannot collide with the production labels on the board's eMMC. See
[`docs/dev-loop.md`](../../docs/dev-loop.md) → "Bench PARTLABEL overlay".

## Reference by PARTLABEL, never FS-UUID

Every downstream consumer (fstab, RAUC `system.conf`, U-Boot scripts) references these
partitions by **`PARTLABEL=`** (the GPT partition *name*, set via repart `Label=`).
FS-UUIDs are forbidden as slot identifiers: they are filesystem-instance state and
can change whenever a slot is recreated. The GPT PARTLABEL is the frozen identity
across update formats. `Label=` here == `PARTLABEL=` on the device.
The RK3588 rootfs explicitly mounts `PARTLABEL=boot` at `/boot`; XBOOTLDR automatic
mounting is insufficient because the slot-local kernel makes `/boot` non-empty.

## The 16 MB raw bootloader gap (no GPT entry)

The RK3588 boot ROM loads `idbloader` from sector 0x40 (32 KB) and the U-Boot + ATF
FIT from sector 0x4000 (8 MB); partition 1 must therefore start at **16 MB**. The gap
is **raw, with NO GPT partition entry** (contract §2).

systemd-repart has **no `Offset=`** key (verified on systemd 260) and places its first
partition at the 1 MB grain — it *cannot* express a 16 MB leading gap on its own.
`lib/assemble-disk.sh` therefore **pre-seeds** the GPT with `sgdisk`, creating the
`boot` partition at sector 32768 (16 MB), then runs systemd-repart with these defs:
repart **adopts** the existing `boot` partition (leaving the 16 MB gap intact) and
appends `rootfs_a [/rootfs_b] / data` after it. The `boot` def here is the size/label/
FS source of truth; the *offset* is enforced by the assembler. See that script and
`../../LAYER-MAP.md` (assembly layer).

## Single-slot fallback (storage < 16 GB — contract §4)

When the board manifest sets `single_slot_fallback: true`, the resolver surfaces
`$SINGLE_SLOT_FALLBACK=true` and `lib/assemble-disk.sh` **drops `30-rootfs_b.conf`**
from the active repart set: the disk then has `boot`, `rootfs_a`, `data` only (no B
slot, no field rollback). `data` still has a ≥ 2048 MB floor. Both current boards
(`orange-pi-5-plus`, `rock-5b-plus`) ship ≥ 16 GB media, so the flag is `false` and
`rootfs_b` is present.

## Why ext4, not squashfs, for the rootfs slots

The frozen contract pins **ext4** for `rootfs_a` / `rootfs_b` (and `data`). The
signed RAUC bundle is `format=verity` with `adaptive=block-hash-index`; its payload is
`rootfs.ext4`, a ready-made ext4 image that RAUC writes to the inactive slot rather
than an archive it unpacks into a freshly formatted one (`lib/build-bundle.sh`).
Do not "compress" the on-disk slots — that would deviate from the contract. The
verity applies to the bundle container, not to the on-disk slots, which stay plain
ext4.

## Assembly and update integration

- `lib/assemble-disk.sh` populates both A and B in a factory A/B image; repart itself
  only creates and formats the filesystems.
- RK3588 slot activation is the shipped RAUC `bootloader=custom` adapter plus the
  FAT-backed bootcount selector in `platform/boot/`.
- Signed `format=verity` `*.raucb` bundles are emitted by `lib/build-bundle.sh`.
- **`/var` + WiFi bind-mounts onto `data`** → task 30.

### First-boot data growth safety

The runtime growth helper explicitly sorts the inventory numerically by partition
number before validating labels, types, sizes and physical START/non-overlap.
Inventory display order is not a partition geometry guarantee. Invalid layouts
refuse mutation before invoking repart.

Growth uses `systemd-repart --empty=refuse --discard=no` with fixed boot/root
sizes and no formatting, copying or relabeling directives. The discard option
preserves the raw Rockchip bootloader area before partition 1. In systemd 257,
`context_discard_gap_after()` otherwise discards this area even when every
partition already exists; the option disables that path. Existing partitions
skip new-partition wiping/formatting. GPT metadata must still be rewritten to
extend data and relocate the backup GPT; no extra GPT option is needed in the
257.13 loop regression, which verifies sectors 34..32767 byte-for-byte.
See [systemd v257.13 repart source](https://github.com/systemd/systemd/blob/v257.13/src/repart/repart.c).

The default entrypoint test checks shuffled inventories and fail-closed guards.
`tests/grow-data-257.test.sh` tests every inventory permutation for ROCK A/B,
single-slot and bench-label layouts using an existing builder selected
by `CERALIVE_REPART_TEST_IMAGE`. The privileged opt-in
`tests/grow-data-loop-257.test.sh` takes `CERALIVE_REPART_TEST_BINARY`, an absolute
path to a systemd 257 executable (or wrapper for the extracted builder libraries).
Run it as root with the normal assembler prerequisites on PATH. It uses only
its own temporary file and loop device, seeds a nonzero bootloader gap and
partition sentinels, and verifies full boot/root hashes and GPT entries, gap
hash, backup GPT validity, full-disk data growth and repeat idempotence. This
is software evidence; a real first boot and subsequent reboot remain required.
