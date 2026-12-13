"""Reviewed staged source files bound to authenticated Sources entries."""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
import re
import tempfile

from image_capsule import INPUT_LIMIT, digest_file, object_id, original_url
from image_policy import ArchivePolicy
from image_stream import StreamError
from image_transport import SEALED, shell


@dataclass(frozen=True, slots=True)
class SourceSelection:
    repository: str
    name: str
    version: str
    files: dict[str, str]


@dataclass(frozen=True, slots=True)
class SourceFile:
    filename: str
    directory: str
    sha256: str
    length: int
    url: str
    path: str


def rauc_source_pin(repo: ArchivePolicy) -> tuple[str, str]:
    """Require the Sources route the image build actually reads."""
    root = Path(__file__).resolve().parents[2]
    pins = dict(line.split("=", 1) for line in
                (root / "manifests/rauc-deb-versions.txt").read_text().splitlines()
                if line and not line.startswith("#"))
    version = pins["DEBIAN_SOURCE_VERSION"]
    filename = pins["DEBIAN_DEBIAN_TAR_FILENAME"]
    component = pins["DEBIAN_COMPONENT"]
    if (repo.codename or repo.suite, repo.component, repo.index_path) != (
            pins["DEBIAN_SUITE"], component, f"{component}/source/Sources.xz"):
        raise StreamError("Debian Sources policy differs from the RAUC pin")
    return version, filename


def verify_rauc_source_pin(repo: ArchivePolicy, index: Path, work: Path,
                           objects: dict, env: dict, pin: tuple[str, str]) -> None:
    """Bind the build's Debian packaging pin to an authenticated index."""
    version, filename = pin
    decoded = work / "rauc.Sources"
    SEALED["decompress_index"](index, decoded, repo.index_path)
    try:
        records = shell('source "$1/lib/rauc-build/source.sh"; rauc_debian_source_lookup "$2" rauc "$3" identity',
                        [str(decoded), version], env)
    except StreamError as error:
        raise StreamError(f"no unique rauc {version} in authenticated Sources") from error
    for record in records.splitlines():
        name, digest, length, directory = record.split("\t")
        if name == filename and directory == "pool/main/r/rauc":
            row = objects.get(digest, {})
            url = original_url(repo.origin + "/" + directory + "/" + filename)
            if (row.get("kind") == "pinned-source" and row.get("length") == int(length)
                    and url in row["urls"]):
                return
    raise StreamError(f"reviewed RAUC packaging differs from authenticated Sources: {filename}")


def source_selections(rows: list, policies: dict[str, ArchivePolicy]) -> tuple[SourceSelection, ...]:
    """Require exact source versions and explicit local paths for every source file."""
    selected = []
    identities = set()
    for row in rows:
        if (set(row) != {"repository", "name", "version", "files"}
                or row["repository"] != "debian-source"
                or row["repository"] not in policies
                or Path(policies[row["repository"]].index_path).name not in ("Sources.gz", "Sources.xz")
                or not re.fullmatch(r"[a-z0-9][a-z0-9+.-]*", row["name"])
                or not re.fullmatch(r"[A-Za-z0-9.+:~_-]+", row["version"])
                or type(row["files"]) is not dict or not row["files"]
                or any(type(path) is not str or not Path(path).is_absolute()
                       or ".." in Path(path).parts for path in row["files"].values())):
            raise StreamError("invalid reviewed source selection")
        identity = (row["repository"], row["name"])
        if identity in identities:
            raise StreamError("duplicate reviewed source selection")
        identities.add(identity)
        selected.append(SourceSelection(**row))
    return tuple(sorted(selected, key=lambda source: (source.repository, source.name)))


def source_files(selection: SourceSelection, records: str, origin: str,
                 copy_local: Callable[[Path, Path, int], None]) -> tuple[SourceFile, ...]:
    """Check authenticated filenames and staged bytes using the producer's bounded copy."""
    files = []
    for record in records.splitlines():
        filename, digest, size, directory = record.split("\t")
        if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.+:~_-]*", filename)
                or directory.startswith("/") or "://" in directory
                or any(part in ("", ".", "..") for part in directory.split("/"))):
            raise StreamError("signed source path is unsafe")
        url = original_url(origin + "/" + directory + "/" + filename)
        length = int(size)
        if not 0 < length <= INPUT_LIMIT:
            raise StreamError("invalid signed source size")
        files.append((filename, directory, object_id(digest), length, url))
    if {file[0] for file in files} != set(selection.files):
        raise StreamError("source file selection differs from authenticated stanza")
    verified = []
    with tempfile.TemporaryDirectory(prefix="source-discovery-") as temporary:
        for filename, directory, digest, length, url in sorted(files):
            path = selection.files[filename]
            source = Path(path)
            if (source.is_symlink() or not source.is_file()
                    or any(parent.is_symlink() for parent in source.parents)
                    or source.stat().st_size != length):
                raise StreamError("staged source must be a regular file of the authenticated size")
            snapshot = Path(temporary) / filename
            copy_local(source, snapshot, length)
            if digest_file(snapshot) != digest:
                raise StreamError("staged source differs from authenticated SHA256")
            verified.append(SourceFile(filename, directory, digest, length, url, path))
    return tuple(verified)
