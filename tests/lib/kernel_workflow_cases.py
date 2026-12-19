"""Drive the real security contract with isolated, single-change workflow copies."""

import json
import os
import shutil
import subprocess
import sys
from collections.abc import Iterator
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory

import yaml

from kernel_workflow_snapshot import GOLDEN, SOURCE, TESTS, UPDATE


def scalar_cases(source: dict) -> Iterator[tuple[str, dict]]:
    for index in (3, 8):
        copy = deepcopy(source)
        inputs = copy["jobs"]["candidate"]["steps"][index]["with"]
        inputs["path"] = inputs["path"].removesuffix("\n")
        yield f"candidate step {index}: strip with.path newline", copy
    for path in (
        ("publish", "concurrency", "group"),
        ("publish", "environment"),
        ("candidate", "env", "KERNEL_RELEASE_TAG"),
        ("publish", "env", "KERNEL_RELEASE_TAG"),
        ("publish", "runs-on", "group"),
        ("publish", "runs-on", "labels"),
        ("tests", "needs"),
        ("publish", "needs", 0),
    ):
        for variant in ("newline", "space", "case"):
            copy = deepcopy(source)
            target = copy["jobs"]
            for key in path[:-1]:
                target = target[key]
            value = target[path[-1]]
            target[path[-1]] = {
                "newline": value + "\n", "space": value + " ", "case": value.upper(),
            }[variant]
            yield f"{'.'.join(map(str, path))}: {variant}", copy


def rejected(source: dict) -> Iterator[tuple[str, dict]]:
    yield from scalar_cases(source)
    for name in ("tests", "candidate", "publish"):
        for path in (("environment",), ("runs-on", "group"), ("runs-on", "labels")):
            copy = deepcopy(source)
            target = copy["jobs"][name]
            for key in path[:-1]:
                target = target[key]
            del target[path[-1]]
            yield f"{name}: remove {'.'.join(path)}", copy
        copy = deepcopy(source)
        copy["jobs"][name]["if"] = "always()"
        yield f"{name}: replace predicate", copy

    for name in ("candidate", "publish"):
        copy = deepcopy(source)
        copy["jobs"][name]["defaults"] = {"run": {"shell": "bash {0}"}}
        yield f"{name}: override job shell", copy
        steps = source["jobs"][name]["steps"]
        index, = [i for i, step in enumerate(steps) if "kernel-floor" in step.get("run", "")]
        copy = deepcopy(source)
        del copy["jobs"][name]["steps"][index]
        yield f"{name}: remove floor", copy
        for label, line in (
            ("manifest", 'eval "$(bash lib/resolve.sh rock-5b-plus)"'),
            ("tag", 'test "$KERNEL_RELEASE_TAG" = "kernel/v$KERNEL_SOURCE_PACKAGE_VERSION"'),
            ("commit", 'test "$(git rev-list -n 1 "$KERNEL_RELEASE_TAG")" = "$GITHUB_SHA"'),
        ):
            copy = deepcopy(source)
            floor = copy["jobs"][name]["steps"][index]
            floor["run"] = floor["run"].replace(line + "\n", "", 1)
            yield f"{name}: remove {label} check", copy

    for name in ("workflow", "publish"):
        copy = deepcopy(source)
        scope = copy if name == "workflow" else copy["jobs"]["publish"]
        scope["concurrency"]["cancel-in-progress"] = "true"
        yield f"{name}: enable cancellation", copy
    copy = deepcopy(source)
    del copy["jobs"]["publish"]["concurrency"]
    yield "remove floor lock", copy
    for key, value in (("if", "inputs.mode == 'candidate'"), ("continue-on-error", "true")):
        copy = deepcopy(source)
        copy["jobs"]["lint"]["steps"][-1][key] = value
        yield f"lint: add {key}", copy
    copy = deepcopy(source)
    copy["jobs"]["lint"]["if"] = "false"
    yield "conditional lint job", copy
    copy = deepcopy(source)
    copy["jobs"]["publish"]["steps"][3]["shell"] = "bash {0}"
    yield "override floor shell", copy

    history = '--os-releases "$RUNNER_TEMP/os-history"'
    for label, index, old, new in (
        ("comment backslash", 3, '/trust"\n', '/trust" # note \\\nexit 1\n'),
        ("redirect target", 3, "/root-ca.pem", "/other.pem"),
        ("redirect space", 3, '>"', '> "'),
        ("commit spacing", 3, "rev-list -n", "rev-list  -n"),
        ("NBSP", 5, "python3 ", "python3\u00a0"),
        ("duplicate inventory", 8, history, history + ' --os-releases "$RUNNER_TEMP/trust"'),
        ("argument value", 5, history, '--os-releases "$RUNNER_TEMP/trust"'),
        ("script comment", 5, "python3", "# verify this candidate\npython3"),
    ):
        copy = deepcopy(source)
        step = copy["jobs"]["publish"]["steps"][index]
        step["run"] = step["run"].replace(old, new, 1)
        yield label, copy
    for label, old, new in (
        ("disjunction", "&&", "||"), ("inequality", "==", "!="),
        ("drop negation", "!cancelled()", "cancelled()"),
        ("compact predicate", " == ", "=="), ("respaced predicate", " == ", "   ==  "),
    ):
        copy = deepcopy(source)
        job = copy["jobs"]["publish"]
        job["if"] = job["if"].replace(old, new, 1)
        yield label, copy


