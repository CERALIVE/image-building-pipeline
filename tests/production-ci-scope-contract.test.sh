#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
REPO="${PIPELINE_DIR}"

reject_pattern() {
  local pattern="$1" file="$2"
  if grep -q "${pattern}" "${file}"; then
    printf 'forbidden pattern %s in %s\n' "${pattern}" "${file}" >&2
    exit 1
  fi
}

grep -Eq '^jsonschema==[0-9]+\.[0-9]+\.[0-9]+$' "${PIPELINE_DIR}/ci/requirements-ci.txt"
grep -Eq '^PyYAML==[0-9]+\.[0-9]+\.[0-9]+$' "${PIPELINE_DIR}/ci/requirements-ci.txt"
grep -Eq '^FROM debian:trixie-[0-9]{8}-slim@sha256:[0-9a-f]{64}$' "${PIPELINE_DIR}/ci/Dockerfile"
reject_pattern 'no x86 disk artifact present.*skip' "${REPO}/.github/workflows/v2-ci.yml"
reject_pattern 'if ! ./ci/check-size-regression.sh' "${REPO}/.github/workflows/v2-ci.yml"
if rg -n 'REPO_ROOT/\.\./CeraUI|PIPELINE_DIR/\.\./\.\.|DEV_SYNC_HERE}/\.\./\.\./\.\./\.\.' \
    "${PIPELINE_DIR}"/tests/{manifest-schema,package-contract,postinst-wiring,mkosi-image-contract,runtime-services,variant-contract}.bats \
    "${PIPELINE_DIR}/tests/manifest-helpers.bash" "${PIPELINE_DIR}/tests/realhw-suite.sh" \
    "${PIPELINE_DIR}/lib/build-bundle.sh" "${PIPELINE_DIR}/lib/dev-sync/config.sh"; then
  printf 'tracked code escapes the repository root\n' >&2
  exit 1
fi
[[ -s "${PIPELINE_DIR}/ci/size-exceptions.txt" ]]

python3 - "${PIPELINE_DIR}/.github/workflows/v2-ci.yml" "${PIPELINE_DIR}/ci/Dockerfile" <<'PY'
import re
import sys
from pathlib import Path
import yaml

workflow = yaml.safe_load(Path(sys.argv[1]).read_text())
steps = workflow["jobs"]["bats"]["steps"]
checks = [step for step in steps
          if step.get("run", "").strip() == "python3 ci/upstream-watch.py --self-test"]
assert len(checks) == 1, "PR unit job must run the offline upstream watcher self-test once"
assert "if" not in checks[0] and not checks[0].get("continue-on-error"), checks[0]
assert not checks[0].get("env"), "offline self-test must not require credentials"

# Each hosted step starts a new shell. Only a cache hit may bypass compilation.
source = "source ci/provision-test-host.sh"
phases = ["install_test_requirements", "read_rauc_pin", 'build_test_rauc "$work"',
          "verify_test_rauc", "reload_test_bus"]
def provisioning_calls(script, engine):
    lines = [line.strip() for line in script.splitlines()]
    calls = [line for line in lines if line.split(" ", 1)[0] in
             {phase.split()[0] for phase in phases} | {"pull_test_image"}]
    if calls:
        assert lines.count(source) == 1 and lines.index(source) < lines.index(calls[0]), script
    return [call.replace(f"pull_test_image {engine} ", "pull_test_image ") for call in calls]

hosted = []
for step in steps:
    calls = provisioning_calls(step.get("run", ""), "docker")
    if calls:
        assert not step.get("continue-on-error"), step
        condition = "steps.rauc-cache.outputs.cache-hit != 'true'" if calls == [phases[2]] else None
        assert step.get("if") == condition, step
        hosted.extend(calls)
runner = Path(sys.argv[2]).with_name("kernel-runner").joinpath("ci-tests.sh").read_text()
native = provisioning_calls(runner, "engine")
assert runner.split("unset CERALIVE_CI_SHARD\n")[-1].split() == [
    "CERALIVE_RUN_REAL_AVAHI_CONTRACT=required", "\\",
    "CERALIVE_RUN_REAL_RAUC_CONTRACT=required", "\\",
    "CERALIVE_RUN_REAL_KERNEL_STAGE_CONTRACT=required", "\\",
    "CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT=required", "./run-tests",
], "kernel runner must run the full suite with all real contracts"
assert hosted == native == phases + ['pull_test_image "$image"', 'pull_test_image "debian:${RELEASE}-slim"'], (
    "test host provisioning drift", hosted, native)

