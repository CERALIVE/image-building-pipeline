"""Offline selector checks. Pass --replay separately in a clone with PR #354 objects."""

import contextlib
import io
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "ci/affected-tests.py"
sys.path.insert(0, str(ROOT / "ci"))
from affected_git import Changes, REGISTRY, Tree, git
from affected_index import Target, select

BAD = "915782bed5c8a1a28687f5799cc7279925486ec0"
FIX = "8b2ef2dc45b72d262795b01e480e9aff2e220cc2"
BASE = "e145c277964234907115aadc82382efb8499cb9b^"
EXPECTED = [
    Target("tests/variant-contract.bats",
           "kernel_source: the pinned patches commit is the next hardware-candidate series tip"),
    Target("tests/variant-contract.bats", "build-kernel: the DRY_RUN plan names every pinned coordinate"),
    Target("tests/image-route.bats", "image artifact stream contracts need no privileged tools"),
    Target("tests/capsule-producer.bats",
           "host capsule producer uses fixture HTTPS and original archive authentication"),
]


def mini(**extra: str) -> Tree:
    files = {REGISTRY: "", **extra}
    for path, title in EXPECTED:
        files[path] = files.get(path, "") + f'@test "{title}" {{\n  true\n}}\n'
    for path in files:
        if path.startswith("tests/"):
            kind, role = ("fixture", "not-executed")
            if path.endswith(".bats"):
                kind, role = "bats", "default-bats"
            elif path.endswith((".py", ".bash")):
                kind, role = "helper", "invoked-by-suite"
            files[REGISTRY] += f"{path}\t{kind}\tunit\t{role}\tmini\n"
    files["tests/setup.sh"] = "#!/bin/sh\n"
    files[REGISTRY] += "tests/setup.sh\ttool\tsupport\tdefault-fixture\tsetup\n"
    return Tree(files, {"tests/setup.sh"}, Changes())


