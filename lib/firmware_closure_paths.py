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
    stored_leaves: frozenset[str]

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
            frozenset(paths - directories),
        )

    def targets(self, ref: str) -> tuple[str, ...]:
        """Return exact runtime names; an empty tuple means never shipped."""
        declaration = FirmwareReference(ref)
        if not declaration.pattern:
            return (ref,) if firmware_name(ref) in self.shipped else ()
        return tuple(sorted({target for stored in self.stored_leaves
                             if (target := declaration.wildcard_target(stored)) is not None}))


class FirmwareTree:
    """Inspect a staging tree or slot, interpreting absolute links within that root."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.observe = cache(self._observe)

    def _observe(self, path: str) -> tuple[int, str | None]:
        file = self.root / path
        mode = file.lstat().st_mode
        return mode, os.readlink(file) if stat.S_ISLNK(mode) else None

    def resolve(self, name: str, trace: set[str]) -> str:
        pending = name.split("/")
        parts: list[str] = []
        links = 0
        while pending:
            part = pending.pop(0)
            if part in ("", "."):
                continue
            if part == "..":
                if not parts:
                    raise ClosureError(f"symlink escapes rootfs: {name}")
                parts.pop()
                continue
            parts.append(part)
            path = "/".join(parts)
            trace.add(path)
            mode, target = self.observe(path)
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
        return "/".join(parts)

    def literal_mode(self, name: str) -> int | None:
        path = f"{FIRMWARE_ROOT}/{relative_path(name)}"
        parent = path.rpartition("/")[0]
        try:
            if self.resolve(parent, set()) != parent or not stat.S_ISDIR(self.observe(parent)[0]):
                raise ClosureError(f"non-directory or linked sweep parent: {name}")
            return self.observe(path)[0]
        except FileNotFoundError:
            return None

    def regular(self, name: str) -> bool:
        try:
            target = self.resolve(f"{FIRMWARE_ROOT}/{name}", set())
            return stat.S_ISREG(self.observe(target)[0])
        except (FileNotFoundError, NotADirectoryError):
            return False

    def exists(self, name: str) -> bool:
        try:
            self.resolve(f"{FIRMWARE_ROOT}/{name}", set())
        except (FileNotFoundError, NotADirectoryError):
            return False
        return True

    def trace_driver(self, ref: FirmwareReference) -> set[str]:
        """Trace available spellings, including links reached through a wildcard's parent."""
        targets: Iterable[str] = (ref.path,)
        if ref.pattern:
            parent = ref.path.rpartition("/")[0]
            try:
                directory = self.resolve(f"{FIRMWARE_ROOT}/{parent}", set())
                names = (f"{parent}/{p.name}" if parent else p.name for p in (self.root / directory).iterdir())
                targets = {target for name in names if (target := ref.wildcard_target(name)) is not None}
            except (FileNotFoundError, NotADirectoryError, ClosureError):
                return set()  # There is no usable wildcard parent; tar still checks declared targets.
        result: set[str] = set()
        for name in targets:
            for member in representations(name):
                path = f"{FIRMWARE_ROOT}/{member}"
                trace: set[str] = set()
                try:
                    self.resolve(path, trace)
                except FileNotFoundError as error:
                    if error.filename == str(self.root / path):
                        trace.discard(path)  # A missing direct alternate is not a missing symlink target.
                except (NotADirectoryError, ClosureError):
                    pass
                result.update(self.firmware_names(trace))
        return result

    @staticmethod
    def firmware_names(paths: Iterable[str]) -> set[str]:
        return {path.removeprefix(FIRMWARE_ROOT + "/") for path in paths if path.startswith(FIRMWARE_ROOT + "/")}

    def retained_links(self, removals: Set[str], prefixes: tuple[str, ...], runtime: Iterable[str]) -> set[str]:
        """Follow surviving links, never traversing a linked directory on the inventory walk."""
        if self.resolve(FIRMWARE_ROOT, set()) != FIRMWARE_ROOT or not stat.S_ISDIR(
            self.observe(FIRMWARE_ROOT)[0]
        ):
            raise ClosureError("firmware root must be a literal directory")
        pending = [FIRMWARE_ROOT]
        links = {f"{FIRMWARE_ROOT}/{relative_path(name)}" for name in runtime if name}
        while pending:
            parent = pending.pop()
            for entry in (self.root / parent).iterdir():
                path = entry.relative_to(self.root).as_posix()
                name = path.removeprefix(FIRMWARE_ROOT + "/")
                if name in removals or name.startswith(prefixes):
                    continue
                mode, link = self.observe(path)
                if stat.S_ISDIR(mode):
                    pending.append(path)
                elif link is not None:
                    links.add(path)
        protected: set[str] = set()
        for link in sorted(links):
            trace: set[str] = set()
            try:
                target = self.resolve(link, trace)
            except (FileNotFoundError, NotADirectoryError, ClosureError):
                # A broken alias may still identify an intermediate or missing candidate.
                target = None
            protected.update(self.firmware_names(trace))
            if target is not None and stat.S_ISDIR(self.observe(target)[0]):
                if target.startswith(FIRMWARE_ROOT + "/"):
                    protected.add(target.removeprefix(FIRMWARE_ROOT + "/") + "/")
                elif not target or target == FIRMWARE_ROOT or FIRMWARE_ROOT.startswith(target + "/"):
                    protected.add("/")
        return protected


