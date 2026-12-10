#!/usr/bin/env bash
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
receipts="$work/receipts"
lists="$work/lists"
mkdir -p "$work/bin" "$receipts" "$lists"

# Run the actual hook outside mkosi, relocating only its chroot paths.
sed -e "s|/usr/lib/ceralive/build-lock|$receipts|" \
    -e "s|/var/lib/apt/lists|$lists|" \
    -e 's|/usr/lib/apt/apt-helper|apt-helper|' \
    "$here/mkosi/runtime/packages-lock-capture.sh" >"$work/capture"
printf '%s\n' '#!/bin/bash' 'exec cat "$2"' >"$work/bin/apt-helper"
printf '%s\n' '#!/bin/bash' 'exec cat "$FIXTURE_STATUS"' >"$work/bin/dpkg-query"
cat >"$work/bin/awk" <<'EOF'
#!/bin/bash
for arg; do
  if [[ "$arg" == */Packages ]]; then
    printf 'scan\n' >>"$INDEX_SCANS"
  fi
done
exec "$REAL_AWK" "$@"
EOF
chmod +x "$work/bin/"*
REAL_AWK="$(command -v awk)"
export REAL_AWK INDEX_SCANS="$work/scans" FIXTURE_STATUS="$work/status"
export PATH="$work/bin:$PATH" SRCDIR="$here"
export APT_SUITE=trixie APT_SUITE_UPDATES=trixie-updates APT_SUITE_SECURITY=trixie-security
unset CERALIVE_MKOSI_CACHE_DIR

printf -v sha_a '%064d' 1
printf -v sha_b '%064d' 2
main="$lists/deb.debian.org_main_Packages"
updates="$lists/deb.debian.org_updates_Packages"
stanza() {
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nFilename: %s\nSHA256: %s\n\n' "$@"
}
installed() {
  printf '%s\t%s\t%s\tinstall ok installed\n' "$@"
}
receipt() {
  printf '{"name":"%s","version":"%s","arch":"%s","origin":"debian","sha256":"%s"}\n' "$@"
}

for i in {1..8}; do
  stanza "runtime-$i" 1 arm64 "pool/runtime-$i.deb" "$sha_a"
done >"$main"
stanza shared-data '1:2.0~rc1-1' all pool/shared.deb "$sha_b" >>"$main"
stanza runtime-1 1 arm64 pool/mirror.deb "$sha_a" >"$updates"
stanza runtime-2 2 arm64 pool/other-version.deb "$sha_b" >>"$updates"
stanza runtime-2 1 amd64 pool/other-arch.deb "$sha_b" >>"$updates"
receipt prior 1 arm64 "$sha_b" >"$receipts/base.jsonl"
printf 'prior-bsp\t1\tarm64\n' >"$receipts/excluded.tsv"
{
  installed shared-data '1:2.0~rc1-1' arm64
  for i in {8..1}; do installed "runtime-$i" 1 arm64; done
  installed prior 1 arm64 prior-bsp 1 arm64 local-bsp 1 arm64
  printf 'removed\t1\tarm64\tdeinstall ok config-files\n'
} >"$FIXTURE_STATUS"
{
  receipt shared-data '1:2.0~rc1-1' arm64 "$sha_b"
  for i in {8..1}; do receipt "runtime-$i" 1 arm64 "$sha_a"; done
} >"$work/expected"
printf 'Date: fixture date\n' >"$lists/deb.debian.org_dists_trixie_InRelease"
printf 'trixie\tfixture date\n' >"$work/dates"
printf 'prior-bsp\t1\tarm64\nlocal-bsp\t1\tarm64\n' >"$work/excluded"
: >"$INDEX_SCANS"
bash "$work/capture" runtime local-bsp
cmp "$work/expected" "$receipts/runtime.jsonl"
cmp "$work/dates" "$receipts/runtime.dates"
cmp "$work/excluded" "$receipts/excluded.tsv"
scans="$(wc -l <"$INDEX_SCANS")"

# A failure must stop on the first unresolved identity, retaining preceding
# receipts/exclusions but never recording a later package or Release dates.
installed runtime-1 1 arm64 excluded-first 1 arm64 refused 1 arm64 \
  excluded-later 1 arm64 runtime-2 1 arm64 >"$FIXTURE_STATUS"
receipt runtime-1 1 arm64 "$sha_a" >"$work/expected"
printf 'excluded-first\t1\tarm64\n' >"$work/excluded"
for failure in missing wrong-version wrong-arch duplicate arch-all-conflict missing-filename missing-sha invalid-sha; do
  : >"$updates"
  case "$failure" in
    wrong-version) stanza refused 01 arm64 pool/wrong.deb "$sha_a" ;;
    wrong-arch) stanza refused 1 amd64 pool/wrong.deb "$sha_a" ;;
    duplicate)
      stanza refused 1 arm64 pool/first.deb "$sha_a"
      stanza refused 1 arm64 pool/second.deb "$sha_b"
      ;;
    arch-all-conflict)
      stanza refused 1 arm64 pool/first.deb "$sha_a"
      stanza refused 1 all pool/second.deb "$sha_a"
      ;;
    missing-filename) stanza refused 1 arm64 '' "$sha_a" ;;
    missing-sha) stanza refused 1 arm64 pool/refused.deb '' ;;
    invalid-sha) stanza refused 1 arm64 pool/refused.deb bad ;;
  esac >"$updates"
  rm -f "$receipts/runtime.dates" "$receipts/runtime.jsonl"
  : >"$receipts/excluded.tsv"
  rc=0
  bash "$work/capture" runtime excluded-first excluded-later 2>"$work/error" || rc=$?
  [[ "$rc" -eq 1 ]] || { echo "FAIL $failure: expected exit 1, got $rc" >&2; exit 1; }
  : >"$work/expected-error"
  if [[ "$failure" != invalid-sha ]]; then
    printf 'packages lock: runtime: newly installed refused=1/arm64 has no verified Debian Packages SHA256\n' \
      >"$work/expected-error"
  fi
  cmp "$work/expected-error" "$work/error"
  cmp "$work/expected" "$receipts/runtime.jsonl"
  cmp "$work/excluded" "$receipts/excluded.tsv"
  [[ ! -e "$receipts/runtime.dates" ]]
done
printf 'PASS package-lock rows, exclusions, dates and first-failure behavior\n'

installed runtime-1 1 arm64 >"$FIXTURE_STATUS"
inherited_failures=0
for inherited_rows in unrelated "$(printf 'pool/runtime-1.deb\t%s\t1' "$sha_b")"; do
  rm -f "$receipts/runtime.jsonl" "$receipts/runtime.dates"
  if ! rows="$inherited_rows" AUTH_PACKAGE_STATUS="$work/not-the-status" bash "$work/capture" runtime; then
    printf 'FAIL inherited batch state rejected an indexed package\n' >&2
    inherited_failures=1
  elif ! cmp "$work/expected" "$receipts/runtime.jsonl"; then
    printf 'FAIL inherited batch state changed the verified receipt\n' >&2
    inherited_failures=1
  fi
done
[[ "$inherited_failures" -eq 0 ]] || exit 1
printf 'PASS inherited variables cannot supply or block verified package rows\n'

if (( scans < 1 || scans > 2 )); then
  printf 'FAIL %s full Packages scans for nine lookups (expected at most two)\n' "$scans" >&2
  exit 1
fi
printf 'PASS full Packages scans stay bounded (%s for nine lookups)\n' "$scans"
