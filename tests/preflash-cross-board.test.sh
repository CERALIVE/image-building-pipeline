#!/usr/bin/env bash
#
# preflash-cross-board.test.sh — the CROSS-BOARD REJECTION contract.
#
# `ci/verify-and-flash-candidate.sh` used to be hardcoded to rock-5b-plus, which
# means it could not tell a Rock candidate from an Orange Pi one. This suite
# proves the parameterized tool derives the board identity from the manifest
# and REFUSES a candidate built for the other board — in both
# directions, and per axis, with REAL fixtures: a genuine FAT boot partition
# carrying a real `cera_board.env` and a signed verity RAUC bundle.
#
# Hardware-free: no USB, no UART, no board, no destructive write. The tool's
# `--check-identity-only` mode is the whole subject.
#
# shellcheck shell=bash

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
# shellcheck source=tests/lib/assertions.sh
source "${HERE}/lib/assertions.sh"
# shellcheck source=tests/lib/loader-pin-fixture.sh
source "${HERE}/lib/loader-pin-fixture.sh"

assert_contains_str() {
  if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1: '$3' not in output"; fi
}
assert_file_has() {
  if [[ -f "$2" ]] && grep -qxF -- "$3" "$2"; then ok "$1"; else bad "$1: '$3' not a line of $2"; fi
}
assert_absent() {
  if [[ ! -e "$2" ]]; then ok "$1"; else bad "$1: $2 exists"; fi
}
assert_ne() {
  if [[ "$2" != "$3" ]]; then ok "$1 (rc=$3)"; else bad "$1: got the refused value '$3'"; fi
}

VERIFY="${PIPELINE_DIR}/ci/verify-and-flash-candidate.sh"
READER="${PIPELINE_DIR}/ci/read-candidate-identity.sh"

for tool in mformat mcopy mtype rauc mkfs.ext4; do
  command -v "${tool}" >/dev/null 2>&1 || {
    printf 'FAIL required tool not on PATH: %s\n' "${tool}" >&2
    exit 2
  }
done

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
mkdir -p "${TMP}/fixture/tests"
cp "${PIPELINE_DIR}/tests/generate-dev-rauc-pki.sh" "${TMP}/fixture/tests/"
"${TMP}/fixture/tests/generate-dev-rauc-pki.sh" >/dev/null || exit 2

GAP_BYTES=$((16 * 1024 * 1024))

# make_candidate <name> <board_id> <fdtfile> <compatible> — a real artifact set.
make_candidate() {
  local name="$1" board_id="$2" fdtfile="$3" compatible="$4"
  local dir="${TMP}/${name}" boot="${TMP}/${name}-boot.img"

  mkdir -p "${dir}/bundle"
  printf 'console=ttyS2,1500000\nfdtfile=%s\nboard_id=%s\n' "${fdtfile}" "${board_id}" \
    >"${dir}/cera_board.env"

  truncate -s 8M "${boot}"
  mformat -i "${boot}" ::
  mcopy -i "${boot}" "${dir}/cera_board.env" ::/cera_board.env

  truncate -s $((GAP_BYTES + 8 * 1024 * 1024)) "${dir}/candidate.raw"
  dd if="${boot}" of="${dir}/candidate.raw" bs=1M seek=16 conv=notrunc status=none

  printf '[update]\ncompatible=%s\nversion=2026.8.1\n[bundle]\nformat=verity\n[image.rootfs]\nfilename=rootfs.ext4\nadaptive=block-hash-index\n' \
    "${compatible}" >"${dir}/bundle/manifest.raucm"
  truncate -s 64M "${dir}/bundle/rootfs.ext4"
  mkfs.ext4 -q -F "${dir}/bundle/rootfs.ext4"
  rauc bundle --cert="${TMP}/fixture/.dev-keys/leaf-signing.pem" \
    --key="${TMP}/fixture/.dev-keys/leaf-signing.key" \
    --intermediate="${TMP}/fixture/.dev-keys/chain.pem" \
    --mksquashfs-args="-noD -noF" \
    "${dir}/bundle" "${dir}/candidate.raucb" >/dev/null

  printf 'rk3588-loader-%s\n' "${board_id}" >"${dir}/loader.bin"
}

check_identity() {
  local dir="$1" board="$2" out="$3" loader="${4:-$1/loader.bin}"
  "${VERIFY}" --check-identity-only \
    --board "${board}" \
    --image "${dir}/candidate.raw" \
    --bundle "${dir}/candidate.raucb" \
    --loader "${loader}" \
    --image-sha256 "$(sha256sum "${dir}/candidate.raw" | cut -d' ' -f1)" \
    --loader-sha256 "$(sha256sum "${loader}" | cut -d' ' -f1)" \
    --identity-out "${out}" 2>&1
}

