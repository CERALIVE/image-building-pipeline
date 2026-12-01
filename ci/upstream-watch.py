#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
# ─── How to run ───
# python3 ci/upstream-watch.py --self-test
# python3 ci/upstream-watch.py observe armbian
# ──────────────────
"""Read upstream inputs and reconcile one GitHub issue per pinned input; never edit pins."""

from __future__ import annotations

import ast
import base64
import gzip
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Final

sys.dont_write_bytecode = True
from armbian_bsp_metadata import (  # noqa: E402
    Archive, CONTENT, FIRMWARE, PINS, SEALED, FirmwareContent, Package, Snapshot,
    StreamError, arch_for, package_index, shell, specs, stanzas,
)
from pin_versions import APP_COMPONENTS, PinError, compare, image_pins  # noqa: E402

ROOT: Final = Path(__file__).resolve().parents[1]
LABEL: Final = "upstream-input-watch"
CHANNELS: Final = ("stable", "beta")


@dataclass(frozen=True, slots=True)
class Issue:
    key: str
    subject: str
    finding: str

    @property
    def title(self) -> str:
        return f"[upstream-watch:{self.key}] {self.subject}"

    @property
    def body(self) -> str:
        return f"{self.finding}\n\nIssue-only advisory: review and change pins manually; this watch never edits the checkout.\n"


def command(args: list[str], *, input_bytes: bytes | None = None) -> bytes:
    allowed = {"curl", "gpgv", "openssl", "dpkg"}
    if not (args[0] in allowed or args[:2] in (["git", "ls-remote"], ["git", "ls-files"],
                                                ["gh", "api"], ["gh", "label"], ["gh", "issue"])):
        raise RuntimeError(f"upstream watch command is not an allowed read or issue operation: {args[:2]}")
    if args[0] == "curl" and any(flag in args for flag in ("-o", "--output", "-T", "--upload-file", "--data", "--request")):
        raise RuntimeError("curl must not write files or send mutations")
    if args[:2] == ["gh", "api"] and any(flag in args for flag in ("-X", "--method", "-f", "-F", "--input")):
        raise RuntimeError("release discovery must use read-only GitHub API requests")
    if (args[0] == "dpkg" and args[1:2] != ["--compare-versions"]
            or args[:2] == ["gh", "issue"] and args[2:3] not in
            (["list"], ["create"], ["edit"], ["close"])
            or args[:2] == ["gh", "label"] and args[2:3] != ["create"]):
        raise RuntimeError("command is outside watcher read and issue reconciliation operations")
    proc = subprocess.run(args, input=input_bytes, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=False, timeout=90,
                          env=os.environ | {"GIT_MASTER": "1"})
    if args[0] == "dpkg" and proc.returncode in (0, 1):
        return b"newer" if proc.returncode == 0 else b""
    if proc.returncode:
        raise RuntimeError(f"{args[0]} failed ({proc.returncode}): {proc.stderr.decode(errors='replace')[:300]}")
    return proc.stdout


def curl(url: str) -> bytes:
    return command(["curl", "--fail", "--silent", "--show-error", "--location", "--max-time", "35", url])


def verified_release(url: str, keyring: str) -> str:
    """Use only gpgv's verified plaintext, never headers from the untrusted envelope."""
    return command(["gpgv", "--quiet", "--keyring", keyring, "--output", "-", "-"],
                   input_bytes=curl(url)).decode()


def signed_packages(base: str, index_path: str, keyring: str) -> str:
    release = verified_release(f"{base}/InRelease", keyring)
    sha_block = re.search(r"(?m)^SHA256:\n((?: [^\n]+\n)+)", release)
    if sha_block is None:
        raise RuntimeError(f"signed Release has no SHA256 block: {base}")
    digest = re.search(rf"(?m)^ ([a-fA-F0-9]{{64}})\s+\d+\s+{re.escape(index_path)}$", sha_block[1])
    if digest is None:
        raise RuntimeError(f"signed Release has no SHA256 entry for {index_path}")
    archive = curl(f"{base}/{index_path}")
    if hashlib.sha256(archive).hexdigest().lower() != digest[1].lower():
        raise RuntimeError(f"signed Packages digest mismatch: {base}/{index_path}")
    return gzip.decompress(archive).decode()


