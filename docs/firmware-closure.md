# Final-rootfs firmware closure [EXISTS: artifact gate]

`stage_firmware_closure_gate` runs immediately after the size gate on the same
emitted rootfs tar, before package provenance, parity and disk assembly. It
requires host Python >= 3.11, GNU tar and `modinfo` from kmod. It mounts nothing
and executes no rootfs program. `INSTALL_BOOT_BSP=0` skips it for kernel-less
parity builds; the orchestrator's earlier `DRY_RUN` exit skips both gates.
Debug/non-shipping kernels still have to satisfy firmware closure.

Run the same check directly:

```bash
bash lib/check-firmware-closure.sh images/<board>/<timestamp>.rootfs.tar
bash lib/check-firmware-closure.sh <root-directory> <exceptions.txt>
bash tests/firmware-closure-gate.test.sh
```

The gate calls `firmware_sweep_module_refs` from the existing build sweep.
Installed `.ko*` files go through host `modinfo -F firmware`; built-in
`modules.builtin.modinfo` uses that collector's producer-format and inventory
correspondence checks. The released device stager and kernel inputs stay frozen.
Built-in firmware values must not contain control separators before prefix
normalization; multiline non-firmware metadata is unchanged.
A partial walk, failed module read, unusable metadata or missing kernel inventory
is fatal. An explicit empty inventory with no drivers is also fatal here.
Distinct `/lib/modules` and `/usr/lib/modules` trees and unterminated built-in
inventory lists are refused rather than accepting a partial scan.
Built-in-only kernels with usable driver metadata remain valid.
Development `build`/`source` links are outside the driver inventory.

Every rootfs `var/lib/dpkg/info/*.list` contributes to the shipped set, whatever
its package name. The gate reads LF-delimited `usr/lib/firmware/` and
`lib/firmware/` subpaths with at most one optional leading slash. It accepts the
legacy prefix only when `/lib` and `/usr/lib` resolve to the same artifact
directory; absent, dangling or split aliases cannot establish closure. Both
prefixes then name the same ownership set, checked under `/usr/lib/firmware/`.
A metapackage with no payload cannot hide another package's firmware.
Record framing applies to every row, but firmware filename rules apply only
to those firmware subpaths.

Module declarations may use `*` in the basename, including a bare `*` for
direct children. Directory components are literal; `**`, other glob syntax,
escaping and spaces in wildcard declarations are not supported. Ordinary
ASCII spaces in owned or exact reference basenames are literal. Tabs,
control characters and non-LF record separators cannot name ownership.
Patterns match exact package-owned names after removing compression suffixes.
If only the stored spelling matches (for example `chip*.bin.xz`), that stored
spelling is the target. A `.zst` sibling cannot replace the required `.xz`.
The pattern is never expanded from files that happen to survive in the artifact. Because dpkg lists are
untyped, a row with listed descendants is a structural directory for wildcard
matching. A leaf row is not discarded merely because a directory occupies that
name in the final rootfs.

Each concrete match, like a shipped exact reference, must resolve to a regular
rootfs file; the same name with `.zst` or `.xz` is accepted. Missing objects report
both driver and path. `checked` counts declarations; a declaration with no owned
match is counted and printed as never shipped, then allowed. Patterns do not
rebase ownership through directory aliases: links are resolved only when
checking the concrete target's presence. The gate checks static package closure,
not physical hardware compatibility.

`manifests/firmware-closure-exceptions.txt` is empty except for its header.
Each approved exception must be an exact relative target followed by one tab
and a nonempty reason. Exception records accept LF or CRLF; dpkg records
accept only LF. ASCII spaces in the target basename stay literal.
Patterns, traversal and duplicate entries fail.
An exception applies only to that missing shipped target; it cannot waive
sibling matches or an incomplete inventory. The log prints its reason.

Runtime absolute symlinks resolve relative to the supplied rootfs. Relative
links may use parent components within that root; escaping it, cycles and
dangling firmware links cannot satisfy closure. Archive member names must be
relative and cannot contain parent traversal. Hard links use archive-root
names. The reader indexes the archive and copies only module/metadata inputs
into private scratch, without extracting archive paths onto the host.
Tar enumeration and read errors remain fatal. The directory form also propagates
unreadable inventory and traversal errors.

Structural checks cannot detect every loss exactly at a valid producer record
boundary. Authentic pinned producer inputs and artifact integrity remain the
trust boundary; this gate does not invent cryptographic completeness.
Full image builds and hardware qualification are separate from synthetic QA.
Plan resolution allows EFI/GRUB's intentionally empty DTB/U-Boot package sets;
the other adapters retain their existing boot-package requirements.
