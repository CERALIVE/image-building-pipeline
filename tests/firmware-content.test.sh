#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${ROOT}/lib/fetch-debs.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# Given the reviewed archive identity, when parsed or compared with signed-index
# fields, then every axis must agree before the archive can be accepted.
if [[ ! -f "${ROOT}/lib/shared/firmware-content.sh" ]]; then
  printf 'FAIL: strict firmware archive content parser is not implemented\n' >&2
  exit 1
fi
source "${ROOT}/lib/shared/firmware-content.sh"
committed_pin="${ROOT}/manifests/armbian-firmware-content.json"
committed_spec="$(bsp_download_specs armbian-firmware-full)"
firmware_content_read "${committed_pin}" "${committed_spec}" >"${TMP}/committed-fields"
firmware_content_read "${committed_pin}" >"${TMP}/kernel-fields"
cmp "${TMP}/committed-fields" "${TMP}/kernel-fields"
IFS=$'\t' read -r package version arch sha bytes kib <"${TMP}/committed-fields"
printf 'Package: %s\nVersion: %s\nArchitecture: %s\nSHA256: %s\nSize: %s\nInstalled-Size: %s\nFilename: pool/full.deb\n' \
  "${package}" "${version}" "${arch}" "${sha}" "${bytes}" "${kib}" >"${TMP}/committed-index"

if bsp_assert_firmware_content "${TMP}/committed-index" armbian-firmware-full=99.3 >/dev/null 2>&1; then
  printf 'FAIL: signed-index guard accepted a different requested spec\n' >&2; exit 1
fi

for transport in _fetch_bsp_native _fetch_bsp_curl; do
  if (
    DRY_RUN=""
    run_or_plan_retry() { touch "${TMP}/unexpected-download"; return 1; }
    run_or_plan() { touch "${TMP}/unexpected-download"; return 1; }
    "${transport}" "${TMP}" armbian-firmware-full=99.3
  ) >"${TMP}/mismatch.log" 2>&1 || [[ -e "${TMP}/unexpected-download" ]]; then
    printf 'FAIL: %s accepted a conflicting spec or started downloading\n' "${transport}" >&2; exit 1
  fi
  grep -q 'firmware.*spec' "${TMP}/mismatch.log"
done

# An inconsistent selected spec must fail before sealed repository staging,
# even with an otherwise available keyring.
printf 'armbian-firmware-full=99.3\n' >"${TMP}/versions"
printf 'fixture\n' >"${TMP}/keyring"
if (
  DRY_RUN="" BSP_DEB_VERSIONS_FILE="${TMP}/versions"
  ARMBIAN_APT_KEYRING="${TMP}/keyring" CERALIVE_SEALED_INPUTS="${TMP}/sealed"
  collect_declared_bsp_pkgs() { printf 'armbian-firmware-full\n'; }
  auth_keyring_has_exact_fingerprints() { return 0; }
  sealed_repository() { touch "${TMP}/unexpected-download"; return 1; }
  fetch_bsp "${ROOT}/manifests/families/rk3588.yaml" "${TMP}"
) >"${TMP}/sealed.log" 2>&1 || [[ -e "${TMP}/unexpected-download" ]]; then
  printf 'FAIL: sealed BSP began staging with a conflicting firmware spec\n' >&2; exit 1
fi
grep -q 'firmware.*spec' "${TMP}/sealed.log"
mkdir -p "${TMP}/image/lib" "${TMP}/image/manifests"
cp "${ROOT}/manifests/armbian-bsp-deb-versions.txt" "${TMP}/image/manifests/"
jq '.version="99.3"' "${committed_pin}" >"${TMP}/image/manifests/armbian-firmware-content.json"
if (
  HERE="${TMP}/image/lib" DRY_RUN="" BSP_DEB_VERSIONS_FILE="${TMP}/versions"
  ARMBIAN_APT_KEYRING="${TMP}/keyring" CERALIVE_SEALED_INPUTS="${TMP}/sealed"
  collect_declared_bsp_pkgs() { printf 'armbian-firmware-full\n'; }
  auth_keyring_has_exact_fingerprints() { return 0; }
  sealed_repository() { touch "${TMP}/unexpected-download"; return 1; }
  fetch_bsp "${ROOT}/manifests/families/rk3588.yaml" "${TMP}"
) >"${TMP}/sealed.log" 2>&1 || [[ -e "${TMP}/unexpected-download" ]]; then
  printf 'FAIL: sealed BSP began staging with a spec absent from the committed pin list\n' >&2; exit 1
