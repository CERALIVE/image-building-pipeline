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
# WHY THAT STORAGE (decision D3): RAUC's stock `bootloader=uboot` adapter drives
# BOOT_ORDER / bootcount via fw_setenv, and the pinned loaders share no saved
# environment: the Orange Pi 5 Plus has none (ENV_IS_NOWHERE), and the Rock 5B+ keeps
# its own in SPI flash, outside the card. The chosen approach is RAUC
# `bootloader=custom` with the boot state kept in two files on the FAT `boot` partition
# (PARTLABEL=boot, mounted /boot). The in-U-Boot selector script (`boot.scr`) and
# userspace (RAUC adapter, this script) read and write the same two files.
#
# RECORD FORMAT, version 3. Two copies, <state file>.1 and <state file>.2, each
# exactly what U-Boot writes with
#   env export -c -s 0x1000 <addr> BOOT_A_LEFT BOOT_A_OK BOOT_B_LEFT BOOT_B_OK
#       BOOT_GENERATION BOOT_ORDER BOOT_STATE_VERSION
# and reads back with `env import -c <addr> 1000 <the same names>`:
#   bytes 0..3     CRC-32 (zlib/IEEE) of bytes 4..4095, little-endian
#   bytes 4..      NUL-terminated KEY=VALUE entries, sorted by key:
#                    BOOT_A_LEFT=3  BOOT_A_OK=1  BOOT_B_LEFT=3  BOOT_B_OK=1
#                    BOOT_GENERATION=1  BOOT_ORDER=A B  BOOT_STATE_VERSION=3
#   then           NUL padding to 4096 bytes in total
# A slot is ADMITTED while it is listed in BOOT_ORDER; its *_LEFT counter only
# bounds the retries (3->2->1->0). Its *_OK bit is 1 once it passed its health check,
# is a verified copy of a slot that did, or is the factory system, and goes back to 0
# when the other slot is confirmed while it has no attempts left. Only a slot with the
# bit may be the last resort. `get-state` keeps RAUC's u-boot-adapter meaning ("good" =
# listed with attempts left), so "bad" does NOT prove a slot is excluded — writers
# prove exclusion with `get-order`.
#
# WHICH COPY SPEAKS. The higher BOOT_GENERATION. Every write here raises it, so a copy
# that comes back from the past loses; U-Boot never changes it, so at the same
# generation only the counters differ and the lower ones are newer. A copy that cannot
# be read may hold a number we have not seen, so the next write then skips one.
#
# THE RECORD IS THE ONLY AUTHORITY. There are no defaults: with no good copy (missing,
# unreadable, wrong-size, bad-CRC, wrong-version or malformed) every command except
# `init` is a hard error, so no mutation can be built on fabricated state, and
# boot.scr refuses to load any rootfs.
#
# WRITES normally overwrite the copy in use last. After a failed write, repair the
# suspect copy first even if it looks complete in cache. The file table that both
# copies depend on is rewritten only to recreate a missing copy or correct its length.
# Removing or selecting a slot succeeds only in both copies. If selection fails on
# the spare, try to restore the old record there. If the second write fails, leave
# the flushed spare alone. Even after an activation error the new slot can start
# as a normal trial at the next restart. The old slot stays listed with its attempts
# and proven bit, so a bad update still falls back. A removal that reached one copy
# stays: the slot may be half written, and must not be listed again.
# Confirming a healthy slot succeeds with one copy, so a bad copy cannot
# use up a healthy system's attempts. The CRC is the gzip trailer
# CRC-32 — the same algorithm as U-Boot's crc32() — because gzip ships everywhere this
# runs (`cksum -a crc32b` needs coreutils 9.6).
#
# BOOTLOADER ALGORITHM (the `boot-select` subcommand) is a faithful userspace twin
# of the on-device `boot.scr` selector: pick the first slot in BOOT_ORDER whose
# *_LEFT > 0, decrement that counter, persist, and emit the slot + its rootfs
# PARTLABEL. When every counter is exhausted it falls back to the first listed slot
# whose *_OK is 1 (last-resort boot). Keeping the two in lockstep lets the offline
# tests PROVE the failed-boot -> decrement -> fallback behaviour without hardware
# (MUST-DO: prove fallback via stub).
#
# This script ships ON the device (/usr/bin/ceralive-boot-state) and is also driven
# by the build-time test, so it is deliberately SELF-CONTAINED: no dependency on the
# repo's lib/common.sh (absent on device). Strict mode, no `|| true` swallowing.
#
# shellcheck shell=bash

