#!/usr/bin/env bash
#
# boot-state-core.test.sh — contract for the SHARED on-device A/B slot-state core
# (mkosi/platform/boot-state-core.sh) and the two thin persistence adapters.
#
# The platform suites (test-fallback.sh, test-x86-fallback.sh) already prove the
# happy rollback path on each backend. This suite covers what neither did before
# the extraction, and what the extraction itself now has to guarantee:
#
#   parity        — the shared core really is shared: every state verb is defined
#                   once, in the core, and each adapter supplies only persistence
#   equivalence   — the SAME command sequence yields the SAME slot decisions on
#                   BOTH backends, so a future edit cannot drift one platform
#   invalid slot  — every slot-taking verb refuses a slot that is not A or B
#   counters      — the budget boundaries: 0, the last attempt, exhaustion, the
#                   no-decrement last resort, and a counter above the budget
#   staging       — both adapters are installed together with their core

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
PLATFORM_DIR="${PIPELINE_DIR}/mkosi/platform"
CORE="${PLATFORM_DIR}/boot-state-core.sh"
RK_HELPER="${PLATFORM_DIR}/boot/ceralive-boot-state.sh"
X86_HELPER="${PLATFORM_DIR}/x86/x86-boot-state.sh"
# shellcheck source=lib/boot-scr-sim.sh
source "${HERE}/lib/boot-scr-sim.sh"

PASS=0
fail() { printf 'boot-state-core: FAIL: %s\n' "$*" >&2; exit 1; }
ok()   { PASS=$(( PASS + 1 )); printf 'boot-state-core: ok  %s\n' "$*"; }

for f in "${CORE}" "${RK_HELPER}" "${X86_HELPER}"; do
  [[ -f "${f}" ]] || fail "missing source file: ${f}"
done

WORK="$(mktemp -d)"
chmod 755 "${WORK}"
NONROOT_ROOT="$(mktemp -d "${TMPDIR:-/var/tmp}/boot-state-adapters.XXXXXX")"
mkdir -p "${NONROOT_ROOT}/boot" "${NONROOT_ROOT}/x86"
cp "${RK_HELPER}" "${NONROOT_ROOT}/boot/ceralive-boot-state.sh"
cp "${X86_HELPER}" "${NONROOT_ROOT}/x86/x86-boot-state.sh"
cp "${CORE}" "${NONROOT_ROOT}/boot-state-core.sh"
chmod 755 "${NONROOT_ROOT}" "${NONROOT_ROOT}/boot" "${NONROOT_ROOT}/x86"
chmod 644 "${NONROOT_ROOT}/boot/ceralive-boot-state.sh" \
  "${NONROOT_ROOT}/x86/x86-boot-state.sh" "${NONROOT_ROOT}/boot-state-core.sh"
trap 'rm -rf "${WORK}" "${NONROOT_ROOT}"' EXIT
NONROOT_RK_HELPER="${NONROOT_ROOT}/boot/ceralive-boot-state.sh"
NONROOT_X86_HELPER="${NONROOT_ROOT}/x86/x86-boot-state.sh"

# Both adapters are driven through the same wrapper so every leg below can be run
# against either backend without knowing which one it is talking to.
rk()  { CERALIVE_BOOT_STATE_FILE="${WORK}/rk/boot_state" CERALIVE_BOOT_ATTEMPTS=3 \
          bash "${RK_HELPER}" "$@"; }
x86() { CERALIVE_GRUBENV="${WORK}/x86/grubenv" CERALIVE_BOOT_ATTEMPTS=3 \
          GRUB_EDITENV=/nonexistent-grub-editenv bash "${X86_HELPER}" "$@"; }
reset_backends() { rm -rf "${WORK}/rk" "${WORK}/x86"; mkdir -p "${WORK}/rk" "${WORK}/x86"; }
run_unprivileged() {
  local output="$1"; shift
  if (( EUID == 0 )); then
    runuser -u nobody -- "$@" >"${output}" 2>&1
  else
    "$@" >"${output}" 2>&1
  fi
}
assert_unreadable_to_runner() {
  local state_file="$1"
  # The probe expands $EUID and $1 in the child, never in the test driver.
  # shellcheck disable=SC2016
  run_unprivileged "${WORK}/permission-probe.out" bash -c '
    [[ $EUID -ne 0 && -x "$(dirname "$1")" && -f "$1" && ! -r "$1" ]]
  ' _ "${state_file}" || fail "state fixture is not an unreadable regular file for the exercising process"
}

