# shellcheck shell=bash
# Runs the real mkosi/platform/boot/boot.scr.cmd against a directory that stands
# in for the FAT boot partition. Only U-Boot command boundaries are stubbed; the
# record bytes are real and env -c follows tests/lib/uboot-env-c.py.
#
#   boot_record <file> KEY=VALUE...        write a record as `env export -c -s 0x1000`
#   boot_record_state <base> ORDER A B [OK] [GEN]
#       both version-3 copies, <base>.1 and <base>.2. OK is the proven bits of A and B
#       (default 11), GEN the generation (default 1)
#   boot_record_copy <base> <base>, boot_record_same <base> <base>   both copies
#   boot_scr_run <fat-dir> <result>        one power-on; <result> holds
#       slot|root|part|order|a_left|b_left at booti, RESET, ABORTED (script exit:
#       the bootflow scan moves on) or SERROR (wild write). <result>.writes lists
#       every fatwrite, <result>.unchecked any unchecked record operation,
#       and <result>.log the script output.
#   boot_scr_codec                         start one record codec for every later
#       boot_scr_run of this shell; without it each run starts its own
#   boot_scr_boots <fat-dir> <count>       power-ons without a mark-good: prints the
#       booted slot per power-on, or the terminal result, on a scratch copy
#
# Fault knobs: CERA_FATWRITE=fail (error), lost (success, medium unchanged), torn
# (success, old CRC bytes over new data) for both copies, or CERA_FATWRITE_1 and
# CERA_FATWRITE_2 for one; CERA_ABSENT_PATHS, CERA_BOOTI_FAILS,
# CERA_DEFAULT_LOADADDR (empty = the Orange Pi's missing default `loadaddr`).
# KEY=VALUE lines in <fat-dir>/faults set the same knobs for that power-on.

BOOT_SCR_SIM_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOOT_SCR_SIM_SCRIPT="${BOOT_SCR_SIM_SCRIPT:-${BOOT_SCR_SIM_LIB}/../../mkosi/platform/boot/boot.scr.cmd}"

boot_record() { local out="$1"; shift; python3 -I "${BOOT_SCR_SIM_LIB}/uboot-env-c.py" export 1000 "${out}" "$@"; }
boot_record_state() {
  local ok="${5:-11}"
  boot_record "$1.1" BOOT_STATE_VERSION=3 "BOOT_GENERATION=${6:-1}" "BOOT_ORDER=$2" \
    "BOOT_A_LEFT=$3" "BOOT_B_LEFT=$4" "BOOT_A_OK=${ok:0:1}" "BOOT_B_OK=${ok:1:1}" && cp -- "$1.1" "$1.2"
}
boot_record_copy() { /usr/bin/cp -- "$1.1" "$2.1" && /usr/bin/cp -- "$1.2" "$2.2"; }
boot_record_same() { cmp -s -- "$1.1" "$2.1" && cmp -s -- "$1.2" "$2.2"; }
boot_scr_compile() { mkimage -A arm64 -O linux -T script -C none -n 'Selector fixture' -d "$1" "$2" >/dev/null; }

# A subshell cannot use a coproc's descriptors, but it does inherit copies of them.
boot_scr_codec() {
  local from to
  coproc CODEC { exec python3 -I "${BOOT_SCR_SIM_LIB}/uboot-env-c.py" serve 2>/dev/null; }
  exec {from}<&"${CODEC[0]}" {to}>&"${CODEC[1]}"
  BOOT_SCR_CODEC=("${from}" "${to}")
}

