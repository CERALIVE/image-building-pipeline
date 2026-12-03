#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# python3 ci/armbian-bsp-pin-diff.py --help
"""Review exact Armbian replacements offline; never install or change a checkout."""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
from datetime import date, datetime, timezone
from difflib import unified_diff
import hashlib
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from typing import Final

sys.dont_write_bytecode = True
from armbian_bsp_metadata import (  # noqa: E402
    Archive, BLOBS, CONTENT, FIRMWARE, PINS, ROOT, SEALED, SHA, StreamError,
    Package, Snapshot, copy_local, digest_file, exact, package_index, shell, specs, stanzas,
)
from image_stream import unique_object  # noqa: E402

REVIEW: Final = "review.json"
WAIVER_POLICY: Final = Path("manifests/armbian-baseline-waivers.json")
WAIVER_SCAN_MAX_ENTRIES: Final = 4096
WAIVER_SCAN_MAX_HASH_BYTES: Final = 64 * 1024**2
MANIFESTS: Final = (PINS, CONTENT, BLOBS)
FIT_OFFSET: Final = 0x7f8000
TAR_LIMIT: Final = 4 * 1024**3
ENTRY_LIMIT: Final = 100_000
CONTROL_LIMIT: Final = 8 * 1024**2
BLOB_LIMITS: Final = {"idbloader.img": FIT_OFFSET,
                     "u-boot.itb": (32768 - 16384) * 512,
                     "u-boot-rockchip.bin": (32768 - 64) * 512}
RESOLVER_INPUTS: Final = (
    "lib/resolve.sh", "lib/resolve.py", "lib/common.sh", "lib/shared/log-lib.sh",
    "lib/shared/versions-lib.sh", "versions.yaml", "manifests/boards",
    "manifests/families/rk3588.yaml", "manifests/schema/board.schema.json",
    "manifests/schema/family.schema.json", "manifests/schema/module-classes.schema.json",
    "manifests/hardware/module-classes.yaml", "manifests/rk3588-bluetooth-firmware-roots.txt",
)
# Copied only when the reviewed base has it: older resolvers do not source it.
OPTIONAL_RESOLVER_INPUTS: Final = ("lib/shared/manifest-param-lib.sh",)


