#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOOT_SCRIPT="${HERE}/../mkosi/platform/boot/boot.scr.cmd"
# shellcheck source=lib/boot-scr-sim.sh
source "${HERE}/lib/boot-scr-sim.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

V3=(BOOT_STATE_VERSION=3 BOOT_GENERATION=1 BOOT_A_OK=1 BOOT_B_OK=1)

# fat_dir <name> [KEY=VALUE...] — a boot partition holding the board env and two
# equal copies of a record with exactly the given fields (none at all: no record).
fat_dir() {
  local dir="${TMP}/$1"; shift
  mkdir -p "${dir}"
  printf 'console=ttyS2,1500000\nfdtfile=rk3588-rock-5b-plus.dtb\n' >"${dir}/cera_board.env"
  (($# == 0)) || { boot_record "${dir}/boot_state.1" "$@" && cp "${dir}/boot_state.1" "${dir}/boot_state.2"; }
  printf '%s' "${dir}"
}

decide() {
  local dir="$1" expected="$2" name="$3" got part loads dtb
  boot_scr_run "${dir}" "${dir}.result" || true
  if [[ ! -f "${dir}.result" ]]; then
    printf 'FAIL %s: selector produced no decision\n' "${name}" >&2
    return 1
  fi
  got="$(<"${dir}.result")"
  [[ "${got}" == "${expected}" ]] || {
    printf 'FAIL %s: got %s, expected %s\n%s\n' "${name}" "${got}" "${expected}" "$(cat "${dir}.result.log")" >&2
    return 1
  }
  [[ ! -s "${dir}.result.unchecked" ]] ||
    { printf 'FAIL %s: unchecked record operation: %s\n' "${name}" "$(<"${dir}.result.unchecked")" >&2; return 1; }
  case "${expected}" in
    A\|*) part=2 ;;
    B\|*) part=3 ;;
    *) return 0 ;;
  esac
  dtb="$(awk -F= '$1 == "fdtfile" {print $2}' "${dir}/cera_board.env")"
  loads="$(printf 'mmc 0:%s %s\n' "${part}" "0x2000 /boot/Image" \
    "${part}" "0x3000 /boot/dtb/rockchip/${dtb}" "${part}" '0x4000 /boot/initrd.img')"
  [[ -f "${dir}.result.loads" && "$(<"${dir}.result.loads")" == "${loads}" ]] ||
    { printf 'FAIL %s: incorrect actual ext4load arguments\n' "${name}" >&2; return 1; }
}

# assert_case <name> <order> <A left> <B left> <expected> [proven bits of A and B]
assert_case() {
  local name="$1" order="$2" a="$3" b="$4" expected="$5" ok="${6:-11}"
  local -a fields=(BOOT_STATE_VERSION=3 BOOT_GENERATION=1 "BOOT_A_OK=${ok:0:1}" "BOOT_B_OK=${ok:1:1}")
  [[ "${order}" == __missing__ ]] || fields+=("BOOT_ORDER=${order}")
  [[ "${a}" == __missing__ ]] || fields+=("BOOT_A_LEFT=${a}")
  [[ "${b}" == __missing__ ]] || fields+=("BOOT_B_LEFT=${b}")
  decide "$(fat_dir "${name}" "${fields[@]}")" "${expected}" "${name}"
}

# refused <name> <dir> — the record is no admission authority: no rootfs is
# loaded and nothing is written back (no defaults, no repair, no backup).
refused() {
  decide "$2" ABORTED "$1" || return 1
  [[ ! -s "$2.result.writes" ]] || { printf 'FAIL %s: rewrote %s\n' "$1" "$(<"$2.result.writes")" >&2; return 1; }
  [[ ! -s "$2.result.loads" ]] || { printf 'FAIL %s: attempted a rootfs load\n' "$1" >&2; return 1; }
  grep -q 'no slot is booted' "$2.result.log" || { printf 'FAIL %s: stop not reported\n' "$1" >&2; return 1; }
}
refused_case() { local name="$1"; shift; refused "${name}" "$(fat_dir "${name}" "$@")"; }

