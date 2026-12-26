#!/usr/bin/env bash
#
# test-fallback.sh — offline proof of the CeraLive A/B failed-boot rollback.
#
# No hardware, no root, no U-Boot. It drives the SAME state engine the on-device
# U-Boot selector uses (ceralive-boot-state.sh `boot-select`, the byte-for-byte
# twin of boot.scr.cmd) plus the RAUC custom backend, and ASSERTS:
#
#   1. Fresh A/B: A is primary, both slots good.
#   2. Failed boots of A decrement BOOT_A_LEFT 3->2->1->0; once exhausted A is
#      "bad" and the NEXT boot AUTOMATICALLY falls back to B (the core rollback).
#   3. RAUC backend roundtrip: get-primary / set-primary / get-state / set-state.
#   4. mark-good resets the attempt counter (a healthy slot stops counting down).
#   5. Single-slot: only A ever selected; B is "bad"; no phantom fallback.
#   6. install-boot.sh boot-partition renders board specifics FROM THE MANIFEST
#      ENV (console/fdtfile differ per board) — nothing hardcoded.
#   7. Run the selector's record-admission boundary; check the remaining
#      U-Boot wiring for decrement, board config and PARTLABEL selection.
#   8. Corruption resilience: the version-3 record (U-Boot `env export -c`) is the
#      only authority. When both copies are truncated / empty / missing / bad-CRC /
#      legacy-text / malformed it is refused loudly and never replaced by defaults;
#      one good copy is enough. Writes stay in place: no rename, no staging file.
#
# Run:  mkosi/platform/boot/test-fallback.sh
#
# shellcheck shell=bash

set -uo pipefail

BOOT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
STATE_HELPER="${BOOT_DIR}/ceralive-boot-state.sh"
ADAPTER="${BOOT_DIR}/ceralive-rauc-boot-adapter.sh"
INSTALL="${BOOT_DIR}/install-boot.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
STATE="${WORK}/boot_state"

# Result bookkeeping + assertions: the ONE shared copy (tests/lib/assertions.sh).
# It supplies PASS/FAIL, ok/bad and assert_eq/assert_contains with byte-identical
# output to the inline versions this file used to carry.
# shellcheck source=../../../tests/lib/assertions.sh
source "${BOOT_DIR}/../../../tests/lib/assertions.sh"
# shellcheck source=../../../tests/lib/boot-scr-sim.sh
source "${BOOT_DIR}/../../../tests/lib/boot-scr-sim.sh"

# State helper / adapter bound to the throwaway state file + 3-attempt budget.
bs()      { CERALIVE_BOOT_STATE_FILE="${STATE}" CERALIVE_BOOT_ATTEMPTS=3 bash "${STATE_HELPER}" "$@"; }
adapter() { CERALIVE_BOOT_STATE_FILE="${STATE}" CERALIVE_BOOT_ATTEMPTS=3 \
            CERALIVE_BOOT_DIR="${WORK}" CERALIVE_BOOT_SCRIPT_ABI="${BOOT_DIR}/boot-script-abi.sh" \
            CERALIVE_BOOT_STATE_BIN="${STATE_HELPER}" bash "${ADAPTER}" "$@"; }

echo "=============================================================="
echo " CeraLive Stage 4 — A/B failed-boot rollback verification"
echo " Backend: RAUC bootloader=custom (vendor U-Boot, no fw_setenv — D3)"
echo " Engine : ceralive-boot-state.sh (twin of boot.scr.cmd)"
echo "=============================================================="

echo
echo "### 1. Fresh A/B install"
bs init
assert_eq "BOOT_ORDER seeded A B" "A B" "$(bs get-order)"
assert_eq "primary is A"          "A"   "$(bs get-primary)"
assert_eq "slot A good"           "good" "$(bs get-state A)"
assert_eq "slot B good"           "good" "$(bs get-state B)"
assert_eq "A_LEFT = 3"            "3"   "$(bs get-left A)"

echo
echo "### 2. Failed boots of A -> counter decrements -> FALLBACK to B"
out="$(bs boot-select)"; assert_eq "boot 1 selects A"            "A rootfs_a" "${out}"
assert_eq "  A_LEFT 3->2"        "2" "$(bs get-left A)"
out="$(bs boot-select)"; assert_eq "boot 2 selects A"            "A rootfs_a" "${out}"
assert_eq "  A_LEFT 2->1"        "1" "$(bs get-left A)"
out="$(bs boot-select)"; assert_eq "boot 3 selects A"            "A rootfs_a" "${out}"
assert_eq "  A_LEFT 1->0"        "0" "$(bs get-left A)"
assert_eq "A now BAD (exhausted)" "bad" "$(bs get-state A)"
assert_eq "primary rolls to B"    "B"   "$(bs get-primary)"
out="$(bs boot-select)"; assert_eq "boot 4 FALLS BACK to B"      "B rootfs_b" "${out}"
assert_eq "  B_LEFT 3->2"        "2" "$(bs get-left B)"