fi
grep -q 'firmware pin list rejected selected spec' "${TMP}/sealed.log"
pin="${TMP}/pin.json"
cat >"${pin}" <<'EOF'
{"package":"armbian-firmware-full","version":"2:99.2~rc1-1","architecture":"all","archive_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","compressed_bytes":123456,"installed_kib":789}
EOF
spec=armbian-firmware-full=2:99.2~rc1-1
firmware_content_read "${pin}" "${spec}" >"${TMP}/fields"
expected=$'armbian-firmware-full\t2:99.2~rc1-1\tall\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\t123456\t789'
[[ "$(<"${TMP}/fields")" == "${expected}" ]]
[[ "$(firmware_content_read "${pin}")" == "${expected}" ]]
if firmware_content_read "${pin}" "" >/dev/null 2>&1; then
  printf 'FAIL: an explicitly empty spec bypassed version agreement\n' >&2; exit 1
fi
for mutation in 'del(.package)' '.extra=1' '.archive_sha256="bad"' \
    '.archive_sha256=("A"*64)' '.archive_sha256=("a"*64+"\n")' '.package="armbian-firmware"' \
    '.version="99.3"' '.architecture="arm64"' \
    '.compressed_bytes="123456"' '.compressed_bytes=0' '.compressed_bytes=2147483648' \
    '.installed_kib=-1' '.installed_kib=1.5' '.installed_kib=2147483648' '.installed_kib=null' '.=[]'; do
  jq "${mutation}" "${pin}" >"${TMP}/bad.json"
  if firmware_content_read "${TMP}/bad.json" "${spec}" > /dev/null 2>&1; then
    printf 'FAIL: accepted malformed pin: %s\n' "${mutation}" >&2; exit 1
  fi
done
for invalid_version in '99999999999999999:1.0' '2147483648:1.0' abc '2:' '1.0-' '1.0-1:2' '2:1.0-3:' $'1.0\n'; do
  jq --arg version "${invalid_version}" '.version=$version' "${pin}" >"${TMP}/bad.json"
  if firmware_content_read "${TMP}/bad.json" "armbian-firmware-full=${invalid_version}" >/dev/null 2>&1 ||
     firmware_content_read "${TMP}/bad.json" >/dev/null 2>&1; then
    printf 'FAIL: accepted invalid Debian version independently of spec equality: %q\n' "${invalid_version}" >&2
    exit 1
  fi
done
for valid_version in '2147483647:1.0' '00000000000000000000001:1.0'; do
  jq --arg version "${valid_version}" '.version=$version' "${pin}" >"${TMP}/valid-version.json"
  firmware_content_read "${TMP}/valid-version.json" "armbian-firmware-full=${valid_version}" >/dev/null
done
cat >"${TMP}/Packages" <<'EOF'
Package: armbian-firmware-full
Version: 2:99.2~rc1-1
Architecture: all
Filename: pool/full.deb
SHA256: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
Size: 123456
Installed-Size: 789
EOF
firmware_content_assert_index "${pin}" "${TMP}/Packages" "${spec}"
for field in Package Version Architecture SHA256 Size Installed-Size; do
  awk -v field="${field}:" '$1==field {$0=field " wrong"} {print}' \
    "${TMP}/Packages" >"${TMP}/bad-index"
  if firmware_content_assert_index "${pin}" "${TMP}/bad-index" "${spec}" > /dev/null 2>&1; then
    printf 'FAIL: accepted index disagreement: %s\n' "${field}" >&2; exit 1
  fi
done

# A signed-looking record cannot stand in for exact staged archive size or the
# actual control Installed-Size, even when the archive SHA-256 is correct.
mkdir -p "${TMP}/tiny"
mkdir -m 0755 "${TMP}/tiny/DEBIAN"
printf 'Package: armbian-firmware-full\nVersion: %s\nArchitecture: all\nInstalled-Size: 11\nMaintainer: Fixture <fixture@example.invalid>\nDescription: fixture\n' \
  "${spec#*=}" >"${TMP}/tiny/DEBIAN/control"
dpkg-deb -Zgzip --build "${TMP}/tiny" "${TMP}/tiny.deb" >/dev/null
jq --arg sha "$(sha256sum "${TMP}/tiny.deb" | cut -d' ' -f1)" \
  --argjson size "$(stat -c %s "${TMP}/tiny.deb")" \
  '.archive_sha256=$sha | .compressed_bytes=$size | .installed_kib=11' "${pin}" >"${TMP}/tiny.json"
firmware_content_assert_archive "${TMP}/tiny.json" "${TMP}/tiny.deb" "${spec}"
firmware_content_assert_archive "${TMP}/tiny.json" "${TMP}/tiny.deb"
if firmware_content_assert_archive "${TMP}/tiny.json" "${TMP}/tiny.deb" ""; then
  printf 'FAIL: an explicitly empty archive spec bypassed version agreement\n' >&2; exit 1
fi
for mutation in '.compressed_bytes+=1' '.installed_kib+=1' '.archive_sha256=("b"*64)' '.version="99.3"'; do
  jq "${mutation}" "${TMP}/tiny.json" >"${TMP}/changed-archive.json"
  if firmware_content_assert_archive "${TMP}/changed-archive.json" "${TMP}/tiny.deb" "${spec}" ||
     firmware_content_assert_archive "${TMP}/changed-archive.json" "${TMP}/tiny.deb"; then
    printf 'FAIL: staged archive accepted with pin mutation %s\n' "${mutation}" >&2; exit 1
  fi
