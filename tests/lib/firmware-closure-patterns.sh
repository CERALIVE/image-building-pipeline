#!/usr/bin/env bash
# shellcheck shell=bash
# Sourced by firmware-closure-gate.test.sh; uses the same CLI, fixtures and stage.
seed
ath=ath11k/QCA6390/hw2.0
brcm=brcm/brcmfmac43455-sdio.rockchip,rk3588.txt
unowned=ath12k/WCN7850/hw2.0
firmware="${ROOT}/usr/lib/firmware"
module="${MODS}/kernel/wireless.ko"
owned="${ROOT}/var/lib/dpkg/info/wireless-data.list"
printf '%s\n' "${ath}/*" 'brcm/brcmfmac*-sdio.*.txt' "${unowned}/*" >"${module}"
mkdir -p "${firmware}/${ath}" "${firmware}/brcm" "${firmware}/${unowned}"
printf '/usr/lib/firmware/%s\n' "${ath}" "${ath}/amss.bin.zst" "${ath}/board-2.bin" \
  "${ath}/nested" "${ath}/nested/not-a-direct-child.bin" "${brcm}.xz" \
  'brcm/brcmfmac43455-sdio.not-a-txt.bin' "${unowned}" >"${owned}"
touch "${firmware}/${ath}/amss.bin.zst" "${firmware}/${brcm}.xz"
ln -s "/usr/lib/firmware/${ath}/amss.bin.zst" "${firmware}/${ath}/board-2.bin"
ln -s missing.bin "${firmware}/${unowned}/unowned.bin"
run_case module-patterns-complete pass
assert_contains "pattern without owned children is never shipped" \
  "${WORK}/module-patterns-complete.log" "never-shipped fixture/kernel/wireless.ko: ${unowned}/*"
tar -C "${ROOT}" -cf "${WORK}/patterns.tar" . || exit 1
if run_stage 1 "${WORK}/patterns.tar" >"${WORK}/stage-patterns.log" 2>&1; then
  ok "source stage accepts owned wildcard matches in the artifact"
else
  bad "source stage rejects complete wildcard matches"
  tail -n 8 "${WORK}/stage-patterns.log"
fi

rm "${firmware}/${brcm}.xz"
tar -C "${ROOT}" -cf "${WORK}/patterns.tar" . || exit 1
if run_stage 1 "${WORK}/patterns.tar" >"${WORK}/stage-patterns.log" 2>&1; then
  bad "source stage accepts a missing owned Broadcom match"
else
  ok "source stage rejects a missing owned Broadcom match"
fi
assert_contains "artifact diagnostic names normalized missing leaf" \
  "${WORK}/stage-patterns.log" "MISSING fixture/kernel/wireless.ko: ${brcm}"
touch "${firmware}/${brcm}.xz"

rm "${firmware}/${ath}/board-2.bin"
run_case one-ath-child-missing fail
assert_contains "missing owned child is required even with a surviving sibling" \
  "${WORK}/one-ath-child-missing.log" "MISSING fixture/kernel/wireless.ko: ${ath}/board-2.bin"
mkdir "${firmware}/${ath}/board-2.bin"
run_case ath-child-replaced-with-directory fail
assert_contains "a surviving directory cannot prove that a missing file was a package directory" \
  "${WORK}/ath-child-replaced-with-directory.log" "MISSING fixture/kernel/wireless.ko: ${ath}/board-2.bin"
printf '%s\t%s\n' "${ath}/board-2.bin" 'Fixture: reviewed board data gap' >"${EXCEPTIONS}"
run_case pattern-exact-exception pass
assert_contains "pattern exception logs only its exact child and reason" \
  "${WORK}/pattern-exact-exception.log" "exception fixture/kernel/wireless.ko: ${ath}/board-2.bin: Fixture: reviewed board data gap"
rm "${firmware}/${ath}/amss.bin.zst"
run_case pattern-exception-sibling fail
assert_contains "pattern exception does not waive a sibling" \
  "${WORK}/pattern-exception-sibling.log" "MISSING fixture/kernel/wireless.ko: ${ath}/amss.bin"