echo
echo "### 3. RAUC custom backend roundtrip (get/set primary + state)"
bs init >/dev/null
cmdline="${WORK}/cmdline"
printf 'console=ttyS2 root=PARTLABEL=rootfs_a rauc.slot=A rw\n' >"${cmdline}"
assert_eq "backend get-current = kernel rauc.slot" "A" \
  "$(CERALIVE_BOOT_STATE_FILE="${STATE}" CERALIVE_BOOT_STATE_BIN="${STATE_HELPER}" \
    CERALIVE_KERNEL_CMDLINE_FILE="${cmdline}" bash "${ADAPTER}" get-current)"
printf 'console=ttyS2 root=PARTLABEL=rootfs_a rw\n' >"${cmdline}"
current_rc=0
CERALIVE_BOOT_STATE_FILE="${STATE}" CERALIVE_BOOT_STATE_BIN="${STATE_HELPER}" \
  CERALIVE_KERNEL_CMDLINE_FILE="${cmdline}" bash "${ADAPTER}" get-current \
  >/dev/null 2>&1 || current_rc=$?
if [[ "${current_rc}" -ne 0 ]]; then ok "backend get-current fails closed without rauc.slot"; \
  else bad "backend get-current guessed a booted slot without rauc.slot"; fi
boot_scr_compile "${BOOT_DIR}/boot.scr.cmd" "${WORK}/boot.scr" || exit 1
assert_eq "backend get-primary = A" "A" "$(adapter get-primary)"
adapter set-primary B
assert_eq "after set-primary B"     "B" "$(adapter get-primary)"
assert_eq "B_LEFT reset to 3"       "3" "$(bs get-left B)"
assert_eq "backend get-state A"     "good" "$(adapter get-state A)"
if adapter set-state A bad 2>"${WORK}/adapter.log"; then bad "dropped the only proven slot during a trial"; \
  else assert_contains "the only proven slot cannot be dropped during a trial" "${WORK}/adapter.log" "without a slot confirmed healthy"; fi
assert_eq "refusal keeps both slots" "B A" "$(bs get-order)"
adapter set-state B good
adapter set-state A bad
assert_eq "A marked bad -> dropped" "bad" "$(adapter get-state A)"
assert_eq "BOOT_ORDER drops A"      "B" "$(bs get-order)"
adapter set-state A good
assert_eq "A marked good -> back"   "good" "$(adapter get-state A)"
boot_record_copy "${STATE}" "${WORK}/state.before"
printf 'echo legacy selector\n' >"${WORK}/legacy.cmd"
boot_scr_compile "${WORK}/legacy.cmd" "${WORK}/boot.scr" || exit 1
for op in 'set-primary A' 'set-state B bad'; do
  read -r -a args <<<"${op}"
  if ! adapter "${args[@]}" 2>"${WORK}/adapter.log" &&
     grep -q 'boot.scr is not a verified v3 selector' "${WORK}/adapter.log" &&
     boot_record_same "${STATE}" "${WORK}/state.before"; then
    ok "backend refuses ${op} beside a legacy selector without writing the v3 record"
  else
    bad "backend ${op} did not refuse the mixed pair"
  fi
done

echo
echo "### 4. mark-good resets the attempt counter (healthy slot stops counting)"
bs init >/dev/null
bs boot-select >/dev/null; bs boot-select >/dev/null
assert_eq "A_LEFT drained to 1"     "1" "$(bs get-left A)"
bs mark-good A
assert_eq "mark-good restores 3"    "3" "$(bs get-left A)"
assert_eq "A good after mark-good"  "good" "$(bs get-state A)"

echo
echo "### 5. Single-slot fallback image (no B slot — contract §4)"
bs init --single-slot
assert_eq "single-slot order = A"   "A" "$(bs get-order)"
assert_eq "B is bad (no slot)"      "bad" "$(bs get-state B)"
bs boot-select >/dev/null; bs boot-select >/dev/null; bs boot-select >/dev/null
last="$(bs boot-select)"
assert_eq "exhausted A last-resorts to A (never phantom B)" "A rootfs_a" "${last}"

echo
echo "### 6. Board specifics come from the manifest env (NOT hardcoded)"
# Render the boot-partition artifacts for two different boards and prove the
# console/DTB track the env, never a baked-in value.
r5b="${WORK}/rock5b"; opi="${WORK}/opi5"
SERIAL_CONSOLE="ttyS2:1500000" DTB_NAME="rk3588-rock-5b-plus.dtb" BOARD_ID="rock-5b-plus" \
  FAMILY="rk3588" SINGLE_SLOT_FALLBACK="false" \
  bash "${INSTALL}" boot-partition "${r5b}" --allow-uncompiled >/dev/null
