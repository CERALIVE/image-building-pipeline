"""Read the working tree or a historical tree without checking anything out."""

import io
import os
from pathlib import Path
import re
import subprocess
from dataclasses import dataclass, field


def git(*args: str, data: bytes = b"") -> bytes:
    return subprocess.check_output(
        ["git", *args], input=data, env={**os.environ, "GIT_MASTER": "1"}
    )


def revision(name: str) -> str:
    return git("rev-parse", "--verify", "--end-of-options", name + "^{commit}").decode().strip()


PIN = re.compile(
    r"""(?:^\s*(?:export\s+)?|[{,]\s*|\s+(?=KERNEL_SOURCE_))"""
    r"""(?P<quote>["']?)(?:patches_commit|package_version|KERNEL_SOURCE_(?:PATCHES_COMMIT|PACKAGE_VERSION))"""
    r"""(?P=quote)\s*[:=]\s*["']?(?P<value>[A-Za-z0-9][A-Za-z0-9.+:~-]*)(?=["'\s,}#]|$)"""
)


@dataclass
class Changes:
    paths: set[str] = field(default_factory=set)
    literals: dict[str, str] = field(default_factory=dict)

    def add_line(self, side: str, line: str) -> None:
        for match in PIN.finditer(line):
            self.literals.setdefault(match["value"], side)

    def diff(self, *revisions: str) -> None:
        # Treat a rename as deletion + addition, independently of user config.
        args = ("diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color")
        names = git(*args, "--name-only", "-z", *revisions, "--")
        self.paths.update(os.fsdecode(p) for p in names.split(b"\0") if p)
        for line in git(*args, "-U0", *revisions, "--").decode(errors="replace").splitlines():
            if line.startswith(("-", "+")) and not line.startswith(("--- ", "+++ ")):
                self.add_line("old" if line[0] == "-" else "new", line[1:])


REGISTRY = "tests/registry.tsv"


@dataclass
class Tree:
    files: dict[str, str]
    executable: set[str]
    changes: Changes


def source(path: str) -> bool:
    return path.startswith("tests/") or path.endswith((".py", ".bash", ".sh", ".awk"))


def historical(head: str, changes: Changes) -> Tree:
    blobs = {}
    executable = set()
    for entry in git("ls-tree", "-rz", head).split(b"\0"):
        if not entry:
            continue
        meta, raw = entry.split(b"\t", 1)
        mode, _, oid = meta.split()
        path = os.fsdecode(raw)
        if mode == b"100755":
            executable.add(path)
        if mode.startswith(b"100") and (source(path) or path in executable):
            blobs[path] = oid
    # Batch by object ID, never interpolate names into the line protocol.
    stream = io.BytesIO(git("cat-file", "--batch", data=b"\n".join(blobs.values()) + b"\n"))
    files = {}
    for path in blobs:
        size = int(stream.readline().split()[2])
        files[path] = stream.read(size).decode(errors="replace")
        stream.read(1)
    return Tree(files, executable, changes)


def snapshot(base: str, head: str | None) -> Tree:
    tip = revision(head or "HEAD")
    common = git("merge-base", revision(base), tip).decode().strip()
    changes = Changes()
    changes.diff(common, tip)
    if head:
        return historical(tip, changes)

    # Keep intermediate changes even if the worktree undoes an index edit.
    changes.diff("--cached", tip)
    changes.diff()
    untracked = {os.fsdecode(p) for p in git(
        "ls-files", "-z", "--others", "--exclude-standard"
    ).split(b"\0") if p}
    changes.paths.update(untracked)
    files = {}
    executable = set()
    tracked = {os.fsdecode(p) for p in git("ls-files", "-z").split(b"\0") if p}
    for name in sorted(tracked | untracked):
        path = Path(name)
        if not path.is_file() or path.resolve() != Path.cwd() / path:
            continue
        if os.access(path, os.X_OK):
            executable.add(name)
        if source(name) or name in executable or name in untracked:
            with path.open("rb") as handle:
                data = handle.read(4 * 1024 * 1024 + 1)
            if len(data) > 4 * 1024 * 1024 or b"\0" in data:
                continue
            files[name] = data.decode(errors="replace")
            if name in untracked:
                for line in files[name].splitlines():
                    changes.add_line("new", line)
    return Tree(files, executable, changes)