class LayoutDumper(yaml.SafeDumper):
    def represent_str(self, value: str) -> yaml.ScalarNode:
        style = self.default_style
        if "needs.tests.result" in value:
            style = ">"
        elif "\n" in value:
            style = "|"
        return self.represent_scalar("tag:yaml.org,2002:str", value, style=style)


LayoutDumper.add_representer(str, LayoutDumper.represent_str)


def accepted(source: dict) -> Iterator[tuple[str, str]]:
    # Re-emit parsed data so no case depends on the checked-in YAML layout.
    def dump(**options) -> str:
        return yaml.dump(source, Dumper=LayoutDumper, width=200, **options)

    base = dump()
    yield "literal-strip-folded-strip", base
    for label, old, new in (("literal-clip", "|-\n", "|\n"), ("folded-clip", ">-\n", ">\n")):
        assert old in base
        yield label, base.replace(old, new)
    yield "key-order", yaml.dump(
        dict(reversed(source.items())), Dumper=LayoutDumper, sort_keys=False, width=200
    )
    yield "yaml-comment", "# Release workflow\n" + base
    yield "single-quotes", dump(default_style="'")
    yield "double-quotes", dump(default_style='"')
    yield "indentation", dump(indent=4)
    assert "\n    - " in base
    yield "blank-lines", base.replace("\n    - ", "\n\n    - ")
    copy = deepcopy(source)
    copy["jobs"]["publish"]["steps"][5]["run"] += "\n\n"
    yield "trailing-newlines", yaml.dump(copy, Dumper=LayoutDumper)


def check_update_guard(root: Path) -> None:
    """Run even the unguarded parent CLI only against a disposable golden."""
    tool = root / "tests/lib/kernel_workflow_snapshot.py"
    workflow = root / ".github/workflows/kernel-release.yml"
    golden = root / "tests/golden" / GOLDEN.name
    for path in (tool, workflow, golden):
        path.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(TESTS / "lib" / tool.name, tool)
    shutil.copyfile(SOURCE, workflow)
    command = [sys.executable, "-B", str(tool)]
    for label in ("missing", "empty"):
        if label == "empty":
            golden.touch()
        result = subprocess.run(command, capture_output=True, text=True, timeout=10, check=False)
        assert result.returncode == 1 and "missing or empty" in result.stderr, result.stderr
        print(f"{label} golden: REJECT")
    golden.write_text("sentinel")
    for ci, actions in (("false", ""), ("", "0"), ("true", "true")):
        result = subprocess.run(
            [*command, "--update"], env={**os.environ, "CI": ci, "GITHUB_ACTIONS": actions},
            capture_output=True, text=True, timeout=10, check=False,
        )
        assert result.returncode == 1 and "refusing --update" in result.stderr, result.stderr
        assert golden.read_text() == "sentinel"
        print(f"--update CI={ci!r} GITHUB_ACTIONS={actions!r}: REJECT")


def exercise(directory: Path) -> None:
    with TemporaryDirectory() as scratch:
        check_update_guard(Path(scratch))
    source = json.loads(GOLDEN.read_text())
    path = directory / "kernel-release.yml"
    path.touch(exist_ok=False)  # Never overwrite a real workflow.
    script = TESTS / "workflow-security-contract.test.sh"

    def check(label: str, text: str, expected: int) -> None:
        path.write_text(text)
        result = subprocess.run(
            ["bash", str(script)], env={**os.environ, "WORKFLOWS_DIR": str(directory)},
            capture_output=True, text=True, timeout=10, check=False,
        )
        assert result.returncode == expected, (label, result.stdout, result.stderr)
        if expected:
            assert "snapshot mismatch at $." in result.stderr and UPDATE in result.stderr, result.stderr
        else:
            assert "contract: PASS" in result.stdout
        print(f"{label:42} {'REJECT' if expected else 'ACCEPT'}")

    for label, copy in rejected(source):
        assert copy != source, f"ineffective mutation: {label}"
        check(label, yaml.safe_dump(copy), 1)
    for label, text in accepted(source):
        check(label, text, 0)
        (directory / f"{label}.accepted").write_text(text)


if __name__ == "__main__":
    if len(sys.argv) == 1:
        with TemporaryDirectory() as scratch:
            exercise(Path(scratch))
    else:
        exercise(Path(sys.argv[1]))