def package_versions(index: str, name: str) -> tuple[str, ...]:
    versions: list[str] = []
    for stanza in index.split("\n\n"):
        fields = dict(re.findall(r"(?m)^([A-Za-z-]+): ([^\n]+)$", stanza))
        if fields.get("Package") == name and "Version" in fields:
            versions.append(fields["Version"])
    return tuple(versions)


def package_issue(key: str, pinned: str, index: str, source: str) -> Issue | None:
    name, old = pinned.split("=", 1)
    versions = package_versions(index, name)
    subject = f"{source}: {name}"
    if old not in versions:
        return Issue(key, subject, f"Pinned `{name}={old}` has vanished from the signed {source} Packages index. Available: {', '.join(versions) or '(none)'}. Review before changing the pin.")
    newer = sorted((v for v in versions if compare(v, old) > 0), key=lambda v: VersionOrder(v))
    if newer:
        return Issue(key, subject, f"Pinned `{name}={old}`; newer published version `{name}={newer[-1]}` in the signed {source} Packages index.")
    return None


class VersionOrder:
    def __init__(self, version: str) -> None:
        self.version = comparable_tag(version)

    def __lt__(self, other: VersionOrder) -> bool:
        return compare(self.version, other.version) < 0


def release_fields(text: str) -> tuple[str, datetime]:
    version = re.search(r"(?m)^Version: (\S+)$", text)
    date = re.search(r"(?m)^Date: (.+)$", text)
    if version is None or date is None:
        raise RuntimeError("Debian Release lacks Version or Date")
    return version[1], datetime.strptime(date[1], "%a, %d %b %Y %H:%M:%S %Z").replace(tzinfo=timezone.utc)


def comparable_tag(tag: str) -> str:
    if re.fullmatch(r"v?\d+", tag):
        return f"{tag}.0.0"
    if re.fullmatch(r"v?\d+\.\d+", tag):
        return f"{tag}.0"
    return tag


def debian_issue(release: str, base_date: str, major: str) -> Issue | None:
    version, date = release_fields(release)
    if version.split(".")[0] != major:
        raise RuntimeError(f"Debian Release changed major: {version} (target {major})")
    if date.date() > datetime.fromisoformat(base_date).date():
        return Issue("debian-trixie", "Debian trixie point release", f"Builder base `trixie-{base_date}` predates Release `Version: {version}`, `Date: {date.isoformat()}`. Review the base digest and full target-suite closure before rebuilding.")
    return None


def tag_issue(key: str, subject: str, pinned: str, tags: list[str]) -> Issue | None:
    if not tags:
        raise RuntimeError(f"no stable tags for {subject}")
    newest = max(tags, key=VersionOrder)
    if compare(comparable_tag(newest), comparable_tag(pinned)) > 0:
        return Issue(key, subject, f"Pinned `{pinned}`; newest stable release `{newest}`. Review compatibility before changing the pin.")
    return None


def expiry_issue(key: str, subject: str, expiry: datetime, now: datetime, days: int,
                 instruction: str) -> Issue | None:
    if expiry <= now + timedelta(days=days):
        return Issue(key, subject, f"Expires at `{expiry.isoformat()}` (within {days} days). {instruction}")
    return None


def timestamp(value: str) -> datetime:
    result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if result.tzinfo is None:
        raise RuntimeError("expires_at must have a time zone")
    return result


@dataclass(frozen=True, slots=True)
class RefreshPrecondition:
    serial: int
    etag: str


def refresh_command(channel: str, board: str, observed: RefreshPrecondition) -> str:
    return ("gh workflow run publish-release.yml --repo CERALIVE/image-building-pipeline "
            f"-f mode=refresh -f boards={board} -f channel={channel} "
            f"-f expect_serial={observed.serial} -f expect_etag={shlex.quote(observed.etag)}")


