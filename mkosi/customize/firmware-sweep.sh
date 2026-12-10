#!/usr/bin/env bash
# Family policy supplies candidates; installed drivers authorize each deletion.

# The device stager's reader lives in a hashed kernel build input, so its bytes
# stay frozen under the released kernel version. The build sweep needs module
# identities and built-in driver metadata, so it reads those sources itself.
# shortcut: two readers, absorb this into the stager at the next kernel bump.
firmware_sweep_module_refs() (
  local root="$1"
  local moddir="${root}/usr/lib/modules"
  [[ -d "${moddir}" ]] || moddir="${root}/lib/modules"
  [[ -d "${moddir}" ]] || return 1

  # Complete traversal is a precondition: a partially read tree must never be
  # mistaken for a complete driver inventory.
  local work
  work="$(mktemp -d)" || return 1
  trap 'rm -rf -- "${work}"' EXIT
  find "${moddir}" -type f -name '*.ko*' \
    -print0 >"${work}/modules" || return 1
  find "${moddir}" -type f -name modules.builtin -print0 >"${work}/builtin-lists" || return 1
  find "${moddir}" -type f -name modules.builtin.modinfo -print0 \
    >"${work}/builtin-modinfo" || return 1

  local -a mods=() builtin_lists=() builtin_modinfo=()
  mapfile -d '' -t mods <"${work}/modules"
  mapfile -d '' -t builtin_lists <"${work}/builtin-lists"
  mapfile -d '' -t builtin_modinfo <"${work}/builtin-modinfo"

  local refs="" record="" line="" ref out ko head name key value builtin sibling path member mapped
  local -i records=0
  local -A seen=() expected=() file_names=() listed=()
  local -a paths=() names=()
  for ko in "${mods[@]}"; do
    # One unreadable module would omit a possible consumer, so it voids the proof.
    out="$(modinfo -F firmware "${ko}" 2>/dev/null)" || return 1
    while IFS= read -r ref; do
      [[ -n "${ref}" ]] || continue
      ref="${ref#"${ref%%[!/]*}"}"
      refs+="${ref}"$'\t'"${ko#"${moddir}/"}"$'\n'
    done <<<"${out}"
  done
  # modules.builtin.modinfo is the kernel's concatenated .modinfo section:
  # NUL-terminated <module>.<key>=<value> records, one trailing NUL. Values may
  # contain newlines, so records are split on NUL, never on lines.
  for builtin in "${builtin_modinfo[@]}"; do
    [[ -r "${builtin}" ]] || return 1
    while IFS= read -r -d '' record; do
      [[ -n "${record}" && "${record}" == *=* ]] || return 1
      head="${record%%=*}"
      [[ "${head}" =~ ^[A-Za-z0-9_]+(:[A-Za-z0-9_]+)*\.[A-Za-z0-9_]+$ ]] || return 1
      name="${head%%.*}"
      key="${head#*.}"
      value="${record#*=}"
      IFS=: read -r -a names <<<"${name}"
      for member in "${names[@]}"; do seen["${builtin}|${member}"]=1; done
      records+=1
      case "${key}" in
        firmware)
          # The collector emits TSV. Reject raw separators before stripping the prefix.
          case "${value}" in
            *[[:cntrl:]]*|*$'\xc2\x85'*|*$'\xe2\x80\xa8'*|*$'\xe2\x80\xa9'*) return 1 ;;
          esac
          value="${value#"${value%%[!/]*}"}"
          [[ -n "${value}" ]] || continue
          refs+="${value}"$'\t'"${name} (built-in)"$'\n'
          ;;
        file)
          # KBUILD_MODNAME joins normalized owners with ':', KBUILD_MODFILE
          # joins their raw paths with spaces, in the same order.
          [[ "${value}" != *$'\n'* ]] || return 1
          read -r -a paths <<<"${value}"
          mapped=""
          for path in "${paths[@]}"; do
            member="${path##*/}"
            member="${member//[-,]/_}"
            mapped+="${mapped:+:}${member}"
            file_names["${builtin}|${member}"]=1
            expected["${builtin}|kernel/${path}.ko"]="${builtin%.modinfo}"
          done
          [[ "${mapped}" == "${name}" ]] || return 1
          ;;
      esac
    done <"${builtin}"
    # A trailing record without its NUL is truncated metadata, not proof.
    [[ -z "${record}" ]] || return 1
  done
  # modules.builtin is derived from the same records, so a listed driver without
  # its record means the pair is truncated or mismatched.
  for builtin in "${builtin_lists[@]}"; do
    [[ -r "${builtin}" ]] || return 1
    sibling="${builtin}.modinfo"
    while IFS= read -r line || [[ -n "${line}" ]]; do
      [[ -n "${line}" ]] || continue
      listed["${sibling}|${line}"]=1
      path="${line#kernel/}"
      path="${path%.ko}"
      name="${path##*/}"
      name="${name//[-,]/_}"
      if [[ -n "${expected["${sibling}|${line}"]:-}" ]]; then
        continue
      fi
      # Name-only records cannot override a supplied full-path relation.
      [[ -n "${seen["${sibling}|${name}"]:-}" \
         && -z "${file_names["${sibling}|${name}"]:-}" ]] || return 1
    done <"${builtin}"
  done
  for path in "${!expected[@]}"; do
    [[ ! -e "${expected["${path}"]}" || -n "${listed["${path}"]:-}" ]] || return 1
  done
  # Empty is provable only from an explicit fact: installed modules, an explicit
  # modules.builtin list, or non-empty built-in metadata records. An orphan
  # empty metadata file is absence of proof, not an empty inventory.
  (( ${#mods[@]} + ${#builtin_lists[@]} + records > 0 )) || return 1
  printf '%s' "${refs}" | awk 'NF' | sort -u
)

firmware_sweep() {
  local root="${1:?firmware root is required}"
  local fw="${root}/usr/lib/firmware"
  local -a candidates=() candidate_files=() preserved_roots=()
  read -r -a candidates <<<"${FIRMWARE_SWEEP_PREFIXES:-}"
  if (( ${#candidates[@]} == 0 )); then
    log "no sweep candidates for this family"
    return 0
  fi
  read -r -a candidate_files <<<"${FIRMWARE_SWEEP_FILES:-}"
  read -r -a preserved_roots <<<"${FIRMWARE_PRESERVED_ROOTS:?firmware preserved roots are required}"

  local name preserved
  for name in "${candidates[@]}" "${candidate_files[@]}"; do
    for preserved in "${preserved_roots[@]}"; do
      if [[ "${name}" == "${preserved}" || "${name}" == "${preserved}/"* || "${preserved}" == "${name}/"* ]]; then
        log "FATAL: ${preserved} firmware is a preserved family and must never be a prune candidate"
        return 1
      fi
    done
  done

  [[ -d "${fw}" ]] || { log "no ${fw} — nothing to prune"; return 0; }
  if ! command -v modinfo >/dev/null 2>&1; then
    log "WARNING: modinfo is unavailable — cannot prove a firmware family has no consumer, so NOTHING is pruned"
    return 0
  fi
  if declare -F bluetooth_firmware_assert_candidates >/dev/null; then
    bluetooth_firmware_assert_candidates "${candidates[@]}" "${candidate_files[@]}" || return 1
  fi

  local refs
  if ! refs="$(firmware_sweep_module_refs "${root}")"; then
    log "WARNING: the installed and built-in driver inventory is incomplete or unreadable — the consumer set is unprovable, so NOTHING is pruned"
    return 0
  fi

  local matcher plan action member detail
  if [[ -n "${SRCDIR:-}" ]]; then
    matcher="${SRCDIR}/lib"
  else
    matcher="$(dirname -- "${BASH_SOURCE[0]}")/../../lib"
  fi
  if ! plan="$(python3 -IB -c '
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from firmware_closure_paths import (
    ClosureError, FIRMWARE_ROOT, FirmwareReference, directory_paths, firmware_candidate, firmware_retained_paths,
)
paths = directory_paths(Path(sys.argv[2]))
prefixes, count, preserved_count = map(int, sys.argv[3:6])
policy = {name: ix < prefixes for ix, name in enumerate(sys.argv[6:6 + count])}
preserved = sys.argv[6 + count:6 + count + preserved_count]
bluetooth = sys.argv[6 + count + preserved_count:]
try:
    rows = [line.rstrip("\n").split("\t", 1) for line in sys.stdin if line != "\n"]
    references = [(FirmwareReference(path), owner) for path, owner in rows]
except (ClosureError, ValueError) as error:
    print(f"WARNING: firmware declarations could not be matched: {error} — NOTHING is pruned", file=sys.stderr)
    sys.exit(0)
protected = firmware_retained_paths(paths, policy, (ref for ref, _ in references), bluetooth, preserved)
for name, directory in policy.items():
    matched = [(ref, owner) for ref, owner in references if ref.matches_candidate(name, directory=directory)]
    decision = firmware_candidate(paths, name, directory=directory,
                                  references=(ref for ref, _ in matched), protected=protected)
    observed = [(path, paths.literal_entry(f"{FIRMWARE_ROOT}/{path}")) for path in decision.members]
    if not any(entry is not None for _, entry in observed):
        continue
    if decision.keep:
        if matched:
            ref, owner = matched[0]
            print(f"keep\t{name}\t{owner}: {ref.path}")
        else:
            print(f"keep\t{name}\tfirmware link or Bluetooth closure")
        continue
    for path, entry in observed:
        if entry is None:
            continue
        if entry.directory and not directory:
            raise ClosureError(f"file candidate representation is a directory: {path}")
        action = "tree" if entry.directory else "file"
        print(f"{action}\t{path}\t{name}")
' "${matcher}" "${root}" "${#candidates[@]}" "$(( ${#candidates[@]} + ${#candidate_files[@]} ))" \
      "${#preserved_roots[@]}" "${candidates[@]}" "${candidate_files[@]}" \
      "${preserved_roots[@]}" "${BT_FW_OBJECTS[@]}" <<<"${refs}")"; then
    log "FATAL: could not prove firmware deletion safe — NOTHING is pruned"
    return 1
  fi

  local -A pruned=()
  local -a kept=()
  while IFS=$'\t' read -r action member detail; do
    case "${action}" in
      "") continue ;;
      keep) kept+=("${member} (referenced by an installed module: ${detail})"); continue ;;
      tree) rm -rf -- "${fw:?}/${member}" || return 1 ;;
      file) rm -f -- "${fw:?}/${member}" || return 1 ;;
      *) return 1 ;;
    esac
    pruned["${detail}"]=1
  done <<<"${plan}"
  log "firmware prune: removed ${#pruned[@]} family/families with zero installed consumers${pruned[*]+: ${!pruned[*]}}"
  for name in "${kept[@]}"; do log "firmware prune: KEPT ${name}"; done
  if declare -F bluetooth_firmware_assert_retained >/dev/null; then
    bluetooth_firmware_assert_retained "${fw}" || return 1
  fi
}
