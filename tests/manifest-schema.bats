#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# manifest-schema.bats — manifest & resolver schema contracts — schema self-validation,
# valid/invalid manifest fixtures, family<-board merge precedence, `@versions:`
# pin resolution, and common.sh strict-fail.
#
# Split out of the former tests/manifest.bats with the cases moved VERBATIM;
# the shared setup and every fixture helper live in manifest-helpers.bash.
#
# Run:  run-tests              (CI entrypoint)
#   or: bats tests/manifest-schema.bats

load manifest-helpers

hardware_fixture() {
  local kind="$1" fixture="$2"
  HARDWARE_MANIFESTS="$BATS_TEST_TMPDIR/manifests"
  cp -a "$PIPELINE_DIR/manifests" "$HARDWARE_MANIFESTS"
  case "$kind" in
    family)
      cp "$FIXTURES/valid-family.yaml" "$HARDWARE_MANIFESTS/families/rk3588.yaml"
      cat "$FIXTURES/hardware-policy/$fixture.yaml" >>"$HARDWARE_MANIFESTS/families/rk3588.yaml"
      ;;
    board)
      cp "$FIXTURES/valid-family.yaml" "$HARDWARE_MANIFESTS/families/rk3588.yaml"
      cp "$FIXTURES/valid-board.yaml" "$HARDWARE_MANIFESTS/boards/policy-board.yaml"
      cat "$FIXTURES/hardware-policy/$fixture.yaml" >>"$HARDWARE_MANIFESTS/boards/policy-board.yaml"
      ;;
    class)
      mkdir -p "$HARDWARE_MANIFESTS/hardware"
      cp "$FIXTURES/hardware-policy/$fixture.yaml" "$HARDWARE_MANIFESTS/hardware/module-classes.yaml"
      ;;
  esac
}

reject_hardware_fixture() {
  hardware_fixture "$1" "$2"
  run python3 "$VALIDATE_PY" --manifests "$HARDWARE_MANIFESTS"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$3"* ]]
}

@test "hardware: registry schema is valid draft-2020-12" {
  run check_schema_metaschema "$SCHEMA_DIR/module-classes.schema.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SCHEMA-OK"* ]]
}

@test "hardware: validator accepts the complete production manifest tree" {
  run python3 "$VALIDATE_PY"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 errors"* ]]
}

@test "hardware: family rejects unknown excluded class with its key" {
  reject_hardware_fixture family unknown-class exclude_module_classes
}

@test "hardware: registry rejects preserved firmware prefix" {
  reject_hardware_fixture class preserved-prefix firmware_prefixes
}

@test "hardware: registry rejects prefix containing Intel Bluetooth objects" {
  reject_hardware_fixture class bluetooth-parent firmware_prefixes
}

@test "hardware: registry rejects prefix under Marvell Bluetooth root" {
  reject_hardware_fixture class bluetooth-child firmware_prefixes
}

@test "hardware: board cannot include a class its family does not exclude" {
  reject_hardware_fixture board unexcluded-include include_module_classes
}

@test "hardware: board cannot declare excluded classes" {
  reject_hardware_fixture board board-exclude exclude_module_classes
}

@test "hardware: family cannot exclude an attachable class" {
  reject_hardware_fixture class attachable exclude_module_classes
}

@test "hardware: family sweep cannot descend into a preserved root" {
  reject_hardware_fixture family preserved-candidate sweep_candidates
}

@test "hardware: RK3588 boards resolve the same expanded firmware policy" {
  local board prefixes
  local expected="qcom intel ath10k ath11k ath12k updates microchip nvidia tegra renesas amdgpu radeon i915 xe mellanox netronome bnx2x intel/ipu intel/vsc"
  for board in rock-5b-plus orange-pi-5-plus; do
    run "$RESOLVE_SH" "$board"
    [ "$status" -eq 0 ]
    prefixes="$(printf '%s\n' "$output" | grep '^FIRMWARE_SWEEP_PREFIXES=')"
    [ "$prefixes" = "FIRMWARE_SWEEP_PREFIXES='$expected'" ]
    [[ "$prefixes" != *"mrvl/prestera"* ]]
    [[ "$output" == *"FIRMWARE_SWEEP_FILES='r8a779x_usb3_rom.mem'"* ]]
    [[ "$output" == *"FIRMWARE_PRESERVED_ROOTS='brcm rtl_bt rtw88 rtw89 rockchip mediatek iwlwifi'"* ]]
  done
}

