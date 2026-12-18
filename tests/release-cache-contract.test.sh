#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
REPO="${PIPELINE_DIR}"
WORKFLOW="${WORKFLOW:-${REPO}/.github/workflows/release-candidate-build.yml}"
RELEASE_DOC="${REPO}/docs/RELEASE-PROCESS.md"
R2_PUBLISHER="${REPO}/ci/publish-immutable-r2-pair.sh"

python3 - "${WORKFLOW}" <<'PY'
from pathlib import Path
import os
import subprocess
import sys
import tempfile

import yaml

workflow_path = Path(sys.argv[1])
workflow = yaml.load(workflow_path.read_text(), Loader=yaml.BaseLoader)
candidate = workflow["jobs"]["candidate"]
steps = candidate["steps"]

assert candidate["runs-on"] == {
    "group": "image-builder", "labels": ["self-hosted", "ceralive-image-builder"],
}
assert workflow["permissions"]["contents"] == "read"
assert workflow["on"] == {"workflow_call": ""}
assert "concurrency" not in workflow, "the caller owns release concurrency"
caller = yaml.load((workflow_path.parent / "release.yml").read_text(), Loader=yaml.BaseLoader)
assert caller["on"] == {"push": {"branches": ["release/**"], "tags": ["v*"]}}
assert caller["permissions"] == {"contents": "read"}
assert caller["concurrency"] == {
    "group": "${{ github.workflow }}-${{ github.ref }}", "cancel-in-progress": "false",
}
assert caller["jobs"] == {"candidate": {
    "uses": "CERALIVE/image-building-pipeline/.github/workflows/release-candidate-build.yml@master",
    "secrets": "inherit",
}}
boards = candidate["strategy"]["matrix"]["board"]
assert boards == ["rock-5b-plus", "orange-pi-5-plus"]
assert candidate["strategy"]["fail-fast"] == "false"
assert candidate["env"]["CERALIVE_RELEASE_BOARD"] == "${{ matrix.board }}"
assert any(step.get("uses") == "actions/checkout@v7" for step in steps)
assert any(step.get("name") == "Materialize release trust inputs" for step in steps)
CANDIDATE_BUILD_RUN = (
    "set -euo pipefail\n"
    './build "${CERALIVE_RELEASE_BOARD}" --release 2>&1 | tee "${RUNNER_TEMP}/candidate-build.log"\n'
)
assert any(
    step.get("name") == "Build exact production candidate"
    and step.get("run") == CANDIDATE_BUILD_RUN
    and step.get("env", {}).get("CERALIVE_BUILD_MODE") == "production"
    for step in steps
)

# A self-hosted runner has no ambient job budget, so the candidate job must
# carry its own. Without it a wedged build holds the only image builder
# indefinitely, and nothing in the workflow ever reports it.
assert "timeout-minutes" in candidate, (
    "BUG: the release candidate job has no timeout; a hung build holds the self-hosted runner forever"
)
assert 0 < int(candidate["timeout-minutes"]) <= 360
assert any(step.get("id") == "upload" and step.get("uses") == "actions/upload-artifact@v7" for step in steps)
assert "realhw" not in workflow["jobs"], (
    "BUG: the automated real-HW flashing gate was removed; images are hand-tested before a manual release"
)