ln -s '../../../../../../../../host-only.bin' "${firmware}/${ath}/amss.bin.zst"
run_case pattern-link-escapes fail
assert_contains "wildcard target cannot follow a link outside the rootfs" \
  "${WORK}/pattern-link-escapes.log" "symlink escapes rootfs: usr/lib/firmware/${ath}/amss.bin.zst"

seed
for ref in '../ath11k/*' 'ath11k/../*' 'ath11k//*.bin' 'ath*/hw2.0/*' \
  'ath11k/*.bin/m3.bin' 'ath11k/**' 'ath11k/m?.bin' 'ath11k/m[3]*' \
  'ath11k/m\*.bin' 'ath11k/m 3*'; do
  printf '%s\n' "${ref}" >"${module}"
  run_case unsupported-module-pattern fail
  assert_contains "invalid declaration never reaches matching: ${ref}" \
    "${WORK}/unsupported-module-pattern.log" 'FATAL: invalid object path:'
done
seed
printf '%s\n' "${ath}/*" >"${module}"
printf '/usr/lib/firmware/%s\n' "${ath}/board-2.bin" >"${owned}"
run_case matching-pattern-without-exception fail
assert_contains "valid wildcard declaration reaches the owned missing target" \
  "${WORK}/matching-pattern-without-exception.log" "MISSING fixture/kernel/wireless.ko: ${ath}/board-2.bin"
printf '%s\t%s\n' "${ath}/*" 'Fixture: invalid blanket waiver' >"${EXCEPTIONS}"
run_case matching-pattern-exception fail
assert_contains "exceptions cannot use the module pattern grammar" \
  "${WORK}/matching-pattern-exception.log" "FATAL: invalid object path: '${ath}/*'"
seed
for path in "${ath}/*" "${ath}/../escape.bin"; do
  printf '/usr/lib/firmware/%s\n' "${path}" >"${owned}"
  run_case invalid-package-path fail
  assert_contains "package-owned path validation unchanged: ${path}" \
    "${WORK}/invalid-package-path.log" 'FATAL: invalid object path:'
done

# Real Armbian dpkg spellings on merged-/usr, without shipping firmware blobs.
seed
space='brcm/brcmfmac43455-sdio.Radxa-ROCK Pi X.txt'
sibling=brcm/brcmfmac43455-sdio.acepc-t8.txt
printf '%s\n' "${ath}/*" 'brcm/brcmfmac*-sdio.*.txt' "${space}" >"${module}"
mkdir -p "${firmware}/${ath}" "${firmware}/brcm"
printf '/lib/firmware/%s\n' "${ath}" "${ath}/Notice.txt" "${ath}/amss.bin" \
  "${ath}/board-2.bin" "${ath}/m3.bin" "${space}" "${sibling}" >"${owned}"
# Alias and compression spelling of the same owned target must not add a second match.
printf '/usr/lib/firmware/%s\n' "${ath}/board-2.bin.zst" >>"${owned}"
touch "${firmware}/${ath}/"{Notice.txt,amss.bin,board-2.bin.zst,m3.bin} \
  "${firmware}/${space}.xz" "${firmware}/${sibling}"
run_case merged-ownership-complete pass
assert_contains "legacy package rows and exact spaced references are shipped" \
  "${WORK}/merged-ownership-complete.log" 'checked=4 never-shipped=0 missing=0'
tar -C "${ROOT}" -cf "${WORK}/merged.tar" . || exit 1
if run_stage 1 "${WORK}/merged.tar" >"${WORK}/merged-stage.log" 2>&1; then
  assert_contains "tar stage recognizes merged ownership" "${WORK}/merged-stage.log" 'never-shipped=0 missing=0'
else
  bad "source stage rejects complete merged ownership"
fi

mv "${firmware}/${space}.xz" "${firmware}/${space// /}.xz"
rm "${firmware}/${ath}/board-2.bin.zst"
printf '%s\n' "${ath}/*" >"${module}"
run_case merged-ownership-deduplicated fail
assert_contains "both prefixes and spellings count one missing target" \
  "${WORK}/merged-ownership-deduplicated.log" 'checked=2 never-shipped=0 missing=1'
