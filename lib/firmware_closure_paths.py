"""Parse firmware names and select targets using dpkg ownership, not filesystem state."""

import re
from collections.abc import Set
from dataclasses import dataclass, field
from fnmatch import fnmatchcase
from pathlib import PurePosixPath
from typing import NewType, Self


class ClosureError(RuntimeError):
    """The supplied rootfs cannot establish firmware closure."""


FirmwareName = NewType("FirmwareName", str)


def relative_path(value: str) -> str:
    """Require an exact relative object name, without patterns or traversal."""
    if (
        not value
        or not value.isprintable()
        or value.startswith("/")
        or any(part in {"", ".", ".."} for part in value.split("/"))
        or " " in value.rpartition("/")[0]
        or any(c in "*?[]" for c in value)
    ):
        raise ClosureError(f"invalid object path: {value!r}")
    return value


def firmware_name(value: str) -> FirmwareName:
    """Package manifests may own the compressed spelling of a static reference."""
    return FirmwareName(relative_path(value.removesuffix(".zst").removesuffix(".xz")))


@dataclass(frozen=True, slots=True)
class FirmwareReference:
    path: str
    pattern: bool = field(init=False)

    def __post_init__(self) -> None:
        pattern = "*" in self.path
        if pattern:
            parent, _, leaf = self.path.rpartition("/")
            if "*" in parent or "**" in leaf or "\\" in self.path or " " in self.path:
                raise ClosureError(f"invalid object path: {self.path!r}")
        relative_path(self.path.replace("*", "x") if pattern else self.path)
        object.__setattr__(self, "pattern", pattern)

    def matches_file(self, target: str) -> bool:
        if not self.pattern:
            return self.path == target
        parent, _, basename = self.path.rpartition("/")
        directory, _, leaf = target.rpartition("/")
        return directory == parent and fnmatchcase(leaf, basename)

    def matches_candidate(self, name: str, *, directory: bool) -> bool:
        if directory:
            # Protect the whole prefix even when the referenced leaf never shipped.
            return self.path == name or self.path.startswith(name + "/")
        return self.matches_file(name)


def read_exceptions(data: bytes) -> dict[str, str]:
    exceptions: dict[str, str] = {}
    for line in data.replace(b"\r\n", b"\n").decode().split("\n"):
        if not line or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 2 or not fields[1].isprintable() or not fields[1].strip():
            raise ClosureError("exceptions require path<TAB>reason")
        path = relative_path(fields[0])
        if path in exceptions:
            raise ClosureError(f"duplicate exception: {path}")
        exceptions[path] = fields[1]
    return exceptions


def dpkg_list_records(data: bytes, name: str) -> list[str]:
    """Read LF-framed dpkg records without translating or trimming values."""
    text = data.decode()
    # Reject controls and line separators other than LF, not unrelated filename data.
    if (text and not text.endswith("\n")) or re.search(
        r"[\x00-\x09\x0b-\x1f\x7f-\x9f\u2028\u2029]", text
    ):
        raise ClosureError(f"truncated or malformed dpkg list: {name}")
    return text.split("\n")[:-1]


def package_firmware_paths(data: bytes, name: str) -> tuple[set[str], set[str]]:
    """Keep legacy claims separate so closure can check the /lib alias."""
    paths, legacy = set(), set()
    for path in dpkg_list_records(data, name):
        path = path.removeprefix("/")
        if path.startswith("usr/lib/firmware/"):
            paths.add(path.removeprefix("usr/lib/firmware/"))
        elif path.startswith("lib/firmware/"):
            legacy.add(path.removeprefix("lib/firmware/"))
    return paths, legacy


@dataclass(frozen=True, slots=True)
class FirmwareOwnership:
    shipped: frozenset[FirmwareName]
    leaves: frozenset[FirmwareName]

    @classmethod
    def from_package_paths(cls, paths: Set[str]) -> Self:
        names = {path: firmware_name(path) for path in paths}
        # dpkg lists are untyped. Only listed descendants prove a directory
        # row is structural; a final-rootfs directory could replace a file.
        directories = {
            str(parent) for path in paths for parent in PurePosixPath(path).parents
        }
        return cls(
            frozenset(names.values()),
            frozenset(name for path, name in names.items() if path not in directories),
        )

    def targets(self, ref: str) -> tuple[str, ...]:
        """Return exact runtime names; an empty tuple means never shipped."""
        declaration = FirmwareReference(ref)
        if not declaration.pattern:
            return (ref,) if firmware_name(ref) in self.shipped else ()
        return tuple(sorted(name for name in self.leaves if declaration.matches_file(name)))