import time
cur = time.strftime("%Y.%-m", time.gmtime())
version_step = next(s for s in steps if s.get("name") == "Resolve OS release version")
assert version_step["env"]["OS_RELEASE_VERSION"] == "${{ vars.CERALIVE_OS_RELEASE_VERSION }}"
assert steps.index(version_step) < next(
    i for i, s in enumerate(steps) if s.get("name") == "Materialize release trust inputs"
)
repo = workflow_path.resolve().parents[2]
checkout = next(s for s in steps if s.get("uses") == "actions/checkout@v7")
assert checkout["with"]["fetch-depth"] == "0"
equality = steps[steps.index(checkout) + 1]
with tempfile.TemporaryDirectory() as scratch:
    source = Path(scratch) / ".github/workflows/release-candidate-build.yml"
    source.parent.mkdir(parents=True)
    source.write_text(workflow_path.read_text())
    git_env = {**os.environ, "GIT_MASTER": "1"}

    def git(*args: str) -> str:
        return subprocess.run(
            ["git", *args], cwd=scratch, env=git_env, check=True, capture_output=True,
            text=True, timeout=10,
        ).stdout.strip()

    def commit(message: str) -> str:
        git("add", "--", str(source))
        git("-c", "user.name=Contract", "-c", "user.email=contract@example.invalid",
            "commit", "-qm", message)
        return git("rev-parse", "HEAD")

    git("init", "-q")
    original = commit("workflow selected by Actions")
    git("update-ref", "refs/remotes/origin/master", original)
    source.write_text(source.read_text() + "\n# later master build change\n")
    advanced = commit("master after runner queueing")
    source.unlink()
    no_workflow = commit("no reusable workflow")

    for label, caller_sha, job_sha, master, expected in (
        ("unchanged", original, original, original, 0),
        ("master advanced; matching proof", original, original, advanced, 0),
        ("master advanced; mismatched proof", advanced, original, advanced, 1),
        ("tag chose a new recipe", original, advanced, advanced, 1),
        ("no selected revision", original, "", original, 1),
        ("selected revision not a SHA", original, "origin/master", original, 1),
        ("unavailable revision", original, "1" * 40, original, 1),
        ("absent workflow at both revisions", no_workflow, no_workflow, no_workflow, 1),
    ):
        git("update-ref", "refs/remotes/origin/master", master)
        step_env = {
            name: job_sha if expr == "${{ job.workflow_sha }}" else expr
            for name, expr in equality.get("env", {}).items()
        }
        result = subprocess.run(["bash", "-c", equality["run"]], cwd=scratch,
                                env={**git_env, **step_env, "GITHUB_SHA": caller_sha},
                                capture_output=True, text=True, timeout=10)
        assert result.returncode == expected, (label, result)
        if label in ("master advanced; mismatched proof", "tag chose a new recipe"):
            assert "re-prove on a new release/** branch" in result.stdout, result
        print(f"workflow equality: {label}: exit={result.returncode}")
with tempfile.TemporaryDirectory() as tmp:
    output = Path(tmp) / "env"
    for ref, supplied, expected in (
        (f"refs/tags/v{cur}.99", "not-a-version", f"{cur}.99"),
        ("refs/heads/release/proof", f"{cur}.99", f"{cur}.99"),
        ("refs/heads/release/proof", f"{cur}.0", f"{cur}.0"),
        ("refs/heads/release/proof", "2020.1.1", False),
        ("refs/tags/v2020.1.1", "not-a-version", False),
        ("refs/heads/release/proof", "", None),
        ("refs/heads/release/proof", "not-a-version", None),
        ("refs/heads/release/proof", "v2026.10.99", None),
        ("refs/heads/release/proof", "2026.10.99\ninjected=value", None),
        ("refs/tags/v2026.10", "2026.10.99", None),
        ("refs/tags/v2026.10.99-beta", "2026.10.99", None),
    ):
        output.unlink(missing_ok=True)
        result = subprocess.run(
            ["bash", "-c", version_step["run"]], cwd=repo,
            env={**os.environ, "GITHUB_REF": ref, "OS_RELEASE_VERSION": supplied,
                 "GITHUB_ENV": str(output)},
            capture_output=True, text=True, timeout=10,
        )
        if expected is False:
            assert result.returncode == 1, (ref, supplied, result)
            assert not output.exists(), "past-month version wrote a GitHub environment entry"
        elif expected is None:
            assert result.returncode == 2, (ref, supplied, result)
            assert not output.exists(), "invalid version wrote a GitHub environment entry"
        else:
            assert result.returncode == 0, result
            assert output.read_text() == f"CERALIVE_OS_RELEASE_VERSION={expected}\n"
        print(f"version admission: ref={ref!r} input={supplied!r} exit={result.returncode}")

    rollback = next(s for s in steps if s.get("name") == "Build candidate-bound signed rollback probe")
    for board in boards:
        result = subprocess.run(
            ["bash", "-c", rollback["run"].split("mapfile -t roots", 1)[0]
             + '\nprintf "%s\\n" "${COMPATIBLE_STRING}"'],
            cwd=repo, env={**os.environ, "CERALIVE_RELEASE_BOARD": board},
            capture_output=True, text=True, timeout=10,
        )
        manifest = yaml.load((repo / f"manifests/boards/{board}.yaml").read_text(), Loader=yaml.BaseLoader)
        assert result.returncode == 0, result
        assert result.stdout == f"ceralive-{manifest['board_id']}\n"