# The only upstream mkosi source must be a full commit. Installing that
# checkout must depend on verifying HEAD against the same pin.
dockerfile_path = Path(sys.argv[2])
dockerfile = dockerfile_path.read_text()
instructions = re.sub(r"\\\n[ \t]*", " ", dockerfile).splitlines()
source = [line.strip() for line in instructions
          if "github.com/systemd/mkosi" in line and not line.lstrip().startswith("#")]
pin = re.compile(r"^RUN mkosi_commit=[0-9a-f]{40}\s*&&")
assert len(source) == 1 and pin.match(source[0]), "mkosi source must pin a full Git commit"
git = r'git -C "\$\{mkosi_src\}" '
gate = re.search(
    git + r'fetch --depth=1 --no-tags https://github\.com/systemd/mkosi\.git "\$\{mkosi_commit\}"\s*&&\s*'
    + git + r'checkout --detach FETCH_HEAD\s*&&\s*'
    r'test "\$\(' + git + r'rev-parse HEAD\)" = "\$\{mkosi_commit\}"\s*&&\s*',
    source[0],
)
assert gate, "mkosi install must be gated on verifying the fetched checkout's HEAD"
# Assert the actual fail-closed command chain, including which lock each
# installer reads. Normalize whitespace from Dockerfile continuations.
commands = [" ".join(cmd.split()) for cmd in source[0][gate.end():].split("&&")]
assert commands[:3] == [
    'wheelhouse="$(mktemp -d)"',
    'python3 -m venv /opt/mkosi',
    '/opt/mkosi/bin/python -m pip download --disable-pip-version-check --no-cache-dir '
    '--index-url https://pypi.org/simple --only-binary=:all: --require-hashes '
    '--requirement /opt/mkosi-build-requirements.txt --dest "${wheelhouse}"',
], "mkosi wheels must be downloaded with hash verification"
assert commands[3:5] == [
    'python3 -m venv "${wheelhouse}/build-venv"',
    '"${wheelhouse}/build-venv/bin/python" -m pip install --no-cache-dir '
    '--no-index --find-links "${wheelhouse}" --require-hashes '
    '--requirement /opt/mkosi-build-requirements.txt',
], "mkosi build venv must install from the hash lock with the index disabled"
assert commands[5:9] == [
    '"${wheelhouse}/build-venv/bin/python" -m pip wheel --no-cache-dir '
    '--no-index --no-deps --no-build-isolation --check-build-dependencies '
    '--wheel-dir "${wheelhouse}" "${mkosi_src}"',
    'set -- "${wheelhouse}"/mkosi-*.whl',
    'test "$#" = 1',
    'wheel_hash="$(sha256sum "$1")"',
], "mkosi must build one wheel from the verified checkout and hash it"
assert commands[9:11] == [
    r'''printf '%s --hash=sha256:%s\n' "$1" "${wheel_hash%% *}" > "${wheelhouse}/mkosi-install.txt"''',
    '/opt/mkosi/bin/python -m pip install --no-cache-dir '
    '--no-index --find-links "${wheelhouse}" --require-hashes '
    '--requirement "${wheelhouse}/mkosi-install.txt"',
], "mkosi runtime venv must verify the built wheel hash with the index disabled"
assert instructions.count("COPY mkosi-build-requirements.txt /opt/mkosi-build-requirements.txt") == 1, (
    "mkosi builder must copy in its hashed requirements"
)
assert not any(re.search(r"\bpipx\s+install\b", line) for line in instructions
               if not line.lstrip().startswith("#")), "pipx install bypasses the verified wheelhouse"

locked = []
for line in dockerfile_path.with_name("mkosi-build-requirements.txt").read_text().splitlines():
    line = line.strip()
    if line and not line.startswith("#"):
        requirement = re.fullmatch(r"([a-z-]+)==[0-9]+(?:\.[0-9]+)+ --hash=sha256:[0-9a-f]{64}", line)
        assert requirement, f"mkosi build requirement must pin a version and wheel SHA-256: {line}"
        locked.append(requirement[1])
assert sorted(locked) == ["packaging", "setuptools", "setuptools-scm", "vcs-versioning"], (
    "mkosi build lock must list each dependency in the Python 3.13 closure exactly once"
)
PY

python3 - "${PIPELINE_DIR}/.github/workflows/upstream-watch.yml" <<'PY'
import sys
from pathlib import Path
import yaml

