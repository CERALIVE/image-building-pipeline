#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command="${ROOT}/ci/armbian-bsp-pin-diff.py"
[[ -f "${command}" ]] || { echo "FAIL: offline Armbian proposal command is missing" >&2; exit 1; }
work="$(mktemp -d)"
trap 'gpgconf --kill gpg-agent; rm -rf "${work}"' EXIT
export GNUPGHOME="${work}/gnupg"
mkdir -m 700 "${GNUPGHOME}"
for uid in first second; do
  gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key \
    "${uid} fixture <${uid}@example.invalid>" ed25519 sign 0
done
gpg --batch --export >"${work}/keyring.gpg"
mapfile -t keys < <(gpg --batch --with-colons --list-keys | awk -F: '$1=="fpr" { print $10 }')
key_hash="$(sha256sum "${work}/keyring.gpg" | cut -d' ' -f1)"
export GIT_MASTER=1
mkdir -p "${work}/repo/manifests" "${work}"/{old,new,bad}
# Run the shipped command and verifier with a synthetic copy of the public trust
# anchors. There is no production CLI option to override the pinned signers.
mkdir "${work}/tool"
cp -R "${ROOT}"/{ci,lib,manifests} "${ROOT}/versions.yaml" "${work}/tool/"
sed -i "s/DF00FAF1C577104B50BF1D0093D6889F9F0E78D5/${keys[0]}/;s/8CFA83D13EB2181EEF5843E41EB30FAF236099FE/${keys[1]}/" \
  "${work}/tool/lib/fetch-debs.sh"
command="${work}/tool/ci/armbian-bsp-pin-diff.py"

python3 - "${ROOT}" "${work}" <<'PY'
from io import BytesIO
import gzip
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tarfile

root, work = map(Path, sys.argv[1:])
firmware = "armbian-firmware-full"
manifest = work / "repo/manifests"
map_path = "bootloader-blobs.tsv"
rows = [row.split("\t") for row in (root / "manifests" / map_path).read_text().splitlines()
        if row and not row.startswith("#")]
packages = sorted({row[2] for row in rows} | {firmware})

def digest(input_bytes):
    return hashlib.sha256(input_bytes).hexdigest()

def payloads(name, version):
    blobs = {}
    for blob in {row[4] for row in rows if row[2] == name}:
        blobs[f"usr/lib/{name}/{blob}"] = {
            "u-boot-rockchip.bin": b"RKNS" + bytes(0x7f8000 - 4) + bytes.fromhex("d00dfeed"),
            "idbloader.img": b"RKNS",
            "u-boot.itb": bytes.fromhex("d00dfeed"),
        }[blob] + version.encode()
    return blobs or {"usr/lib/firmware/test.bin": version.encode()}

def make_deb(directory, name, version, fault=""):
    arch = "all" if name == firmware else "arm64"
    contents = payloads(name, "respun" if fault == "respin" else version)
    if fault == "member":
        contents = {"usr/share/unexpected": b"x"}
    if fault == "unsafe":
        contents["../escape"] = b"x"
    if fault == "layout":
        contents[f"usr/lib/{name}/idbloader.img"] = b"RKNS"
    control = (f"Package: {name}\nVersion: {version if fault != 'control' else '999'}\n"
               f"Architecture: {arch}\nInstalled-Size: 11\nMaintainer: Fixture <fixture@example.invalid>\n"
               "Description: offline fixture\n Version: help text\n Package: help text\n Architecture: help text\n").encode()
    for filename, members in (("control.tar.gz", {"control": control}), ("data.tar.gz", contents)):
        with tarfile.open(directory / filename, "w:gz") as tar:
            for path, content in sorted(members.items()):
                entry = tarfile.TarInfo("./" + path)
                entry.size = len(content)
                tar.addfile(entry, BytesIO(content))
    (directory / "debian-binary").write_bytes(b"2.0\n")
    temp_deb = directory / "building.deb"
    subprocess.run(["ar", "qc", str(temp_deb), "debian-binary", "control.tar.gz", "data.tar.gz"],
                   cwd=directory, check=True)
    content = temp_deb.read_bytes()
    sha = digest(content)
    temp_deb.replace(directory / (sha + ".deb"))
    return (f"Package: {name}\nVersion: {version}\nArchitecture: {arch}\n"
            f"Filename: pool/{name}_{version}_{arch}.deb\nSHA256: {sha}\n"
            f"Size: {len(content)}\nInstalled-Size: 11\n"
            "Description: offline fixture\n Version: help text\n Package: help text\n Architecture: help text\n")

