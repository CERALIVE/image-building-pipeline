#!/usr/bin/env bash
#
# stages/parity.sh — orchestrator stage [7/9]: parity vs the v2 package manifests.
#
# Sourced by lib/orchestrate.sh. See stages/resolve.sh for the dynamic-scoping
# contract every stage module relies on.
#
# shellcheck shell=bash
# shellcheck disable=SC2154

# ---------------------------------------------------------------------------
# stage_parity — [7/9]
#
# Reads from main()'s frame: board, rootfs_tree.
# ---------------------------------------------------------------------------
stage_parity() {
  # -------------------------------------------------------------------------
  # 8. Parity verification vs the v2 package manifests. The app layer now
  #    installs staged first-party .debs. Parity checks the installed packages
  #    (including the ceraui alias for ceralive-device) and fails if required
  #    packages are absent, including on an offline or development build.
  # -------------------------------------------------------------------------
  log_info "[7/9] verifying parity vs v2 package manifests"
  local manifest="${PIPELINE_DIR}/manifests/boards/${board}.yaml"
  [[ -f "${manifest}" ]] || manifest="${manifest%.yaml}.yml"
  "${PARITY_CHECK_SH}" "${rootfs_tree}" "${manifest}" \
    || die "parity check FAILED for board '${board}' — image does not match the canonical package/service/user/routing set"
}