class Selection(unittest.TestCase):
    def test_only_complete_scalars_not_prose_or_shell_expressions(self) -> None:
        changes = Changes()
        changes.add_line("old", 'example("old", "package_version: 7.0-1")')
        changes.add_line("new", 'KERNEL_SOURCE_PACKAGE_VERSION=$(exit 1)')
        changes.add_line("old", '{"patches_commit":"' + "b" * 40 + '"}')
        changes.add_line("new", "  patches_commit: " + "a" * 40)
        self.assertEqual(changes.literals, {"b" * 40: "old", "a" * 40: "new"})

    def test_no_literal_priority(self) -> None:
        for path in ("manifests/families/rk3588.yaml",
                     "tests/manifests/fixtures/production-baseline/new.params"):
            tree = mini()
            tree.changes.paths.add(path)
            self.assertEqual(list(select(tree).matches), EXPECTED)

    def test_exact_old_and_new_literals_through_wrapper(self) -> None:
        tree = mini(**{
            "tests/check.bats": """
@test "old" {
  python3 "${BATS_TEST_DIRNAME}/called.py"
}
@test "new 1:2.3+4~rc-2" { true; }
@test "near misses" { echo 1:2.3+4~rc-20 1:2X3+4~rc-2 7.0-12; }
""",
            "tests/called.py": "version = '7.0-1'",
        })
        tree.changes.add_line("old", "package_version: '7.0-1' # comment")
        tree.changes.add_line("new", 'KERNEL_SOURCE_PACKAGE_VERSION="1:2.3+4~rc-2"')
        matches = select(tree).matches
        self.assertEqual(list(matches), EXPECTED + [
            Target("tests/check.bats", "old"), Target("tests/check.bats", "new 1:2.3+4~rc-2")])
        self.assertIn("old literal 7.0-1 via tests/called.py", list(matches.values())[-2])
        self.assertIn("new literal 1:2.3+4~rc-2", list(matches.values())[-1])

    def test_data_to_called_script_and_deleted_input(self) -> None:
        tree = mini(**{
            "tests/read.bats": """
@test "data" { bash "$BATS_TEST_DIRNAME/../ci/read.sh"; }
@test "deleted" { cat "${TESTS_DIR}/old.txt"; }
@test "other" { true; }
""",
            "ci/read.sh": 'cat "$REPO_ROOT/tests/data.txt"',
            "tests/data.txt": "example",
        })
        tree.changes.paths.update(["tests/data.txt", "tests/old.txt"])
        self.assertEqual(set(select(tree).matches), {
            Target("tests/read.bats", "data"), Target("tests/read.bats", "deleted")})

    def test_shared_load_widens_and_reports(self) -> None:
        tree = mini(**{"tests/lib/h.bash": "true",
                       "tests/use.bats": 'load lib/h\n@test "a" { :; }\n@test "b" { :; }'})
        tree.changes.paths.add("tests/lib/h.bash")
        plan = select(tree)
        self.assertEqual(list(plan.matches), [Target("tests/use.bats")])
        self.assertIn("whole file: tests/use.bats", plan.notices)

    def test_unknown_input_never_clean(self) -> None:
        tree = mini()
        tree.changes.paths.add("unmapped")
        plan = select(tree)
        self.assertFalse(plan.matches)
        self.assertIn("no known reader: unmapped", plan.notices)

    def test_stale_title_and_duplicate_registry_row(self) -> None:
        tree = mini()
        tree.files[EXPECTED[0].path] = '@test "replacement" { true; }'
        tree.files[REGISTRY] += next(
            line for line in tree.files[REGISTRY].splitlines(True) if line.startswith(EXPECTED[3].path + "\t"))
        tree.changes.add_line("new", "KERNEL_SOURCE_PATCHES_COMMIT=" + "f" * 40)
        plan = select(tree)
        self.assertEqual(list(plan.matches), [EXPECTED[2]])
        self.assertIn("registry drift: tests/capsule-producer.bats", plan.notices)
        self.assertIn("stale or missing: " + EXPECTED[0].label(), plan.notices)

    def test_sequential_runner_stops_on_failure_and_never_runs_other_rows(self) -> None:
        execute = runpy.run_path(str(CLI))["execute"]
        with tempfile.TemporaryDirectory() as directory, contextlib.chdir(directory):
            Path("tests").mkdir()
            scripts = {
                "bats": """if [ "$1" = --count ]; then echo 1; exit; fi
echo "$2" >> order
exit 7""",
                "tests/mpp-dev-runtime-contract.test.sh": "echo shell >> order",
                "tests/unsafe.sh": "echo unsafe >> order",
                "run-tests": "echo full >> order",
                "dpkg-deb": "exit 1", "dpkg-checkbuilddeps": "exit 1",
            }
            for name, body in scripts.items():
                Path(name).write_text("#!/bin/sh\n" + body + "\n")
                Path(name).chmod(0o755)
            with patch.dict(os.environ, PATH=directory + os.pathsep + os.environ["PATH"]):
                with contextlib.redirect_stdout(io.StringIO()):
                    rc = execute([Target("tests/unsafe.sh"),
                                  Target("tests/mpp-dev-runtime-contract.test.sh"), *EXPECTED])
            self.assertEqual(rc, 7)
            shell, pattern = Path("order").read_text().splitlines()
            self.assertEqual(shell, "shell")
            self.assertRegex(EXPECTED[0].title, pattern)
            self.assertIsNone(re.search(pattern, "extra " + EXPECTED[0].title))
            self.assertIsNone(re.search(pattern, EXPECTED[0].title + " extra"))


class Replay(unittest.TestCase):
    def test_zero_change_is_incomplete(self) -> None:
        result = subprocess.run(
            [sys.executable, "-I", str(CLI), "--base", BAD, "--head", BAD],
            text=True, stdout=subprocess.PIPE, check=False)
        self.assertEqual(result.returncode, 2)
        self.assertIn("INCOMPLETE SELECTION: no matching tests", result.stdout)

    def test_failed_head_against_pre_bump_parent(self) -> None:
        with contextlib.chdir(ROOT):
            fixed = git("diff", "--name-only", BAD, FIX).decode().splitlines()
            output = subprocess.check_output(
                [sys.executable, "-I", str(CLI), "--base", BASE, "--head", BAD], text=True)
        self.assertEqual(fixed, ["tests/capsule_producer_test.py", "tests/image_route_test.py",
                                 "tests/variant-contract.bats"])
        lines = output.splitlines()[1:5]
        self.assertEqual([line.split(" <- ")[0] for line in lines], [t.label() for t in EXPECTED])
        for line in lines[:2]:
            self.assertIn("old literal bc7e44fa35d3eded23567dd48e65f6dc799f4b34", line)
        self.assertIn("old literal 7.2.0-ceralive9 via tests/image_route_test.py", lines[2])
        self.assertIn("old literal 7.2.0-ceralive9 via tests/capsule_producer_test.py", lines[3])
        self.assertIn("new literal 60101cd43be6c622a627246a75c259e0eeb171eb", output)
        self.assertIn("tests/mpp-dev-runtime-contract.test.sh <-", output)


if __name__ == "__main__":
    suite = Replay if sys.argv[1:] == ["--replay"] else Selection
    unittest.main(argv=[sys.argv[0], suite.__name__])
