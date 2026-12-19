#!/usr/bin/env bash
# Native CI prerequisites in the disposable VM. Never run on the workstation.
set -euo pipefail
[[ "$(systemd-detect-virt --vm)" == kvm || "$(systemd-detect-virt --vm)" == qemu ]]
[[ -d /sys/firmware/qemu_fw_cfg/by_name/opt/ceralive ]]
sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "${ROOT}"
python3 -m venv "${RUNNER_TEMP}/python"
export PATH="${RUNNER_TEMP}/python/bin:${PATH}"
source ci/provision-test-host.sh
install_test_requirements
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
read_rauc_pin
build_test_rauc "$work"
sudo meson install -C "${work}/build"
verify_test_rauc
reload_test_bus
source manifests/target-release.env
engine() { python3 "${ROOT}/ci/container-engine.py" docker "$@"; }
# Pinned like v2-ci.yml: the moving tag changed on 2026-12-19 and its apt broke kernel-stage-real. Bump both together.
image=debian:trixie@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2
[[ "${image}" == "debian:${RELEASE}@"* ]]
pull_test_image engine "$image"
pull_test_image engine "debian:${RELEASE}-slim"
container="$(engine create --cpus=1 --memory=1g --network none "${image}")"
trap 'engine rm "${container}"; rm -rf -- "${work}"' EXIT
engine export "${container}" >"${RUNNER_TEMP}/kernel-stage-rootfs.tar"
export CERALIVE_KERNEL_STAGE_ROOTFS="${RUNNER_TEMP}/kernel-stage-rootfs.tar"
unset CERALIVE_CI_SHARD
CERALIVE_RUN_REAL_AVAHI_CONTRACT=required \
  CERALIVE_RUN_REAL_RAUC_CONTRACT=required \
  CERALIVE_RUN_REAL_KERNEL_STAGE_CONTRACT=required \
  CERALIVE_RUN_REAL_PRIVILEGE_DROP_CONTRACT=required ./run-tests