# ---------------------------------------------------------------------------
# Parity — one definition of every state verb, in the core
# ---------------------------------------------------------------------------
CORE_VERBS=(
  slot_partlabel is_valid_slot left_of set_left ok_of set_ok in_order last_resort
  cmd_init cmd_get_order cmd_get_left cmd_get_primary cmd_set_primary
  cmd_get_state cmd_set_state cmd_mark_good cmd_boot_select cmd_dump
  boot_state_main
)
for fn in "${CORE_VERBS[@]}"; do
  grep -q "^${fn}() {" "${CORE}" || fail "${fn} is not defined in the shared core"
  for adapter in "${RK_HELPER}" "${X86_HELPER}"; do
    if grep -q "^${fn}() {" "${adapter}"; then
      fail "${fn} is re-defined in $(basename "${adapter}") — the core is no longer shared"
    fi
  done
done
ok "parity: every slot-state verb is defined once, in the shared core"

# Each adapter must supply exactly the persistence seam the core declares, and
# nothing more — that is what keeps "platform-specific" honest.
ADAPTER_HOOKS=(load_state store_state boot_state_dump_backend boot_state_usage)
for adapter in "${RK_HELPER}" "${X86_HELPER}"; do
  for fn in "${ADAPTER_HOOKS[@]}"; do
    grep -q "^${fn}() {" "${adapter}" \
      || fail "$(basename "${adapter}") does not define the ${fn} persistence hook"
  done
  grep -q 'boot_state_main "\$@"' "${adapter}" \
    || fail "$(basename "${adapter}") does not dispatch through the shared core"
done
ok "parity: both adapters define the four persistence hooks and dispatch to the core"

# ---------------------------------------------------------------------------
# Cross-backend equivalence — the same script, the same decisions
# ---------------------------------------------------------------------------
run_sequence() {
  local backend="$1"
  "${backend}" init
  printf 'order=%s\n'   "$("${backend}" get-order)"
  printf 'primary=%s\n' "$("${backend}" get-primary)"
  printf 'select=%s\n'  "$("${backend}" boot-select)"
  printf 'leftA=%s\n'   "$("${backend}" get-left A)"
  "${backend}" mark-good A
  printf 'leftA-after-good=%s\n' "$("${backend}" get-left A)"
  "${backend}" set-primary B
  printf 'order-after-setprimary=%s\n' "$("${backend}" get-order)"
  printf 'select=%s\n' "$("${backend}" boot-select)"
  printf 'select=%s\n' "$("${backend}" boot-select)"
  printf 'select=%s\n' "$("${backend}" boot-select)"
  printf 'stateB=%s\n' "$("${backend}" get-state B)"
  printf 'rollover=%s\n' "$("${backend}" boot-select)"
  printf 'primary=%s\n'  "$("${backend}" get-primary)"
}
reset_backends
run_sequence rk  >"${WORK}/rk.seq"
run_sequence x86 >"${WORK}/x86.seq"
diff -u "${WORK}/rk.seq" "${WORK}/x86.seq" >"${WORK}/seq.diff" \
  || fail "the two backends disagree on the shared sequence:"$'\n'"$(cat "${WORK}/seq.diff")"
grep -q 'rollover=A rootfs_a' "${WORK}/rk.seq" \
  || fail "an exhausted B did not roll over to A (non-vacuity):"$'\n'"$(cat "${WORK}/rk.seq")"
ok "equivalence: RK3588 and x86 produce byte-identical decisions for one sequence"