# Malformed, partial and unknown records stop automatic selection. Before v2 each
# of these restored factory A B 3/3 and booted A, re-admitting a revoked slot.
refused_case unknown-order "${V3[@]}" BOOT_ORDER=X BOOT_A_LEFT=3 BOOT_B_LEFT=3
refused_case duplicate-order "${V3[@]}" 'BOOT_ORDER=A A' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refused_case malformed-counter "${V3[@]}" 'BOOT_ORDER=A B' BOOT_A_LEFT=nope BOOT_B_LEFT=3
refused_case out-of-budget "${V3[@]}" 'BOOT_ORDER=A B' BOOT_A_LEFT=4 BOOT_B_LEFT=3
refused_case missing-order "${V3[@]}" BOOT_A_LEFT=3 BOOT_B_LEFT=3
refused_case missing-counter "${V3[@]}" 'BOOT_ORDER=B' BOOT_B_LEFT=3
refused_case missing-version "${V3[@]:1}" 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refused_case wrong-version BOOT_STATE_VERSION=4 "${V3[@]:1}" 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refused_case version-2-record BOOT_STATE_VERSION=2 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refused missing-state "$(fat_dir missing-state)"
# A card still holding only the version-2 file is no version-3 device.
dir="$(fat_dir only-version-2-file)"
boot_record "${dir}/boot_state.txt" BOOT_STATE_VERSION=2 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3
refused only-version-2-file "${dir}"
# Every record name is deleted before the import: a field the record lacks can come
# from nowhere else, not even the board env imported just before it.
dir="$(fat_dir board-env-supplies-order "${V3[@]}" BOOT_A_LEFT=0 BOOT_B_LEFT=3)"
printf 'BOOT_ORDER=B\n' >>"${dir}/cera_board.env"
refused board-env-supplies-order "${dir}"

dir="$(fat_dir bad-crc "${V3[@]}" 'BOOT_ORDER=B' BOOT_A_LEFT=0 BOOT_B_LEFT=3)"
for n in 1 2; do printf 'A' | dd of="${dir}/boot_state.${n}" bs=1 seek=18 conv=notrunc status=none; done
refused bad-crc "${dir}"
dir="$(fat_dir short-record "${V3[@]}" 'BOOT_ORDER=B' BOOT_A_LEFT=0 BOOT_B_LEFT=3)"
truncate -s 4095 "${dir}/"boot_state.[12]
refused short-record "${dir}"
dir="$(fat_dir short-valid-crc)"
python3 -I "${HERE}/lib/uboot-env-c.py" export fff "${dir}/boot_state.1" \
  "${V3[@]}" BOOT_ORDER=B BOOT_A_LEFT=0 BOOT_B_LEFT=3
python3 -I "${HERE}/lib/uboot-env-c.py" import "${dir}/boot_state.1" fff BOOT_ORDER >/dev/null
cp "${dir}/boot_state.1" "${dir}/boot_state.2"
refused short-valid-crc "${dir}"
[[ ! -s "${dir}.result.imports" ]] || { printf 'FAIL short-valid-crc: attempted import at the wrong length\n' >&2; exit 1; }
dir="$(fat_dir legacy-text)"
printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=3\nBOOT_B_LEFT=3\n' | tee "${dir}/boot_state.1" >"${dir}/boot_state.2"
refused legacy-text "${dir}"
# An older authentic record can lie beside damaged copies; the selector never
# promotes anything but boot_state.1 and boot_state.2 themselves.
dir="$(fat_dir old-backup-not-promoted)"
boot_record_state "${dir}/.boot_state" 'A B' 3 3
boot_record_state "${dir}/boot_state.prev" 'A B' 3 3
printf 'BOOT_ORDER=B\n' | tee "${dir}/boot_state.1" >"${dir}/boot_state.2"
refused old-backup-not-promoted "${dir}"

# Both readers must reject the same hand-made, checksum-valid records.
parity_fail=0
for name in foreign-variable duplicate-key tab-order padded-counter; do
  fields=('BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3 "${V3[@]}")
  case "${name}" in
    foreign-variable) fields+=('cera_transient_bootargs=extra' 'cera_slot=B') ;;
    duplicate-key) fields+=('BOOT_ORDER=B A') ;;
    tab-order) fields[0]=$'BOOT_ORDER=A\tB' ;;
    padded-counter) fields[1]=BOOT_A_LEFT=03 ;;
  esac
  dir="$(fat_dir "${name}" "${fields[@]}")"
  boot_record_copy "${dir}/boot_state" "${dir}/original"
  refused "${name}" "${dir}" || parity_fail=1
  if CERALIVE_BOOT_STATE_FILE="${dir}/original" \
    bash "${HERE}/../mkosi/platform/boot/ceralive-boot-state.sh" dump >/dev/null 2>&1; then
    printf 'FAIL %s: Linux accepted invalid record\n' "${name}" >&2
    parity_fail=1
  fi
done
(( parity_fail == 0 ))

