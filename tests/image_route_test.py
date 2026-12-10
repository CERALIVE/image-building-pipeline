#!/usr/bin/env python3
"""Unprivileged image transport regressions; never start QEMU or read credentials."""

import ast
import base64
import errno
import fcntl
import hashlib
import http.client
import io
import json
import os
import pathlib
import runpy
import select
import shlex
import signal
import subprocess
import sys
import tempfile
import tarfile
import time
import threading
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from copy import deepcopy
from dataclasses import asdict
from datetime import datetime, timezone
from itertools import product
from types import SimpleNamespace
from unittest.mock import patch

from bootstrap_metadata_test import PACKAGE_URL, bootstrap_fixture

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "ci/kernel-runner"))
import image_guest
import image_lifecycle
import image_resources
import image_verify
import image_vm
import vm
from image_stream import Identity, Member, StreamError, decode, encode, exact_json, verify_sidecar
from image_capsule import unpack, verification_capsule
from image_policy import load_policy
from image_verify import compare_slot
from image_urls import InputURLError, canonical_url
from vm_process import Cancelled, ChildStatusError, wait


IDENTITY = Identity("fixture-attempt", "rock-5b-plus", "a" * 40, 123, "b" * 64)
ROOT = pathlib.Path(__file__).resolve().parents[1]
KERNEL_PACKAGE = "linux-image-7.2.0-ceralive-rk3588"
KERNEL_FILES = ("kernel-artifact.json", "resolved.config", "built-modules.txt", "SHA256SUMS")


def kernel_metadata_fixture(objects, version, deb="d" * 64):
    files = {
        "kernel-artifact.json": json.dumps({
            "package": KERNEL_PACKAGE, "version": version, "arch": "arm64",
            "kernel_release": KERNEL_PACKAGE.removeprefix("linux-image-"),
            "deb_sha256": deb, "input_fingerprint": "e" * 64, "kernel_epoch": 123,
            "validated_boards": ["rock-5b-plus", "orange-pi-5-plus"],
            "builder_closure": {"base_image": "fixture", "packages": ["gcc=1"], "compiler": "gcc",
                                "dockerfile_sha256": "f" * 64},
        }).encode(),
        "resolved.config": b"CONFIG_MODULES=y\n",
        "built-modules.txt": b"kernel/fixture.ko\n",
    }
    files["SHA256SUMS"] = (
        f"{deb}  {KERNEL_PACKAGE}_{version}_arm64.deb\n" +
        "".join(f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in files.items())
    ).encode()
    result = {}
    for name, data in files.items():
        digest = hashlib.sha256(data).hexdigest()
        obj = objects / digest
        obj.write_bytes(data)
        obj.chmod(0o600)
        result[name] = digest
    return result


def test_released_metadata_staging_follows_manifest_and_refuses_mismatched_policy() -> None:
    for selected, approved, tamper, package, success in (
        (8, 8, False, KERNEL_PACKAGE, True),
        (9, 9, False, KERNEL_PACKAGE, True),
        (8, 9, False, KERNEL_PACKAGE, False),
        (9, 9, True, KERNEL_PACKAGE, False),
        (9, 9, False, "linux-image-7.3.0-ceralive-rk3588", False),
    ):
        with tempfile.TemporaryDirectory() as temporary:
            directory = pathlib.Path(temporary)
            capsule = SimpleNamespace(directory=directory, board=IDENTITY.board)
            policy = kernel_metadata_fixture(directory, f"7.2.0-ceralive{approved}")
            if tamper:
                config = directory / policy["resolved.config"]
                config.write_bytes(config.read_bytes() + b"\n")
                sums = directory / policy["SHA256SUMS"]
                sums.write_text(sums.read_text().replace(
                    policy["resolved.config"], hashlib.sha256(config.read_bytes()).hexdigest()))
            params = {"KERNEL_PACKAGES": package, "ARCH": "arm64",
                      "KERNEL_SOURCE_PACKAGE_VERSION": f"7.2.0-ceralive{selected}"}
            output = directory / "approved"
            try:
                digest = image_guest.stage_kernel_metadata(ROOT, capsule, params, policy, output)
            except StreamError as error:
                assert not success, (selected, approved, error)
            else:
                assert success, (selected, approved, tamper, package)
                assert digest == "d" * 64 and {file.name for file in output.iterdir()} == set(KERNEL_FILES)


def test_measure_populates_only_manifest_selected_release_history() -> None:
    class BeforeBuild(Exception):
        pass

    with tempfile.TemporaryDirectory() as temporary:
        home = pathlib.Path(temporary)
        objects = home / "input"
        objects.mkdir()
        capsule = SimpleNamespace(directory=objects, board=IDENTITY.board, device_root="unused",
                                  source_commit=IDENTITY.commit, epoch=IDENTITY.epoch)
        params = {"KERNEL_PACKAGES": KERNEL_PACKAGE, "ARCH": "arm64",
                  "KERNEL_SOURCE_PACKAGE_VERSION": "7.2.0-ceralive9"}
        job = {"identity": asdict(IDENTITY), "trust": {
            "root_der_sha256": "f" * 64, "os_version": "", "addon_public_object": "", "paseto_public_object": "",
            "kernel_metadata": kernel_metadata_fixture(objects, params["KERNEL_SOURCE_PACKAGE_VERSION"]),
            "repositories": {name: {"suite": "stable", "origin": "unused",
                                    "keyring": hashlib.sha256(b"fixture").hexdigest()}
                             for name in ("firstparty", "bsp", "debian-source")},
        }}
        (objects / hashlib.sha256(b"fixture").hexdigest()).write_bytes(b"fixture")
        copyfile = image_guest.shutil.copyfile

        def copy(src, dst):
            if dst != "/usr/share/keyrings/debian-archive-keyring.gpg":
                return copyfile(src, dst)

        with patch.object(image_guest, "HOME", home), patch.object(image_guest, "resolve", return_value=params), \
                patch.object(image_guest.shutil, "copyfile", copy), \
                patch.object(image_guest, "command", side_effect=BeforeBuild):
            try:
                image_guest.measure(ROOT, capsule, job)
            except BeforeBuild:
                history = home / "kernel-history"
                assert [path.name for path in history.iterdir()] == ["7.2.0-ceralive9"]
                assert {path.name for path in (history / "7.2.0-ceralive9").iterdir()} == set(KERNEL_FILES)
            else:
                raise AssertionError("measurement did not reach sealed source preparation")


def test_slot_firmware_follows_installed_and_builtin_consumers_and_preserves_roots() -> None:
    single_file = "r8a779x_usb3_rom.mem"
    wrong_prefix_types = ("prefix-file", "prefix-symlink-to-dir", "prefix-dangling-symlink")
    wrong_file_types = ("directory-at-file-candidate", "file-symlink-to-file", "file-dangling-symlink", "file-fifo")
    named_file_cases = ("regular-file-candidate", *wrong_file_types)
    for revision, case, failure in (
        (8, "missing-nvidia-unshipped-ref", "removed a referenced candidate: nvidia"),
        (8, "", ""), (9, "", ""), (9, "unused-nvidia", "unreferenced candidate: nvidia"),
        (8, "missing-nvidia", "removed a referenced candidate: nvidia"),
        (8, "suppressed-nouveau", "Nouveau firmware proof differs from the approved module inventory"),
        (8, "never-shipped-nvidia", ""),
        (9, "missing-builtin", "removed a referenced candidate: tegra"),
        (9, "preserved", "preserved firmware directory is absent: iwlwifi"),
        (9, "incomplete", "firmware_sweep_module_refs"),
        (9, "no-refs", "found no installed-module or built-in firmware references"),
        (9, "only-noncandidate-refs", ""),
        (9, "other-candidate", ""),
        (9, "wildcard-candidate", ""),
        *((8, kind, "not a directory: nvidia") for kind in wrong_prefix_types),
        (9, "regular-file-candidate", ""),
        *((9, kind, f"not a file: {single_file}") for kind in wrong_file_types),
    ):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            firmware = root / "usr/lib/firmware"
            modules = root / "usr/lib/modules/7.2.0-ceralive-rk3588"
            modules.mkdir(parents=True)
            (modules / "modules.builtin").write_text("kernel/drivers/fixture.ko\n")
            builtin_ref = ("brcm/fixture.bin" if case in ("no-refs", "only-noncandidate-refs")
                           else "nvidia/retained.bin" if case == "suppressed-nouveau"
                           else "tegra/retained*.bin" if case == "wildcard-candidate"
                           else "tegra/retained.bin")
            (modules / "modules.builtin.modinfo").write_bytes(
                b"fixture.file=drivers/fixture\0" +
                (f"fixture.firmware={builtin_ref}\0".encode() if case != "no-refs" else b""))
            if revision == 8:
                (modules / "nouveau.ko").touch()
            else:
                (modules / "other.ko").touch()
            modinfo = root / "modinfo"
            nvidia_ref = ("nvidia/never-shipped.bin" if case in ("missing-nvidia-unshipped-ref", "never-shipped-nvidia")
                          else "nvidia/retained.bin")
            nouveau_output = ":" if case == "suppressed-nouveau" else f"printf '{nvidia_ref}\\n'"
            other_output = (
                "printf 'nvidia/retained.bin\\n'" if case == "other-candidate"
                else "printf 'ath11k/QCA6390/hw2.0/*\\n'" if case == "wildcard-candidate"
                else f"printf '{single_file}\\n'" if case in named_file_cases
                else ":"
            )
            modinfo.write_text(f"#!/bin/sh\ncase \"$3\" in */nouveau.ko) {nouveau_output};; "
                               f"*/other.ko) {other_output};; *) exit 1;; esac\n")
            modinfo.chmod(0o755)
            policy = root / "manifests/rk3588-bluetooth-firmware-roots.txt"
            policy.parent.mkdir()
            policy.write_text("runtime-composed fixture intel/ibt-* # fixture\n")
            policy.with_name("firmware-closure-exceptions.txt").touch()
            if revision == 8 and not case:
                customize = root / "mkosi/customize"
                customize.mkdir(parents=True)
                reader = ROOT / "mkosi/customize/firmware-sweep.sh"
                # Model a source reader with the historical one-argument API.
                (customize / reader.name).write_text(
                    f"source {shlex.quote(str(reader))}\n"
                    "eval \"$(declare -f firmware_sweep_module_refs | "
                    "sed '1s/^firmware_sweep_module_refs/legacy_refs/')\"\n"
                    "firmware_sweep_module_refs() { [[ $# == 1 ]] && legacy_refs \"$1\"; }\n")
                (customize / "bluetooth-firmware.sh").symlink_to(reader.with_name("bluetooth-firmware.sh"))
            else:
                (root / "mkosi").symlink_to(ROOT / "mkosi", target_is_directory=True)
            roots = ("brcm", "rtl_bt", "rtw88", "rtw89", "rockchip", "mediatek", "iwlwifi", "mrvl/prestera")
            supplied = ("tegra/retained.bin", "nvidia/retained.bin", "intel/ibt-fixture",
                        *(name + "/fixture.bin" for name in roots))
            if case == "wildcard-candidate":
                supplied += ("ath11k/QCA6390/hw2.0/board.bin",)
            if case in named_file_cases:
                supplied += (single_file,)
            if case == "never-shipped-nvidia":
                supplied = tuple(name for name in supplied if not name.startswith("nvidia/"))
            claims = root / "var/lib/dpkg/info/armbian-firmware-full.list"
            claims.parent.mkdir(parents=True)
            claims.write_text("".join(f"/usr/lib/firmware/{name}\n" for name in supplied))
            for name in supplied:
                if ((name.startswith("nvidia/") and revision == 9 and case not in ("unused-nvidia", "other-candidate"))
                        or (case in ("missing-nvidia", "missing-nvidia-unshipped-ref") and name.startswith("nvidia/"))
                        or (case in wrong_prefix_types and name.startswith("nvidia/"))
                        or (case in ("missing-builtin", "no-refs", "only-noncandidate-refs", "suppressed-nouveau")
                            and name.startswith("tegra/"))
                        or (case == "preserved" and name.startswith("iwlwifi/"))):
                    continue
                file = firmware / name
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(b"firmware")
            if case == "prefix-file":
                (firmware / "nvidia").write_bytes(b"not a directory")
            elif case in ("prefix-symlink-to-dir", "prefix-dangling-symlink"):
                (firmware / "nvidia").symlink_to("brcm" if case == "prefix-symlink-to-dir" else "absent")
            elif case in wrong_file_types:
                candidate = firmware / single_file
                candidate.unlink()
                if case == "directory-at-file-candidate":
                    candidate.mkdir()
                elif case == "file-fifo":
                    os.mkfifo(candidate)
                else:
                    target = "brcm/fixture.bin" if case == "file-symlink-to-file" else "absent"
                    candidate.symlink_to(target)
            if case == "incomplete":
                (modules / "modules.builtin.modinfo").unlink()
            params = {
                "FIRMWARE_PRESERVED_ROOTS": "brcm rtl_bt rtw88 rtw89 rockchip mediatek iwlwifi",
                "FIRMWARE_SWEEP_PREFIXES": "tegra nvidia intel amdgpu radeon i915 xe mellanox netronome intel/ipu intel/vsc",
                "FIRMWARE_SWEEP_FILES": "r8a779x_usb3_rom.mem",
            }
            if case == "wildcard-candidate":
                params["FIRMWARE_SWEEP_PREFIXES"] += " ath11k"
            module_list = (b"drivers/gpu/drm/nouveau/nouveau.ko\n" if revision == 8
                           else b"drivers/net/other.ko\n")
            expected = image_verify.approved_modules(module_list, hashlib.sha256(module_list).hexdigest())
            resolved = root / "resolved.json"
            resolved.write_text(json.dumps(params))
            resolved.chmod(0o600)
            selected = hashlib.sha256(resolved.read_bytes()).hexdigest()
            domain = image_vm.verified_firmware_policy(resolved, selected)
            env = os.environ | {"PATH": f"{root}:{os.environ['PATH']}"}
            try:
                proof = image_verify.check_firmware(root, root, params, env, "nouveau.ko" in expected)
            except (StreamError, subprocess.CalledProcessError) as error:
                assert failure and failure in str(error), (revision, case, error)
            else:
                assert not failure, (revision, case)
                nvidia_retained = (revision == 8 and case != "never-shipped-nvidia") or case == "other-candidate"
                assert ("nvidia" in proof["retained"]) == nvidia_retained
                assert ("nvidia" in proof["removed"]) != nvidia_retained
                assert {"intel", *roots}.issubset(proof["retained"])
                if case == "only-noncandidate-refs":
                    assert proof["firmware_references"] == []
                else:
                    assert "tegra" in proof["retained"]
                    assert any("fixture (built-in)" in ref for ref in proof["firmware_references"])
                assert proof["nouveau_present"] is (revision == 8)
                if revision == 8:
                    assert f"{nvidia_ref}\t7.2.0-ceralive-rk3588/nouveau.ko" in proof["firmware_references"]
                    assert proof["candidate_consumers"]["nvidia"] == ["nouveau"]
                assert proof["examined_firmware_references"] == (
                    2 if revision == 8 or case in ("other-candidate", "regular-file-candidate", "wildcard-candidate") else 1)
                if case == "wildcard-candidate":
                    row = "ath11k/QCA6390/hw2.0/*\t7.2.0-ceralive-rk3588/other.ko"
                    assert "ath11k" in proof["retained"] and "ath11k" not in proof["removed"]
                    assert proof["candidate_consumers"]["ath11k"] == ["other"]
                    assert proof["candidate_consumers"]["tegra"] == ["fixture"]
                    assert row in proof["firmware_references"]
                    assert proof["retention_scan"]["candidate_rows"]["ath11k"] == [row]
                if case == "regular-file-candidate":
                    assert single_file in proof["retained"]
                    assert proof["retention_scan"]["candidate_types"][single_file] == "file"
                    assert proof["candidate_consumers"][single_file] == ["other"]
                receipt = {
                    "schema": 1, "verified": True, "build_identity": asdict(IDENTITY), "artifacts": {},
                    "slots": [proof | {"slot": slot, "reserve": "fixture"} for slot in ("rootfs_a", "rootfs_b")],
                }
                image_vm.validate_verification(receipt, IDENTITY, {}, expected, domain)
                if case == "wildcard-candidate":
                    for path in ("ath11k/*/board.bin", "ath11k/**", "ath11k/../*",
                                 "ath11k//name*", "ath11k/board?.bin", "intel/*"):
                        try:
                            image_verify.candidate_consumers({"ath11k": "directory"}, [f"{path}\tother.ko"])
                        except StreamError:
                            pass
                        else:
                            raise AssertionError(f"accepted invalid candidate firmware reference: {path}")
                if (revision, case) in ((8, ""), (9, "other-candidate"), (9, "only-noncandidate-refs"),
                                         (9, "regular-file-candidate")):
                    assert_single_firmware_faults_are_rejected(receipt, expected, domain)
                if case == "other-candidate":
                    assert proof["candidate_consumers"]["nvidia"] == ["other"]
                    select_rows = image_verify.firmware_rows
                    with patch.object(image_verify, "firmware_rows", side_effect=lambda refs, candidates: [
                        row for row in select_rows(refs, candidates) if not row.endswith("/other.ko")
                    ]):
                        dropped = image_verify.check_firmware(root, root, params, env, False)
                    assert dropped["candidate_consumers"]["nvidia"] == ["other"]
                    assert dropped["examined_firmware_references"] == 2 and "nvidia" in dropped["retained"]
                    altered = deepcopy(receipt)
                    altered["slots"][0].update(dropped)
                    reject_firmware_receipt(altered, expected, domain, "lost emitted other.ko row")
                    omitted_params = params | {
                        "FIRMWARE_SWEEP_PREFIXES": " ".join(
                            name for name in params["FIRMWARE_SWEEP_PREFIXES"].split() if name != "nvidia"),
                    }
                    omitted = image_verify.check_firmware(root, root, omitted_params, env, False)
                    assert "nvidia" not in omitted["candidate_consumers"]
                    assert "nvidia" not in omitted["retention_scan"]["present"]
                    altered["slots"][0].update(omitted)
                    reject_firmware_receipt(altered, expected, domain, "omitted referenced candidate after scanning")


