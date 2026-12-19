#!/usr/bin/env python3
"""Local registry preflight. Run with python3 -I ci/affected-tests.py."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from affected_git import snapshot
from affected_index import PRIORITY, Target, select

MPP = Target("tests/mpp-dev-runtime-contract.test.sh")


def incomplete(reason: str) -> None:
    print(f"INCOMPLETE SELECTION: {reason}; use the full gate.", flush=True)


def execute(targets: list[Target]) -> int:
    nice = ["nice", "-n", "10"]
    skipped = 0
    for target in targets:
        if target in PRIORITY:
            pattern = "^" + re.escape(target.title) + "$"
            args = ["--filter", pattern, target.path]
            count = subprocess.check_output([*nice, "bats", "--count", *args])
            if count.strip() != b"1":
                incomplete("expected one Bats match: " + target.label())
                return 2
            command = ["bats", *args]
        elif target == MPP and shutil.which("dpkg-deb") and shutil.which("dpkg-checkbuilddeps"):
            command = ["./" + target.path]
        else:
            skipped += 1
            continue
        print("Running " + target.label(), flush=True)
        status = subprocess.run([*nice, *command], check=False).returncode
        if status:
            print("FAILED: " + target.label(), flush=True)
            return status if status > 0 else 1
    if skipped:
        incomplete(f"{skipped} explain-only matches (outside local list or missing dpkg tools)")
        return 2
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--base", default="origin/master", help="merge-base reference")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--head", help="explain a historical revision instead of the working tree")
    mode.add_argument("--run", action="store_true", help="run reviewed local targets only")
    args = parser.parse_args()
    os.chdir(HERE.parent)
    print("Local preflight only. Not a substitute for the full suite.", flush=True)
    try:
        plan = select(snapshot(args.base, args.head))
        for target, reason in plan.matches.items():
            print(f"{target.label()} <- {reason}")
        for notice in sorted(plan.notices):
            incomplete(notice)
        if not plan.matches:
            incomplete("no matching tests")
            return 2
        if args.run:
            eligible = [target for target in plan.matches if target.path in plan.defaults]
            if len(eligible) != len(plan.matches):
                incomplete("non-default registry matches are explain-only")
                plan.notices.add("non-default")
            return execute(eligible) or (2 if plan.notices else 0)
        return 0
    except (OSError, subprocess.CalledProcessError) as error:
        incomplete(str(error))
        return 2


if __name__ == "__main__":
    sys.exit(main())