done
cat "${TMP}/Packages" <(printf '\n') "${TMP}/Packages" >"${TMP}/duplicate-index"
if firmware_content_assert_index "${pin}" "${TMP}/duplicate-index" "${spec}" > /dev/null 2>&1; then
  printf 'FAIL: accepted ambiguous signed index\n' >&2; exit 1
fi
for mutation in '.compressed_bytes+=1' '.installed_kib+=1'; do
  jq "${mutation}" "${pin}" >"${TMP}/changed-size.json"
  firmware_content_read "${TMP}/changed-size.json" "${spec}" >/dev/null
  if firmware_content_assert_index "${TMP}/changed-size.json" "${TMP}/Packages" "${spec}" >/dev/null 2>&1; then
    printf 'FAIL: accepted well-formed but unequal signed size: %s\n' "${mutation}" >&2; exit 1
  fi
done
for record in older partial; do
  case "${record}" in
    older) sed 's/^Version:.*/Version: 99.1/' "${TMP}/Packages" ;;
    partial) sed '/^Installed-Size:/d' "${TMP}/Packages" ;;
  esac >"${TMP}/bad-index"
  if firmware_content_assert_index "${pin}" "${TMP}/bad-index" "${spec}" >/dev/null 2>&1; then
    printf 'FAIL: accepted %s firmware row\n' "${record}" >&2; exit 1
  fi
done
bsp_assert_firmware_content "${TMP}/committed-index" "${committed_spec}"
sed "s/${sha}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/" \
  "${TMP}/committed-index" >"${TMP}/respin"
if bsp_assert_firmware_content "${TMP}/respin" "${committed_spec}" >/dev/null 2>&1; then
  printf 'FAIL: fetch accepts a same-version firmware re-spin\n' >&2; exit 1
fi
for transport in _fetch_bsp_native _fetch_bsp_curl; do
  body="$(declare -f "${transport}")"
  pin_line="$(grep -n 'bsp_assert_firmware_content' <<<"${body}" | cut -d: -f1)"
  pool_line="$(grep -n '_run_bounded' <<<"${body}" | cut -d: -f1)"
  [[ -n "${pin_line}" && -n "${pool_line}" && "${pin_line}" -lt "${pool_line}" ]]
done
if (DRY_RUN=1 FIRMWARE_PACKAGES=armbian-firmware fetch_bsp "${ROOT}/manifests/families/rk3588.yaml" "${TMP}") >"${TMP}/coexist" 2>&1; then
  printf 'FAIL: full and trimmed firmware coexistence accepted\n' >&2; exit 1
fi
grep -q 'must not coexist' "${TMP}/coexist"

# Native APT keeps a separate all-architecture index; choose exactly the target
# index, then apply the same content pin before any package download.
native="${TMP}/native"
mkdir -p "${native}/debs/.apt-state/lists"
arm64_index="${native}/debs/.apt-state/lists/apt.example_dists_bookworm_main_binary-arm64_Packages"
all_index="${native}/debs/.apt-state/lists/apt.example_dists_bookworm_main_binary-all_Packages"
cp "${TMP}/committed-index" "${arm64_index}"
cp "${TMP}/committed-index" "${all_index}"
native_fetch() (
  DRY_RUN=""
  ARCH=arm64
  run_or_plan_retry() { :; }
  bsp_verify_native_release() { :; }
  _run_bounded() { touch "${native}/downloaded"; }
  _fetch_bsp_native "${native}/debs" "${committed_spec}"
  [[ "${_BSP_APT_INDEX}" == "${arm64_index}" ]]
)
native_fetch </dev/null
[[ -f "${native}/downloaded" ]]
rm "${native}/downloaded"
cp "${TMP}/respin" "${arm64_index}"
if native_fetch </dev/null >"${TMP}/native-wrong.log" 2>&1; then
  printf 'FAIL: native target-index firmware re-spin accepted\n' >&2; exit 1
fi
[[ ! -e "${native}/downloaded" ]]
rm "${arm64_index}"
if native_fetch </dev/null >"${TMP}/native-missing.log" 2>&1; then
  printf 'FAIL: native missing target index fell back to all\n' >&2; exit 1
fi
[[ ! -e "${native}/downloaded" ]]
cp "${TMP}/committed-index" "${arm64_index}"
cp "${TMP}/committed-index" "${native}/debs/.apt-state/lists/other.example_dists_bookworm_main_binary-arm64_Packages"
if native_fetch </dev/null >"${TMP}/native-duplicate.log" 2>&1; then
  printf 'FAIL: native duplicate target indexes accepted\n' >&2; exit 1
fi
[[ ! -e "${native}/downloaded" ]]
printf 'PASS: native firmware target-index selection, re-spin, missing and ambiguous controls (4 cases)\n'
printf 'PASS: strict firmware pin, signed-index lockstep, both fetch transports and coexistence contract\n'