# The allow-list import itself must ignore opaque keys and use the first
# duplicate. The selector then rejects the noncanonical original bytes.
dir="$(fat_dir opaque-duplicate)"
python3 -I - "${dir}/boot_state.1" <<'PY'
import pathlib, struct, sys, zlib
data = (b"BOOT_A_LEFT=3\0BOOT_A_OK=1\0BOOT_B_LEFT=3\0BOOT_B_OK=1\0BOOT_GENERATION=1\0"
        b"BOOT_ORDER=A B\0BOOT_ORDER=B\0BOOT_STATE_VERSION=3\0\xff=1\0").ljust(4092, b"\0")
pathlib.Path(sys.argv[1]).write_bytes(struct.pack("<I", zlib.crc32(data)) + data)
PY
[[ "$(python3 -I "${HERE}/lib/uboot-env-c.py" import "${dir}/boot_state.1" 1000 BOOT_ORDER)" == 'BOOT_ORDER=A B' ]] ||
  { printf 'FAIL opaque-duplicate: U-Boot import model did not keep first listed value\n' >&2; exit 1; }
cp "${dir}/boot_state.1" "${dir}/boot_state.2"
refused opaque-duplicate "${dir}"

assert_case valid-b-primary 'B A' 3 1 'B|rootfs_b|3|B A|3|0'

# Every step of the budget must actually move. A decrement table that only handles
# the value the other cases happen to use would pass everything above.
assert_case countdown-3-to-2 'A B' 3 3 'A|rootfs_a|2|A B|2|3'
assert_case countdown-2-to-1 'A B' 2 3 'A|rootfs_a|2|A B|1|3'
assert_case countdown-1-to-0 'A B' 1 3 'A|rootfs_a|2|A B|0|3'

# A exhausted -> the NEXT boot must choose B, and B's own budget must then move.
assert_case rollover-to-b 'A B' 0 3 'B|rootfs_b|3|A B|0|2'

# All budgets spent -> last-resort boot the first listed slot that has proven itself,
# decrementing nothing. A failed update at the head never has. With none, stop.
assert_case exhausted-last-resort 'A B' 0 0 'A|rootfs_a|2|A B|0|0'
assert_case exhausted-failed-update-first 'B A' 0 0 'A|rootfs_a|2|B A|0|0' 10
assert_case exhausted-none-proven 'A B' 0 0 ABORTED 00
# An unproven slot is still tried while it has attempts: that is what a trial is.
assert_case trial-has-attempts 'B A' 3 3 'B|rootfs_b|3|B A|3|2' 10
# Membership admits, the counter only bounds retries: an unlisted slot is never
# tried, even with attempts left and the listed one exhausted.
assert_case unlisted-never-tried 'A' 0 3 'A|rootfs_a|2|A|0|3'

# The whole B A 3/3 countdown of a failed update from one record: B three times, then A.
dir="$(fat_dir b-first-countdown BOOT_STATE_VERSION=3 BOOT_GENERATION=1 BOOT_A_OK=1 BOOT_B_OK=0 \
  'BOOT_ORDER=B A' BOOT_A_LEFT=3 BOOT_B_LEFT=3)"
# Power pulled every time, before the fallback is healthy too: A stays the last resort.
got="$(boot_scr_boots "${dir}" 8 | tr '\n' ' ')"
[[ "${got}" == 'B B B A A A A A ' ]] || { printf 'FAIL b-first-countdown: %s\n' "${got}" >&2; exit 1; }

# THE CRASH LOOP. A slot whose kernel cannot be loaded must abandon the device so
# the bootflow scan reaches the next one, NOT `booti` into unloaded DRAM.
# UNATTENDED ROLLBACK: while any attempt budget remains the failure RESETS the board so
# the next run spends the next attempt (nobody is at the console to type `reset`); once
# every budget is spent it still abandons the device, never a hot reset loop.
CERA_ABSENT_PATHS='/boot/Image' assert_case absent-kernel 'A B' 3 3 'RESET'
CERA_ABSENT_PATHS='/boot/dtb/rockchip/rk3588-rock-5b-plus.dtb' \
  assert_case absent-dtb 'A B' 3 3 'RESET'
CERA_ABSENT_PATHS='/boot/Image' assert_case absent-kernel-exhausted 'A B' 0 0 'ABORTED'
CERA_ABSENT_PATHS='/boot/dtb/rockchip/rk3588-rock-5b-plus.dtb' \
  assert_case absent-dtb-exhausted 'A B' 0 0 'ABORTED'

