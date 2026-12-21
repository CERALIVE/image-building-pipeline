#!/usr/bin/env bash
#
# ceralive-rauc-boot-adapter.sh — RAUC custom bootloader backend for CeraLive.
#
# Wired into RAUC via system.conf:
#   [system]
#   bootloader=custom
#   [handlers]
#   bootloader-custom-backend=/usr/lib/rauc/ceralive-rauc-boot-adapter
#
# WHY custom (decision D3): the pinned RK3588 loaders share no saved environment (none
# on the Orange Pi, SPI flash on the Rock), so RAUC's stock `bootloader=uboot` backend cannot persist
# BOOT_ORDER / bootcount. We keep that exact A/B+bootcount model in a checked record
# on the FAT `boot` partition instead of U-Boot env — see ceralive-boot-state.sh.
#
# RAUC CUSTOM BACKEND INTERFACE (https://rauc.readthedocs.io/ integration.html):
# RAUC invokes this script with the operation as $1 and the slot's `bootname` as the
# trailing argument. The pinned RAUC 1.15.2 calls the four state/primary
# operations AND `get-current`. That last one is the only behavioural difference
# from the bookworm 1.8 this image used to target, which read `rauc.slot=` itself  # suite-literal-ok: records the RAUC behaviour of the previously targeted suite, which is why the get-current arm looked unused
# and never invoked it — so `get-current` below was dead forward-compat code and
# is now a live code path. It needed no change, but do not delete it as unused.
# Their CeraLive mapping:
#
#   get-current                 -> read rauc.slot=A|B from the kernel command line
#       Print the bootname of the slot running now. Never infer this from primary:
#       an install changes primary while the old slot is still running.
#   get-primary                 -> ceralive-boot-state get-primary
#       Print the bootname of the slot marked primary (the one that boots next).
#   set-primary  <bootname>     -> ceralive-boot-state set-primary <bootname>
#       Mark <bootname> primary (RAUC calls this to activate a freshly-installed
#       slot). Moves it to the head of BOOT_ORDER, resets its attempt budget and
#       clears its proven bit. Refused when no proven slot would remain listed.
#   get-state    <bootname>     -> ceralive-boot-state get-state <bootname>
#       Print "good" or "bad" for <bootname>.
#   set-state    <bootname> <good|bad>
#                               -> ceralive-boot-state set-state <bootname> <...>
#       Mark <bootname> good (healthy; reset attempts, set its proven bit, and clear the
#       other slot's bit if it has no attempts left) or bad
#       (faulty; drop it from both copies of the record, or return an error). The only
#       listed slot is the exception: it stays listed with its bit, and this succeeds.
#
# `bootname` is the RAUC slot bootname from system.conf (A or B), identical to the
# slot identifiers ceralive-boot-state uses — no translation needed.
#
# This is a THIN adapter: all state logic lives in ceralive-boot-state so the
# bootloader (boot.scr), the adapter, and the offline test share ONE implementation.
# Self-contained (ships on device; no repo lib). Strict mode, no error swallowing.
#
# shellcheck shell=bash

set -euo pipefail

die() { printf 'ceralive-rauc-boot-adapter: %s\n' "$*" >&2; exit 1; }

# Direct RAUC mark-active/mark-good calls do not run a bundle's install-check.
require_v3_selector() {
  bash "${CERALIVE_BOOT_SCRIPT_ABI:-/usr/lib/ceralive/boot-script-abi.sh}" \
    "${CERALIVE_BOOT_DIR:-/boot}/boot.scr" ||
    die 'boot.scr is not a verified v3 selector; refusing to change the boot record'
}

# Locate the state helper: the installed device path first, then a sibling copy so
# the adapter is exercisable straight from the source tree by the offline test.
find_boot_state() {
  if [[ -n "${CERALIVE_BOOT_STATE_BIN:-}" && -x "${CERALIVE_BOOT_STATE_BIN}" ]]; then
    printf '%s' "${CERALIVE_BOOT_STATE_BIN}"; return 0
  fi
  if command -v ceralive-boot-state >/dev/null 2>&1; then
    command -v ceralive-boot-state; return 0
  fi
  local here; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -x "${here}/ceralive-boot-state.sh" ]]; then
    printf '%s' "${here}/ceralive-boot-state.sh"; return 0
  fi
  die "cannot find ceralive-boot-state (set CERALIVE_BOOT_STATE_BIN, or install it on PATH)"
}

get_current_slot() {
  local cmdline_file="${CERALIVE_KERNEL_CMDLINE_FILE:-/proc/cmdline}" cmdline token
  local current=""
  local -a tokens=()
  [[ -r "${cmdline_file}" ]] || die "cannot read kernel command line: ${cmdline_file}"
  cmdline="$(<"${cmdline_file}")"
  read -r -a tokens <<<"${cmdline}"
  for token in "${tokens[@]}"; do
    case "${token}" in
      rauc.slot=*)
        [[ -z "${current}" ]] || die "kernel command line has duplicate rauc.slot arguments"
        current="${token#rauc.slot=}"
        ;;
    esac
  done
  case "${current}" in
    A|B) printf '%s\n' "${current}" ;;
    "") die "kernel command line is missing rauc.slot=A|B" ;;
    *) die "invalid kernel rauc.slot '${current}' (expected A or B)" ;;
  esac
}

main() {
  local op="${1:-}"; shift || true
  local boot_state; boot_state="$(find_boot_state)"

  case "${op}" in
    get-current)
      [[ $# -eq 0 ]] || die "get-current takes no arguments"
      get_current_slot
      ;;
    get-primary)
      [[ $# -eq 0 ]] || die "get-primary takes no arguments"
      "${boot_state}" get-primary
      ;;
    set-primary)
      local slot="${1:-}"; [[ -n "${slot}" ]] || die "set-primary needs a bootname"
      require_v3_selector
      "${boot_state}" set-primary "${slot}"
      ;;
    get-state)
      local slot="${1:-}"; [[ -n "${slot}" ]] || die "get-state needs a bootname"
      "${boot_state}" get-state "${slot}"
      ;;
    set-state)
      local slot="${1:-}" state="${2:-}"
      [[ -n "${slot}" && -n "${state}" ]] || die "set-state needs: <bootname> <good|bad>"
      require_v3_selector
      "${boot_state}" set-state "${slot}" "${state}"
      ;;
    -h|--help|"")
      cat >&2 <<'EOF'
RAUC custom bootloader backend. Invoked by RAUC, not by hand:
  get-current
  get-primary
  set-primary <bootname>
  get-state   <bootname>
  set-state   <bootname> <good|bad>
EOF
      [[ -n "${op}" ]]
      ;;
    *) die "unknown RAUC backend operation '${op}'" ;;
  esac
}

main "$@"
