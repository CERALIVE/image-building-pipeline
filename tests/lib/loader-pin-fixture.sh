#!/usr/bin/env bash
# Copy the production lookup with fixture-only digests. Real SHA-256 still runs
# on synthetic bytes, and no production script accepts an alternate pin source.
fixture_loader_pins() {
  local dest="$1" rock_sha="$2" orange_sha="${3:-}"
  local fetch="${PIPELINE_DIR}/ci/fetch-rk3588-loader.sh" rock_pin orange_pin
  rock_pin="$("${fetch}" --print-sha256 rock-5b-plus)" || return
  orange_pin="$("${fetch}" --print-sha256 orange-pi-5-plus)" || return
  sed -e "s/${rock_pin}/${rock_sha}/" -e "s/${orange_pin}/${orange_sha:-${orange_pin}}/" \
    "${fetch}" >"${dest}/fetch-rk3588-loader.sh" || return
  chmod +x "${dest}/fetch-rk3588-loader.sh"
}

fixture_loader_verifier() {
  local fixture="$1" rock_sha="$2" orange_sha="${3:-}"
  mkdir -p "${fixture}/ci" || return
  cp "${PIPELINE_DIR}"/ci/{verify-and-flash-candidate,board-identity,destructive-target-guard,read-candidate-identity}.sh \
    "${fixture}/ci/" || return
  ln -s "${PIPELINE_DIR}/manifests" "${fixture}/manifests" || return
  fixture_loader_pins "${fixture}/ci" "${rock_sha}" "${orange_sha}"
}
