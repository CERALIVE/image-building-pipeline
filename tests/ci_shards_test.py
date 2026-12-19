"""Offline CI contract: use a private runner copy with only inert test files."""

import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
VERIFY = "ci/reconcile-shards.py"
TABLE = "tests/ci-shards.tsv"
REGISTRY = "tests/registry.tsv"
FLAGS = [f"CERALIVE_RUN_REAL_{name}_CONTRACT" for name in
         ("AVAHI", "RAUC", "KERNEL_STAGE", "PRIVILEGE_DROP")]


def workflow_contract() -> None:
    jobs = yaml.safe_load((ROOT / ".github/workflows/v2-ci.yml").read_text())["jobs"]
    bats = jobs["bats"]
    gate = jobs["v2-ci-summary"]
    assert bats["strategy"] == {"fail-fast": False, "matrix": {"shard": [1, 2, 3, 4]}}
    assert bats["needs"] == ["changes", "schema-validate"]
    code_only = "needs.changes.outputs.code == 'true'"
    assert bats["if"] == code_only
    for job in (bats, gate):
        assert not job.get("continue-on-error")
        assert not any(step.get("continue-on-error") for step in job["steps"])
    run, watcher, upload = bats["steps"][-3:]
    assert "if" not in run and "if" not in upload
    assert run["env"]["CERALIVE_CI_SHARD"] == "${{ matrix.shard }}"
    assert run["run"].strip().endswith("./run-tests")
    assert all(f"{flag}=required" in run["run"] for flag in FLAGS)
    assert watcher["run"] == "python3 ci/upstream-watch.py --self-test"
    assert upload["uses"].startswith("actions/upload-artifact@")
    assert upload["with"]["path"] == "${{ runner.temp }}/completed.tsv"
    assert upload["with"]["name"] == "completed-${{ github.run_attempt }}-${{ matrix.shard }}"
    assert upload["with"]["if-no-files-found"] == "error"
    assert gate["name"] == "v2 Pipeline CI summary" and gate["if"] == "always()"
    assert set(gate["needs"]) == {
        "changes", "shellcheck", "schema-validate", "bats", "edid-conformance",
        "size-gate", "addon-publish", "build-matrix", "qemu",
    }
    check, checkout, download, verify = gate["steps"]
    assert "if" not in check and check["env"]["DEPS"] == "${{ toJSON(needs) }}"
    assert all(step["if"] == code_only for step in (checkout, download, verify))
    assert checkout["uses"].startswith("actions/checkout@")
    assert download["uses"].startswith("actions/download-artifact@")
    assert download["with"] == {"pattern": "completed-${{ github.run_attempt }}-*",
                                "path": "${{ runner.temp }}/receipts", "merge-multiple": False}
    assert verify["run"] == 'python3 -I ci/reconcile-shards.py "$RUNNER_TEMP/receipts"'

    for event, code, result, accepted in (
        ("pull_request", "true", "success", True), ("push", "true", "success", True),
        ("pull_request", "false", "skipped", True), ("push", "false", "skipped", False),
        ("pull_request", "true", "skipped", False), ("push", "true", "cancelled", False),
        ("pull_request", "true", "failure", False), ("pull_request", "", "success", False),
    ):
        deps = {name: {"result": "skipped" if code == "false" else "success"}
                for name in gate["needs"]}
        deps["changes"] = {"result": "success", "outputs": {"code": code}}
        deps["bats"]["result"] = result
        probe = subprocess.run(["bash", "-ec", check["run"]], capture_output=True,
                               env={"PATH": os.environ["PATH"], "DEPS": json.dumps(deps),
                                    "GITHUB_EVENT_NAME": event}, timeout=10)
        assert (probe.returncode == 0) == accepted, (event, code, result, probe.stderr)


def partition_contract() -> None:
    # Exercise the actual table, not only the miniature registry below.
    suites = []
    for shard in "1234":
        output = subprocess.check_output(["python3", "-I", VERIFY, "--select", shard],
                                         cwd=ROOT, timeout=10, text=True)
        suites.append([line.split("\t")[1] for line in output.splitlines()])
    assert suites[1] == ["tests/rk3588-ab-contract.bats"]
    assert suites[3].index("tests/fetch-debs-apt-sandbox.test.sh") < suites[3].index(
        "tests/apt-first-party-origin.test.sh")
    listing = subprocess.check_output(["./run-tests", "--list"], cwd=ROOT, timeout=10, text=True)
    assert sorted(path for group in suites for path in group) == sorted(
        line.split("\t")[1] for line in listing.splitlines())