@test "hardware: x86 resolves empty exclusion and sweep lists" {
  run "$RESOLVE_SH" x86-minipc
  [ "$status" -eq 0 ]
  [[ "$output" == *"FIRMWARE_SWEEP_PREFIXES=''"* ]]
  [[ "$output" == *"FIRMWARE_SWEEP_FILES=''"* ]]
  [[ "$output" == *"HARDWARE_EXCLUDED_MODULE_GLOBS=''"* ]]
  [[ "$output" == *"HARDWARE_EXCLUDED_KCONFIG=''"* ]]
}

@test "hardware: board add-back subtracts classes and deduplicates candidates" {
  hardware_fixture family valid-excludes
  cp "$FIXTURES/valid-board.yaml" "$HARDWARE_MANIFESTS/boards/policy-board.yaml"
  cat "$FIXTURES/hardware-policy/valid-include.yaml" >>"$HARDWARE_MANIFESTS/boards/policy-board.yaml"
  run python3 "$RESOLVE_PY" merge \
    --family "$HARDWARE_MANIFESTS/families/rk3588.yaml" \
    --board "$HARDWARE_MANIFESTS/boards/policy-board.yaml" \
    --family-schema "$FAMILY_SCHEMA" --board-schema "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'FIRMWARE_SWEEP_PREFIXES\tqcom i915 xe'* ]]
  [[ "$output" == *$'FIRMWARE_SWEEP_FILES\tfixture.bin'* ]]
  [[ "$output" == *$'HARDWARE_EXCLUDED_MODULE_GLOBS\tkernel/drivers/gpu/drm/i915/** kernel/drivers/gpu/drm/xe/**'* ]]
  [[ "$output" == *$'HARDWARE_EXCLUDED_KCONFIG\tDRM_I915 DRM_XE'* ]]
  [[ "$output" != *"HARDWARE_POLICY_"* ]]
}

@test "hardware: resolver refuses an invalid board add-back before emitting params" {
  hardware_fixture board unexcluded-include
  run python3 "$RESOLVE_PY" merge \
    --family "$HARDWARE_MANIFESTS/families/x86_64.yaml" \
    --board "$HARDWARE_MANIFESTS/boards/policy-board.yaml" \
    --family-schema "$FAMILY_SCHEMA" --board-schema "$BOARD_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"include_module_classes"* ]]
  [[ "$output" != *$'ARCH\t'* ]]
}

# ===========================================================================
# 1. Schema self-validation — the schemas are legal draft-2020-12 documents.
# ===========================================================================

@test "schema: family.schema.json is a valid draft-2020-12 schema" {
  run check_schema_metaschema "$FAMILY_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SCHEMA-OK"* ]]
}

@test "schema: board.schema.json is a valid draft-2020-12 schema" {
  run check_schema_metaschema "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SCHEMA-OK"* ]]
}

# ===========================================================================
# 2. Valid manifests — minimal fixtures + shipped manifests validate.
# ===========================================================================