SERIAL_CONSOLE="ttyS2:1500000" DTB_NAME="rk3588s-orangepi-5-plus.dtb" BOARD_ID="orangepi5-plus" \
  FAMILY="rk3588" SINGLE_SLOT_FALLBACK="false" \
  bash "${INSTALL}" boot-partition "${opi}" --allow-uncompiled >/dev/null

assert_contains "rock-5b cera_board.env: console rewritten : -> ," "${r5b}/cera_board.env" "console=ttyS2,1500000"
assert_contains "rock-5b cera_board.env: fdtfile from manifest" "${r5b}/cera_board.env" "fdtfile=rk3588-rock-5b-plus.dtb"
assert_contains "rock-5b cera_board.env: board_id from manifest" "${r5b}/cera_board.env" "board_id=rock-5b-plus"
assert_contains "opi5 cera_board.env: DIFFERENT fdtfile" "${opi}/cera_board.env" "fdtfile=rk3588s-orangepi-5-plus.dtb"
assert_contains "recovery script loads slot A from p2" "${BOOT_DIR}/recovery.scr.cmd" 'setenv cera_part 2'
assert_contains "recovery script loads slot B from p3" "${BOOT_DIR}/recovery.scr.cmd" 'setenv cera_part 3'
# The U-Boot variables are the literal contract, not shell expansions.
# shellcheck disable=SC2016
assert_contains "recovery script loads kernel from selected rootfs" "${BOOT_DIR}/recovery.scr.cmd" 'ext4load ${devtype} ${devnum}:${cera_part} ${kernel_addr_r} /boot/Image'
if [[ -f "${r5b}/boot.scr" ]]; then ok "boot.scr compiled (mkimage present)"; \
  else assert_contains "boot.scr.cmd staged (mkimage absent)" "${r5b}/boot.scr.cmd" "CeraLive A/B boot selector"; fi
if [[ -f "${r5b}/recovery.scr" ]]; then ok "recovery.scr compiled (mkimage present)"; \
  else assert_contains "recovery.scr.cmd staged (mkimage absent)" "${r5b}/recovery.scr.cmd" "CeraLive manual A/B recovery selector"; fi
# differing DTB across boards proves nothing is hardcoded
if ! diff -q "${r5b}/cera_board.env" "${opi}/cera_board.env" >/dev/null; then \
  ok "two boards render DIFFERENT cera_board.env (not hardcoded)"; \
  else bad "two boards rendered identical cera_board.env (hardcoded?)"; fi

echo
echo "### 6b. RAUC system.conf rendered for the rootfs (bootloader=custom)"
abroot="${WORK}/abroot"; ssroot="${WORK}/ssroot"
ROOT="${abroot}" SERIAL_CONSOLE="ttyS2:1500000" DTB_NAME="rk3588-rock-5b-plus.dtb" \
  BOARD_ID="rock-5b-plus" COMPATIBLE_STRING="ceralive-rock-5b-plus" SINGLE_SLOT_FALLBACK="false" \
  bash "${INSTALL}" rootfs >/dev/null
ROOT="${ssroot}" SERIAL_CONSOLE="ttyS2:1500000" DTB_NAME="rk3588-rock-5b-plus.dtb" \
  BOARD_ID="rock-5b-plus" COMPATIBLE_STRING="ceralive-rock-5b-plus" SINGLE_SLOT_FALLBACK="true" \
  bash "${INSTALL}" rootfs >/dev/null
sysconf="${abroot}/etc/rauc/system.conf"
assert_contains "system.conf bootloader=custom"        "${sysconf}" "bootloader=custom"
assert_contains "system.conf backend = adapter"        "${sysconf}" "bootloader-custom-backend=/usr/lib/rauc/ceralive-rauc-boot-adapter"
# T12: compatible is BOARD-specific (ceralive-rock-5b-plus), read verbatim from
# COMPATIBLE_STRING — NOT the family-wide ceralive-rk3588 that diverged from the bundle.
assert_contains "system.conf compatible board-specific" "${sysconf}" "compatible=ceralive-rock-5b-plus"
if grep -qF "compatible=ceralive-rk3588" "${sysconf}"; then \
  bad "system.conf must NOT carry the family-wide compatible (T12 regression)"; \
  else ok "no family-wide ceralive-rk3588 compatible leaked into system.conf"; fi
