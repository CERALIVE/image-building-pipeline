#!/usr/bin/env bats
#
# x86-raucb-bundle.bats — the canonical acceptance gate for the x86 signed-OTA
# wiring (T10). An OFFLINE, REAL-bundle sign + verify + tamper proof that the x86
# (efi/grub) Stage-4 path emits a genuine signed `.raucb` the device would accept.
#
# This is the END-TO-END twin of mkosi-image-contract.bats §11 (reproducibility): there the
# focus is bit-determinism on the RK3588 board; here it is the x86 board's signed
# OTA artifact — driven through the SAME board-agnostic build-bundle.sh, against
# the committed dev PKI (.dev-keys), stamped with the x86 compatible.
#
# Scope (no image boot, no orchestrator run, no network):
#   1. STATIC WIRING : orchestrate.sh's efi/grub Stage-4 branch invokes
#                      BUILD_BUNDLE_SH — the x86 path actually produces a bundle.
#   2. REAL SIGN+VERIFY : build-bundle.sh x86-minipc <rootfs> produces a real
#                      verity/adaptive `.raucb`; RAUC verifies its leaf chain.
#   3. TAMPER : reject a corrupt signed trailer via RAUC info, and a changed
#                      payload with intact CMS via RAUC extract's verity check.
#   4. MANIFEST : the manifest.raucm embedded IN the produced bundle carries
#                      compatible=ceralive-x86-minipc (what `rauc install` matches
#                      against the device system.conf).
#
# PKI: the THROWAWAY dev keypair generated under .dev-keys (root-ca.pem, chain.pem,
# leaf-signing.pem, leaf-signing.key — symlinks onto the dev-* files). This NEVER
# touches the production signing PKI, and uses only a repo-local path
# (CERALIVE_RAUC_PKI_DIR="$PIPELINE_DIR/.dev-keys") — no path escapes this checkout (Rule D).
#
# Dependency: bats-core + rauc + e2fsprogs. Missing toolchain ->
# the real-bundle sections SKIP (still green), exactly like §11/§14 — a host
# without RAUC never false-fails. The dev PKI is generated on demand,
# so the signing chain is exercised for real when the toolchain is present.
#
# Run:  run-tests              (CI entrypoint — registered alongside the manifest suites)
#   or: bats tests/x86-raucb-bundle.bats

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  PIPELINE_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  LIB_DIR="$PIPELINE_DIR/lib"
  BUILD_BUNDLE="$LIB_DIR/build-bundle.sh"
  # The Stage-4 dispatch is the [8/9] module; the orchestrator entry only calls it.
  ORCH="$LIB_DIR/stages/assemble.sh"
  DEV_KEYS="$PIPELINE_DIR/.dev-keys"
  COMPAT="ceralive-x86-minipc"
  BOARD="x86-minipc"
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

@test "x86 fresh A/B media can retry first boot from either populated slot" {
  local tree="$BATS_TEST_TMPDIR/root" disk="$BATS_TEST_TMPDIR/factory.raw"
  mkdir -p "$tree/sbin"
  printf 'factory-init\n' >"$tree/sbin/init"
  run env SERIAL_CONSOLE=ttyS0:115200 COMPATIBLE_STRING="$COMPAT" \
    bash "$LIB_DIR/assemble-disk-x86.sh" build --board "$BOARD" --output "$disk" --rootfs-tree "$tree"
  [ "$status" -eq 0 ]
  [ "$(stat -c %s "$disk")" = 10737418240 ]
  [ "$(mtype -i "$disk@@1048576" ::/grow.dat)" = ceralive-ab-v3 ]
  local part start label
  for part in 2 3; do
    start=$(sgdisk -i "$part" "$disk" | awk '/First sector:/{print $3}')
    label=rootfs_a
    if [[ "$part" == 3 ]]; then label=rootfs_b; fi
    dd if="$disk" of="$BATS_TEST_TMPDIR/slot" bs=1M skip="$((start / 2048))" count=4096 conv=sparse status=none
    [ "$(e2label "$BATS_TEST_TMPDIR/slot")" = "$label" ]
    [ "$(debugfs -R 'cat /sbin/init' "$BATS_TEST_TMPDIR/slot" 2>/dev/null)" = factory-init ]
  done
}