echo "### 1. real fixtures are readable and self-describing"
make_candidate rock   rock-5b-plus   rk3588-rock-5b-plus.dtb     ceralive-rock-5b-plus
make_candidate orange orangepi5-plus rk3588-orangepi-5-plus.dtb  ceralive-orangepi5-plus
rock_sha="$(sha256sum "${TMP}/rock/loader.bin" | cut -d' ' -f1)"
orange_sha="$(sha256sum "${TMP}/orange/loader.bin" | cut -d' ' -f1)"
fixture_loader_verifier "${TMP}/fixture" "${rock_sha}" "${orange_sha}" || exit 2
VERIFY="${TMP}/fixture/ci/verify-and-flash-candidate.sh"
xz -T1 -1 -c "${TMP}/rock/candidate.raw" >"${TMP}/rock/candidate.raw.xz"

rock_read="$("${READER}" --image "${TMP}/rock/candidate.raw" \
  --bundle "${TMP}/rock/candidate.raucb" --loader "${TMP}/rock/loader.bin")"
assert_contains_str "the reader recovers the Rock board_id from the real FAT boot partition" \
  "${rock_read}" 'candidate_board_id=rock-5b-plus'
assert_contains_str "the reader recovers the Rock fdtfile" \
  "${rock_read}" 'candidate_fdtfile=rk3588-rock-5b-plus.dtb'
assert_contains_str "the reader recovers the Rock compatible from verity metadata" \
  "${rock_read}" 'candidate_compatible=ceralive-rock-5b-plus'

rock_xz_read="$("${READER}" --image "${TMP}/rock/candidate.raw.xz" \
  --bundle "${TMP}/rock/candidate.raucb" --loader "${TMP}/rock/loader.bin")"
assert_contains_str "the reader accepts the sealed .raw.xz transport" \
  "${rock_xz_read}" 'candidate_board_id=rock-5b-plus'
assert_contains_str "the compressed reader reports the DECOMPRESSED raw digest" \
  "${rock_xz_read}" "candidate_raw_sha256=$(sha256sum "${TMP}/rock/candidate.raw" | cut -d' ' -f1)"

real_xz="$(command -v xz)"
mkdir "${TMP}/bin"
cat >"${TMP}/bin/xz" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --robot && "${2:-}" == --list ]]; then
  printf 'totals\t1\t1\t1\t17179869185\t---\tCRC64\t0\t1\n'
  exit 0
fi
exec "${REAL_XZ}" "$@"
EOF
chmod +x "${TMP}/bin/xz"
oversized_output="$(REAL_XZ="${real_xz}" PATH="${TMP}/bin:${PATH}" "${READER}" \
  --image "${TMP}/rock/candidate.raw.xz" --bundle "${TMP}/rock/candidate.raucb" \
  --loader "${TMP}/rock/loader.bin" 2>&1)"
oversized_rc=$?
assert_ne "the reader rejects a declared decompressed size above 16 GiB" 0 "${oversized_rc}"
assert_contains_str "the oversized rejection names the decompression safety limit" \
  "${oversized_output}" 'decompressed candidate exceeds 16 GiB safety limit'

orange_read="$("${READER}" --image "${TMP}/orange/candidate.raw" \
  --bundle "${TMP}/orange/candidate.raucb" --loader "${TMP}/orange/loader.bin")"
assert_contains_str "the reader recovers the Orange Pi board_id" \
  "${orange_read}" 'candidate_board_id=orangepi5-plus'
assert_contains_str "the reader recovers the Orange Pi compatible" \
  "${orange_read}" 'candidate_compatible=ceralive-orangepi5-plus'

echo
echo "### 2. matched candidate/board pairs are ACCEPTED with a full evidence tuple"
out="$(check_identity "${TMP}/rock" rock-5b-plus "${TMP}/rock-identity.txt")"
rc=$?
assert_eq "a Rock candidate against rock-5b-plus is accepted" 0 "${rc}"
assert_file_has "the Rock evidence tuple records the board" \
  "${TMP}/rock-identity.txt" 'board=rock-5b-plus'
assert_file_has "the Rock evidence tuple records the board_id" \
  "${TMP}/rock-identity.txt" 'board_id=rock-5b-plus'
assert_file_has "the Rock evidence tuple records the compatible string" \
  "${TMP}/rock-identity.txt" 'compatible=ceralive-rock-5b-plus'