# Leave only the literal /lib dpkg spelling for each missing target.
printf '/lib/firmware/%s\n' "${ath}/Notice.txt" "${ath}/amss.bin" \
  "${ath}/board-2.bin" "${ath}/m3.bin" "${space}" "${sibling}" >"${owned}"
printf '%s\n' "${ath}/*" >"${module}"
run_case merged-ath-missing fail
assert_contains "legacy Qualcomm ownership requires the missing child" \
  "${WORK}/merged-ath-missing.log" "MISSING fixture/kernel/wireless.ko: ${ath}/board-2.bin"
printf '%s\n' 'brcm/brcmfmac*-sdio.*.txt' >"${module}"
tar -C "${ROOT}" -cf "${WORK}/merged.tar" . || exit 1
run_case merged-broadcom-missing fail "${WORK}/merged.tar"
assert_contains "tar cannot substitute a collapsed basename for an owned spaced target" \
  "${WORK}/merged-broadcom-missing.log" "MISSING fixture/kernel/wireless.ko: ${space}"
if run_stage 1 "${WORK}/merged.tar" >"${WORK}/merged-missing-stage.log" 2>&1; then
  bad "source stage accepts a missing legacy-owned Broadcom match"
else
  ok "source stage refuses a missing legacy-owned Broadcom match"
fi
assert_contains "tar stage names the missing literal Broadcom target" \
  "${WORK}/merged-missing-stage.log" "MISSING fixture/kernel/wireless.ko: ${space}"

printf '%s\n' "${space}" >"${module}"
run_case literal-space-missing fail
assert_contains "exact lookup does not collapse ASCII spaces" \
  "${WORK}/literal-space-missing.log" "MISSING fixture/kernel/wireless.ko: ${space}"
printf '%s\t%s\n' "${space}" 'Fixture: reviewed literal-space gap' >"${EXCEPTIONS}"
run_case literal-space-exception pass
assert_contains "exact exception preserves its literal basename" \
  "${WORK}/literal-space-exception.log" "exception fixture/kernel/wireless.ko: ${space}: Fixture: reviewed literal-space gap"
printf '%s\t%s\r\n' "${space}" 'Fixture: reviewed CRLF gap' >"${EXCEPTIONS}"
run_case crlf-exception pass
assert_contains "CRLF exception still applies to the exact missing target" \
  "${WORK}/crlf-exception.log" "exception fixture/kernel/wireless.ko: ${space}: Fixture: reviewed CRLF gap"
printf '%s\t%s\r\n' "${ath}/*" 'Fixture: invalid CRLF blanket waiver' >"${EXCEPTIONS}"
run_case crlf-wildcard-exception fail
assert_contains "CRLF does not permit wildcard exceptions" \
  "${WORK}/crlf-wildcard-exception.log" "FATAL: invalid object path: '${ath}/*'"
printf '%s\t%s\r' "${space}" 'Fixture: bare CR is not CRLF' >"${EXCEPTIONS}"
run_case bare-cr-exception fail
assert_contains "bare CR does not terminate an exception record" \
  "${WORK}/bare-cr-exception.log" 'FATAL: exceptions require path<TAB>reason'
printf '/usr/lib/firmware/%s\n' "${space}" >"${owned}"
touch "${firmware}/${space}"
: >"${EXCEPTIONS}"
run_case canonical-space-complete pass
assert_contains "canonical spaced reference is owned, not never shipped" \
  "${WORK}/canonical-space-complete.log" 'checked=2 never-shipped=0 missing=0'

seed
rm "${firmware}/${FW}"
printf 'usr/lib/firmware/%s\n' "${FW}" >"${ROOT}/var/lib/dpkg/info/payload-data.list"
run_case relative-canonical-missing fail
assert_contains "canonical ownership without a leading slash still requires the path" \
  "${WORK}/relative-canonical-missing.log" "MISSING fixture/kernel/nouveau.ko: ${FW}"
