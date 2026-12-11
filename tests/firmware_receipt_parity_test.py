"""Compare the slot and controller with pinned master on actual sweep output."""

import errno
import os
import subprocess
import sys
import tarfile
import tempfile
from dataclasses import asdict
from functools import cache
from itertools import product
from lzma import compress
from pathlib import Path
from random import Random
from types import ModuleType
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "ci/kernel-runner"
sys.path.insert(0, str(RUNNER))
import image_verify
import image_vm
from image_stream import Identity, StreamError

MASTER = "64fe1594fb254c9f7b56260e7183461681122351"
NARROW = "97abbc0c8d98355214c14a587c06e8b37232e22d"
ROM = "r8a779x_usb3_rom.mem"
PATTERN = "r8a779x_usb3_*.mem"
CHILD = f"{ROM}/child.bin"
XZ = ROM + ".xz"
ZST = ROM + ".zst"
ROM_NAMES = (ROM, XZ, ZST)
X = "invalid candidate firmware reference"
MISSING = f"firmware sweep removed a referenced candidate: {ROM}"
TYPE = f"retained firmware candidate is not a file: {ROM}"
IDENTITY = Identity("fixture", "rock-5b-plus", "a" * 40, 123, "b" * 64)
Snapshot = dict[str, tuple[int, bytes | str | None]]


def load_master(name: str, revision: str = MASTER, directory: str = "ci/kernel-runner") -> ModuleType:
    path = f"{directory}/{name}.py"
    ref = f"{revision}:{path}"
    result = subprocess.run(["git", "-C", str(ROOT), "show", ref], capture_output=True,
                            timeout=10, env=os.environ | {"GIT_MASTER": "1"})
    if result.returncode:
        raise RuntimeError(f"cannot load pinned firmware parity oracle {ref}; use a full Git checkout")
    module = ModuleType(f"pinned_{name}")
    module.__file__ = str(ROOT / path)
    with patch.dict(sys.modules, {module.__name__: module}):
        exec(compile(result.stdout, ref, "exec"), module.__dict__)
    return module


@cache
def payload_for(suffix: str) -> bytes:
    payload = b"firmware"
    if suffix == ".xz":
        return compress(payload)
    if suffix == ".zst":
        return subprocess.run(["zstd", "-qc"], input=payload, check=True,
                              capture_output=True, timeout=10).stdout
    return payload


def writer_output(work: Path, declaration: str, nodes: dict[str, str],
                  claims: tuple[tuple[str, ...], tuple[str, ...]], source: Path,
                  bluetooth: str = "brcm/fixture*.bin", prefix: str = "unused") -> tuple[
                      Path, dict[str, str], subprocess.CompletedProcess[bytes], Snapshot]:
    root = work / "root"
    modules = root / "usr/lib/modules/fixture"
    modules.mkdir(parents=True)
    (modules / "modules.builtin").write_text("kernel/drivers/fixture.ko\n")
    metadata = ["fixture.file=drivers/fixture", *(f"fixture.firmware={ref}" for ref in declaration.splitlines())]
    (modules / "modules.builtin.modinfo").write_bytes(("\0".join(metadata) + "\0").encode())
    (root / "lib").symlink_to("usr/lib")
    info = root / "var/lib/dpkg/info"
    info.mkdir(parents=True)
    for name, paths in zip(("armbian-firmware-full", "other"), claims, strict=True):
        (info / f"{name}.list").write_text("".join(f"{path}\n" for path in paths))
    firmware = root / "usr/lib/firmware"
    for name in (*image_verify.FIRMWARE_FLOOR, *prefix.split()):
        (firmware / name).mkdir(parents=True, exist_ok=True)
    (firmware / "brcm/fixture.bin").touch()
    for name, kind in nodes.items():
        target = root / name[1:] if name.startswith("/") else firmware / name
        target.parent.mkdir(parents=True, exist_ok=True)
        if kind == "directory":
            target.mkdir(exist_ok=True)
        elif kind == "file":
            target.write_bytes(payload_for(target.suffix))
        else:
            target.symlink_to(kind)
    (work / "mkosi").symlink_to(source / "mkosi")
    (work / "manifests").mkdir()
    bt = work / "manifests/rk3588-bluetooth-firmware-roots.txt"
    bt.write_text(f"runtime-composed fixture {bluetooth} # fixture\n")
    canary = work / "canary"
    canary.write_bytes(b"outside the staging root")
    params = {"FIRMWARE_SWEEP_PREFIXES": prefix, "FIRMWARE_SWEEP_FILES": ROM,
              "FIRMWARE_PRESERVED_ROOTS": "brcm"}
    before = snapshot(root)
    result = subprocess.run(
        ["bash", "-euo", "pipefail", "-c",
         'log() { printf "%s\\n" "$*"; }; '
         'source "$1/firmware-sweep.sh"; source "$1/bluetooth-firmware.sh"; '
         'bluetooth_firmware_load "$2"; bluetooth_firmware_snapshot "$3/usr/lib/firmware"; firmware_sweep "$3"',
         "_", str(source / "mkosi/customize"), str(bt), str(root)],
        env=os.environ | params, capture_output=True, timeout=30)
    assert canary.read_bytes() == b"outside the staging root"
    return root, params, result, before