trust = next(s for s in steps if s.get("name") == "Materialize release trust inputs")
assert trust["env"]["RAUC_RELEASE_PKI_TAR_B64"] == "${{ secrets.RAUC_RELEASE_PKI_TAR_B64 }}"
build = next(s for s in steps if s.get("name") == "Build exact production candidate")
assert build["env"]["CERALIVE_RAUC_PKI_DIR"] == "${{ runner.temp }}/release-pki"
assert build["env"]["RAUC_KEYRING_FILE"] == "${{ runner.temp }}/release-pki/root-ca.pem"
meta = next(s for s in steps if s.get("id") == "meta")
assert 'echo "artifact_name=${CERALIVE_RELEASE_BOARD}-${GITHUB_SHA}"' in meta["run"]
assert next(s for s in steps if s.get("id") == "upload")["with"]["name"] == "${{ steps.meta.outputs.artifact_name }}"

print("release workflow baseline characterization: PASS")
print(f"candidate=production {','.join(boards)} self-hosted builder")
print("artifact_upload=immutable candidate artifact for manual hardware testing")
PY

grep -Fq "test \"\${run_event}\" = push" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication does not reject non-push workflow events' >&2
  exit 1
}
grep -Fq "[[ \"\${run_branch}\" == release/* ]]" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication does not reject tag and non-release branch runs' >&2
  exit 1
}
grep -Fq "test \"\${run_workflow}\" = 'Release candidate build'" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication does not require the production release workflow' >&2
  exit 1
}
grep -Fq "actions/workflows/\${workflow_id}" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication does not resolve the workflow identity by database ID' >&2
  exit 1
}
grep -Fq "test \"\${workflow_path}\" = '.github/workflows/release.yml'" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication does not pin the release workflow file path' >&2
  exit 1
}
grep -Fq "compare/\${merge_sha}...master" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication does not prove the candidate commit is merged to master' >&2
  exit 1
}
grep -Fq "test \"\${hand_tested_raw_sha256}\" = \"\${expected_raw_sha}\"" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication does not gate on the operator-recorded hand-tested raw image SHA' >&2
  exit 1
}
grep -Fq "openssl x509 -in \"\${approved_root}\" -outform DER" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication does not pin the candidate to an approved production root' >&2
  exit 1
}
grep -Fq "rauc info --keyring \"\${approved_root}\"" "${RELEASE_DOC}" || {
  echo 'BUG: manual publication verifies RAUC with an artifact-supplied root' >&2
  exit 1
}

[[ -x "${R2_PUBLISHER}" ]] || {
  echo 'BUG: immutable R2 pair publisher is missing or not executable' >&2
  exit 1
}

python3 - "${RELEASE_DOC}" <<'PY'
from pathlib import Path
import sys

runbook = Path(sys.argv[1]).read_text()
operator = runbook.index("### Operator steps (today, until this is automated)")
block_start = runbook.index("```bash", operator)
block_end = runbook.index("```", block_start + len("```bash"))
publication = runbook[block_start:block_end]
helper = publication.index('"${publisher}" \\')
for required in (
    'compare/${merge_sha}...master',
    'test "${hand_tested_raw_sha256}" = "${expected_raw_sha}"',
    'rauc info --keyring "${approved_root}"',
    'sha256sum -c good.raucb.sha256',
    'git show "${merge_sha}:ci/publish-immutable-r2-pair.sh"',
):
    assert publication.index(required) < helper, f"proof must precede R2 helper: {required}"
