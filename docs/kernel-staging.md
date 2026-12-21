# Inactive-slot kernel staging [PARTIAL]

`/usr/lib/ceralive/ceralive-kernel-stage` is the root-only local transaction,
not an APT downloader or an activation service. CeraUI launches it as:

```sh
/usr/bin/flock -n -E 75 -x /run/lock/ceralive-update.lock \
  /usr/lib/ceralive/ceralive-kernel-stage \
  --attempt ATTEMPT --deb /absolute/candidate.deb \
  --package linux-image-7.2.0-ceralive-rk3588 \
  --version 7.2.0-ceralive2 --sha256 SHA256
```

The inherited descriptor must resolve to the update lock, with a matching
granted FLOCK WRITE row owned by the parent in `/proc/locks`. The stager never
acquires this lock. It takes the booted dpkg frontend lock and then the activation
lock, both without waiting. A busy activation lock refuses with `activation_lock_busy`.
The stager reuses
slot-sync's read-only gates: its six, connectivity (`network-not-connected`: a saved
autoconnect station Wi-Fi profile without a usable non-hotspot IPv4 default route) and
the selector pair (`selector-not-qualified`, `selector-state-invalid`,
`booted-slot-not-admitted`: `/boot/boot.scr` must import the version-3 boot-state
record, the record must read as version 3, and it must list the booted slot). Booted
and primary must agree; target resolution uses the other RAUC rootfs slot's PARTLABEL.
An armed activation, pending OS install or nonterminal kernel transaction refuses
staging. Admission checks precede writes for a new attempt. Recovery can revoke
OTHER and settle an interrupted attempt before refusing the new request.

The stager-private `kernel-stage-intent.json` beside the journal records
`{"attempt":"<attempt>","target_write":"pristine"}` before the `staging` journal
exists, and `possible` before the first target write (the `e2fsck -fy` repair).
`kernel-state.json` keeps the published schema, which CeraUI parses strictly. Before
any mirror write, the durable state is `staging` and OTHER is marked bad. The
record's order, read back, must no longer list OTHER: `bad` alone can mean an
exhausted slot that is still the selector's last resort. Its mirror receipt and
adaptive index are retired, and its overlay becomes `invalid`. The shared `ceralive-slot-mirror-lib.sh` owns only copy and dpkg
verification; slot-sync retains its own locks, mounts, receipt and eligibility.
The non-recursive source bind exposes ext4 boot files, never the FAT submount.

Before installation the target must have twice the package's Installed-Size
plus 512 MiB available to non-root, and `max(ceil(total_inodes/10), 20000)` free
inodes plus the archive's file count. The cached copy is identity-checked again.
Chroot dpkg installs the candidate, purges older kernel package names, preserves
all non-kernel freeze stanzas, rewrites the kernel name/version pin at 1001 and
holds it, then reprunes and audits. Fresh `/run` and non-recursive
`/proc`, `/sys`, `/dev`, `/dev/pts` binds are unmounted in reverse order.

The shipped boot helper and verifier require the new kernel's initrd. The
firmware boundary is exactly:

```sh
ceralive-kernel-boot-staging firmware-check TARGET \
  --kernel-release RELEASE --firmware-root TARGET/lib/firmware
```

Exit 1 reports `missing: <relative-path-or-glob>`; exit 2 is an identity or
usage error. Either fails staging. The firmware provider owns all closure
semantics; staging never upgrades firmware.

After every mount is removed, `findmnt` must prove no target submount or device
mount remains. The shipped shared ext4 reserve assertion and `e2fsck -fn` precede
the durable pending overlay and then the durable `staged` state.
**`staged` beside its matching `pending` overlay is the commit point**,
not proof of a healthy boot, and it is the only way that pair is ever written.
The commit is durable state, not what the run believes. A run that dies or fails
after it, including a `staged` rename whose directory sync failed, keeps the
committed pair. Staging checks the pair and leaves OTHER unlisted. Only
activation's `set-primary` lists a kernel trial, after checking the pair again
and verifying that the running slot has attempts left. An abort before the commit revokes OTHER (proven from
the order), invalidates the overlay, records `failed`, and only then drops the
marker. Each step waits for the previous one to be durable, so no abort shows
`staged`. A cut leaves `staging` for the next pass to repeat.
Both commit and abort compare the journal with the original staging snapshot.
A changed journal is not overwritten and its intent remains available for recovery.

### `--recover` (producer contract for CeraUI)

```sh
/usr/bin/flock -n -E 75 -x /run/lock/ceralive-update.lock /usr/lib/ceralive/ceralive-kernel-stage --recover
```