def git(*args: str) -> str:
    env = {key: value for key, value in os.environ.items()
           if key not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX")}
    return subprocess.run(["git", "--no-replace-objects", *args], capture_output=True,
                          check=True, text=True, timeout=15, env=env | {"GIT_MASTER": "1"}).stdout


@dataclass(frozen=True, slots=True)
class Blob:
    board: str
    variant: str
    package: str
    version: str
    member: str
    sha256: str


@dataclass(frozen=True, slots=True)
class Member:
    mode: int
    type: str
    size: int
    target: str = ""
    sha256: str = ""
    rkns: bool = False
    fit: bool = False
    text: str | None = None


class ReviewTarInfo(tarfile.TarInfo):
    def _proc_pax(self, tar: tarfile.TarFile) -> tarfile.TarInfo:
        if self.size > 64 * 1024 or self.type == tarfile.XGLTYPE:
            raise StreamError("unsupported or oversized package tar extension")
        return super()._proc_pax(tar)

    def _proc_gnulong(self, tar: tarfile.TarFile) -> tarfile.TarInfo:
        if self.size > 4096:
            raise StreamError("oversized package tar member name")
        return super()._proc_gnulong(tar)


def contained_link(name: str, target: str) -> bool:
    depth = name.count("/")
    if not target or target.startswith("/") or "\\" in target or any(ord(c) < 32 for c in target):
        return False
    for part in target.split("/"):
        depth += -1 if part == ".." else int(part not in ("", "."))
        if depth < 0:
            return False
    return True


def inventory(archive: Path, flag: str, tar_path: Path) -> dict[str, Member]:
    """Read package tar data, never extract files or run maintainer scripts."""
    try:
        control = flag == "--ctrl-tarfile"
        tar_limit = CONTROL_LIMIT if control else TAR_LIMIT
        with tar_path.open("xb") as scratch:
            subprocess.run(["prlimit", f"--fsize={tar_limit}", "--", "dpkg-deb", flag, str(archive)],
                           stdout=scratch, stderr=subprocess.PIPE, check=True, timeout=180)
        members: dict[str, Member] = {}
        with tarfile.open(tar_path, "r|", tarinfo=ReviewTarInfo) as tar:
            for entry in tar:
                name = entry.name.removeprefix("./")
                if (name != "." or not entry.isdir()) and (
                        not name or len(name) > 4096 or name.startswith("/") or "\\" in name
                        or any(ord(c) < 32 for c in name)
                        or set(name.split("/")) & {"", ".", ".."}):
                    raise StreamError("unsafe archive member path")
                if name in members:
                    raise StreamError(f"ambiguous archive member: {name}")
                if len(members) >= ENTRY_LIMIT or entry.size < 0 or entry.sparse is not None:
                    raise StreamError("oversized or sparse package tar")
                if entry.isfile() and entry.type in (tarfile.REGTYPE, tarfile.AREGTYPE):
                    stream = tar.extractfile(entry)
                    if stream is None:
                        raise StreamError("unreadable regular archive member")
                    with stream:
                        if control:
                            content = stream.read()
                            members[name] = Member(entry.mode, "file", entry.size,
                                                   sha256=hashlib.sha256(content).hexdigest(),
                                                   text=content.decode("utf-8", errors="replace"))
                            continue
                        head = stream.read(4)
                        sha = hashlib.sha256(head)
                        fit_at = FIT_OFFSET if Path(name).name == "u-boot-rockchip.bin" else 0
                        fit = head == bytes.fromhex("d00dfeed") if not fit_at else False
                        offset = len(head)
                        while chunk := stream.read(min(1024 * 1024, fit_at - offset)
                                                   if offset < fit_at else 1024 * 1024):
                            if fit_at and offset == fit_at:
                                fit = chunk.startswith(bytes.fromhex("d00dfeed"))
                            sha.update(chunk)
                            offset += len(chunk)
                    record = Member(entry.mode, "file", entry.size, sha256=sha.hexdigest(),
                                    rkns=head == b"RKNS", fit=fit)
                elif entry.issym() or entry.islnk():
                    target = entry.linkname
                    if not contained_link(name if entry.issym() else "root", target) or entry.size:
                        raise StreamError(f"unsafe archive member link: {name}")
                    record = Member(entry.mode, "symlink" if entry.issym() else "hardlink", 0, target)
                elif entry.isdir() and entry.size == 0:
                    record = Member(entry.mode, "directory", 0)
                else:
                    raise StreamError(f"unsupported archive member: {name}")
                members[name] = record
        for name in members:
            if any(parent.as_posix() in members and members[parent.as_posix()].type != "directory"
                   for parent in Path(name).parents):
                raise StreamError(f"unsafe archive member under a non-directory: {name}")
        return members
    finally:
        tar_path.unlink(missing_ok=True)


def verified_inventory(row: Package, directory: Path, work: Path) -> dict[str, Member]:
    # Copy one package at a time before hashing, so inventory always examines the verified bytes.
    source = directory / (row.sha256 + ".deb")
    archive, tar = work / "inspect.deb", work / "inspect.tar"
    if source.is_symlink() or not source.is_file():
        raise StreamError(f"missing archive for required diff: {row.name} ({source.name})")
    if source.stat().st_size != row.size:
        raise StreamError(f"archive size differs from signed row: {row.name}")
    copy_local(source, archive, row.size)
    try:
        if digest_file(archive) != row.sha256:
            raise StreamError(f"archive digest differs from signed row: {row.name}")
        env = {"PATH": os.environ["PATH"], "LANG": "C.UTF-8", "TMPDIR": str(work), "HOME": str(work)}
        try:
            shell('source "$1/lib/shared/deb-lib.sh"; log_warn() { :; }; '
                  'assert_deb_identity "$2" "$3" "$4" "$5"; '
                  '[[ -z "$6" || "$(deb_control_field "$2" Installed-Size)" == "$6" ]]',
                  [str(archive), row.name, row.version, row.architecture, str(row.installed_kib or "")], env)
        except StreamError as exc:
            raise StreamError(f"archive control identity or Installed-Size rejected: {row.name}") from exc
        control = inventory(archive, "--ctrl-tarfile", tar)
        if (member := control.get("control")) is None or member.text is None:
            raise StreamError(f"missing regular archive control member: {row.name}")
        fields = list(stanzas(StringIO(member.text)))
        expected = {"package": row.name, "version": row.version, "architecture": row.architecture}
        if row.installed_kib is not None:
            expected["installed-size"] = str(row.installed_kib)
        if len(fields) != 1 or any(fields[0].get(key) != value for key, value in expected.items()):
            raise StreamError(f"archive control identity disagrees with signed metadata: {row.name}")
        return ({f"control/{name}": member for name, member in control.items()}
                | {f"data/{name}": member for name, member in inventory(archive, "--fsys-tarfile", tar).items()})
    finally:
        archive.unlink(missing_ok=True)


def mapped_member(blob: Blob, members: dict[str, Member]) -> tuple[str, Member]:
    matches = [(path, member) for path, member in members.items()
               if path.startswith("data/") and Path(path).name == blob.member]
    if not matches:
        raise StreamError(f"absent bootloader member: {blob.package}/{blob.member}")
    if len(matches) != 1 or matches[0][1].type != "file":
        raise StreamError(f"ambiguous or non-regular bootloader member: {blob.package}/{blob.member}")
    path, member = matches[0]
    if (not 0 < member.size <= BLOB_LIMITS[blob.member]
            or (blob.member != "u-boot.itb" and not member.rkns)
            or (blob.member != "idbloader.img" and not member.fit)):
        raise StreamError(f"changed bootloader layout or magic: {path}")
    return path, member


def boot_map(text: str, selected: dict[str, str]) -> dict[int, Blob]:
    rows: dict[int, Blob] = {}
    seen: set[tuple[str, str, str]] = set()
    for line, record in enumerate(text.splitlines(keepends=True)):
        if not record.strip() or record.lstrip().startswith("#"):
            continue
        row = Blob(*record.rstrip("\n").split("\t"))
        identity = (row.board, row.variant, row.member)
        if (selected.get(row.package) != row.version or not SHA.fullmatch(row.sha256)
                or row.package == FIRMWARE or identity in seen
                or row.member not in BLOB_LIMITS):
            raise StreamError("stale, invalid or ambiguous base bootloader map")
        rows[line] = row
        seen.add(identity)
    return rows


def resolve_tracks(rows: dict[int, Blob], base: str, work: Path) -> None:
    """Resolve tracks using code and configuration from the reviewed Git revision."""
    from yaml import safe_load

    source = work / "base"
    try:
        optional = git("ls-tree", "--name-only", base, "--", *OPTIONAL_RESOLVER_INPUTS).split()
        exported = subprocess.run(
            ["git", "--no-replace-objects", "archive", "--format=tar", base, "--", *RESOLVER_INPUTS, *optional],
            capture_output=True, timeout=15, check=True, env=os.environ | {"GIT_MASTER": "1"},
        ).stdout
        with tarfile.open(fileobj=BytesIO(exported), mode="r:") as archive:
            entries = archive.getmembers()
            if any(not (entry.isfile() or entry.isdir()) for entry in entries):
                raise StreamError("reviewed base has linked or non-regular resolver inputs")
            archive.extractall(source, members=entries, filter="data")
        if not all((source / path).exists() for path in RESOLVER_INPUTS):
            raise StreamError("reviewed base is missing required resolver inputs")
    except subprocess.CalledProcessError as exc:
        raise StreamError("reviewed base is missing required resolver inputs") from exc

    family = safe_load((source / "manifests/families/rk3588.yaml").read_text())
    expected: set[tuple[str, str]] = set()
    boards = source / "manifests/boards"
    for path in sorted((*boards.glob("*.yaml"), *boards.glob("*.yml"))):
        board = safe_load(path.read_text())
        if board.get("family") != "rk3588":
            continue
        for variant in ("default", *family["variants"]):
            result = subprocess.run(
                ["bash", str(source / "lib/resolve.sh"), path.stem, "--variant", variant],
                capture_output=True, check=True, text=True, timeout=15, cwd=source,
                env={"PATH": os.environ["PATH"], "LANG": "C.UTF-8", "TMPDIR": str(work),
                     "HOME": str(work), "PYTHONDONTWRITEBYTECODE": "1"},
            ).stdout
            fields = dict(re.findall(r"(?m)^(UBOOT_PACKAGES|FIRMWARE_PACKAGES|ARCH)=(.+)$", result))
            arch, uboot, firmware = (shlex.split(fields[key])[0]
                                      for key in ("ARCH", "UBOOT_PACKAGES", "FIRMWARE_PACKAGES"))
            track = (board["board_id"], variant)
            expected.add(track)
            tracks = [row for row in rows.values() if (row.board, row.variant) == track]
            if ({row.package for row in tracks} != {uboot} or FIRMWARE not in firmware.split()
                    or arch != "arm64"):
                raise StreamError(f"bootloader map disagrees with resolver: {track}")
            if [row.member for row in tracks] not in (["u-boot-rockchip.bin"], ["idbloader.img", "u-boot.itb"]):
                raise StreamError(f"bootloader map has a changed layout: {track}")
        aliases = {variant: [(row.package, row.version, row.member, row.sha256)
                             for row in rows.values() if (row.board, row.variant) == (board["board_id"], variant)]
                   for variant in ("default", family["default_variant"])}
        if aliases["default"] != aliases[family["default_variant"]]:
            raise StreamError(f"bootloader map default alias differs for {board['board_id']}")
    if {(row.board, row.variant) for row in rows.values()} != expected:
        raise StreamError("bootloader map has stale or missing tracks")


def snapshot_receipt(snapshot: Snapshot) -> dict[str, str]:
    return {"date": snapshot.release_date.isoformat(), "release_sha256": snapshot.release_sha256,
            "index_sha256": snapshot.index_sha256}


def member_diff(left: Member | None, right: Member | None) -> dict:
    def describe(member: Member | None) -> dict | None:
        if member is None:
            return None
        return {key: value for key, value in asdict(member).items() if key != "text"}

    result = {"old": describe(left), "new": describe(right)}
    before, after = left.text if left else None, right.text if right else None
    if before != after:
        result["text_diff"] = list(unified_diff((before or "").splitlines(), (after or "").splitlines(),
                                                fromfile="old", tofile="new", lineterm=""))
    return result


def committed_approval(root: Path) -> str:
    entry = git("-C", str(root), "ls-tree", "HEAD", "--", WAIVER_POLICY.as_posix())
    if not entry.startswith("100644 blob "):
        raise StreamError(f"missing regular committed waiver approval: {WAIVER_POLICY}")
    try:
        data = git("-C", str(root), "show", f"HEAD:{WAIVER_POLICY.as_posix()}")
    except subprocess.CalledProcessError as exc:
        raise StreamError(f"missing committed waiver approval: {WAIVER_POLICY}") from exc
    check_review_file(root / WAIVER_POLICY, data)
    return data


def refuse_present_baseline(before: Package, *directories: Path) -> None:
    pending = list(dict.fromkeys(directory.absolute() for directory in directories))
    for directory in pending:
        for component in (*reversed(directory.parents), directory):
            mode = component.lstat().st_mode
            if stat.S_ISLNK(mode):
                raise StreamError(f"baseline waiver archive path has a symlink component: {component}")
            if not stat.S_ISDIR(mode):
                raise StreamError(f"baseline waiver requires an existing archive directory: {component}")
    entries = hash_bytes = 0
    while pending:
        with os.scandir(pending.pop()) as children:
            for child in children:
                entries += 1
                if entries > WAIVER_SCAN_MAX_ENTRIES:
                    raise StreamError(f"baseline waiver scan exceeded entry budget ({WAIVER_SCAN_MAX_ENTRIES})")
                path = Path(child.path)
                info = child.stat(follow_symlinks=False)
                if stat.S_ISLNK(info.st_mode):
                    raise StreamError(f"baseline availability cannot be checked with a symlink present: {path}")
                if stat.S_ISDIR(info.st_mode):
                    pending.append(path)
                if not stat.S_ISREG(info.st_mode) or info.st_size != before.size:
                    continue
                hash_bytes += info.st_size
                if hash_bytes > WAIVER_SCAN_MAX_HASH_BYTES:
                    raise StreamError(f"baseline waiver scan exceeded hashed-byte budget ({WAIVER_SCAN_MAX_HASH_BYTES})")
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                with os.fdopen(fd, "rb") as stream:
                    opened = os.fstat(stream.fileno())
                    if (not stat.S_ISREG(opened.st_mode) or not os.path.samestat(info, opened)
                            or opened.st_size != before.size):
                        raise StreamError(f"archive directory changed during baseline scan: {path}")
                    digest = hashlib.sha256()
                    remaining = opened.st_size
                    while remaining and (chunk := stream.read(min(remaining, 1024**2))):
                        digest.update(chunk)
                        remaining -= len(chunk)
                    if remaining or os.fstat(fd).st_size != opened.st_size:
                        raise StreamError(f"archive size changed during baseline scan: {path}")
                    if digest.hexdigest() == before.sha256:
                        raise StreamError(f"baseline archive is present; waiver refused: {path}")


def review(args: argparse.Namespace, work: Path) -> dict[str, str]:
    if not re.fullmatch(r"[0-9a-f]{40}", args.base):
        raise StreamError("base must be an exact full commit SHA")
    if git("rev-parse", "--verify", f"{args.base}^{{commit}}").strip() != args.base:
        raise StreamError("base is not the specified commit")
    def read_base(name: str) -> str:
        return git("show", f"{args.base}:manifests/{name}")

    pins, tsv = read_base(PINS), read_base(BLOBS)
    old = specs(pins)
    if any(value.splitlines() != [value] for value in args.replace):
        raise StreamError("each replacement must be one exact package=version spec")
    replacements = specs("\n".join(args.replace))
    if any(name not in old or old[name] == version for name, version in replacements.items()):
        raise StreamError("replacements must change exact versions of existing packages only")
    proposed = old | replacements
    rows = boot_map(tsv, old)
    resolve_tracks(rows, args.base, work)
    if set(old) != {FIRMWARE, *(row.package for row in rows.values())}:
        raise StreamError("base pins do not match resolved package set")
    (work / CONTENT).write_text(read_base(CONTENT))
    env = {"PATH": os.environ["PATH"], "LANG": "C.UTF-8", "HOME": str(work), "TMPDIR": str(work)}
    shell('source "$1/lib/shared/firmware-content.sh"; firmware_content_read "$2" "$3"',
          [str(work / CONTENT), f"{FIRMWARE}={old[FIRMWARE]}"], env)
    original_content = json.loads(read_base(CONTENT))
    if any(path is None for path in (args.old_snapshot, args.old_debs, args.new_debs)):
        raise StreamError("missing authenticated baseline or archive directory for required diff")
    observed_at = datetime.fromisoformat(args.old_observed_at) if args.old_observed_at else None
    if observed_at and (observed_at.tzinfo is None or observed_at > datetime.now(timezone.utc)):
        raise StreamError("old observation needs a non-future time with an explicit UTC offset")
    old_snapshot = Archive(args.keyring, args.keyring_sha256, work / "old").verify(
        args.old_snapshot, observed_at=observed_at)
    new_snapshot = Archive(args.keyring, args.keyring_sha256, work / "new").verify(args.snapshot)
    old_index, new_index = (package_index(snap.index, old) for snap in (old_snapshot, new_snapshot))
    # Resolve the complete target including untouched edge-test pins before inspecting any .deb.
    target = {name: exact(new_index, name, version) for name, version in proposed.items()}
    baseline_waivers: dict[str, dict[str, str | bool]] = {}
    if args.waive_baseline:
        approved = committed_approval(ROOT)
        approvals = json.loads(approved, object_pairs_hook=unique_object)
        if not isinstance(approvals, list) or any(
            not isinstance(record, dict) or record.keys() != {
                "package", "architecture", "old_version", "old_archive_sha256", "old_size",
                "tracks", "owner_decision", "date", "reason",
            } or type(record["old_size"]) is not int or not all(
                isinstance(record[key], str) and record[key].strip() for key in ("owner_decision", "date", "reason")
            ) or date.fromisoformat(record["date"]).isoformat() != record["date"]
            for record in approvals
        ):
            raise StreamError("invalid committed waiver approval record")
        if args.manifests is not None and committed_approval(args.manifests.resolve().parent) != approved:
            raise StreamError("candidate committed waiver approval differs from the tool checkout")
    for spec in args.waive_baseline:
        name, _, sha256 = spec.partition("=")
        if name not in replacements or not SHA.fullmatch(sha256) or name in baseline_waivers:
            raise StreamError(f"invalid or duplicate baseline waiver: {spec!r}")
        variants = {row.variant for row in rows.values() if row.package == name}
        if variants != {"edge-test"}:
            raise StreamError(f"baseline waiver applies only to edge-test consumers: {name}")
        before = exact(old_index, name, old[name])
        if before.sha256 != sha256:
            raise StreamError(f"baseline waiver differs from the old signed archive digest: {name}")
        tracks = sorted({f"{row.board}/{row.variant}" for row in rows.values() if row.package == name})
        approval = next((record for record in approvals if (
            record["package"], record["architecture"], record["old_version"],
            record["old_archive_sha256"], record["old_size"], record["tracks"],
        ) == (name, before.architecture, before.version, before.sha256, before.size, tracks)), None)
        if approval is None:
            raise StreamError(f"baseline waiver does not match the committed approval: {name}")
        refuse_present_baseline(before, args.old_debs, args.new_debs)
        baseline_waivers[name] = {
            "status": "WAIVED",
            "reason": approval["reason"],
            "old_signed_sha256": before.sha256,
            "new_signed_sha256": target[name].sha256,
            "old_new_content_diff": False,
        }
    content = target[FIRMWARE].firmware_content()
    if FIRMWARE not in replacements and content != original_content:
        raise StreamError("same-version firmware re-spin requires review, not a silent digest/size update")

    new_tsv = tsv.splitlines(keepends=True)
    packages = {}
    for name, new in sorted(target.items()):
        tracks = sorted(f"{row.board}/{row.variant}/{row.member}"
                        for row in rows.values() if row.package == name)
        right = verified_inventory(new, args.new_debs, work)
        mapped = {row.member: mapped_member(row, right) for row in rows.values() if row.package == name}
        if mapped and {Path(path).name for path in right if path.startswith("data/")} & BLOB_LIMITS.keys() != mapped.keys():
            raise StreamError(f"unexpected additional bootloader member layout: {name}")
        if name not in replacements:
            if any(mapped[row.member][1].sha256 != row.sha256 for row in rows.values() if row.package == name):
                raise StreamError(f"unchanged bootloader blob digest differs from committed map: {name}")
            packages[name] = {"new": asdict(new), "tracks": tracks, "review": "unchanged exact pin; archive verified",
                              "bootloader_members": {member: {"path": path, "new": asdict(record)}
                                                     for member, (path, record) in mapped.items()}}
            continue
        before = exact(old_index, name, old[name])
        if name == FIRMWARE and before.firmware_content() != original_content:
            raise StreamError("authenticated baseline firmware disagrees with the committed content pin")
        waiver = baseline_waivers.get(name)
        left = None if waiver else verified_inventory(before, args.old_debs, work)
        blobs = {}
        for line, blob in rows.items():
            if blob.package != name:
                continue
            new_path, new_member = mapped[blob.member]
            comparison = {"path": new_path, "new": asdict(new_member)}
            if left is None:
                comparison["old_committed_sha256"] = blob.sha256
            else:
                old_path, old_member = mapped_member(blob, left)
                if old_member.sha256 != blob.sha256 or old_path != new_path:
                    raise StreamError(f"baseline blob digest or new member layout differs: {name}/{blob.member}")
                comparison["old"] = asdict(old_member)
            blobs[blob.member] = comparison
            new_tsv[line] = "\t".join((blob.board, blob.variant, name, new.version, blob.member, new_member.sha256)) + "\n"
        if left is None:
            packages[name] = {"old": asdict(before), "new": asdict(new), "tracks": tracks,
                              "bootloader_members": blobs, "review": "WAIVED: no old/new content diff"}
            continue
        if blobs and {Path(path).name for path in left if path.startswith("data/")} & BLOB_LIMITS.keys() != blobs.keys():
            raise StreamError(f"unexpected additional bootloader member layout: {name}")
        packages[name] = {
            "old": asdict(before), "new": asdict(new), "tracks": tracks, "bootloader_members": blobs,
            "changes": {path: member_diff(left.get(path), right.get(path))
                        for path in sorted(left.keys() | right.keys()) if left.get(path) != right.get(path)},
        }
    report = {"base": args.base, "keyring_sha256": args.keyring_sha256,
              "old_observed_at": observed_at.isoformat() if observed_at else None,
              "old_snapshot": snapshot_receipt(old_snapshot), "new_snapshot": snapshot_receipt(new_snapshot),
              "packages": packages,
              "not_verified": ["live payload availability", "firmware closure and compatibility",
                               "U-Boot FIT internals, provenance and boot", "image and slot sizes", "physical radio"] }
    if baseline_waivers:
        report["baseline_waivers"] = baseline_waivers
    return {PINS: "".join(f"{name}={version}\n" for name, version in proposed.items()),
            CONTENT: json.dumps(content, indent=2) + "\n", BLOBS: "".join(new_tsv),
            REVIEW: json.dumps(report, sort_keys=True, indent=2) + "\n"}


def outside_checkout(path: Path) -> Path:
    resolved = path.resolve()
    for parent in (resolved, *resolved.parents):
        metadata = parent / ".git"
        if (metadata.is_file() or (metadata / "HEAD").is_file()
                or (parent / "HEAD").is_file() and (parent / "objects").is_dir()
                or parent == ROOT):
            raise StreamError("scratch and proposal output must be outside any Git checkout")
    return resolved


def candidate_manifests(path: Path, bundle: Path) -> Path:
    """Identify the checkout's tracked pin files, not another copy of a proposal."""
    candidate = path.resolve(strict=True)
    if candidate == bundle or (bundle.exists() and candidate.samefile(bundle)):
        raise StreamError("check requires an independent candidate, not the proposal bundle")
    try:
        root = Path(git("-C", str(candidate), "rev-parse", "--show-toplevel").strip()).resolve()
        records = git("-C", str(root), "ls-files", "--stage", "-z", "--",
                      *(f"manifests/{name}" for name in MANIFESTS))
    except subprocess.CalledProcessError as exc:
        raise StreamError("candidate must be the manifests directory of a Git worktree") from exc
    tracked = set()
    for entry in records.rstrip("\0").split("\0"):
        info, _, filename = entry.partition("\t")
        mode, _, stage = info.split() if info else ("", "", "")
        if mode in ("100644", "100755") and stage == "0":
            tracked.add(filename)
    if candidate != root / "manifests" or tracked != {f"manifests/{name}" for name in MANIFESTS}:
        raise StreamError("candidate must be the tracked manifests directory of a Git worktree")
    if os.path.lexists(candidate / REVIEW):
        raise StreamError("candidate manifests must not contain a proposal report")
    return candidate


def check_review_file(path: Path, data: str, *, proposal_inode: tuple[int, int] | None = None) -> tuple[int, int]:
    candidate = proposal_inode is not None
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError as exc:
        raise StreamError(f"missing review input: {path}") from exc
    except OSError as exc:
        if path.is_symlink():
            raise StreamError(f"linked {'candidate manifest' if candidate else 'review input'}: {path}") from exc
        raise
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise StreamError(f"non-regular review input: {path}")
        identity = (info.st_dev, info.st_ino)
        if candidate and (info.st_nlink != 1 or identity == proposal_inode):
            raise StreamError(f"candidate manifest shares an inode with a proposal or other file: {path}")
        encoded = data.encode()
        if stream.read(len(encoded) + 1) != encoded:
            raise StreamError(f"stale review input: {path}")
        return identity


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("propose", "check"))
    parser.add_argument("--base", required=True)
    parser.add_argument("--replace", action="append", required=True, metavar="PACKAGE=VERSION")
    parser.add_argument("--waive-baseline", action="append", default=[], metavar="PACKAGE=OLD_SHA256",
                        help="record an approved missing baseline for an edge-test-only replacement")
    parser.add_argument("--keyring", required=True, type=Path)
    parser.add_argument("--keyring-sha256", required=True)
    parser.add_argument("--snapshot", required=True, type=Path)
    parser.add_argument("--old-snapshot", type=Path)
    parser.add_argument("--old-observed-at", help="independently recorded timestamp for retained baseline metadata")
    parser.add_argument("--old-debs", type=Path)
    parser.add_argument("--new-debs", type=Path)
    parser.add_argument("--output", type=Path, help="explicit outside-checkout directory for the review bundle")
    parser.add_argument("--manifests", type=Path, help="actual candidate manifest directory, required in check mode")
    args = parser.parse_args()
    if args.mode == "check" and (args.output is None or args.manifests is None):
        parser.error("check requires --output and --manifests")
    if args.mode == "propose" and args.manifests is not None:
        parser.error("only check accepts --manifests")
    try:
        destination = outside_checkout(args.output) if args.output is not None else None
        candidate = candidate_manifests(args.manifests, destination) if args.mode == "check" else None
        # gettempdir() probes by creating a file. Select one path and validate
        # it before asking tempfile to write anything.
        temporary_root = next((Path(os.environ[key]) for key in ("TMPDIR", "TEMP", "TMP") if os.environ.get(key)),
                              Path("/tmp"))
        scratch = outside_checkout(destination.parent if destination is not None else temporary_root)
        with tempfile.TemporaryDirectory(prefix=".armbian-review-", dir=scratch) as tmp:
            work = Path(tmp)
            results = review(args, work)
            if candidate is not None:
                for name, data in results.items():
                    identity = check_review_file(destination / name, data)
                    if name in MANIFESTS:
                        check_review_file(candidate / name, data, proposal_inode=identity)
            elif destination is None:
                print(json.dumps(results, sort_keys=True))
            else:
                # Stage before claiming the destination; never replace an existing bundle.
                bundle = work / "bundle"
                bundle.mkdir()
                for name, data in results.items():
                    (bundle / name).write_text(data)
                destination.mkdir(mode=0o700)
                try:
                    for path in bundle.iterdir():
                        path.rename(destination / path.name)
                except OSError:
                    shutil.rmtree(destination)
                    raise
    except (StreamError, SEALED["SealedError"], OSError, ValueError, KeyError, TypeError,
            subprocess.SubprocessError, tarfile.TarError) as exc:
        print(f"Armbian pin review rejected: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