def live_manifest(channel: str, board: str, now: datetime) -> Issue | None:
    url = f"https://images.ceralive.tv/channels/{channel}/{board}.json"
    response = command(["curl", "--silent", "--show-error", "--location", "--max-time", "35",
                        "--write-out", "\n%{http_code}\n%header{etag}", url]).decode()
    content, code, etag = response.rsplit("\n", 2)
    if code == "404":
        return None
    if code != "200":
        raise RuntimeError(f"channel manifest {url} returned HTTP {code}")
    document = json.loads(content)
    if document.get("board") != board or document.get("channel") != channel:
        raise RuntimeError(f"channel manifest identity mismatch: {url}")
    serial = document["serial"]
    if type(serial) is not int or serial <= 0 or re.fullmatch(r'"[a-fA-F0-9]{32}"', etag) is None:
        raise RuntimeError(f"channel manifest lacks a positive serial or quoted JSON ETag: {url}")
    return expiry_issue(f"channel-{channel}-{board}", f"Channel manifest {channel}/{board}",
                        timestamp(document["expires_at"]), now, 30,
                        f"Refresh the current signed manifest without republishing parts:\n\n```sh\n{refresh_command(channel, board, RefreshPrecondition(serial, etag))}\n```\n")


def armbian_issue(snapshot: Snapshot, name: str, version: str, rows: list[Package], *,
                  firmware: FirmwareContent | None = None) -> Issue | None:
    arch = arch_for(name)
    exact_arch = [row for row in rows if row.version == version and row.architecture == arch]
    reason = ""
    if len(exact_arch) > 1:
        reason = "ambiguous exact pin"
    elif not exact_arch:
        reason = "wrong architecture" if any(row.version == version for row in rows) else "missing exact pin"
    elif firmware is not None and exact_arch[0].firmware_content() != firmware:
        reason = ("same-version digest/size changed; "
                  f"pinned `{firmware['archive_sha256']}` / {firmware['compressed_bytes']} bytes / "
                  f"{firmware['installed_kib']} KiB installed, observed `{exact_arch[0].sha256}` / "
                  f"{exact_arch[0].size} bytes / {exact_arch[0].installed_kib} KiB installed")
    elif any(command(["dpkg", "--compare-versions", alternative, "gt", version])
             for alternative in sorted({row.version for row in rows if row.architecture == arch} - {version})):
        reason = "newer while pin is present"
    if not reason:
        return None
    options = sorted({f"`{row.version}:{row.architecture}`" for row in rows})
    alternatives = ", ".join(options[:40]) or "(none)"
    if len(options) > 40:
        alternatives += f" (+{len(options) - 40} more)"
    track = ("shared firmware" if name == FIRMWARE
             else "non-shipping edge-test" if name.endswith("-vendor") else "production edge")
    return Issue(f"armbian-{name}", f"Armbian: {name}",
                 f"`{name}:{arch}` ({track}), pinned `{name}={version}`: {reason}.\n"
                 f"Observed versions/architectures: {alternatives}.\n"
                 f"Signed Release `{snapshot.release_date.isoformat()}` SHA-256 `{snapshot.release_sha256}`; "
                 f"Packages.gz SHA-256 `{snapshot.index_sha256}`.\n"
                 "Index metadata is not proof of payload availability or U-Boot blob identity.")


def observe_armbian(_now: datetime) -> list[Issue]:
    manifest = ROOT / "manifests"
    pinned = specs((manifest / PINS).read_text())
    with TemporaryDirectory(prefix="armbian-watch-") as location:
        work = Path(location)
        env = {"PATH": os.environ["PATH"], "LANG": "C.UTF-8", "HOME": location, "TMPDIR": location}
        shell('source "$1/lib/shared/firmware-content.sh"; firmware_content_read "$2" "$3"',
              [str(manifest / CONTENT), f"{FIRMWARE}={pinned[FIRMWARE]}"], env)
        content = json.loads((manifest / CONTENT).read_text())
        snapshot = Archive(Path(os.environ["ARMBIAN_KEYRING_PATH"]),
                           os.environ["ARMBIAN_APT_KEYRING_SHA256"], work / "verified").verify(None)
        packages = package_index(snapshot.index, pinned)
        return [finding for name, version in sorted(pinned.items())
                if (finding := armbian_issue(snapshot, name, version, packages[name],
                                             firmware=content if name == FIRMWARE else None))]


