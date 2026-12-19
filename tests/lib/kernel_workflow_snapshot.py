"""Pin the complete release workflow, including literal script and predicate text."""

import json
import os
import sys
from difflib import unified_diff
from pathlib import Path
from typing import Final, TypeAlias

import yaml

Tree: TypeAlias = str | list["Tree"] | dict[str, "Tree"]
TESTS: Final = Path(__file__).resolve().parents[1]
GOLDEN: Final = TESTS / "golden/kernel-release.workflow.json"
SOURCE: Final = TESTS.parent / ".github/workflows/kernel-release.yml"
UPDATE: Final = "python3 tests/lib/kernel_workflow_snapshot.py --update"


class WorkflowLoader(yaml.BaseLoader):
    """Keep 'on' literal like the security suite, but never discard duplicate keys."""

    def construct_mapping(self, node: yaml.MappingNode, deep: bool = False) -> Tree:
        mapping = super().construct_mapping(node, deep=deep)
        if len(mapping) != len(node.value):
            raise yaml.YAMLError(f"duplicate workflow key near {node.start_mark}")
        return mapping


def normalize(value: Tree, path: tuple[str | int, ...] = ()) -> Tree:
    # Keys named "run" or "if" inside env or with are data, not executable fields.
    match value:
        case str():
            match path:
                case ("jobs", _, "if") | ("jobs", _, "steps", int(), "run" | "if"):
                    return value.rstrip("\n")
            return value
        case list():
            return [normalize(item, (*path, i)) for i, item in enumerate(value)]
        case dict():
            return {key: normalize(item, (*path, key)) for key, item in value.items()}


def load_workflow(path: Path) -> Tree:
    return normalize(yaml.load(path.read_text(), Loader=WorkflowLoader))


def render(value: Tree) -> str:
    return json.dumps(value, indent=2, sort_keys=True)


def first_difference(before: Tree, after: Tree, path: str = "$") -> str:
    match before, after:
        case dict(), dict():
            for key in sorted(before.keys() | after.keys()):
                if key not in before or key not in after:
                    sign = "+" if key in after else "-"
                    return f"{path}.{key}\n{sign} {render((after if key in after else before)[key])}"
                if before[key] != after[key]:
                    return first_difference(before[key], after[key], f"{path}.{key}")
        case list(), list():
            for index, (left, right) in enumerate(zip(before, after)):
                if left != right:
                    return first_difference(left, right, f"{path}[{index}]")
            return f"{path}[{min(len(before), len(after))}]\n- length {len(before)}\n+ length {len(after)}"
    left = before if isinstance(before, str) else render(before)
    right = after if isinstance(after, str) else render(after)
    diff = unified_diff(left.split("\n"), right.split("\n"), "snapshot", "workflow", lineterm="")
    return path + "\n" + "\n".join(diff)


def check_snapshot(workflow: Tree) -> None:
    if not GOLDEN.is_file() or not GOLDEN.stat().st_size:
        raise SystemExit(f"kernel release snapshot missing or empty: {GOLDEN}")
    expected = json.loads(GOLDEN.read_text())
    if expected != workflow:
        raise SystemExit(
            f"kernel-release.yml snapshot mismatch at {first_difference(expected, workflow)}\n"
            "Only run and if allow different trailing newlines. For an intentional change, "
            f"regenerate locally and review the snapshot in the same PR:\n{UPDATE}"
        )


if __name__ == "__main__":
    if sys.argv[1:] == ["--update"]:
        if os.environ.get("CI") or os.environ.get("GITHUB_ACTIONS"):
            sys.exit("refusing --update: CI or GITHUB_ACTIONS is set; regenerate locally")
        current = load_workflow(SOURCE)
        GOLDEN.parent.mkdir(exist_ok=True)
        GOLDEN.write_text(render(current) + "\n")
    elif len(sys.argv) == 1:
        check_snapshot(load_workflow(SOURCE))
    else:
        sys.exit("usage: kernel_workflow_snapshot.py [--update]")