watch = yaml.load(Path(sys.argv[1]).read_text(), Loader=yaml.BaseLoader)
assert watch["permissions"] == {"contents": "read"}
assert set(watch["on"]) == {"schedule", "workflow_dispatch"}
assert watch["on"]["schedule"][0]["cron"].split()[2:] == ["*", "*", "*"], "watch must run daily"
jobs = watch["jobs"]
for scope in ("armbian", "other"):
    observe = jobs[f"observe-{scope}"]
    apply = jobs[f"reconcile-{scope}"]
    assert "needs" not in observe and "if" not in observe
    assert observe.get("permissions", watch["permissions"]) == {"contents": "read"}
    assert apply["permissions"] == {"contents": "read", "issues": "write"}
    assert apply["needs"] == f"observe-{scope}" and "if" not in apply
    for job in (observe, apply):
        get = [step for step in job["steps"] if step.get("uses", "").startswith("actions/checkout@")]
        assert len(get) == 1 and get[0]["with"]["persist-credentials"] == "false"
    steps = [step for step in apply["steps"] if "run" in step]
    assert len(steps) == 1 and f"reconcile {scope}" in steps[0]["run"]
    assert set(steps[0]["env"]) == {"GH_TOKEN", "GH_REPO", "OBSERVATION"}
    assert f"needs.observe-{scope}.outputs" in steps[0]["env"]["OBSERVATION"]
    script = "\n".join(step.get("run", "") for step in observe["steps"])
    assert f"observe {scope}" in script
    assert ("ci/kernel-runner/keyring.sh" in script) == (scope == "armbian")
    assert ("APT_CLIENT_CRT_B64" in script) == (scope == "other")
    assert ("APT_GPG_PUBLIC_B64" in script) == (scope == "other")
    if scope == "armbian":
        assert all(not step.get("env") for step in observe["steps"]), "Armbian observation needs no secrets"
PY

# Given the CI cache-miss RAUC source GET, when its curl command is inspected,
# then SSL-read retry coverage must match the shipped build fetchers.
awk '
  /^[[:space:]]*curl .*RAUC_PIN_URL/ {
    seen++
    if ($0 !~ /[[:space:]]--retry-all-errors([[:space:]]|$)/) {
      print "CI RAUC fetch lacks --retry-all-errors" > "/dev/stderr"
      failed = 1
    }
  }
  END { exit failed || seen != 1 }
' "${PIPELINE_DIR}/ci/provision-test-host.sh" "${PIPELINE_DIR}/.github/workflows/v2-ci.yml" "${PIPELINE_DIR}/ci/kernel-runner/ci-tests.sh"

# Given two places that export the kernel-stage rootfs (hosted CI and the runner VM),
# when each pins debian:trixie, then both must name one and the same digest.
debian_pin() { grep -ohE 'debian:trixie@sha256:[0-9a-f]{64}' "$1" | sort -u || true; }
hosted_pin="$(debian_pin "${PIPELINE_DIR}/.github/workflows/v2-ci.yml")"
runner_pin="$(debian_pin "${PIPELINE_DIR}/ci/kernel-runner/ci-tests.sh")"
if [[ -z "${hosted_pin}" || "${hosted_pin}" != "${runner_pin}" || "$(wc -l <<<"${hosted_pin}")" -ne 1 ]]; then
  echo "kernel-stage Debian pin differs between v2-ci.yml and ci/kernel-runner/ci-tests.sh" >&2
  exit 1
fi

(
  cd "$PIPELINE_DIR"
  source ci/provision-test-host.sh
  attempts=0
  sleep() { :; }
  fake_engine() {
    [[ "$*" == 'pull fixture' ]] || return 2
    attempts=$((attempts + 1))
    (( attempts == succeed_at ))
  }
  succeed_at=3
  pull_test_image fake_engine fixture
  [[ $attempts == 3 ]]
  attempts=0
  succeed_at=5
  if pull_test_image fake_engine fixture; then exit 1; fi
  [[ $attempts == 4 ]]
)

# Given two places that export the kernel-stage rootfs (hosted CI and the runner VM),
# when each pins debian:trixie, then both must name one and the same digest.
debian_pin() { grep -ohE 'debian:trixie@sha256:[0-9a-f]{64}' "$1" | sort -u || true; }
hosted_pin="$(debian_pin "${PIPELINE_DIR}/.github/workflows/v2-ci.yml")"
runner_pin="$(debian_pin "${PIPELINE_DIR}/ci/kernel-runner/ci-tests.sh")"
if [[ -z "${hosted_pin}" || "${hosted_pin}" != "${runner_pin}" || "$(wc -l <<<"${hosted_pin}")" -ne 1 ]]; then
  echo "kernel-stage Debian pin differs between v2-ci.yml and ci/kernel-runner/ci-tests.sh" >&2
  exit 1
fi

python3 "${HERE}/ci_shards_test.py"
printf 'production CI/scope contract: PASS\n'
