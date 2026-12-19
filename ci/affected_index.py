"""Conservative reverse lookup from changed inputs to registry entry points."""

from collections import defaultdict, deque
from dataclasses import dataclass, field
from posixpath import dirname, normpath
import re
from typing import NamedTuple

from affected_git import REGISTRY, Tree


class Target(NamedTuple):
    path: str
    title: str = ""

    def label(self) -> str:
        return self.path + (" :: " + self.title if self.title else "")


@dataclass
class Plan:
    matches: dict[Target, str] = field(default_factory=dict)
    notices: set[str] = field(default_factory=set)
    defaults: set[str] = field(default_factory=set)


def registry(tree: Tree, plan: Plan) -> dict[str, str]:
    roles = {}
    if not tree.files.get(REGISTRY):
        plan.notices.add("missing registry")
    for line in tree.files.get(REGISTRY, "").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 5:
            plan.notices.add("malformed registry row")
            continue
        path, kind, tier, role, reason = fields
        if (path in roles or path not in tree.files or not reason.strip()
                or not (path.startswith("tests/") or path in {
                    "mkosi/platform/boot/test-fallback.sh", "mkosi/platform/x86/test-x86-fallback.sh",
                    "mkosi/customize/test-quirks.sh"})
                or kind not in {"bats", "shell", "helper", "fixture", "tool"}
                or tier not in {"unit", "integration", "privileged", "hardware-gated", "support"}
                or role not in {"default-shell", "default-bats", "default-fixture", "default-mock",
                                "opt-in", "ci-job", "not-executed", "invoked-by-suite"}
                or (role == "default-bats" and (kind != "bats" or not path.endswith(".bats")))
                or (role == "default-shell" and kind != "shell")
                or (kind == "bats" and role != "default-bats")
                or (role in {"default-shell", "default-fixture", "default-mock", "opt-in", "ci-job"}
                    and path not in tree.executable)):
            plan.notices.add(f"registry drift: {path}")
            roles[path] = "invalid"
        else:
            roles[path] = role
    if list(roles.values()).count("default-fixture") != 1:
        plan.notices.add("registry must contain one default fixture")
    plan.defaults.update(p for p, role in roles.items() if role in {"default-bats", "default-shell"})
    for path in tree.files.keys() - roles.keys():
        if path.startswith("tests/"):
            plan.notices.add(f"unregistered: {path}")
    return roles


TITLE = re.compile(r"""^\s*@test\s+(['"])(.+)\1\s*\{""")


def sections(path: str, text: str, plan: Plan) -> dict[str, str]:
    """Keep setup, load statements and functions outside tests file-scoped."""
    parts: dict[str, list[str]] = {"": []}
    title = ""
    for line in text.splitlines():
        match = TITLE.match(line)
        if match:
            title = match[2]
            if title in parts:
                plan.notices.add(f"duplicate title: {path} :: {title}")
            parts.setdefault(title, [])
        elif line.lstrip().startswith("@test "):
            plan.notices.add(f"unparsed title in {path}")
            return {"": text}
        parts[title].append(line)
        if line.rstrip() == "}" or (match and line.rstrip().endswith("}")):
            title = ""
    if len(parts) == 1 or title:
        plan.notices.add(f"ambiguous Bats structure: {path}")
        return {"": text}
    return {key: "\n".join(value) for key, value in parts.items()}


VARIABLE = re.compile(r"\$\{?(TESTS_DIR|BATS_TEST_DIRNAME|HERE|LIB_DIR|PIPELINE_DIR|REPO_ROOT|ROOT)\}?/")
TOKEN = re.compile(r"[\w.+@~-]+(?:/[\w.+@~-]+)*")
BASELINE = "tests/manifests/fixtures/production-baseline"


def references(owner: str, text: str) -> set[str]:
    local = dirname(owner)
    roots = {"TESTS_DIR": "tests/", "BATS_TEST_DIRNAME": local + "/",
             "HERE": local + "/", "LIB_DIR": "lib/"}
    text = re.sub(r"(?m)^[ \t]*#.*$", "", text)
    text = VARIABLE.sub(lambda m: roots.get(m[1], "./"), text)
    text = text.replace("$(PRODUCTION_BASELINE_DIR)", BASELINE)
    paths = {normpath(name) for name in re.findall(r"""["']([^'"\n]+)["']""", text)
             if "/" in name or " " in name}
    for token in TOKEN.findall(text):
        if "/" in token or "." in token:
            paths.add(normpath(token))
            paths.add(normpath(local + "/" + token))
    for name in re.findall(r"""(?m)^\s*load\s+['"]?([\w./-]+)""", text):
        for prefix in ("", local + "/"):
            paths.add(normpath(prefix + name))
            paths.add(normpath(prefix + name + ".bash"))
    for name in re.findall(r"(?m)^\s*(?:from|import)\s+([\w.]+)", text):
        paths.add(local + "/" + name.replace(".", "/") + ".py")
    return paths