# ---------------------------------------------------------------------------
# Invalid slot state
# ---------------------------------------------------------------------------
reset_backends
rk init >/dev/null; x86 init >/dev/null
for backend in rk x86; do
  for verb in "get-left" "get-state" "set-primary"; do
    if "${backend}" "${verb}" C >/dev/null 2>&1; then
      fail "${backend} ${verb} accepted slot 'C'"
    fi
    if "${backend}" "${verb}" a >/dev/null 2>&1; then
      fail "${backend} ${verb} accepted lowercase slot 'a' (slot names are exact)"
    fi
    if "${backend}" "${verb}" "" >/dev/null 2>&1; then
      fail "${backend} ${verb} accepted an empty slot"
    fi
  done
  if "${backend}" set-state A maybe >/dev/null 2>&1; then
    fail "${backend} set-state accepted a state that is neither good nor bad"
  fi
  if "${backend}" set-state Z bad >/dev/null 2>&1; then
    fail "${backend} set-state accepted an invalid slot"
  fi
  if "${backend}" mark-good Q >/dev/null 2>&1; then
    fail "${backend} mark-good accepted an invalid slot"
  fi
  if "${backend}" not-a-command >/dev/null 2>&1; then
    fail "${backend} accepted an unknown command"
  fi
  if "${backend}" init --attempts nope >/dev/null 2>&1; then
    fail "${backend} init accepted a non-numeric attempt budget"
  fi
  if "${backend}" init --bogus >/dev/null 2>&1; then
    fail "${backend} init accepted an unknown argument"
  fi
done
ok "invalid: every slot-taking verb refuses a slot outside {A,B}, on both backends"

# A slot name that is not A or B must never resolve to a rootfs PARTLABEL — this
# is the leg that stops a typo becoming a boot argument.
if bash -c '
  set -euo pipefail
  BOOT_STATE_TOOL=probe BOOT_ATTEMPTS=3 BOOT_STATE_KEEP_LAST_SLOT=1
  load_state() { :; }; store_state() { :; }
  boot_state_dump_backend() { :; }; boot_state_usage() { :; }
  # shellcheck disable=SC1090
  source "$1"
  slot_partlabel C
' _ "${CORE}" >/dev/null 2>&1; then
  fail "slot_partlabel resolved a PARTLABEL for an invalid slot"
fi
ok "invalid: slot_partlabel refuses to invent a PARTLABEL for an unknown slot"

# ---------------------------------------------------------------------------
# Counter boundaries
# ---------------------------------------------------------------------------
reset_backends
for backend in rk x86; do
  # A zero budget: the slot is bad from the start and boot-select must take the
  # last-resort branch WITHOUT decrementing below zero.
  "${backend}" init --attempts 0 >/dev/null
  [[ "$("${backend}" get-left A)" == "0" ]] \
    || fail "${backend}: --attempts 0 did not leave slot A at 0"
  [[ "$("${backend}" get-state A)" == "bad" ]] \
    || fail "${backend}: a zero-budget slot is not reported bad"
  [[ "$("${backend}" boot-select)" == "A rootfs_a" ]] \
    || fail "${backend}: an all-exhausted state did not last-resort boot the head of BOOT_ORDER"
  [[ "$("${backend}" get-left A)" == "0" ]] \
    || fail "${backend}: the last-resort boot decremented a counter that was already 0"
  [[ "$("${backend}" get-primary)" == "A" ]] \
    || fail "${backend}: get-primary disagreed with boot-select on the last-resort slot"
done
ok "counters: a zero budget is bad, last-resort boots the head, and never goes negative"

reset_backends
for backend in rk x86; do
  # A budget of exactly 1: one attempt, then the slot is bad and B takes over.
  "${backend}" init --attempts 1 >/dev/null
  [[ "$("${backend}" boot-select)" == "A rootfs_a" ]] || fail "${backend}: attempt 1 did not pick A"
  [[ "$("${backend}" get-left A)" == "0" ]] || fail "${backend}: the single attempt was not spent"
  [[ "$("${backend}" get-state A)" == "bad" ]] || fail "${backend}: a spent slot is not bad"
  [[ "$("${backend}" boot-select)" == "B rootfs_b" ]] \
    || fail "${backend}: the boot after A's last attempt did not fall through to B"
done
ok "counters: the last attempt is spent exactly once, then the other slot takes over"

reset_backends
for backend in rk x86; do
  # mark-good must restore the FULL budget from any point, including 0.
  "${backend}" init --attempts 3 >/dev/null
  "${backend}" boot-select >/dev/null
  "${backend}" boot-select >/dev/null
  "${backend}" boot-select >/dev/null
  [[ "$("${backend}" get-left A)" == "0" ]] || fail "${backend}: three boots did not exhaust a 3-attempt budget"
  "${backend}" mark-good A
  [[ "$("${backend}" get-left A)" == "3" ]] \
    || fail "${backend}: mark-good did not restore the full budget from 0"
  [[ "$("${backend}" get-state A)" == "good" ]] \
    || fail "${backend}: a re-marked slot is not good again"
