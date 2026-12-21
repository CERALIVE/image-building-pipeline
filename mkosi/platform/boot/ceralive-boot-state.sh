#!/usr/bin/env bash
#
# ceralive-boot-state.sh — RK3588 A/B boot-state helper: the PERSISTENCE ADAPTER
# over the shared slot-state core (RAUC custom backend data layer +
# bootloader-algorithm reference).
#
# The slot model, the CLI, the RAUC semantics and the boot-select algorithm all
# live in ../boot-state-core.sh, byte-for-byte shared with x86. This file adds
# ONLY what U-Boot forces to be different: a checksum-protected record on the FAT
# boot partition.
#
# WHY THAT STORAGE (decision D3): the staged RK3588 vendor U-Boot is built
# ENV_IS_NOWHERE — `fw_setenv` does not persist, so
# RAUC's stock `bootloader=uboot` adapter (which drives BOOT_ORDER / bootcount via
# fw_setenv) CANNOT work. The chosen approach is RAUC `bootloader=custom` with the
# boot state kept in a file on the FAT `boot` partition (PARTLABEL=boot, mounted
# /boot). The same file is read and written by the in-U-Boot selector script
# (`boot.scr`) and by userspace (RAUC adapter, this script).
#
# RECORD FORMAT, version 2 (boot_state.txt keeps its name; the bytes are binary).
# It is exactly what U-Boot writes with
#   env export -c -s 0x1000 <addr> BOOT_A_LEFT BOOT_B_LEFT BOOT_ORDER BOOT_STATE_VERSION
# and reads back with `env import -c <addr> 1000 <the same four names>`:
#   bytes 0..3     CRC-32 (zlib/IEEE) of bytes 4..4095, little-endian
#   bytes 4..      NUL-terminated KEY=VALUE entries, sorted by key:
#                    BOOT_A_LEFT=3  BOOT_B_LEFT=3  BOOT_ORDER=A B  BOOT_STATE_VERSION=2
#   then           NUL padding to 4096 bytes in total
# A slot is ADMITTED while it is listed in BOOT_ORDER; its *_LEFT counter only
# bounds the retries (3->2->1->0). `get-state` keeps RAUC's u-boot-adapter
# meaning ("good" = listed with attempts left), so "bad" does NOT prove a slot is
# excluded — writers prove exclusion with `get-order`.
#
# THE RECORD IS THE ONLY AUTHORITY. There are no defaults: a missing, unreadable,
# wrong-size, bad-CRC, wrong-version or malformed record is a hard error for every
# command except `init`, so no mutation can be built on fabricated state, and
# boot.scr refuses to load any rootfs from such a record. The guarantee covers
# detectable corruption; it cannot detect a replay of an earlier authentic record.
# Writes are made durable beside the destination, replaced with a same-filesystem
# `mv -f` (cross-filesystem `mv` is copy-then-unlink, not atomic) and read back.
# The CRC is the gzip trailer CRC-32 — the same algorithm as U-Boot's crc32() —
# because gzip ships everywhere this runs (`cksum -a crc32b` needs coreutils 9.6).
#
# BOOTLOADER ALGORITHM (the `boot-select` subcommand) is a faithful userspace twin
# of the on-device `boot.scr` selector: pick the first slot in BOOT_ORDER whose
# *_LEFT > 0, decrement that counter, persist, and emit the slot + its rootfs
# PARTLABEL. When every counter is exhausted it falls back to the head of
# BOOT_ORDER (last-resort boot). Keeping the two in lockstep lets the offline test
# (test-fallback.sh) PROVE the failed-boot -> decrement -> fallback behaviour
# without hardware (MUST-DO: prove fallback via stub).
#
# This script ships ON the device (/usr/bin/ceralive-boot-state) and is also driven
# by the build-time test, so it is deliberately SELF-CONTAINED: no dependency on the
# repo's lib/common.sh (absent on device). Strict mode, no `|| true` swallowing.
#
# shellcheck shell=bash

set -euo pipefail

# State file location + attempt budget are env-overridable (the test points them at
# a tmp file); NEVER hardcode a board specific here.
STATE_FILE="${CERALIVE_BOOT_STATE_FILE:-/boot/boot_state.txt}"
BOOT_ATTEMPTS="${CERALIVE_BOOT_ATTEMPTS:-3}"
# The record layout boot.scr imports; capability installers grep this exact line.
BOOT_STATE_RECORD_VERSION=2
BOOT_STATE_RECORD_SIZE=4096