assert '--bundle "${bundle}" --sidecar "${sha}"' in publication[helper:]
assert 'GIT_NO_REPLACE_OBJECTS=1 git show' in publication[:helper]
assert '--expected-sha256 "${approved_bundle_sha}"' in publication[helper:]
assert '--bucket "${R2_BUCKET}" --endpoint "${R2_ENDPOINT}"' in publication[helper:]
assert '--bundle-key "bundles/${channel}/${board}/${release_name}"' in publication[helper:]
assert "aws s3api put-object" not in publication, (
    "BUG: untested inline R2 writes bypass the immutable pair helper"
)
assert 'actions: ["GetObject", "PutObject"]' in runbook
assert "paths.objectPaths" in runbook
assert "Do not use a long-lived or prefix-scoped publication token" in runbook
assert "session token" in runbook
assert "no `DeleteObject`" in runbook
print("manual immutable R2 publication contract: PASS")
PY

python3 - "${WORKFLOW}" <<'PY'
from pathlib import Path
from hashlib import sha256
import os
from shutil import copy2
import subprocess
import sys
import tempfile

import yaml

workflow_path = Path(sys.argv[1])
raw_workflow = workflow_path.read_text()
workflow = yaml.load(raw_workflow, Loader=yaml.BaseLoader)
candidate = workflow["jobs"]["candidate"]
steps = candidate["steps"]
job_env = candidate.get("env", {})
assert job_env, "candidate job is missing release cache metadata"
assert job_env.get("DOCKER_CONTEXT") == "default", (
    "BUG: production candidate can inherit the interactive Docker Desktop context"
)
assert job_env.get("CERALIVE_RESOURCE_MEMINFO_FILE") == "/proc/meminfo", (
    "BUG: production candidate can inherit a synthetic host-memory probe"
)
assert job_env.get("CERALIVE_RUNNER_CLEANUP_IMAGE") == (
    "debian:trixie-20260623-slim@sha256:"
    "28de0877c2189802884ccd20f15ee41c203573bd87bb6b883f5f46362d24c5c2"
), "BUG: runner cleanup image is not pinned to the reviewed manifest digest"

def step_index(predicate):
    return next(index for index, step in enumerate(steps) if predicate(step))

def require_guard(step):
    condition = step.get("if", "")
    assert "github.event_name == 'push'" in condition, step
    assert "github.ref" in condition, step

meta_index = step_index(lambda step: step.get("id") == "cache-meta")
checkout_index = step_index(lambda step: step.get("uses") == "actions/checkout@v7")
pre_cleanup_index = step_index(
    lambda step: step.get("name") == "Remove stale generated runner paths before checkout"
)
resource_index = step_index(lambda step: step.get("name") == "Verify production builder resource budget")
setup_index = step_index(lambda step: step.get("uses") == "docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069")
builder_index = step_index(lambda step: step.get("uses") == "docker/build-push-action@c3c9e263c25d99ce0380d002d59b67737d91b0dc")
trust_index = step_index(lambda step: step.get("name") == "Materialize release trust inputs")
build_index = step_index(lambda step: step.get("name") == "Build exact production candidate")
census_index = step_index(lambda step: step.get("name") == "Enforce the build-log census")
preflash_index = step_index(lambda step: step.get("name") == "Verify uncompressed flash image")
rollback_probe_index = step_index(lambda step: step.get("name") == "Build candidate-bound signed rollback probe")
seal_index = step_index(lambda step: step.get("name") == "Seal candidate metadata")