# raucb_prereqs — the real signer/verifier needs RAUC and ext4 tools.
raucb_prereqs() {
  command -v rauc       >/dev/null 2>&1 || return 1
  command -v mkfs.ext4 >/dev/null 2>&1 || return 1
  command -v dumpe2fs  >/dev/null 2>&1 || return 1
  [ -s "$DEV_KEYS/leaf-signing.key" ] || return 1
  [ -s "$DEV_KEYS/root-ca.pem" ]       || return 1
  return 0
}

# efi_branch — extract ONLY the efi/grub adapter branch of the [8/9] module's
# Stage-4 dispatch: from the `RAUC_BOOTLOADER_ADAPTER == "efi"` guard down to the
# unsupported-adapter die that terminates the dispatch. Starting at the efi guard
# guarantees any BUILD_BUNDLE_SH match is the x86 invocation, never the RK3588
# custom branch's.
efi_branch() {
  awk '
    /RAUC_BOOTLOADER_ADAPTER.*== "efi"/ { f = 1 }
    f                                   { print }
    f && /unsupported bootloader_adapter/ { exit }
  ' "$ORCH"
}

# build_x86_bundle — build a REAL signed x86 `.raucb` ONCE per file into
# BATS_FILE_TMPDIR (idempotent), driving the board-agnostic build-bundle.sh with
# the dev PKI + the x86 compatible. Under `bats --jobs N` the sections call
# this concurrently, so the build runs inside a flock'd subshell: exactly one
# test populates the shared fixture, the rest see it already built. Echoes
# nothing; the bundle lands at $BATS_FILE_TMPDIR/out/x86.raucb.
build_x86_bundle() {
  local out="$BATS_FILE_TMPDIR/out"
  local bundle="$out/x86.raucb"
  (
    command -v flock >/dev/null 2>&1 && flock 9
    [ -f "$bundle" ] && exit 0          # idempotency check INSIDE the lock (no TOCTOU)
    local tree="$BATS_FILE_TMPDIR/rootfs"
    mkdir -p "$tree/etc" "$tree/usr/bin"
    printf 'ceralive\n' > "$tree/etc/hostname"
    printf 'slot-image\n' > "$tree/usr/bin/app"
    mkdir -p "$out"
    env CERALIVE_RAUC_PKI_DIR="$DEV_KEYS" \
        COMPATIBLE_STRING="$COMPAT" \
        BUNDLE_VERSION="x86raucbtest" BUNDLE_TS="x86" BUNDLE_OUT_DIR="$out" \
        SOURCE_DATE_EPOCH=1700000000 \
        bash "$BUILD_BUNDLE" "$BOARD" "$tree" >/dev/null 2>&1
  ) 9>"$BATS_FILE_TMPDIR/.serialize.x86raucb.lock"
}

# ===========================================================================
# 1. STATIC WIRING — the [8/9] module's efi/grub Stage-4 branch calls
#    BUILD_BUNDLE_SH. T10 closed the gap where the x86 path assembled a .raw but
#    never produced the signed .raucb OTA; this asserts the producer is invoked
#    inside the efi/grub branch (and that build-bundle.sh exists to be called).
# ===========================================================================