# A kernel that loads but is rejected by `booti` (zeroed ARM64 magic, the forced-rollback
# drill) must reset too: before this the Rock 5B+ stopped at the U-Boot prompt and the
# Orange Pi 5 Plus hung in the USB scan. Exhausted: no reset, the last-resort boot stands.
CERA_BOOTI_FAILS=1 assert_case booti-rejects-image 'A B' 3 3 'RESET'
CERA_BOOTI_FAILS=1 assert_case booti-rejects-image-last-slot-attempt 'B A' 3 1 'RESET'
CERA_BOOTI_FAILS=1 assert_case booti-rejects-image-exhausted 'A B' 0 0 'A|rootfs_a|2|A B|0|0'
# And the full cycle: a failing A drains its budget 3->2->1->0, then B is chosen.
CERA_BOOTI_FAILS=1 assert_case failing-a-cycle-1 'A B' 3 3 'RESET'
CERA_BOOTI_FAILS=1 assert_case failing-a-cycle-2 'A B' 2 3 'RESET'
CERA_BOOTI_FAILS=1 assert_case failing-a-cycle-3 'A B' 1 3 'RESET'
assert_case failing-a-then-b 'A B' 0 3 'B|rootfs_b|3|A B|0|2'

# The initrd stays OPTIONAL — the vendor path ships only initrd.img-<ver>, so a
# failed bare-name load must still boot.
CERA_ABSENT_PATHS='/boot/initrd.img' assert_case absent-initrd 'A B' 3 3 'A|rootfs_a|2|A B|2|3'

# THE SError HALT. The selector must define its OWN scratch address: `loadaddr` is
# a board default-environment variable that the Orange Pi 5 Plus does not have, and
# an empty one turns the state persist into a wild write that halts the board dead.
CERA_DEFAULT_LOADADDR='' assert_case default-env-without-loadaddr 'A B' 3 3 'A|rootfs_a|2|A B|2|3'
CERA_DEFAULT_LOADADDR='' CERA_ABSENT_PATHS='/boot/initrd.img' \
  assert_case default-env-without-loadaddr-no-initrd 'A B' 3 3 'A|rootfs_a|2|A B|2|3'

# Read-only or failing storage: neither copy reads the spent attempt back. An attempt
# that cannot be counted must not start a trial, which would then never end. A proven
# slot needs no count, so the device keeps starting it.
for fault in fail lost torn; do
  for ok in 11 10 00; do
    name="decrement-${fault}-${ok}"
    case "${ok}" in
      11) expected='B|rootfs_b|3|B A|3|2' ;;
      10) expected='A|rootfs_a|2|B A|3|2' ;;
      00) expected=ABORTED ;;
    esac
    dir="$(fat_dir "${name}" BOOT_STATE_VERSION=3 BOOT_GENERATION=1 "BOOT_A_OK=${ok:0:1}" "BOOT_B_OK=${ok:1:1}" \
      'BOOT_ORDER=B A' BOOT_A_LEFT=3 BOOT_B_LEFT=3)"
    CERA_FATWRITE="${fault}" decide "${dir}" "${expected}" "${name}"
    grep -q 'could not persist and read back' "${dir}.result.log" \
      || { printf 'FAIL %s: failed write not reported\n' "${name}" >&2; exit 1; }
  done
done
# On storage that stays read-only the same slot starts every time.
dir="${TMP}/decrement-fail-10"
for _ in 1 2 3 4 5 6 7; do CERA_FATWRITE=fail decide "${dir}" 'A|rootfs_a|2|B A|3|2' read-only-restart; done
# A slot that cannot be loaded then has no attempt to spend: no hot reset loop.
CERA_FATWRITE=fail CERA_ABSENT_PATHS='/boot/Image' decide "${dir}" ABORTED read-only-absent-kernel

# The persisted bytes are exactly the record the Linux adapter reads, and the
# adapter's own writes are what this selector imports: one format, both ways.
dir="$(fat_dir linux-interop "${V3[@]}" 'BOOT_ORDER=B A' BOOT_A_LEFT=3 BOOT_B_LEFT=2)"
decide "${dir}" 'B|rootfs_b|3|B A|3|1' linux-interop
adapter() {
  CERALIVE_BOOT_STATE_FILE="${dir}/boot_state" CERALIVE_BOOT_ATTEMPTS=3 \
    bash "${HERE}/../mkosi/platform/boot/ceralive-boot-state.sh" "$@"
}
[[ "$(adapter dump | tail -3 | tr '\n' ' ')" == 'BOOT_ORDER=B A BOOT_A_LEFT=3 BOOT_B_LEFT=1 ' ]] \
  || { printf 'FAIL linux-interop: adapter read %s\n' "$(adapter dump 2>&1)" >&2; exit 1; }
