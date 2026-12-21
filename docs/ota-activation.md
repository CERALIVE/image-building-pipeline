# Staged OS and kernel slot activation [PARTIAL]

`activate-installed=false` leaves a successful RAUC OS installation in the other
rootfs without selecting it for the next boot. This image branch installs
`ceralive-rauc-activate.service` at build time and enables it for
`multi-user.target`. Its `Type=oneshot`, `RemainAfterExit=yes` and successful
`ExecStart=/bin/true` leave it active; **its `ExecStop` runs on shutdown**, not
after install. The unit retains systemd's default dependencies, including the
implicit `Conflicts=shutdown.target`. It orders after and wants `rauc.service`,
orders after D-Bus, and requires the boot-state mount (`/boot` on RK3588,
`/boot/efi` on x86) and `/data` for the armed marker. Reverse stop ordering keeps RAUC and those mounts available
until activation completes. It neither starts shutdown nor reboots the device.

The capability-gated CeraUI orchestrator uses the root-run template interface
after its own `rauc install` succeeds and it records `os-staged.json`:

```sh
systemctl start ceralive-rauc-arm@arm.service     # after a successful OS install
systemctl start ceralive-rauc-arm@disarm.service  # cancel activation
systemctl start ceralive-rauc-arm@now.service     # 7-day escalation, at idle
```

The template is not enabled at boot, and the helper accepts only `--arm`,
`--disarm`, and `--now` (plus its no-argument shutdown mode). Calling the helper
directly requires root. `--arm` checks RAUC's detailed slot status before writing
`/data/ceralive/update-state/activation-armed`; a stale/no-pending slot cannot be
armed. For OS installs, both `--now` and the shutdown hook require that marker, the absence of
`/run/ceralive/streaming`, a two-slot system still booted from its current primary,
and an installation on the other slot that has not been selected. Only then do they
run **`rauc status mark-active other`** and remove the marker on success. An OS
marker names the target boot slot. OS arming flushes the file before renaming it
and then flushes the directory. Both `--disarm` and successful selection
flush the directory after removing the marker. If interrupted after selection, the next
locked stage or mirror can retire it after ruling out a pending installation.
The read-only mirror check never removes a marker. If RAUC
fails, the marker remains but does not prove the switch failed. If streaming is present, shutdown
skips activation and `--now` refuses. `--now` changes only the next boot target;
it does **not** request a reboot. The seven-day timer and notification policy
belong to CeraUI, not this image helper.

On RK3588, RAUC unlists the destination before installation. Selection puts
it first in the boot order before RAUC saves its activation time. If interrupted
there, that slot stays first even when its attempts run out and the previous
slot starts. The helper does not select it again. Health confirmation records
selection while the order still proves it, before a direct reinstall can
unlist the destination. The locked mirror and kernel stage also save each selected OS
identity in `os-selected-A.json` or `os-selected-B.json`. A direct second
OS switch also preserves the running installation. These records cannot
grant attempts. They match the installation timestamp and count exactly.
Neither is a measure of which operation happened last.

RAUC clears activation when it records a new OS install. A local kernel
switch changes activation without changing the OS identity. When adopting
an existing installation, the writers accept a valid activation on a listed
slot or a slot with a confirmed local overlay. The first slot in the order
also proves selection when the activation save was interrupted. Native GRUB
uses the presence of RAUC activation, not the RK3588 order or receipts.

`os_install_decision` in `ceralive-kernel-state-lib.sh` is shared by activation,
health, mirroring and staging. A completed installation waits until its
selection is proven. A slot still next to boot is protected even if already
selected. When RAUC reports an installation status, only `ok` means success.
`pending` retains the previous identity and `failed` records a new one, but
neither can be activated. Once idle, a healthy source can replace either.
A named marker authorizes selection, not a grant of more attempts. The gate
uses the same rules for A and B. Passing it does not bypass kernel, health,
RAUC idle or source identity checks.