for lane, version in (("old", "101.0"), ("new", "102.0")):
    directory = work / lane
    # Only the first U-Boot and firmware change. Other exact pins must still resolve.
    selected = {name: version if name in (packages[0], packages[1]) else "101.0" for name in packages}
    records = {name: make_deb(directory, name, selected[name]) for name in packages}
    package_index = "\n".join(records.values())
    (directory / "Packages.gz").write_bytes(gzip.compress(package_index.encode()))
    if lane == "old":
        for label, name in (("waiver", "linux-u-boot-rock-5b-plus-vendor"), ("production", packages[1]),
                            ("orange", "linux-u-boot-orangepi5-plus-vendor")):
            fields = dict(line.split(": ", 1) for line in records[name].splitlines() if ": " in line)
            (work / f"{label}-old-sha").write_text(fields["SHA256"])
            if label == "waiver":
                (work / "waiver-filename").write_text(Path(fields["Filename"]).name)
                (manifest / "armbian-baseline-waivers.json").write_text(json.dumps([{
                    "package": name, "architecture": fields["Architecture"], "old_version": fields["Version"],
                    "old_archive_sha256": fields["SHA256"], "old_size": int(fields["Size"]),
                    "tracks": ["rock-5b-plus/edge-test"], "owner_decision": "Fixture approval",
                    "date": "2026-12-02",
                    "reason": "The exact old archive is unavailable; no old/new content diff was possible.",
                }]) + "\n")
        (manifest / "armbian-bsp-deb-versions.txt").write_text("".join(
            f"{name}={selected[name]}\n" for name in packages))
        archive = dict(line.split(": ", 1) for line in records[firmware].splitlines())
        (manifest / "armbian-firmware-content.json").write_text(json.dumps({
            "package": firmware, "version": version, "architecture": "all",
            "archive_sha256": archive["SHA256"], "compressed_bytes": int(archive["Size"]),
            "installed_kib": 11,
        }) + "\n")
        (manifest / map_path).write_text("".join(
            "\t".join([*row[:3], "101.0", row[4], digest(payloads(row[2], "101.0")[
                f"usr/lib/{row[2]}/{row[4]}"] )]) + "\n" for row in rows))
    else:
        (work / "replacement").write_text(packages[1])
        waiver_name = "linux-u-boot-rock-5b-plus-vendor"
        case = work / "waiver"
        case.mkdir()
        waived_records = records | {waiver_name: make_deb(case, waiver_name, version)}
        (case / "Packages.gz").write_bytes(gzip.compress("\n".join(waived_records.values()).encode()))
        superseded_sha = next(
            line.split()[1] for line in records[waiver_name].splitlines() if line.startswith("SHA256:"))
        orange_case = work / "orange-waiver"
        orange_case.mkdir()
        orange_name = "linux-u-boot-orangepi5-plus-vendor"
        orange_records = records | {orange_name: make_deb(orange_case, orange_name, version)}
        (orange_case / "Packages.gz").write_bytes(gzip.compress("\n".join(orange_records.values()).encode()))
        (work / "waiver-new-sha").write_text(next(
            line.split()[1] for line in waived_records[waiver_name].splitlines() if line.startswith("SHA256:")))
        both_case = work / "both-waiver"
        both_case.mkdir()
        both_records = records | {name: make_deb(both_case, name, version) for name in (waiver_name, orange_name)}
        (both_case / "Packages.gz").write_bytes(gzip.compress("\n".join(both_records.values()).encode()))
        orange_superseded = next(
            line.split()[1] for line in records[orange_name].splitlines() if line.startswith("SHA256:"))
        for file in directory.glob("*.deb"):
            (orange_case / file.name).hardlink_to(file)
            if file.stem != superseded_sha:
                (case / file.name).hardlink_to(file)
            if file.stem not in (superseded_sha, orange_superseded):
                (both_case / file.name).hardlink_to(file)
        retained = "linux-u-boot-orangepi5-plus-vendor"
        (work / "retained-sha").write_text(next(
            line.split()[1] for line in records[retained].splitlines() if line.startswith("SHA256:")))
        for fault in ("member", "unsafe", "control", "layout", "size", "ambiguous", "partial", "respin"):
            case = work / "bad" / fault
            case.mkdir()
            other = list(records.values())
            if fault in ("member", "unsafe", "control", "layout"):
                other[1] = make_deb(case, packages[1], version, fault)
            if fault == "size":
                other[1] = "\n".join("Size: 1" if line.startswith("Size: ") else line
                                     for line in other[1].splitlines()) + "\n"
            if fault == "ambiguous":
                other.append(other[1])
            if fault == "partial":
                other.pop()
            if fault == "respin":
                other[packages.index(retained)] = make_deb(case, retained, selected[retained], fault)
            (case / "Packages.gz").write_bytes(gzip.compress("\n".join(other).encode()))
            for file in directory.glob("*.deb"):
                (case / file.name).hardlink_to(file)