done
ok "counters: 3->2->1->0 exhausts the budget and mark-good restores it from zero"

# An out-of-budget counter is stale/corrupt state. The RK backend's CRC-guarded
# reader must refuse it rather than honouring it or fabricating defaults. The
# records carry a valid CRC, so only field validation can refuse them.
reset_backends
boot_record_state "${WORK}/rk/boot_state" 'A B' 99 3
if rk get-left A >"${WORK}/stale.out" 2>&1; then
  fail "an above-budget counter was honoured instead of refused"
fi
grep -qi 'corrupt\|budget' "${WORK}/stale.out" || fail "stale budget was not named"
boot_record_state "${WORK}/rk/boot_state" 'A A' 3 3
if rk get-order >"${WORK}/duplicate.out" 2>&1; then
  fail "a duplicated slot in BOOT_ORDER was honoured instead of refused"
fi
grep -qi 'corrupt\|duplicate' "${WORK}/duplicate.out" || fail "duplicate state was not named"
boot_record_state "${WORK}/rk/boot_state" 'A B' x 3
if rk get-left A >"${WORK}/nonnumeric.out" 2>&1; then
  fail "a non-numeric counter was honoured instead of refused"
fi
grep -qi 'corrupt\|invalid' "${WORK}/nonnumeric.out" || fail "non-numeric state was not named"
ok "counters: an above-budget, duplicated or non-numeric state is refused loudly"

# The version-3 record is the only authority. Each of these is CRC-valid U-Boot
# output in both copies, refused for its content; a refused record is never rewritten.
# boot-record-pair.test.sh covers one bad copy beside a good one.
rk_record() { boot_record "${WORK}/rk/boot_state.1" "$@" && cp "${WORK}/rk/boot_state.1" "${WORK}/rk/boot_state.2"; }
refuse_record() {
  local label="$1" pattern="$2" before
  before="$(cat "${WORK}/rk/"boot_state.[12] | sha256sum)"
  for verb in get-order get-state set-state mark-good set-primary boot-select; do
    case "${verb}" in
      get-order|boot-select) args=() ;;
      set-state) args=(B bad) ;;
      *) args=(A) ;;
    esac
    if rk "${verb}" "${args[@]}" >"${WORK}/record.out" 2>&1; then fail "${label}: ${verb} accepted it"; fi
    grep -q "${pattern}" "${WORK}/record.out" || fail "${label}: ${verb} said $(cat "${WORK}/record.out")"
  done
  [[ "$(cat "${WORK}/rk/"boot_state.[12] | sha256sum)" == "${before}" ]] || fail "${label}: a refused record was rewritten"
}
v3=(BOOT_STATE_VERSION=3 BOOT_GENERATION=1 BOOT_A_OK=1 BOOT_B_OK=1)
rk_record BOOT_STATE_VERSION=2 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refuse_record "version-2 record" 'not a version-3 record'
rk_record BOOT_STATE_VERSION=4 "${v3[@]:1}" 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refuse_record "wrong version" 'not a version-3 record'
rk_record "${v3[@]:1}" 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refuse_record "missing version" 'not a version-3 record'
rk_record "${v3[@]}" BOOT_A_LEFT=3 BOOT_B_LEFT=3
refuse_record "missing order" 'invalid state fields'
rk_record BOOT_STATE_VERSION=3 BOOT_A_OK=1 BOOT_B_OK=1 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refuse_record "missing generation" 'invalid state fields'
rk_record BOOT_STATE_VERSION=3 BOOT_GENERATION=1 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refuse_record "missing proven bits" 'invalid state fields'
rk_record "${v3[@]}" 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3 bootcmd=reset
refuse_record "foreign variable" 'unexpected variable'
rk init >/dev/null
printf 'X' | dd of="${WORK}/rk/boot_state.1" bs=1 seek=4000 conv=notrunc status=none
python3 -I - "${WORK}/rk/boot_state.1" <<'PY'
import struct, sys, zlib
path = sys.argv[1]
block = open(path, "rb").read()
open(path, "wb").write(struct.pack("<I", zlib.crc32(block[4:])) + block[4:])
PY
cp "${WORK}/rk/boot_state.1" "${WORK}/rk/boot_state.2"
refuse_record "data after the entries" 'noncanonical data or padding'
rk init >/dev/null
truncate -s 4095 "${WORK}/rk/"boot_state.[12]
refuse_record "short record" 'truncated or not a version-3 record'
printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=3\nBOOT_B_LEFT=3\nBOOT_CRC=%s\n' \
  "$(printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=3\nBOOT_B_LEFT=3\n' | cksum | cut -d' ' -f1)" | tee "${WORK}/rk/boot_state.1" >"${WORK}/rk/boot_state.2"