| Inactive slot history | Mirror and kernel stage |
|---|---|
| Factory, no RAUC install, before or after local kernel switches or rollback | Allow with or without an activation time. Local activation is not an OS install. |
| No install, but an unresolved marker names the inactive slot | Refuse and keep the marker. A marker naming the running slot is spent. |
| Selected RAUC install after a healthy return | Allow. Preserve its identity before another switch. |
| Waiting install, or a selected trial still next to boot | Refuse. Keep its opportunity to start. |
| Interrupted OS selection followed by fallback or a healthy return | Allow after the trial. Do not renew exhausted attempts. |
| First OS install on factory A after kernel rollback | Protect the install until selection. Allow both writers after A confirms. |
| First OS install on factory A after two healthy kernel switches | Same protection and release. |
| Cut while writing factory A, status `pending`, no completed installation | Keep A unlisted. A verified mirror from B can replace the partial copy, then staging can proceed. |
| Clock steps backward or forward between OS installation and activation | Protect an unselected install. Accept selection in either clock direction. |
| Clock steps backward or forward around kernel rollback on A or B | Allow both writers after healthy fallback. The saved OS identity still matches. |
| Clock steps backward or forward across two kernel switches | Local activation does not create a waiting OS install. |
| Same version reinstalled across either clock step | A different install time or count needs a new selection. |
| Clock steps backward or forward around interrupted OS selection | Use the order and exact identity, even without an activation timestamp. |
| Direct reinstall interrupted at unlist, before saving status | The previous selected identity still matches. Allow replacement. An earlier unselected install is still protected. |
| Direct reinstall interrupted after saving `pending` | Do not select partial content. Once idle, allow the healthy source to replace it. |
| Reinstall after an exhausted trial, including interrupted selection or a clock change | Health saves the spent identity. Neither a reboot nor unlisting renews it or blocks a later writer. |
| Kernel selection interrupted, then a cut while rolling back, with or without a prior partial OS install | Record `activated` before unlisting the exhausted target. The remaining marker cannot rearm it. Both writers can continue after recovery. |

The factory tests start with factory A and one RAUC installation on B.
Kernel staging still requires a known base identity on the running slot.

An install by the dormant hawkBit updater or the manual `ceralive-update` script
does not create CeraUI's `os-staged.json` receipt or enter its `os-staged` phase.
The orchestrator does not adopt or arm it. Without an `activation-armed` marker,
the shutdown helper exits immediately; with `activate-installed=false`, an
ordinary reboot keeps the written slot inactive. A separate, explicit operator
arm of that installed slot can use the template above, after which the same
RAUC status and streaming checks govern selection. No external install is
implicitly activated by CeraUI.

