"""Single-repository Armbian metadata validation for pin review and the issue watch."""

from __future__ import annotations

from collections.abc import Iterator, Mapping
from dataclasses import dataclass
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import sys
from typing import Final, TextIO, TypedDict

sys.path.insert(0, str(Path(__file__).resolve().parent / "kernel-runner"))
from image_capsule import digest_file
from image_transport import INDEX_LIMIT, ROOT, SEALED, StreamError, copy_local, fetch, shell

FIRMWARE: Final = "armbian-firmware-full"
PINS: Final = "armbian-bsp-deb-versions.txt"
CONTENT: Final = "armbian-firmware-content.json"
BLOBS: Final = "bootloader-blobs.tsv"
INDEX: Final = "main/binary-arm64/Packages.gz"
RELEASE_LIMIT: Final = 16 * 1024**2
VALUE_LIMIT: Final = 2147483647
NAME: Final = re.compile(r"[a-z0-9][a-z0-9+.-]+")
SHA: Final = re.compile(r"[0-9a-f]{64}")
VERSION: Final = re.compile(
    r"(?:[0-9]+:[0-9][0-9A-Za-z.+:~]*|[0-9][0-9A-Za-z.+~]*)(?:-[0-9A-Za-z.+:~-]*)?"
)
ARCHITECTURE: Final = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")
SCALAR_FIELDS: Final = frozenset({
    "package", "version", "architecture", "filename", "sha256", "size", "installed-size",
})


class FirmwareContent(TypedDict):
    package: str
    version: str
    architecture: str
    archive_sha256: str
    compressed_bytes: int
    installed_kib: int


def version_ok(value: str) -> bool:
    if VERSION.fullmatch(value) is None:
        return False
    epoch, separator, upstream = value.partition(":") if ":" in value else ("", "", value)
    digits = epoch.lstrip("0") or "0"
    if separator and (len(digits) > 10 or int(digits) > VALUE_LIMIT):
        return False
    body, dash, revision = upstream.rpartition("-")
    return not dash or re.fullmatch(r"[0-9A-Za-z.+~]+", revision) is not None and bool(body)


def specs(text: str) -> dict[str, str]:
    selected: dict[str, str] = {}
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        name, _, version = line.partition("=")
        if not NAME.fullmatch(name) or not version_ok(version) or name in selected:
            raise StreamError(f"invalid or ambiguous exact Armbian spec: {line!r}")
        selected[name] = version
    if not selected:
        raise StreamError("missing exact Armbian specs")
    return selected


@dataclass(frozen=True, slots=True)
class Package:
    name: str
    version: str
    architecture: str
    filename: str
    sha256: str
    size: int
    installed_kib: int | None

    def firmware_content(self) -> FirmwareContent:
        if self.name != FIRMWARE or self.architecture != "all" or self.installed_kib is None:
            raise StreamError("invalid firmware identity or missing signed Installed-Size")
        return {"package": self.name, "version": self.version, "architecture": self.architecture,
                "archive_sha256": self.sha256, "compressed_bytes": self.size,
                "installed_kib": self.installed_kib}


def arch_for(name: str) -> str:
    return "all" if name == FIRMWARE else "arm64"


def bounded_integer(value: str) -> int:
    if not re.fullmatch(r"[1-9][0-9]{0,9}", value) or int(value) > VALUE_LIMIT:
        raise StreamError("invalid bounded size in signed package index")
    return int(value)


def stanzas(stream: TextIO) -> Iterator[dict[str, str]]:
    fields: dict[str, str] = {}
    previous = ""
    for line in stream:
        line = line.removesuffix("\n")
        if "\0" in line:
            raise StreamError("NUL in signed package stanza")
        if not line:
            if fields:
                yield fields
                fields = {}
            previous = ""
            continue
        if line.startswith((" ", "\t")):
            if not previous or previous in SCALAR_FIELDS:
                raise StreamError("invalid continuation of a scalar package field or missing owning field")
            continue
        key, sep, value = line.partition(":")
        if not sep or not re.fullmatch(r"[!-~]+", key) or key.startswith(("#", "-")):
            raise StreamError("malformed field in signed package index")
        key = key.lower()
        if key in fields:
            raise StreamError("duplicate field in signed package index")
        fields[key] = value.strip(" \t")
        previous = key
    if fields:
        yield fields


def package_index(path: Path, selected: Mapping[str, str]) -> dict[str, list[Package]]:
    packages: dict[str, list[Package]] = {name: [] for name in selected}
    seen = False
    with path.open(encoding="utf-8") as stream:
        for fields in stanzas(stream):
            seen = True
            required = ("package", "version", "architecture", "filename", "sha256", "size")
            name, version, arch, filename, sha256, size = (fields.get(field, "") for field in required)
            filename = filename.removeprefix("./")
            if (not NAME.fullmatch(name) or not version_ok(version) or not ARCHITECTURE.fullmatch(arch)
                    or not SHA.fullmatch(sha256) or not re.fullmatch(r"pool/[A-Za-z0-9.+~_/:=-]+\.deb", filename)
                    or any(part in ("", ".", "..") for part in filename.split("/"))):
                raise StreamError("malformed identity or unsafe Filename in signed package index")
            size_bytes = bounded_integer(size)
            if name in packages:
                installed = bounded_integer(fields["installed-size"]) if "installed-size" in fields else None
                if name == FIRMWARE and installed is None:
                    raise StreamError("firmware row missing signed Installed-Size")
                packages[name].append(Package(name, version, arch, filename, sha256, size_bytes, installed))
    if not seen:
        raise StreamError("empty signed package index")
    return packages