def observe_other(now: datetime) -> list[Issue]:
    issues: list[Issue] = []
    dockerfile = (ROOT / "ci/Dockerfile").read_text()
    base_date = re.search(r"debian:trixie-(\d{8})-slim", dockerfile)
    target = (ROOT / "manifests/target-release.env").read_text()
    major = re.search(r'OS_VERSION_ID:=(\d+)', target)
    if base_date is None or major is None:
        raise RuntimeError("builder base date or Debian major is not pinned")
    baseline = datetime.strptime(base_date[1], "%Y%m%d").date().isoformat()
    debian = verified_release("https://deb.debian.org/debian/dists/trixie/InRelease",
                              "/usr/share/keyrings/debian-archive-keyring.gpg")
    if finding := debian_issue(debian, baseline, major[1]):
        issues.append(finding)

    mkosi_pin = (ROOT / ".mkosi-version").read_text().strip()
    mkosi_json = json.loads(command(["gh", "api", "repos/systemd/mkosi/releases/latest"]))
    if finding := tag_issue("mkosi", "mkosi", mkosi_pin, [mkosi_json["tag_name"].lstrip("v")]):
        issues.append(finding)

    family = (ROOT / "manifests/families/rk3588.yaml").read_text()
    kernel = re.search(r"(?m)^\s+tag: (v7\.2(?:\.\d+)?)\s*$", family)
    if kernel is None:
        raise RuntimeError("missing production v7.2 kernel tag")
    refs = command(["git", "ls-remote", "--tags", "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git",
                    "refs/tags/v7.2.*"]).decode()
    stable = re.findall(r"refs/tags/(v7\.2\.\d+)\s*$", refs, re.M)
    if finding := tag_issue("kernel-v7.2", "Linux stable v7.2.x", kernel[1], stable + [kernel[1]]):
        issues.append(finding)

    firstparty_key = os.environ["FIRST_PARTY_KEYRING_PATH"]
    indexes = {arch: signed_packages(f"https://apt.ceralive.tv/dists/stable/binary-{arch}",
                                      "Packages.gz", firstparty_key) for arch in ("amd64", "arm64")}
    image = image_pins(ROOT)
    for pin in image:
        if pin.package not in APP_COMPONENTS:
            continue
        index = indexes[pin.arch]
        if finding := package_issue(f"first-party-{pin.package}-{pin.arch}",
                                    f"{pin.package}={pin.version}", index, f"CeraLive stable/{pin.arch}"):
            issues.append(finding)

    certificate = base64.b64decode(os.environ["APT_CLIENT_CRT_B64"], validate=True)
    enddate = command(["openssl", "x509", "-noout", "-enddate"], input_bytes=certificate).decode().strip()
    if not enddate.startswith("notAfter="):
        raise RuntimeError("openssl did not report certificate notAfter")
    cert_expiry = datetime.strptime(enddate.removeprefix("notAfter="), "%b %d %H:%M:%S %Y %Z").replace(tzinfo=timezone.utc)
    if finding := expiry_issue("apt-client-cert", "Image APT client certificate", cert_expiry, now, 120,
                               "Rotate the image repository secret and packaged credential; never paste certificate bytes into this issue."):
        issues.append(finding)

    boards = sorted(path.stem for path in (ROOT / "manifests/boards").glob("*.yaml"))
    for channel in CHANNELS:
        for board in boards:
            if finding := live_manifest(channel, board, now):
                issues.append(finding)
    return issues


def scoped(key: str, scope: str) -> bool:
    return re.fullmatch(r"[a-z0-9-]+", key) is not None and key.startswith("armbian-") == (scope == "armbian")