assert_file_has "the Rock evidence tuple records the DTB" \
  "${TMP}/rock-identity.txt" 'dtb_name=rk3588-rock-5b-plus.dtb'
assert_file_has "the Rock evidence tuple records the variant" \
  "${TMP}/rock-identity.txt" 'variant=default'
assert_file_has "the Rock evidence tuple records the raw artifact digest" \
  "${TMP}/rock-identity.txt" "raw_sha256=$(sha256sum "${TMP}/rock/candidate.raw" | cut -d' ' -f1)"
assert_file_has "the Rock evidence tuple records the bundle artifact digest" \
  "${TMP}/rock-identity.txt" "bundle_sha256=$(sha256sum "${TMP}/rock/candidate.raucb" | cut -d' ' -f1)"
assert_file_has "the Rock evidence tuple records the loader artifact digest" \
  "${TMP}/rock-identity.txt" "loader_sha256=$(sha256sum "${TMP}/rock/loader.bin" | cut -d' ' -f1)"
assert_file_has "an identity-only check performs no destructive write" \
  "${TMP}/rock-identity.txt" 'destructive_write=none'

out="$(check_identity "${TMP}/orange" orange-pi-5-plus "${TMP}/orange-identity.txt")"
rc=$?
assert_eq "an Orange Pi candidate against orange-pi-5-plus is accepted" 0 "${rc}"
assert_file_has "the Orange Pi evidence tuple records its own board_id" \
  "${TMP}/orange-identity.txt" 'board_id=orangepi5-plus'
assert_file_has "the Orange Pi evidence tuple records its own compatible string" \
  "${TMP}/orange-identity.txt" 'compatible=ceralive-orangepi5-plus'

echo
echo "### 3. CROSS-BOARD candidates are REJECTED, in both directions"
rm -f "${TMP}/xboard.txt"
out="$(check_identity "${TMP}/rock" orange-pi-5-plus "${TMP}/xboard.txt")"
rc=$?
assert_ne "a Rock candidate pointed at Orange Pi identity data is REJECTED" 0 "${rc}"
assert_contains_str "the rejection names the board_id axis" "${out}" \
  'cross-board candidate REJECTED: board_id expected orangepi5-plus'
assert_contains_str "the rejection names the dtb_name axis" "${out}" \
  'cross-board candidate REJECTED: dtb_name expected rk3588-orangepi-5-plus.dtb'
assert_contains_str "the rejection names the compatible axis" "${out}" \
  'cross-board candidate REJECTED: compatible expected ceralive-orangepi5-plus'
assert_absent "a rejected cross-board candidate writes no identity/evidence record" \
  "${TMP}/xboard.txt"

rm -f "${TMP}/xboard2.txt"
out="$(check_identity "${TMP}/orange" rock-5b-plus "${TMP}/xboard2.txt")"
rc=$?
assert_ne "an Orange Pi candidate pointed at Rock identity data is REJECTED" 0 "${rc}"
assert_contains_str "the reverse rejection names the Rock board_id" "${out}" \
  'cross-board candidate REJECTED: board_id expected rock-5b-plus'
assert_absent "the reverse rejection writes no identity/evidence record" \
  "${TMP}/xboard2.txt"

echo
echo "### 4. per-axis negatives: one wrong field is enough to reject"
make_candidate wrong-dtb rock-5b-plus rk3588-orangepi-5-plus.dtb ceralive-rock-5b-plus
rm -f "${TMP}/axis.txt"
out="$(check_identity "${TMP}/wrong-dtb" rock-5b-plus "${TMP}/axis.txt")"
rc=$?
assert_ne "a Rock candidate carrying the Orange Pi DTB is REJECTED" 0 "${rc}"
assert_contains_str "the DTB-only rejection names the dtb_name axis" "${out}" \
  'cross-board candidate REJECTED: dtb_name'
assert_absent "the DTB-only rejection writes no evidence record" "${TMP}/axis.txt"

make_candidate wrong-compat rock-5b-plus rk3588-rock-5b-plus.dtb ceralive-orangepi5-plus
rm -f "${TMP}/axis2.txt"
out="$(check_identity "${TMP}/wrong-compat" rock-5b-plus "${TMP}/axis2.txt")"
rc=$?
assert_ne "a Rock candidate whose bundle is Compatible with the other board is REJECTED" 0 "${rc}"
assert_contains_str "the compatible-only rejection names the compatible axis" "${out}" \
  'cross-board candidate REJECTED: compatible'