refuse_record "legacy text record with a valid BOOT_CRC" 'truncated or not a version-3 record'
ok "record: wrong/missing version, foreign variables, trailing data, short and legacy records refuse every verb"

# Every write is read back: a medium that keeps different bytes fails the command.
reset_backends
rk init >/dev/null
mkdir -p "${WORK}/flaky-dd"
cat >"${WORK}/flaky-dd/dd" <<'EOF'
#!/bin/bash
/usr/bin/dd "$@" && printf X | /usr/bin/dd of="${1#of=}" bs=1 seek=8 conv=notrunc status=none
EOF
chmod +x "${WORK}/flaky-dd/dd"
if PATH="${WORK}/flaky-dd:${PATH}" rk set-state B bad >"${WORK}/flaky.out" 2>&1; then
  fail "a write that read back damaged reported success"
fi
grep -q 'did not read back as written' "${WORK}/flaky.out" || fail "damaged write-back not named: $(cat "${WORK}/flaky.out")"
[[ "$(rk get-order)" == 'A B' ]] || fail "a failed write changed the record in use"
ok "record: a write that does not read back exactly fails the mutation"

# A readable state file is authoritative even when its contents are damaged. A
# non-root reader must not turn an unreadable, truncated, or bad-CRC file into a
# plausible full-budget answer.
assert_rk_refuses_unreadable_state() {
  local state_dir="${WORK}/rk-unreadable"
  local state_file="${state_dir}/boot_state"
  mkdir -p "${state_dir}"
  boot_record_state "${state_file}" 'A B' 3 3
  chmod 755 "${state_dir}"
  chmod 644 "${state_file}".[12]
  run_unprivileged "${WORK}/rk-readable.out" env CERALIVE_BOOT_STATE_FILE="${state_file}" \
      CERALIVE_BOOT_ATTEMPTS=3 bash "${NONROOT_RK_HELPER}" dump \
    || fail "RK readable control could not run: $(cat "${WORK}/rk-readable.out")"
  grep -qx 'BOOT_ORDER=A B' "${WORK}/rk-readable.out" || fail "RK readable control did not read state"
  chmod 000 "${state_file}".[12]
  assert_unreadable_to_runner "${state_file}.1"
  if run_unprivileged "${WORK}/unreadable.out" env CERALIVE_BOOT_STATE_FILE="${state_file}" \
      CERALIVE_BOOT_ATTEMPTS=3 bash "${NONROOT_RK_HELPER}" dump; then
    fail "RK dump accepted a mode-000 state file as defaults"
  fi
  grep -Fxq "ceralive-boot-state: no usable boot state: ${state_file}.1 is unreadable; ${state_file}.2 is unreadable" "${WORK}/unreadable.out" \
    || fail "unreadable RK state was not named: $(cat "${WORK}/unreadable.out")"
}

assert_rk_refuses_corrupt_state() {
  local state_dir="${WORK}/rk-corrupt"
  local state_file="${state_dir}/boot_state"
  mkdir -p "${state_dir}"
  chmod 755 "${state_dir}"
  printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=3\n' | tee "${state_file}.1" >"${state_file}.2"
  chmod 644 "${state_file}".[12]
  if run_unprivileged "${WORK}/truncated.out" env CERALIVE_BOOT_STATE_FILE="${state_file}" \
      CERALIVE_BOOT_ATTEMPTS=3 bash "${NONROOT_RK_HELPER}" dump; then
    fail "RK dump accepted a truncated state file as defaults"
  fi
  grep -qi 'corrupt\|truncat\|invalid' "${WORK}/truncated.out" \
    || fail "truncated RK state was not named: $(cat "${WORK}/truncated.out")"

  boot_record_state "${state_file}" 'A B' 3 3
  printf 'B' | dd of="${state_file}.1" bs=1 seek=0 conv=notrunc status=none
  cp "${state_file}.1" "${state_file}.2"
  if run_unprivileged "${WORK}/bad-crc.out" env CERALIVE_BOOT_STATE_FILE="${state_file}" \
      CERALIVE_BOOT_ATTEMPTS=3 bash "${NONROOT_RK_HELPER}" dump; then
    fail "RK dump accepted a bad-CRC state file as defaults"
  fi
  grep -qi 'crc\|corrupt\|invalid' "${WORK}/bad-crc.out" \
    || fail "bad-CRC RK state was not named: $(cat "${WORK}/bad-crc.out")"
}

