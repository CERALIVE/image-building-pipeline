#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = []
# ///
"""Select one validated CI slice or reconcile all four completed receipts."""

import os
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import Final

TESTS: Final = Path(__file__).resolve().parents[1] / "tests"
SHARDS: Final = ("1", "2", "3", "4")
DEFAULTS: Final = ("default-shell", "default-bats")
FIXTURE: Final = "tests/generate-dev-rauc-pki.sh"
# These suites consume the required flags themselves, outside the shard 4 tail.
EMBEDDED: Final = (
    ("default-shell", "tests/kernel-stage-real.test.sh"),
    ("default-shell", "tests/mkosi-package-staging.test.sh"),
)
TAIL: Final = (
    ("opt-in", "tests/real-avahi-hostname-contract.sh"),
    ("default-mock", "tests/rauc-rollback.sh"),
    ("opt-in", "tests/real-rauc-contract.sh"),
    ("opt-in", "tests/real-rauc-cleanup-contract.test.sh"),
)


def rows(filename: str, width: int) -> Iterator[list[str]]:
    for number, line in enumerate((TESTS / filename).read_text().splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != width or not all(field.strip() for field in fields):
            raise SystemExit(f"{filename}:{number}: malformed row")
        yield fields


def partition() -> dict[str, list[tuple[str, str]]]:
    """Check both directions before serving even one shard."""
    registry: dict[str, str] = {}
    for path, _, _, execution, _ in rows("registry.tsv", 5):
        # Assignments must match these keys verbatim. Do not normalize aliases
        # into separate receipts for the same suite.
        file = TESTS.parent / path
        if (any(part in ("", ".", "..") for part in path.split("/"))
                or file.resolve() != file or not file.is_file()):
            raise SystemExit(f"expected canonical repository file: {path}")
        if path in registry or execution not in (
            *DEFAULTS, "default-fixture", "default-mock", "opt-in",
            "ci-job", "invoked-by-suite", "not-executed",
        ):
            raise SystemExit(f"duplicate or invalid registry entry: {path}")
        registry[path] = execution
    for kind, path in (("default-fixture", FIXTURE), *EMBEDDED, *TAIL):
        if registry.get(path) != kind:
            raise SystemExit(f"expected {kind}: {path}")
    for kind in ("default-fixture", "default-mock"):
        if list(registry.values()).count(kind) != 1:
            raise SystemExit(f"expected exactly one {kind}")

    owners: dict[str, str] = {}
    for shard, path in rows("ci-shards.tsv", 2):
        if shard not in SHARDS or registry.get(path) not in DEFAULTS or path in owners:
            raise SystemExit(f"invalid or duplicate assignment: {shard} {path}")
        owners[path] = shard

    plan: dict[str, list[tuple[str, str]]] = {s: [] for s in SHARDS}
    for kind in DEFAULTS:
        for path, execution in registry.items():
            if execution == kind:
                if path not in owners:
                    raise SystemExit(f"unassigned {kind}: {path}")
                plan[owners[path]].append((kind, path))
    for shard, suites in plan.items():
        if not suites:
            raise SystemExit(f"empty shard: {shard}")
    return plan


def reconcile(directory: Path) -> None:
    """Exact ordered equality per owner also proves multiset equality globally."""
    plan = partition()
    attempt = os.environ["GITHUB_RUN_ATTEMPT"]
    identity = (os.environ["GITHUB_RUN_ID"], attempt, os.environ["GITHUB_SHA"])
    artifacts = {directory / f"completed-{attempt}-{s}" for s in SHARDS}
    if not all(identity) or set(directory.iterdir()) != artifacts:
        raise SystemExit("expected exactly four current-attempt artifacts")
    for shard, suites in plan.items():
        folder = directory / f"completed-{attempt}-{shard}"
        receipt = folder / "completed.tsv"
        if (folder.is_symlink() or list(folder.iterdir()) != [receipt]
                or receipt.is_symlink() or not receipt.is_file()):
            raise SystemExit(f"invalid receipt directory: {folder}")
        expected = [("default-fixture", FIXTURE), *suites]
        if shard == "4":
            expected.extend(TAIL)
        lines = ["\t".join((*identity, shard)), *("\t".join(row) for row in expected)]
        if receipt.read_bytes() != ("\n".join(lines) + "\n").encode():
            raise SystemExit(f"shard {shard}: wrong run identity or completed files")
        print(f"shard {shard}: verified {len(expected)} completions")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--select" and sys.argv[2] in SHARDS:
        for entry in partition()[sys.argv[2]]:
            print(*entry, sep="\t")
    elif len(sys.argv) == 2:
        reconcile(Path(sys.argv[1]))
    else:
        sys.exit("usage: reconcile-shards.py --select 1|2|3|4 OR receipt-directory")