PY

sign() {
  local dir="$1" date="$2" suite="$3" signers="$4" bytes
  bytes="$(stat -c %s "${dir}/Packages.gz")"
  if [[ "${signers}" == one ]]; then
    set -- -u "${keys[0]}"
  else
    set -- -u "${keys[0]}" -u "${keys[1]}"
  fi
  printf 'Suite: %s\nCodename: %s\nArchitectures: arm64 all\nComponents: main\nDate: %s\nSHA256:\n %s %s main/binary-arm64/Packages.gz\n' \
    "${suite}" "${suite}" "${date}" "$(sha256sum "${dir}/Packages.gz" | cut -d' ' -f1)" "${bytes}" |
    gpg --batch --yes "$@" --output "${dir}/InRelease" --clearsign
}

now="$(date -Ru -d '1 day ago')"
sign "${work}/old" "${now}" bookworm both
sign "${work}/new" "${now}" bookworm both
sign "${work}/waiver" "${now}" bookworm both
sign "${work}/orange-waiver" "${now}" bookworm both
sign "${work}/both-waiver" "${now}" bookworm both
for fault in member unsafe control layout size ambiguous partial respin; do sign "${work}/bad/${fault}" "${now}" bookworm both; done
for fault in signer date identity digest index-size; do
  mkdir "${work}/bad/${fault}"
  cp "${work}/new/Packages.gz" "${work}/bad/${fault}/"
done
sign "${work}/bad/signer" "${now}" bookworm one
sign "${work}/bad/date" "$(date -Ru -d '40 days ago')" bookworm both
sign "${work}/bad/identity" "${now}" wrong both
sign "${work}/bad/digest" "${now}" bookworm both
printf 'changed' | dd of="${work}/bad/digest/Packages.gz" conv=notrunc status=none
sign "${work}/bad/index-size" "${now}" bookworm both
printf 'appended' >>"${work}/bad/index-size/Packages.gz"

cd "${work}/repo"
GIT_MASTER=1 git init -q
GIT_MASTER=1 git add -- manifests/armbian-bsp-deb-versions.txt manifests/armbian-firmware-content.json manifests/bootloader-blobs.tsv
GIT_MASTER=1 git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm pins-only
pins_only="$(GIT_MASTER=1 git rev-parse HEAD)"
cp -R "${ROOT}"/{lib,versions.yaml} .
cp -R "${ROOT}/manifests"/{boards,families,schema,hardware,rk3588-bluetooth-firmware-roots.txt} manifests/
GIT_MASTER=1 git add -- lib versions.yaml manifests/boards manifests/families manifests/schema \
  manifests/hardware manifests/rk3588-bluetooth-firmware-roots.txt manifests/armbian-baseline-waivers.json
GIT_MASTER=1 git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm baseline
base="$(GIT_MASTER=1 git rev-parse HEAD)"
approval=manifests/armbian-baseline-waivers.json
cp "${approval}" "${work}/tool/${approval}"
GIT_MASTER=1 git -C "${work}/tool" init -q
GIT_MASTER=1 git -C "${work}/tool" add -- "${approval}"
GIT_MASTER=1 git -C "${work}/tool" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm approval
replacement="$(<"${work}/replacement")"
args=(--base "${base}" --keyring "${work}/keyring.gpg" --keyring-sha256 "${key_hash}"
      --old-snapshot "${work}/old"
      --old-debs "${work}/old" --replace armbian-firmware-full=102.0 --replace "${replacement}=102.0")