# The census gate is only meaningful against a REAL production build log, which
# exists nowhere else — the PR gate is DRY_RUN=1 and never runs the image layers.
# So it must sit immediately after the build, and the build must not be able to
# hide a failure behind the tee that produces that log.
assert build_index < census_index
assert census_index < preflash_index < rollback_probe_index < seal_index
assert steps[preflash_index].get("continue-on-error", "false") == "false"
assert "if" not in steps[preflash_index]
preflash_run = steps[preflash_index]["run"]
assert "tests/preflash-verify.sh" in preflash_run
assert "set -euo pipefail" in preflash_run
assert '--image "${raws[0]}"' in preflash_run
assert 'stat -c %s "${raws[0]}"' in preflash_run
assert 'ceralive_min_media_bytes' in preflash_run
assert '(( raw_bytes <= profile_bytes ))' in preflash_run
assert '--target-size-bytes "${profile_bytes}"' in preflash_run
assert "*.raw.xz" not in preflash_run
census_run = steps[census_index]["run"]
assert "set -euo pipefail" in census_run
assert "./ci/check-build-log-census.py --expect-count 34 docs/build-log-census.md" in census_run
assert "./ci/check-build-log.sh --self-test" in census_run
assert './ci/check-build-log.sh "${RUNNER_TEMP}/candidate-build.log"' in census_run
assert "set -o pipefail" in steps[build_index]["run"] or "set -euo pipefail" in steps[build_index]["run"]
assert "tee " in steps[build_index]["run"]
restore_index = step_index(lambda step: step.get("uses") == "actions/cache/restore@v6")
save_index = step_index(lambda step: step.get("uses") == "actions/cache/save@v6")
bound_index = step_index(lambda step: step.get("name") == "Bound board-scoped mkosi cache")
post_cleanup_index = step_index(
    lambda step: step.get("name") == "Remove generated runner paths after job"
)

assert pre_cleanup_index < checkout_index < meta_index
assert meta_index < resource_index < setup_index < builder_index < trust_index < build_index
assert restore_index < trust_index < build_index < bound_index < save_index < post_cleanup_index

for cleanup_index in (pre_cleanup_index, post_cleanup_index):
    cleanup = steps[cleanup_index]
    cleanup_run = cleanup["run"]
    assert cleanup["env"]["CLEANUP_IMAGE"] == "${{ env.CERALIVE_RUNNER_CLEANUP_IMAGE }}"
    for required in (
        "docker run --rm --read-only --network none",
        "--cap-drop ALL --cap-add DAC_OVERRIDE",
        "--security-opt no-new-privileges",
        '--volume "${GITHUB_WORKSPACE}:/work"',
        '"${CLEANUP_IMAGE}"',
    ):
        assert required in cleanup_run, required
    # The deleted set comes from the single CERALIVE_GENERATED_CLEANUP_PATHS
    # declaration, expanded element by element with a literal-path guard, so a
    # widened or globbed entry fails the step instead of the workspace.
    assert cleanup["env"]["CLEANUP_PATHS"] == "${{ env.CERALIVE_GENERATED_CLEANUP_PATHS }}"
    assert 'targets+=("/work/${rel}")' in cleanup_run
    assert "refusing to delete non-literal path" in cleanup_run
    assert 'rm -rf -- "${targets[@]}"' in cleanup_run
    assert cleanup_run.count("rm -rf") == 1
    assert "chown" not in cleanup_run and "find " not in cleanup_run
    assert "rm -rf -- /work" not in cleanup_run
assert "if" not in steps[pre_cleanup_index]
assert steps[post_cleanup_index]["if"] == "${{ always() }}"

resource_step = steps[resource_index]
assert resource_step.get("run") == "./ci/check-builder-resources.sh", (
    "BUG: production candidate does not fail early on an unsafe daemon/resource budget"
)