def reconcile(issues: list[Issue], scope: str) -> None:
    desired = {issue.key: issue for issue in issues}
    if len(desired) != len(issues) or not all(scoped(key, scope) for key in desired):
        raise RuntimeError("duplicate or out-of-scope watcher input identity")
    label = []
    if scope == "other":
        command(["gh", "label", "create", LABEL, "--color", "0E8A16", "--force",
                 "--description", "Scheduled pinned-input and expiry watch"])
        label = ["--label", LABEL]
    existing = json.loads(command(["gh", "issue", "list", *label, "--state", "open",
                                   "--limit", "1000", "--json", "number,title,body,author"]))
    if len(existing) >= 1000:
        raise RuntimeError("issue list truncated; refusing reconciliation")
    by_key = {}
    for row in existing:
        # The independent Armbian job can create issues without a repository
        # label. Ignore unrelated users' issues even if they mimic our title.
        if scope == "armbian" and (row.get("author") or {}).get("login") != "github-actions[bot]":
            continue
        match = re.match(r"^\[upstream-watch:([a-z0-9-]+)\] ", row["title"])
        if match and scoped(match[1], scope):
            if match[1] in by_key:
                raise RuntimeError(f"multiple open issues for {match[1]}; refusing reconciliation")
            by_key[match[1]] = row
    for key, issue in desired.items():
        old = by_key.get(key)
        if old is None:
            command(["gh", "issue", "create", *label, "--title", issue.title, "--body", issue.body])
        elif old["title"] != issue.title or old["body"] != issue.body:
            command(["gh", "issue", "edit", str(old["number"]), "--title", issue.title, "--body", issue.body])
    for key, old in by_key.items():
        if key not in desired:
            command(["gh", "issue", "close", str(old["number"]), "--comment", "Pinned input is current again; closed by the scheduled issue-only watch."])


def tree_digest() -> str:
    paths = command(["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z"]).split(b"\0")
    digest = hashlib.sha256()
    for raw in sorted(set(paths) - {b""}):
        path = ROOT / os.fsdecode(raw)
        digest.update(raw)
        digest.update(path.read_bytes() if path.is_file() else os.readlink(path).encode())
    return digest.hexdigest()


def forbidden_write_calls(source: ast.AST) -> list[str]:
    forbidden = {"write_text", "write_bytes", "open", "rename", "unlink", "remove", "rmtree", "mkdir", "touch", "write"}
    calls: list[str] = []
    for node in ast.walk(source):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in forbidden:
            calls.append(node.func.attr)
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in {"open", "exec", "eval"}:
            calls.append(node.func.id)
    return calls