def assess(verifier: ModuleType, controller: ModuleType, work: Path, root: Path,
           params: dict[str, str]) -> tuple[str | None, str | None, dict | None]:
    try:
        proof = verifier.check_firmware(work, root, params, os.environ.copy(), False)
    except (StreamError, subprocess.CalledProcessError) as error:
        return str(error) if isinstance(error, StreamError) else "slot inventory refused", None, None
    wire = {"schema": 1, "verified": True, "build_identity": asdict(IDENTITY), "artifacts": {},
            "slots": [proof | {"slot": slot, "reserve": "fixture"} for slot in ("rootfs_a", "rootfs_b")]}
    host_error = None
    try:
        candidates = dict.fromkeys(params["FIRMWARE_SWEEP_PREFIXES"].split(), "directory") | {ROM: "file"}
        controller.validate_verification(wire, IDENTITY, {}, [], (candidates, {"brcm"}))
    except StreamError as error:
        host_error = str(error)
    return None, host_error, proof


def claims_for(*names: str) -> tuple[str, ...]:
    return tuple(f"/usr/lib/firmware/{name}" for name in names)


def cases():
    claims = (
        ((), ()),
        (claims_for(ROM), ()),
        (claims_for(XZ, ZST), ()),
        (claims_for(*ROM_NAMES), ()),
        (claims_for(ROM), claims_for(XZ, ZST)),
        ((), tuple(f"/lib/firmware/{name}" for name in ROM_NAMES)),
    )
    for present, ownership in product(product((False, True), repeat=3), claims):
        nodes = {name: "file" for name, exists in zip(ROM_NAMES, present, strict=True) if exists}
        for declaration in (ROM, CHILD, "brcm/fixture.bin", "unrelated/../other.bin", "unrelated/board?.bin"):
            yield declaration, nodes, ownership, None, None
        # Basename-only and suffix-qualified direct patterns never protect the
        # plain path from the writer; neither verifier may require it afterward.
        for declaration in (PATTERN, PATTERN + ".xz"):
            yield declaration, nodes, ownership, (None, None), (None, None)
        # A wildcard child protects its literal prefix. Missing Armbian-owned
        # candidates still fail before the declaration grammar is reached.
        missing = not present[0] and bool(ownership[0])
        for declaration in (f"{ROM}/child*.bin", f"{ROM}/child:alpha.bin", f"{ROM}/child alpha.bin"):
            yield declaration, nodes, ownership, (MISSING if missing else X, None), (MISSING if missing else None, None)
    for nodes, declaration in product(
        ({ROM: "directory", CHILD: "file"}, {ROM: "brcm/fixture.bin"},
         {ROM: "dangling", XZ: "file"}, {XZ: "brcm/fixture.bin"}, {ZST: "dangling"}),
        (ROM, CHILD, "brcm/fixture.bin"),
    ):
        if nodes.get(ROM) == "directory" and declaration == "brcm/fixture.bin":
            continue  # The writer refuses to rm -f an unreferenced directory as a named file.
        yield declaration, nodes, (claims_for(*nodes), ()), None, None
    yield f"{ROM}/child*.bin", {ROM: "directory", CHILD: "file"}, (claims_for(CHILD), ()), (TYPE, None), (TYPE, None)
    for declaration in (f"{ROM}/child**.bin", f"{ROM}/child?.bin", f"{ROM}/../child.bin"):
        yield declaration, {ROM: "file"}, (claims_for(ROM), ()), (X, None), (X, None)
    yield f"other/{PATTERN}", {ROM: "file"}, (claims_for(ROM), ()), (None, None), (None, None)