run() {
  local mode="$1" snapshot="$2"; shift 2
  python3 "${command}" "${mode}" "${args[@]}" --snapshot "${snapshot}" --new-debs "${snapshot}" "$@"
}
run propose "${work}/new" --output "${work}/first"
run propose "${work}/new" --output "${work}/second"
diff -r "${work}/first" "${work}/second"
[[ -z "$(GIT_MASTER=1 git status --porcelain)" ]]
grep -Fx 'armbian-firmware-full=102.0' "${work}/first/armbian-bsp-deb-versions.txt"
jq -e '.version == "102.0" and .installed_kib == 11' "${work}/first/armbian-firmware-content.json" >/dev/null
jq -e '.base == $base and (.packages["armbian-firmware-full"].changes | keys) ==
      ["control/control", "data/usr/lib/firmware/test.bin"]
      and (.packages["armbian-firmware-full"].changes["control/control"].text_diff |
           index("+Version: 102.0") != null)' \
  --arg base "${base}" "${work}/first/review.json" >/dev/null
grep -q $'\t'"${replacement}"$'\t102.0\t' "${work}/first/bootloader-blobs.tsv"

reject() {
  local reason="$1"; shift
  if "$@" >"${work}/stdout" 2>"${work}/stderr"; then
    echo "FAIL: expected rejection: ${reason}" >&2; exit 1
  fi
  if ! grep -qi "${reason}" "${work}/stderr"; then
    printf 'FAIL: wrong rejection for %s:\n' "${reason}" >&2
    tail -n 5 "${work}/stderr" >&2
    exit 1
  fi
  [[ ! -s "${work}/stdout" && ! -e "${work}/rejected" ]]
}
reject signature run propose "${work}/bad/signer" --output "${work}/rejected"
reject expired run propose "${work}/bad/date" --output "${work}/rejected"
reject identity run propose "${work}/bad/identity" --output "${work}/rejected"
reject digest run propose "${work}/bad/digest" --output "${work}/rejected"
reject size run propose "${work}/bad/index-size" --output "${work}/rejected"
reject 'absent.*member' run propose "${work}/bad/member" --output "${work}/rejected"
reject 'unsafe.*member' run propose "${work}/bad/unsafe" --output "${work}/rejected"
reject 'control identity' run propose "${work}/bad/control" --output "${work}/rejected"
reject 'additional.*layout' run propose "${work}/bad/layout" --output "${work}/rejected"
reject 'archive.*size' run propose "${work}/bad/size" --output "${work}/rejected"
reject ambiguous run propose "${work}/bad/ambiguous" --output "${work}/rejected"
reject missing run propose "${work}/bad/partial" --output "${work}/rejected"
reject 'missing archive' run propose "${work}/new" --old-debs "${work}/bad/digest" --output "${work}/rejected"
reject 'keyring digest' run propose "${work}/new" --keyring-sha256 "$(printf '%064d' 0)" --output "${work}/rejected"
reject checkout run propose "${work}/new" --output "${work}/repo/generated"
[[ ! -e "${work}/repo/generated" ]]
reject 'stale.*armbian-bsp-deb-versions.txt' run check "${work}/new" --output "${work}/first" --manifests manifests
pins=(armbian-bsp-deb-versions.txt armbian-firmware-content.json bootloader-blobs.tsv)
for pin in "${pins[@]}"; do cp "${work}/second/${pin}" "manifests/${pin}"; done
GIT_MASTER=1 git add -- manifests/armbian-bsp-deb-versions.txt manifests/armbian-firmware-content.json manifests/bootloader-blobs.tsv
run check "${work}/new" --output "${work}/first" --manifests manifests
rm "${work}/first/review.json"
reject 'missing.*review.json' run check "${work}/new" --output "${work}/first" --manifests manifests
cp "${work}/second/review.json" "${work}/first/"
printf '\n' >>"${work}/first/bootloader-blobs.tsv"
reject 'stale.*bootloader-blobs.tsv' run check "${work}/new" --output "${work}/first" --manifests manifests
cp "${work}/second/bootloader-blobs.tsv" "${work}/first/"