The pinned RAUC 1.15.2 retains `activate-installed=false`, which requires manual activation,
and `rauc status mark-active other` as selecting the other slot for the next boot:
[RAUC configuration](https://rauc.readthedocs.io/en/latest/reference.html#activate-installed),
[RAUC activation](https://rauc.readthedocs.io/en/latest/using.html#manually-switch-to-a-different-slot).
The helper parses RAUC's `--detailed --output-format=shell` key/value output
without sourcing it. It does not order timestamps. A shared activation
flock prevents two helper calls from racing. The marker directory is on `/data`
so an armed installation survives an ordinary boot; the streaming sentinel and
flock are on `/run` and do not.

The registered `tests/systemd-ordering-cycle.test.sh` gate invokes
`mkosi/runtime/rauc-activation.test.sh`, which stubs RAUC for each
decision path, renders both platform units through the real installer, runs
`systemd-analyze verify`, probes RAUC ordering by closing a deliberate test-only
cycle, and inspects a test systemd manager dump for the implicit shutdown conflict.
No image containing this work has been built or booted yet. The RAUC 1.15.2
source pin resolves the former kernel compatibility decision; this test is not
a hardware shutdown receipt.

## RK3588 boot-generation admission [PARTIAL]

The v3 boot record is fresh flash only. There is no migration from v2 or the old
text record. The signed RK3588 OS
bundle carries a read-only `install-check` hook and the v3 record reader. The
hook checks the board compatible string itself because RAUC 1.15.2 uses it
instead of its built-in compatible check. It checks that the mounted boot FAT
belongs to the running rootfs disk and contains both a valid v3 selector and a
readable v3 record. One good copy of the record is enough. It also requires that record to list the running rootfs.
Mixed, corrupt, missing or ambiguous media are refused before RAUC marks a
slot bad or writes it.

Before signing, the bundle builder checks the final ext4 for the approved
boot-state programs, their executable modes and their RAUC handler bindings.
If the rootfs ships a selector for boot-script sync, its v3 image must have a
matching checksum and the approved body for the build's label policy.
A bundle may omit both selector files, as the rollback probe does, to leave
the live selector in place. The builder also writes the boot partition label that the
checked rootfs uses into the signed bundle, and the hook compares it with the device.
On the device, selector sync requires two verified v3 selectors and a readable
v3 record before it can write anything to the boot FAT. Direct RAUC state
changes, including activation, also require the live selector to verify as v3.

- `is13_booted_slot_not_admitted`: after a manual recovery boot, boot from a
  slot already listed by the selector before retrying. If no admitted slot
  boots, back up settings and reflash. Do not manually mark a slot good.
- `is13_bundle_partition_labels_mismatch`: the bundle was built for the other
  partition label set. A production bundle does not install on a bench card
  (`xboot`, `xrootfs_a`, `xrootfs_b`), and a bench bundle does not install on a
  production device. Use a bundle built with the same `--bench-labels` value as the
  device. A bundle that names no label set is refused too. Without this check the
  install succeeded and the new slot then looked for partitions that do not exist.
- `is13_boot_media_unverified`: another attached CeraLive or Armbian disk
  with the same `boot` or `rootfs_*` partition labels can make the inventory
  ambiguous. Power down, remove the extra media, and retry from the intended
  boot disk. The running root also needs `lsblk` with `PARTN` support (expected
  on the Trixie images); missing support refuses rather than guessing. Check
  the column on both fresh board images during qualification.

The v3 root's pre-install handler refuses pre-v3 OS bundles before RAUC writes,
even when the board matches. Certificate-only rotation remains independent.
x86 retains its native GRUB path and has neither RK3588 fence. Fresh single-slot
media pass admission but have no inactive rootfs to receive an OS update.

On RK3588 the **running image** supplies `ceralive-pre-install`. For a v3
rootfs image it checks that the target bootname is opposite the running one, then runs
the bundle's own `install-check`, because RAUC runs that check only after this handler.
Then, under the activation lock, it retires what waits on the target slot. It ends any
live target kernel attempt as `failed` with reason `kernel_interrupted`, removes its write
intent, removes the arm marker and the target overlay. It flushes the journal and directory.
Dropping the marker also cancels the arm of an OS update already waiting on that slot,
even if RAUC then stops before it writes. The waiting update stays complete and can be
armed again.
If retirement fails, RAUC stops before writing. The handler also refuses the install
while another process holds the activation lock, while the running slot is an
unconfirmed kernel trial, or when the kernel journal cannot be read. Retry after a
healthy boot. Each refusal prints one line with its reason.

What a refusal or a later error leaves behind:

- A refusal before the retirement changes nothing. These are a wrong target, an older
  bundle, every refusal of the bundle's check, the state directory, the lock, the journal
  and a running trial.
- If the final directory flush fails, the marker and the overlay are put back, so a
  waiting OS update stays armed. Only if putting them back fails too is that arm cancelled.
- A kernel attempt waiting on the target slot is ended before its journal is flushed. If
  that flush or removing its write intent then fails (`The waiting kernel update could not
  be retired.` or `The records of the target slot could not be retired.`), the install is
  refused but the kernel attempt stays ended and must be staged again.
- After the handler passes, RAUC can still stop before it writes the slot, for example
  when it cannot remove the target from both copies of the boot record, or when an image
  does not fit. The arm is then already cancelled.

An older running image still uses its old handler, including for the install
that delivers this change. The protection starts after booting the new image.

After admission, RAUC marks the destination bad through the v3 adapter before
saving `pending` or writing the image. This removes the destination from both
copies of the record without renewing the running slot's attempts. If either copy
cannot be written and read back, or if the destination is the last slot that has
passed its health check, the adapter returns an error and RAUC stops before writing. Neither an interrupted
write nor a saved `failed` result can use the old kernel permission at
shutdown. Once RAUC saves `ok`, explicit arming works even if power fails
before the post-install hook. A new install does not inherit an earlier arm.

RAUC's service log carries the refusal reason. On a v3 root the handler's refusals,
including those of the bundle check it runs, show only a generic handler error in RAUC's
`LastError`. On an older root the bundle hook refuses, and `LastError` carries its reason.
Errors after the handler, such as a failed removal of the target, carry RAUC's own message. CeraUI can
still show its generic `rauc_install_failed`; this change adds no UI mapping. English and
es-419 release docs must tell users to back up settings and fresh-flash the
board-matched image instead of retrying OTA, downgrading or reinitializing the
boot record. They must explain the damaged-record boot stop and that single-slot
OS replacement requires a reflash.

## Local kernel activation and recovery [PARTIAL]

The kernel lane uses the same arm, disarm, immediate and shutdown interfaces.
Retained RAUC bundle timestamps do not describe a locally replaced kernel.
Instead, `staged` or `armed` kernel state and a `pending` target overlay must
agree on the attempt UUID, package, version and SHA-256. Target and booted-at-stage
bootnames must match the current other and booted slots. Partial, corrupt or
inconsistent records refuse activation rather than falling back to bundle
timestamps. The streaming sentinel still prevents selection; no helper requests
a reboot.

Staging leaves the kernel target unlisted. Only activation lists it.
`--arm` durably writes `armed` before creating the empty kernel activation marker.
For a kernel, that journal state suffices even if marker creation was interrupted.
`--disarm` records `disarmed` in the pending overlay's existing reason field,
returns the kernel to `staged` and removes the marker. Only explicit rearm
clears that reason. An older `armed` journal cannot override disarm or select
an identity in quarantine. Before `mark-active other`, the helper writes `activating` with the
current boot ID after verifying exclusion. It checks the journal and overlay
again before selection. Both OS and kernel switches refuse zero remaining
fallback attempts on the checked selector. After selection the helper clears
the marker and writes `activated`. An unlisted target with an unspent marker
in `activating` returns to `armed`, even across reboot. Terminal kernel
transitions retire permission.
If the journal disappears, recovery also retires the orphaned permission
before invalidating a pending kernel. If an older live journal names an
already confirmed running target, health settles that journal as interrupted
so the next update can proceed.

Activation holds `/run/lock/ceralive-rauc-activate.lock` from before its first
journal read through the selector change and the final journal write. Healthcheck
takes that same lock before reconciliation, including on its fast path. It
releases the lock during service checks, then reacquires it and compares the
journal and running overlay byte for byte before mark-good. Contention or a changed snapshot stops
confirmation. A target that boots with only a `staged` or `armed` journal
cannot be confirmed. An activation marker alone cannot authorize the switch.

The healthcheck reconciles before its already-confirmed fast exit and before
mark-good. It judges the running slot first. An absent overlay is normal for
a full install, not a live trial. To settle an older live journal naming
that OS, the health receipt must match the slot, build and package database.
An invalid overlay cannot confirm, even on
a manual boot. A pending overlay needs its matching switch or interrupted
success. For pending and confirmed overlays, `uname -r` must equal the release encoded in
the package name and `dpkg-query` must report that exact package installed at the
expected version. A wrong release, missing package or wrong version never
marks the target good or publishes healthy-state. The ordinary service,
binary-load, dpkg and PARTLABEL checks must also pass.

After mark-good and the boot-scoped marker/healthy-state writes, state becomes
`succeeded`, then the matching overlay becomes `confirmed`. If confirmation
was interrupted, a later invocation completes these writes even through the
already-confirmed fast path. If the system boots elsewhere while the target
remains primary and has attempts, reconciliation leaves it pending. When the
target is bad or no longer primary after a different boot, state becomes
`rolled_back` and its package/version/digest enters quarantine. Reconciliation
does not write the target filesystem. A refused trial is unlisted without
changing fallback retries or removing the last listed slot. Recovery from
an unproven root cannot revoke the fallback.

## Durable identity records [EXISTS: host contract]

Slot-sync and the healthcheck fast path read their boot-health receipt from one
snapshot. All five fields must be valid. Nested or duplicate fields, vertical
tabs and form feeds cannot certify the current boot. The shared validator
requires the same release in the package name and version in journals,
overlays and quarantine. Overlay and RAUC install counts use the same positive
15-digit maximum. `tests/kernel-state-mutations.test.sh` checks the reader and
consumer contracts against records from the shipped writers.

All kernel JSON writes share `ceralive-kernel-state-lib.sh`: create a mode-0600
temporary file beside the destination, fsync it, rename it, then fsync the
directory. The writer then reads the destination and checks every byte, including
the final newline. Readers accept JSON whitespace and any member order, but
reject NUL and other forbidden controls. A damaged quarantine blocks activation
but a previously healthy root can renew if its build and package database
match the existing health receipt. The same applies to an unreadable journal.
With no outstanding write intent, health on that same verified slot can move
an inconsistent regular file aside as `.inconsistent`. Staging recovery can
also do this with a current boot receipt and no pending or inconsistent target
overlay. The saved bytes are for inspection only. A retained rollback journal
restores its quarantine entry. The records live in `/data/ceralive/update-state`:

- `kernel-state.json`: schema 1, `attempt`, `package`, `version`, `deb_sha256`,
  `target_slot`, `booted_slot_at_stage`, `boot_id_at_activation` (null until
  activation), `state`, nullable shared-token `reason`, and `timestamps`.
  States are `staging`, `staged`, `armed`, `activating`, `activated`, `succeeded`,
  `rolled_back`, `failed`. Timestamps map these state names to UTC-Z entry times;
  the original `timestamps.staged` remains the escalation anchor.
- `kernel-quarantine.json`: a list of `{package, version, deb_sha256}` identities.
- `slot-overlay-A.json` / `slot-overlay-B.json`: `base_bundle_identity`,
  `kernel: {package, version, deb_sha256}`, `attempt`, `status` and nullable
  `reason`. The base identity retains RAUC's `slot`, `bundleHash`, `checksum`,
  `installedAt` and `installedCount`. A write-ahead invalid record contains only
  `status: "invalid"`, `attempt` and `reason`.

The stager also keeps the private `kernel-stage-intent.json` (`attempt`,
`target_write`), which no consumer reads; see [staging](kernel-staging.md).

CeraUI acknowledgement adds only `acknowledged: true`; it must not remove the
state, timestamps, identity or slot fields. Terminal reconciliation is
idempotent: a crash after `succeeded` but before confirming the overlay, or
after `rolled_back` but before quarantine, is completed on the next healthcheck,
including after acknowledgement. A later verified mirror or full RAUC install
may legitimately have retired the old overlay.

Slot-sync refuses `kernel_staged_pending` for every nonterminal staging or
activation state. A waiting OS install is protected even if RAUC still shows
an older activation. Both writers retire the receipt and index and invalidate
the target before repair. After a verified mirror slot-sync durably copies the booted overlay
or removes the target overlay when the booted slot has none. After restoring
the installed rootfs label, the post-install hook repeats the target overlay
removal. Both hooks check the image class: a certificate-only bundle can have
a rootfs in its target group but must not change that rootfs or its records.

## Limits

### RK3588 power cuts

On RK3588 v3 media with storage that honors completed
flushes, the tested power cuts leave a complete slot to start. The destination
is excluded while being written. A failed OS or kernel trial falls back to the confirmed
slot, even after that slot's own attempts run out before it is healthy again. The scripts
do not restart a trial rejected by the health check or a cancelled update. This does not prevent a new arm request. CeraUI can automatically
re-arm a cancelled kernel because it is still staged.

The same holds for a confirmed slot that a package update broke later. Once its attempts are
used up and the other slot is confirmed, it is no longer a last resort, even if the other
slot's next starts are all interrupted. One narrower case remains: if power cuts used up the
attempts of a working slot A, B is then confirmed, and a package update breaks B before the
mirror copies it onto A, the broken B is the last resort at every start
([when the bit goes](../mkosi/platform/boot/README.md#how-rollback-happens)).

An OS or kernel activation can report an error and still start the new slot as a
normal trial at the next restart. If the spare write fails, `set-primary` tries to
restore the old record there. If the second write fails, it leaves the verified spare
alone because it may be the only good copy. The old slot keeps its attempts and proven bit.
If the seven-day `ceralive-rauc-arm@now` activation fails after the spare flushes,
retries report `RAUC primary/booted rootfs mismatch` until the next restart, when the trial begins.

A matching read-only [write-order hint](../mkosi/platform/boot/README.md#writes-and-corruption-safety)
stops activation before either copy changes. If `/run` becomes unwritable after
that check, the spare may already hold the new selection when activation reports an error.

The boot record is stored twice. One copy that is missing, damaged, older or cut
short does not stop boot, and the next write repairs it. A copy that cannot be
written blocks updates, but the device keeps starting and a healthy slot can still
be confirmed. During the same boot, a failed repair of a suspect copy stops even
confirmation before it can overwrite the protected copy. If a copy becomes
unwritable during a kernel trial that
then fails, the old system keeps starting but is not confirmed until the copy can be
written again, because the failed trial cannot be removed from both copies. If U-Boot can write neither copy, it starts only a slot that has
already passed its health check. It does not start an update, because a trial that
cannot be counted would never end.

Not promised: if both copies are damaged at once, automatic boot stops and needs
manual recovery. If both return to an older valid state at once, the device may act
on it. Both copies share one partition, and only board tests can show whether one
power cut can damage both.

Linux flushes the storage cache after writing back the FAT boot record. This
keeps a refused kernel unlisted and protects the first OS install even when
RAUC has no previous status file to flush.

No image ships before the [12 board tests](RELEASE-PROCESS.md#rk3588-boot-record-v3-board-gate)
pass on both boards (ADR-0019). The host tests here do not replace them.

These limits remain with v3:

- A damaged quarantine cannot reconstruct earlier history beyond the retained
  rollback journal. A second inconsistent record or an interrupted write plus
  an inconsistent journal can still require manual recovery.
- Kernel overlay checks verify version and release, not changes to valid base
  installation counts or bundle digests. The separate OS selection record
  checks both installation time and count.
- Interrupted confirmation plus a lost overlay and a wrong installed version
  can confirm the wrong version.
- A leftover write marker without a journal can unlist a good rollback slot
  until the next mirror.
- These records cannot identify a manually started incomplete OS install.

## Capability release gate [PARTIAL: images on beta only, none on stable]

`install-update-capabilities.sh` emits `kernel-apt-stage` only with the stager,
state/mirror libraries, slot-sync and boot staging/verifier installed, and the
architecture-specific pinned `ceralive-device` payload version at or above
`KERNEL_STAGE_MIN_CERAUI`. The build carries a fresh snapshot of
`manifests/first-party-deb-versions.txt` into the runtime source mount. Comparison
uses full Debian versions, including timestamp/hash suffixes.

The minimum defaults to `2026.10.1`, the first released CeraUI that contains the
kernel lane (`dpkg` orders it above the `2026.10.0` and `2026.9.x` payloads and at
or below every `2026.10.1-<timestamp>.<hash>` payload). An image advertises the
feature only if its pinned `ceralive-device` payload reaches that minimum; an
explicitly empty `KERNEL_STAGE_MIN_CERAUI` turns it OFF. Devices already deployed
receive the capability only with a RAUC OS update that carries the stager. The base eight capabilities remain
unchanged.

`kernel-stage-recover` advertises the stager's `--recover` contract (exit 0 only once
the record is settled) over the version-3 boot-state record. It is emitted only with
`kernel-apt-stage`, the version-3 `ceralive-boot-state` and that stager installed, and
the pinned payload at or above `KERNEL_STAGE_RECOVER_MIN_CERAUI`. CeraUI's capability
reader rejects the whole file on an unknown feature, so the minimum has no default:
the feature stays OFF until a CeraUI release that knows the token is pinned.
[`versions.yaml`](../versions.yaml) defines the current CeraUI pin (`CeraUI.pin`).
Pin the separate CeraUI recovery change only after a paired
update-path conformance run; the host producer contract is not that receipt.

`tests/kernel-state-machine.bats` drives the real activation and healthcheck
CLIs against real state files and the real selector core, with only device
command boundaries stubbed. Named SIGKILL checkpoints cover selection,
mark-good and terminal-side-effect interruption. The handoff cases include
older arms after disarm and rollback, an older switch on a confirmed OS,
interrupted OS selection, and inconsistent journal and quarantine recovery.
The OS cases interrupt selection before RAUC saves status and follow both
fallback and a healthy return to the original slot. The write-boundary search
checks 142 original combinations across 20 cases, 148 including selection
receipt changes, for incomplete destinations, cancelled activations and
refused kernel trials. These are not separate reboot runs. It does not simulate hardware
damage or every possible sequence of commands.
The slot-sync and post-install
tests cover overlay replacement and retirement. These host tests do not replace
the two-board kernel drill or privileged loop/chroot acceptance.

`tests/lib/update-histories.py` explores legal command prefixes through depth
five using the directory-backed RAUC fixture and real pre-install, selector,
health, activation, mirror and kernel scripts. It includes completed, failed
and interrupted installs over staged and armed kernels and a cut between
`ok` and post-install. It branches at recorded flushes,
including the interval between unlisting and status publication. Clock steps
change fixture times, not the host clock. Each equivalent prefix carries a
count; each writer starts from its own copy of the saved state. Counts are
weighted histories, not separate boots. The search is bounded, not a claim
about all longer histories, controller failures or physical power cuts.