def receipt_contract(root: Path) -> None:
    for source, target in (("run-tests", "runner"), (VERIFY, VERIFY),
                           ("lib/shared/args-lib.sh", "lib/shared/args-lib.sh")):
        (root / target).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(ROOT / source, root / target)
    (root / "tests").mkdir()
    fixture = "tests/generate-dev-rauc-pki.sh"
    tail = ["tests/real-avahi-hostname-contract.sh", "tests/rauc-rollback.sh",
            "tests/real-rauc-contract.sh", "tests/real-rauc-cleanup-contract.test.sh"]
    embedded = ["tests/kernel-stage-real.test.sh", "tests/mkosi-package-staging.test.sh"]
    groups = [["a.bats", "b.bats"], ["c.bats"], ["d.sh", *embedded], ["e.sh", "f.sh"]]
    table = "".join(f"{i}\t{path}\n" for i, paths in enumerate(groups, 1) for path in paths)
    (root / TABLE).write_text(table)
    roles = {fixture: "default-fixture", **dict.fromkeys(tail, "opt-in")}
    roles[tail[1]] = "default-mock"
    for paths in groups:
        for path in paths:
            roles[path] = "default-bats" if path.endswith(".bats") else "default-shell"
    registry = "".join(f"{p}\t{k.removeprefix('default-')}\tunit\t{k}\tstub\n"
                       for p, k in roles.items())
    (root / REGISTRY).write_text(registry)
    for path in roles:
        stub = root / path
        stub.write_text(f"""#!/bin/bash
set -eu
[[ ! -v CERALIVE_CI_SHARD ]]
[[ {path} != tests/rauc-rollback.sh || ${{CERALIVE_ROLLBACK_MODE-}} == mock ]]
[[ {path} != "${{FAIL_FILE-}}" ]] || exit 17
echo {path} >> trace
""")
        stub.chmod(0o755)
    (root / "bats").write_text("""#!/bin/bash
set -eu
if [[ $1 == --version ]]; then echo 'Bats stub'; exit; fi
if [[ $1 == --count ]]; then shift; echo "$((2 * $#))"; exit; fi
for file in "$@"; do "$file"; done
""")
    (root / "bats").chmod(0o755)
    env = {"PATH": f"{root}:{os.environ['PATH']}", "BATS_JOBS": "1",
           "GITHUB_RUN_ATTEMPT": "2", "GITHUB_RUN_ID": "123", "GITHUB_SHA": "a" * 40,
           "RUNNER_TEMP": str(root), **dict.fromkeys(FLAGS, "required")}
    verify = ["python3", "-I", VERIFY, "receipts"]

    def invoke(args: list[str], status: int = 0, **changes: str) -> str:
        result = subprocess.run(args, cwd=root, env={**env, **changes},
                                capture_output=True, text=True, timeout=10)
        assert result.returncode == status, (args, changes, result)
        return result.stdout

    for invalid in ("", "0", "5", "01", "1/4", "abc"):
        invoke(["./runner"], 1, CERALIVE_CI_SHARD=invalid)
    for flag in FLAGS:
        invoke(["./runner"], 1, CERALIVE_CI_SHARD="1", **{flag: "skip"})
    listing = invoke(["./runner", "--list"], CERALIVE_CI_SHARD="2")
    assert listing == ("bats\ta.bats\nbats\tb.bats\nbats\tc.bats\nshell\td.sh\n"
                       f"shell\t{embedded[0]}\nshell\t{embedded[1]}\nshell\te.sh\nshell\tf.sh\n")
    assert not (root / "trace").exists() and not (root / "completed.tsv").exists()

    # No selector: all shells, all Bats, then the tail, without a receipt.
    output = invoke(["./runner"])
    assert "[shell 1/5] d.sh" in output and "[shell 5/5] f.sh" in output
    assert "6 tests in 3 files" in output
    assert (root / "trace").read_text().splitlines() == [
        fixture, "d.sh", *embedded, "e.sh", "f.sh", "a.bats", "b.bats", "c.bats", *tail,
    ]
    (root / "trace").unlink()
    assert not (root / "completed.tsv").exists()
    (root / "d.sh").chmod(0o644)
    invoke(["./runner"], 1, CERALIVE_CI_SHARD="1")
    (root / "d.sh").chmod(0o755)
    assert not (root / "trace").exists()

    for i, paths in enumerate(groups, 1):
        folder = root / "receipts" / f"completed-2-{i}"
        folder.mkdir(parents=True)
        output = invoke(["./runner"], CERALIVE_CI_SHARD=str(i), RUNNER_TEMP=str(folder))
        if i == 1:
            assert "4 tests in 2 files" in output and "[shell " not in output
        if i == 4:
            assert "[shell 2/2] f.sh" in output and " tests in " not in output
        expected = [fixture, *paths, *(tail if i == 4 else [])]
        assert (root / "trace").read_text().splitlines() == expected
        (root / "trace").unlink()
        if i == 3:
            invoke(verify, 1)  # missing fourth leg
    invoke(verify)
    # Mutate all three inputs together: a matching receipt must not excuse drift.
    third = root / "receipts/completed-2-3/completed.tsv"
    original = third.read_text()
    accepted: list[str] = []

    def check_drift(path: str) -> None:
        result = subprocess.run(verify, cwd=root, env=env, capture_output=True, timeout=10)
        if result.returncode == 0:
            accepted.append(path)
        else:
            assert result.returncode == 1 and path.encode() in result.stderr, result

    for path in embedded:
        (root / REGISTRY).write_text(registry.replace(
            f"{path}\tshell\tunit\tdefault-shell", f"{path}\tshell\tunit\topt-in"))
        (root / TABLE).write_text(table.replace(f"3\t{path}\n", ""))
        third.write_text(original.replace(f"default-shell\t{path}\n", ""))
        check_drift(path)
    (root / "tests/link.sh").symlink_to("kernel-stage-real.test.sh")
    for alias in ("tests/./kernel-stage-real.test.sh", "tests//kernel-stage-real.test.sh",
                  "tests/../tests/kernel-stage-real.test.sh", "tests/link.sh"):
        (root / REGISTRY).write_text(registry + f"{alias}\tshell\tunit\tdefault-shell\tstub\n")
        (root / TABLE).write_text(table + f"3\t{alias}\n")
        third.write_text(original + f"default-shell\t{alias}\n")
        check_drift(alias)
    assert not accepted, f"accepted missing or aliased contracts: {accepted}"
    (root / REGISTRY).write_text(registry)
    (root / TABLE).write_text(table)
    third.write_text(original)
    extra = root / "receipts/completed-2-1/extra"
    extra.touch()
    invoke(verify, 1)
    extra.unlink()
    receipt = root / "receipts/completed-2-4/completed.tsv"
    good = receipt.read_text()
    for bad in ("", good.replace("123\t2\t", "123\t1\t"), good.replace("123\t", "999\t"),
                good.replace("a" * 40, "b" * 40), good.replace("e.sh", "f.sh"),
                good.replace("e.sh", "d.sh"), good + "default-shell\textra.sh\n",
                good.replace(f"default-fixture\t{fixture}\n", ""),
                good.removesuffix(f"opt-in\t{tail[-1]}\n")):
        receipt.write_text(bad)
        invoke(verify, 1)
    receipt.write_text(good)
    for shard, failure in (("1", fixture), ("1", "b.bats"), ("4", "f.sh"), ("4", tail[-1])):
        invoke(["./runner"], 17, CERALIVE_CI_SHARD=shard, FAIL_FILE=failure)
        assert not (root / "completed.tsv").exists()
    for bad in (table + "1\ta.bats\n", table + "1\tunknown\n", table.replace("3\t", "4\t")):
        (root / TABLE).write_text(bad)
        invoke(["python3", "-I", VERIFY, "--select", "1"], 1)
    (root / TABLE).write_text(table)
    (root / "new.sh").touch()
    (root / REGISTRY).write_text(registry + "new.sh\tshell\tunit\tdefault-shell\tnew\n")
    invoke(verify, 1)
    invoke(["python3", "-I", VERIFY, "--select", "1"], 1)


if __name__ == "__main__":
    workflow_contract()
    partition_contract()
    with tempfile.TemporaryDirectory() as scratch:
        receipt_contract(Path(scratch))
    print("CI shard contract: PASS")
