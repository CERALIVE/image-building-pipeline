"""Compare the slot and controller with pinned master on actual sweep output."""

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
                  bluetooth: str = "brcm/fixture*.bin") -> tuple[
                      Path, dict[str, str], subprocess.CompletedProcess[bytes], Snapshot]:
    root = work / "root"
    modules = root / "usr/lib/modules/fixture"
    modules.mkdir(parents=True)
    (modules / "modules.builtin").write_text("kernel/drivers/fixture.ko\n")
    (modules / "modules.builtin.modinfo").write_bytes(
        f"fixture.file=drivers/fixture\0fixture.firmware={declaration}\0".encode())
    (root / "lib").symlink_to("usr/lib")
    info = root / "var/lib/dpkg/info"
    info.mkdir(parents=True)
    for name, paths in zip(("armbian-firmware-full", "other"), claims, strict=True):
        (info / f"{name}.list").write_text("".join(f"{path}\n" for path in paths))
    firmware = root / "usr/lib/firmware"
    for name in (*image_verify.FIRMWARE_FLOOR, "unused"):
        (firmware / name).mkdir(parents=True, exist_ok=True)
    (firmware / "brcm/fixture.bin").touch()
    for name, kind in nodes.items():
        target = firmware / name
        target.parent.mkdir(parents=True, exist_ok=True)
        if kind == "directory":
            target.mkdir()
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
    params = {"FIRMWARE_SWEEP_PREFIXES": "unused", "FIRMWARE_SWEEP_FILES": ROM,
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
        controller.validate_verification(wire, IDENTITY, {}, [], ({"unused": "directory", ROM: "file"}, {"brcm"}))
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
        ("plain unused", control, {ROM: "file"}, (), (), (), False),
        ("plain exact", ROM, {ROM: "file"}, (ROM,), (), (), False),
        ("plain wrong type", ROM, {ROM: control}, (ROM,), (), (), False),
        ("plain absent", ROM, {}, (ROM,), (), (), False),
        ("plain colon glob", "brcm/board:*.bin", {"brcm/board:au.bin": "file"}, ("brcm/board:au.bin",), (), (), False),
        ("unrelated bad pattern", "unrelated/board?.bin", {ROM: "file"}, (), (), (), False),
        ("plain-only wildcard", PATTERN, {ROM: "file"}, (ROM,), (), (ROM,), True),
        ("plain preserved link", control, {ROM: "file", "brcm/alias.bin": "../" + ROM}, (), (), (ROM,), True),
        ("plain required subtree", "brcm/driver.bin", {"unused/code.bin": "file",
            "brcm/driver.bin": "../unused/code.bin"}, ("brcm/driver.bin",), (), ("unused/code.bin",), True),
        ("preserved cross-candidate chain", control, {"unused/anchor.bin": "file",
            "unused/link.bin": "../" + XZ, "brcm/family": "../unused", XZ: "file"},
         (), (), ("unused/anchor.bin", "unused/link.bin"), True),
    ]
    for declaration, nodes, (armbian, other), _, _ in cases():
        if declaration in (PATTERN, PATTERN + ".xz") or set(nodes) - {ROM, CHILD}:
            continue
        if any(path not in claims_for(ROM, CHILD) for path in armbian + other):
            continue
        fixtures.append(("legacy", declaration, nodes,
                         tuple(Path(path).name if path.endswith(ROM) else CHILD for path in armbian),
                         (), (), False))
    for stored in (XZ, ZST):
        alternate = ZST if stored == XZ else XZ
        suffix = Path(stored).suffix
        fixtures.extend([
            ("unused " + suffix, control, {ROM: "file", stored: "file"}, (stored,), (stored,), (), False),
            ("literal " + suffix, ROM, {stored: "file"}, (stored,), (), (stored,), False),
            ("wildcard " + suffix, PATTERN, {stored: "file"}, (stored,), (), (stored,), False),
            ("stored wildcard " + suffix, PATTERN + suffix, {stored: "file", alternate: "file"},
             (stored,), (alternate,), (stored,), False),
            ("stored literal " + suffix, stored, {stored: "file", alternate: "file"},
             (stored,), (alternate,), (stored,), False),
            ("Bluetooth relay " + suffix, control, {"brcm/bt.bin": "../" + stored, stored: control},
             (stored,), (), (stored, "brcm/bt.bin"), False),
            ("preserved alias " + suffix, control, {"brcm/alias.bin": "../" + stored, stored: "file"},
             (stored,), (), (stored, "brcm/alias.bin"), False),
            ("driver rooted chain " + suffix, "driver.bin", {"driver.bin": "/" + "usr/lib/firmware/" + stored,
             stored: control}, ("driver.bin",), (), (stored,), False),
            ("unneeded dangling alias " + suffix, control, {stored: "absent"}, (), (stored,), (), False),
            ("unused escaping alias " + suffix, control, {stored: "../../../../canary"}, (), (stored,), (), False),
            ("unsafe compressed node " + suffix, control, {stored: "directory"}, (), (), (), True),
        ])
    equal = compressed = refused = 0
    for label, ref, nodes, claims, extra, required, unsafe in fixtures:
        results = []
        with tempfile.TemporaryDirectory() as temporary:
            for flavor, path, verifier, vm in (("base", source, narrow_verify, narrow_vm),
                                               ("head", ROOT, image_verify, image_vm)):
                work = Path(temporary) / flavor
                bluetooth = "brcm/bt*.bin" if label.startswith("Bluetooth") else "brcm/fixture*.bin"
                root, params, sweep, original = writer_output(work, ref, nodes, (claims_for(*claims), ()), path, bluetooth)
                after = snapshot(root)
                if flavor == "head" and unsafe:
                    assert sweep.returncode and b"nothing pruned" in sweep.stdout, (label, sweep)
                    assert after == original, (label, after, original)
                    refused += 1
                    continue
                sweep.check_returncode()
                tar = tar_result(path, work, root)
                slot = assess(verifier, vm, work, root, params)
                if flavor == "head" and set(required) & {XZ, ZST}:
                    firmware = root / "usr/lib/firmware"
                    (firmware / (set(required) & {XZ, ZST}).pop()).unlink()
                    corrupted_slot = assess(verifier, vm, work, root, params)
                    assert corrupted_slot[0] in (MISSING, "slot inventory refused"), (label, corrupted_slot)
                    if label.startswith(("literal", "wildcard", "stored", "driver rooted chain")):
                        assert tar_result(path, work, root)[0] == 1, label
                results.append((after, tar, slot))
                if flavor == "base" and unsafe:
                    assert "unused" not in after and all(name not in after for name in required), label
            if unsafe:
                continue
            before, after = results
            assert {k: v for k, v in before[0].items() if k not in extra} == after[0], label
            assert all(name in before[0] and name not in after[0] for name in extra), label
            for name in required:
                assert after[0][name] == before[0][name], label
            if not label.endswith((".xz", ".zst")):
                assert before == after, (label, before[1:], after[1:])
                equal += 1
            else:
                assert after[1][0] == 0 and after[2][:2] == (None, None), (label, after[1:])
                assert (ROM in after[2][2]["retained"]) == bool(set(required) & {XZ, ZST}), label
                compressed += 1
    print(f"compressed differential: {equal} identical controls, {compressed} compressed cases, {refused} pre-delete refusals")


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
        test_compressed_cleanup_against_narrow(source, narrow, controller)
        test_narrow_retains_its_historical_comparison(source, narrow, controller)