def test_tar_and_slot_firmware_agree_on_declaration_syntax_and_targets() -> None:
    rom = "r8a779x_usb3_rom.mem"
    # Each row supplies the declaration, package-owned file, its presence, and
    # both verdicts. Directory retention is deliberately coarser than closure.
    cases = [
        (rom, rom, True, True, True),
        ("r8a779x_usb3_*.mem", rom, True, True, True),
        ("r8a779x_usb3_*.mem", rom, False, False, False),
        ("r8a779x_usb3_*rom.*", rom, True, True, True),
        ("r8a779x_usb3_*.mem", rom + ".xz", False, False, False),
        ("r8a779x_usb3_*.mem", "unrelated.mem", False, True, True),
        ("ath11k/board:*.bin", "ath11k/board:alpha.bin", True, True, True),
        ("ath11k/hw2.0/*", "ath11k/hw2.0/board.bin", True, True, True),
        ("ath11k/board alpha.bin", "ath11k/board alpha.bin", True, True, True),
        ("ath11k/board*.bin", "ath11k/board0.bin.zst", True, True, True),
        ("ath11k/board*.bin", "ath11k/board0.bin", False, False, True),
        ("ath*/board.bin", "ath11k/board.bin", True, False, False),
        ("ath11k/board**.bin", "ath11k/board.bin", True, False, False),
        ("ath11k/board?.bin", "ath11k/board0.bin", True, False, False),
        ("ath11k/board[0].bin", "ath11k/board0.bin", True, False, False),
        ("ath11k/board\\*.bin", "ath11k/board.bin", True, False, False),
        ("ath11k/board *.bin", "ath11k/board alpha.bin", True, False, False),
        ("ath11k/../board.bin", "ath11k/board.bin", True, False, False),
        ("ath11k//board.bin", "ath11k/board.bin", True, False, False),
        # A basename wildcard must not cross a parent boundary or match a
        # listed structural directory as though it were a package-owned file.
        ("ath11k/*", "ath11k/hw2.0/board.bin", False, True, True),
        ("board*.bin", "ath11k/board0.bin", False, True, True),
    ]
    failures = []
    for declaration, owned, present, expect_tar, expect_slot in cases:
        with tempfile.TemporaryDirectory() as temporary:
            work = pathlib.Path(temporary)
            root = work / "root"
            firmware = root / "usr/lib/firmware"
            modules = root / "usr/lib/modules/fixture"
            modules.mkdir(parents=True)
            (modules / "modules.builtin").write_text("kernel/drivers/fixture.ko\n")
            (modules / "modules.builtin.modinfo").write_bytes(
                f"fixture.file=drivers/fixture\0fixture.firmware={declaration}\0".encode())
            claims = root / "var/lib/dpkg/info/armbian-firmware-full.list"
            claims.parent.mkdir(parents=True)
            parents = [str(p) for p in pathlib.PurePosixPath(owned).parents if p.parts]
            if owned == rom + ".xz":
                # A different package's merged-/lib claim still blocks removal.
                claims.touch()
                (claims.parent / "other-firmware.list").write_text(f"/lib/firmware/{owned}\n")
            else:
                claims.write_text("".join(f"/usr/lib/firmware/{path}\n" for path in [owned, *parents]))
            for name in (*image_verify.FIRMWARE_FLOOR, *parents):
                (firmware / name).mkdir(parents=True, exist_ok=True)
            (firmware / "brcm/fixture.bin").touch()
            (work / "mkosi").symlink_to(ROOT / "mkosi", target_is_directory=True)
            (work / "manifests").mkdir()
            (work / "manifests/rk3588-bluetooth-firmware-roots.txt").write_text(
                "runtime-composed fixture brcm/fixture*.bin # fixture\n")
            (work / "manifests/firmware-closure-exceptions.txt").touch()
            if present:
                (firmware / owned).write_bytes(b"firmware")
            params = {
                "FIRMWARE_SWEEP_PREFIXES": "ath11k ath11k/hw2.0 unused",
                "FIRMWARE_SWEEP_FILES": rom,
                "FIRMWARE_PRESERVED_ROOTS": "",
            }
            if declaration == "board*.bin":
                (firmware / "ath11k").rmdir()
            if declaration == "ath11k/*":
                (firmware / "ath11k/hw2.0").rmdir()
            (root / "lib").symlink_to("usr/lib")
            archive = work / "rootfs.tar"
            with tarfile.open(archive, "w") as tar:
                tar.add(root, arcname=".")
            exceptions = work / "exceptions"
            exceptions.touch()
            closure = subprocess.run(
                ["bash", str(ROOT / "lib/check-firmware-closure.sh"), str(archive), str(exceptions)],
                capture_output=True, text=True, timeout=30)
            try:
                proof = image_verify.check_firmware(work, root, params, os.environ.copy(), False)
                slot = True
            except StreamError as error:
                slot = False
                proof_error = str(error)
            if (closure.returncode == 0, slot) != (expect_tar, expect_slot):
                failures.append((declaration, owned, present, closure.returncode,
                                 closure.stderr.strip(), slot, proof if slot else proof_error))
            if slot and expect_slot:
                resolved = work / "resolved.json"
                resolved.write_text(json.dumps(params))
                resolved.chmod(0o600)
                domain = image_vm.verified_firmware_policy(resolved, hashlib.sha256(resolved.read_bytes()).hexdigest())
                receipt = {
                    "schema": 1, "verified": True, "build_identity": asdict(IDENTITY), "artifacts": {},
                    "slots": [proof | {"slot": label, "reserve": "fixture"} for label in ("rootfs_a", "rootfs_b")],
                }
                image_vm.validate_verification(receipt, IDENTITY, {}, [], domain)
                if owned == rom and present:
                    assert proof["candidate_consumers"][rom] == ["fixture"], declaration
                    assert proof["retention_scan"]["candidate_rows"][rom] == [declaration + "\tfixture (built-in)"]
    assert not failures, failures


def test_named_firmware_presence_matches_tar_across_representations() -> None:
    closure = runpy.run_path(str(ROOT / "lib/firmware-closure.py"))
    declarations = (
        ("r8a779x_usb3_rom.mem", "r8a779x_usb3_rom.mem"),
        ("r8a779x_usb3_rom.mem", "r8a779x_usb3_*.mem"),
        ("ath11k/board+,alpha.bin", "ath11k/board+,alpha.bin"),
        ("ath11k/board+,alpha.bin", "ath11k/board+,*.bin"),
    )
    suffixes = ("", ".xz", ".zst")
    shapes = ("regular", "link", "directory", "dangling", "directory-link")
    failures = []
    count = 0
    with tempfile.TemporaryDirectory() as temporary:
        work = pathlib.Path(temporary)
        root = work / "root"
        firmware = root / "usr/lib/firmware"
        for name in image_verify.FIRMWARE_FLOOR:
            (firmware / name).mkdir(parents=True, exist_ok=True)
        (firmware / "brcm/fixture.bin").touch()
        (root / "lib").symlink_to("usr/lib")
        (work / "mkosi").symlink_to(ROOT / "mkosi", target_is_directory=True)
        (work / "manifests").mkdir()
        (work / "manifests/rk3588-bluetooth-firmware-roots.txt").write_text(
            "runtime-composed fixture brcm/fixture*.bin # fixture\n")
        exceptions = work / "manifests/firmware-closure-exceptions.txt"
        exceptions.touch()
        modules = root / "usr/lib/modules/fixture"
        modules.mkdir(parents=True)
        (modules / "modules.builtin").write_text("kernel/drivers/fixture.ko\n")
        claims = root / "var/lib/dpkg/info/armbian-firmware-full.list"
        claims.parent.mkdir(parents=True)
        backing = firmware / "backing"
        backing.mkdir()
        (backing / "blob").write_bytes(b"fixture")
        (backing / "relay").symlink_to("/usr/lib/firmware/backing/blob")
        (backing / "absent").symlink_to("/usr/lib/firmware/backing/not-installed")
        (backing / "directory").symlink_to("/usr/lib/firmware/backing")
        archive = work / "rootfs.tar"
        for (name, ref), suffix, shape, owned, exists in product(
                declarations, suffixes, shapes, (None, *suffixes), (True, False)):
            count += 1
            path = firmware / (name + suffix)
            path.parent.mkdir(parents=True, exist_ok=True)
            if exists:
                match shape:
                    case "regular":
                        path.write_bytes(b"fixture")
                    case "directory":
                        path.mkdir()
                    case _:
                        leaf = {"link": "relay", "dangling": "absent", "directory-link": "directory"}[shape]
                        path.symlink_to(os.path.relpath(backing / leaf, path.parent))
            claims.write_text("" if owned is None else f"/usr/lib/firmware/{name}{owned}\n")
            (modules / "modules.builtin.modinfo").write_bytes(
                f"fixture.file=drivers/fixture\0fixture.firmware={ref}\0".encode())
            with tarfile.open(archive, "w") as tar:
                tar.add(root, arcname=".")
            installed = exists and shape in {"regular", "link"}
            expected_tar = "never-shipped" if owned is None else "present" if installed else "missing"
            # A literal candidate node must itself be regular; alternate
            # representations use the closure gate's rooted regular-file rule.
            expected_slot = ("wrong-type" if exists and not suffix and shape != "regular"
                             else "retained" if installed else "removed" if owned is None else "missing")
            with redirect_stdout(io.StringIO()) as log, redirect_stderr(io.StringIO()) as errors:
                try:
                    closure["check"](archive, exceptions)
                except closure["ClosureError"]:
                    tar_result = "missing" if "firmware closure: MISSING " in errors.getvalue() else "error"
                else:
                    tar_result = "never-shipped" if "never-shipped fixture (built-in):" in log.getvalue() else "present"
            params = {"FIRMWARE_SWEEP_PREFIXES": "unused", "FIRMWARE_SWEEP_FILES": name,
                      "FIRMWARE_PRESERVED_ROOTS": ""}
            try:
                proof = image_verify.check_firmware(work, root, params, os.environ.copy(), False)
            except StreamError as error:
                message = str(error)
                slot_result = ("wrong-type" if "not a file" in message else
                               "missing" if "removed a referenced candidate" in message else message)
            else:
                slot_result = ("retained" if name in proof["retained"] else
                               "removed" if name in proof["removed"] else "unclassified")
                if proof["retention_scan"]["present"][name] != (slot_result == "retained"):
                    slot_result = "inconsistent presence"
            if (tar_result, slot_result) != (expected_tar, expected_slot):
                failures.append((ref, suffix, shape, owned, exists, tar_result, slot_result,
                                 expected_tar, expected_slot))
            if exists:
                path.rmdir() if shape == "directory" else path.unlink()
    assert not failures, (f"{len(failures)}/{count} target decisions disagree", failures[:12])


def test_firmware_sweep_output_passes_both_gates() -> None:
    closure = runpy.run_path(str(ROOT / "lib/firmware-closure.py"))
    failures = []
    forms = ("literal", "wildcard", "punctuation", "stored-name")
    cases = list(product(forms, ("", ".xz", ".zst"), ("regular", "link", "cross-candidate"), (False, True),
                         (False, True), (False, True)))
    controls = 0
    with tempfile.TemporaryDirectory() as temporary:
        work = pathlib.Path(temporary)
        (work / "mkosi").symlink_to(ROOT / "mkosi", target_is_directory=True)
        manifests = work / "manifests"
        manifests.mkdir()
        bluetooth = manifests / "rk3588-bluetooth-firmware-roots.txt"
        bluetooth.write_text("runtime-composed fixture brcm/fixture*.bin # fixture\n")
        exceptions = manifests / "firmware-closure-exceptions.txt"
        exceptions.touch()
        archive = work / "rootfs.tar"
        for index, case in enumerate(cases):
            form, suffix, shape, owned, consumed, directory = case
            root = work / str(index)
            firmware = root / "usr/lib/firmware"
            for name in image_verify.FIRMWARE_FLOOR:
                (firmware / name).mkdir(parents=True, exist_ok=True)
            (firmware / "brcm/fixture.bin").touch()
            (root / "lib").symlink_to("usr/lib")
            modules = root / "usr/lib/modules/fixture"
            modules.mkdir(parents=True)
            (modules / "modules.builtin").write_text("kernel/drivers/fixture.ko\n")
            logical = "board+,alpha.bin" if form == "punctuation" else "r8a779x_usb3_rom.mem"
            name = ("ath11k/" if directory else "") + logical
            installed = firmware / (name + suffix)
            installed.parent.mkdir(parents=True, exist_ok=True)
            if shape != "regular":
                backing = firmware / "backing"
                backing.mkdir()
                (backing / "blob").write_bytes(b"firmware")
                (backing / "relay").symlink_to("/usr/lib/firmware/backing/blob")
                installed.symlink_to(os.path.relpath(backing / "relay", installed.parent))
            else:
                installed.write_bytes(b"firmware")
            claims = root / "var/lib/dpkg/info/armbian-firmware-full.list"
            claims.parent.mkdir(parents=True)
            claims.write_text(f"/usr/lib/firmware/{name}{suffix}\n" if owned else "")
            ref = name
            if form in {"wildcard", "punctuation"}:
                ref = name.replace("rom.mem", "*.mem").replace("alpha.bin", "*.bin")
            if form == "stored-name":
                ref += suffix
            if not consumed:
                ref = f"unrelated/{ref}"
            (modules / "modules.builtin.modinfo").write_bytes(
                f"fixture.file=drivers/fixture\0fixture.firmware={ref}\0".encode())
            candidate = "ath11k" if directory else name
            params = {
                "FIRMWARE_SWEEP_PREFIXES": "ath11k" if directory else "unused",
                "FIRMWARE_SWEEP_FILES": "" if directory else name,
                "FIRMWARE_PRESERVED_ROOTS": "brcm",
            }
            if shape == "cross-candidate":
                params["FIRMWARE_SWEEP_PREFIXES"] += " backing"
            env = os.environ | params
            sweep = subprocess.run(
                ["bash", "-euo", "pipefail", "-c",
                 'log() { printf "%s\\n" "$*"; }; source "$1"; source "$2"; '
                 'bluetooth_firmware_load "$3"; bluetooth_firmware_snapshot "$4/usr/lib/firmware"; '
                 'firmware_sweep "$4"', "_", str(ROOT / "mkosi/customize/firmware-sweep.sh"),
                 str(ROOT / "mkosi/customize/bluetooth-firmware.sh"), str(bluetooth), str(root)],
                env=env, capture_output=True, text=True, timeout=30)

            def verdicts() -> tuple[bool, str]:
                with tarfile.open(archive, "w") as tar:
                    tar.add(root, arcname=".")
                with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    try:
                        closure["check"](archive, exceptions)
                        tar_ok = True
                    except closure["ClosureError"]:
                        tar_ok = False
                try:
                    proof = image_verify.check_firmware(work, root, params, env, False)
                except StreamError as error:
                    return tar_ok, str(error)
                return tar_ok, "retained" if candidate in proof["retained"] else "removed"

            accepted = verdicts()
            expected_slot = "retained" if consumed else "removed"
            if consumed and shape != "regular" and not suffix and not directory:
                # Intentionally invalid: a literal file candidate must itself be regular.
                expected_slot = f"retained firmware candidate is not a file: {candidate}"
            missing_backing = shape == "cross-candidate" and (firmware / "backing").is_dir() != consumed
            if (sweep.returncode or os.path.lexists(installed) != consumed or missing_backing
                    or accepted != (True, expected_slot)):
                failures.append((case, sweep.returncode, os.path.lexists(installed), accepted,
                                 (True, expected_slot), sweep.stderr.strip()))
                continue
            if consumed and owned and expected_slot == "retained":
                installed.unlink()
                controls += 1
                corrupt = verdicts()
                if shape == "cross-candidate":
                    expected_corrupt = (False, "firmware sweep left an unreferenced candidate: backing")
                elif directory:
                    # Directory retention is intentionally coarser than tar leaf closure.
                    expected_corrupt = (False, "retained")
                else:
                    expected_corrupt = (False, f"firmware sweep removed a referenced candidate: {candidate}")
                if corrupt != expected_corrupt:
                    failures.append((case, "deleted required target", corrupt, expected_corrupt))
            elif not consumed:
                installed.parent.mkdir(parents=True, exist_ok=True)
                installed.write_bytes(b"reinserted unused firmware")
                controls += 1
                corrupt = verdicts()
                if corrupt != (True, f"firmware sweep left an unreferenced candidate: {candidate}"):
                    failures.append((case, "reinserted unused target", corrupt))
    assert not failures, (len(failures), len(cases), failures[:12])
    print(f"firmware sweep → tar → slot: {len(cases)} cases, {controls} post-sweep corruption controls")