set -euo pipefail

# State file location (without the copy number) + attempt budget are env-overridable
# (the test points them at a tmp file); NEVER hardcode a board specific here.
STATE_FILE="${CERALIVE_BOOT_STATE_FILE:-/boot/boot_state}"
# The device keeps this hint off the boot partition. Offline fixtures have their
# own state path and must not share the device's hint or each other's.
SUSPECT_FILE=/run/ceralive-boot-state.suspect
if [[ "${STATE_FILE}" != /boot/boot_state ]]; then SUSPECT_FILE="${STATE_FILE}.suspect"; fi
BOOT_ATTEMPTS="${CERALIVE_BOOT_ATTEMPTS:-3}"
# The record layout boot.scr imports; capability installers grep this exact line.
BOOT_STATE_RECORD_VERSION=3
BOOT_STATE_RECORD_SIZE=4096

BOOT_STATE_TOOL="ceralive-boot-state"
BOOT_STATE_OK_BITS=1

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
# source of truth; we read it into the BOOT_* fields, the shared core mutates them in
# memory, then we rewrite both copies and read them back.
# ---------------------------------------------------------------------------
BOOT_GENERATION=""
STATE_COPY=2       # the copy in use; init has none and writes copy 1 first
STATE_UNREADABLE=0 # 1 while the other copy cannot be read
STATE_LOADED=""    # the record in use as loaded
STATE_SUSPECT=""   # write order only, never a vote on which record to load
COPY_ERROR=""

# record_data — the 4092 data bytes: the KEY=VALUE entries in U-Boot's export order
# (sorted by key), then NUL padding.
record_data() {
  local text
  local -a entries=("BOOT_A_LEFT=${BOOT_A_LEFT}" "BOOT_A_OK=${BOOT_A_OK}" "BOOT_B_LEFT=${BOOT_B_LEFT}"
    "BOOT_B_OK=${BOOT_B_OK}" "BOOT_GENERATION=${BOOT_GENERATION}" "BOOT_ORDER=${BOOT_ORDER}"
    "BOOT_STATE_VERSION=${BOOT_STATE_RECORD_VERSION}")
  printf -v text '%s.' "${entries[@]}"
  printf '%s\0' "${entries[@]}"
  head -c "$(( BOOT_STATE_RECORD_SIZE - 4 - ${#text} ))" /dev/zero
}

# crc32_le — the zlib CRC-32 of stdin as an unsigned decimal (gzip's trailer field).
# Drain both trailer words. An early-closing head can SIGPIPE a split tail write.
crc32_le() { gzip -c -n | tail -c 8 | od -An -tu4 --endian=little | awk 'NF==2 {print $1}'; }

encode_record() {
  local crc escaped
  crc="$(record_data | crc32_le)" || return 1
  [[ "${crc}" =~ ^[0-9]+$ ]] || return 1
  printf -v escaped '\\x%02x\\x%02x\\x%02x\\x%02x' \
    $(( crc & 255 )) $(( (crc >> 8) & 255 )) $(( (crc >> 16) & 255 )) $(( (crc >> 24) & 255 ))
  printf '%b' "${escaped}"
  record_data
}