def test_narrow_retains_its_historical_comparison(source: Path, narrow_verify: ModuleType,
                                            narrow_vm: ModuleType) -> None:
    master_verify = load_master("image_verify")
    with patch.dict(sys.modules, {"image_verify": master_verify}):
        master_vm = load_master("image_vm")
    total = equal = syntax = 0
    failures = []
    for declaration, nodes, claims, expect_master, expect_new in cases():
        total += 1
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            root, params, result, original = writer_output(work, declaration, nodes, claims, source)
            result.check_returncode()
            assert not (root / "usr/lib/firmware/unused").exists()
            before = assess(master_verify, master_vm, work, root, params)
            after = assess(narrow_verify, narrow_vm, work, root, params)
            if expect_master is None:
                equal += 1
                valid = before == after
            else:
                syntax += before[:2] != after[:2]
                valid = before[:2] == expect_master and after[:2] == expect_new
                if valid and after[2] is not None and declaration == PATTERN:
                    valid = (ROM in after[2]["removed"] and after[2]["candidate_consumers"][ROM] == ["fixture"])
            if not valid:
                failures.append((declaration, nodes, claims, before[:2], after[:2], expect_master, expect_new))
            if (declaration == PATTERN and ROM in nodes and ({XZ, ZST} & nodes.keys())
                    and set(claims_for(*ROM_NAMES)) <= set(claims[0] + claims[1])):
                # Real tar closure accepts a surviving package-owned alternate
                # (including when a different package owns it).
                firmware = root / "usr/lib/firmware"
                assert not (firmware / ROM).exists()
                for name in {XZ, ZST} & nodes.keys():
                    assert (firmware / name).read_bytes() == original[name][1]
                archive = work / "rootfs.tar"
                with tarfile.open(archive, "w") as tar:
                    tar.add(root, arcname=".")
                exceptions = work / "exceptions"
                exceptions.touch()
                result = subprocess.run(
                    ["bash", str(source / "lib/check-firmware-closure.sh"), str(archive), str(exceptions)],
                    check=True, capture_output=True, text=True, timeout=30)
                assert "checked=1 never-shipped=0 missing=0" in result.stdout, result.stdout
    assert not failures, (len(failures), failures[:12])
    print(f"firmware receipt parity: {total} cases; {equal} identical literal proofs/verdicts; "
          f"{syntax} expected syntax-only verdict changes")


def tar_result(source: Path, work: Path, root: Path) -> tuple[int, str]:
    archive = work / "rootfs.tar"
    with tarfile.open(archive, "w") as tar:
        tar.add(root, arcname=".")
    exceptions = work / "manifests/firmware-closure-exceptions.txt"
    exceptions.touch(exist_ok=True)
    result = subprocess.run(
        ["bash", str(source / "lib/check-firmware-closure.sh"), str(archive), str(exceptions)],
        capture_output=True, text=True, timeout=30)
    return result.returncode, result.stdout.splitlines()[-1] if result.stdout else result.stderr


def snapshot(root: Path) -> Snapshot:
    """Observe every retained entry without following symlinks."""
    fw = root / "usr/lib/firmware"
    return {str(path.relative_to(fw)): (path.lstat().st_mode,
                                       os.readlink(path) if path.is_symlink()
                                       else path.read_bytes() if path.is_file() else None)
            for path in fw.rglob("*")}


