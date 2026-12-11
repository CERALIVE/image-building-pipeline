"""Parse firmware names and select targets using dpkg ownership, not filesystem state."""

import os
import re
import stat
from collections.abc import Iterable, Set
from dataclasses import dataclass
from fnmatch import fnmatchcase
from functools import cache
from pathlib import Path, PurePosixPath
from typing import NewType, Self


class ClosureError(RuntimeError):
    """The supplied rootfs cannot establish firmware closure."""


FirmwareName = NewType("FirmwareName", str)
FIRMWARE_ROOT = "usr/lib/firmware"
COMPRESSED_SUFFIXES = (".zst", ".xz")


def representations(name: str) -> tuple[str, ...]:
    return (name, *(name + suffix for suffix in COMPRESSED_SUFFIXES))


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

    @property
    def pattern(self) -> bool:
        return "*" in self.path

    def __post_init__(self) -> None:
        if self.pattern:
            parent, _, leaf = self.path.rpartition("/")
            if "*" in parent or "**" in leaf or "\\" in self.path or " " in self.path:
                raise ClosureError(f"invalid object path: {self.path!r}")
        relative_path(self.path.replace("*", "x"))

    def matches_file(self, target: str) -> bool:
        if not self.pattern:
            return self.path == target
        parent, _, basename = self.path.rpartition("/")
        directory, _, leaf = target.rpartition("/")
        return directory == parent and fnmatchcase(leaf, basename)

    def wildcard_target(self, stored: str) -> str | None:
        logical = stored.removesuffix(".zst").removesuffix(".xz")
        if self.matches_file(logical):
            return logical
        return stored if self.matches_file(stored) else None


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


class FirmwareTree:
    """Inspect a staging tree or slot, interpreting absolute links within that root."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.observe = cache(self._observe)

    def _observe(self, path: str) -> tuple[int, str | None]:
        file = self.root / path
        mode = file.lstat().st_mode
        return mode, os.readlink(file) if stat.S_ISLNK(mode) else None

    def resolve(self, name: str, trace: set[str], links: int = 0) -> tuple[str, int]:
        pending = name.split("/")
        parts: list[str] = []
        while pending:
            part = pending.pop(0)
            if part in ("", "."):
                continue
            if part == "..":
                if parts:
                    parts.pop()
                continue
            parts.append(part)
            path = "/".join(parts)
            mode, target = self.observe(path)
            trace.add(path)
            if target is not None:
                links += 1
                if links > 40:
                    raise ClosureError(f"symlink cycle: {name}")
                parts.pop()
                if target.startswith("/"):
                    parts.clear()
                pending = target.split("/") + pending
            elif pending and not stat.S_ISDIR(mode):
                raise NotADirectoryError(path)
        return "/".join(parts), links

    def literal_mode(self, name: str) -> int | None:
        path = f"{FIRMWARE_ROOT}/{relative_path(name)}"
        parent = path.rpartition("/")[0]
        try:
            if self.resolve(parent, set())[0] != parent or not stat.S_ISDIR(self.observe(parent)[0]):
                raise ClosureError(f"non-directory or linked sweep parent: {name}")
            return self.observe(path)[0]
        except FileNotFoundError:
            return None

    def trace_driver(self, ref: FirmwareReference) -> set[str]:
        targets: Iterable[str] = (ref.path,)
        if ref.pattern:
            parent = ref.path.rpartition("/")[0]
            try:
                directory, _ = self.resolve(f"{FIRMWARE_ROOT}/{parent}", set())
                names = (f"{parent}/{p.name}" if parent else p.name for p in (self.root / directory).iterdir())
                targets = {target for name in names if (target := ref.wildcard_target(name)) is not None}
            except (FileNotFoundError, NotADirectoryError, ClosureError):
                return set()  # There is no usable wildcard parent; tar still checks declared targets.
        result: set[str] = set()
        for name in targets:
            for member in representations(name):
                trace: set[str] = set()
                try:
                    target, _ = self.resolve(f"{FIRMWARE_ROOT}/{member}", trace)
                except (FileNotFoundError, NotADirectoryError, ClosureError):
                    target = None
                if target is not None and stat.S_ISREG(self.observe(target)[0]):
                    result.update(self.firmware_names(trace))
                else:
                    # A missing spelling adds no path, but a real link reached
                    # through that spelling is not unused just because it is broken.
                    result.update(self.firmware_names(path for path in trace
                                                      if self.observe(path)[1] is not None))
        return result

    @staticmethod
    def firmware_names(paths: Iterable[str]) -> set[str]:
        return {path.removeprefix(FIRMWARE_ROOT + "/") for path in paths if path.startswith(FIRMWARE_ROOT + "/")}

    def retained_links(self, removals: Set[str], runtime: Iterable[str]) -> set[str]:
        """Walk literal survivors, then the directory namespace each alias exposes."""
        pending = [(FIRMWARE_ROOT, -1)]
        links = [(f"{FIRMWARE_ROOT}/{relative_path(name)}", 0) for name in runtime if name]
        directories: dict[str, int] = {}
        protected: set[str] = set()
        while pending:
            parent, hops = pending.pop()
            if hops >= 0:
                if directories.get(parent, 41) <= hops:
                    continue
                directories[parent] = hops
            for entry in (self.root / parent).iterdir():
                path = entry.relative_to(self.root).as_posix()
                if hops < 0 and path.removeprefix(FIRMWARE_ROOT + "/") in removals:
                    continue
                mode, link = self.observe(path)
                if stat.S_ISDIR(mode):
                    pending.append((path, hops))
                elif link is not None:
                    links.append((path, max(hops, 0)))
                elif hops >= 0:
                    protected.add(path)
            while links:
                path, used = links.pop()
                trace: set[str] = set()
                try:
                    target, used = self.resolve(path, trace, used)
                except (FileNotFoundError, NotADirectoryError, ClosureError):
                    protected.update(path for path in trace if self.observe(path)[1] is not None)
                    continue  # Real relay links belong to the alias even when its endpoint is absent.
                protected.update(trace)
                if stat.S_ISDIR(self.observe(target)[0]):
                    pending.append((target, used))
        return self.firmware_names(protected)


def covered(path: str, roots: Set[str]) -> bool:
    return any(path == root or path.startswith(root + "/") for root in roots)


def driver_dependencies(tree: FirmwareTree, refs: Iterable[str]) -> set[str]:
    dependencies: set[str] = set()
    for path in refs:
        try:
            ref = FirmwareReference(path)
        except ClosureError:
            continue  # Only the established tar/receipt grammar admits a consumer.
        dependencies.update(tree.trace_driver(ref))
    return dependencies


def compressed_sweep_plan(
    tree: FirmwareTree, files: list[str], preserved: list[str], refs: list[str], bluetooth: list[str],
) -> list[str]:
    """Find unused alternates in the tree left by the legacy sweep."""
    compressed: set[str] = set()
    preserved_paths = set(preserved)
    for name in files:
        for member in representations(name)[1:]:
            mode = tree.literal_mode(member)
            if mode is None or not (stat.S_ISREG(mode) or stat.S_ISLNK(mode)):
                continue
            if covered(member, preserved_paths) or any(covered(root, {member}) for root in preserved_paths):
                continue
            compressed.add(member)
    if not compressed:
        return []
    protected = driver_dependencies(tree, refs)
    while True:
        protected.update(tree.retained_links(compressed, bluetooth))
        unused = compressed - protected
        if unused == compressed:
            return sorted(unused)
        compressed = unused