def test_firmware_sweep_proves_retained_links_and_stored_targets_before_deletion() -> None:
    closure = runpy.run_path(str(ROOT / "lib/firmware-closure.py"))
    rom = "r8a779x_usb3_rom.mem"
    failures = []
    for case in ("bluetooth", "preserved", "cross-candidate", "directory-alias", "stored-xz", "stored-zst", "unsafe"):
        with tempfile.TemporaryDirectory() as temporary:
            work = pathlib.Path(temporary)
            root = work / "root"
            fw = root / "usr/lib/firmware"
            for prefix in image_verify.FIRMWARE_FLOOR | {"unused", "other"}:
                (fw / prefix).mkdir(parents=True, exist_ok=True)
            (fw / "brcm/control.bin").write_bytes(b"control")
            unused = fw / "unused/prunable.bin"
            unused.write_bytes(b"do not touch if the plan fails")
            (root / "lib").symlink_to("usr/lib")
            modules = root / "usr/lib/modules/fixture"
            modules.mkdir(parents=True)
            (modules / "modules.builtin").write_text("kernel/drivers/fixture.ko\n")
            info = root / "var/lib/dpkg/info"
            info.mkdir(parents=True)
            (work / "mkosi").symlink_to(ROOT / "mkosi", target_is_directory=True)
            manifests = work / "manifests"
            manifests.mkdir()
            bt = manifests / "rk3588-bluetooth-firmware-roots.txt"
            bt.write_text("runtime-composed fixture brcm/control*.bin # fixture\n")
            exceptions = manifests / "firmware-closure-exceptions.txt"
            exceptions.touch()
            name = "other/" + rom if case == "directory-alias" else rom
            stored = name + (".zst" if case == "stored-zst" else ".xz")
            candidate = fw / stored
            if case == "bluetooth":
                (fw / "brcm/bt.bin").symlink_to("../" + stored)
                candidate.symlink_to("brcm/control.bin")
                bt.write_text("runtime-composed fixture brcm/bt*.bin # fixture\n")
            else:
                candidate.write_bytes(b"compressed representation")
                if case == "preserved":
                    (fw / "brcm/alias.bin").symlink_to("../" + stored)
                elif case == "cross-candidate":
                    (fw / "brcm/alias.bin").symlink_to("../other/anchor.bin")
                    (fw / "other/anchor.bin").write_bytes(b"anchor")
                    (fw / "other/additional.bin").symlink_to("../" + stored)
                elif case == "directory-alias":
                    (fw / "brcm/family").symlink_to("../other")
                elif case == "unsafe":
                    (fw / "brcm/bad.bin").symlink_to("bad.bin")
            (info / "armbian-firmware-full.list").write_text(f"/usr/lib/firmware/{stored}\n")
            ref = "r8a779x_usb3_*.mem" + pathlib.Path(stored).suffix if case.startswith("stored-") else "brcm/control.bin"
            (modules / "modules.builtin.modinfo").write_bytes(
                f"fixture.file=drivers/fixture\0fixture.firmware={ref}\0".encode())
            params = {"FIRMWARE_SWEEP_PREFIXES": "unused other", "FIRMWARE_SWEEP_FILES": name,
                      "FIRMWARE_PRESERVED_ROOTS": "brcm"}
            env = os.environ | params
            sweep = subprocess.run(
                ["bash", "-euo", "pipefail", "-c",
                 'log() { printf "%s\\n" "$*"; }; source "$1"; source "$2"; '
                 'bluetooth_firmware_load "$3"; bluetooth_firmware_snapshot "$4/usr/lib/firmware"; '
                 'firmware_sweep "$4"', "_", str(ROOT / "mkosi/customize/firmware-sweep.sh"),
                 str(ROOT / "mkosi/customize/bluetooth-firmware.sh"), str(bt), str(root)],
                env=env, capture_output=True, text=True, timeout=30)
            if case == "unsafe":
                if (sweep.returncode == 0 or "symlink cycle:" not in sweep.stderr
                        or not unused.is_file() or not candidate.is_file()):
                    failures.append((case, sweep.returncode, unused.is_file(), candidate.is_file()))
                continue
            archive = work / "rootfs.tar"
            with tarfile.open(archive, "w") as tar:
                tar.add(root, arcname=".")
            with redirect_stdout(io.StringIO()) as tar_log:
                closure["check"](archive, exceptions)
            try:
                verified = image_verify.check_firmware(work, root, params, env, False)
                retained = name in verified["retained"]
            except (StreamError, subprocess.CalledProcessError):
                retained = False
            dependents = {
                "bluetooth": fw / "brcm/bt.bin",
                "preserved": fw / "brcm/alias.bin",
                "cross-candidate": fw / "other/additional.bin",
                "directory-alias": fw / "brcm/family" / (rom + ".xz"),
            }
            dependency_ok = case not in dependents or dependents[case].is_file()
            owned_decision = "never-shipped=0" in tar_log.getvalue()
            if (sweep.returncode or unused.exists() or not candidate.is_file() or not dependency_ok
                    or not retained or (case.startswith("stored-") and not owned_decision)):
                failures.append((case, sweep.returncode, unused.exists(), candidate.is_file(), dependency_ok,
                                 retained, owned_decision))
                continue
            if case.startswith("stored-"):
                candidate.unlink()
                with tarfile.open(archive, "w") as tar:
                    tar.add(root, arcname=".")
                with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()) as errors:
                    try:
                        closure["check"](archive, exceptions)
                    except closure["ClosureError"]:
                        assert f"MISSING fixture (built-in): {stored}" in errors.getvalue()
                    else:
                        raise AssertionError(f"closure accepted deleted owned stored target {stored}")
                try:
                    image_verify.check_firmware(work, root, params, env, False)
                except StreamError as error:
                    assert str(error) == f"firmware sweep removed a referenced candidate: {rom}"
                else:
                    raise AssertionError(f"slot accepted deleted owned stored target {stored}")
            if case == "preserved":
                candidate.unlink()
                try:
                    image_verify.check_firmware(work, root, params, env, False)
                except StreamError as error:
                    assert "dangling link in preserved firmware: brcm/alias.bin" in str(error)
                else:
                    raise AssertionError("slot accepted a broken preserved-family alias")
    assert not failures, failures


def reject_firmware_receipt(receipt: dict, modules: list[str], policy: tuple[dict[str, str], set[str]], case) -> None:
    try:
        image_vm.validate_verification(receipt, IDENTITY, {}, modules, policy)
    except StreamError:
        pass
    else:
        raise AssertionError(f"accepted single firmware fault: {case}")


def assert_single_firmware_faults_are_rejected(receipt: dict, modules: list[str],
                                               policy: tuple[dict[str, str], set[str]]) -> None:
    """Mutate one wire value without changing its independent witness."""
    def alter(value):
        if type(value) is str:
            if "\t" in value:
                path, owner = value.split("\t", 1)
                return f"{path}x\t{owner}"
            return value + "x"
        if type(value) is bool:
            return not value
        if type(value) is int:
            return value + 1
        if type(value) is list:
            return value + ["unexpected"]
        return value | {"unexpected": []}

    def faults(record):
        if type(record) is list:
            for index, value in enumerate(record):
                for changed in (record[:index] + record[index + 1:],
                                record[:index] + [alter(value)] + record[index + 1:],
                                record[:index] + [value] + record[index:]):
                    yield (index,), changed
            if not record:
                yield (), ["unexpected"]
        elif type(record) is dict:
            for key, value in record.items():
                yield (key,), {name: row for name, row in record.items() if name != key}
                yield (key,), record | {key: alter(value)}
                yield (key,), record | {key + "_extra": value}
                for path, changed in faults(value):
                    yield (key, *path), record | {key: changed}

    def duplicate_keys(value):
        if type(value) is dict:
            for key, entry in value.items():
                fields = [f"{json.dumps(name)}:{json.dumps(item)}" for name, item in value.items()]
                fields.append(f"{json.dumps(key)}:{json.dumps(entry)}")
                yield "{" + ",".join(fields) + "}"
                for changed in duplicate_keys(entry):
                    yield "{" + ",".join(f"{json.dumps(name)}:{changed if name == key else json.dumps(item)}"
                                         for name, item in value.items()) + "}"
        elif type(value) is list:
            for index, entry in enumerate(value):
                for changed in duplicate_keys(entry):
                    yield "[" + ",".join(changed if pos == index else json.dumps(item)
                                         for pos, item in enumerate(value)) + "]"

    for index, slot in enumerate(receipt["slots"]):
        payload = {key: value for key, value in slot.items() if key not in ("slot", "reserve")}
        for path, altered in faults(payload):
            changed = deepcopy(receipt)
            changed["slots"][index] = altered | {"slot": slot["slot"], "reserve": slot["reserve"]}
            reject_firmware_receipt(changed, modules, policy, (modules, index, path, altered))
        for candidate in sorted(policy[0]):
            changed = deepcopy(receipt)
            missing = changed["slots"][index]
            del missing["candidate_consumers"][candidate]
            del missing["retention_scan"]["candidate_rows"][candidate]
            del missing["retention_scan"]["present"][candidate]
            missing["retention_scan"]["candidate_types"].pop(candidate, None)
            for field in ("removed", "retained"):
                if candidate in missing[field]:
                    missing[field].remove(candidate)
            missing["firmware_references"] = [
                row for row in missing["firmware_references"]
                if any(row in rows for rows in missing["retention_scan"]["candidate_rows"].values())
            ]
            reject_firmware_receipt(changed, modules, policy, (modules, index, "omit candidate", candidate))
        for candidate, kind in slot["retention_scan"]["candidate_types"].items():
            for wrong_kind in ("file" if kind == "directory" else "directory", "symlink", "other"):
                changed = deepcopy(receipt)
                changed["slots"][index]["retention_scan"]["candidate_types"][candidate] = wrong_kind
                reject_firmware_receipt(changed, modules, policy, (index, candidate, "wrong type", wrong_kind))
        changed = deepcopy(receipt)
        changed["slots"][index]["retained"].remove("brcm")
        changed["slots"][index]["retention_scan"]["present"]["brcm"] = False
        reject_firmware_receipt(changed, modules, policy, (modules, index, "omit required preserved root", "brcm"))
        encoded = json.dumps(receipt)
        # Validate the actual wire duplicate rather than letting a dict collapse it.
        with tempfile.TemporaryDirectory() as temporary:
            wire = pathlib.Path(temporary) / "verification.json"
            for altered in duplicate_keys(payload):
                label = json.dumps({"slot": slot["slot"], "reserve": slot["reserve"]})
                wire.write_text(encoded.replace(json.dumps(slot), label[:-1] + "," + altered[1:], 1))
                try:
                    image_vm.returned_json(wire)
                except StreamError:
                    pass
                else:
                    raise AssertionError(f"accepted duplicate firmware key: {altered}")


def firmware_receipt_slot(slot: dict, modules: list[str]) -> dict:
    """Complete a hand-built valid receipt before a named test corrupts one field."""
    rows = {name: [row for row in slot["firmware_references"]
                   if row.split("\t")[0].split("/")[0] == name] for name in slot["candidate_consumers"]}
    return slot | {
        "retained": sorted(set(slot["retained"]) | image_verify.FIRMWARE_FLOOR),
        "examined_modules": modules,
        "retention_scan": {"candidate_rows": rows,
                           "candidate_types": dict.fromkeys(set(rows) & set(slot["retained"]), "directory"),
                           "present": (dict.fromkeys(image_verify.FIRMWARE_FLOOR, True)
                                       | dict.fromkeys(slot["retained"], True) | dict.fromkeys(slot["removed"], False)),
                           "examined_firmware_references": slot.get("examined_firmware_references", 1)},
    }


def test_host_firmware_policy_uses_exact_resolver_artifact() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        path = pathlib.Path(temporary) / "resolved.json"
        policy = {"FIRMWARE_SWEEP_PREFIXES": "nvidia amdgpu", "FIRMWARE_SWEEP_FILES": "radio.bin",
                  "FIRMWARE_PRESERVED_ROOTS": "brcm iwlwifi"}
        path.write_text(json.dumps(policy))
        path.chmod(0o600)
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        assert image_vm.verified_firmware_policy(path, digest) == (
            {"nvidia": "directory", "amdgpu": "directory", "radio.bin": "file"}, {"brcm", "iwlwifi"})
        path.write_text(json.dumps(policy | {"FIRMWARE_SWEEP_PREFIXES": "amdgpu"}))
        try:
            image_vm.verified_firmware_policy(path, digest)
        except StreamError as error:
            assert "differs from the verifier inventory" in str(error)
        else:
            raise AssertionError("accepted modified firmware policy outside the verified artifact inventory")
        for updates in (
            {"FIRMWARE_SWEEP_FILES": []},
            {"FIRMWARE_SWEEP_FILES": "nvidia"},
            {"FIRMWARE_SWEEP_FILES": "../outside"},
            {"FIRMWARE_SWEEP_FILES": "brcm"},
            {"FIRMWARE_SWEEP_PREFIXES": "", "FIRMWARE_SWEEP_FILES": ""},
        ):
            path.write_text(json.dumps(policy | updates))
            try:
                image_vm.verified_firmware_policy(path, hashlib.sha256(path.read_bytes()).hexdigest())
            except StreamError as error:
                assert "invalid resolved firmware policy" in str(error)
            else:
                raise AssertionError(f"accepted invalid resolved firmware policy: {updates}")


def test_host_binds_candidate_references_to_the_approved_module_list() -> None:
    for driver in ("nouveau", "other", None):
        path = f"7.2.0-ceralive-rk3588/kernel/{driver}.ko"
        modules = f"drivers/{driver or 'fixture'}.ko\n".encode()
        digest = hashlib.sha256(modules).hexdigest()
        expected = image_verify.approved_modules(modules, digest)
        refs = [f"nvidia/retained.bin\t{path}"] if driver else []
        receipt = {
            "schema": 1, "verified": True, "build_identity": asdict(IDENTITY), "artifacts": {},
            "slots": [firmware_receipt_slot({"slot": slot, "reserve": "fixture", "removed": ["amdgpu"],
                       "retained": ["brcm", "nvidia"] if driver else ["brcm", "intel"],
                       "firmware_references": refs, "examined_firmware_references": 1,
                       "candidate_consumers": {"amdgpu": [], "nvidia" if driver else "intel": [driver] if driver else []},
                       "nouveau_present": driver == "nouveau"}, expected) for slot in ("rootfs_a", "rootfs_b")],
        }
        domain = (dict.fromkeys(("amdgpu", "nvidia" if driver else "intel"), "directory"), set())
        image_vm.validate_verification(receipt, IDENTITY, {}, expected, domain)
        failures = [
            ({"nouveau_present": int(driver == "nouveau")}, "invalid verifier slot record"),
            ({"undeclared": ""}, "invalid verifier slot record"),
            ({"candidate_consumers": {"amdgpu": [], "nvidia" if driver else "intel": [False]}},
             "invalid candidate firmware consumers"),
        ]
        if driver:
            failures.append(({"firmware_references": []}, "invalid candidate firmware consumers"))
        if driver == "nouveau":
            failures.extend([
                ({"firmware_references": [], "candidate_consumers": {"amdgpu": [], "nvidia": []}},
                 "Nouveau firmware proof differs from the approved module inventory"),
                ({"nouveau_present": False, "firmware_references": [],
                  "candidate_consumers": {"amdgpu": [], "nvidia": []}},
                 "reported Nouveau presence differs from the approved module inventory"),
                ({"nouveau_present": False}, "reported Nouveau presence differs from the approved module inventory"),
            ])
            try:
                image_verify.approved_modules(b"drivers/other.ko\n", digest)
            except StreamError as error:
                assert "differs from independently approved release" in str(error)
            else:
                raise AssertionError("accepted a substituted bound module list")
        for change, expected_error in failures:
            invalid = deepcopy(receipt)
            invalid["slots"][0].update(change)
            try:
                image_vm.validate_verification(invalid, IDENTITY, {}, expected, domain)
            except StreamError as error:
                assert expected_error in str(error), (driver, change, error)
            else:
                raise AssertionError((driver, change, "accepted an invalid candidate receipt"))


def test_host_rejects_empty_firmware_proof_without_evidence_of_inspection() -> None:
    receipt = {
        "schema": 1, "verified": True, "build_identity": asdict(IDENTITY), "artifacts": {},
        "slots": [firmware_receipt_slot(
                  {"slot": label, "reserve": "fixture", "removed": ["nvidia"], "retained": ["brcm"],
                   "firmware_references": [], "nouveau_present": False, "candidate_consumers": {"nvidia": []}},
                  ["fixture.ko"])
                  for label in ("rootfs_a", "rootfs_b")],
    }
    for count in (None, 0):
        invalid = deepcopy(receipt)
        if count is not None:
            for slot in invalid["slots"]:
                slot["examined_firmware_references"] = count
        try:
            image_vm.validate_verification(invalid, IDENTITY, {}, ["fixture.ko"], ({"nvidia": "directory"}, set()))
        except StreamError:
            pass
        else:
            raise AssertionError(f"accepted empty firmware proof with inspection count {count}")


def test_host_accepts_firmware_proof_without_driver_references() -> None:
    receipt = {
        "schema": 1, "verified": True, "build_identity": asdict(IDENTITY), "artifacts": {},
        "slots": [firmware_receipt_slot({"slot": label, "reserve": "fixture", "removed": ["nvidia"], "retained": ["brcm"],
                   "firmware_references": [], "examined_firmware_references": 1,
                   "nouveau_present": False, "candidate_consumers": {"nvidia": []}}, ["fixture.ko"])
                  for label in ("rootfs_a", "rootfs_b")],
    }
    image_vm.validate_verification(receipt, IDENTITY, {}, ["fixture.ko"], ({"nvidia": "directory"}, set()))
    for field in ("removed", "retained"):
        invalid = deepcopy(receipt)
        invalid["slots"][0][field] = []
        try:
            image_vm.validate_verification(invalid, IDENTITY, {}, ["fixture.ko"], ({"nvidia": "directory"}, set()))
        except StreamError:
            pass
        else:
            raise AssertionError(f"accepted empty {field} inventory")
    receipt["slots"][0]["firmware_references"] = ["nvidia/retained.bin\tfirst.ko",
                                                 "nvidia/other.bin\tsecond (built-in)"]
    receipt["slots"][0]["candidate_consumers"] = {"nvidia": ["first", "second"]}
    try:
        image_vm.validate_verification(receipt, IDENTITY, {}, ["fixture.ko"], ({"nvidia": "directory"}, set()))
    except StreamError as error:
        assert "invalid verifier slot record" in str(error)
    else:
        raise AssertionError("accepted more retained references than the verifier examined")


def test_installed_kernel_lock_requires_exact_released_bytes_and_origin() -> None:
    approved = {"name": KERNEL_PACKAGE, "version": "7.2.0-ceralive9", "arch": "arm64",
                "origin": "ceralive-kernel", "sha256": "d" * 64}
    for changes in ({}, {"version": "7.2.0-ceralive8"}, {"arch": "amd64"},
                    {"sha256": "b" * 64}, {"origin": "source-built"}):
        try:
            image_verify.check_kernel_lock([approved | changes], (KERNEL_PACKAGE, approved["version"], "arm64"),
                                           approved["sha256"])
        except StreamError:
            assert changes
        else:
            assert not changes, changes


def test_installed_candidate_lock_requires_exact_bytes_and_candidate_origin() -> None:
    expected = (KERNEL_PACKAGE, "7.2.0-ceralive9", "arm64")
    digest = "d" * 64
    candidate = dict(zip(("name", "version", "arch"), expected, strict=True)) | {
        "sha256": digest, "origin": "measurement-candidate"}
    image_verify.check_kernel_lock([candidate], expected, digest, origin="measurement-candidate")
    for label, packages in (
        ("missing", []),
        ("duplicate", [candidate, candidate]),
        ("extra kernel", [candidate, candidate | {"name": "linux-image-other"}]),
        ("name", [candidate | {"name": "linux-image-unreviewed"}]),
        ("version", [candidate | {"version": "7.2.0-ceralive8"}]),
        ("architecture", [candidate | {"arch": "amd64"}]),
        ("digest", [candidate | {"sha256": "e" * 64}]),
        ("released origin", [candidate | {"origin": "ceralive-kernel"}]),
        ("built origin", [candidate | {"origin": "source-built"}]),
        ("origin absent", [{key: value for key, value in candidate.items() if key != "origin"}]),
    ):
        try:
            image_verify.check_kernel_lock(packages, expected, digest, origin="measurement-candidate")
        except StreamError:
            continue
        raise AssertionError(f"installed candidate lock accepted {label}")
    try:
        image_verify.check_kernel_lock([candidate], expected, digest)
    except StreamError:
        return
    raise AssertionError("released verification accepted a candidate-origin lock")