def covers(path: str, protected: Set[str]) -> bool:
    return (path in protected or "/" in protected
            or any(path.startswith(parent) for parent in protected if parent.endswith("/")))


def driver_dependencies(tree: FirmwareTree, refs: Iterable[str]) -> set[str]:
    dependencies: set[str] = set()
    for path in refs:
        try:
            ref = FirmwareReference(path)
        except ClosureError:
            continue  # Only the established tar/receipt grammar admits a consumer.
        dependencies.update(tree.trace_driver(ref))
    return dependencies


def sweep_dependencies(
    tree: FirmwareTree, compressed: set[str], refs: Iterable[str], bluetooth: Iterable[str],
    plain: Set[str] = frozenset(), prefixes: tuple[str, ...] = (),
) -> set[str]:
    protected = driver_dependencies(tree, refs)
    while True:
        protected.update(tree.retained_links(plain | compressed, prefixes, bluetooth))
        unused = {path for path in compressed if not covers(path, protected)}
        if unused == compressed:
            return protected
        compressed = unused


def sweep_plan(
    tree: FirmwareTree, directories: list[str], files: list[str], preserved: list[str],
    rows: list[tuple[str, str]], bluetooth: list[str],
) -> list[tuple[str, str, str]]:
    """Keep the existing sweep decisions unless a proposed removal breaks a dependency."""
    kept: list[tuple[str, str, str]] = []
    actions: list[tuple[str, str, str]] = []
    compressed: set[str] = set()
    for name in directories + files:
        directory = name in directories
        blocker = next((f"Bluetooth closure: {path}" for path in bluetooth
                        if path == name or path.startswith(name + "/")), None)
        blocker = blocker or next((f"{owner}: {path}" for path, owner in rows
                                   if path == name or path.startswith(name + "/")), None)
        mode = tree.literal_mode(name)
        if mode is not None and tree.exists(name):
            if blocker:
                kept.append(("keep", name, blocker))
            elif not directory and stat.S_ISDIR(mode):
                raise ClosureError(f"file sweep candidate is a directory: {name}")
            else:
                actions.append(("tree" if directory else "file", name, name))
        if not directory:
            for member in representations(name)[1:]:
                alternate = tree.literal_mode(member)
                if alternate is None:
                    continue
                if any(member == root or member.startswith(root + "/") or root.startswith(member + "/")
                       for root in preserved):
                    raise ClosureError(f"compressed sweep candidate overlaps preserved firmware: {member}")
                if not (stat.S_ISREG(alternate) or stat.S_ISLNK(alternate)):
                    raise ClosureError(f"compressed sweep candidate is not a file or link: {member}")
                compressed.add(member)
                actions.append(("compressed", member, name))
    if not actions:
        return kept
    prefixes = tuple(path + "/" for action, path, _ in actions if action == "tree")
    plain = {path for action, path, _ in actions if action != "compressed"}
    # An alternate reached by a surviving symlink can itself expose a directory.
    protected = sweep_dependencies(tree, compressed, (path for path, _ in rows), bluetooth, plain, prefixes)
    for path in sorted(plain):
        if covers(path, protected) or any(member.startswith(path + "/") for member in protected):
            raise ClosureError(f"sweep would remove a firmware dependency: {path}")
    for path in sorted(compressed):
        if covers(path, protected) and not tree.regular(path):
            raise ClosureError(f"retained compressed firmware is not a regular file: {path}")
    return kept + [(action if action != "compressed" else "file", path, name)
                   for action, path, name in actions if action != "compressed" or not covers(path, protected)]