assert_contains "slot A by PARTLABEL rootfs_a"         "${sysconf}" "device=/dev/disk/by-partlabel/rootfs_a"
assert_contains "slot A bootname=A"                    "${sysconf}" "bootname=A"
assert_contains "slot B by PARTLABEL rootfs_b"         "${sysconf}" "device=/dev/disk/by-partlabel/rootfs_b"
assert_contains "adapter installed to /usr/lib/rauc"   "${abroot}/usr/lib/rauc/ceralive-rauc-boot-adapter" "RAUC custom bootloader backend"
assert_contains "state helper installed to /usr/bin"   "${abroot}/usr/bin/ceralive-boot-state" "A/B boot-state"
if grep -qF "rootfs_b" "${ssroot}/etc/rauc/system.conf"; then \
  bad "single-slot system.conf must NOT reference rootfs_b"; \
  else ok "single-slot system.conf omits the B slot"; fi

echo
echo "### 6c. COMPATIBLE_STRING guard — empty compatible MUST fail loud (T12)"
# A missing compatible would silently brick OTA (device rejects every bundle); the
# installer must refuse rather than write an unusable/guessed system.conf.
guardroot="${WORK}/guardroot"; guard_rc=0
ROOT="${guardroot}" SERIAL_CONSOLE="ttyS2:1500000" DTB_NAME="rk3588-rock-5b-plus.dtb" \
  BOARD_ID="rock-5b-plus" COMPATIBLE_STRING="" SINGLE_SLOT_FALLBACK="false" \
  bash "${INSTALL}" rootfs >/dev/null 2>&1 || guard_rc=$?
if [[ "${guard_rc}" -ne 0 ]]; then ok "empty COMPATIBLE_STRING aborts install (rc=${guard_rc})"; \
  else bad "empty COMPATIBLE_STRING did NOT abort install"; fi
if [[ ! -f "${guardroot}/etc/rauc/system.conf" ]]; then ok "no system.conf written on guard abort"; \
  else bad "system.conf was written despite empty COMPATIBLE_STRING"; fi

echo
echo "### 7. boot.scr.cmd (U-Boot path) matches the tested engine"
assert_contains "decrements A counter (bootcount)" "${BOOT_DIR}/boot.scr.cmd" "setenv cera_al \"\${cera_next}\""
assert_contains "decrements B counter (bootcount)" "${BOOT_DIR}/boot.scr.cmd" "setenv cera_bl \"\${cera_next}\""
# The board's U-Boot has no CONFIG_CMD_SETEXPR, so an arithmetic decrement silently
# no-ops and a dead slot retries forever. Executable proof: tests/boot-script-sanitize.test.sh.
if grep -vE '^[[:space:]]*#' "${BOOT_DIR}/boot.scr.cmd" | grep -c 'setexpr' >/dev/null; then
  bad "boot.scr.cmd must not depend on setexpr (absent from this board's U-Boot)"
else
  ok "boot.scr.cmd depends on no arithmetic command"
fi
assert_contains "aborts rather than booti-ing an unloaded kernel" "${BOOT_DIR}/boot.scr.cmd" "FATAL /boot/Image missing"
assert_contains "persists state via fatwrite"      "${BOOT_DIR}/boot.scr.cmd" "fatwrite \${devtype} \${devnum}:1 \${loadaddr} boot_state.\${cera_copy}"
selector_fat="${WORK}/selector-fat"
mkdir -p "${selector_fat}"
printf 'console=ttyS2,1500000\nfdtfile=rk3588-rock-5b-plus.dtb\ncera_transient_bootargs=owner-setting\n' \
  >"${selector_fat}/cera_board.env"
boot_record "${selector_fat}/boot_state.1" BOOT_STATE_VERSION=3 BOOT_GENERATION=1 BOOT_A_OK=1 BOOT_B_OK=1 \
  'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3 cera_transient_bootargs=foreign-setting
cp "${selector_fat}/boot_state.1" "${selector_fat}/boot_state.2"
boot_scr_run "${selector_fat}" "${WORK}/selector.result"
assert_eq "checked record import does not alter a foreign environment variable" \
  owner-setting "$(sort -u "${WORK}/selector.result.foreign")"
[[ ! -s "${WORK}/selector.result.unchecked" ]] \
  && ok "CRC-valid state never reaches unchecked operations" \
  || bad "unchecked record operation: $(<"${WORK}/selector.result.unchecked")"

printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=3\nBOOT_B_LEFT=3\n' >"${WORK}/legacy-state"
cp "${WORK}/legacy-state" "${selector_fat}/boot_state.1"
cp "${WORK}/legacy-state" "${selector_fat}/boot_state.2"
boot_scr_run "${selector_fat}" "${WORK}/selector.result"
if [[ "$(<"${WORK}/selector.result")" == ABORTED &&
      ! -s "${WORK}/selector.result.loads" && ! -s "${WORK}/selector.result.writes" ]] &&
   cmp -s "${WORK}/legacy-state" "${selector_fat}/boot_state.1" && cmp -s "${WORK}/legacy-state" "${selector_fat}/boot_state.2"; then
  ok "legacy text cannot admit a slot or cause a write"
else
  bad "selector accepted or rewrote a legacy record"