# Are the parsed fields well-formed? BOOT_ORDER a sequence of valid slots, counters
# non-negative integers within the budget, one bit per slot and a generation.
state_fields_valid() {
  case "${BOOT_ORDER}" in A|B|"A B"|"B A") ;; *) return 1 ;; esac
  [[ "${BOOT_A_LEFT}" =~ ^[0-3]$ && "${BOOT_B_LEFT}" =~ ^[0-3]$ &&
     "${BOOT_A_OK}" =~ ^[01]$ && "${BOOT_B_OK}" =~ ^[01]$ && "${BOOT_GENERATION}" =~ ^[1-9][0-9]{0,14}$ ]]
}

# read_copy <file> — decode one copy into the BOOT_* fields, or say why it is no
# record in COPY_ERROR and fail.
read_copy() {
  local file="$1" size stored actual
  BOOT_ORDER=""; BOOT_A_LEFT=""; BOOT_B_LEFT=""; BOOT_A_OK=""; BOOT_B_OK=""; BOOT_GENERATION=""
  COPY_ERROR="is missing"
  [[ -e "${file}" || -L "${file}" ]] || return 1
  COPY_ERROR="is not a regular file"
  [[ -f "${file}" ]] || return 1
  COPY_ERROR="is unreadable"
  [[ -r "${file}" ]] || return 1
  # The bytes this tool would write for these fields, checksum included, or no record.
  if read_entries "${file}" && cmp -s <(encode_record) "${file}"; then COPY_ERROR=""; return 0; fi
  # A wrong size or checksum explains any other complaint about the contents.
  size="$(stat -c '%s' "${file}")" && [[ "${size}" == "${BOOT_STATE_RECORD_SIZE}" ]] ||
    { COPY_ERROR="is truncated or not a version-${BOOT_STATE_RECORD_VERSION} record (${size} bytes)"; return 1; }
  stored="$(head -c 4 "${file}" | od -An -tu4 --endian=little | tr -d ' ')" &&
    actual="$(tail -c +5 "${file}" | crc32_le)" && [[ -n "${stored}" && "${stored}" == "${actual}" ]] ||
    COPY_ERROR="is corrupt: CRC mismatch"
  return 1
}

# read_entries <file> — the entries into the BOOT_* fields. Their checksum and padding
# are read_copy's to check; COPY_ERROR is left at that complaint.
read_entries() {
  local entry key version="" seen=" "
  while IFS= read -r -d '' entry; do
    [[ -n "${entry}" ]] || break
    COPY_ERROR="is corrupt: malformed entry"
    [[ "${entry}" == *=* ]] || return 1
    key="${entry%%=*}"
    COPY_ERROR="is corrupt: duplicate ${key}"
    [[ "${seen}" != *" ${key} "* ]] || return 1
    seen+="${key} "
    case "${key}" in
      BOOT_ORDER)         BOOT_ORDER="${entry#*=}" ;;
      BOOT_A_LEFT)        BOOT_A_LEFT="${entry#*=}" ;;
      BOOT_B_LEFT)        BOOT_B_LEFT="${entry#*=}" ;;
      BOOT_A_OK)          BOOT_A_OK="${entry#*=}" ;;
      BOOT_B_OK)          BOOT_B_OK="${entry#*=}" ;;
      BOOT_GENERATION)    BOOT_GENERATION="${entry#*=}" ;;
      BOOT_STATE_VERSION) version="${entry#*=}" ;;
      *) COPY_ERROR="is corrupt: unexpected variable"; return 1 ;;
    esac
  done < <(tail -c +5 "$1")
  COPY_ERROR="is not a version-${BOOT_STATE_RECORD_VERSION} record"
  [[ "${version}" == "${BOOT_STATE_RECORD_VERSION}" ]] || return 1
  COPY_ERROR="is corrupt: invalid state fields"
  state_fields_valid || return 1
  COPY_ERROR="is corrupt: noncanonical data or padding"
}