def test_compressed_cleanup_against_narrow(source: Path, narrow_verify: ModuleType, narrow_vm: ModuleType) -> None:
    # Same stock writer, tar gate, slot scanner and controller for each revision;
    # only the source trees differ. Non-compressed grammar/type controls keep
    # both verdict and full receipt.
    control = "brcm/fixture.bin"
    fixtures = [
        ("plain unused", control, {ROM: "file"}, (), (), (), ()),
        ("plain exact", ROM, {ROM: "file"}, (ROM,), (), (), ()),
        ("plain wrong type", ROM, {ROM: control}, (ROM,), (), (), ()),
        ("plain absent", ROM, {}, (ROM,), (), (), ()),
        ("plain colon glob", "brcm/board:*.bin", {"brcm/board:au.bin": "file"}, ("brcm/board:au.bin",), (), (), ()),
        ("unrelated bad pattern", "unrelated/board?.bin", {ROM: "file"}, (), (), (), ()),
        ("plain-only wildcard", PATTERN, {ROM: "file"}, (ROM,), (), (), (ROM,)),
        ("plain preserved link", control, {ROM: "file", "brcm/alias.bin": "../" + ROM}, (), (), (), (ROM,)),
        ("plain required subtree", "brcm/driver.bin", {"unused/code.bin": "file",
            "brcm/driver.bin": "../unused/code.bin"}, ("brcm/driver.bin",), (), (), ("unused/code.bin",)),
        ("preserved cross-candidate chain", control, {"unused/anchor.bin": "file",
            "unused/link.bin": "../" + XZ, "brcm/family": "../unused", XZ: "file"},
         (), (XZ,), (), ("unused/anchor.bin", "unused/link.bin")),
    ]
    for declaration, nodes, (armbian, other), _, _ in cases():
        if declaration in (PATTERN, PATTERN + ".xz") or set(nodes) - {ROM, CHILD}:
            continue
        if any(path not in claims_for(ROM, CHILD) for path in armbian + other):
            continue
        fixtures.append(("legacy", declaration, nodes,
                         tuple(Path(path).name if path.endswith(ROM) else CHILD for path in armbian),
                         (), (), ()))
    for stored in (XZ, ZST):
        alternate = ZST if stored == XZ else XZ
        suffix = Path(stored).suffix
        fixtures.extend([
            ("unused " + suffix, control, {ROM: "file", stored: "file"}, (stored,), (stored,), (), ()),
            ("literal " + suffix, ROM, {stored: "file"}, (stored,), (), (stored,), ()),
            ("wildcard " + suffix, PATTERN, {stored: "file"}, (stored,), (), (stored,), ()),
            ("stored wildcard " + suffix, PATTERN + suffix, {stored: "file", alternate: "file"},
             (stored,), (alternate,), (stored,), ()),
            ("stored literal " + suffix, stored, {stored: "file", alternate: "file"},
             (stored,), (alternate,), (stored,), ()),
            ("Bluetooth relay " + suffix, control, {"brcm/bt.bin": "../" + stored, stored: control},
             (stored,), (), (stored, "brcm/bt.bin"), ()),
            ("preserved alias " + suffix, control, {"brcm/alias.bin": "../" + stored, stored: "file"},
             (stored,), (), (stored, "brcm/alias.bin"), ()),
            ("driver rooted chain " + suffix, "driver.bin", {"driver.bin": "/" + "usr/lib/firmware/" + stored,
             stored: control}, ("driver.bin",), (), (stored,), ()),
            ("unneeded dangling alias " + suffix, control, {stored: "absent"}, (), (stored,), (), ()),
            ("unused escaping alias " + suffix, control, {stored: "../../../../canary"}, (), (stored,), (), ()),
            ("suffixed directory " + suffix, control, {stored: "directory"}, (), (), (), ()),
        ])
    equal = compressed = 0
    for label, ref, nodes, claims, extra, required, legacy_removed in fixtures:
        results = []
        corrupted = []
        with tempfile.TemporaryDirectory() as temporary:
            for flavor, path, verifier, vm in (("base", source, narrow_verify, narrow_vm),
                                               ("head", ROOT, image_verify, image_vm)):
                work = Path(temporary) / flavor
                bluetooth = "brcm/bt*.bin" if label.startswith("Bluetooth") else "brcm/fixture*.bin"
                root, params, sweep, original = writer_output(work, ref, nodes, (claims_for(*claims), ()), path, bluetooth)
                after = snapshot(root)
                sweep.check_returncode()
                if legacy_removed:
                    assert {*legacy_removed, "unused"} <= original.keys() - after.keys(), label
                tar = tar_result(path, work, root)
                slot = assess(verifier, vm, work, root, params)
                if set(required) & {XZ, ZST}:
                    firmware = root / "usr/lib/firmware"
                    (firmware / (set(required) & {XZ, ZST}).pop()).unlink()
                    corrupted.append((tar_result(path, work, root), assess(verifier, vm, work, root, params)))
                    if label.startswith(("literal", "wildcard", "stored literal", "driver rooted chain")):
                        assert corrupted[-1][0][0] == 1, label
                    if label.startswith("Bluetooth"):
                        assert corrupted[-1][1][0] == "slot inventory refused", label
                results.append((after, tar, slot))
            assert not corrupted or corrupted[0] == corrupted[1], (label, corrupted)
            before, after = results
            assert {k: v for k, v in before[0].items() if k not in extra} == after[0], label
            assert all(name in before[0] and name not in after[0] for name in extra), label
            for name in required:
                assert after[0][name] == before[0][name], label
            if not extra:
                assert before == after, (label, before[1:], after[1:])
                equal += 1
            else:
                assert before[1:] == after[1:], (label, before[1:], after[1:])
                compressed += 1
    print(f"compressed differential: {equal} exact master matches, {compressed} compressed-only removals")