fi
[[ ! -s "${WORK}/selector.result.unchecked" ]] \
  && ok "wrong-length state never reaches unchecked operations" \
  || bad "unchecked record operation: $(<"${WORK}/selector.result.unchecked")"
assert_contains "console from manifest env"        "${BOOT_DIR}/boot.scr.cmd" "console=\${console}"
assert_contains "fdtfile from manifest env (under rockchip/ vendor subdir)" "${BOOT_DIR}/boot.scr.cmd" "/boot/dtb/rockchip/\${fdtfile}"
assert_contains "selects rootfs_a slot"            "${BOOT_DIR}/boot.scr.cmd" "cera_root rootfs_a"
assert_contains "selects rootfs_b slot"            "${BOOT_DIR}/boot.scr.cmd" "cera_root rootfs_b"
assert_contains "accepts volatile one-boot arguments" "${BOOT_DIR}/boot.scr.cmd" 'cera_transient_bootargs'
assert_contains "clears volatile arguments before boot" "${BOOT_DIR}/boot.scr.cmd" 'setenv cera_transient_bootargs'

echo
echo "### 8. Corruption resilience — in-place writes + CRC validation + fail-closed reads"
# A power-loss during a FAT rewrite can leave the copy being written truncated, empty
# or byte-flipped. With both copies bad, reads MUST fail loudly rather than fabricate
# a recovery state. U-Boot writes the same checksum-protected record (`env export
# -c`), so a valid record is never mistaken for corruption, and a missing or legacy
# text file is no record at all. tests/boot-record-pair.test.sh covers one bad copy.

# 8a. init writes the 4 KiB record U-Boot's `env import -c` accepts.
bs init >/dev/null
assert_eq "init writes two equal 4096-byte copies" "4096 same" \
  "$(stat -c '%s' "${STATE}.1") $(cmp -s "${STATE}.1" "${STATE}.2" && echo same)"
assert_eq "U-Boot imports the record init wrote" $'BOOT_STATE_VERSION=3\nBOOT_ORDER=A B\nBOOT_GENERATION=1' \
  "$(python3 -I "${BOOT_DIR}/../../../tests/lib/uboot-env-c.py" import "${STATE}.1" 1000 BOOT_STATE_VERSION BOOT_GENERATION BOOT_ORDER | sort -r)"

# 8b. A valid CRC is trusted: a decremented (non-default) state is NOT reset.
bs boot-select >/dev/null            # A_LEFT 3 -> 2, rewritten with a fresh CRC
assert_eq "valid CRC preserved (no false reset)" "2" "$(bs get-left A)"

# 8c. BAD CRC -> loud refusal (the byte-flip / partial-write case). Offset 42 is
# BOOT_B_LEFT's digit: 1 -> 3 still decodes to valid fields, so only the CRC can refuse it.
boot_record_state "${STATE}" 'B A' 1 1
for n in 1 2; do printf '3' | dd of="${STATE}.${n}" bs=1 seek=42 conv=notrunc status=none; done
assert_eq "the flipped byte is BOOT_B_LEFT's digit" 1 "$(tr '\0' '\n' <"${STATE}.1" | grep -c '^BOOT_B_LEFT=3$')"
if bs get-order >"${STATE}.out" 2>&1; then bad "bad-CRC was accepted"
elif grep -q 'CRC mismatch' "${STATE}.out"; then ok "bad-CRC is refused"
else bad "bad-CRC refused for another reason: $(cat "${STATE}.out")"; fi
rm -f "${STATE}.out"

# 8d. TRUNCATED file (cut off mid-write) -> loud refusal.
boot_record_state "${STATE}" 'A B' 2 3
truncate -s 40 "${STATE}".[12]
if bs get-order >/dev/null 2>&1; then bad "truncated state was accepted"; else ok "truncated state is refused"; fi

# 8e. EMPTY file (0 bytes) -> loud refusal.
: >"${STATE}.1"
: >"${STATE}.2"
if bs get-order >/dev/null 2>&1; then bad "empty state was accepted"; else ok "empty state is refused"; fi

# 8f. MISSING file -> refused; nothing is fabricated, in memory or on disk.
rm -f "${STATE}".[12]
if bs get-order >/dev/null 2>&1; then bad "missing state was answered with defaults"; else ok "missing state is refused"; fi
if [[ ! -e "${STATE}.1" && ! -e "${STATE}.2" ]]; then ok "missing -> no fabricated state file created"; else bad "missing -> unexpected state file created"; fi

# 8g. The LEGACY text record (pre-checked selector) is not a version-3 record: refused.
printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=2\nBOOT_B_LEFT=3\n' | tee "${STATE}.1" >"${STATE}.2"
if bs get-left A >/dev/null 2>&1; then bad "legacy text record was trusted"; else ok "legacy text record is refused"; fi