@test "x86 wiring: the [8/9] efi/grub Stage-4 branch invokes BUILD_BUNDLE_SH" {
  [ -f "$ORCH" ]
  [ -f "$BUILD_BUNDLE" ]
  run efi_branch
  [ "$status" -eq 0 ]
  # The branch we extracted is genuinely the x86 (efi/grub) one...
  [[ "$output" == *'RAUC_BOOTLOADER_ADAPTER'* ]]
  [[ "$output" == *'"efi"'* ]]
  [[ "$output" == *'"grub"'* ]]
  # ...and it invokes the signed-bundle producer on the assembled rootfs artifact.
  [[ "$output" == *'BUILD_BUNDLE_SH'* ]]
  [[ "$output" == *'"${BUILD_BUNDLE_SH}" "${BOARD_ID}"'* ]]
  # The bundle is stamped with the board-specific compatible the device matches.
  [[ "$output" == *'COMPATIBLE_STRING'* ]]
}

# ===========================================================================
# 2. REAL SIGN + VERIFY — build-bundle.sh x86-minipc <rootfs> produces a real
#    signed .raucb whose CMS chain verifies leaf -> intermediate -> root against
#    the dev root-CA keyring. This is the meaningful artifact: the SAME signer
#    chain the device trusts, exercised end-to-end (no DRY_RUN, no mock signer).
# ===========================================================================

@test "x86 raucb: build-bundle.sh produces a real signed verity/adaptive .raucb" {
  raucb_prereqs || skip "rauc/ext4/dev-PKI not available"
  local tree="$BATS_TEST_TMPDIR/rootfs" out="$BATS_TEST_TMPDIR/out"
  mkdir -p "$tree/etc" "$out"
  printf 'ceralive\n' > "$tree/etc/hostname"
  run env CERALIVE_RAUC_PKI_DIR="$DEV_KEYS" \
      COMPATIBLE_STRING="$COMPAT" \
      BUNDLE_VERSION="x86raucbtest" BUNDLE_TS="x86" BUNDLE_OUT_DIR="$out" \
      SOURCE_DATE_EPOCH=1700000000 \
      bash "$BUILD_BUNDLE" "$BOARD" "$tree"
  [ "$status" -eq 0 ]
  [[ "$output" == *'Verified inline signature by'* ]]
  [[ "$output" == *'Bundle Format:  verity'* ]]
  [[ "$output" == *'Adaptive:  block-hash-index'* ]]
  [ -s "$out/x86.raucb" ]
  [ -f "$out/x86.raucb.sha256" ]
  run "$LIB_DIR/rauc-bundle-inspect.sh" "$out/x86.raucb" "$DEV_KEYS/root-ca.pem"
  [ "$status" -eq 0 ]
  grep -Fxq "$COMPAT" <<<"$output"
}

# ===========================================================================
# 3. TAMPER — CMS authenticates the verity root, not the payload directly.
#    `info` rejects trailer damage but accepts payload damage with intact CMS.
#    `extract` verifies the complete payload in userspace before unpacking it;
#    unlike an install, this needs no root/loop/dm-verity and proves no slot state.
# ===========================================================================

@test "x86 raucb tamper: a corrupted signed trailer makes RAUC reject the bundle" {
  raucb_prereqs || skip "rauc/ext4/dev-PKI not available"
  build_x86_bundle
  local bundle="$BATS_FILE_TMPDIR/out/x86.raucb"
  [ -s "$bundle" ]

  # Sanity: the pristine bundle verifies (so a later failure is the tamper, not setup).
  run rauc info --keyring="$DEV_KEYS/root-ca.pem" "$bundle"
  [ "$status" -eq 0 ]
  [[ "$output" == *'Bundle Format:  verity'* ]]

  local tampered="$BATS_TEST_TMPDIR/tampered.raucb"
  local offset byte
  cp "$bundle" "$tampered"
  offset="$(($(stat -c %s "$tampered") - 16))"
  byte="$(od -An -tu1 -j"$offset" -N1 "$tampered")"
  # Flip a bit: any constant byte is a no-op when the signature already holds it.
  printf '%b' "\\$(printf '%03o' "$((byte ^ 1))")" |
    dd of="$tampered" bs=1 seek="$offset" count=1 conv=notrunc 2>/dev/null
  run cmp -s "$bundle" "$tampered"
  [ "$status" -eq 1 ]

  run rauc info --keyring="$DEV_KEYS/root-ca.pem" "$tampered"
  [ "$status" -ne 0 ]
  [[ "$output" != *'Bundle Format:  verity'* ]]
}