def test_candidate_capsule_requires_independent_approval_on_each_import() -> None:
    version = "7.2.0-ceralive9"
    files = {name: name.encode() for name in (f"{KERNEL_PACKAGE}_{version}_arm64.deb", *KERNEL_FILES)}

    def pin(data: bytes) -> dict[str, str | int]:
        return {"sha256": hashlib.sha256(data).hexdigest(), "length": len(data)}

    def row(data: bytes, kind: str) -> dict:
        return pin(data) | {"kind": kind, "urls": []}

    policy = {"package": KERNEL_PACKAGE, "version": version, "arch": "arm64",
              "validated_boards": ["orange-pi-5-plus", "rock-5b-plus"], "input_fingerprint": "1" * 64,
              "producer_commit": "2" * 40, "candidate_run_id": "123",
              "payloads": {name: pin(data) for name, data in files.items()},
              "proof": {name: pin(name.encode()) for name in (
                  "candidate.json", "publish-authorization.inputs.json", "BUNDLE.SHA256SUMS")}}
    source = row(b"source", "source-bundle")
    device = row(b"device", "public-trust")
    candidate = [row(data, "measurement-candidate") for data in files.values()]
    data_by_id = {pin(data)["sha256"]: data for data in (b"source", b"device", *files.values())}
    inventory = {"schema": 1, "source_commit": IDENTITY.commit, "epoch": IDENTITY.epoch, "board": IDENTITY.board,
                 "source_bundle": source["sha256"], "device_root": device["sha256"], "repositories": {},
                 "fetched_at": "2026-01-01T00:00:00Z", "measurement_candidate": policy,
                 "objects": [source, device, *candidate]}

    def pack(delivery: dict) -> bytes:
        payload = io.BytesIO()
        with tarfile.open(fileobj=payload, mode="w:") as archive:
            for name, data in (("inventory.json", json.dumps(delivery).encode()), *(
                    ("objects/" + digest, data) for digest, data in data_by_id.items())):
                member = tarfile.TarInfo(name)
                member.size = len(data)
                archive.addfile(member, io.BytesIO(data))
        return payload.getvalue()

    with tempfile.TemporaryDirectory() as temporary:
        work = pathlib.Path(temporary)
        capsule = work / "capsule.tar"

        def import_delivery(payload: bytes, approval: dict | None, name: str):
            capsule.write_bytes(payload)
            capsule.chmod(0o600)
            identity = Identity(IDENTITY.attempt, IDENTITY.board, IDENTITY.commit, IDENTITY.epoch,
                                hashlib.sha256(payload).hexdigest())
            return unpack(capsule, work / name, identity, approved_candidate=approval)

        valid = pack(inventory)
        imported = import_delivery(valid, policy, "measure")
        assert {item.sha256 for item in imported.objects if item.kind == "measurement-candidate"} == {
            pin(data)["sha256"] for data in files.values()}
        returned = work / "returns"
        returned.mkdir()
        verifier = io.BytesIO()
        verification_capsule(io.BytesIO(valid), returned, verifier)
        verifier.seek(0)
        with tarfile.open(fileobj=verifier, mode="r:") as archive:
            assert {member.name for member in archive} == {
                "inventory.json", *("objects/" + key for key in data_by_id)
            }, "verifier capsule must carry all five original candidate objects"
        imported = import_delivery(verifier.getvalue(), policy, "verify")
        assert all((imported.directory / pin(data)["sha256"]).read_bytes() == data for data in files.values())
        for name in policy:
            invalid = inventory | {"measurement_candidate": policy | {name: None}}
            try:
                import_delivery(pack(invalid), policy, "invalid-" + name)
            except StreamError:
                continue
            raise AssertionError(f"capsule accepted wrong approval field: {name}")
        for index, (delivery, approved) in enumerate((
            (inventory, None),
            ({key: value for key, value in inventory.items() if key != "measurement_candidate"}, policy),
            (inventory | {"objects": [source, device, candidate[0] | {"kind": "deb"}, *candidate[1:]]}, policy),
            (inventory | {"objects": [source, device, candidate[0] | {"length": 1}, *candidate[1:]]}, policy),
            (inventory | {"objects": [source, device, candidate[0] | {
                "urls": ["https://apt.ceralive.tv/pool/candidate.deb"]}, *candidate[1:]]}, policy),
        )):
            try:
                import_delivery(pack(delivery), approved, f"invalid-boundary-{index}")
            except StreamError:
                continue
            raise AssertionError(f"capsule accepted invalid delivery boundary case {index}")


def test_guest_stages_only_controller_approved_candidate_and_records_exact_lock() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        root = pathlib.Path(temporary)
        inputs = root / "inputs"
        inputs.mkdir()
        artifact = root / "fixture"
        version = "7.2.0-ceralive9"
        deb_name = f"{KERNEL_PACKAGE}_{version}_arm64.deb"
        subprocess.run(
            ["bash", "-euo", "pipefail", "-c", 'ROOT="$1"; WORK="$2"; '
             'source "$ROOT/tests/lib/kernel-release-fixtures.sh"; kernel_test_artifact "$3" "$4" "$ROOT"',
             "_", str(ROOT), temporary, str(artifact), version],
            check=True, capture_output=True, timeout=30,
        )
        metadata = json.loads((artifact / "kernel-artifact.json").read_text())
        pins = {}
        for name in (deb_name, *KERNEL_FILES):
            fixture = artifact / name
            fixture.chmod(0o600)
            body = fixture.read_bytes()
            digest = hashlib.sha256(body).hexdigest()
            pins[name] = {"sha256": digest, "length": len(body)}
            payload = inputs / digest
            payload.write_bytes(body)
            payload.chmod(0o600)
        approval = {key: metadata[key] for key in (
            "package", "version", "arch", "validated_boards", "input_fingerprint")}
        approval |= {"payloads": pins, "producer_commit": "a" * 40, "candidate_run_id": "123",
                     "proof": {name: {"sha256": hashlib.sha256(name.encode()).hexdigest(), "length": len(name)}
                               for name in ("candidate.json", "publish-authorization.inputs.json", "BUNDLE.SHA256SUMS")}}
        trust = {"measurement_candidate": approval}
        delivery = {"board": IDENTITY.board, "source_commit": IDENTITY.commit, "epoch": IDENTITY.epoch,
                    "measurement_candidate": approval,
                    "objects": [pin | {"kind": "measurement-candidate", "urls": []} for pin in pins.values()]}
        (inputs / "trust.json").write_text(json.dumps(trust))
        (inputs / "inventory.json").write_text(json.dumps(delivery))
        (inputs / "trust.json").chmod(0o600)
        (inputs / "inventory.json").chmod(0o600)
        job = root / "controller-job"
        selected_job = {"schema": 1, "operation": "measure", "identity": asdict(IDENTITY), "trust": trust}
        job.write_text(json.dumps(selected_job))
        job.chmod(0o600)
        helper = runpy.run_path(str(ROOT / "lib/measurement-candidate.py"))["stage"]
        identity = (KERNEL_PACKAGE, version, "arm64")
        staging = root / "staging"
        staging.mkdir()
        with patch.dict(os.environ, {"CERALIVE_BUILD_PURPOSE": "rootfs-measurement"}):
            try:
                helper(inputs, IDENTITY.board, identity, staging / "local")
            except StreamError:
                pass
            else:
                raise AssertionError("local policy and inventory admitted a candidate without a controller")
            with patch.dict(helper.__globals__, {"JOB": job, "INPUTS": inputs}):
                assert helper(inputs, IDENTITY.board, identity, staging / "debs") == pins[deb_name]["sha256"]
                assert {file.name: file.read_bytes() for file in (staging / "debs").iterdir()} == {
                    name: (artifact / name).read_bytes() for name in pins}
                for label, altered in (
                    ("probe mode", selected_job | {"operation": "probe"}),
                    ("full mode", selected_job | {"operation": "full"}),
                    ("wrong source", selected_job | {"identity": asdict(IDENTITY) | {"commit": "b" * 40}}),
                    ("wrong epoch", selected_job | {"identity": asdict(IDENTITY) | {"epoch": IDENTITY.epoch + 1}}),
                    ("wrong board", selected_job | {"identity": asdict(IDENTITY) | {"board": "orange-pi-5-plus"}}),
                    ("wrong schema type", selected_job | {"schema": True}),
                    ("different producer", selected_job | {"trust": {"measurement_candidate":
                        approval | {"producer_commit": "b" * 40}}}),
                ):
                    job.write_text(json.dumps(altered))
                    try:
                        helper(inputs, IDENTITY.board, identity, staging / "unapproved")
                    except StreamError:
                        assert not (staging / "unapproved").exists()
                    else:
                        raise AssertionError(f"stager accepted {label}")
                job.write_text(json.dumps(selected_job | {"operation": "verify"}))
                assert helper(inputs, IDENTITY.board, identity, staging / "verifier") == pins[deb_name]["sha256"]
                for wrong_manifest in ((KERNEL_PACKAGE, "7.2.0-ceralive8", "arm64"),
                                       ("linux-image-7.2.1-ceralive-rk3588", version, "arm64"),
                                       (KERNEL_PACKAGE, version, "amd64")):
                    try:
                        helper(inputs, IDENTITY.board, wrong_manifest, staging / "wrong-manifest")
                    except StreamError as error:
                        assert str(error) == "candidate package differs from the shipping manifest", error
                        assert not (staging / "wrong-manifest").exists()
                    else:
                        raise AssertionError(f"stager ignored resolved manifest tuple {wrong_manifest}")
                for name, pin in pins.items():
                    path = inputs / pin["sha256"]
                    body = path.read_bytes()
                    path.write_bytes(body + b"changed")
                    try:
                        helper(inputs, IDENTITY.board, identity, staging / "tampered")
                    except StreamError:
                        assert not (staging / "tampered").exists()
                    else:
                        raise AssertionError(f"admitted altered {name}")
                    finally:
                        path.write_bytes(body)
        receipt = dict(zip(("name", "version", "arch"), identity, strict=True)) | {
            "sha256": pins[deb_name]["sha256"], "origin": "measurement-candidate"}
        receipts = staging / "packages-lock"
        receipts.mkdir()
        for name, body in (("debian.dates", "stable\t2026-01-01\n"),
                           ("measurement-candidate.jsonl", json.dumps(receipt) + "\n")):
            path = receipts / name
            path.write_text(body)
            path.chmod(0o600)
        status = root / "var/lib/dpkg/status"
        status.parent.mkdir(parents=True)
        status.write_text(f"Package: {KERNEL_PACKAGE}\nVersion: {version}\nArchitecture: arm64\n"
                          "Status: install ok installed\n")
        status.chmod(0o600)
        merge = runpy.run_path(str(ROOT / "lib/packages-lock.py"))["merge"]
        lock = root / "lock.json"
        merge(root, staging, lock, "123", "2026-01-01", "", "", measurement_candidate=True)
        assert json.loads(lock.read_text())["packages"] == [receipt]
        staged_deb = staging / "debs" / deb_name
        staged_deb.chmod(0o600)
        original = staged_deb.read_bytes()
        staged_deb.write_bytes(bytes([original[0] ^ 1]) + original[1:])
        try:
            merge(root, staging, root / "invalid-lock.json", "123", "2026-01-01", "", "",
                  measurement_candidate=True)
        except merge.__globals__["LockError"] as error:
            assert "staged candidate does not match its lock receipt" in str(error), error
            assert not (root / "invalid-lock.json").exists()
        else:
            raise AssertionError("lock writer accepted a different staged candidate digest")
        finally:
            staged_deb.write_bytes(original)
        try:
            merge(root, staging, lock, "123", "2026-01-01", "", "")
        except merge.__globals__["LockError"]:
            pass
        else:
            raise AssertionError("the normal lock writer accepted a candidate receipt")


def rejected(payload: bytes, expected: Identity = IDENTITY) -> None:
    with tempfile.TemporaryDirectory() as directory:
        try:
            decode(io.BytesIO(payload), pathlib.Path(directory), expected)
        except StreamError:
            return
    raise AssertionError("malformed artifact stream accepted")


def stream(records: list[tuple[str, bytes]], identity: Identity = IDENTITY) -> bytes:
    output = io.BytesIO()
    encode(output, records, identity)
    return output.getvalue()


def test_artifacts_return_with_private_fixed_names() -> None:
    payload = stream([("verification.json", b'{"verified":true}\n')])
    with tempfile.TemporaryDirectory() as directory:
        result = decode(io.BytesIO(payload), pathlib.Path(directory), IDENTITY)
        assert result[0].sha256 == hashlib.sha256(b'{"verified":true}\n').hexdigest()
        artifact = pathlib.Path(directory) / "verification.json"
        assert artifact.read_bytes() == b'{"verified":true}\n'
        assert artifact.stat().st_mode & 0o777 == 0o600


def test_identity_is_selected_by_host() -> None:
    rejected(stream([("verification.json", b"{}")]),
             Identity("other-attempt", "rock-5b-plus", "a" * 40, 123, "b" * 64))


def test_duplicate_unknown_and_traversal_ids_are_refused() -> None:
    for name in ("unknown", "../outside", "/tmp/outside"):
        rejected(stream([(name, b"x")]))
    rejected(stream([("verification.json", b"{}"), ("verification.json", b"{}")]))


def test_truncation_trailing_bytes_and_digest_changes_are_refused() -> None:
    payload = stream([("verification.json", b"fixture-payload")])
    rejected(payload[:-1])
    rejected(payload + b"trailing")
    rejected(payload.replace(b"fixture-payload", b"changed-payload"))


def test_invalid_and_oversized_lengths_fail_before_payload_writes() -> None:
    for length in (-1, True, "1", 16 * 1024**3 + 1):
        header = json.dumps({"id": "verification.json", "length": length,
                             "sha256": "a" * 64}).encode()
        rejected(b"CERALIVE_IMAGE_STREAM_V1\n" + header + b"\n")


def test_missing_terminal_manifest_is_refused() -> None:
    payload = stream([("verification.json", b"{}")])
    rejected(payload[:payload.index(b'{"id":"manifest"')])

def test_capsule_accepts_only_declared_digest_named_regular_objects() -> None:
    for case in ("valid", "object-hash", "extra-path", "credential-field", "replace-after-hash"):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            source = b"public source bundle fixture"
            public = b"synthetic public trust fixture"
            source_sha = hashlib.sha256(source).hexdigest()
            public_sha = hashlib.sha256(public).hexdigest()
            inventory = {"schema": 1, "source_commit": IDENTITY.commit, "epoch": IDENTITY.epoch,
                         "fetched_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                         "board": IDENTITY.board, "source_bundle": source_sha,
                         "device_root": public_sha, "repositories": {}, "objects": [
                             {"sha256": source_sha, "length": len(source), "kind": "source-bundle", "urls": []},
                             {"sha256": public_sha, "length": len(public), "kind": "public-trust", "urls": []}]}
            if case == "credential-field":
                inventory["private_signer"] = "forbidden"
            capsule = root / "input.tar"
            with tarfile.open(capsule, "w:") as archive:
                records = [("inventory.json", json.dumps(inventory).encode()),
                           ("objects/" + source_sha, source),
                           ("objects/" + public_sha, public if case != "object-hash" else b"x" * len(public))]
                if case == "extra-path":
                    records.append(("../escaped", b"outside"))
                for name, data in records:
                    header = tarfile.TarInfo(name)
                    header.size = len(data)
                    archive.addfile(header, io.BytesIO(data))
            expected = Identity(IDENTITY.attempt, IDENTITY.board, IDENTITY.commit, IDENTITY.epoch,
                                hashlib.sha256(capsule.read_bytes()).hexdigest())
            real_digest = hashlib.file_digest
            replaced = []

            def digest(stream, algorithm):
                result = real_digest(stream, algorithm)
                if case == "replace-after-hash":
                    capsule.rename(root / "reviewed.tar")
                    capsule.write_bytes(b"unreviewed bytes at the same path")
                    replaced.append(True)
                return result

            valid = case in ("valid", "replace-after-hash")
            with patch.object(hashlib, "file_digest", digest):
                try:
                    result = unpack(capsule, root / "imported", expected)
                except StreamError:
                    assert not valid
                else:
                    assert valid
                    assert result.source_commit == IDENTITY.commit
                    assert (root / "imported" / source_sha).read_bytes() == source
            assert replaced == ([True] if case == "replace-after-hash" else [])
            assert not (root.parent / "escaped").exists()


def test_slot_comparison_rejects_changed_bytes_extra_files_and_root_metadata() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        work = pathlib.Path(temporary)
        root = work / "slot"
        root.mkdir(mode=0o755)
        root.chmod(0o755)
        (root / "content").write_bytes(b"expected")
        archive = work / "rootfs.tar"
        with tarfile.open(archive, "w:") as output:
            output.add(root, arcname=".")
        compare_slot(root, archive, {})
        for case in ("bytes", "extra", "root-mode"):
            (root / "content").write_bytes(b"changed" if case == "bytes" else b"expected")
            if case == "extra":
                (root / "unexpected").write_bytes(b"extra")
            if case == "root-mode":
                (root / "unexpected").unlink()
                root.chmod(0o700)
            try:
                compare_slot(root, archive, {})
            except StreamError:
                pass
            else:
                raise AssertionError(f"slot comparison accepted {case}")


def test_public_trust_policy_requires_a_regular_selected_file() -> None:
    repo = {"keyring": "a" * 64, "fingerprints": ["B" * 40], "suite": "stable",
            "component": "main", "arch": "arm64", "index_path": "Packages.gz", "max_age_seconds": 3600}
    policy = {"schema": 1, "root_der_sha256": "c" * 64, "repositories": {
        name: repo | {"origin": origin} for name, origin in (
            ("firstparty", "https://apt.ceralive.tv"), ("bsp", "https://apt.armbian.com"),
            ("debian-source", "https://deb.debian.org/debian"))},
        "kernel_metadata": dict.fromkeys(("kernel-artifact.json", "resolved.config", "built-modules.txt", "SHA256SUMS"),
                                         "d" * 64),
        "builder_images": [{"object": "e" * 64, "tag": "fixture:v1",
                            "image_id": "sha256:" + "f" * 64, "arch": "arm64"}]}
    with tempfile.TemporaryDirectory() as temporary:
        root = pathlib.Path(temporary)
        trusted = root / "trusted.json"
        trusted.write_text(json.dumps(policy))
        assert load_policy(trusted).root_der_sha256 == policy["root_der_sha256"]
        link = root / "policy.json"
        link.symlink_to(trusted)
        try:
            load_policy(link)
        except StreamError:
            pass
        else:
            raise AssertionError("a symlink nominated the approved public trust policy")