failed=0
gate() {
  local id="$1" reason="$2"; shift 2
  if (reject "${reason}" "$@"); then
    printf '%s: PASS\n' "${id}"
  else
    printf '%s: FAIL\n' "${id}" >&2
    failed=1
  fi
}

retained="${work}/new/$(<"${work}/retained-sha").deb"
mv "${retained}" "${work}/held.deb"
gate A.COMPLETE_BODIES 'missing.*linux-u-boot-orangepi5-plus-vendor' \
  run propose "${work}/new" --output "${work}/rejected"
mv "${work}/held.deb" "${retained}"
rm -rf -- "${work}/rejected"
gate A.UNCHANGED_BLOB_IDENTITY 'unchanged.*blob.*digest' \
  run propose "${work}/bad/respin" --output "${work}/rejected"
rm -rf -- "${work}/rejected"
gate A.CANDIDATE_CHECK 'check requires.*--manifests' run check "${work}/new" --output "${work}/second"
ln -s "${work}/second" "${work}/aliased-bundle"
gate A.CANDIDATE_SAME_BUNDLE 'independent.*candidate' \
  run check "${work}/new" --output "${work}/second" --manifests "${work}/second"
gate A.CANDIDATE_SYMLINK_BUNDLE 'independent.*candidate' \
  run check "${work}/new" --output "${work}/second" --manifests "${work}/aliased-bundle"
gate A.CANDIDATE_COPIED_BUNDLE 'candidate.*Git worktree' \
  run check "${work}/new" --output "${work}/second" --manifests "${work}/first"
cp "${work}/second/review.json" manifests/
gate A.CANDIDATE_BUNDLE_REPORT 'candidate.*proposal report' \
  run check "${work}/new" --output "${work}/second" --manifests manifests
rm manifests/review.json
ln -f "${work}/second/${pins[1]}" "manifests/${pins[1]}"
gate A.CANDIDATE_HARDLINK 'shares.*proposal.*file' \
  run check "${work}/new" --output "${work}/second" --manifests manifests
rm "manifests/${pins[1]}"
ln -s "${work}/second/${pins[1]}" "manifests/${pins[1]}"
gate A.CANDIDATE_FILE_SYMLINK 'linked.*candidate.*manifest' \
  run check "${work}/new" --output "${work}/second" --manifests manifests
rm "manifests/${pins[1]}"
cp "${work}/second/${pins[1]}" "manifests/${pins[1]}"
gate A.REVIEWED_BASE 'reviewed base.*resolver inputs' \
  run propose "${work}/new" --base "${pins_only}" --output "${work}/rejected"
# A base from before the manifest parameter library has a standalone resolver and no such file.
lib=lib/shared/manifest-param-lib.sh
sed -e "/^source .*manifest-param-lib\.sh\"\$/{r ${lib}" -e 'd}' lib/resolve.sh >"${work}/old-resolve.sh"
old_base="$(
  export GIT_MASTER=1 GIT_INDEX_FILE="${work}/old-index"
  git read-tree "${base}"
  git update-index --cacheinfo "100755,$(git hash-object -w "${work}/old-resolve.sh"),lib/resolve.sh"
  git update-index --force-remove "${lib}"
  git -c user.name=Fixture -c user.email=fixture@example.invalid commit-tree -p "${base}" -m old-resolver "$(git write-tree)"
)"
run propose "${work}/new" --base "${old_base}" --output "${work}/old-resolver"

waived=linux-u-boot-rock-5b-plus-vendor
old_sha="$(<"${work}/waiver-old-sha")"
waiver=(--waive-baseline "${waived}=${old_sha}")
with_vendor() {
  local mode="$1"; shift
  run "${mode}" "${work}/waiver" --replace "${waived}=102.0" "$@"
}
gate A.WAIVER_PRESENT 'baseline.*present' \
  with_vendor propose "${waiver[@]}" --output "${work}/rejected"
mv "${work}/old/$(<"${work}/production-old-sha").deb" "${work}/held-production.deb"
gate A.WAIVER_PRODUCTION 'only.*edge-test' \
  run propose "${work}/new" --waive-baseline "${replacement}=$(<"${work}/production-old-sha")" \
  --output "${work}/rejected"