BOOT_STATE_TOOL="ceralive-boot-state"
# A `set-state bad` that would empty BOOT_ORDER keeps the slot as the sole entry:
# the U-Boot selector's last-resort branch boots BOOT_ORDER's head, and an empty
# order would leave it nothing to boot at all.
BOOT_STATE_KEEP_LAST_SLOT=1

# The shared core: beside this file in the repo tree, or at its installed device
# path. CERALIVE_BOOT_STATE_CORE overrides both for a staged/test layout.
BOOT_STATE_CORE="${CERALIVE_BOOT_STATE_CORE:-}"
if [[ -z "${BOOT_STATE_CORE}" ]]; then
  _bs_here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  for _bs_candidate in "${_bs_here}/../boot-state-core.sh" \
                       /usr/lib/ceralive/boot-state-core.sh; do
    if [[ -r "${_bs_candidate}" ]]; then BOOT_STATE_CORE="${_bs_candidate}"; break; fi
  done
fi
[[ -r "${BOOT_STATE_CORE}" ]] \
  || { printf 'ceralive-boot-state: shared boot-state core not found (set CERALIVE_BOOT_STATE_CORE)\n' >&2; exit 1; }
# shellcheck source=../boot-state-core.sh
source "${BOOT_STATE_CORE}"

# ---------------------------------------------------------------------------
# PERSISTENCE — the only thing that is RK3588-specific. The record is the single
# source of truth; we read it into BOOT_ORDER / BOOT_A_LEFT / BOOT_B_LEFT, the
# shared core mutates them in memory, then we rewrite it atomically and read it
# back.
# ---------------------------------------------------------------------------

# record_entries — the KEY=VALUE entries in U-Boot's export order (sorted by key).
record_entries() {
  printf 'BOOT_A_LEFT=%s\0' "${BOOT_A_LEFT}"
  printf 'BOOT_B_LEFT=%s\0' "${BOOT_B_LEFT}"
  printf 'BOOT_ORDER=%s\0' "${BOOT_ORDER}"
  printf 'BOOT_STATE_VERSION=%s\0' "${BOOT_STATE_RECORD_VERSION}"
}