# RK3588 has no defaults: boot.scr will not boot without a record, so no verb may
# invent one. x86's grubenv keeps its absent-file default.
reset_backends
rm -f "${WORK}/rk/"boot_state.[12]
if rk get-order >"${WORK}/absent.out" 2>&1; then fail "an absent RK state file was answered with defaults"; fi
grep -q 'is missing' "${WORK}/absent.out" || fail "absent RK state was not named: $(cat "${WORK}/absent.out")"
if rk set-state B bad >/dev/null 2>&1 || [[ -e "${WORK}/rk/boot_state.1" || -e "${WORK}/rk/boot_state.2" ]]; then
  fail "a mutation created a record from defaults"
fi
[[ "$(x86 get-order)" == "A B" ]] || fail "an absent x86 grubenv did not use the fresh-device defaults"
ok "defaults: an absent RK record refuses every verb; x86 keeps its absent-file default"

assert_rk_refuses_unreadable_state
assert_rk_refuses_corrupt_state
ok "corruption: unreadable and truncated state are refused instead of fabricated"

x86 init >/dev/null
x86_state="${WORK}/x86/grubenv"
chmod 755 "${WORK}/x86"
chmod 644 "${x86_state}"
run_unprivileged "${WORK}/x86-readable.out" env CERALIVE_GRUBENV="${x86_state}" \
    CERALIVE_BOOT_ATTEMPTS=3 GRUB_EDITENV=/nonexistent-grub-editenv \
    bash "${NONROOT_X86_HELPER}" dump \
  || fail "x86 readable control could not run: $(cat "${WORK}/x86-readable.out")"
grep -qx 'BOOT_ORDER=A B' "${WORK}/x86-readable.out" || fail "x86 readable control did not read state"
chmod 000 "${x86_state}"
assert_unreadable_to_runner "${x86_state}"
if run_unprivileged "${WORK}/x86-unreadable.out" env CERALIVE_GRUBENV="${x86_state}" \
    CERALIVE_BOOT_ATTEMPTS=3 GRUB_EDITENV=/nonexistent-grub-editenv bash "${NONROOT_X86_HELPER}" dump; then
  fail "x86 dump accepted an unreadable grubenv as defaults"
fi
grep -Fxq "x86-boot-state: grubenv ${x86_state} is unreadable" "${WORK}/x86-unreadable.out" \
  || fail "unreadable x86 grubenv was not named"
chmod 755 "${WORK}/x86"
chmod 644 "${x86_state}"
printf 'x' >"${x86_state}"
if x86 dump >"${WORK}/x86-truncated.out" 2>&1; then
  fail "x86 dump accepted a truncated grubenv as defaults"
fi
grep -qi 'truncated\|invalid size' "${WORK}/x86-truncated.out" \
  || fail "truncated x86 grubenv was not named"
ok "corruption: x86 unreadable and truncated grubenv are refused"

# ---------------------------------------------------------------------------
# Staging — the core must land in BOTH images beside its adapter
# ---------------------------------------------------------------------------
rkroot="${WORK}/rkroot"
env ROOT="${rkroot}" SERIAL_CONSOLE=ttyS2:1500000 DTB_NAME=rk3588-rock-5b-plus.dtb \
  BOARD_ID=rock-5b-plus COMPATIBLE_STRING=ceralive-rock-5b-plus SINGLE_SLOT_FALLBACK=false \
  bash "${PLATFORM_DIR}/boot/install-boot.sh" rootfs >/dev/null 2>&1 \
  || fail "install-boot.sh rootfs failed"
[[ -f "${rkroot}/usr/lib/ceralive/boot-state-core.sh" ]] \
  || fail "the RK3588 rootfs does not carry the shared boot-state core"
[[ -x "${rkroot}/usr/bin/ceralive-boot-state" ]] \
  || fail "the RK3588 rootfs does not carry the state helper"

