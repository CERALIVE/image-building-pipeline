#!/usr/bin/env python3
"""Exercise parity admission of both kernel return slots without mounting an image."""

from dataclasses import asdict
import json
from pathlib import Path
import runpy
import shutil
import subprocess
import tarfile
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

from image_route_test import IDENTITY, KERNEL_PACKAGE, ROOT, image_guest, image_verify, kernel_metadata_fixture
from parity_noexec_test import parity_fixture


def test_verifier_refuses_actual_slot_b_parity_failure() -> None:
    with tempfile.TemporaryDirectory() as temporary, parity_fixture() as (fixture, _env):
        root = Path(temporary)
        home = root / "home"
        home.mkdir()
        version = "7.2.0-ceralive9"
        params = {"BOARD_ID": IDENTITY.board, "DTB_NAME": "fixture", "SERIAL_CONSOLE": "fixture",
                  "KERNEL_PACKAGES": KERNEL_PACKAGE, "ARCH": "arm64", "KERNEL_SOURCE_PACKAGE_VERSION": version}
        approved = kernel_metadata_fixture(root, version)
        artifacts = {("kernel.SHA256SUMS" if name == "SHA256SUMS" else name): digest
                     for name, digest in approved.items()}
        for name in ("resolved.json", "measurement.json", "rootfs.tar", "boot.scr", "boot.scr.sha256",
                     "packages.lock.json"):
            artifacts[name] = name
        (root / "resolved.json").write_text(json.dumps(params))
        (root / "measurement.json").write_text(json.dumps({
            "public_root_der_sha256": "fixture-root", "kernel_version": version,
        }))
        with tarfile.open(root / "rootfs.tar", "w"):
            pass
        (root / "boot.scr").write_bytes(b"fixture boot")
        (root / "boot.scr.sha256").write_bytes(b"fixture digest")
        keyring = fixture / "etc/rauc/ceralive-keyring.pem"
        keyring.parent.mkdir()
        keyring.write_bytes(b"fixture root")
        (root / "device-root").write_bytes(keyring.read_bytes())
        status = fixture / "var/lib/dpkg/status"
        paragraphs = [
            entry + ("\nVersion: 1.0" if "\nVersion: " not in entry else "") + "\nArchitecture: arm64"
            for entry in status.read_text().strip().split("\n\n")
        ]
        status.write_text("\n\n".join(paragraphs) + "\n\n"
                          f"Package: {KERNEL_PACKAGE}\nStatus: install ok installed\n"
                          f"Version: {version}\nArchitecture: arm64\n\n")
        installed = runpy.run_path(str(ROOT / "lib/packages-lock.py"))["installed_packages"](status)
        (root / "packages.lock.json").write_text(json.dumps({
            "built_at": "2000-01-01T00:00:00Z", "source_date_epoch": IDENTITY.epoch,
            "debian_release_dates": {"stable": "Sat, 01 Jan 2000 00:00:00 UTC"},
            "packages": [row | {"origin": "ceralive-kernel" if row["name"] == KERNEL_PACKAGE
                                else "fixture", "sha256": "d" * 64} for row in installed],
        }))
        for label in ("rootfs_a", "rootfs_b"):
            for suffix, contents in (("ext4", ""), ("reserve", "fixture reserve"),
                                     ("header", f"Filesystem volume name: {label}\n")):
                name = f"{label}.{suffix}"
                artifacts[name] = name
                (root / name).write_text(contents)
        capsule = SimpleNamespace(directory=root, board=IDENTITY.board, device_root="device-root")
        job = {"build_identity": asdict(IDENTITY), "artifacts": artifacts,
               "trust": {"root_der_sha256": "fixture-root", "kernel_metadata": approved}}

        mounted: list[str] = []
        unmounted: list[str] = []
        passed: list[str] = []
        run = image_verify.run_gate

        def gate(args: list[str], *, env: dict[str, str], timeout: int = 30,
                 **_options: bool | int) -> subprocess.CompletedProcess:
            if args[0] == "mount":
                slot = Path(args[-1])
                mounted.append(slot.name)
                shutil.copytree(fixture, slot, dirs_exist_ok=True, symlinks=True)
                if slot.name == "rootfs_b":
                    (slot / "etc/systemd/network/10-ceralive-eth0.link").unlink()
            elif args[0] == "umount":
                unmounted.append(Path(args[-1]).name)
            elif args[0] == "dumpe2fs":
                return subprocess.CompletedProcess(args, 0, f"Filesystem volume name: {Path(args[-1]).stem}\n")
            elif len(args) > 1 and args[1].endswith("/lib/parity-check.sh"):
                slot = Path(args[2])
                manifest = ROOT / "manifests/boards" / f"{capsule.board}.yaml"
                assert args[2:] == [str(home / slot.name), str(manifest)], args
                result = run(args, env=env, timeout=min(timeout, 30), capture_output=True)
                passed.append(slot.name)
                return result
            elif "slot_reserve_assert_ext4" in " ".join(args):
                return subprocess.CompletedProcess(args, 0, "fixture reserve")
            elif "det_uuid" in " ".join(args):
                return subprocess.CompletedProcess(args, 0, "")
            elif "boot-payload" in args:
                for name in ("boot.scr", "boot.scr.sha256"):
                    shutil.copyfile(root / name, home / "compiled-boot" / name)
            else:
                assert args[0] == "e2fsck" or any(Path(arg).name in {
                    "rauc-pki-contract.sh", "measure-size.sh", "verify-boot-artifacts.sh", "check-firmware-closure.sh",
                } for arg in args), args
            return subprocess.CompletedProcess(args, 0)

        with patch.object(image_guest, "HOME", home), patch.object(image_guest, "resolve", return_value=params), \
                patch.object(image_verify, "run_gate", side_effect=gate), \
                patch.object(image_verify, "compare_slot"), patch.object(image_verify, "check_firmware", return_value={}):
            try:
                image_verify.verify(ROOT, capsule, job)
            except subprocess.CalledProcessError as error:
                assert error.returncode == 1 and error.cmd[2] == str(home / "rootfs_b"), error
                assert b"missing or changed naming file: 10-ceralive-eth0.link" in error.stderr, error.stderr
            else:
                raise AssertionError("verifier returned despite invalid slot B parity")
        assert mounted == unmounted == ["rootfs_a", "rootfs_b"]
        assert passed == ["rootfs_a"]
        assert not (home / "verification.json").exists()


if __name__ == "__main__":
    test_verifier_refuses_actual_slot_b_parity_failure()
    print("PASS: slot A parity passed; slot B rejected the missing Ethernet rule and no receipt was written")