echo
echo "### 5. a swapped artifact is rejected on its digest"
rm -f "${TMP}/axis3.txt"
out="$("${VERIFY}" --check-identity-only --board rock-5b-plus \
  --image "${TMP}/rock/candidate.raw" \
  --bundle "${TMP}/rock/candidate.raucb" \
  --loader "${TMP}/orange/loader.bin" \
  --image-sha256 "$(sha256sum "${TMP}/rock/candidate.raw" | cut -d' ' -f1)" \
  --loader-sha256 "$(sha256sum "${TMP}/rock/loader.bin" | cut -d' ' -f1)" \
  --identity-out "${TMP}/axis3.txt" 2>&1)"
rc=$?
assert_ne "a loader from the other board's candidate set is REJECTED" 0 "${rc}"
assert_contains_str "the loader swap is named on the loader_sha256 axis" "${out}" \
  'cross-board candidate REJECTED: loader_sha256'

echo
echo "### 6. a matching caller digest cannot approve another board's loader"
rm -- "${TMP}/bin/xz"
cat >"${TMP}/bin/rkdeveloptool" <<'EOF'
#!/usr/bin/env bash
touch "${USB_SENTINEL}"
exit 99
EOF
chmod +x "${TMP}/bin/rkdeveloptool"
export USB_SENTINEL="${TMP}/usb-invoked"
export CERALIVE_RKDEVELOPTOOL_BIN="${TMP}/bin/rkdeveloptool"
export PATH="${TMP}/bin:${PATH}"
for spec in 'rock rock-5b-plus orange' 'orange orange-pi-5-plus rock'; do
  read -r target board other <<<"${spec}"
  evidence="${TMP}/${target}-cross-loader.txt"
  out="$(check_identity "${TMP}/${target}" "${board}" "${evidence}" "${TMP}/${other}/loader.bin")"
  rc=$?
  assert_ne "${board} rejects the other board's loader with its matching caller digest" 0 "${rc}"
  assert_contains_str "the refusal identifies ${board}'s loader pin" "${out}" \
    "RK3588 loader does not match the approved pin for ${board}"
  assert_absent "a cross-board loader for ${board} produces no evidence" "${evidence}"
done

# The optional reader may report identity, but it cannot vouch for loader bytes.
cat >"${TMP}/bin/claim-pinned-loader" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
"${REAL_READER}" "$@" | sed "s/^candidate_loader_sha256=.*/candidate_loader_sha256=${CLAIMED_LOADER_SHA}/"
EOF
chmod +x "${TMP}/bin/claim-pinned-loader"
evidence="${TMP}/reader-claim.txt"
out="$(REAL_READER="${READER}" CLAIMED_LOADER_SHA="${rock_sha}" \
  CERALIVE_CANDIDATE_IDENTITY_BIN="${TMP}/bin/claim-pinned-loader" \
  "${VERIFY}" --check-identity-only --board rock-5b-plus \
    --image "${TMP}/rock/candidate.raw" --bundle "${TMP}/rock/candidate.raucb" \
    --loader "${TMP}/orange/loader.bin" --loader-sha256 "${rock_sha}" \
    --image-sha256 "$(sha256sum "${TMP}/rock/candidate.raw" | cut -d' ' -f1)" \
    --identity-out "${evidence}" 2>&1)"
rc=$?
assert_ne "a reader reporting the approved digest cannot approve different bytes" 0 "${rc}"
assert_contains_str "the verifier reports the digest of the actual loader bytes" "${out}" \
  "expected ${rock_sha}, got ${orange_sha}"
assert_absent "the incorrect reader claim produces no evidence" "${evidence}"
assert_absent "offline loader refusals do not invoke USB transport" "${USB_SENTINEL}"

echo
echo "### 7. an unknown board is refused, never defaulted to rock-5b-plus"
rm -f "${TMP}/axis4.txt"
out="$(check_identity "${TMP}/rock" definitely-not-a-board "${TMP}/axis4.txt")"
rc=$?
assert_ne "an unknown board name is refused" 0 "${rc}"
assert_contains_str "the refusal lists the boards that do exist" "${out}" \
  "unknown board 'definitely-not-a-board'"

echo
echo "### 8. a family with no whole-media Maskrom transport is refused"
rm -f "${TMP}/axis5.txt"
out="$(check_identity "${TMP}/rock" x86-minipc "${TMP}/axis5.txt")"
rc=$?
assert_ne "x86-minipc is refused rather than silently flashed over USB" 0 "${rc}"

echo
printf 'preflash cross-board contract: %s pass, %s fail\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