@test "valid: minimal family fixture passes family schema" {
  run validate_manifest "$FIXTURES/valid-family.yaml" "$FAMILY_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "valid: minimal board fixture passes board schema" {
  run validate_manifest "$FIXTURES/valid-board.yaml" "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "valid: shipped rk3588 family validates against family schema" {
  run validate_manifest "$PIPELINE_DIR/manifests/families/rk3588.yaml" "$FAMILY_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "valid: shipped rock-5b-plus board validates against board schema" {
  run validate_manifest "$PIPELINE_DIR/manifests/boards/rock-5b-plus.yaml" "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "valid: shipped orange-pi-5-plus board validates against board schema" {
  run validate_manifest "$PIPELINE_DIR/manifests/boards/orange-pi-5-plus.yaml" "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "valid: shipped x86_64 family validates against family schema" {
  run validate_manifest "$PIPELINE_DIR/manifests/families/x86_64.yaml" "$FAMILY_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "valid: shipped x86-minipc board validates against board schema" {
  run validate_manifest "$PIPELINE_DIR/manifests/boards/x86-minipc.yaml" "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "valid: EVERY shipped manifest validates (no un-checked manifest ships)" {
  local f rc=0
  for f in "$PIPELINE_DIR"/manifests/families/*.yaml; do
    run validate_manifest "$f" "$FAMILY_SCHEMA"
    [ "$status" -eq 0 ] || { echo "family failed: $f"; echo "$output"; rc=1; }
  done
  for f in "$PIPELINE_DIR"/manifests/boards/*.yaml; do
    run validate_manifest "$f" "$BOARD_SCHEMA"
    [ "$status" -eq 0 ] || { echo "board failed: $f"; echo "$output"; rc=1; }
  done
  [ "$rc" -eq 0 ]
}

# ===========================================================================
# 3. Invalid manifests — schema rejection names the offending field.
# ===========================================================================

@test "invalid: family missing required 'arch' fails and names arch" {
  run validate_manifest "$FIXTURES/invalid-family-missing-arch.yaml" "$FAMILY_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"arch"* ]]
}

@test "invalid: board with out-of-enum app_backend fails and names app_backend" {
  run validate_manifest "$FIXTURES/invalid-board-bad-backend.yaml" "$BOARD_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"app_backend"* ]]
}

@test "invalid: family with EMPTY firmware_packages fails and names firmware_packages" {
  # orchestrate.sh require_field's FIRMWARE_PACKAGES — the expanded schema's
  # minItems:1 catches an empty set at VALIDATION, not at build (the whole point).
  run validate_manifest "$FIXTURES/invalid-family-empty-firmware.yaml" "$FAMILY_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"firmware_packages"* ]]
}

@test "invalid: family with malformed Debian package name fails and names kernel_packages" {
  run validate_manifest "$FIXTURES/invalid-family-bad-pkg-name.yaml" "$FAMILY_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"kernel_packages"* ]]
}

@test "invalid: board missing required dtb_name fails and names dtb_name" {
  run validate_manifest "$FIXTURES/invalid-board-missing-dtb_name.yaml" "$BOARD_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"dtb_name"* ]]
}

@test "valid: board with an interfaces identity map passes board schema" {
  run validate_manifest "$FIXTURES/valid-board-interfaces.yaml" "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "invalid: board with an unknown interfaces key fails and names interfaces" {
  run validate_manifest "$FIXTURES/invalid-board-bad-interface-key.yaml" "$BOARD_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"interfaces"* ]]
}

@test "invalid: board cannot assign a Wi-Fi naming role" {
  local legacy="$BATS_TEST_TMPDIR/legacy-naming.yaml"
  cp "$FIXTURES/valid-board-interfaces.yaml" "$legacy"
  printf '  wlan0: platform-fe170000.pcie-pci-0002:21:00.0\n' >>"$legacy"
  run validate_manifest "$legacy" "$BOARD_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"interfaces"* && "$output" == *"wlan0"* ]]
}

# ===========================================================================
# 4. Resolver merge-precedence — family defaults survive, board fields apply.
# ===========================================================================

@test "resolve: rock-5b-plus emits family defaults (ARCH, RAUC adapter, partition)" {
  run "$RESOLVE_SH" rock-5b-plus
  [ "$status" -eq 0 ]
  [[ "$output" == *"ARCH='arm64'"* ]]
  [[ "$output" == *"RAUC_BOOTLOADER_ADAPTER='custom'"* ]]
  [[ "$output" == *"PARTITION_TEMPLATE='rk3588-ab'"* ]]
}

@test "resolve: rock-5b-plus emits board-tier fields at board value" {
  run "$RESOLVE_SH" rock-5b-plus
  [ "$status" -eq 0 ]
  [[ "$output" == *"BOARD_ID='rock-5b-plus'"* ]]
  [[ "$output" == *"DTB_NAME='rk3588-rock-5b-plus.dtb'"* ]]
  [[ "$output" == *"QUIRKS_M2_MODEM_SIM_WORKAROUND='required'"* ]]
}

@test "resolve: board overrides family on key conflict; arrays REPLACE" {
  fam="$BATS_TEST_TMPDIR/fam.yaml"
  brd="$BATS_TEST_TMPDIR/brd.yaml"
  cat > "$fam" <<'YAML'
shared_scalar: from-family
only_in_family: family-value
list_field:
  - fam-a
  - fam-b
YAML
  cat > "$brd" <<'YAML'
shared_scalar: from-board
only_in_board: board-value
list_field:
  - brd-x
YAML
  run python3 "$RESOLVE_PY" merge --family "$fam" --board "$brd"
  [ "$status" -eq 0 ]
  # board wins on the shared key
  [[ "$output" == *$'SHARED_SCALAR\tfrom-board'* ]]
  # family-only key preserved, board-only key added
  [[ "$output" == *$'ONLY_IN_FAMILY\tfamily-value'* ]]
  [[ "$output" == *$'ONLY_IN_BOARD\tboard-value'* ]]
  # array REPLACED (board element present, family elements gone)
  [[ "$output" == *$'LIST_FIELD\tbrd-x'* ]]
  [[ "$output" != *"fam-a"* ]]
  [[ "$output" != *"fam-b"* ]]
}

# ===========================================================================
# 5. versions.yaml pin resolution — `@versions:<key>` -> pin from versions.yaml.
# ===========================================================================

@test "resolve: @versions:srtla defer token resolves to versions.yaml pin" {
  expected="$(get_pin srtla)"
  [ -n "$expected" ]   # guard: the fixture under test must actually have a pin

  stub="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$stub/manifests/boards" "$stub/manifests/families" \
           "$stub/manifests/schema" "$stub/lib/shared"
  cp "$COMMON_SH" "$RESOLVE_SH" "$RESOLVE_PY" "$stub/lib/"
  cp "$VERSIONS_LIB_SH" "$LOG_LIB_SH" "$LIB_DIR/shared/manifest-param-lib.sh" "$stub/lib/shared/"
  # Permissive schemas isolate the defer mechanism from field-shape rules.
  echo '{"type":"object"}' > "$stub/manifests/schema/board.schema.json"
  echo '{"type":"object"}' > "$stub/manifests/schema/family.schema.json"
  cat > "$stub/manifests/families/pinfam.yaml" <<'YAML'
framework_pin: "@versions:srtla"
shared: from-family
YAML
  cat > "$stub/manifests/boards/pinboard.yaml" <<'YAML'
family: pinfam
shared: from-board
YAML

  run env VERSIONS_YAML="$VERSIONS_YAML" "$stub/lib/resolve.sh" pinboard
  [ "$status" -eq 0 ]
  [[ "$output" == *"FRAMEWORK_PIN='${expected}'"* ]]
  # and the full path still applies board precedence
  [[ "$output" == *"SHARED='from-board'"* ]]
}

@test "resolve: absent defer pin fails loudly (no half-resolved token)" {
  stub="$BATS_TEST_TMPDIR/stub2"
  mkdir -p "$stub/manifests/boards" "$stub/manifests/families" \
           "$stub/manifests/schema" "$stub/lib/shared"
  cp "$COMMON_SH" "$RESOLVE_SH" "$RESOLVE_PY" "$stub/lib/"
  cp "$VERSIONS_LIB_SH" "$LOG_LIB_SH" "$LIB_DIR/shared/manifest-param-lib.sh" "$stub/lib/shared/"
  echo '{"type":"object"}' > "$stub/manifests/schema/board.schema.json"
  echo '{"type":"object"}' > "$stub/manifests/schema/family.schema.json"
  cat > "$stub/manifests/families/pinfam.yaml" <<'YAML'
framework_pin: "@versions:does-not-exist"
YAML
  cat > "$stub/manifests/boards/pinboard.yaml" <<'YAML'
family: pinfam
YAML

  run env VERSIONS_YAML="$VERSIONS_YAML" "$stub/lib/resolve.sh" pinboard
  [ "$status" -ne 0 ]
  [[ "$output" == *"does-not-exist"* ]]
}

# ===========================================================================
# 6. common.sh strict-fail — die / err_trap / require_cmd all fail loudly.
# ===========================================================================

@test "common.sh: die exits non-zero with the message on stderr" {
  run bash -c "source '$COMMON_SH'; die 'test error' 2>&1"
  [ "$status" -ne 0 ]
  [[ "$output" == *"test error"* ]]
}

@test "common.sh: err_trap fires on an unguarded non-zero command" {
  run bash -c "source '$COMMON_SH'; false; echo SHOULD_NOT_PRINT 2>&1"
  [ "$status" -ne 0 ]
  [[ "$output" != *"SHOULD_NOT_PRINT"* ]]
  [[ "$output" == *"ERROR at"* ]]
}

@test "common.sh: require_cmd dies on a missing command" {
  run bash -c "source '$COMMON_SH'; require_cmd definitely-not-a-real-cmd-xyz 2>&1"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not found"* ]]
}