def self_test() -> None:
    import textwrap
    from unittest import TestCase
    from unittest.mock import patch

    before = tree_digest()
    fixture = json.loads((ROOT / "ci/fixtures/upstream-watch.json").read_text())
    today = timestamp(fixture["today"])
    # Given a manifest and ETag observed together, independent of the command fixture.
    observed = {"board": "orange-pi-5-plus", "channel": "beta", "serial": 17,
                "expires_at": "2026-10-13T00:00:00Z"}
    etag = '"0123456789abcdef0123456789ABCDEF"'

    def manifest_response(args: list[str]) -> bytes:
        assert args[0] == "curl"
        trailer = args[args.index("--write-out") + 1]
        return (json.dumps(observed) + trailer.replace("%{http_code}", "200")
                .replace("%header{etag}", etag)).encode()

    # When the real issue builder observes the expiring pointer.
    with patch.dict(live_manifest.__globals__, command=manifest_response):
        issue = live_manifest("beta", "orange-pi-5-plus", today)
    assert issue is not None
    issue_command = issue.body.split("```sh\n", 1)[1].split("\n```", 1)[0]
    argv = shlex.split(issue_command)
    fields = dict(argv[i + 1].split("=", 1) for i, arg in enumerate(argv) if arg == "-f")
    workflow = (ROOT / ".github/workflows/publish-release.yml").read_text()
    step = workflow.split("- name: Validate dispatch and candidate provenance", 1)[1]
    validation = textwrap.dedent(step.split("run: |\n", 1)[1].split("      - name:", 1)[0])
    # Then the shell-parsed issue command passes the actual workflow's validation.
    result = subprocess.run(["bash", "-c", validation], check=False, capture_output=True,
                            env=os.environ | {"MODE": fields.get("mode", ""),
                                              "BOARDS": fields.get("boards", ""),
                                              "EXPECT_SERIAL": fields.get("expect_serial", ""),
                                              "EXPECT_ETAG": fields.get("expect_etag", ""),
                                              "EXPECT_KERNEL_VERSION": "",
                                              "EXPECT_DEB_SHA256": ""})
    assert result.returncode == 0, result.stderr.decode()
    assert fields["expect_serial"] == str(observed["serial"])
    assert fields["expect_etag"] == etag
    assert fields["boards"] == observed["board"] and fields["channel"] == observed["channel"]
    for etag in ("", "0123456789abcdef0123456789abcdef",
                 'W/"0123456789abcdef0123456789abcdef"', '"not-an-md5"'):
        with patch.dict(live_manifest.__globals__, command=manifest_response), TestCase().assertRaises(RuntimeError):
            live_manifest("beta", "orange-pi-5-plus", today)
    etag = '"0123456789abcdef0123456789ABCDEF"'
    for serial in (0, -1, True, "17"):
        with patch.dict(live_manifest.__globals__, command=manifest_response), \
                patch.dict(observed, serial=serial), TestCase().assertRaises(RuntimeError):
            live_manifest("beta", "orange-pi-5-plus", today)
    debian = fixture["debian"]
    assert debian_issue(debian["current"], debian["pinned_date"], "13") is None
    changed = debian_issue(debian["newer"], debian["pinned_date"], "13")
    assert changed and "13.1" in changed.body and debian["pinned_date"] in changed.body
    pkg = fixture["packages"]
    assert package_issue("armbian-test", pkg["pinned"], pkg["current"], "Armbian") is None
    changed = package_issue("armbian-test", pkg["pinned"], pkg["newer"], "Armbian")
    assert changed and pkg["pinned"] in changed.body and package_versions(pkg["vanished"], "armbian-firmware-full")[0] in changed.body
    vanished = package_issue("armbian-test", pkg["pinned"], pkg["vanished"], "Armbian")
    assert vanished and "vanished" in vanished.body
    # BEGIN scoped Armbian behavior
    from io import StringIO
    from tempfile import TemporaryFile

    name, version = pkg["pinned"].split("=")
    key = f"armbian-{name}"
    original = Package(name, version, "all", "pool/firmware.deb", "a"*64, 10, 11)
    snapshot = Snapshot(today, "c"*64, "d"*64, Path("fixture-does-not-read"))
    for description, values in fixture["armbian_cases"].items():
        rows = [Package(name, ver, arch, "pool/firmware.deb", sha*64, size, kib)
                for ver, arch, sha, size, kib in values]
        finding = armbian_issue(snapshot, name, version, rows, firmware=original.firmware_content())
        if description == "current":
            assert finding is None
        else:
            assert finding is not None and finding.key == key, description
            assert description.split(" (")[0] in finding.body, (description, finding.body)
            assert pkg["pinned"] in finding.body and snapshot.index_sha256 in finding.body
            assert f"`{name}:all`" in finding.body

    writes = []
    bot = {"login": "github-actions[bot]"}
    open_issues = [{"number": 1, "title": f"[upstream-watch:{key}] previous", "body": "", "author": bot},
                   {"number": 2, "title": "[upstream-watch:mkosi] previous", "body": "", "author": bot},
                   {"number": 3, "title": f"[upstream-watch:{key}] other user", "body": "",
                    "author": {"login": "contributor"}}]
    def issue_service(args: list[str]) -> bytes:
        if args[:3] == ["gh", "label", "create"]:
            return b""
        if args[:3] == ["gh", "issue", "list"]:
            return json.dumps(open_issues).encode()
        assert args[:3] in (["gh", "issue", "create"], ["gh", "issue", "edit"], ["gh", "issue", "close"]), args
        writes.append(args)
        return b""

    def interrupted(_now: datetime) -> list[Issue]:
        raise failure

    for failure in (StreamError("signature rejected"), TimeoutError("network timeout"),
                    StreamError("malformed index"), KeyError("missing first-party credential")):
        with patch.dict(globals(), observe_armbian=interrupted, command=issue_service):
            with patch("sys.stdout", new_callable=StringIO) as stdout, patch("sys.stderr", new_callable=StringIO):
                assert run_scope("observe", "armbian") == 1 and stdout.getvalue() == ""
        assert not writes
    for bad_index in ("Package: invalid\nunexpected line\n", "Package: twice\nPackage: twice\n"):
        with TestCase().assertRaises(StreamError):
            list(stanzas(StringIO(bad_index)))
    committed = json.loads((ROOT / "manifests" / CONTENT).read_text())
    index = (f"Package: {name}\nVersion: {committed['version']}\nArchitecture: all\n"
             f"Filename: pool/firmware.deb\nSHA256: {committed['archive_sha256']}\n"
             f"Size: {committed['compressed_bytes']}\nInstalled-Size: {committed['installed_kib']}\n"
             "Description: fixture description\n Version: is shown in the help\n"
             "\tPackage: names a package\n Architecture: is an example\n .\n another paragraph\n"
             "X-Fixture.Help: unrelated extension\n")
    for field, broken in (("", ""), ("Architecture: all\n", "Architecture: all\n garbage\n"),
                          ("Architecture: all\n", " Architecture: all\n"),
                          (f"Version: {committed['version']}\n", "Version: 99999999999999999:1.0\n"),
                          ("Architecture: all\n", "Architecture: -all\n"),
                          ("Description: fixture description\n", "not a field\nDescription: fixture description\n"),
                          ("X-Fixture.Help: unrelated extension\n", "-Bad: malformed field name\n"),
                          ("Architecture: all\n", "Architecture: all\nArchitecture: all\n")):
        example = index.replace(field, broken, 1) if field else index
        with TemporaryFile(mode="w+", encoding="utf-8") as source:
            print(example, file=source)
            source.flush()
            snapshot_file = Snapshot(today, "c"*64, "d"*64, Path(f"/proc/self/fd/{source.fileno()}"))
            with patch.object(Archive, "verify", return_value=snapshot_file), \
                    patch.dict(os.environ, ARMBIAN_KEYRING_PATH="fixture", ARMBIAN_APT_KEYRING_SHA256="fixture"), \
                    patch.dict(globals(), command=issue_service), \
                    patch("sys.stdout", new_callable=StringIO) as stdout, patch("sys.stderr", new_callable=StringIO):
                status = run_scope("observe", "armbian")
            with patch.dict(globals(), command=issue_service), patch("sys.stdin", StringIO(stdout.getvalue())), \
                    patch("sys.stdout", new_callable=StringIO):
                if status == 0:
                    assert run_scope("reconcile", "armbian") == 0
        if field:
            assert status == 1 and not stdout.getvalue() and not writes, (broken, status, writes)
        else:
            assert status == 0 and ["gh", "issue", "close", "1"] in [row[:4] for row in writes], writes
        writes.clear()
    missing = armbian_issue(snapshot, name, version, [])
    assert missing is not None
    with patch.dict(globals(), observe_other=interrupted, observe_armbian=lambda _now: [missing],
                    command=issue_service):
        with patch("sys.stdout", new_callable=StringIO) as first, patch("sys.stderr", new_callable=StringIO):
            assert run_scope("observe", "other") == 1 and first.getvalue() == ""
        with patch("sys.stdout", new_callable=StringIO) as second:
            assert run_scope("observe", "armbian") == 0
        with patch("sys.stdin", StringIO(second.getvalue())):
            assert run_scope("reconcile", "armbian") == 0
        assert [row[:4] for row in writes] == [["gh", "issue", "edit", "1"]], writes
        with patch("sys.stdin", StringIO(second.getvalue())), patch("sys.stderr", new_callable=StringIO):
            assert run_scope("reconcile", "other") == 1
        assert len(writes) == 1
        reconcile([], "other")
        reconcile([], "armbian")
        assert [row[:4] for row in writes[1:]] == [
            ["gh", "issue", "close", "2"], ["gh", "issue", "close", "1"]], writes
    # END scoped Armbian behavior
    assert tag_issue("mkosi", "mkosi", "26", ["26"]) is None
    assert "27" in tag_issue("mkosi", "mkosi", "26", ["27"]).body
    assert tag_issue("kernel", "kernel", "v7.2", ["v7.2.0"]) is None
    assert "v7.2.1" in tag_issue("kernel", "kernel", "v7.2", ["v7.2.1"]).body
    assert package_issue("first-party", "cerastream=2026.9.6",
                         "Package: cerastream\nVersion: 2026.9.7\n\n", "CeraLive")
    assert expiry_issue("cert", "cert", today + timedelta(days=100), today, 120, "Rotate")
    assert expiry_issue("cert", "cert", today + timedelta(days=140), today, 120, "Rotate") is None
    manifest = fixture["manifest"]
    cmd = refresh_command(manifest["channel"], manifest["board"],
                          RefreshPrecondition(manifest["serial"], manifest["etag"]))
    assert cmd == manifest["refresh_command"]
    expiring = expiry_issue("channel", "channel", timestamp(manifest["expiring_20_days"]["expires_at"]),
                            today, 30, cmd)
    assert expiring and cmd in expiring.body
    assert expiry_issue("channel", "channel", timestamp(manifest["expiring_60_days"]["expires_at"]),
                        today, 30, cmd) is None
    assert forbidden_write_calls(ast.parse(fixture["forbidden_pin_write"])) == ["write_text"]
    assert forbidden_write_calls(ast.parse(Path(__file__).read_text())) == []
    try:
        command(["git", "add", "manifests/first-party-deb-versions.txt"])
    except RuntimeError:
        pass
    else:
        raise AssertionError("command allowlist permitted a pin write")
    assert tree_digest() == before, "self-test mutated the repository tree"
    print("PASS: Armbian exact identity/change classifications, isolated issue reconciliation and failure preservation; "
          "other probes, refresh workflow validation, no pin writes, entire checkout byte-identical")