def alias_target(root: Path, name: Path) -> Path | int:
    path = root / name
    try:
        path.stat()
        endpoint = path.resolve(strict=True)
    except OSError as error:
        if error.errno not in (errno.ENOENT, errno.ENOTDIR, errno.ELOOP):
            raise
        return error.errno
    return Path(os.path.relpath(endpoint, root))


def alias_view(root: Path, omitted: set[str]) -> dict[Path, Path | int]:
    """Measure the surviving alias namespace with kernel stat/realpath, not the planner."""
    fw = root / "usr/lib/firmware"
    pending = [(entry, frozenset()) for entry in fw.rglob("*")
               if entry.is_symlink() and str(entry.relative_to(fw)) not in omitted]
    resolved = {}
    while pending:
        path, parents = pending.pop()
        name = path.relative_to(root)
        endpoint = alias_target(root, name)
        if isinstance(endpoint, Path) and not endpoint.is_relative_to("..") and path.is_dir():
            if endpoint not in parents:
                pending.extend((child, parents | {endpoint}) for child in path.iterdir())
        resolved[name] = endpoint
    return resolved


def graph_cases():
    control = "brcm/fixture.bin"
    compat = "/usr/share/fw-compat/"
    # Firmware 26.11.6 ships these two names outside the deliberately swept
    # intel/ipu directory; neither board's pinned kernel declares the endpoint.
    ipu = "irci_irci_ecr-master_20161208_0213_20170112_1500.bin"
    yield ("pinned Intel IPU", control, {
        f"intel/ipu/{ipu}": "file",
        "intel/ipu3-fw.bin": f"ipu/{ipu}",
        f"intel/{ipu}": f"ipu/{ipu}",
    }, (f"intel/ipu/{ipu}", "intel/ipu3-fw.bin", f"intel/{ipu}"))
    yield ("compressed re-entry", control, {
        "brcm/family": "../../../share/fw-compat", compat + "alias.xz": "../../lib/firmware/" + XZ,
        XZ: "file",
    }, (XZ,))
    yield ("legacy re-entry", control, {
        "brcm/family": "../../../share/fw-compat", compat + "alias.bin": "../../lib/firmware/renesas/code.bin",
        "renesas/code.bin": "file",
    }, ("renesas/code.bin",))
    yield ("legacy empty directory", control, {
        "brcm/a": "../../../share/first", "/usr/share/first/back": "../../lib/firmware",
        "renesas/empty": "directory",
    }, ("renesas/empty",))
    yield ("legacy driver updates", "ddr-fallback.bin", {
        "updates/ddr-fallback.bin": "file",
    }, ("updates/ddr-fallback.bin",))
    yield ("optional alias", f"brcm/shared/{ROM}\n{ROM}", {"brcm/shared": "..", ROM: "file"}, (ROM,))
    yield ("mixed wildcard", PATTERN, {ROM: "file", XZ: "file"}, (ROM, XZ))
    yield ("wrong-type candidate", control, {ROM: "directory", CHILD: "file"}, (CHILD,))
    rng = Random(342)
    fw = "usr/lib/firmware/"
    relays = ("brcm/alias", "brcm/other", "renesas/link", "usr/share/fw-compat/bridge",
              "usr/share/fw-compat/loop")
    relays = tuple(x if x.startswith("usr/") else fw + x for x in relays)
    targets = (*relays, fw + "brcm", fw + "renesas", fw + "renesas/code.bin", fw + ROM, fw + XZ, fw + ZST,
               "usr/share/fw-compat", "usr/share/absent", "../canary")
    for seed in range(96):
        nodes = {"renesas/code.bin": "file"}
        for name in ROM_NAMES:
            if rng.choice((True, False)):
                nodes[name] = "file"
        for link in relays:
            target = rng.choice(targets)
            # Leave the staging tree only for the scratch canary; all other
            # targets can be independently resolved by the host kernel.
            nodes["/" + link] = os.path.relpath(target, str(Path(link).parent))
        claims = tuple(name for name in (*ROM_NAMES, "renesas/code.bin") if rng.choice((True, False)))
        yield (f"graph-{seed}", control, nodes, claims)