boot_record_state "${STATE}" 'A A' 2 3
if bs get-order >/dev/null 2>&1; then bad "duplicate BOOT_ORDER was accepted"; else ok "duplicate BOOT_ORDER is refused"; fi

boot_record_state "${STATE}" 'B A' 3 999
if bs get-left B >/dev/null 2>&1; then bad "counter above budget was accepted"; else ok "counter above budget is refused"; fi

boot_record_state "${STATE}" 'A' 1 0 10
boot_record_copy "${STATE}" "${WORK}/before-bad" || exit 1
if bs set-state A bad 2>"${WORK}/last-slot.log"; then
  bad "removed the only listed slot or reported success without removing it"
else
  assert_eq "refuses to remove the only listed slot" \
    "ceralive-boot-state: cannot remove A: it is the only listed slot; refusing to leave BOOT_ORDER without a slot confirmed healthy" \
    "$(<"${WORK}/last-slot.log")"
fi
if boot_record_same "${STATE}" "${WORK}/before-bad"; then ok "refusal leaves both copies unchanged"
else bad "refusal changed the boot record"; fi
assert_eq "the only slot stays listed" "A" "$(bs get-order)"
assert_eq "refusal preserves the last attempt" "1" "$(bs get-left A)"
assert_eq "the last attempt still starts A" "A rootfs_a" "$(bs boot-select)"
assert_eq "booting A spends the last attempt" "0" "$(bs get-left A)"
assert_eq "all-bad state last-resorts deterministically" "A rootfs_a" "$(bs boot-select)"

# 8h. Both copies share one FAT. A rename or a new file rewrites directory entries and
# cluster chains that both depend on, so a write must reuse each file as it is.
bs init >/dev/null
mkdir -p "${WORK}/no-mv"; printf '#!/bin/sh\nexit 97\n' >"${WORK}/no-mv/mv"; chmod +x "${WORK}/no-mv/mv"
inodes_before="$(stat -c '%i' "${STATE}".[12])"
files_before="$(ls -A "${WORK}")"
in_place_rc=0; PATH="${WORK}/no-mv:${PATH}" bs set-state B bad || in_place_rc=$?
assert_eq "record writes need no rename" "0" "${in_place_rc}"
assert_eq "record writes keep both files" "${inodes_before}" "$(stat -c '%i' "${STATE}".[12])"
assert_eq "record writes leave no other file" "${files_before}" "$(ls -A "${WORK}")"

echo
echo "### 9-10. Streaming health gate — offline satisfiable, dead encoder fatal (T15)"
# A fresh OFFLINE first boot (no SRT receiver, no link) MUST be able to mark-good,
# else the boot counter bleeds and the slot rolls back into a brick loop (RISK-2).
# But the binary-load check stays STRICT: a slot whose cerastream cannot load its
# shared libs (boots-but-can't-encode) MUST be refused. Drive the REAL healthcheck
# with a throwaway stub toolchain and a loopback-only TCP listener.
HEALTHCHECK="${BOOT_DIR}/../../runtime/ceralive-healthcheck.sh"
HC_STUBS="${WORK}/hc-stubs"
mkdir -p "${HC_STUBS}"

mk_stub() { # <name> <line...> ; writes an executable stub of those body lines
  local f="${HC_STUBS}/$1"; shift
  { printf '#!/usr/bin/env bash\n'; printf '%s\n' "$@"; } >"${f}"
  chmod +x "${f}"
}
mk_stub systemctl  'exit 0'
mk_stub rauc       'exit 0'
mk_stub dpkg       '[[ "$*" == --audit ]]'
mk_stub cerastream  'echo "cerastream (stub) 0.0.0"; exit 0'
mk_stub srtla_send 'echo "srtla_send (stub)"; exit 0'
mk_stub cerastream_dead \
  'echo "cerastream: error while loading shared libraries: libsrt.so.1.5: cannot open shared object file" >&2' \
  'exit 127'
mk_stub ip 'echo "1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue state UNKNOWN mode DEFAULT group default qlen 1000"'
mk_stub nc 'exit 1'
mkdir -p "${WORK}/dpkg-updates"
printf 'Package: cerastream\nStatus: install ok installed\n' >"${WORK}/dpkg-status"
printf 'root=PARTLABEL=rootfs_a rauc.slot=A\n' >"${WORK}/hc-cmdline"
printf 'BUILD_ID="fallback-fixture"\n' >"${WORK}/hc-os-release"
printf '847ee4ac-0b00-4043-8d1b-5a5e1eb5b930\n' >"${WORK}/hc-boot-id"