printf 'lib/firmware/%s\n' "${FW}" >"${ROOT}/var/lib/dpkg/info/payload-data.list"
run_case relative-legacy-missing fail
assert_contains "legacy ownership without a leading slash still requires the path" \
  "${WORK}/relative-legacy-missing.log" "MISSING fixture/kernel/nouveau.ko: ${FW}"
rm "${ROOT}/lib"
run_case relative-legacy-requires-alias fail
assert_contains "relative legacy ownership does not bypass the alias guard" \
  "${WORK}/relative-legacy-requires-alias.log" 'legacy firmware ownership requires a merged /lib alias'

seed
rm "${firmware}/${FW}"
printf '//usr/lib/firmware/%s\n//lib/firmware/%s\n' "${FW}" "${FW}" \
  >"${ROOT}/var/lib/dpkg/info/payload-data.list"
run_case double-leading-slash-is-not-ownership pass
assert_contains "two leading slashes do not establish ownership in either namespace" \
  "${WORK}/double-leading-slash-is-not-ownership.log" 'checked=1 never-shipped=1 missing=0'

seed
printf '%s\n' "${ath}/*" >"${module}"
mkdir -p "${firmware}/${ath}"
touch "${firmware}/${ath}/board-2.bin"
printf '/lib/firmware/%s\n' "${ath}/board-2.bin" >"${owned}"
rm "${ROOT}/lib"
run_case absent-legacy-alias fail
mkdir -p "${ROOT}/lib/firmware/${ath}"
touch "${ROOT}/lib/firmware/${ath}/board-2.bin"
run_case split-firmware-root fail
rm -r -- "${ROOT:?}/lib"
ln -s missing/lib "${ROOT}/lib"
run_case dangling-legacy-alias fail
rm "${ROOT}/lib"
mkdir -p "${ROOT}/wrong/firmware"
ln -s wrong "${ROOT}/lib"
run_case misdirected-legacy-alias fail

seed
for sep in '\r' '\t' '\0' '\v' '\034' '\xc2\x85' '\xe2\x80\xa8'; do
  printf '/usr/lib/firmware/%s%bsecond\n' "${FW}" "${sep}" >"${owned}"
  run_case "malformed-ownership-${sep}" fail
done
printf '/lib/firmware/%s\r\n' "${FW}" >"${owned}"
run_case crlf-ownership fail

seed
unrelated=$'usr/share/doc/non\xc2\xa0firmware/README'
mkdir -p "${ROOT}/${unrelated%/*}"
touch "${ROOT}/${unrelated}"
printf '/%s\n' "${unrelated}" >>"${ROOT}/var/lib/dpkg/info/payload-data.list"
run_case unrelated-nonbreaking-space pass
assert_contains "unrelated filename data leaves firmware ownership intact" \
  "${WORK}/unrelated-nonbreaking-space.log" 'checked=1 never-shipped=0 missing=0'
printf '/%s\342\200\250extra\n' "${unrelated}" >>"${ROOT}/var/lib/dpkg/info/payload-data.list"
run_case unrelated-record-separator fail
assert_contains "record framing still applies to unrelated rows" \
  "${WORK}/unrelated-record-separator.log" 'FATAL: truncated or malformed dpkg list:'

seed
printf 'wireless.description=first line\nsecond line\0wireless.firmware=/%s\0' "${FW}" \
  >"${MODS}/modules.builtin.modinfo"
printf 'kernel/wireless.ko\n' >"${MODS}/modules.builtin"
run_case builtin-firmware-multiline-description pass
assert_contains "valid built-in firmware is owned despite multiline description" \
  "${WORK}/builtin-firmware-multiline-description.log" 'checked=2 never-shipped=0 missing=0'
for sep in '\n' '\r' '\t' '\034' '\xc2\x85' '\xe2\x80\xa8' '\xe2\x80\xa9'; do
  printf 'wireless.description=first line\nsecond line\0wireless.firmware=%b%s\0' "${sep}" "${FW}" \
    >"${MODS}/modules.builtin.modinfo"
  run_case "builtin-firmware-separator-${sep}" fail
  assert_contains "collector rejects raw firmware separator ${sep}" \
    "${WORK}/builtin-firmware-separator-${sep}.log" 'FATAL: incomplete or unreadable module inventory'
done