def run_scope(mode: str, scope: str) -> int:
    try:
        if mode == "observe":
            observer = observe_armbian if scope == "armbian" else observe_other
            issues = observer(datetime.now(timezone.utc))
            print(json.dumps({"scope": scope, "issues": [asdict(issue) for issue in issues]}, sort_keys=True))
        else:
            receipt = sys.stdin.read(120001)
            if len(receipt) > 120000:
                raise RuntimeError("oversized observation receipt")
            document = json.loads(receipt)
            if set(document) != {"scope", "issues"} or document["scope"] != scope or type(document["issues"]) is not list:
                raise RuntimeError("missing or out-of-scope observation receipt")
            if any(type(row) is not dict or set(row) != {"key", "subject", "finding"}
                   or any(type(value) is not str for value in row.values()) for row in document["issues"]):
                raise RuntimeError("invalid observation issues")
            issues = [Issue(**row) for row in document["issues"]]
            reconcile(issues, scope)
            print(f"Reconciled {len(issues)} {scope} input issue(s).")
    except (KeyError, PinError, OSError, ValueError, TypeError, RuntimeError, subprocess.SubprocessError,
            StreamError, SEALED["SealedError"]) as exc:
        status = "observation failed; issues untouched" if mode == "observe" else "reconciliation incomplete"
        print(f"{scope} upstream watch {status}: {exc}", file=sys.stderr)
        return 1
    return 0


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        self_test()
        return 0
    if len(sys.argv) != 3 or sys.argv[1] not in ("observe", "reconcile") or sys.argv[2] not in ("armbian", "other"):
        print("usage: upstream-watch.py --self-test | {observe,reconcile} {armbian,other}", file=sys.stderr)
        return 2
    return run_scope(sys.argv[1], sys.argv[2])


if __name__ == "__main__":
    sys.exit(main())