def test_sidecar_rejects_wrong_hash_filename_and_trailing_records() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        path = pathlib.Path(temporary) / "sidecar"
        member = Member("rootfs.tar", 1, "a" * 64)
        valid = "a" * 64 + "  20261116T000000Z.rootfs.tar\n"
        path.write_text(valid)
        verify_sidecar(path, member)
        for value in (valid.replace("a", "b", 1), valid.replace("rootfs.tar", "../other"), valid + "extra\n"):
            path.write_text(value)
            try:
                verify_sidecar(path, member)
            except StreamError:
                pass
            else:
                raise AssertionError("malformed artifact sidecar accepted")


def test_encoded_package_urls_preserve_origin_and_reject_encoded_traversal() -> None:
    expected = "https://apt.ceralive.tv/pool/libstdc++6.deb"
    assert canonical_url(expected) == expected
    assert canonical_url("https://apt.ceralive.tv/pool/libstdc%2b%2B6.deb") == expected
    for value in ("https://apt.ceralive.tv/pool/%2e%2e/private",
                  "https://apt.ceralive.tv/pool%2fprivate",
                  "https://apt.ceralive.tv/pool%5cprivate",
                  "https://apt.ceralive.tv/pool/%0afile",
                  "https://apt.ceralive.tv:invalid/pool/a.deb",
                  "https://apt.ceralive.tv:0/pool/a.deb",
                  "https://user@apt.ceralive.tv/pool/a.deb"):
        try:
            canonical_url(value)
        except InputURLError:
            pass
        else:
            raise AssertionError("unsafe encoded URL accepted")


def test_guest_encoder_finishes_all_short_writes_or_raises() -> None:
    class ShortWriter(io.BytesIO):
        def write(self, chunk):
            return super().write(chunk[:7])

    with tempfile.TemporaryDirectory() as temporary:
        member = pathlib.Path(temporary) / "input"
        body = bytes(range(256)) * 8193
        member.write_bytes(body)
        records = [("rootfs.tar", member), ("verification.json", b'{"verified":true}')]
        healthy = io.BytesIO()
        encode(healthy, records, IDENTITY)
        short = ShortWriter()
        encode(short, records, IDENTITY)
        assert short.getvalue() == healthy.getvalue()
        with patch.object(short, "write", return_value=0):
            try:
                encode(short, records, IDENTITY)
            except OSError:
                pass
            else:
                raise AssertionError("stalled guest writer returned successfully")


def test_slot_inventory_restarts_at_root_and_refuses_unreadable_or_extra_entries() -> None:
    from image_stream import list_directory

    with tempfile.TemporaryDirectory() as temporary:
        work = pathlib.Path(temporary)
        root = work / "slot"
        child = root / "sub"
        child.mkdir(parents=True)
        archive = work / "rootfs.tar"
        with tarfile.open(archive, "w") as output:
            output.add(root, arcname=".")
        for error in (errno.EIO, errno.EINTR, errno.EAGAIN, errno.EPERM, errno.ENOENT):
            for hidden in (False, True):
                extra = child / "extra"
                if hidden:
                    extra.touch()
                calls = []

                def scan(path):
                    calls.append(path)
                    if path == child and calls.count(child) == 1:
                        raise OSError(error, "fixture incomplete subtree")
                    return list_directory(path)

                with patch.object(image_verify, "list_directory", scan, create=True):
                    try:
                        compare_slot(root, archive, {})
                    except (OSError, StreamError):
                        assert hidden or error in (errno.EPERM, errno.ENOENT)
                    else:
                        assert not hidden and error in (errno.EIO, errno.EINTR, errno.EAGAIN)
                assert calls.count(root) == (2 if error in (errno.EIO, errno.EINTR, errno.EAGAIN) else 1)
                extra.unlink(missing_ok=True)


def test_slot_content_read_error_restarts_the_comparison() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        work = pathlib.Path(temporary)
        root = work / "slot"
        root.mkdir()
        member = root / "file"
        member.write_bytes(b"fixture")
        archive = work / "rootfs.tar"
        with tarfile.open(archive, "w") as output:
            output.add(root, arcname=".")
        real_digest = image_verify.hashlib.file_digest
        real_open = tarfile.open
        attempts = []
        injected = []

        def digest(source, algorithm):
            if type(source) is io.BufferedReader and not injected:
                assert os.readlink(f"/proc/self/fd/{source.fileno()}") == str(member)
                injected.append(source.tell())
                raise OSError(errno.EIO, "fixture slot content read")
            return real_digest(source, algorithm)

        def open_tar(*args, **kwargs):
            attempts.append(args[0])
            return real_open(*args, **kwargs)

        with patch.object(image_verify.hashlib, "file_digest", digest), patch.object(tarfile, "open", open_tar):
            compare_slot(root, archive, {})
        assert injected == [0] and attempts == [archive, archive]


def test_parent_fd_preserves_close_error_and_releases_child() -> None:
    real_open, real_close = os.open, os.close
    opened: list[int] = []
    released: set[int] = set()
    failure = OSError(errno.EIO, "fixture parent close failed after releasing fd")

    def track_open(path: pathlib.Path | str, flags: int, *, dir_fd: int | None = None) -> int:
        fd = real_open(path, flags, dir_fd=dir_fd)
        opened.append(fd)
        return fd

    def close_after_release(fd: int) -> None:
        real_close(fd)
        released.add(fd)
        if fd == opened[0]:
            raise failure

    with tempfile.TemporaryDirectory() as temporary:
        root = pathlib.Path(temporary)
        (root / "sub").mkdir(mode=0o700)
        try:
            with patch.object(image_verify.os, "open", track_open), patch.object(
                    image_verify.os, "close", close_after_release):
                try:
                    with image_verify.parent_fd(root, "sub/file"):
                        raise AssertionError("directory walk continued after a close error")
                except OSError as error:
                    assert error is failure, error
            for fd in opened:
                try:
                    os.fstat(fd)
                except OSError as error:
                    assert error.errno == errno.EBADF, error
                else:
                    raise AssertionError("directory walk leaked an open descriptor")
        finally:
            for fd in set(opened) - released:
                real_close(fd)


def test_verifier_requires_observed_e2fsck_exit() -> None:
    class ReserveReached(Exception):
        pass

    spawn, waitpid = subprocess.Popen, os.waitpid
    for code, fault in ((8, "normal"), (4, "normal"), (1, "normal"), (0, "normal"),
                        (8, "premature-reap"), (8, "ignored-during-spawn"), (0, "echild"),
                        (8, "inherited-ignore"), (0, "wrong-receipt-version"), (0, "wrong-returned-metadata"),
                        (0, "candidate"), (0, "candidate-wrong-stage-digest"), (0, "candidate-wrong-metadata")):
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            home = root / "home"
            home.mkdir()
            fsck = root / "e2fsck"
            fsck.write_text(f"#!/bin/sh\nexit {code}\n")
            fsck.chmod(0o700)
            metadata = ("kernel-artifact.json", "resolved.config", "built-modules.txt", "SHA256SUMS")
            artifacts = {name: name for name in ("resolved.json", "measurement.json", "rootfs.tar",
                "kernel-artifact.json", "resolved.config", "built-modules.txt", "kernel.SHA256SUMS",
                "boot.scr", "boot.scr.sha256", "rootfs_a.ext4")}
            trust = {"root_der_sha256": "fixture-root", "kernel_metadata": dict.fromkeys(metadata, "approved")}
            for name in (*artifacts, "approved"):
                fixture = root / name
                fixture.touch()
                fixture.chmod(0o600)
            params = {"BOARD_ID": IDENTITY.board, "DTB_NAME": "fixture", "SERIAL_CONSOLE": "fixture",
                      "KERNEL_PACKAGES": KERNEL_PACKAGE, "ARCH": "arm64",
                      "KERNEL_SOURCE_PACKAGE_VERSION": "7.2.0-ceralive9"}
            (root / "resolved.json").write_text(json.dumps(params))
            (root / "measurement.json").write_text(json.dumps({
                "public_root_der_sha256": "fixture-root",
                "kernel_version": "7.2.0-ceralive8" if fault == "wrong-receipt-version" else "7.2.0-ceralive9",
            }))
            with tarfile.open(root / "rootfs.tar", "w"):
                pass
            capsule = SimpleNamespace(directory=root, board=IDENTITY.board, device_root="approved")
            trust["kernel_metadata"] = kernel_metadata_fixture(root, "7.2.0-ceralive9")
            for name, digest in trust["kernel_metadata"].items():
                (root / ("kernel.SHA256SUMS" if name == "SHA256SUMS" else name)).write_bytes((root / digest).read_bytes())
            if fault.startswith("candidate"):
                pins = {name: {"sha256": digest} for name, digest in trust.pop("kernel_metadata").items()}
                pins[f"{KERNEL_PACKAGE}_7.2.0-ceralive9_arm64.deb"] = {"sha256": "d" * 64}
                trust["measurement_candidate"] = {"payloads": pins}
            if fault in ("wrong-returned-metadata", "candidate-wrong-metadata"):
                (root / "resolved.config").write_bytes(b"unapproved replacement")
            seen, reaped = [], []

            def start(args, **options):
                if args[0] == "python3" and args[1].endswith("/measurement-candidate.py"):
                    seen.append("candidate-stage")
                    assert options["env"]["CERALIVE_BUILD_PURPOSE"] == "rootfs-measurement"
                    assert args[2:-1] == ["stage", str(root), IDENTITY.board, KERNEL_PACKAGE,
                                          "7.2.0-ceralive9", "arm64"]
                    destination = pathlib.Path(args[-1])
                    destination.mkdir()
                    modules = destination / "built-modules.txt"
                    modules.write_bytes((root / "built-modules.txt").read_bytes())
                    modules.chmod(0o600)
                    digest = "e" if fault == "candidate-wrong-stage-digest" else "d"
                    return spawn(["/usr/bin/printf", "%s\n", digest * 64], **options)
                if "slot_reserve_assert_ext4" in " ".join(args):
                    seen.append("reserve")
                    raise ReserveReached
                if args[0] != "e2fsck":
                    if "boot-payload" in args:
                        for name in ("boot.scr", "boot.scr.sha256"):
                            fixture = home / "compiled-boot" / name
                            fixture.touch()
                            fixture.chmod(0o600)
                    return spawn(["/bin/true"], **options)
                seen.append("e2fsck")
                assert args == ["e2fsck", "-fn", str(root / "rootfs_a.ext4")]
                if fault == "ignored-during-spawn":
                    signal.signal(signal.SIGCHLD, signal.SIG_IGN)
                child = spawn([str(fsck), *args[1:]], **options)
                if fault == "premature-reap":
                    waiter = threading.Thread(target=lambda: reaped.append(waitpid(child.pid, 0)))
                    waiter.start()
                    waiter.join(timeout=3)
                    assert not waiter.is_alive() and reaped == [(child.pid, code << 8)]
                if fault == "echild":
                    assert waitpid(child.pid, 0) == (child.pid, code << 8)
                    faults.add(child.pid)
                return child

            faults = set()

            def wait_with_fault(pid, flags):
                if pid in faults:
                    raise ChildProcessError(errno.ECHILD, "fixture wait status unavailable")
                return waitpid(pid, flags)

            inherited = signal.getsignal(signal.SIGCHLD)
            before_path = sys.path[:]
            try:
                if fault == "inherited-ignore":
                    signal.signal(signal.SIGCHLD, signal.SIG_IGN)
                with patch.object(image_guest, "HOME", home), patch.object(image_guest, "resolve", return_value=params), \
                        patch.object(subprocess, "Popen", start), \
                        patch.object(os, "waitpid", wait_with_fault):
                    try:
                        image_verify.verify(ROOT, capsule, {"build_identity": asdict(IDENTITY),
                                                           "artifacts": artifacts, "trust": trust})
                    except ReserveReached:
                        assert code == 0 and fault in ("normal", "candidate"), (code, fault, "unverified success")
                    except subprocess.CalledProcessError as error:
                        assert fault in ("normal", "inherited-ignore") and error.returncode == code != 0
                    except ChildStatusError as error:
                        assert fault in ("premature-reap", "ignored-during-spawn", "echild"), (fault, error)
                        assert isinstance(error.__cause__, ChildProcessError) and error.__cause__.errno == errno.ECHILD
                    except StreamError as error:
                        assert (fault, str(error)) in (
                            ("wrong-receipt-version", "returned measurement kernel version differs from approved source"),
                            ("wrong-returned-metadata", "returned kernel metadata differs from independently selected release"),
                            ("candidate-wrong-stage-digest", "candidate verifier staged different kernel bytes"),
                            ("candidate-wrong-metadata", "returned kernel metadata differs from independently selected candidate"),
                        )
                    else:
                        raise AssertionError("verifier returned before checking reserve")
                    if fault == "inherited-ignore":
                        assert signal.getsignal(signal.SIGCHLD) == signal.SIG_DFL
            finally:
                sys.path[:] = before_path
                signal.signal(signal.SIGCHLD, inherited)
            expected = {
                "wrong-receipt-version": [], "wrong-returned-metadata": [],
                "candidate": ["candidate-stage", "e2fsck", "reserve"],
                "candidate-wrong-stage-digest": ["candidate-stage"],
                "candidate-wrong-metadata": ["candidate-stage"],
            }
            assert seen == expected.get(fault, ["e2fsck", "reserve"] if (code, fault) == (0, "normal") else ["e2fsck"])


def test_guest_gate_refuses_ignored_sigchld_before_spawn() -> None:
    previous = signal.signal(signal.SIGCHLD, signal.SIG_IGN)
    try:
        with patch.object(subprocess, "Popen", side_effect=AssertionError("spawned with SIGCHLD ignored")) as spawn:
            try:
                image_guest.command(["/bin/true"], {})
            except ChildStatusError as error:
                assert "SIGCHLD is ignored" in str(error)
            else:
                raise AssertionError("gate ran with SIGCHLD ignored")
            spawn.assert_not_called()
    finally:
        signal.signal(signal.SIGCHLD, previous)


def test_gate_rejects_popen_echild_fallback_zero() -> None:
    spawn = subprocess.Popen

    def with_unobserved_zero(args, **options):
        child = spawn(args, **options)
        assert os.waitpid(child.pid, 0) == (child.pid, 8 << 8)
        assert child.poll() == 0  # CPython's ECHILD fallback has no actual exit status.
        return child

    with patch.object(subprocess, "Popen", with_unobserved_zero):
        try:
            image_guest.command(["/bin/sh", "-c", "exit 8"], {})
        except ChildStatusError as error:
            assert "unobserved returncode" in str(error)
        else:
            raise AssertionError("gate accepted a fallback zero")


def test_gate_transfers_input_and_observes_captured_command_exit() -> None:
    # Pipe more than the buffer can hold to ensure input and output drain together.
    from vm_process import run

    data = b"x\r\n" * 65536
    result = run([sys.executable, "-c", "import sys; sys.stderr.write('ready\\r\\n'); "
                  "sys.stdout.buffer.write(sys.stdin.buffer.read()); raise SystemExit(7)"],
                 input=data, capture_output=True, text=True, timeout=5, check=False)
    assert (result.returncode, result.stdout, result.stderr) == (7, "x\n" * 65536, "ready\n")


def test_image_verdicts_do_not_use_subprocess_convenience_waiters() -> None:
    root = pathlib.Path(__file__).resolve().parents[1]
    violations = []
    forbidden = {"run", "check_call", "check_output", "call", "getstatusoutput", "getoutput"}
    for path in (*sorted((root / "ci/kernel-runner").rglob("*.py")), root / "lib/sealed-inputs.py"):
        tree = ast.parse(path.read_text(), filename=str(path))
        modules = {alias.asname or alias.name for node in ast.walk(tree) if isinstance(node, ast.Import)
                   for alias in node.names if alias.name == "subprocess"}
        functions = {alias.asname or alias.name for node in ast.walk(tree)
                     if isinstance(node, ast.ImportFrom) and node.module == "subprocess"
                     for alias in node.names if alias.name in forbidden or alias.name == "*"}
        for node in ast.walk(tree):
            if (isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name)
                    and node.value.id in modules and node.attr in forbidden
                    or isinstance(node, ast.Name) and node.id in functions):
                violations.append(f"{path.relative_to(root)}:{node.lineno}")
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in {
                    "wait", "poll", "communicate"}:
                violations.append(f"{path.relative_to(root)}:{node.lineno}")
        assert "*" not in functions, path
    assert not violations, f"Image verdicts must use the owned-child waiter: {violations}"