Under the lock, the helper classifies whatever record is current. Every new attempt
does the same first. It **exits 0 only when the record is settled**: absent,
terminal (`failed`/`succeeded`/`rolled_back`), or a committed `staged`/`armed`
with its matching pending overlay (activatable). It exits 0 after it has itself
settled an interrupted attempt. Otherwise it **exits 75** with the reason as the
last stderr line, and rerunning is always safe. Reasons:
`network-not-connected` (an untouched rollback slot is kept while offline),
`eligibility_revocation_failed` (the record cannot be read or written, the booted
slot is not listed, or the selector pair is not qualified), `kernel_identity_mismatch`
(an unreadable journal, or one whose target is now booted; evidence kept),
`kernel_activation_pending` (`activating`/`activated` belongs to activation and the
healthcheck), and the persistence failures `overlay_invalidation_failed`,
`state_settlement_failed` and `intent_settlement_failed`. A new attempt that had to
settle a predecessor refuses with `kernel_interrupted`; the stage CLI is unchanged.

With a finished journal, `--recover` and normal staging remove a leftover empty
`activation-armed` file before flushing the directory. `--recover` keeps a marker
that names an OS slot. Normal staging and mirroring retire it only after ruling
out a waiting install. If OS selection preceded RAUC's activation timestamp,
the first slot in the RK3588 boot order identifies the selection even after
fallback. The writers save the installation time and count before changing
that order. They compare these fields for equality, never for recency. Local
kernel activation may replace the activation time after a clock correction.
An empty marker alone, without a journal or pending overlay, still blocks staging.

Recovery checks the running overlay first. From a trial or an incomplete copy
it refuses without revoking the fallback. Before a new write, both staging and
slot-sync check the running release and installed version against any confirmed
source overlay. Neither may overwrite an OS install waiting for selection.

Forbidden control bytes (including NUL) never count as valid data. Only the
verified-source case below can move an inconsistent journal or quarantine
aside. Otherwise recovery keeps the evidence and refuses with
`kernel_identity_mismatch`, revoking OTHER when the records cannot vouch for
it. Failed settlement read-back retains the intent.

| Journal | Marker / overlay / OTHER | Outcome |
|---|---|---|
| absent | no marker or `pristine`, overlay absent/confirmed | settled; a stale marker is dropped |
| absent | `possible`, damaged marker, or overlay pending/invalid/damaged | OTHER unlisted (proven); overlay invalidated when the marker or overlay names a UUID attempt; settled |
| `staging` with inconsistent entry times | any | refuse and preserve the original anchors |
| other inconsistent journal or quarantine | no write intent, current healthy source, OTHER overlay absent, confirmed or invalid | keep the inconsistent bytes aside, reload remaining records and apply normal recovery |
| unreadable | otherwise | OTHER revoked unless a complete confirmed overlay and no `possible` marker vouch for it; refuse `kernel_identity_mismatch`, records kept |
| terminal | any | unlist an unproven OTHER before settling and dropping the marker |
| `activating`/`activated` | confirmed or absent target overlay, target listed behind source | the old switch cannot describe this replacement; settle as interrupted without revoking it |
| `staged`/`armed` | matching pending overlay | committed; settled |
| `staged`/`armed` | overlay invalid, missing, damaged or of another attempt | quarantined to `failed`/`kernel_staging_failed`; settled |
| `staging`, target now booted | OTHER's overlay | OTHER revoked unless that overlay is absent or confirmed; refuse `kernel_identity_mismatch` |
| `staging` | `pristine` marker (or no marker and an absent/confirmed overlay), OTHER listed, overlay absent/confirmed, offline | untouched: refuse `network-not-connected`, nothing written |
| `staging` | anything else, or online | quarantined to `failed`/`kernel_interrupted`; settled |

Only a complete overlay record vouches for a slot. Required journal and overlay
members must appear in their defined object, and unknown or duplicate members are
damage, not evidence. For example, wrapping a terminal journal in another object
cannot settle the attempt or clear its write marker. A directory or
symlink at a record path is damage, and the shared atomic writer refuses to move a
record into a directory. A missing marker is the marker-free base writer's state or a
lost sidecar: the overlay then decides, because every writer invalidates it before the
first target write. Recovery never re-admits OTHER: RAUC activation is the only
readmission. Acknowledgement must not delete these records. A later verified slot-sync
mirror replaces the target overlay with the booted slot's record or absence.
On RK3588, starting a v3 OS install drops the target's staged or armed kernel
even if installation later fails. The running image's pre-install handler
ends the attempt and flushes retirement before RAUC can write. RAUC unlists
the target before writing, leaving the running slot's attempts unchanged.
After a failed write, stage the kernel again from a healthy source. A complete
OS install needs its own arm, not a second install. Certificate rotation does
not cancel a kernel. Older running images lack this protection until the new
image boots. See the [activation and recovery contract](ota-activation.md).
The capability is advertised
only by images that carry the stager and pin CeraUI at or above the default minimum
`2026.10.1`; the images that carry it, `2026.10.102` and `2026.11.1`, are published to the beta channel only.
`kernel-stage-recover` additionally needs the version-3 adapter and this stager, and a
CeraUI at or above `KERNEL_STAGE_RECOVER_MIN_CERAUI`. CeraUI refuses the whole
capability file on an unknown feature, and no released CeraUI knows this one, so the
minimum is unset and the feature is OFF until a release that does is pinned.