def test_graph_reachability(source: Path, narrow_verify: ModuleType, narrow_vm: ModuleType) -> None:
    equal = cleaned = 0
    prefixes = {"pinned Intel IPU": "unused intel/ipu", "legacy driver updates": "unused updates",
                **dict.fromkeys(("optional alias", "mixed wildcard", "compressed re-entry"), "unused")}
    for label, declaration, nodes, claims in graph_cases():
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            results = []
            for flavor, path, verifier, vm in (("master", source, narrow_verify, narrow_vm),
                                               ("candidate", ROOT, image_verify, image_vm)):
                run = work / flavor
                root, params, sweep, before = writer_output(
                    run, declaration, nodes, (claims_for(*claims), ()), path,
                    prefix=prefixes.get(label, "unused renesas"))
                after = snapshot(root)
                if label == "pinned Intel IPU":
                    assert sweep.returncode == 0, (flavor, sweep.stderr.decode())
                    assert "intel/ipu" not in after
                    aliases = {name for name, link in nodes.items() if link.startswith("ipu/")}
                    assert all(after[name] == before[name] for name in aliases)
                    assert not any((root / "usr/lib/firmware" / name).exists() for name in aliases)
                if label == "legacy empty directory":
                    assert "renesas/empty" in before and "renesas" not in after
                    assert not (root / "usr/lib/firmware/brcm/a/back/renesas/empty").exists()
                if label == "legacy driver updates":
                    assert "updates/ddr-fallback.bin" in before and "updates" not in after
                results.append((after, sweep.returncode, tar_result(path, run, root),
                                assess(verifier, vm, run, root, params)))
                if flavor == "master" and label != "wrong-type candidate":
                    sweep.check_returncode()
            (old, old_rc, tar, slot), (new, rc, new_tar, new_slot) = results
            surviving = alias_view(work / "master/root", {XZ, ZST})
            assert alias_view(work / "candidate/root", {XZ, ZST}) == surviving, label
            assert set(new) <= set(old) and all(old[k] == v for k, v in new.items()), label
            assert set(old) - set(new) <= {XZ, ZST}, label
            if label.startswith("graph-"):
                # Each generated alternate is a distinct regular payload. It
                # may survive only if an independently resolved alias sees it.
                reached = set(surviving.values())
                assert set(new) & {XZ, ZST} == {name for name in old.keys() & {XZ, ZST}
                                                if Path("usr/lib/firmware", name) in reached}, label
            assert rc == old_rc, label
            assert (tar, slot) == (new_tar, new_slot), label
            if old == new:
                equal += 1
            else:
                cleaned += 1
            if label == "compressed re-entry":
                assert XZ in new, label
            if label in {"optional alias", "mixed wildcard"}:
                assert new_tar[0] == 0 and new_slot[:2] == (None, None), label
    print(f"graph differential: {equal} exact master matches, {cleaned} compressed-only removals")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temporary:
        source = Path(temporary)
        with subprocess.Popen(
            ["git", "-C", str(ROOT), "archive", NARROW, "lib", "mkosi/customize"],
            env=os.environ | {"GIT_MASTER": "1"}, stdout=subprocess.PIPE,
        ) as archive:
            subprocess.run(["tar", "-x", "-C", str(source)], stdin=archive.stdout, check=True, timeout=30)
            assert archive.wait(timeout=10) == 0
        paths = load_master("firmware_closure_paths", NARROW, "lib")
        with patch.dict(sys.modules, {"firmware_closure_paths": paths}):
            narrow = load_master("image_verify", NARROW)
        with patch.dict(sys.modules, {"image_verify": narrow}):
            controller = load_master("image_vm", NARROW)
        test_graph_reachability(source, narrow, controller)
        test_compressed_cleanup_against_narrow(source, narrow, controller)
        test_narrow_retains_its_historical_comparison(source, narrow, controller)