adapter set-state B bad
decide "${dir}" 'A|rootfs_a|2|A|2|0' linux-interop-revoked

# A package update breaks the confirmed slot A. Its attempts run out, B takes over and is
# confirmed, then every start of B is interrupted before it is healthy. The last resort
# must then be B, which passed last, and never the broken A.
dir="$(fat_dir broken-after-confirm "${V3[@]}" 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3)"
adapter mark-good A
for left in 2 1 0; do decide "${dir}" "A|rootfs_a|2|A B|${left}|3" broken-a-fails; done
decide "${dir}" 'B|rootfs_b|3|A B|0|2' broken-a-b-takes-over
adapter mark-good B
for left in 2 1 0; do decide "${dir}" "B|rootfs_b|3|A B|0|${left}" broken-a-b-interrupted; done
for _ in 1 2 3; do decide "${dir}" 'B|rootfs_b|3|A B|0|0' broken-a-last-resort; done
[[ "$(adapter dump | grep -E '^BOOT_[AB]_OK=' | tr '\n' ' ')" == 'BOOT_A_OK=0 BOOT_B_OK=1 ' ]] \
  || { printf 'FAIL broken-after-confirm: %s\n' "$(adapter dump 2>&1)" >&2; exit 1; }

# The rule's known limit, the mirror image: power cuts use up the attempts of a working A,
# B is confirmed, and a package update breaks B before the mirror copies it onto A. A lost
# its bit when B was confirmed, so the broken B is the last resort. Without the rule, A was.
dir="$(fat_dir broken-before-mirror "${V3[@]}" 'BOOT_ORDER=A B' BOOT_A_LEFT=3 BOOT_B_LEFT=3)"
adapter mark-good A
for left in 2 1 0; do decide "${dir}" "A|rootfs_a|2|A B|${left}|3" mirror-image-a-interrupted; done
decide "${dir}" 'B|rootfs_b|3|A B|0|2' mirror-image-b-takes-over
adapter mark-good B
for left in 2 1 0; do decide "${dir}" "B|rootfs_b|3|A B|0|${left}" mirror-image-b-fails; done
for _ in 1 2 3; do decide "${dir}" 'B|rootfs_b|3|A B|0|0' mirror-image-last-resort; done
[[ "$(adapter dump | grep -E '^BOOT_[AB]_OK=' | tr '\n' ' ')" == 'BOOT_A_OK=0 BOOT_B_OK=1 ' ]] \
  || { printf 'FAIL broken-before-mirror: %s\n' "$(adapter dump 2>&1)" >&2; exit 1; }

# Factory media: the shipped installer's seed boots the intended slot.
for slots in false true; do
  dir="${TMP}/factory-${slots}"
  SERIAL_CONSOLE=ttyS2:1500000 DTB_NAME=rk3588-rock-5b-plus.dtb BOARD_ID=rock-5b-plus \
    SINGLE_SLOT_FALLBACK="${slots}" bash "${HERE}/../mkosi/platform/boot/install-boot.sh" \
    boot-partition "${dir}" --allow-uncompiled >/dev/null 2>&1
  if [[ "${slots}" == false ]]; then expected='A|rootfs_a|2|A B|2|3'; else expected='A|rootfs_a|2|A|2|0'; fi
  decide "${dir}" "${expected}" "factory-single-slot-${slots}"
done

# Non-vacuity: the harness must be able to FAIL. If `setexpr` were reachable the
# selector would be depending on a command this board does not have.
if grep -vE '^[[:space:]]*#' "${BOOT_SCRIPT}" | grep -c 'setexpr' >/dev/null; then
  printf 'FAIL: boot.scr.cmd still references setexpr (absent from this board U-Boot)\n' >&2
  exit 1
fi

# Same shape, for the scratch address: the definition must precede every use, or the
# first use reads whatever the board happened to ship.
loadaddr_set="$(grep -vE '^[[:space:]]*#' "${BOOT_SCRIPT}" | grep -n 'setenv loadaddr ' | head -1 | cut -d: -f1)"
loadaddr_use="$(grep -vE '^[[:space:]]*#' "${BOOT_SCRIPT}" | grep -n '\${loadaddr}' | head -1 | cut -d: -f1)"
if [[ -z "${loadaddr_set}" || -z "${loadaddr_use}" || "${loadaddr_set}" -ge "${loadaddr_use}" ]]; then
  printf 'FAIL: boot.scr.cmd must setenv its own loadaddr before first use (board default env is not a contract)\n' >&2
  exit 1
fi

printf 'boot.scr record admission + bootcount + persist read-back + load guards: PASS\n'