mv "${work}/held-production.deb" "${work}/old/$(<"${work}/production-old-sha").deb"
mv "${work}/old/${old_sha}.deb" "${work}/held-vendor.deb"
gate A.WAIVER_SIGNED_HASH 'waiver.*signed.*digest' \
  with_vendor propose --waive-baseline "${waived}=$(printf '%064d' 0)" --output "${work}/rejected"
ln -s "${work}/not-an-archive" "${work}/old/${old_sha}.deb"
gate A.WAIVER_LINK 'baseline.*present' \
  with_vendor propose "${waiver[@]}" --output "${work}/rejected"
rm "${work}/old/${old_sha}.deb"

orange=linux-u-boot-orangepi5-plus-vendor
orange_sha="$(<"${work}/orange-old-sha")"
mv "${work}/old/${orange_sha}.deb" "${work}/held-orange.deb"
gate WAIVER.SCOPE 'does not match.*committed.*approval' \
  run propose "${work}/orange-waiver" --replace "${orange}=102.0" --waive-baseline "${orange}=${orange_sha}" \
  --output "${work}/rejected"
mv "${work}/held-orange.deb" "${work}/old/${orange_sha}.deb"
rm -rf -- "${work}/rejected"
mkdir "${work}/old/retained"
for filename in "$(<"${work}/waiver-filename")" retained/unrelated-file; do
  cp "${work}/held-vendor.deb" "${work}/old/${filename}"
  gate "WAIVER.OLD_BODY_PRESENT.${filename}" 'baseline.*present' \
    with_vendor propose "${waiver[@]}" --output "${work}/rejected"
  rm -rf -- "${work}/rejected"
  rm "${work}/old/${filename}"
done