run_healthcheck() { # <conf> <marker> [cerastream-bin] [nc-bin] -> healthcheck exit code
  local rc=0
  CERALIVE_HEALTHCHECK_CONF="$1" CERALIVE_HEALTHCHECK_MARKER="$2" \
  CERALIVE_ACTIVATION_LOCK="${WORK}/activation.lock" \
  SYSTEMCTL_BIN="${HC_STUBS}/systemctl" RAUC_BIN="${HC_STUBS}/rauc" \
  DPKG_BIN="${HC_STUBS}/dpkg" CERALIVE_DPKG_UPDATES_DIR="${WORK}/dpkg-updates" \
  CERALIVE_DPKG_STATUS_FILE="${WORK}/dpkg-status" \
  CERALIVE_HEALTHCHECK_CMDLINE_FILE="${WORK}/hc-cmdline" \
  CERALIVE_OS_RELEASE_FILE="${WORK}/hc-os-release" \
  CERALIVE_HEALTHCHECK_BOOT_ID_FILE="${WORK}/hc-boot-id" \
  CERALIVE_HEALTHY_STATE_FILE="${WORK}/healthy-state.json" \
  CERALIVE_PARTLABEL_FAILURE="${WORK}/partlabel-guard.failed" \
  CERALIVE_DEBUG_MARKER="${WORK}/debug-image" \
  CERALIVE_FORCE_HEALTHCHECK_FAIL="${WORK}/force-healthcheck-fail" \
  CERASTREAM_BIN="${3:-${HC_STUBS}/cerastream}" SRTLA_SEND_BIN="${HC_STUBS}/srtla_send" \
  IP_BIN="${HC_STUBS}/ip" NC_BIN="${4:-nc}" PATH="${HC_STUBS}:${PATH}" \
    bash "${HEALTHCHECK}" >"${WORK}/healthcheck.log" 2>&1 || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    printf '  healthcheck exit %s (%s):\n' "${rc}" "$1" >&2
    while IFS= read -r line; do printf '    %s\n' "${line}" >&2; done <"${WORK}/healthcheck.log"
  fi
  return "${rc}"
}

# 9a. OFFLINE, no upstream configured (IRL_SERVER_HOST unset) -> reach SKIPPED.
printf 'HEALTHCHECK_TIMEOUT=5\nHEALTHCHECK_RETRY_INTERVAL=1\n' >"${WORK}/hc-offline.conf"
hc_rc=0; run_healthcheck "${WORK}/hc-offline.conf" "${WORK}/marker-offline" || hc_rc=$?
assert_eq "offline (no SRT host) gate marks good -> exit 0" "0" "${hc_rc}"
if [[ -f "${WORK}/marker-offline" ]]; then ok "offline gate wrote the mark-good marker"; else bad "offline gate wrote NO marker"; fi
assert_contains "offline gate recorded healthy slot A" "${WORK}/healthy-state.json" '"slot":"A"'

# 9b. OFFLINE with a host configured but NO link up -> reach SKIPPED by the new
#     no-network guard (host is unreachable TEST-NET, only loopback is up).
printf 'IRL_SERVER_HOST=192.0.2.1\nIRL_SERVER_SRT_PORT=9000\nHEALTHCHECK_TIMEOUT=5\nHEALTHCHECK_RETRY_INTERVAL=1\n' >"${WORK}/hc-nolink.conf"
hc_rc=0; run_healthcheck "${WORK}/hc-nolink.conf" "${WORK}/marker-nolink" || hc_rc=$?
assert_eq "host set but no link up -> reach skipped -> exit 0" "0" "${hc_rc}"
assert_contains "offline receiver probe is skipped" "${WORK}/healthcheck.log" 'SKIP: no non-loopback interface up'

# 9c. ONLINE with a UDP-only receiver: a refused TCP connect warns, never blocks.
mk_stub ip 'echo "2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc mq state UP mode DEFAULT group default qlen 1000"'
printf 'IRL_SERVER_HOST=127.0.0.1\nIRL_SERVER_SRT_PORT=1\nHEALTHCHECK_TIMEOUT=0\nHEALTHCHECK_RETRY_INTERVAL=1\n' >"${WORK}/hc-udp.conf"
hc_rc=0; run_healthcheck "${WORK}/hc-udp.conf" "${WORK}/marker-udp" || hc_rc=$?
assert_eq "receiver without a TCP listener -> warning only -> exit 0" "0" "${hc_rc}"
if [[ -f "${WORK}/marker-udp" ]]; then ok "UDP-only receiver still gets mark-good"; else bad "UDP-only receiver blocked mark-good"; fi
assert_contains "refused TCP connect is logged as a warning" "${WORK}/healthcheck.log" 'WARN: no TCP answer from 127.0.0.1:1'

# 9d. A TCP listener on the same port does not prove UDP delivery.
mk_stub nc \
  'while getopts zw: flag; do' \
  '  case "$flag" in z) scan=yes ;; w) limit=$OPTARG ;; *) exit 1 ;; esac' \
  'done' \
  'shift "$((OPTIND - 1))"' \
  '[[ $scan == yes && $limit == 5 && $# == 2 && $1 == 127.0.0.1 && $2 == 1 ]]'
