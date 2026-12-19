"""Shared assertions for the parsed kernel-release workflow (BaseLoader)."""

import re
from collections.abc import Iterator


def kernel_predicate(condition: str) -> str:
    """Fold YAML whitespace and unwrap an optional Actions expression."""
    condition = " ".join(condition.split())
    if condition.startswith("${{") and condition.endswith("}}"):
        return condition[3:-2].strip()
    return condition


def shell_commands(script: str) -> list[str]:
    """Keep command boundaries, quotes and operators in the release steps."""
    commands = []
    for line in script.replace("\\\n", "").splitlines():
        # These commands use pipes and output redirects. Keep >> distinct
        # from > and preserve quoted expansions rather than unquoting argv.
        tokens = re.findall(r'''#[^\n]*|[>|]+|(?:'[^']*'|"[^"]*"|[^\s>|'"]+)+|['"]''', line)
        if tokens and tokens[-1].startswith("#"):
            tokens.pop()
        if tokens:
            commands.append(" ".join(tokens))
    return commands


def floor_errors(name: str, job: dict) -> Iterator[str]:
    """Require the authenticated snapshot before the first build or publication command."""
    expected = [
        'eval "$(bash lib/resolve.sh rock-5b-plus)"',
        'test "$KERNEL_RELEASE_TAG" = "kernel/v$KERNEL_SOURCE_PACKAGE_VERSION"',
        'test "$(git rev-list -n 1 "$KERNEL_RELEASE_TAG")" = "$GITHUB_SHA"',
        'mkdir -p "$RUNNER_TEMP/trust"',
        "printf '%s' " '"$OTA_MANIFEST_ROOT_CA_B64" | base64 -d >"$RUNNER_TEMP/trust/root-ca.pem"',
        'OTA_MANIFEST_SIGNER_DIR="$RUNNER_TEMP/trust" bash ci/publish-release.sh kernel-floor '
        '--kernel-version "$KERNEL_SOURCE_PACKAGE_VERSION" --os-releases "$RUNNER_TEMP/os-history"',
    ]
    if name == "candidate":
        expected.append('echo "KERNEL_VERSION=$KERNEL_SOURCE_PACKAGE_VERSION" >>"$GITHUB_ENV"')
    env = job.get("env", {})
    if env.get("KERNEL_RELEASE_TAG") != "${{ inputs.tag }}" or (
        env.get("OTA_MANIFEST_ROOT_CA_B64") != "${{ vars.OTA_MANIFEST_ROOT_CA_B64 }}"
    ):
        yield "invalid kernel tag or manifest trust root"

    steps = job.get("steps", [])
    floors = [i for i, step in enumerate(steps) if "kernel-floor" in step.get("run", "")]
    consumers = [i for i, step in enumerate(steps) if "ci/kernel-release.py" in step.get("run", "")]
    if len(floors) != 1 or not consumers or floors[0] >= consumers[0]:
        yield "require one authenticated floor before kernel-release.py"
        return
    floor = steps[floors[0]]
    if "if" in floor or "continue-on-error" in floor or "env" in floor or "shell" in floor:
        yield "floor must run unconditionally with the job environment and default shell"
    if shell_commands(floor["run"]) != shell_commands("\n".join(expected)):
        yield "invalid manifest, tag, commit or authenticated floor commands"
    for index in consumers:
        commands = shell_commands(steps[index]["run"])
        if not any("ci/kernel-release.py" in cmd and '--os-releases "$RUNNER_TEMP/os-history"' in cmd
                   for cmd in commands):
            yield "kernel-release.py must consume the authenticated floor"