waiver_bundle="${work}/waiver-bundle"
if with_vendor propose "${waiver[@]}" --output "${waiver_bundle}" &&
   jq -e --arg pkg "${waived}" --arg old "${old_sha}" --arg new "$(<"${work}/waiver-new-sha")" \
     '.baseline_waivers[$pkg] as $w | .packages[$pkg] as $p |
      $w.status == "WAIVED" and ($w.reason | length > 0) and
      $w.old_signed_sha256 == $old and $w.new_signed_sha256 == $new and
      $w.old_new_content_diff == false and ($p | has("changes") | not) and
      ($p.bootloader_members["u-boot-rockchip.bin"].new.sha256 | length == 64)' \
     "${waiver_bundle}/review.json" >/dev/null; then
  printf 'A.WAIVER_RECORDED: PASS\n'
  for pin in "${pins[@]}"; do cp "${waiver_bundle}/${pin}" "manifests/${pin}"; done
  with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests
  ln -s "${work}" "${work}/archive-parent-link"
  gate WAIVER.ARCHIVE_PATH_LINK 'archive path.*symlink.*component' \
    with_vendor check "${waiver[@]}" --old-debs "${work}/archive-parent-link/old" \
    --output "${waiver_bundle}" --manifests manifests
  gate WAIVER.ARCHIVE_NEW_PATH_LINK 'archive path.*symlink.*component' \
    with_vendor check "${waiver[@]}" --new-debs "${work}/archive-parent-link/waiver" \
    --output "${waiver_bundle}" --manifests manifests
  ln -s "${work}/old" "${work}/archive-root-link"
  gate WAIVER.ARCHIVE_ROOT_LINK 'archive path.*symlink.*component' \
    with_vendor check "${waiver[@]}" --old-debs "${work}/archive-root-link" \
    --output "${waiver_bundle}" --manifests manifests
  rm "${work}/archive-parent-link" "${work}/archive-root-link"
  cp "${work}/held-vendor.deb" "${work}/waiver/other-archive"
  gate WAIVER.OLD_BODY_PRESENT_CHECK 'baseline.*present' \
    with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests
  rm "${work}/waiver/other-archive"
  for filename in "$(<"${work}/waiver-filename")" "${old_sha}.deb"; do
    cp "${work}/held-vendor.deb" "${work}/old/${filename}"
    printf 'X' | dd of="${work}/old/${filename}" bs=1 count=1 conv=notrunc status=none
  done
  if with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests; then
    printf 'WAIVER.DECOY: PASS\n'
  else
    printf 'WAIVER.DECOY: FAIL\n' >&2
    failed=1
  fi
  rm "${work}/old/$(<"${work}/waiver-filename")" "${work}/old/${old_sha}.deb"
  mv "${approval}" "${work}/saved-approval.json"
  gate WAIVER.CANDIDATE_RECORD_MISSING 'missing.*armbian-baseline-waivers' \
    with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests
  jq '.[0].old_size += 1' "${work}/saved-approval.json" >"${approval}"
  gate WAIVER.CANDIDATE_RECORD_EDITED 'stale.*armbian-baseline-waivers' \
    with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests
  GIT_MASTER=1 git add -- "${approval}"
  GIT_MASTER=1 git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm wrong-candidate-approval
  gate WAIVER.CANDIDATE_RECORD_CHANGED 'candidate committed waiver approval differs' \
    with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests
  mv "${work}/saved-approval.json" "${approval}"
  GIT_MASTER=1 git add -- "${approval}"
  GIT_MASTER=1 git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm restored-candidate-approval
  gate A.WAIVER_CHECK_FLAG 'missing archive' \
    with_vendor check --output "${waiver_bundle}" --manifests manifests
  mv "${waiver_bundle}/review.json" "${work}/waiver-review.json"
  gate A.WAIVER_CHECK_REPORT 'missing.*review.json' \
    with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests
  jq 'del(.baseline_waivers)' "${work}/waiver-review.json" >"${waiver_bundle}/review.json"
  gate A.WAIVER_CHECK_RECORD 'stale.*review.json' \
    with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests
  cp "${work}/waiver-review.json" "${waiver_bundle}/review.json"
  cp "${approval}" "${work}/saved-approval.json"
  jq '.[0].old_size += 1' "${approval}" >"${work}/tool/${approval}"
  GIT_MASTER=1 git -C "${work}/tool" add -- "${approval}"
  GIT_MASTER=1 git -C "${work}/tool" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm wrong-approval
  gate WAIVER.WRONG_COMMITTED_ENTRY 'does not match.*committed.*approval' \
    with_vendor propose "${waiver[@]}" --output "${work}/rejected"
  rm -rf -- "${work}/rejected"
  cp "${work}/saved-approval.json" "${work}/tool/${approval}"
  GIT_MASTER=1 git -C "${work}/tool" add -- "${approval}"
  GIT_MASTER=1 git -C "${work}/tool" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm restored-approval
  commit_tool_approval() {
    GIT_MASTER=1 git -C "${work}/tool" add -- "${approval}"
    GIT_MASTER=1 git -C "${work}/tool" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm "$1"
  }
  mv "${work}/old/${orange_sha}.deb" "${work}/held-orange.deb"
  both=(--replace "${waived}=102.0" --replace "${orange}=102.0" "${waiver[@]}"
        --waive-baseline "${orange}=${orange_sha}")
  jq --arg pkg "${orange}" --arg sha "${orange_sha}" --argjson size "$(stat -c %s "${work}/held-orange.deb")" \
    '. + [.[0] + {package: $pkg, old_archive_sha256: $sha, old_size: $size, tracks: ["orangepi5-plus/edge-test"]}]' \
    "${work}/saved-approval.json" >"${work}/tool/${approval}"
  commit_tool_approval two-approvals
  if run propose "${work}/both-waiver" "${both[@]}" --output "${work}/both-bundle" &&
     jq -e --arg a "${waived}" --arg b "${orange}" '(.baseline_waivers | keys) == ([$a, $b] | sort)' \
       "${work}/both-bundle/review.json" >/dev/null; then
    printf 'WAIVER.TWO_RECORDS: PASS\n'
  else
    printf 'WAIVER.TWO_RECORDS: FAIL\n' >&2
    failed=1
  fi
  jq 'del(.[1].reason)' "${work}/tool/${approval}" >"${work}/invalid-approval.json"
  cp "${work}/invalid-approval.json" "${work}/tool/${approval}"
  commit_tool_approval invalid-second-approval
  gate WAIVER.INVALID_SECOND_RECORD 'invalid committed waiver approval' \
    run propose "${work}/both-waiver" "${both[@]}" --output "${work}/rejected"
  rm -rf -- "${work}/rejected"
  cp "${work}/saved-approval.json" "${work}/tool/${approval}"
  commit_tool_approval single-approval
  mv "${work}/held-orange.deb" "${work}/old/${orange_sha}.deb"
  GIT_MASTER=1 git -C "${work}/tool" rm -- "${approval}"
  GIT_MASTER=1 git -C "${work}/tool" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm removed-approval
  cp "${work}/saved-approval.json" "${work}/tool/${approval}"
  gate WAIVER.COMMITTED_RECORD_MISSING 'missing.*committed.*armbian-baseline-waivers' \
    with_vendor check "${waiver[@]}" --output "${waiver_bundle}" --manifests manifests