@test "x86 raucb tamper: a flipped payload byte with intact CMS fails verity before extraction" {
  raucb_prereqs || skip "rauc/ext4/dev-PKI not available"
  build_x86_bundle
  local bundle="$BATS_FILE_TMPDIR/out/x86.raucb"
  local pristine="$BATS_TEST_TMPDIR/pristine"
  local tampered="$BATS_TEST_TMPDIR/payload-tampered.raucb"
  local rejected="$BATS_TEST_TMPDIR/rejected"

  # Given: the same real signed fixture can be verified AND unpacked.
  run rauc extract --keyring="$DEV_KEYS/root-ca.pem" "$bundle" "$pristine"
  [ "$status" -eq 0 ]
  [ -s "$pristine/rootfs.ext4" ]

  # Flip exactly one bit inside the squashfs superblock, never in CMS or its
  # length suffix. Compare every other byte, including the entire hash tree/CMS.
  cp "$bundle" "$tampered"
  local byte
  byte="$(od -An -tu1 -j64 -N1 "$tampered")"
  printf '%b' "\\$(printf '%03o' "$((byte ^ 1))")" |
    dd of="$tampered" bs=1 seek=64 count=1 conv=notrunc 2>/dev/null
  cmp -n64 "$bundle" "$tampered"
  cmp -i65 "$bundle" "$tampered"
  run rauc info --keyring="$DEV_KEYS/root-ca.pem" "$tampered"
  [ "$status" -eq 0 ]
  [[ "$output" == *'Bundle Format:  verity'* ]]

  # When: the real verifier reads the changed payload against its signed root.
  run rauc extract --keyring="$DEV_KEYS/root-ca.pem" "$tampered" "$rejected"

  # Then: fail specifically on verity integrity, before creating any output.
  [ "$status" -ne 0 ]
  [[ "$output" == *'bundle payload is corrupted'* ]]
  [ ! -e "$rejected" ]
}

# ===========================================================================
# 4. MANIFEST — the manifest.raucm EMBEDDED in the produced bundle carries
#    compatible=ceralive-x86-minipc. Re-extracting it FROM the bundle (not
#    echoing what we passed) proves the x86 compatible the orchestrator exports
#    (ceralive-<board-id>) is actually baked in — the string `rauc install`
#    matches against the device system.conf, or rejects the bundle.
# ===========================================================================

@test "x86 raucb manifest: embedded manifest.raucm has compatible=ceralive-x86-minipc" {
  raucb_prereqs || skip "rauc/ext4/dev-PKI not available"
  build_x86_bundle
  local bundle="$BATS_FILE_TMPDIR/out/x86.raucb"
  [ -s "$bundle" ]
  run rauc info --keyring="$DEV_KEYS/root-ca.pem" --output-format=json "$bundle"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"compatible":"ceralive-x86-minipc"'* ]]
  # Non-vacuity: the board-agnostic builder did NOT leak the RK3588 compatible.
  [[ "$output" != *'"compatible":"ceralive-rock-5b-plus"'* ]]
}

@test "RAUC can load the generated x86 GRUB configuration in both slot modes" {
  build_x86_bundle
  local single root
  for single in false true; do
    root="$BATS_TEST_TMPDIR/root-$single"
    ROOT="$root" COMPATIBLE_STRING="$COMPAT" SINGLE_SLOT_FALLBACK="$single" \
      bash "$PIPELINE_DIR/mkosi/platform/x86/install-x86-grub.sh" rootfs
    rauc -c "$root/etc/rauc/system.conf" -C "system:data-directory=$root/data" \
      info --keyring="$DEV_KEYS/root-ca.pem" \
      "$BATS_FILE_TMPDIR/out/x86.raucb"
  done
}