setup = steps[setup_index]
builder = steps[builder_index]
builder_with = builder["with"]
assert builder_with["context"] == "ci"
assert builder_with["file"] == "ci/Dockerfile"
assert builder_with["load"] == "true"
assert "type=gha" in builder_with["cache-from"]
assert "type=gha" in builder_with["cache-to"]
assert "mode=min" in builder_with["cache-to"]
assert builder_with["cache-from"] == "type=gha,scope=${{ steps.cache-meta.outputs.builder_scope }}"
assert builder_with["cache-to"] == "type=gha,mode=min,scope=${{ steps.cache-meta.outputs.builder_scope }}"
assert "${{ steps.cache-meta.outputs.builder_source_key }}" in builder_with["labels"]
assert "${{ secrets." not in str(builder_with)
cache_meta = steps[meta_index]
cache_meta_env = cache_meta["env"]
assert "${{ github.repository }}" == cache_meta_env["REPOSITORY"]
assert "${{ runner.os }}" == cache_meta_env["RUNNER_OS_NAME"]
assert "${{ runner.arch }}" == cache_meta_env["RUNNER_ARCH_NAME"]
assert "hashFiles('.mkosi-version')" in cache_meta_env["MKOSI_TOOL_KEY"]
assert "hashFiles('build'" in cache_meta_env["MKOSI_SOURCE_KEY"]
assert "lib/**/*.sh" in cache_meta_env["MKOSI_SOURCE_KEY"]
assert "mkosi/**/*" in cache_meta_env["MKOSI_SOURCE_KEY"]
assert "hashFiles('ci/Dockerfile'" in cache_meta_env["BUILDER_SOURCE_KEY"]
# The cache scope is keyed on the board, and the board is declared ONCE. A
# repeated literal here would key the cache for one board while ./build built
# another — a silent mismatch that restores and then saves the wrong tree.
for key_fragment in ("REPOSITORY", "RUNNER_OS_NAME", "RUNNER_ARCH_NAME", "CERALIVE_RELEASE_BOARD", "MKOSI_TOOL_KEY", "MKOSI_SOURCE_KEY"):
    assert key_fragment in cache_meta["run"]
assert 'board="${CERALIVE_RELEASE_BOARD}"' in cache_meta["run"], (
    "BUG: the cache-key step re-declares the board instead of reading CERALIVE_RELEASE_BOARD"
)
assert "rock-5b-plus" not in cache_meta["run"], (
    "BUG: the release cache scope re-hardcodes the board instead of deriving it"
)
for scope_key in ("builder_scope", "mkosi_prefix"):
    assert "${board}" in cache_meta["run"].split(f"{scope_key}=", 1)[1].split("\n", 1)[0], scope_key
assert "builder_scope=" in cache_meta["run"]
assert "builder_image=" in cache_meta["run"]
require_guard(setup)
require_guard(builder)

boards = candidate["strategy"]["matrix"]["board"]
assert "CERALIVE_MKOSI_CACHE_DIR" not in job_env
resolve_paths_index = step_index(lambda step: step.get("name") == "Resolve board cache directory")
resolve_paths = steps[resolve_paths_index]
assert './ci/emit-canonical-paths.sh --board "${CERALIVE_RELEASE_BOARD}" --get board_mkosi_cache_dir' in resolve_paths["run"]
assert '>>"${GITHUB_ENV}"' in resolve_paths["run"]
assert checkout_index < resolve_paths_index < restore_index
assert_paths = steps[step_index(lambda step: step.get("name") == "Assert canonical generated paths")]
assert resolve_paths_index < steps.index(assert_paths)
assert '--board "${CERALIVE_RELEASE_BOARD}"' in assert_paths["run"]
assert '--cache-dir "${DECLARED_CACHE_DIR}"' in assert_paths["run"]
# every remaining board reference derives from the one declaration
board_literals = sum(
    step_text.count(board)
    for board in boards
    for step in steps
    for step_text in (step.get("run", ""), str(step.get("env", {})), str(step.get("with", {})))
)
assert board_literals == 0, (
    f"BUG: {board_literals} step(s) re-hardcode the board instead of using CERALIVE_RELEASE_BOARD"
)
assert int(job_env["CERALIVE_MKOSI_CACHE_MAX_BYTES"]) < 10 * 1024**3

restore = steps[restore_index]
save = steps[save_index]
assert restore["with"]["path"] == "${{ env.CERALIVE_MKOSI_CACHE_DIR }}"
assert restore["with"]["key"] == "${{ steps.cache-meta.outputs.mkosi_key }}"
assert restore["with"]["restore-keys"] == "${{ steps.cache-meta.outputs.mkosi_restore_prefix }}"
assert save["with"]["path"] == "${{ env.CERALIVE_MKOSI_CACHE_DIR }}"
assert save["with"]["key"] == "${{ steps.cache-meta.outputs.mkosi_key }}"
require_guard(restore)
require_guard(save)