else
  printf 'A.WAIVER_RECORDED: FAIL\n' >&2
  failed=1
fi

# Drive the same scanner with tiny limits to exercise both ceilings without a
# large fixture. A normal scan must fit and entries in both roots count.
if python3 - "${command}" "${work}" <<'PY'
import hashlib
from pathlib import Path
import runpy
import sys

command, work = map(Path, sys.argv[1:])
sys.path.insert(0, str(command.parent))
module = runpy.run_path(str(command))
scan = module["refuse_present_baseline"]
settings = scan.__globals__
old, new = work / "scan-old", work / "scan-new"
old.mkdir()
new.mkdir()
(old / "decoy").write_bytes(b"old?")
(new / "decoy").write_bytes(b"new?")
before = module["Package"]("fixture", "1", "arm64", "pool/fixture.deb",
                           hashlib.sha256(b"body").hexdigest(), 4, None)
settings.update(WAIVER_SCAN_MAX_ENTRIES=2, WAIVER_SCAN_MAX_HASH_BYTES=8)
scan(before, old, new)
for key, limit, diagnostic in (
    ("WAIVER_SCAN_MAX_ENTRIES", 1, "entry budget"),
    ("WAIVER_SCAN_MAX_HASH_BYTES", 7, "hashed-byte budget"),
):
    original = settings[key]
    settings[key] = limit
    try:
        scan(before, old, new)
    except module["StreamError"] as error:
        assert diagnostic in str(error), str(error)
        print(f"{diagnostic}: refused over-budget scan")
    else:
        raise AssertionError(f"scan did not enforce the {diagnostic}")
    finally:
        settings[key] = original
PY
then
  printf 'WAIVER.SCAN_BUDGET: PASS\n'
else
  printf 'WAIVER.SCAN_BUDGET: FAIL\n' >&2
  failed=1
fi

# inotify records even an immediately unlinked temporary file. No strace,
# timeout race, or assertion based only on the final directory listing.
if python3 - "${command}" "${work}" <<'PY'
import ctypes
import os
from pathlib import Path
import subprocess
import sys

command, work = map(Path, sys.argv[1:])
checkout = work / "repo"
libc = ctypes.CDLL(None, use_errno=True)
fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
assert fd >= 0, ctypes.get_errno()
try:
    # IN_CREATE | IN_MOVED_TO
    assert libc.inotify_add_watch(fd, os.fsencode(checkout), 0x180) >= 0, ctypes.get_errno()
    result = subprocess.run([sys.executable, str(command), "propose", "--base", "invalid",
                             "--keyring", "/dev/null", "--keyring-sha256", "invalid",
                             "--snapshot", str(work), "--replace", "fixture=1"],
                            env=os.environ | {"TMPDIR": str(checkout)}, capture_output=True, timeout=15)
    assert result.returncode == 1 and b"outside any Git checkout" in result.stderr, result.stderr
    try:
        events = os.read(fd, 4096)
    except BlockingIOError:
        events = b""
    assert not events, "tool created a temporary file in the rejected checkout"
finally:
    os.close(fd)
PY
then
  printf 'A.NO_CHECKOUT_WRITES: PASS\n'
else
  printf 'A.NO_CHECKOUT_WRITES: FAIL\n' >&2
  failed=1
fi
(( failed == 0 ))
printf 'PASS: authenticated deterministic Armbian proposals, fail-closed inputs and exact check\n'