# copy_fields <variable> — the fields read_copy decoded, as one line.
copy_fields() {
  printf -v "$1" '%s|%s|%s|%s|%s' "${BOOT_GENERATION}" "${BOOT_ORDER}" "${BOOT_A_OK}${BOOT_B_OK}" \
    "${BOOT_A_LEFT}" "${BOOT_B_LEFT}"
}

# use_fields <line> — the reverse of copy_fields.
use_fields() {
  local ok
  IFS='|' read -r BOOT_GENERATION BOOT_ORDER ok BOOT_A_LEFT BOOT_B_LEFT <<<"$1"
  BOOT_A_OK="${ok:0:1}"; BOOT_B_OK="${ok:1:1}"
}

load_state() {
  local one="" two="" error1="" error2="" g1 o1 k1 a1 b1 g2 o2 k2 a2 b2
  if read_copy "${STATE_FILE}.1"; then copy_fields one; fi
  error1="${COPY_ERROR}"
  if read_copy "${STATE_FILE}.2"; then copy_fields two; fi
  error2="${COPY_ERROR}"
  # Bind the hint to the copy we protected. A stale hint must not redirect
  # a write after that copy was replaced or damaged.
  STATE_SUSPECT=""
  if [[ -n "${state_lock:-}" && -f "${SUSPECT_FILE}" ]]; then
    local hint
    while IFS= read -r hint; do
      if [[ -n "${two}" && "${hint}" == "1|${two}" ]]; then STATE_SUSPECT=1; fi
      if [[ -n "${one}" && "${hint}" == "2|${one}" ]]; then STATE_SUSPECT=2; fi
    done <"${SUSPECT_FILE}" || die "cannot read ${SUSPECT_FILE}"
  fi
  [[ -n "${one}${two}" ]] || die "no usable boot state: ${STATE_FILE}.1 ${error1}; ${STATE_FILE}.2 ${error2}"
  IFS='|' read -r g1 o1 k1 a1 b1 <<<"${one}"
  IFS='|' read -r g2 o2 k2 a2 b2 <<<"${two}"
  STATE_COPY=1; STATE_UNREADABLE=0
  if [[ -z "${one}" || -z "${two}" ]]; then
    STATE_UNREADABLE=1
    [[ -n "${one}" ]] || STATE_COPY=2
  elif (( g1 == g2 )); then
    [[ "${o1}|${k1}" == "${o2}|${k2}" ]] || die "${STATE_FILE}.1 and .2 disagree at generation ${g1}"
    if (( a2 < a1 || b2 < b1 )); then STATE_COPY=2; fi
  elif (( g2 > g1 )); then
    STATE_COPY=2
  fi
  STATE_LOADED="${one}"
  [[ "${STATE_COPY}" == "1" ]] || STATE_LOADED="${two}"
  use_fields "${STATE_LOADED}"
}

# write_copy <file> — overwrite in place, flush, read back.
write_copy() {
  encode_record | dd of="$1" bs="${BOOT_STATE_RECORD_SIZE}" iflag=fullblock conv=notrunc status=none &&
    { [[ "$(stat -c '%s' "$1")" == "${BOOT_STATE_RECORD_SIZE}" ]] || truncate -s "${BOOT_STATE_RECORD_SIZE}" -- "$1"; } &&
    sync -f "$1" || return 1
  # On FAT, follow filesystem writeback with a device cache flush.
  sync "$1" && cmp -s -- <(encode_record) "$1"
}

