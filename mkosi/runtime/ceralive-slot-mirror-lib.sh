#!/bin/bash
# Copy/verify only. The caller owns mounts, locks, receipts and slot eligibility.

dpkg_verify_filtered() (
  local root="$1" out errors line path keep prune rc=0
  local finding='^(missing|[?](M[?.5]|[?]5)[?]{6}) +(c )?/'
  errors="$(mktemp)" || return 1
  trap 'rm -f -- "${errors}"' EXIT
  out="$(LC_ALL=C "${DPKG_BIN}" --root="${root}" --verify --verify-format=rpm 2>"${errors}")" || rc=$?
  if [[ -s "${errors}" ]]; then
    cat "${errors}" >&2
    (( rc == 0 )) || return "${rc}"
  fi
  # dpkg(1): status 1 can mean a false check, but only file findings
  # establish that verification ran. Validate before pruning any evidence.
  case "${rc}" in
    0) ;;
    1) [[ -n "${out}" ]] || return 1 ;;
    *) return "${rc}" ;;
  esac
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    if (( rc == 1 )) && [[ ! "${line}" =~ ${finding} ]]; then
      return 1
    fi
    path="${line##* }"
    keep=1
    if [[ -r "${PRUNE_PATHS_FILE}" ]]; then
      while IFS= read -r prune; do
        [[ -n "${prune}" ]] || continue
        case "${prune}" in \#*) continue ;; esac
        # shellcheck disable=SC2254 # the manifest entries are deliberately globs
        case "${path}" in ${prune}) keep=0; break ;; esac
      done <"${PRUNE_PATHS_FILE}"
    fi
    if [[ "${keep}" -eq 1 ]]; then
      printf '%s\n' "${line}" || return 1
    fi
  done <<<"${out}"
)

slot_mirror_copy_verify() {
  local rc source_verify target_verify
  set -m
  "${RSYNC_BIN}" "$@" "${SOURCE_MNT}/" "${TARGET_MNT}/" &
  WORKER_PID=$!
  set +m
  wait "${WORKER_PID}"
  rc=$?
  WORKER_PID=""
  [[ "${rc}" -eq 0 ]] || die "rsync mirror failed (rc=${rc})"
  "${SYNC_BIN}" || die "mirror sync failed"
  source_verify="$(dpkg_verify_filtered "${SOURCE_MNT}" | sort)" || die "dpkg --verify failed on source (rc=$?)"
  target_verify="$(dpkg_verify_filtered "${TARGET_MNT}" | sort)" || die "dpkg --verify failed on target (rc=$?)"
  [[ "${source_verify}" == "${target_verify}" ]] || die "dpkg --verify mismatch between source and target"
}
