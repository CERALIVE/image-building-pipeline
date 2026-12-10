"""Parse firmware names and select targets using dpkg ownership, not filesystem state."""

import os
import re
import stat
from collections.abc import Callable, Iterable, Mapping, Set
from dataclasses import dataclass, field
from enum import Enum
from fnmatch import fnmatchcase
from functools import cache
from pathlib import Path, PurePosixPath
from typing import NewType, Self


class ClosureError(RuntimeError):
    """The supplied rootfs cannot establish firmware closure."""


FirmwareName = NewType("FirmwareName", str)
FIRMWARE_ROOT = "usr/lib/firmware"
FIRMWARE_SUFFIXES = ("", ".zst", ".xz")


@dataclass(frozen=True, slots=True)
class Entry:
    directory: bool = False
    regular: bool = False
    link: str | None = None
    hardlink: bool = False


@dataclass(frozen=True, slots=True)
class RootfsPaths:
    entry: Callable[[str], Entry]
    children: Callable[[str], Iterable[str]]

    def literal_entry(self, name: str) -> Entry | None:
        """A sweep may unlink a leaf, but must not traverse a linked parent."""
        parent = name.rpartition("/")[0]
        try:
            if self.resolve(parent) != parent or not self.entry(parent).directory:
                raise ClosureError(f"non-directory or linked sweep parent: {name}")
            return self.entry(name)
        except FileNotFoundError:
            return None

    def resolve(self, name: str, trace: set[str] | None = None) -> str:
        """Resolve absolute links inside the observed rootfs, not against the host."""
        pending = name.split("/")
        parts: list[str] = []
        links = 0
        while pending:
            part = pending.pop(0)
            if part in {"", "."}:
                continue
            if part == "..":
                if not parts:
                    raise ClosureError(f"symlink escapes rootfs: {name}")
                parts.pop()
                continue
            parts.append(part)
            current = "/".join(parts)
            entry = self.entry(current)
            if trace is not None:
                trace.add(current)
            if entry.link is not None:
                links += 1
                if links > 40:
                    raise ClosureError(f"symlink cycle: {name}")
                target = entry.link
                parts.pop()
                if target.startswith("/") or entry.hardlink:
                    parts = []
                pending = target.split("/") + pending
            elif pending and not entry.directory:
                raise ClosureError(f"non-directory path component: {current}")
        return "/".join(parts)

    def files(
        self, directory: str, ancestors: tuple[str, ...] = (), *, module_inventory: bool = False,
    ) -> list[str]:
        resolved = self.resolve(directory)
        if resolved in ancestors:
            raise ClosureError(f"directory cycle: {directory}")
        if not self.entry(resolved).directory:
            raise ClosureError(f"inventory is not a directory: {directory}")
        result: list[str] = []
        for child in sorted(self.children(resolved)):
            # Kernel development links are not part of the installed driver tree.
            if module_inventory and len(ancestors) == 1 and child in {"build", "source"}:
                if self.entry(f"{resolved}/{child}").link is not None:
                    continue
            logical = f"{directory}/{child}"
            if self.entry(self.resolve(logical)).directory:
                result.extend(self.files(logical, (*ancestors, resolved), module_inventory=module_inventory))
            else:
                result.append(logical)
        return result

    def regular(self, name: str) -> bool:
        try:
            return self.entry(self.resolve(name)).regular
        except FileNotFoundError:
            return False

    def require_merged_lib(self) -> None:
        try:
            lib = self.resolve("lib")
            if lib == self.resolve("usr/lib") and self.entry(lib).directory:
                return
        except FileNotFoundError as error:
            raise ClosureError("legacy firmware ownership requires a merged /lib alias") from error
        raise ClosureError("legacy firmware ownership requires a merged /lib alias")