store_state() {
  local purpose="${1:-}" n good=0 need=2 spare="${STATE_SUSPECT:-$(( 3 - STATE_COPY ))}" now
  case "${purpose}" in confirm|spend) need=1 ;; esac
  if [[ "${purpose}" != "spend" ]]; then
    BOOT_GENERATION=$(( ${BOOT_GENERATION:-0} + 1 + STATE_UNREADABLE ))
  fi
  state_fields_valid || die "refusing to write invalid state to ${STATE_FILE}"
  mkdir -p "$(dirname "${STATE_FILE}")"
  # Record the destination before writing, including if this process dies.
  # Never truncate a live hint until the suspect copy has been verified.
  if [[ -n "${STATE_SUSPECT}" ]]; then
    : >>"${SUSPECT_FILE}" || die "cannot write ${SUSPECT_FILE}"
  elif [[ -n "${STATE_LOADED}" ]]; then
    printf '%s|%s\n' "${spare}" "${STATE_LOADED}" >"${SUSPECT_FILE}" || die "cannot write ${SUSPECT_FILE}"
  fi
  for n in "${spare}" "$(( 3 - spare ))"; do
    if (( n != spare )) && [[ -n "${STATE_LOADED}" ]]; then
      copy_fields now
      if (( good )); then
        printf '%s|%s\n' "${n}" "${now}" >"${SUSPECT_FILE}" || break
      else
        # The spare failed. Keep the old match if the second write is lost,
        # and add the new one now in case we stop just after it flushes.
        printf '%s|%s\n' "${spare}" "${now}" >>"${SUSPECT_FILE}" || break
      fi
    fi
    if write_copy "${STATE_FILE}.${n}"; then
      good=$(( good + 1 ))
    else
      printf '%s: %s.%s did not read back as written\n' "${BOOT_STATE_TOOL}" "${STATE_FILE}" "${n}" >&2
      # Even confirmation must not touch the protected copy if repair failed.
      [[ "${need}" == 1 && -z "${STATE_SUSPECT}" ]] || break
    fi
  done
  if (( good == 2 )); then rm -f -- "${SUSPECT_FILE}"; fi
  (( good < need )) || return 0
  if [[ "${purpose}" == "select" ]]; then
    # After the second write fails, a read can return cached bytes. The spare
    # may be the only good copy on the card. Restore only if we never touched
    # the copy in use.
    (( good == 0 )) ||
      die "only the spare was verified; the failed selection can take effect at the next start"
    n=$(( BOOT_GENERATION + 1 ))
    use_fields "${STATE_LOADED}"; BOOT_GENERATION="${n}"
    if write_copy "${STATE_FILE}.${spare}"; then
      rm -f -- "${SUSPECT_FILE}"
    else
      # Read both copies again, as the next start will, and say if the old record is not it.
      now="$(load_state 2>/dev/null && copy_fields now && printf '%s' "${now}")" || now=""
      [[ "${now#*|}" == "${STATE_LOADED#*|}" ]] ||
        die "the old record did not come back; the failed selection can take effect at the next start"
    fi
  fi
  die "cannot persist boot state: ${good} of 2 copies of ${STATE_FILE} written"
}

boot_state_dump_backend() {
  local n
  printf 'STATE_FILE=%s\n' "${STATE_FILE}"
  printf 'BOOT_GENERATION=%s\nBOOT_A_OK=%s\nBOOT_B_OK=%s\n' "${BOOT_GENERATION}" "${BOOT_A_OK}" "${BOOT_B_OK}"
  for n in 1 2; do (read_copy "${STATE_FILE}.${n}" && printf 'COPY_%s=good\n' "${n}" || printf 'COPY_%s=%s\n' "${n}" "${COPY_ERROR}"); done
}

boot_state_usage() {
  {
    printf 'Usage: ceralive-boot-state <command> [args]\n'
    boot_state_command_lines
    printf '\nState file: $CERALIVE_BOOT_STATE_FILE, copies .1 and .2 (default %s)\n' "${STATE_FILE}"
    printf 'Attempts:   $CERALIVE_BOOT_ATTEMPTS (default %s)\n' "${BOOT_ATTEMPTS}"
  } >&2
}

# Serialize the read, hint and writes even for direct calls outside RAUC.
case "${1:-}" in
  set-primary|set-state|mark-good|boot-select)
    exec {state_lock}<"$(dirname "${STATE_FILE}")"
    flock -x "${state_lock}" ;;
esac
boot_state_main "$@"