# record_data <entries-producer...> — the 4092 data bytes: entries, then NUL padding.
record_data() {
  local entries
  entries="$("$@" | od -An -v -tx1 | tr -d ' \n')"
  (( ${#entries} / 2 < BOOT_STATE_RECORD_SIZE - 4 )) || return 1
  "$@"
  head -c "$(( BOOT_STATE_RECORD_SIZE - 4 - ${#entries} / 2 ))" /dev/zero
}

# crc32_le — the zlib CRC-32 of stdin as an unsigned decimal (gzip's trailer field).
# Drain both trailer words. An early-closing head can SIGPIPE a split tail write.
crc32_le() { gzip -c -n | tail -c 8 | od -An -tu4 --endian=little | awk 'NF==2 {print $1}'; }

encode_record() {
  local crc escaped
  crc="$(record_data record_entries | crc32_le)" || return 1
  [[ "${crc}" =~ ^[0-9]+$ ]] || return 1
  printf -v escaped '\\x%02x\\x%02x\\x%02x\\x%02x' \
    $(( crc & 255 )) $(( (crc >> 8) & 255 )) $(( (crc >> 16) & 255 )) $(( (crc >> 24) & 255 ))
  printf '%b' "${escaped}"
  record_data record_entries
}

# Are the parsed fields well-formed? BOOT_ORDER a sequence of valid slots, counters
# non-negative integers within the budget.
state_fields_valid() {
  case "${BOOT_ORDER}" in A|B|"A B"|"B A") ;; *) return 1 ;; esac
  [[ "${BOOT_A_LEFT}" =~ ^[0-3]$ && "${BOOT_B_LEFT}" =~ ^[0-3]$ ]]
}

load_state() {
  BOOT_ORDER=""; BOOT_A_LEFT=""; BOOT_B_LEFT=""
  local size stored actual entry key version="" seen=" "
  [[ -e "${STATE_FILE}" || -L "${STATE_FILE}" ]] || die "state file ${STATE_FILE} is missing"
  [[ -f "${STATE_FILE}" ]] || die "state file ${STATE_FILE} is not a regular file"
  [[ -r "${STATE_FILE}" ]] || die "state file ${STATE_FILE} is unreadable"
  size="$(stat -c '%s' "${STATE_FILE}")" || die "cannot read state file ${STATE_FILE}"
  [[ "${size}" == "${BOOT_STATE_RECORD_SIZE}" ]] \
    || die "state file ${STATE_FILE} is truncated or not a version-${BOOT_STATE_RECORD_VERSION} record (${size} bytes)"
  stored="$(head -c 4 "${STATE_FILE}" | od -An -tu4 --endian=little | tr -d ' ')" \
    || die "cannot read state file ${STATE_FILE}"
  actual="$(tail -c +5 "${STATE_FILE}" | crc32_le)" || die "cannot read state file ${STATE_FILE}"
  [[ -n "${stored}" && "${stored}" == "${actual}" ]] || die "state file ${STATE_FILE} is corrupt: CRC mismatch"
  while IFS= read -r entry; do
    [[ -n "${entry}" ]] || break
    [[ "${entry}" == *=* ]] || die "state file ${STATE_FILE} is corrupt: malformed entry"
    key="${entry%%=*}"
    [[ "${seen}" != *" ${key} "* ]] || die "state file ${STATE_FILE} is corrupt: duplicate ${key}"
    seen+="${key} "
    case "${key}" in
      BOOT_ORDER)         BOOT_ORDER="${entry#*=}" ;;
      BOOT_A_LEFT)        BOOT_A_LEFT="${entry#*=}" ;;
      BOOT_B_LEFT)        BOOT_B_LEFT="${entry#*=}" ;;
      BOOT_STATE_VERSION) version="${entry#*=}" ;;
      *) die "state file ${STATE_FILE} is corrupt: unexpected variable" ;;
    esac
  done < <(tail -c +5 "${STATE_FILE}" | tr '\0' '\n')
  [[ "${version}" == "${BOOT_STATE_RECORD_VERSION}" ]] \
    || die "state file ${STATE_FILE} is not a version-${BOOT_STATE_RECORD_VERSION} record"
  state_fields_valid || die "state file ${STATE_FILE} is corrupt: invalid state fields"
  cmp -s <(record_data record_entries) <(tail -c +5 "${STATE_FILE}") \
    || die "state file ${STATE_FILE} is corrupt: noncanonical data or padding"
}

store_state() {
  local dir order="${BOOT_ORDER}" a_left="${BOOT_A_LEFT}" b_left="${BOOT_B_LEFT}" tmp
  state_fields_valid || die "refusing to write invalid state to ${STATE_FILE}"
  dir="$(dirname "${STATE_FILE}")"
  mkdir -p "${dir}"
  tmp="$(mktemp "${dir}/.boot_state.XXXXXX")" \
    || die "cannot create staging file beside ${STATE_FILE}"
  encode_record >"${tmp}" || { rm -f -- "${tmp}"; die "cannot encode state for ${STATE_FILE}"; }
  if ! sync -f "${tmp}" || ! mv -f -T -- "${tmp}" "${STATE_FILE}"; then
    rm -f -- "${tmp}"
    die "cannot persist state file ${STATE_FILE}"
  fi
  sync -f "${STATE_FILE}" || die "cannot flush state file ${STATE_FILE}"
  # On FAT, follow filesystem writeback with a device cache flush.
  sync "${STATE_FILE}" || die "cannot flush storage for ${STATE_FILE}"
  # A write that does not decode to exactly what was meant is a failed write.
  load_state
  [[ "${BOOT_ORDER}|${BOOT_A_LEFT}|${BOOT_B_LEFT}" == "${order}|${a_left}|${b_left}" ]] \
    || die "state file ${STATE_FILE} did not read back as written"
}

boot_state_dump_backend() { printf 'STATE_FILE=%s\n' "${STATE_FILE}"; }

boot_state_usage() {
  {
    printf 'Usage: ceralive-boot-state <command> [args]\n'
    boot_state_command_lines
    printf '\nState file: $CERALIVE_BOOT_STATE_FILE (default %s)\n' "${STATE_FILE}"
    printf 'Attempts:   $CERALIVE_BOOT_ATTEMPTS (default %s)\n' "${BOOT_ATTEMPTS}"
  } >&2
}

boot_state_main "$@"