def exact(packages: Mapping[str, list[Package]], name: str, version: str) -> Package:
    matches = [row for row in packages[name] if row.version == version and row.architecture == arch_for(name)]
    if len(matches) != 1:
        reason = "ambiguous" if matches else "missing"
        raise StreamError(f"{reason} signed row for {name}:{arch_for(name)}={version}")
    return matches[0]


@dataclass(frozen=True, slots=True)
class Snapshot:
    release_date: datetime
    release_sha256: str
    index_sha256: str
    index: Path


def archive_defaults() -> tuple[str, str, tuple[str, ...]]:
    config = (ROOT / "lib/fetch-debs.sh").read_text()
    origin = re.search(r'(?m)^ARMBIAN_APT_URL="\$\{ARMBIAN_APT_URL:-([^}]+)\}"', config)
    suite = re.search(r'(?m)^ARMBIAN_SUITE="\$\{ARMBIAN_SUITE:-([^}]+)\}"', config)
    keys = re.search(r"(?m)^ARMBIAN_APT_KEY_FINGERPRINTS=\(\n((?:[ \t]+\"[A-F0-9]{40}\"\n)+)\)", config)
    if not (origin and suite and keys):
        raise StreamError("missing Armbian build archive defaults")
    fingerprints = tuple(re.findall(r"[A-F0-9]{40}", keys[1]))
    if len(set(fingerprints)) != 2:
        raise StreamError("Armbian needs two distinct approved signers")
    return origin[1], suite[1], fingerprints


def snapshot_file(source: Path, target: Path, maximum: int) -> None:
    if source.is_symlink() or not source.is_file() or not 0 < source.stat().st_size <= maximum:
        raise StreamError(f"missing, linked or oversized local input: {source.name}")
    copy_local(source, target, source.stat().st_size)


@dataclass(frozen=True, slots=True)
class Archive:
    keyring: Path
    sha256: str
    work: Path

    def verify(self, local: Path | None, *, observed_at: datetime | None = None) -> Snapshot:
        """Authenticate the original Release and Packages bytes with the discovery validators."""
        origin, suite, fingerprints = archive_defaults()
        self.work.mkdir(mode=0o700)
        env = {"PATH": os.environ["PATH"], "LANG": "C.UTF-8",
               "HOME": str(self.work), "GNUPGHOME": str(self.work), "TMPDIR": str(self.work)}
        keyring = self.work / "archive.gpg"
        snapshot_file(self.keyring, keyring, RELEASE_LIMIT)
        if not SHA.fullmatch(self.sha256) or digest_file(keyring) != self.sha256:
            raise StreamError("keyring digest differs from the approved SHA-256")
        auth = 'source "$1/lib/fetch-debs-auth.sh"; '
        try:
            shell(auth + 'auth_keyring_has_exact_fingerprints "$2" "${@:3}"',
                  [str(keyring), *fingerprints], env)
        except StreamError as exc:
            raise StreamError("Armbian keyring signer set rejected") from exc

        base = f"{origin}/dists/{suite}"
        envelope, release = self.work / "InRelease", self.work / "Release"
        compressed, index = self.work / "Packages.gz", self.work / "Packages"
        if local is None:
            fetch(f"{base}/InRelease", envelope, RELEASE_LIMIT, None, None, 35, env, "bsp", 3)
        else:
            snapshot_file(local / "InRelease", envelope, RELEASE_LIMIT)
        try:
            shell(auth + 'auth_verify_release_to_file "$2" "$3" "$4" "${@:5}"',
                  [str(keyring), str(envelope), str(release), *fingerprints], env)
        except StreamError as exc:
            raise StreamError("Armbian InRelease signature rejected") from exc
        try:
            shell(auth + 'auth_release_has_identity "$2" "$3" main arm64 "$3"',
                  [str(release), suite], env)
        except StreamError as exc:
            raise StreamError("Armbian Release identity rejected") from exc
        validity = SEALED["valid_release"](release, 2592000, require_until=False, observed_at=observed_at)
        sha, length = shell('source "$1/lib/fetch/index.sh"; index_release_digest "$2" "$3" identity',
                            [str(release), INDEX], env).split("\t")
        size = int(length)
        if not 0 < size <= INDEX_LIMIT:
            raise StreamError("signed Packages size outside the index limit")
        if local is None:
            fetch(f"{base}/{INDEX}", compressed, size, None, None, 35, env, "bsp", 3)
        else:
            snapshot_file(local / "Packages.gz", compressed, INDEX_LIMIT)
        if compressed.stat().st_size != size:
            raise StreamError("Packages size differs from authenticated Release")
        if digest_file(compressed) != sha:
            raise StreamError("Packages digest differs from authenticated Release")
        SEALED["decompress_index"](compressed, index, INDEX)
        if (observed_at or datetime.now(timezone.utc)) > validity.deadline:
            raise StreamError("Armbian Release expired during metadata verification")
        return Snapshot(validity.date, digest_file(envelope), sha, index)