def test_mirror_requires_readiness_and_owned_clean_shutdown() -> None:
    child = """
import os, signal, sys
mode = sys.argv[1]
if mode == 'early':
    sys.exit(0)
if mode == 'partial':
    print('CERALIVE_', end='', flush=True)
    signal.pause()
if mode == 'closed-control':
    os.close(0)
print('CERALIVE_SEALED_MIRROR_READY', flush=True)
if mode in ('clean', 'bad'):
    if os.read(sys.stdin.fileno(), 1) != b'S':
        sys.exit(8)
    if mode == 'bad':
        sys.exit(7)
    print('CERALIVE_SEALED_MIRROR_STOPPED', flush=True)
    sys.exit(0)
while True:
    signal.pause()
"""
    for mode in ("clean", "legacy", "early", "partial", "full-control", "closed-control", "bad", "foreign-term", "kill"):
        with subprocess.Popen([sys.executable, "-c", child, mode], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as mirror:
            entered = False
            try:
                with patch.object(image_guest, "MIRROR_READY_SECONDS", 2 if mode != "partial" else 0.25), \
                        patch.object(image_guest, "MIRROR_STOP_SECONDS", 0.25), image_guest.ready_mirror(mirror):
                    entered = True
                    if mode in ("foreign-term", "kill"):
                        os.kill(mirror.pid, signal.SIGTERM if mode == "foreign-term" else signal.SIGKILL)
                        wait(mirror, time.monotonic() + 2)
                    if mode == "full-control":
                        fd = mirror.stdin.fileno()
                        capacity = fcntl.fcntl(fd, fcntl.F_GETPIPE_SZ)
                        assert os.write(fd, b"x" * capacity) == capacity
            except StreamError as error:
                assert mode in ("legacy", "early", "partial", "full-control", "closed-control", "bad", "foreign-term",
                                "kill"), mode
                if mode == "closed-control":
                    assert isinstance(error.__cause__, BrokenPipeError), error
                    assert error.__cause__.errno == errno.EPIPE
            else:
                assert mode == "clean", mode
            finally:
                if mirror.poll() is None:
                    mirror.kill()
                    mirror.wait(timeout=2)
            assert entered == (mode not in ("early", "partial")), mode
            if mode in ("partial", "full-control", "closed-control"):
                assert mirror.returncode == -signal.SIGTERM, mode
            if mode in ("clean", "legacy"):
                assert mirror.returncode == (0 if mode == "clean" else -signal.SIGTERM)


def test_mirror_control_retries_partial_reads_and_readiness() -> None:
    child = """
import sys
print('CERALIVE_SEALED_MIRROR_READY', flush=True)
assert sys.stdin.buffer.read(1) == b'S'
print('CERALIVE_SEALED_MIRROR_STOPPED', flush=True)
"""
    read = os.read
    select_type = image_guest.selectors.DefaultSelector
    ready, stopped = b"CERALIVE_SEALED_MIRROR_READY\n", b"CERALIVE_SEALED_MIRROR_STOPPED\n"
    for position in (0, len(ready), len(ready + stopped)):
        with subprocess.Popen([sys.executable, "-c", child], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as mirror:
            received = bytearray()
            injected = set()

            def fault(fd, size):
                if fd != mirror.stdout.fileno():
                    return read(fd, size)
                if len(received) == position and "read" not in injected:
                    injected.add("read")
                    raise OSError(errno.EIO, "fixture mirror read")
                chunk = read(fd, min(size, 7))
                received.extend(chunk)
                return chunk

            class Selector(select_type):
                def select(self, timeout=None):
                    events = super().select(timeout)
                    if any(mask & image_guest.selectors.EVENT_WRITE for _, mask in events) and "select" not in injected:
                        injected.add("select")
                        raise OSError(errno.ENOSYS, "fixture mirror control readiness")
                    return events

            with patch.object(image_guest.os, "read", fault), \
                    patch.object(image_guest.selectors, "DefaultSelector", Selector), image_guest.ready_mirror(mirror):
                pass
            assert injected == {"read", "select"} and received == ready + stopped and mirror.returncode == 0


def test_probe_requires_affirmative_route_and_tcp_denial() -> None:
    for rows in ("null", "false", "{}", '""', "0", "[{}]", "[]"):
        with patch.object(image_guest, "command", return_value=rows):
            if rows == "[]":
                image_guest.check_route({})
            else:
                try:
                    image_guest.check_route({})
                except StreamError:
                    pass
                else:
                    raise AssertionError(f"accepted invalid route inventory {rows}")

    for result in (None, errno.ENETUNREACH, errno.EHOSTUNREACH, errno.ECONNREFUSED,
                   errno.ETIMEDOUT, errno.EPERM, errno.EIO, errno.EINTR, errno.ENOSYS):
        def connect(_address):
            if result is not None:
                raise OSError(result, "fixture TCP result")

        with patch.object(image_guest.socket, "socket") as factory:
            factory.return_value.__enter__.return_value = SimpleNamespace(
                connect=connect, setblocking=lambda _blocking: None)
            try:
                image_guest.check_tcp("192.0.2.1", time.monotonic() + 1)
            except (OSError, StreamError):
                assert result not in (errno.ENETUNREACH, errno.EHOSTUNREACH)
            else:
                assert result in (errno.ENETUNREACH, errno.EHOSTUNREACH)


def test_real_guest_probe_emits_only_the_frame_for_its_outcome() -> None:
    addresses = ["10.0.2.2", "169.254.169.254", "192.168.0.1", "1.1.1.1"]
    cases = (
        ("[]", (errno.ENETUNREACH,), addresses, None),
        ("[]", (errno.EINTR, errno.EAGAIN, errno.ENETUNREACH), addresses[:1] * 2 + addresses, None),
        ("[{}]", (), [], StreamError),
        ("[]", (0,), addresses[:1], StreamError),
        ("[]", (errno.EIO,), addresses[:1] * 3, OSError),
    )
    for route, errors, expected_addresses, expected_error in cases:
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            request, wire = root / "request", root / "wire"
            request.write_text(json.dumps({"schema": 1, "identity": asdict(IDENTITY),
                                           "operation": "probe", "trust": {}}))
            replies = iter(errors[:-1])
            connected = []

            def connect(address):
                connected.append(address)
                error = next(replies, errors[-1])
                if error:
                    raise OSError(error, "fixture TCP outcome")

            def unpack_probe(_path, output, _identity, *, approved_candidate):
                assert approved_candidate is None
                output.mkdir()

            paths = {"/sys/firmware/qemu_fw_cfg/by_name/opt/ceralive/image/raw": request,
                     "/dev/virtio-ports/ceralive-artifacts": wire}
            with patch.object(image_guest, "HOME", root / "guest"), \
                    patch.object(image_guest, "Path", side_effect=lambda p: paths.get(p, pathlib.Path(p))), \
                    patch.object(image_guest, "unpack", side_effect=unpack_probe), \
                    patch.object(image_guest, "source_checkout", return_value=root / "source"), \
                    patch.object(image_guest, "command", return_value=route), \
                    patch.object(image_guest.socket, "socket") as factory:
                factory.return_value.__enter__.return_value.connect = connect
                try:
                    image_guest.main()
                except (StreamError, OSError) as exc:
                    assert type(exc) is expected_error
                else:
                    assert expected_error is None
            assert connected == [(address, 443) for address in expected_addresses]
            target = root / "decoded"
            target.mkdir()
            with wire.open("rb") as frame:
                members = decode(frame, target, IDENTITY)
            name = "verification.json" if expected_error is None else "failure.json"
            assert [member.id for member in members] == [name]
            expected = {"schema": 1, "identity": asdict(IDENTITY)}
            expected.update({"network_denied": True} if expected_error is None else
                            {"failure": expected_error.__name__, "exit": None})
            assert exact_json(json.loads((target / name).read_text()), expected)


def test_measure_checks_loaded_platform_config_and_returns_safe_failure_frame() -> None:
    class BuildReady(Exception):
        """Builder admission reached the next measurement step."""

    tag = "fixture-builder:v1"
    archive_id = "e" * 64
    config = b'{"architecture":"arm64","os":"linux","config":{"Env":["FIXTURE=original"]}}'
    wrong_config = config.replace(b"original", b"modified")
    wrong_arch = config.replace(b"arm64", b"amd64")
    config_id = "sha256:" + hashlib.sha256(config).hexdigest()
    target_id = "sha256:" + "d" * 64
    for shape in ("containerd", "classic"):
        image_id = config_id if shape == "classic" else target_id
        inspect = {"Id": image_id, "Architecture": "arm64", "Os": "linux", "Config": {}}
        if shape == "containerd":
            inspect["Descriptor"] = {"digest": target_id, "mediaType": "application/vnd.oci.image.manifest.v1+json"}
        for case, row, blob, code, observed in (
            ("match", inspect, config, None, None),
            ("config mismatch", inspect, wrong_config, "builder_config_digest_mismatch",
             "sha256:" + hashlib.sha256(wrong_config).hexdigest()),
            ("tampered config", inspect, wrong_config, "builder_config_digest_mismatch",
             "sha256:" + hashlib.sha256(wrong_config).hexdigest()),
            ("inspect platform mismatch", inspect | {"Architecture": "amd64"}, config,
             "builder_platform_mismatch", None),
            ("exported platform mismatch", inspect, wrong_arch, "builder_platform_mismatch",
             "sha256:" + hashlib.sha256(wrong_arch).hexdigest()),
            ("missing config", inspect, None, "builder_config_unavailable", None),
            ("malformed config", inspect, b"/private/path/credential", "builder_config_unavailable",
             "sha256:" + hashlib.sha256(b"/private/path/credential").hexdigest()),
            ("inspect error", None, None, "builder_engine_inspect_error", None),
            ("export error", inspect, None, "builder_engine_export_error", None),
        ):
            with tempfile.TemporaryDirectory() as directory:
                root = pathlib.Path(directory)
                root.joinpath("source/mkosi").mkdir(parents=True)
                request, wire = root / "request", root / "wire"
                repos = {name: {"suite": "stable", "keyring": "data", "origin": "unused"}
                         for name in ("firstparty", "bsp", "debian-source")}
                trust = {"repositories": repos, "root_der_sha256": "0" * 64, "os_version": "",
                         "addon_public_object": "", "paseto_public_object": "",
                         "kernel_metadata": dict.fromkeys(
                             ("kernel-artifact.json", "resolved.config", "built-modules.txt", "SHA256SUMS"), "data"),
                         "builder_images": [{"tag": tag, "object": archive_id, "image_id": config_id, "arch": "arm64"}]}
                request.write_text(json.dumps({"schema": 1, "identity": asdict(IDENTITY),
                                               "operation": "measure", "trust": trust}))
                paths = {"/sys/firmware/qemu_fw_cfg/by_name/opt/ceralive/image/raw": request,
                         "/dev/virtio-ports/ceralive-artifacts": wire}

                def unpack_builder(_path, output, _identity, *, approved_candidate):
                    assert approved_candidate is None
                    output.mkdir()
                    (output / "data").write_bytes(b"fixture keyring and source")
                    return SimpleNamespace(directory=output, board=IDENTITY.board, device_root="data",
                                           source_commit=IDENTITY.commit, epoch=IDENTITY.epoch, objects=(
                                               SimpleNamespace(sha256="data", kind="pinned-source"),
                                               SimpleNamespace(sha256=archive_id, kind="builder-image")))

                def engine(args, **kwargs):
                    if args[:1] == ["bash"]:
                        return subprocess.CompletedProcess(args, 0, "data")
                    if args[0] == "fallocate":
                        raise BuildReady
                    if args[:2] == ["docker", "load"]:
                        assert args[2:] == ["-i", str(root / "guest/input" / archive_id)]
                        return subprocess.CompletedProcess(args, 0)
                    if args in (["docker", "image", "inspect", tag], ["docker", "image", "inspect", "--", tag]):
                        if row is None:
                            raise subprocess.CalledProcessError(1, args, stderr=b"/private/path/credential")
                        return subprocess.CompletedProcess(args, 0, json.dumps([row]))
                    assert args == ["docker", "image", "save", "--platform", "linux/arm64", "--", tag]
                    if case == "export error":
                        raise subprocess.CalledProcessError(1, args, stderr=b"/private/path/credential")
                    named_digest = hashlib.sha256(config if case == "tampered config" else blob or config).hexdigest()
                    config_name = "blobs/sha256/" + named_digest
                    entries = {"manifest.json": json.dumps([{"Config": config_name, "RepoTags": [tag],
                                                            "Layers": []}]).encode()}
                    if blob is not None:
                        entries[config_name] = blob
                    with tarfile.open(fileobj=kwargs["stdout"], mode="w") as tar:
                        for name, data in entries.items():
                            member = tarfile.TarInfo(name)
                            member.size = len(data)
                            tar.addfile(member, io.BytesIO(data))
                    return subprocess.CompletedProcess(args, 0)

                with patch.object(image_guest, "HOME", root / "guest"), \
                        patch.object(image_guest, "Path", side_effect=lambda p: paths.get(p, pathlib.Path(p))), \
                        patch.object(image_guest, "unpack", side_effect=unpack_builder), \
                        patch.object(image_guest, "source_checkout", return_value=root / "source"), \
                        patch.object(image_guest.shutil, "copyfile"), \
                        patch.object(image_guest, "resolve", return_value={"KERNEL_SOURCE_PACKAGE_VERSION": "7.2.0-ceralive8"}), \
                        patch.object(image_guest, "stage_kernel_metadata"), \
                        patch.object(image_guest, "run_gate", side_effect=engine):
                    try:
                        image_guest.main()
                    except BuildReady:
                        assert code is None and not wire.exists(), (shape, case)
                        continue
                    except StreamError:
                        assert code is not None, (shape, case, "approved image was refused")
                    else:
                        raise AssertionError((shape, case, "did not reach builder admission boundary"))
                target = root / "decoded"
                target.mkdir()
                with wire.open("rb") as frame:
                    assert [member.id for member in decode(frame, target, IDENTITY)] == ["failure.json"]
                assert exact_json(json.loads((target / "failure.json").read_text()), {
                    "schema": 1, "identity": asdict(IDENTITY), "failure": "StreamError", "exit": None,
                    "failure_code": code, "expected_config_digest": config_id, "observed_config_digest": observed,
                }), (shape, case)


def test_host_rejects_failed_measurement_and_records_only_validated_diagnostics() -> None:
    marker = "/private/credential-fixture"
    failure = {"schema": 1, "identity": asdict(IDENTITY), "failure": "StreamError", "exit": None}
    report = failure | {"failure_code": "builder_config_digest_mismatch",
                        "expected_config_digest": "sha256:" + "a" * 64,
                        "observed_config_digest": "sha256:" + "b" * 64}
    depth = 100_000
    nested = b"[" * depth + json.dumps(marker).encode() + b"]" * depth
    loads = json.loads
    command_failure = failure | {"failure": "CalledProcessError", "exit": 1}
    wrong_identity = Identity("other-attempt", IDENTITY.board, IDENTITY.commit, IDENTITY.epoch, IDENTITY.input_sha256)
    process_cases = (
        ("command exit 1", command_failure, IDENTITY, True),
        ("command exit 2", command_failure | {"exit": 2}, IDENTITY, True),
        ("command exit 255", command_failure | {"exit": 255}, IDENTITY, True),
        ("command with code", report | command_failure, IDENTITY, True),
        ("command bool exit", command_failure | {"exit": True}, IDENTITY, False),
        ("command string exit", command_failure | {"exit": "1"}, IDENTITY, False),
        ("command guest text exit", command_failure | {"exit": marker}, IDENTITY, False),
        ("command float exit", command_failure | {"exit": 1.0}, IDENTITY, False),
        ("command null exit", command_failure | {"exit": None}, IDENTITY, False),
        ("command zero exit", command_failure | {"exit": 0}, IDENTITY, False),
        ("command negative exit", command_failure | {"exit": -1}, IDENTITY, False),
        ("command exit 256", command_failure | {"exit": 256}, IDENTITY, False),
        ("command huge exit", command_failure | {"exit": 10**50}, IDENTITY, False),
        ("command extra field", command_failure | {"output": marker}, IDENTITY, False),
        ("command unknown code", (report | command_failure) | {"failure_code": marker}, IDENTITY, False),
        ("command wrong frame identity", command_failure, wrong_identity, False),
        ("command wrong record identity", command_failure | {"identity": asdict(wrong_identity)}, IDENTITY, False),
        ("command unknown failure kind", command_failure | {"failure": marker}, IDENTITY, False),
        ("command non-string failure kind", command_failure | {"failure": [marker]}, IDENTITY, False),
        ("command unknown failure kind with null exit", failure | {"failure": marker}, IDENTITY, False),
        ("command non-string failure kind with null exit", failure | {"failure": [marker]}, IDENTITY, False),
        ("command timeout", failure | {"failure": "TimeoutExpired"}, IDENTITY, True),
        ("command timeout with exit", command_failure | {"failure": "TimeoutExpired"}, IDENTITY, False),
        ("command timeout with code", report | {"failure": "TimeoutExpired"}, IDENTITY, False),
        ("guest I/O error", failure | {"failure": "FileNotFoundError"}, IDENTITY, True),
        ("command I/O error with code", report | {"failure": "FileNotFoundError"}, IDENTITY, False),
        ("guest value error", failure | {"failure": "JSONDecodeError"}, IDENTITY, True),
        ("guest missing field", failure | {"failure": "KeyError"}, IDENTITY, True),
    )
    for case, code, data, frame_identity, suffix, expected in (
        ("nonzero", 1, json.dumps(report).encode(), IDENTITY, b"", report),
        ("zero", 0, json.dumps(report | {"observed_config_digest": None}).encode(), IDENTITY, b"",
         report | {"observed_config_digest": None}),
        ("legacy", 0, json.dumps(failure).encode(), IDENTITY, b"", failure),
        ("unlisted field", 1, json.dumps(report | {"extra": marker}).encode(), IDENTITY, b"", None),
        ("unknown code", 1, json.dumps(report | {"failure_code": marker}).encode(), IDENTITY, b"", None),
        ("invalid digest", 0, json.dumps(report | {"observed_config_digest": marker}).encode(), IDENTITY, b"", None),
        ("invalid JSON", 1, marker.encode(), IDENTITY, b"", None),
        ("recursion error on nonzero exit", 1, nested, IDENTITY, b"", None),
        ("recursion error on zero exit", 0, nested, IDENTITY, b"", None),
        ("nested JSON on nonzero exit", 1, nested, IDENTITY, b"", None),
        ("nested JSON on zero exit", 0, nested, IDENTITY, b"", None),
        ("cancelled parse", 1, json.dumps(report).encode(), IDENTITY, b"", None),
        ("oversized", 1, b" " * (1024**2) + json.dumps(report).encode(), IDENTITY, b"", None),
        ("wrong frame identity", 1, json.dumps(report).encode(),
         Identity("other-attempt", IDENTITY.board, IDENTITY.commit, IDENTITY.epoch, IDENTITY.input_sha256), b"", None),
        ("trailing data", 1, json.dumps(report).encode(), IDENTITY, marker.encode(), None),
        ("empty", 1, None, IDENTITY, b"", None),
        *((case, code, json.dumps(row).encode(), identity, b"", row if valid else None)
          for code in (0, 1) for case, row, identity, valid in process_cases),
    ):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            attempt = root / IDENTITY.attempt
            attempt.mkdir()
            output = attempt / "build"
            capsule, base, wire = (root / name for name in ("capsule", "base", "wire"))
            capsule.touch()
            base.touch()
            with wire.open("wb") as frame:
                if data is not None:
                    records = [("failure.json", data)]
                    if case.startswith("command "):
                        records.append(("build.log", marker.encode()))
                    encode(frame, records, frame_identity)
                frame.write(suffix)
            request = {"capsule": capsule, "base_sha256": "c" * 64,
                       "retained_bytes": 0, "deadline": time.monotonic() + 10, "payload": {
                           "identity": asdict(IDENTITY), "operation": "measure",
                           "trust": {"root_der_sha256": "d" * 64}}}

            @contextmanager
            def disk(_base, job, _cancel):
                with tempfile.TemporaryFile() as overlay:
                    job.overlay_created(overlay.fileno())
                    yield root / "overlay", overlay.fileno()

            def spawn(_argv, **_options):
                return subprocess.Popen([sys.executable, "-c",
                                         "import sys; sys.stdout.buffer.write(open(sys.argv[1], 'rb').read());"
                                         "raise SystemExit(int(sys.argv[2]))", str(wire), str(code)],
                                        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

            def measure(_args, _parser, cancellation, jobs):
                image_vm.execute(base, output, request, cancellation, jobs)
                raise AssertionError("failed guest reached the verifier")

            def parse(value, **options):
                if value == data:
                    if case.startswith("recursion error "):
                        raise RecursionError(marker)
                    if case == "cancelled parse":
                        raise Cancelled("runner cancelled")
                return loads(value, **options)

            mask = signal.pthread_sigmask(signal.SIG_BLOCK, set())
            with patch.object(vm, "job_disk", disk), patch.object(vm, "spawn_qemu", spawn), \
                    patch.object(image_vm, "measure_image", measure), patch.object(image_vm, "disk_headroom"), \
                    patch.object(image_lifecycle, "disk_headroom"), \
                    patch.object(image_lifecycle, "process_priority", return_value={"nice": 9}), \
                    patch.object(image_vm.json, "loads", side_effect=parse), \
                    patch.object(image_lifecycle, "report_error") as diagnostic:
                try:
                    status = image_vm.run_image(SimpleNamespace(image_mode="measure"), None, vm.Cancellation())
                finally:
                    signal.pthread_sigmask(signal.SIG_SETMASK, mask)
            outcome = json.loads((attempt / "exit.json").read_text())
            teardown = json.loads((output / "teardown.json").read_text())
            assert teardown["qemu_exit"] == code and teardown["qemu_reaped"] is True, case
            assert status == outcome["launcher_exit"] == 1 and outcome["pair_complete"] is False, case
            assert not (output / "transport-validation.json").exists(), case
            assert not (attempt / "acceptance.json").exists(), case
            artifact = output / "artifacts/failure.json"
            messages = [str(call.args[0]) for call in diagnostic.call_args_list]
            assert all(marker not in message for message in messages), (case, messages)
            if expected is not None:
                assert artifact.is_file(), (case, "validated diagnostic missing")
                assert exact_json(json.loads(artifact.read_text()), expected), case
                assert {path.name for path in artifact.parent.iterdir()} == {"failure.json"}, case
                assert outcome["stop_reason"] == "StreamError", case
                match expected["failure"]:
                    case "CalledProcessError":
                        expected_message = f"guest build command failed (exit {expected['exit']})"
                    case "TimeoutExpired":
                        expected_message = "guest command timed out"
                    case _:
                        expected_message = ("guest builder check failed: builder_config_digest_mismatch"
                                            if "failure_code" in expected else "guest reported a failure")
                assert messages == [expected_message], (case, messages)
            else:
                assert not artifact.exists(), (case, "unvalidated diagnostics published")
                if case == "cancelled parse":
                    assert messages == ["runner cancelled"] and outcome["stop_reason"] == "cancelled", (case, messages)
                elif code:
                    assert messages == ["image guest exited (1)"], (case, messages)
                elif case == "recursion error on zero exit":
                    assert messages == ["returned artifact set is incomplete"], (case, messages)
                elif case == "nested JSON on zero exit":
                    assert messages in (["returned artifact set is incomplete"],
                                        ["invalid guest failure diagnostics"]), (case, messages)
                elif case.startswith("command "):
                    error = ("terminal manifest identity or inventory mismatch" if frame_identity != IDENTITY
                             else "invalid guest failure diagnostics")
                    assert messages == [error], (case, messages)


def test_mirror_never_accepts_exit_without_a_shutdown_acknowledgement() -> None:
    child = """
import os, signal, sys
print('CERALIVE_SEALED_MIRROR_READY', flush=True)
os.read(sys.stdin.fileno(), 1)
if sys.argv[1] == 'foreign':
    os.kill(os.getpid(), signal.SIGTERM)
elif sys.argv[1] == 'ack':
    print('CERALIVE_SEALED_MIRROR_STOPPED', flush=True)
"""
    for mode in ("ack", "silent", "foreign"):
        with subprocess.Popen([sys.executable, "-c", child, mode],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as mirror:
            try:
                with image_guest.ready_mirror(mirror):
                    pass
            except StreamError:
                assert mode != "ack", mode
            else:
                assert mode == "ack", mode
            finally:
                if mirror.poll() is None:
                    mirror.kill()
                    mirror.wait(timeout=2)


def assemble_image_payload(root: pathlib.Path) -> None:
    """Decode the cloud-init file emitted by the real build-base command."""
    image = b"fixture cloud image"
    proc = pathlib.Path("/proc/123")
    read_text, read_bytes = pathlib.Path.read_text, pathlib.Path.read_bytes

    def run(args, **_kwargs):
        match args[:2]:
            case ["curl", "-fSL"]:
                pathlib.Path(args[-1]).write_bytes(image)
            case ["qemu-img", "convert"]:
                pathlib.Path(args[-1]).touch()
            case ["qemu-img", "resize"]:
                pass
            case ["xorriso", "-as"]:
                config = vm.yaml.safe_load(pathlib.Path(args[-2]).read_text())
                for row in config["write_files"]:
                    destination = root / row["path"].lstrip("/")
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    content = row["content"].encode()
                    destination.write_bytes(base64.b64decode(content) if row.get("encoding") == "b64" else content)
                    destination.chmod(int(row["permissions"], 8))
            case _:
                raise AssertionError(args)

    argv = ["vm.py", "build-base", "--profile", "image", "--base", str(root / "fixture-base")]
    with patch.object(sys, "argv", argv), patch.object(vm.os, "getppid", return_value=123), \
            patch.object(pathlib.Path, "read_text",
                         lambda path: "flock\n" if path == proc / "comm" else read_text(path)), \
            patch.object(pathlib.Path, "read_bytes",
                         lambda path: b"flock\0--exclusive\0--close\0" if path == proc / "cmdline" else read_bytes(path)), \
            patch.object(vm, "sanitize_startup", return_value=[]), patch.object(vm, "die_with_parent"), \
            patch.object(image_resources, "require_host_lock"), patch.object(image_resources, "cgroup_admission"), \
            patch.object(image_resources, "disk_headroom"), patch.object(type(image_resources.CAPS), "qemu_limit"), \
            patch.object(vm, "IMAGE_SHA", hashlib.sha256(image).hexdigest()), \
            patch.object(vm, "run", run), patch.object(vm, "boot"):
        assert vm.main(vm.Cancellation()) == 0


def test_generated_image_payload_imports_the_shared_firmware_matcher() -> None:
    with tempfile.TemporaryDirectory() as temporary:
        root = pathlib.Path(temporary)
        assemble_image_payload(root)
        child = """
import sys
sys.path.insert(0, sys.argv[1])
from image_verify import candidate_consumers
proof = candidate_consumers(
    {"r8a779x_usb3_rom.mem": "file"},
    ["r8a779x_usb3_*.mem\\tdriver (built-in)"],
)
assert proof == {"r8a779x_usb3_rom.mem": ["driver"]}, proof
"""
        subprocess.run([sys.executable, "-IB", "-c", child, str(root / "usr/local/lib/ceralive-kernel-runner")],
                       cwd=root, check=True, timeout=30)


def test_generated_image_payload_starts_mirror_and_reports_http_outcomes() -> None:
    # Substitute only the bind address and the fixture's signature verifier.
    # The isolated interpreter can import only the standard library and the installed files.
    child = """
import errno, hashlib, http.server, os, pathlib, runpy, selectors, sys
script, port_file = map(pathlib.Path, sys.argv[1:3])
mode = sys.argv[3]
objects = pathlib.Path(os.environ["CERALIVE_SEALED_INPUTS"])
if mode == "marker-error":
    write_text = pathlib.Path.write_text
    def fail_marker(path, *args, **kwargs):
        if path == objects / "missing-object":
            port_file.with_name("marker-failed").touch()
            raise OSError(errno.EIO, "fixture failed miss marker")
        return write_text(path, *args, **kwargs)
    pathlib.Path.write_text = fail_marker
if mode == "stop-retry":
    read = os.read
    selector = selectors.DefaultSelector
    def interrupt(operation):
        marker = port_file.with_name(operation)
        if not marker.exists():
            marker.touch()
            raise OSError(errno.EIO, "fixture stop " + operation)
    def read_control(fd, size):
        if fd == 0:
            interrupt("read")
        return read(fd, size)
    class StopSelector(selector):
        def select(self, timeout=None):
            events = super().select(timeout)
            if any(key.fd == 0 for key, _ in events):
                interrupt("select")
            return events
    os.read = read_control
    selectors.DefaultSelector = StopSelector
class LoopbackServer(http.server.HTTPServer):
    def __init__(self, address, handler):
        assert address == ("127.0.0.1", 3142)
        class FixtureHandler(handler):
            def end_headers(self):
                super().end_headers()
                if mode == "short-source":
                    expected = hashlib.sha256(b"public package fixture").hexdigest()
                    (objects / expected).write_bytes(b"public package fixtur")
                if mode == "short":
                    original = self.wfile
                    class Short:
                        def write(self, data):
                            return original.write(data[:-1])
                        def __getattr__(self, name):
                            return getattr(original, name)
                    self.wfile = Short()
        super().__init__(("127.0.0.1", 0), FixtureHandler)
        port_file.write_text(str(self.server_port))
http.server.HTTPServer = LoopbackServer
sys.path.insert(0, str(script.parent))
sys.argv = [str(script), "serve-managed"]
runpy.run_path(str(script), run_name="__main__")
"""
    with tempfile.TemporaryDirectory() as temporary:
        root = pathlib.Path(temporary)
        assemble_image_payload(root)
        library = root / "usr/local/lib/ceralive-kernel-runner"
        script, address = library / "sealed-inputs.py", root / "mirror-port"
        argv = [sys.executable, "-B", "-I", "-S", "-c", child, str(script), str(address)]
        def mirror_env(objects: pathlib.Path) -> dict[str, str]:
            return {"PATH": os.environ["PATH"], "HOME": temporary, "LANG": "C.UTF-8",
                    "CERALIVE_SEALED_INPUTS": str(objects), "CERALIVE_BUILD_PURPOSE": "rootfs-measurement"}

        # The entry point imports the Python helpers and sources both shell validators.
        dependencies = ("sealed-inputs.py", "image_urls.py", "vm_process.py", "fetch-debs-auth.sh", "fetch/index.sh")
        for name in dependencies:
            installed = library / name
            omitted = installed.with_suffix(".omitted")
            installed.rename(omitted)
            try:
                with bootstrap_fixture() as objects:
                    result = subprocess.run([*argv, "hit"], cwd=root,
                                            env=mirror_env(objects),
                                            input=b"S", capture_output=True, timeout=5)
                assert result.returncode == 1 and b"CERALIVE_SEALED_MIRROR_READY" not in result.stdout, (
                    name, result.returncode, result.stdout, result.stderr)
            finally:
                omitted.rename(installed)
        for mode in ("hit", "miss", "short", "short-source", "marker-error", "foreign-term", "stop-retry"):
            healthy = mode in ("hit", "stop-retry")
            with bootstrap_fixture() as objects, subprocess.Popen(
                [*argv, mode], cwd=root, env=mirror_env(objects),
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            ) as mirror:
                try:
                    assert select.select([mirror.stdout], [], [], 5)[0], "installed mirror did not report readiness"
                    ready = mirror.stdout.readline()
                    if ready != b"CERALIVE_SEALED_MIRROR_READY\n":
                        stdout, stderr = mirror.communicate(timeout=2)
                        raise AssertionError((mirror.returncode, ready + stdout, stderr))
                    if mode == "foreign-term":
                        mirror.terminate()
                        stdout, stderr = mirror.communicate(timeout=2)
                        assert (mirror.returncode, stdout) == (1, b""), stderr
                        assert not (objects / "missing-object").exists()
                        continue
                    connection = http.client.HTTPConnection("127.0.0.1", int(address.read_text()), timeout=2)
                    try:
                        url = PACKAGE_URL + ".missing" if mode in ("miss", "marker-error") else PACKAGE_URL
                        connection.request("GET", url)
                        try:
                            response = connection.getresponse()
                            body = response.read()
                        except http.client.IncompleteRead as error:
                            assert mode in ("short", "short-source") and error.partial == b"public package fixtur"
                            body = error.partial
                        except http.client.RemoteDisconnected:
                            assert mode == "marker-error"
                        else:
                            assert mode not in ("short", "short-source", "marker-error")
                    finally:
                        connection.close()
                    stdout, stderr = mirror.communicate(b"S", timeout=2)
                    assert (mirror.returncode, stdout) == (
                        (0, b"CERALIVE_SEALED_MIRROR_STOPPED\n") if healthy else (1, b"")
                    ), stderr
                    if mode == "marker-error":
                        assert address.with_name("marker-failed").is_file()
                        assert not (objects / "missing-object").exists()
                        continue
                    assert response.status == (404 if mode == "miss" else 200)
                    if mode == "miss":
                        assert (objects / "missing-object").read_text() == hashlib.sha256(url.encode()).hexdigest() + "\n"
                    else:
                        assert body == (b"public package fixture" if healthy else b"public package fixtur")
                        assert not (objects / "missing-object").exists()
                    if mode == "stop-retry":
                        assert all(address.with_name(op).is_file() for op in ("read", "select"))
                    validity = json.loads((objects / "metadata-validity.json").read_text())
                    release_sha = json.loads((objects / "inventory.json").read_text())["repositories"]["debian-bootstrap"]["inrelease"]
                    assert validity["purpose"] == "rootfs-measurement"
                    assert [(row["repository"], row["release_sha256"], row["freshness_checked"])
                            for row in validity["repositories"]] == [("debian-bootstrap", release_sha, True)]
                finally:
                    if mirror.poll() is None:
                        mirror.kill()
                        mirror.wait(timeout=2)


def test_measure_uses_base_mirror_for_historical_and_current_sources() -> None:
    spawn = subprocess.Popen
    server = pathlib.Path(__file__).resolve().parents[1] / "lib/sealed-inputs.py"
    mirror_code = """
import hashlib, http.server, pathlib, runpy, sys
script, objects, address, transcript = map(pathlib.Path, sys.argv[1:])
module = runpy.run_path(str(script))
serve = module["serve"]
digest = hashlib.sha256((objects / "data").read_bytes()).hexdigest()
(objects / "data").rename(objects / digest)
class LoopbackServer(http.server.HTTPServer):
    def __init__(self, requested, handler):
        assert requested == ("127.0.0.1", 3142)
        super().__init__(("127.0.0.1", 0), handler)
        address.write_text(str(self.server_port))
def record_marker(marker, *, flush):
    print(marker, flush=flush)
    with transcript.open("a") as copy:
        print(marker, file=copy)
serve.__globals__.update(HTTPServer=LoopbackServer, print=record_marker, mirror_validities=lambda _: (),
                         inventory=lambda _: {"objects": [{
                             "urls": ["https://deb.debian.org/debian/fixture"], "sha256": digest
                         }]})
serve(objects, managed=True)
"""
    for revision in ("14bf9c4ab61d340951f5b8a46e988df2e5445c98", "c" * 40):
        for missed in (False, True):
            with tempfile.TemporaryDirectory() as temporary:
                root = pathlib.Path(temporary)
                source, home, objects = (root / name for name in ("source", "home", "objects"))
                board = IDENTITY.board
                for directory in (source / "lib", source / "mkosi", home, objects,
                                  source / "images" / board):
                    directory.mkdir(parents=True)
                # The checked-out script must not run, regardless of its protocol.
                (source / "lib/sealed-inputs.py").write_text("raise SystemExit(99)\n")
                (source / "lib/kernel_release.py").symlink_to(ROOT / "lib/kernel_release.py")
                (source / "images" / board / "fixture.measurement.json").touch()
                (objects / "data").write_bytes(b"offline fixture")
                (home / "swap").touch()
                capsule = SimpleNamespace(directory=objects, board=board, device_root="data",
                                          source_commit=revision, epoch=IDENTITY.epoch,
                                          objects=[SimpleNamespace(sha256="data", kind="pinned-source")])
                repositories = {name: {"suite": "stable", "keyring": "data", "origin": "unused"}
                                for name in ("firstparty", "bsp", "debian-source")}
                version = "7.2.0-ceralive8" if revision.startswith("14bf") else "7.2.0-ceralive9"
                params = {"KERNEL_PACKAGES": KERNEL_PACKAGE, "ARCH": "arm64", "KERNEL_SOURCE_PACKAGE_VERSION": version}
                job = {"identity": {"input_sha256": IDENTITY.input_sha256}, "trust": {
                    "root_der_sha256": "0" * 64, "repositories": repositories, "os_version": "",
                    "addon_public_object": "", "paseto_public_object": "", "builder_images": [],
                    "kernel_metadata": kernel_metadata_fixture(objects, version),
                }}
                launches = []
                replies = []
                address = root / "mirror-port"
                transcript = root / "mirror-control"
                mirrors = []

                def start(args, **kwargs):
                    launches.append(args)
                    if args[-1] == "serve-managed":
                        assert args[1] == str(pathlib.Path(image_guest.__file__).with_name("sealed-inputs.py"))
                        child = spawn([sys.executable, "-B", "-c", mirror_code,
                                       str(server), str(objects), str(address), str(transcript)], **kwargs)
                        mirrors.append(child)
                        return child
                    assert args == ["bash", str(source / "build"), board, "--rootfs-measurement"]
                    assert kwargs["env"]["CERALIVE_IMAGE_BUILD_COMMIT"] == revision
                    connection = http.client.HTTPConnection("127.0.0.1", int(address.read_text()), timeout=2)
                    try:
                        name = "missing" if missed else "fixture"
                        connection.request("GET", f"http://deb.debian.org/debian/{name}")
                        response = connection.getresponse()
                        replies.append((response.status, response.read()))
                    finally:
                        connection.close()
                    return spawn([sys.executable, "-B", "-c", "pass"], **kwargs)

                copyfile = image_guest.shutil.copyfile

                def copy(src, dst):
                    if dst != "/usr/share/keyrings/debian-archive-keyring.gpg":
                        return copyfile(src, dst)

                with patch.object(image_guest, "HOME", home), patch.object(image_guest.shutil, "copyfile", copy), \
                        patch.object(image_guest, "command", return_value="data"), \
                        patch.object(image_guest, "resolve", return_value=params), \
                        patch.object(image_guest, "run_gate"), \
                        patch.object(image_guest.subprocess, "Popen", start):
                    try:
                        records = image_guest.measure(source, capsule, job)
                    except StreamError:
                        assert missed, revision
                    else:
                        assert not missed and len(records) == 20, (revision, records)
                assert len(launches) == 2, (revision, missed, launches)
                markers = transcript.read_text().splitlines()
                assert markers == (["CERALIVE_SEALED_MIRROR_READY"] if missed else
                                   ["CERALIVE_SEALED_MIRROR_READY", "CERALIVE_SEALED_MIRROR_STOPPED"]), (
                                       revision, missed, markers)
                assert [child.returncode for child in mirrors] == [1 if missed else 0]
                if missed:
                    assert len(replies) == 1 and replies[0][0] == 404
                    assert (objects / "missing-object").is_file()
                else:
                    assert replies == [(200, b"offline fixture")]
                    assert not (objects / "missing-object").exists()


def wrong_typed_records(record):
    def fields(value, path):
        if type(value) in (int, bool):
            replacements = (float(value), str(value), None, bool(value) if type(value) is int else int(value))
        else:
            replacements = ({dict: [], list: {}, str: 1}[type(value)], None)
        for invalid in replacements:
            yield path, invalid
        if type(value) is dict:
            for key, child in value.items():
                yield from fields(child, (*path, key))
        if type(value) is list:
            for index, child in enumerate(value):
                yield from fields(child, (*path, index))

    for path, replacement in fields(record, ()):
        if not path:
            yield path, replacement
            continue
        changed = deepcopy(record)
        parent = changed
        for key in path[:-1]:
            parent = parent[key]
        parent[path[-1]] = replacement
        yield path, changed


def test_measurement_and_verifier_records_reject_every_wrong_typed_field() -> None:
    root = "d" * 64
    members = tuple(Member(name, 1, "a" * 64) for name in (
        "rootfs.tar", "packages.lock.json", "rootfs_a.ext4", "rootfs_b.ext4", "rootfs_a.reserve",
        "rootfs_b.reserve", "rootfs_a.header", "rootfs_b.header", "boot.scr", "boot.scr.sha256"))
    row = {
        "schema": 1, "purpose": "rootfs-measurement", "build_mode": "production",
        "board": IDENTITY.board, "source_commit": IDENTITY.commit, "source_date_epoch": IDENTITY.epoch,
        "input_sha256": IDENTITY.input_sha256, "public_root_der_sha256": root, "kernel_version": "fixture",
        "stages": dict.fromkeys(("resolve", "fetch", "kernel-reuse", "rauc-build", "partition", "bsp",
                                 "mkosi", "tar", "boot", "size", "firmware-closure", "packages-lock",
                                 "parity", "raw-slots"), 0),
        "slot_only_additions": ["usr/lib/ceralive/boot/boot.scr", "usr/lib/ceralive/boot/boot.scr.sha256"],
        "metadata_validity": {"schema": 1, "purpose": "rootfs-measurement", "repositories": [{
            "repository": "firstparty", "release_date": "2026-11-19T00:00:00+00:00",
            "release_sha256": "e" * 64, "freshness_checked": False, "freshness": "NOT checked",
        }]},
        "artifacts": {member.id: {"sha256": member.sha256, "bytes": member.length} for member in members},
        "signed_candidate": False,
    }
    inventory = {member.id: member.sha256 for member in members}
    verifier = {"schema": 1, "verified": True, "build_identity": asdict(IDENTITY), "artifacts": inventory, "slots": [
        firmware_receipt_slot({"slot": slot, "reserve": "reserved", "removed": ["amdgpu"], "retained": ["nvidia"],
         "firmware_references": ["nvidia/retained.bin\t7.2.0-ceralive-rk3588/nouveau.ko"],
         "examined_firmware_references": 1, "nouveau_present": True,
         "candidate_consumers": {"amdgpu": [], "nvidia": ["nouveau"]}}, ["nouveau.ko"])
        for slot in ("rootfs_a", "rootfs_b")
    ]}
    for record, check, args in (
        (row, image_vm.measurement_stages, (IDENTITY, root, members)),
        (verifier, image_vm.validate_verification,
         (IDENTITY, inventory, ["nouveau.ko"], (dict.fromkeys(("amdgpu", "nvidia"), "directory"), set()))),
    ):
        check(record, *args)
        for path, invalid in wrong_typed_records(record):
            try:
                check(invalid, *args)
            except StreamError:
                pass
            else:
                raise AssertionError(f"accepted wrong type at {path}")


def test_terminal_manifest_rejects_every_wrong_typed_field() -> None:
    from image_stream import MAGIC

    content = b"{}"
    member = Member("verification.json", len(content), hashlib.sha256(content).hexdigest())
    first = MAGIC + json.dumps(asdict(member)).encode() + b"\n" + content
    manifest = {"schema": 1, "identity": asdict(IDENTITY), "members": [asdict(member)]}

    def frame(row):
        data = json.dumps(row).encode()
        header = Member("manifest", len(data), hashlib.sha256(data).hexdigest())
        return first + json.dumps(asdict(header)).encode() + b"\n" + data

    with tempfile.TemporaryDirectory() as temporary:
        assert decode(io.BytesIO(frame(manifest)), pathlib.Path(temporary), IDENTITY) == (member,)
    for _, invalid in wrong_typed_records(manifest):
        rejected(frame(invalid))


def test_released_measurement_claims_require_independent_expected_values() -> None:
    """Receipt shape alone must not authorize a different release, kernel or reserve."""
    failures = []
    for revision, origin in ((8, "ceralive-kernel"), (9, "ceralive-kernel"), (9, "measurement-candidate")):
        kernel = (KERNEL_PACKAGE, f"7.2.0-ceralive{revision}", "arm64")
        root = "d" * 64
        members = tuple(Member(name, 1, "a" * 64) for name in (
            "rootfs.tar", "packages.lock.json", "rootfs_a.ext4", "rootfs_b.ext4", "rootfs_a.reserve",
            "rootfs_b.reserve", "rootfs_a.header", "rootfs_b.header", "boot.scr", "boot.scr.sha256"))
        metadata = {"schema": 1, "purpose": "rootfs-measurement", "repositories": [
            {"repository": name, "release_date": "2026-11-19T00:00:00+00:00", "release_sha256": digest * 64,
             "freshness_checked": name != "debian-source",
             "freshness": "NOT checked" if name == "debian-source" else "checked"}
            for name, digest in (("firstparty", "a"), ("bsp", "b"), ("debian-source", "c"))]}
        measurement = {
            "schema": 1, "purpose": "rootfs-measurement", "build_mode": "production",
            "board": IDENTITY.board, "source_commit": IDENTITY.commit, "source_date_epoch": IDENTITY.epoch,
            "input_sha256": IDENTITY.input_sha256, "public_root_der_sha256": root, "kernel_version": kernel[1],
            "stages": dict.fromkeys(("resolve", "fetch", "kernel-reuse", "rauc-build", "partition", "bsp",
                                    "mkosi", "tar", "boot", "size", "firmware-closure", "packages-lock",
                                    "parity", "raw-slots"), 0),
            "slot_only_additions": ["usr/lib/ceralive/boot/boot.scr", "usr/lib/ceralive/boot/boot.scr.sha256"],
            "metadata_validity": deepcopy(metadata),
            "artifacts": {member.id: {"sha256": member.sha256, "bytes": member.length} for member in members},
            "signed_candidate": False,
        }
        inventory = {member.id: member.sha256 for member in members}
        reserves = {"rootfs_a": "observed reserve A", "rootfs_b": "observed reserve B"}
        modules = ["nouveau.ko"] if revision == 8 else ["fixture.ko"]
        references = ["nvidia/retained.bin\t7.2.0-ceralive-rk3588/nouveau.ko"] if revision == 8 else []
        policy = (dict.fromkeys(("nvidia", "amdgpu"), "directory"), set())
        verifier = {"schema": 1, "verified": True, "build_identity": asdict(IDENTITY), "artifacts": inventory, "slots": [
            firmware_receipt_slot({"slot": label, "reserve": reserves[label],
                "removed": ["amdgpu"] if revision == 8 else ["amdgpu", "nvidia"],
                "retained": ["nvidia"] if revision == 8 else [],
                "firmware_references": references, "examined_firmware_references": 1,
                "candidate_consumers": {"amdgpu": [], "nvidia": ["nouveau"] if revision == 8 else []},
                "nouveau_present": revision == 8}, modules) for label in reserves]}
        lock = dict(zip(("name", "version", "arch"), kernel, strict=True)) | {
            "sha256": "e" * 64, "origin": origin}
        evidence = image_vm.ReleaseEvidence(kernel, "e" * 64, metadata, origin)
        candidate = evidence if origin == "measurement-candidate" else None
        opposite_origin = "ceralive-kernel" if candidate else "measurement-candidate"
        if candidate:
            verifier["kernel"] = dict(lock)
        userspace = {"name": "base-files", "version": "13", "arch": "arm64",
                     "sha256": "f" * 64, "origin": "debian:stable"}
        lock_record = {"built_at": "2026-11-21T00:00:00Z", "source_date_epoch": IDENTITY.epoch,
                       "debian_release_dates": {"stable": "Thu, 19 Nov 2026 00:00:00 UTC"}, "packages": [lock]}

        def measurement_check(row):
            image_vm.measurement_stages(row, IDENTITY, root, members, kernel_version=kernel[1], validity=metadata)

        def verifier_check(row):
            image_vm.validate_verification(row, IDENTITY, inventory, modules, policy, reserves=reserves,
                                           candidate=candidate)

        def lock_check(row):
            image_verify.check_kernel_lock(image_verify.checked_lock(row, IDENTITY.epoch, origin=origin),
                                           kernel, "e" * 64, origin=origin)

        for label, check, record in (
            ("measurement", measurement_check, measurement), ("verifier", verifier_check, verifier),
            ("kernel lock", lock_check, lock_record),
        ):
            try:
                check(record)
            except (StreamError, TypeError) as error:
                failures.append((revision, label, "genuine rejected", str(error)))
                continue
            for path, invalid in wrong_typed_records(record):
                try:
                    check(invalid)
                except StreamError:
                    continue
                failures.append((revision, label, "wrong type accepted", path))
            for path, invalid in receipt_shape_faults(record):
                try:
                    check(invalid)
                except StreamError:
                    continue
                failures.append((revision, label, "shape fault accepted", path))
            for path, invalid in receipt_value_faults(record):
                try:
                    check(invalid)
                except StreamError:
                    continue
                failures.append((revision, label, "value fault accepted", path))
            with tempfile.TemporaryDirectory() as scratch:
                path = pathlib.Path(scratch) / "receipt.json"
                for location, wire in duplicate_receipt_keys(record):
                    path.write_text(wire)
                    try:
                        image_vm.returned_json(path)
                    except StreamError:
                        continue
                    failures.append((revision, label, "duplicate key accepted", location))
        for key, value in (("repository", "replacement"), ("release_date", "2026-11-18T00:00:00+00:00"),
                           ("release_sha256", "f" * 64), ("freshness_checked", False),
                           ("freshness", "NOT checked")):
            altered = deepcopy(measurement)
            altered["metadata_validity"]["repositories"][0][key] = value
            try:
                measurement_check(altered)
            except (StreamError, TypeError):
                continue
            failures.append((revision, "measurement", key, "substitution accepted"))
        for field, value in (("name", "linux-image-foreign"), ("version", "7.2.0-ceralive7"), ("arch", "amd64"),
                             ("sha256", "f" * 64), ("origin", opposite_origin)):
            try:
                lock_check(lock_record | {"packages": [lock | {field: value}]})
            except StreamError:
                continue
            failures.append((revision, "kernel lock", field, "substitution accepted"))
        lock_check(lock_record | {"packages": [lock, userspace]})
        for label, rows in (
            ("unexpected userspace field", [userspace | {"size": "123"}]),
            ("duplicate userspace identity", [userspace, userspace | {"version": "14"}]),
            ("candidate origin outside kernel", [userspace | {"origin": "measurement-candidate"}]),
            ("non-hex userspace digest", [userspace | {"sha256": "z" * 64}]),
        ):
            try:
                lock_check(lock_record | {"packages": [lock, *rows]})
            except StreamError:
                continue
            failures.append((revision, "package lock", label, "userspace fault accepted"))
        for label, check, altered in (
            ("kernel version", measurement_check, measurement | {"kernel_version": "7.2.0-ceralive7"}),
            ("kernel epoch", lock_check, lock_record | {"source_date_epoch": IDENTITY.epoch + 1}),
            *[(f"{slot['slot']} reserve", verifier_check,
               verifier | {"slots": [item | {"reserve": "different reserve"} if item is slot else item
                                     for item in verifier["slots"]]}) for slot in verifier["slots"]],
        ):
            try:
                check(altered)
            except StreamError:
                continue
            failures.append((revision, label, "substitution accepted"))
        with tempfile.TemporaryDirectory() as scratch:
            artifacts = pathlib.Path(scratch)
            body_by_file = {member.id: b"x" for member in members}
            body_by_file.update({slot + ".reserve": (value + "\n").encode() for slot, value in reserves.items()})
            body_by_file["packages.lock.json"] = json.dumps(lock_record).encode()
            resolved = dict(zip(("KERNEL_PACKAGES", "KERNEL_SOURCE_PACKAGE_VERSION", "ARCH"), kernel, strict=True))
            body_by_file["resolved.json"] = json.dumps(resolved).encode()
            digests = {name: hashlib.sha256(body).hexdigest() for name, body in body_by_file.items()}
            bound = deepcopy(measurement)
            bound["artifacts"] = {member.id: {"sha256": digests[member.id], "bytes": len(body_by_file[member.id])}
                                  for member in members}
            body_by_file["measurement.json"] = json.dumps(bound).encode()
            digests["measurement.json"] = hashlib.sha256(body_by_file["measurement.json"]).hexdigest()
            for name, body in body_by_file.items():
                path = artifacts / name
                path.write_bytes(body)
                path.chmod(0o600)
            assert image_vm.verify_released_receipts(artifacts, digests, IDENTITY, root, evidence) == reserves
            for name, label, body in (
                ("resolved.json", "resolver package", json.dumps(resolved | {"KERNEL_PACKAGES": "other"}).encode()),
                ("resolved.json", "resolver version", json.dumps(
                    resolved | {"KERNEL_SOURCE_PACKAGE_VERSION": "7.2.0-ceralive7"}).encode()),
                ("resolved.json", "resolver arch", json.dumps(resolved | {"ARCH": "amd64"}).encode()),
                ("rootfs_a.reserve", "changed reserve bytes", body_by_file["rootfs_b.reserve"]),
                ("packages.lock.json", "lock origin", json.dumps(lock_record | {"packages": [
                    lock | {"origin": opposite_origin if candidate else "foreign-release"}]}).encode().ljust(
                        len(body_by_file["packages.lock.json"]))),
                ("packages.lock.json", "lock kernel digest", json.dumps(
                    lock_record | {"packages": [lock | {"sha256": "f" * 64}]}).encode()),
                ("measurement.json", "host kernel binding", json.dumps(
                    bound | {"kernel_version": "7.2.0-ceralive7"}).encode()),
            ):
                if label in {"changed reserve bytes", "lock origin", "lock kernel digest"}:
                    # Isolate the claimed bytes/identity from the manifest's length check.
                    assert len(body) == len(body_by_file[name]), label
                file = artifacts / name
                file.write_bytes(body)
                try:
                    image_vm.verify_released_receipts(artifacts, digests, IDENTITY, root, evidence)
                except StreamError:
                    pass
                else:
                    failures.append((revision, label, "bound evidence fault accepted"))
                finally:
                    file.write_bytes(body_by_file[name])
    assert not failures, failures


def receipt_shape_faults(record):
    """Remove and add an entry at every nested collection, without changing its siblings."""
    def shapes(value, path):
        if isinstance(value, dict):
            yield (*path, "+extra"), value | {"unexpected": True}
            for key, child in value.items():
                yield (*path, "-" + key), {k: v for k, v in value.items() if k != key}
                for marker, modified in shapes(child, (*path, key)):
                    yield marker, value | {key: modified}
        elif isinstance(value, list):
            for index, child in enumerate(value):
                yield (*path, f"-{index}"), value[:index] + value[index + 1:]
                yield (*path, f"+{index}"), value + [child]
                for marker, modified in shapes(child, (*path, index)):
                    yield marker, value[:index] + [modified] + value[index + 1:]
    return shapes(record, ())


def duplicate_receipt_keys(record):
    """Carry duplicate keys through JSON instead of normalizing them in Python."""
    def variants(value, path):
        if isinstance(value, dict):
            for key, child in value.items():
                raw = json.dumps(value)
                yield (*path, key), raw[:-1] + ", " + json.dumps({key: child})[1:]
                for marker, replacement in variants(child, (*path, key)):
                    pairs = (json.dumps(k) + ": " + (replacement if k == key else json.dumps(v))
                             for k, v in value.items())
                    yield marker, "{" + ", ".join(pairs) + "}"
        elif isinstance(value, list):
            for index, child in enumerate(value):
                for marker, replacement in variants(child, (*path, index)):
                    yield marker, "[" + ", ".join(replacement if i == index else json.dumps(item)
                                                  for i, item in enumerate(value)) + "]"
    return variants(record, ())


def receipt_value_faults(record):
    """Change one scalar with the same JSON type."""
    def variants(value, path):
        if isinstance(value, dict):
            for key, child in value.items():
                for marker, changed in variants(child, (*path, key)):
                    yield marker, value | {key: changed}
        elif isinstance(value, list):
            for index, child in enumerate(value):
                for marker, changed in variants(child, (*path, index)):
                    yield marker, value[:index] + [changed] + value[index + 1:]
        elif type(value) is bool:
            yield path, not value
        elif type(value) is int:
            yield path, value + 1
        elif type(value) is str:
            # These strings are shape-checked local writer observations, not policy values.
            if path[0] == "built_at":
                yield path, "not-a-timestamp"
            elif path[0] == "debian_release_dates":
                yield path, ""
            else:
                yield path, "0" * 64 if len(value) == 64 else "altered"
    return variants(record, ())


def test_invalid_package_lock_entry_identifies_its_lane() -> None:
    for origin, label in (("ceralive-kernel", "released"), ("measurement-candidate", "candidate")):
        entry = {"name": KERNEL_PACKAGE, "version": "7.2.0-ceralive9", "arch": "arm64",
                 "sha256": "d" * 64, "origin": origin}
        lock = {"built_at": "2026-11-21T00:00:00Z", "source_date_epoch": IDENTITY.epoch,
                "debian_release_dates": {"stable": "2026-11-19"}, "packages": [entry]}
        assert image_verify.checked_lock(lock, IDENTITY.epoch, origin=origin) == [entry]
        lock["packages"] = [entry | {"sha256": "invalid"}]
        try:
            image_verify.checked_lock(lock, IDENTITY.epoch, origin=origin)
        except StreamError as error:
            assert str(error) == f"invalid {label} package lock entry", (origin, str(error))
        else:
            raise AssertionError(f"{label} lock accepted an invalid package digest")


if __name__ == "__main__":
    tests = [value for name, value in list(globals().items()) if name.startswith("test_")]
    for test in tests:
        test()
        print(f"PASS {test.__name__}")
    print(f"image route: {len(tests)} passed")