# shellcheck disable=SC1090,SC2034,SC2154
boot_scr_run() (
  fat="$1" result="$2"
  mem="$(mktemp -d)"
  trap 'rm -rf -- "${mem}"' EXIT
  rm -f -- "${result}" "${result}.writes" "${result}.loads" "${result}.imports" \
    "${result}.foreign" "${result}.unchecked"
  declare -A loaded_file=()
  local CERA_FATWRITE_1="${CERA_FATWRITE_1:-}" CERA_FATWRITE_2="${CERA_FATWRITE_2:-}"
  if [[ -f "${fat}/faults" ]]; then source "${fat}/faults"; fi
  : >"${result}.log"
  # One codec process per power-on, or the caller's: a start checks and writes both copies.
  if [[ -z "${BOOT_SCR_CODEC[*]:-}" ]]; then
    coproc CODEC { exec python3 -I "${BOOT_SCR_SIM_LIB}/uboot-env-c.py" serve 2>>"${result}.log"; }
    BOOT_SCR_CODEC=("${CODEC[@]}")
  fi
  codec() {
    local IFS=$'\x1f' line
    printf '%s\n' "$*" >&"${BOOT_SCR_CODEC[1]}"
    codec_out=()
    while IFS= read -r -u "${BOOT_SCR_CODEC[0]}" line; do
      [[ "${line}" != $'\x1e'* ]] || return "${line#?}"
      codec_out+=("${line}")
    done
    return 1
  }
  devtype=mmc devnum=0 kernel_addr_r=0x2000 fdt_addr_r=0x3000 ramdisk_addr_r=0x4000 filesize=0
  # The board DEFAULT environment differs: the Orange Pi 5 Plus has no `loadaddr`.
  [[ -z "${CERA_DEFAULT_LOADADDR-0x1000}" ]] || loadaddr="${CERA_DEFAULT_LOADADDR-0x1000}"
  setenv() { local name="$1"; shift; if (($#)); then printf -v "${name}" '%s' "$*"; else unset "${name}"; fi; }
  run() { local name; for name in "$@"; do eval "${!name}"; done; }
  cmp.b() { cmp -s -n "$((16#${3#0x}))" "${mem}/$1" "${mem}/$2"; }
  # An address word that expands to nothing shifts the argument list and the SoC
  # faults on the wild write: terminal, never a silent skip.
  serror() { printf 'SERROR\n' >"${result}"; builtin exit 0; }
  require_addr() { [[ "$1" == 0x* ]] || serror; }
  # `load` with a vanished address just fails its argument parse.
  load() {
    [[ "$3" == 0x* && -f "${fat}/$4" ]] || return 1
    cp -- "${fat}/$4" "${mem}/$3"
    loaded_file["$3"]="${4##*/}"
    printf -v filesize '%x' "$(stat -c '%s' "${fat}/$4")"
  }
  fatload() { load "$@"; }
  env() {
    local mode="$2" addr size name line
    local -a codec_out=()
    local -a pairs=()
    case "$1/${mode}" in
      import/-t|import/-b)
        require_addr "$3"
        if [[ "${loaded_file[$3]:-}" == boot_state.* ]]; then
          printf 'env import %s from %s\n' "${mode}" "${loaded_file[$3]}" >>"${result}.unchecked"
        fi
        [[ "${mode}" == -t ]] || return 1
        while IFS='=' read -r name line; do [[ -z "${name}" ]] || printf -v "${name}" '%s' "${line}"; done <"${mem}/$3" ;;
      import/-c)
        require_addr "$3"
        addr="$3" size="$4"; shift 4
        printf '%s %s\n' "${addr}" "${size}" >>"${result}.imports"
        codec import "${mem}/${addr}" "${size}" "$@" || return 1
        for line in "${codec_out[@]}"; do
          case "${line}" in "") ;; -*) unset "${line#-}" ;; *) printf -v "${line%%=*}" '%s' "${line#*=}" ;; esac
        done
        printf '%s\n' "${cera_transient_bootargs:-}" >>"${result}.foreign" ;;
      export/-t|export/-b)
        # The automatic selector exports only the boot record. In particular,
        # exporting the entire environment must not bypass the witness.
        printf 'unchecked env export %s\n' "${mode}" >>"${result}.unchecked"
        return 1 ;;
      export/-c)
        [[ "$3" == -s ]] || return 1
        require_addr "$5"
        size="$4" addr="$5"; shift 5
        unset 'loaded_file[$addr]'
        for name in "$@"; do [[ -z "${!name+set}" ]] || pairs+=("${name}=${!name}"); done
        codec export "${size#0x}" "${mem}/${addr}" "${pairs[@]}" || return 1
        # do_env_export sets ${filesize} to the whole env block, never to -s.
        filesize=1f000 ;;
      *) return 1 ;;
    esac
  }
  fatwrite() {
    require_addr "$3"
    local bytes=$((16#${5#0x})) fault="${CERA_FATWRITE:-}"
    printf '%s %s\n' "$4" "$5" >>"${result}.writes"
    case "$4" in
      boot_state.1) fault="${fault:-${CERA_FATWRITE_1}}" ;;
      boot_state.2) fault="${fault:-${CERA_FATWRITE_2}}" ;;
    esac
    case "${fault}" in
      fail) return 1 ;;
      lost) return 0 ;;
      # The record's meaning sits in its first sector, so a tear that matters is
      # byte-level: the old CRC half over the new data.
      torn) { head -c 2 "${fat}/$4" 2>/dev/null || printf '\0\0'; tail -c +3 "${mem}/$3" | head -c $((bytes - 2)); } >"${fat}/$4.torn"
            mv -- "${fat}/$4.torn" "${fat}/$4"; return 0 ;;
    esac
    head -c "${bytes}" "${mem}/$3" >"${fat}/$4"
  }
  # DO NOT "fix" this into working arithmetic: the board's U-Boot ships
  # `# CONFIG_CMD_SETEXPR is not set`, so the real console refuses the command.
  setexpr() { printf "Unknown command 'setexpr' - try 'help'\n" >&2; return 1; }
  ext4load() {
    printf '%s\n' "$*" >>"${result}.loads"
    [[ " ${CERA_ABSENT_PATHS:-} " != *" ${*: -1} "* ]] || return 1
    filesize=400
  }
  exit() { printf 'ABORTED\n' >"${result}"; builtin exit 0; }
  reset() { printf 'RESET\n' >"${result}"; builtin exit 0; }
  # A good `booti` never returns; CERA_BOOTI_FAILS=1 models a rejected image.
  booti() {
    printf '%s|%s|%s|%s|%s|%s\n' "${cera_slot}" "${cera_root}" "${cera_part}" "${cera_order}" "${cera_al}" "${cera_bl}" >"${result}"
    [[ -n "${CERA_BOOTI_FAILS:-}" ]] || builtin exit 0
    return 1
  }
  set +u
  source "${BOOT_SCR_SIM_SCRIPT}" >>"${result}.log" 2>&1
)

boot_scr_boots() {
  local copy count="$2" outcome
  copy="$(mktemp -d)"
  cp -a -- "$1/." "${copy}/"
  while (( count-- > 0 )); do
    boot_scr_run "${copy}" "${copy}.result"
    if [[ -s "${copy}.result.unchecked" ]]; then
      printf 'unchecked record operation: %s\n' "$(<"${copy}.result.unchecked")" >&2
      rm -rf -- "${copy}" "${copy}.result"*
      return 1
    fi
    outcome="$(<"${copy}.result")"
    printf '%s\n' "${outcome%%|*}"
    [[ "${outcome}" == *"|"* ]] || break
  done
  rm -rf -- "${copy}" "${copy}.result"*
}