class Index:
    def __init__(self, tree: Tree, plan: Plan) -> None:
        self.roles = registry(tree, plan)
        self.readers: dict[str, set[Target]] = defaultdict(set)
        self.titles: dict[str, list[str]] = {}
        literals = {value: re.compile(r"(?<![\w.+:~-])" + re.escape(value) + r"(?![\w.+:~-])")
                    for value in tree.changes.literals}
        known = tree.files.keys() | tree.changes.paths
        for path, text in tree.files.items():
            if path == REGISTRY or (path.startswith("tests/") and path not in self.roles):
                continue
            bats = self.roles.get(path) == "default-bats"
            chunks = sections(path, text, plan) if bats else {"": text}
            if bats:
                self.titles[path] = [title for title in chunks if title]
            for title, body in chunks.items():
                target = Target(path, title)
                refs = set() if self.roles.get(path) == "not-executed" else references(path, body)
                for ref in refs & known:
                    if ref != path:
                        self.readers[ref].add(target)
                if BASELINE in refs and re.search(r"/\$\{?board\}?\.params", body):
                    for changed in tree.changes.paths:
                        if dirname(changed) == BASELINE:
                            self.readers[changed].add(target)
                if path in self.roles:
                    for value, pattern in literals.items():
                        if pattern.search(body):
                            self.readers[value].add(target)

    def owners(self, key: str) -> dict[Target, str]:
        """Reverse walks stop at suites, never launch a helper or data file."""
        pending = deque([key])
        seen = set()
        found = {}
        while pending:
            path = pending.popleft()
            if path in seen:
                continue
            seen.add(path)
            for owner in sorted(self.readers[path]):
                if self.roles.get(owner.path) in {"default-bats", "default-shell", "opt-in",
                                                  "ci-job", "default-mock"}:
                    found.setdefault(owner, path)
                else:
                    pending.append(owner.path)
        return found


VARIANT = "tests/variant-contract.bats"
PRIORITY = (
    Target(VARIANT, "kernel_source: the pinned patches commit is the next hardware-candidate series tip"),
    Target(VARIANT, "build-kernel: the DRY_RUN plan names every pinned coordinate"),
    Target("tests/image-route.bats", "image artifact stream contracts need no privileged tools"),
    Target("tests/capsule-producer.bats",
           "host capsule producer uses fixture HTTPS and original archive authentication"),
)


def select(tree: Tree) -> Plan:
    plan = Plan()
    index = Index(tree, plan)
    paths = sorted(tree.changes.paths)
    trigger = next((p for p in paths if p == "manifests/families/rk3588.yaml"
                    or (dirname(p) == BASELINE and p.endswith(".params"))), "")
    # A standalone pin diff may not include a family name. Err toward the four.
    if not trigger and tree.changes.literals:
        trigger = "pin " + next(iter(tree.changes.literals))
    if trigger:
        for target in PRIORITY:
            if (target.title not in index.titles.get(target.path, [])
                    or "duplicate title: " + target.label() in plan.notices):
                plan.notices.add("stale or missing: " + target.label())
            else:
                plan.matches[target] = "RK3588 rule: " + trigger

    def record(target: Target, reason: str) -> None:
        if target in PRIORITY and target in plan.matches and "literal" in reason:
            if "literal" not in plan.matches[target]:
                plan.matches[target] += "; " + reason
        else:
            plan.matches.setdefault(target, reason)

    for key, side in tree.changes.literals.items():
        for target, via in index.owners(key).items():
            record(target, f"{side} literal {key}" + (f" via {via}" if via != key else ""))
    for path in paths:
        owners = index.owners(path)
        role = index.roles.get(path)
        if path == REGISTRY:
            plan.notices.add("registry changed: " + path)
        if role == "invoked-by-suite" and len(owners) > 1:
            plan.notices.add("shared helper: " + path)
        if role == "default-bats":
            for title in index.titles[path]:
                record(Target(path, title), path)
        elif role in {"default-shell", "opt-in", "ci-job", "default-mock"}:
            owners[Target(path)] = path
        if not owners and not index.titles.get(path):
            plan.notices.add("no known reader: " + path)
        for target, via in owners.items():
            if via != path and role == "invoked-by-suite" and not target.title:
                plan.notices.add("indirect helper: " + path)
            record(target, path + (f" via {via}" if via != path else ""))

    for target in list(plan.matches):
        if not target.title and target.path in index.titles:
            plan.notices.add("whole file: " + target.path)
    return plan