x86root="${WORK}/x86root"
env ROOT="${x86root}" SERIAL_CONSOLE=ttyS0:115200 FAMILY=x86_64 \
  COMPATIBLE_STRING=ceralive-x86-minipc SINGLE_SLOT_FALLBACK=false \
  bash "${PLATFORM_DIR}/x86/install-x86-boot.sh" rootfs >/dev/null 2>&1 \
  || fail "install-x86-boot.sh rootfs failed"
[[ -f "${x86root}/usr/lib/ceralive/boot-state-core.sh" ]] \
  || fail "the x86 rootfs does not carry the shared boot-state core"
[[ -x "${x86root}/usr/bin/ceralive-boot-state" ]] \
  || fail "the x86 rootfs does not carry the state helper"

cmp -s "${rkroot}/usr/lib/ceralive/boot-state-core.sh" \
       "${x86root}/usr/lib/ceralive/boot-state-core.sh" \
  || fail "the two images staged DIFFERENT boot-state cores"
cmp -s "${CORE}" "${rkroot}/usr/lib/ceralive/boot-state-core.sh" \
  || fail "the staged core is not the repo's core"
ok "staging: both images carry the identical shared core beside their adapter"

# The installed helper must work from its DEVICE layout, resolving the core from
# /usr/lib/ceralive rather than from a repo-relative sibling path.
staged_state="${WORK}/staged-state"
CERALIVE_BOOT_STATE_FILE="${staged_state}" CERALIVE_BOOT_ATTEMPTS=3 \
  CERALIVE_BOOT_STATE_CORE="${rkroot}/usr/lib/ceralive/boot-state-core.sh" \
  bash "${rkroot}/usr/bin/ceralive-boot-state" init >/dev/null \
  || fail "the staged RK3588 helper could not run against its staged core"
[[ "$(CERALIVE_BOOT_STATE_FILE="${staged_state}" CERALIVE_BOOT_ATTEMPTS=3 \
      CERALIVE_BOOT_STATE_CORE="${rkroot}/usr/lib/ceralive/boot-state-core.sh" \
      bash "${rkroot}/usr/bin/ceralive-boot-state" get-order)" == "A B" ]] \
  || fail "the staged RK3588 helper did not seed a fresh A/B order"
ok "staging: the installed helper runs against the installed core"

mkdir -p "${WORK}/split"
cat >"${WORK}/split/tail" <<'PY'
#!/usr/bin/python3
import os, select, sys
if sys.argv[1:] != ["-c", "8"]:
    os.execv("/usr/bin/tail", sys.argv)
trailer = sys.stdin.buffer.read()[-8:]
os.write(1, trailer[:4])
poll = select.poll()
poll.register(1, select.POLLERR)
poll.poll(100)
os.write(1, trailer[4:])
PY
chmod +x "${WORK}/split/tail"
for op in init get-order; do
  PATH="${WORK}/split:$PATH" CERALIVE_BOOT_STATE_FILE="${WORK}/split-state" \
    bash "${RK_HELPER}" "$op" || fail "split trailer: $op"
done
boot_record_same "${WORK}/split-state" "$staged_state" || fail "split trailer changed the record"
mkimage -A arm64 -O linux -T script -C none -n 'Selector fixture' \
  -d "${PLATFORM_DIR}/boot/boot.scr.cmd" "${WORK}/split.scr" >/dev/null || fail "compile split trailer fixture"
PATH="${WORK}/split:$PATH" bash "${PLATFORM_DIR}/boot/boot-script-abi.sh" "${WORK}/split.scr" \
  || fail "split trailer: boot script"
ok "split trailer: same bytes on write and read"

# A helper that cannot find its core must say so and exit non-zero — never run on
# a half-defined state machine.
if CERALIVE_BOOT_STATE_CORE="${WORK}/no-such-core.sh" \
   bash "${RK_HELPER}" get-order >"${WORK}/nocore.out" 2>&1; then
  fail "the helper ran with no shared core available"
fi
grep -q 'boot-state core not found' "${WORK}/nocore.out" \
  || fail "a missing core was not reported: $(cat "${WORK}/nocore.out")"
ok "staging: a missing core is a loud, non-zero refusal"

printf '\nboot-state-core: %d checks passed\n' "${PASS}"