### RK3588 power cuts and limits

On RK3588 v3 media with storage that honors completed
flushes, the tested power cuts leave a complete slot to start. The destination
is excluded while being written. A failed kernel trial falls back to the confirmed slot,
even after that slot's own attempts run out. The scripts do not restart a rejected trial or
cancelled update. This does not prevent a new arm request. CeraUI can automatically
re-arm a cancelled kernel because it is still staged.

The same holds for a confirmed slot that a package update broke later. Once its attempts are
used up and the other slot is confirmed, it is no longer a last resort, even if the other
slot's next starts are all interrupted. One narrower case remains: if power cuts used up the
attempts of a working slot A, B is then confirmed, and a package update breaks B before the
mirror copies it onto A, the broken B is the last resort at every start
([when the bit goes](../mkosi/platform/boot/README.md#how-rollback-happens)).

The boot record is stored twice, and one bad copy does not stop boot. Staging needs
both copies writable: staging may write OTHER only after both copies exclude it.
During activation, `set-primary` attempts to restore the old record only if writing
the spare fails. If the second write fails, the flushed spare keeps the selection.
Even after an error the next restart can try the new kernel, with the old slot
still listed for fallback. If both copies are damaged at once, automatic boot stops
and needs manual recovery.

Linux flushes the storage cache after writing each copy, before
reporting that OTHER is unlisted. The version-3 `boot.scr` uses the copy with the higher
generation and ignores a missing or damaged one, so a cut, a torn FAT write or an older
copy cannot re-admit OTHER before
Linux runs (see `mkosi/platform/boot/README.md`). The guarantee holds on freshly flashed media
whose roots both carry version 3; migration and rollback into an older
root are not covered. See [activation limits](ota-activation.md#limits)
for what is not promised and the release gate.

### Staging records and checks

Attempts are UUIDs. State slot fields and overlay filenames use bootnames `A`/`B`. Pending overlays
retain the actual booted RAUC identity as `base_bundle_identity`:
`slot` (the RAUC `rootfs.N` name), `bundleHash`, `checksum`, `installedAt` and
`installedCount` (1 to 999999999999999). The booted slot's own confirmed overlay supplies that identity when one
exists, because RAUC's record describes the bytes of the last bundle install; otherwise
RAUC's slot record does. An unconfirmed, malformed or invalid booted overlay refuses.
Missing or invalid byte identity refuses before mutation;
build/version labels never substitute for it. Invalid overlays contain only
`status`, `attempt` and `reason`. State reasons are JSON null or a shared kernel
reason token, with command detail in the journal. UTC state-entry anchors such
as `timestamps.staging` and `timestamps.staged` are retained through recovery.

All refusals and operational failures exit 75. Worker commands have a 600-second
deadline (test seam `CERALIVE_KERNEL_STAGE_COMMAND_TIMEOUT`) and a ten-second
termination grace. Runtime path/command overrides follow slot-sync's offline
fixture convention; production callers use the installed defaults.

`tests/kernel-stage.test.sh` covers real flock, directory-backed slots, failure
ordering and synchronous SIGKILL checkpoints. The native Debian loop/chroot
contract is required in CI through
`CERALIVE_RUN_REAL_KERNEL_STAGE_CONTRACT=required` and consumes a pre-exported
native Debian rootfs from `CERALIVE_KERNEL_STAGE_ROOTFS`; tests perform no network
access. Neither harness establishes physical board qualification.

Generate real producer records for consumer contract copies with:

```sh
TMPDIR="${TMPDIR:?set a scratch directory}" \
  bash tests/kernel-stage-contract-fixtures.sh test-results/kernel-stage-contract
```

The output contains `staged-state.json`, `pending-overlay.json`,
`invalid-overlay.json` and `failed-state.json`, copied without reserialization
from real successful and failing stager paths. `rauc-status.json` is the matching
synthetic observation for reader tests. Committed copies of the four records
live in `tests/fixtures/kernel-stage-contract/`; consumer repositories copy these
bytes into their own fixtures rather than importing a sibling at runtime.
The native harness retains native executables but sets its fixture-only APT
architecture to arm64, so real hold/unhold identities match the deployed target.