build_env = steps[build_index]["env"]
assert build_env["MKOSI_BUILDER_IMAGE"] == "${{ steps.cache-meta.outputs.builder_image }}"
assert "${{ secrets." not in str(job_env)
assert "${{ secrets." not in str(restore.get("with", {}))
assert "${{ secrets." not in str(save.get("with", {}))

meta_run = steps[step_index(lambda step: step.get("id") == "meta")]["run"]
assert './ci/seal-raw-candidate.sh --raw "${raws[0]}" --candidate-dir candidate' in meta_run, (
    "BUG: sealed candidates do not use the tested raw-image xz sealer"
)
assert 'ln "${raws[0]}" candidate/' not in meta_run
assert 'cp "${raws[0]}"' not in meta_run
assert 'raw_name="$(basename "${raws[0]}").xz"' in meta_run
assert 'raw_compressed_sha256=' in meta_run
assert 'bundle_release_name="$(basename "${bundles[0]}")"' in meta_run, (
    "BUG: the sealed candidate loses the production bundle's publish filename"
)
assert '( cd candidate && sha256sum good.raucb > good.raucb.sha256 )' in meta_run, (
    "BUG: the hardware-tested bundle has no candidate-bound checksum sidecar"
)
assert 'candidate/release-bundle-name.txt' in meta_run, (
    "BUG: manual publication cannot recover the hardware-tested bundle's release name"
)
fetch_step = next(step for step in steps if step.get("name") == "Fetch hash-pinned RK3588 Maskrom loader")
cleanup_step = next(step for step in steps if step.get("name") == "Remove release secrets and temporary roots")
repo = workflow_path.resolve().parents[2]
fetch = repo / "ci/fetch-rk3588-loader.sh"
boards = candidate["strategy"]["matrix"]["board"]
identities = {
    board: subprocess.check_output([fetch, "--print-identity", board], text=True, timeout=10).strip().split("\t")
    for board in boards
}
with tempfile.TemporaryDirectory() as scratch:
    root = Path(scratch)
    local_network = root / "payloads"
    local_network.mkdir()
    fake_bin = root / "bin"
    fake_bin.mkdir()
    curl = fake_bin / "curl"
    curl.write_text("""#!/usr/bin/env bash
set -euo pipefail
while [[ "$1" != https://* ]]; do shift; done
[[ "$2" == --output ]]
cp -- "${LOADER_FIXTURES}/${1##*/}" "$3"
""")
    curl.chmod(0o755)
    payloads = {}
    for board, (name, _, url) in identities.items():
        payloads[board] = f"{board} synthetic loader\n".encode()
        (local_network / url.rsplit("/", 1)[1]).write_bytes(payloads[board])
    assert len({name for name, _, _ in identities.values()}) == len(boards)
    for board, replacement in [(board, None) for board in boards] + [("orange-pi-5-plus", "rock-5b-plus")]:
        job = root / (board if replacement is None else f"{board}-staged-swap")
        runner_temp = job / "runner"
        fixtures = {
            f"images/{board}/candidate.raw": b"synthetic raw\n",
            f"images/{board}/20261129T000000Z.raucb": b"good bundle\n",
            f"images/{board}/image.packages.lock.json": b"{}",
            f"mkosi/.staging/{board}/debs/srtla_fixture.deb": b"dev deb\n",
            f"mkosi/.staging/{board}/kernel-build/kernel-artifact.json": b"{}",
            "runner/release-pki/root-ca.pem": b"keyring\n",
            "runner/rollback-bundle/bad.raucb": b"rollback probe\n",
        }
        for path, content in fixtures.items():
            item = job / path
            item.parent.mkdir(parents=True, exist_ok=True)
            item.write_bytes(content)
        ci = job / "ci"
        ci.mkdir()
        copy2(repo / "ci/seal-raw-candidate.sh", ci)
        rock_sha = sha256(payloads["rock-5b-plus"]).hexdigest()
        orange_sha = sha256(payloads["orange-pi-5-plus"]).hexdigest()
        subprocess.run(
            ["bash", "-ec", 'source "$PIPELINE_DIR/tests/lib/loader-pin-fixture.sh"; fixture_loader_pins "$@"',
             "fixture", ci, rock_sha, orange_sha],
            env={**os.environ, "PIPELINE_DIR": str(repo)}, check=True, timeout=10,
        )
        env = {
            **os.environ, "PATH": f"{fake_bin}:{os.environ['PATH']}", "LOADER_FIXTURES": str(local_network),
            "CERALIVE_RELEASE_BOARD": board, "RUNNER_TEMP": str(runner_temp),
            "GITHUB_OUTPUT": str(job / "step-outputs"), "GITHUB_SHA": "1" * 40,
            "CERALIVE_OS_RELEASE_VERSION": "2026.11.1",
        }
        subprocess.run(["bash", "-euo", "pipefail", "-c", fetch_step["run"]],
                       cwd=job, env=env, check=True, timeout=15)
        if replacement is not None:
            staged_loader, = runner_temp.glob("*.bin")
            assert staged_loader.read_bytes() == payloads[board], board
            staged_loader.unlink()
            staged_loader.write_bytes(payloads[replacement])
        sealed = subprocess.run(["bash", "-euo", "pipefail", "-c", meta_run],
                                cwd=job, env=env, capture_output=True, text=True, timeout=15)
        subprocess.run(["bash", "-euo", "pipefail", "-c", cleanup_step["run"]],
                       cwd=job, env=env, check=True, timeout=15)
        if replacement is not None:
            assert sealed.returncode == 1, f"{board} seal accepted a staged loader from {replacement}: {sealed}"
            assert f"Sealed loader bytes do not match the approved pin for {board}" in sealed.stdout, sealed
            assert not (job / "step-outputs").exists(), f"{board} emitted candidate metadata after loader swap"
            assert not list(runner_temp.glob("*.bin")), f"{board} left the substituted loader behind"
            print(f"{board} refused a {replacement} loader substituted after fetch: PASS")
            continue
        sealed.check_returncode()
        outputs = dict(line.split("=", 1) for line in (job / "step-outputs").read_text().splitlines())
        name = identities[board][0]
        assert outputs["loader_filename"] == name, f"{board} sealed {outputs['loader_filename']}, expected {name}"
        assert outputs["loader_sha256"] == sha256(payloads[board]).hexdigest(), board
        assert {item.name: item.read_bytes() for item in (job / "candidate").glob("*.bin")} == {
            name: payloads[board],
        }, board
        assert not list(runner_temp.glob("*.bin")), f"{board} left a temporary loader behind"
        print(f"{board} release loader fetch/seal/cleanup contract: PASS")
    default_loader = root / "default.bin"
    subprocess.run([root / boards[0] / "ci/fetch-rk3588-loader.sh", default_loader],
                   env=env, check=True, timeout=10)
    assert default_loader.read_bytes() == payloads["rock-5b-plus"], "no-board fetch no longer defaults to Rock"
upload = steps[step_index(lambda step: step.get("id") == "upload")]
assert upload["with"].get("compression-level") == "0", (
    "BUG: GitHub artifact upload recompresses an already-xz-compressed raw"
)

bound_run = steps[bound_index]["run"]
assert "du -sb" in bound_run
assert "CERALIVE_MKOSI_CACHE_MAX_BYTES" in bound_run
assert "docker run" in bound_run
assert "find" in bound_run and "rm -rf" in bound_run
assert "CACHE_UID" in bound_run and "CACHE_GID" in bound_run
assert "CACHE_MAX_BYTES" in bound_run
assert "chown -R" in bound_run
assert "final_bytes" in bound_run
assert "CERALIVE_MKOSI_CACHE_DIR" in bound_run

cache_paths = [
    step.get("with", {}).get("path", "")
    for step in steps
    if step.get("uses", "").startswith("actions/cache/")
]
assert cache_paths == ["${{ env.CERALIVE_MKOSI_CACHE_DIR }}"] * 2
assert all(token not in path.lower() for path in cache_paths for token in ("apt", "qemu", "images", "staging", "build/"))
assert "pull_request:" not in raw_workflow
assert all("continue-on-error" not in step for step in steps)

print("release workflow cache contract: PASS")
PY