def directory_paths(
    root: Path, names: Callable[[Path], Iterable[str]] = os.listdir,
) -> RootfsPaths:
    """Observe directory entries without following the observed leaf."""
    @cache
    def children(name: str) -> frozenset[str]:
        return frozenset(names(root / name))

    @cache
    def entry(name: str) -> Entry:
        if name:
            parent, _, leaf = name.rpartition("/")
            if leaf not in children(parent):
                raise FileNotFoundError(name)
        path = root / name
        mode = path.lstat().st_mode
        return Entry(directory=stat.S_ISDIR(mode), regular=stat.S_ISREG(mode),
                     link=os.readlink(path) if stat.S_ISLNK(mode) else None)

    return RootfsPaths(entry, children)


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
        return self.matches_file(name) or (not self.pattern and self.path in representations(name))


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


def firmware_ownership(paths: RootfsPaths, read: Callable[[str], bytes]) -> FirmwareOwnership:
    lists = [name for name in paths.files("var/lib/dpkg/info") if name.endswith(".list")]
    if not lists:
        raise ClosureError("no dpkg *.list inventory")
    owned: set[str] = set()
    legacy: set[str] = set()
    for name in lists:
        current, aliases = package_firmware_paths(read(name), name)
        owned.update(current)
        legacy.update(aliases)
    if legacy:
        paths.require_merged_lib()
    return FirmwareOwnership.from_package_paths(owned | legacy)


class TargetState(Enum):
    PRESENT = "present"
    UNOWNED = "unowned"
    EXCEPTED = "excepted"
    MISSING = "missing"


def representations(name: str, *, directory: bool = False) -> tuple[str, ...]:
    return (name,) if directory else tuple(name + suffix for suffix in FIRMWARE_SUFFIXES)


def firmware_backing_paths(paths: RootfsPaths, references: Iterable[FirmwareReference]) -> set[str]:
    """Keep links and backing files a declared target resolves through, even across candidates."""
    def targets(ref: FirmwareReference) -> Iterable[str]:
        if not ref.pattern:
            return (ref.path,)
        parent = ref.path.rpartition("/")[0]
        try:
            resolved = paths.resolve(f"{FIRMWARE_ROOT}/{parent}")
            if not paths.entry(resolved).directory:
                return ()
        except FileNotFoundError:
            return ()
        names = (firmware_name(f"{parent}/{leaf}" if parent else leaf) for leaf in paths.children(resolved))
        return {name for name in names if ref.matches_file(name)}

    protected: set[str] = set()
    for ref in references:
        for name in targets(ref):
            for member in representations(name):
                trace: set[str] = set()
                try:
                    resolved = paths.resolve(f"{FIRMWARE_ROOT}/{member}", trace)
                    if paths.entry(resolved).regular:
                        protected.update(
                            path.removeprefix(FIRMWARE_ROOT + "/")
                            for path in trace if path.startswith(FIRMWARE_ROOT + "/")
                        )
                except FileNotFoundError:
                    continue
    return protected


@dataclass(frozen=True, slots=True)
class CandidateDecision:
    members: tuple[str, ...]
    keep: bool
    state: TargetState


def firmware_candidate(
    paths: RootfsPaths, name: str, *, directory: bool = False,
    references: Iterable[FirmwareReference] = (), protected: Iterable[str] = (),
    required: Iterable[str] = (), exceptions: Mapping[str, str] | None = None,
) -> CandidateDecision:
    """Plan retention and check the selected runtime targets using the same representations."""
    relative_path(name)
    members = representations(name, directory=directory)
    required = tuple(required)
    keep = bool(required) or any(ref.matches_candidate(name, directory=directory) for ref in references) or any(
        path in members or (directory and path.startswith(name + "/")) for path in protected
    )

    def present(target: str) -> bool:
        if directory:
            node = paths.literal_entry(f"{FIRMWARE_ROOT}/{target}")
            return node is not None and node.directory
        return any(paths.regular(f"{FIRMWARE_ROOT}/{path}") for path in representations(target))

    missing = {target for target in required if not present(target)}
    if missing - (exceptions or {}).keys():
        state = TargetState.MISSING
    elif present(name) or set(required) - missing:
        state = TargetState.PRESENT
    else:
        state = TargetState.EXCEPTED if missing else TargetState.UNOWNED
    return CandidateDecision(members, keep, state)