hc_rc=0; run_healthcheck "${WORK}/hc-udp.conf" "${WORK}/marker-tcp" || hc_rc=$?
assert_eq "TCP listener -> exit 0" "0" "${hc_rc}"
assert_contains "TCP success is not SRT confirmation" "${WORK}/healthcheck.log" 'TCP answer from 127.0.0.1:1; SRT not tested'

# 9e. A stalled nc must be stopped by the outer timeout, not its own -w.
mk_stub nc 'trap '\''echo TERM > "$0.stopped"; exit 1'\'' TERM' 'sleep 10'
hc_rc=0; SRT_CONNECT_TIMEOUT=1 run_healthcheck "${WORK}/hc-udp.conf" "${WORK}/marker-stall" || hc_rc=$?
assert_eq "stalled receiver probe -> exit 0" "0" "${hc_rc}"
assert_contains "timeout stopped the stalled probe" "${HC_STUBS}/nc.stopped" 'TERM'
assert_contains "probe timeout warns" "${WORK}/healthcheck.log" 'WARN: no TCP answer'
if [[ -f "${WORK}/marker-stall" ]]; then ok "timeout still gets mark-good"; else bad "timeout blocked mark-good"; fi

# 9f. Production has Bash but no nc. Keep a private listener open until the check finishes.
mk_stub nc 'exit 1'
coproc RECEIVER { exec python3 -I -c '
import socket, sys
with socket.socket() as server:
    server.bind(("127.0.0.1", 0))
    server.listen()
    print(server.getsockname()[1], flush=True)
    sys.stdin.readline()
'; }
receiver_pid=$RECEIVER_PID
read -r receiver_port <&"${RECEIVER[0]}" || exit 1
printf 'IRL_SERVER_HOST=127.0.0.1\nIRL_SERVER_SRT_PORT=%s\nHEALTHCHECK_TIMEOUT=0\n' "$receiver_port" >"${WORK}/hc-bash.conf"
hc_rc=0; run_healthcheck "${WORK}/hc-bash.conf" "${WORK}/marker-bash" "" "${WORK}/absent-nc" || hc_rc=$?
printf '\n' >&"${RECEIVER[1]}"
wait "$receiver_pid" || exit 1
assert_eq "Bash TCP fallback -> exit 0" "0" "${hc_rc}"
assert_contains "Bash connects to the configured TCP port" "${WORK}/healthcheck.log" "TCP answer from 127.0.0.1:${receiver_port}; SRT not tested"
if [[ -f "${WORK}/marker-bash" ]]; then ok "Bash fallback marks good"; else bad "Bash fallback blocked mark-good"; fi

# 10. STRICT: a non-loadable cerastream is the boots-but-can't-encode signature and
#     MUST fail the gate (no mark-good) even offline. TIMEOUT=0 -> fail first pass.
printf 'HEALTHCHECK_TIMEOUT=0\nHEALTHCHECK_RETRY_INTERVAL=1\n' >"${WORK}/hc-dead.conf"
hc_rc=0; run_healthcheck "${WORK}/hc-dead.conf" "${WORK}/marker-dead" "${HC_STUBS}/cerastream_dead" || hc_rc=$?
if [[ "${hc_rc}" -ne 0 ]]; then ok "dead-encoder gate FAILS (exit ${hc_rc}, no mark-good)"; else bad "dead-encoder gate exited 0 — would brick"; fi
if [[ ! -f "${WORK}/marker-dead" ]]; then ok "dead-encoder gate wrote NO mark-good marker"; else bad "dead-encoder gate wrote a marker despite failure"; fi
assert_contains "dead encoder failed at loader probe (not an unrelated prerequisite)" "${WORK}/healthcheck.log" 'cannot load its shared libraries'

# Missing dpkg metadata was the old fixture defect. Prove the REAL gate refuses it
# even with a loadable encoder, rather than teaching the healthcheck to bypass it.
rm -f "${WORK}/dpkg-status"
hc_rc=0; run_healthcheck "${WORK}/hc-offline.conf" "${WORK}/marker-no-dpkg" || hc_rc=$?
if [[ "${hc_rc}" -ne 0 && ! -e "${WORK}/marker-no-dpkg" ]]; then ok "missing dpkg status refuses offline mark-good"; else bad "missing dpkg status was accepted"; fi
assert_contains "old fixture defect reports dpkg database unavailable" "${WORK}/healthcheck.log" 'FAIL: dpkg database unavailable'

echo
echo "=============================================================="
printf ' RESULT: %d passed, %d failed\n' "${PASS}" "${FAIL}"
echo "=============================================================="
[[ "${FAIL}" -eq 0 ]]
