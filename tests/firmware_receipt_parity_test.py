"""Compare the slot and controller with pinned master on actual sweep output."""

import os
import subprocess
import sys
import tarfile
import tempfile
from dataclasses import asdict
from itertools import product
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


def load_master(name: str) -> ModuleType:
    path = f"ci/kernel-runner/{name}.py"
    ref = f"{MASTER}:{path}"
    result = subprocess.run(["git", "-C", str(ROOT), "show", ref], capture_output=True,
                            timeout=10, env=os.environ | {"GIT_MASTER": "1"})
    if result.returncode:
        raise RuntimeError(f"cannot load pinned firmware parity oracle {ref}; use a full Git checkout")
    module = ModuleType(f"master_{name}")
    module.__file__ = str(ROOT / path)
    exec(compile(result.stdout, ref, "exec"), module.__dict__)
    return module


def writer_output(work: Path, declaration: str, nodes: dict[str, str],
                  claims: tuple[tuple[str, ...], tuple[str, ...]]) -> tuple[Path, dict[str, str]]:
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
            target.write_bytes(b"firmware")
        else:
            target.symlink_to(kind)
    (work / "mkosi").symlink_to(ROOT / "mkosi")
    (work / "manifests").mkdir()
    bt = work / "manifests/rk3588-bluetooth-firmware-roots.txt"
    bt.write_text("runtime-composed fixture brcm/fixture*.bin # fixture\n")
    params = {"FIRMWARE_SWEEP_PREFIXES": "unused", "FIRMWARE_SWEEP_FILES": ROM,
              "FIRMWARE_PRESERVED_ROOTS": "brcm"}
    subprocess.run(
        ["bash", "-euo", "pipefail", "-c",
         'log() { printf "%s\\n" "$*"; }; '
         'source "$1/firmware-sweep.sh"; source "$1/bluetooth-firmware.sh"; '
         'bluetooth_firmware_load "$2"; bluetooth_firmware_snapshot "$3/usr/lib/firmware"; firmware_sweep "$3"',
         "_", str(ROOT / "mkosi/customize"), str(bt), str(root)],
        env=os.environ | params, check=True, capture_output=True, timeout=30)
    assert not (firmware / "unused").exists(), "stock sweep did not prune its unrelated control"
    return root, params


def assess(verifier: ModuleType, controller: ModuleType, work: Path, root: Path,
           params: dict[str, str]) -> tuple[str | None, str | None, dict | None]:
    try:
        proof = verifier.check_firmware(work, root, params, os.environ.copy(), False)
    except StreamError as error:
        return str(error), None, None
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


def test_post_sweep_firmware_receipts_match_master() -> None:
    master_verify = load_master("image_verify")
    with patch.dict(sys.modules, {"image_verify": master_verify}):
        master_vm = load_master("image_vm")
    total = equal = syntax = 0
    failures = []
    for declaration, nodes, claims, expect_master, expect_new in cases():
        total += 1
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            root, params = writer_output(work, declaration, nodes, claims)
            before = assess(master_verify, master_vm, work, root, params)
            after = assess(image_verify, image_vm, work, root, params)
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
                    assert (firmware / name).read_bytes() == b"firmware"
                archive = work / "rootfs.tar"
                with tarfile.open(archive, "w") as tar:
                    tar.add(root, arcname=".")
                exceptions = work / "exceptions"
                exceptions.touch()
                result = subprocess.run(
                    ["bash", str(ROOT / "lib/check-firmware-closure.sh"), str(archive), str(exceptions)],
                    check=True, capture_output=True, text=True, timeout=30)
                assert "checked=1 never-shipped=0 missing=0" in result.stdout, result.stdout
    assert not failures, (len(failures), failures[:12])
    print(f"firmware receipt parity: {total} cases; {equal} identical literal proofs/verdicts; "
          f"{syntax} expected syntax-only verdict changes")


if __name__ == "__main__":
    test_post_sweep_firmware_receipts_match_master()
