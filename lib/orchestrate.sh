#!/usr/bin/env bash
#
# orchestrate.sh — end-to-end builder for the CeraLive v2 image pipeline.
#
# `build <board>` (build) execs this with --board/--manifest. This file is the
# SEQUENCER: locations, configuration, the CLI, the per-board lock, the mkosi
# environment contract, and main(). Each [N/9] stage BODY lives in its own module
# under lib/stages/ and is documented there:
#
#   [1/9]  resolve       manifest → flat build params        stages/resolve.sh
#   [2/9]  fetch         stage BSP + first-party .debs       stages/fetch.sh
#   [2b/9] kernel-build  kernel from pinned source (variant) stages/kernel-build.sh
#   [2c/9] rauc-build    rauc from pinned upstream source    stages/rauc-build.sh
#   [3/9]  partition     classify staged .debs               stages/partition.sh
#   [4/9]  bsp-gate      every boot-BSP package obtainable   stages/bsp-gate.sh
#   [5/9]  mkosi         base → platform → runtime → app     stages/mkosi.sh
#   [6/9]  tar-emit      normalized <timestamp>.rootfs.tar   stages/tar-emit.sh
#   [6b/9] boot-verify   /boot is complete and loadable      stages/boot-verify.sh
#   [6c/9] size-gate     rootfs is within its size budget    stages/size-gate.sh
#   [6c-firmware/9] firmware-closure final driver firmware  stages/firmware-closure-gate.sh
#   [6d/9] packages-lock exact installed .deb provenance    stages/packages-lock.sh
#   [7/9]  parity        parity vs the v2 package manifests  stages/parity.sh
#   [8/9]  assemble      Stage-4 .raw + signed .raucb        stages/assemble.sh
#
# DESIGN (inherited from common.sh + learnings):
#   * strict mode + loud ERR trap; NO `|| true` swallowing. Any mkosi/apt/dpkg
#     failure aborts the whole build (MUST-NOT: don't swallow build errors).
#   * ZERO hardcoded board names / package lists / device paths. Everything
#     board-specific flows manifest → resolve.sh → environment → mkosi configs.
#   * [6/9]'s rootfs.tar is the parity artifact and is ALWAYS produced; [8/9] lays
#     it onto the frozen A/B GPT geometry only for the RK3588 custom-uboot adapter,
#     single-slot or A/B per the manifest's single_slot_fallback flag.
#
# shellcheck shell=bash

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/common.sh
source "${HERE}/common.sh"
# shellcheck source=lib/paths.sh
source "${HERE}/paths.sh"
# shellcheck source=lib/shared/deb-lib.sh
source "${HERE}/shared/deb-lib.sh"
# The ONE reader for manifests/target-release.env — the single source of truth for
# the target Debian suite (RELEASE) and its os-release VERSION_ID.
# shellcheck source=lib/shared/target-release-lib.sh
source "${HERE}/shared/target-release-lib.sh"
# The ONE reader for manifests/prune-paths.list (Todo 29) — feeds the generated
# runtime mkosi.local.conf RemoveFiles= (stages/mkosi.sh) and the base64 content
# forwarded to the device (run_mkosi_build below).
# shellcheck source=lib/shared/prune-paths-lib.sh
source "${HERE}/shared/prune-paths-lib.sh"

# ---------------------------------------------------------------------------
# Locations.
# ---------------------------------------------------------------------------
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
RESOLVE_SH="${HERE}/resolve.sh"
FETCH_DEBS_SH="${HERE}/fetch-debs.sh"
DEARMOR_APT_KEYRING_SH="${HERE}/dearmor-apt-keyring.sh"
MKOSI_PACKAGE_STAGING_SH="${HERE}/stage-mkosi-package.sh"
BUILD_KERNEL_SH="${HERE}/kernel/released.sh"
BUILD_RAUC_SH="${HERE}/build-rauc.sh"
PARITY_CHECK_SH="${HERE}/parity-check.sh"
VERIFY_BOOT_ARTIFACTS_SH="${HERE}/verify-boot-artifacts.sh"
MEASURE_SIZE_SH="${HERE}/measure-size.sh"
CHECK_SIZE_REGRESSION_SH="${PIPELINE_DIR}/ci/check-size-regression.sh"
CHECK_RELEASE_VARIANT_SH="${PIPELINE_DIR}/ci/check-release-variant.sh"
SIZE_BASELINE_DIR="${PIPELINE_DIR}/ci"
ASSEMBLE_DISK_SH="${HERE}/assemble-disk.sh"
ASSEMBLE_DISK_X86_SH="${HERE}/assemble-disk-x86.sh"
BUILD_BUNDLE_SH="${HERE}/build-bundle.sh"
INSTALL_BOOT_SH="${PIPELINE_DIR}/mkosi/platform/boot/install-boot.sh"
SEAL_RAW_CANDIDATE_SH="${PIPELINE_DIR}/ci/seal-raw-candidate.sh"
RAUC_PKI_CONTRACT_SH="${HERE}/rauc-pki-contract.sh"
MKOSI_DIR="${PIPELINE_DIR}/${CERALIVE_REL_MKOSI_DIR}"
IMAGES_DIR="${PIPELINE_DIR}/${CERALIVE_REL_IMAGES_DIR}"
# Staged .debs live under the mkosi dir (so the builder container, which mounts
# MKOSI_DIR, can see them) but OUTSIDE build/ — `mkosi --force` wipes build/ image
# outputs, and we must not lose the staging mid-build. Gitignored via mkosi/.gitignore.
STAGING_ROOT="${PIPELINE_DIR}/${CERALIVE_REL_STAGING_DIR}"
BUILD_LOCK_DIR="${CERALIVE_BUILD_LOCK_DIR:-${STAGING_ROOT}/.locks}"
BUILD_LOCK_TIMEOUT="${CERALIVE_BUILD_LOCK_TIMEOUT:-3600}"
BUILD_LOCK_FD=""

# ---------------------------------------------------------------------------
# Configuration (env-overridable; never hardcode product constants in logic).
# ---------------------------------------------------------------------------
# Full device builds install the heavy boot BSP (kernel/DTB/U-Boot/firmware).
# Set INSTALL_BOOT_BSP=0 to reach config+package PARITY without the emulated
# kernel install (the boot BSP is hardware-validated in task 17). This is a
# build-scope flag, NOT error swallowing.
INSTALL_BOOT_BSP="${INSTALL_BOOT_BSP:-1}"
# shellcheck source=lib/rauc-pki-contract.sh
source "${RAUC_PKI_CONTRACT_SH}"
# shellcheck source=lib/rootfs-measurement.sh
source "${HERE}/rootfs-measurement.sh"
CERALIVE_BUILD_MODE="${CERALIVE_BUILD_MODE:-development}"
export CERALIVE_BUILD_MODE
CHANNEL="${CHANNEL:-stable}"
VARIANT="${VARIANT:-standard}"
# Target userspace suite + its os-release VERSION_ID, from the ONE mapping in
# manifests/target-release.env. An already-set RELEASE still wins (the file is a
# default-assignment fragment), and the derived APT_SUITE* values re-expand from
# whatever RELEASE ends up being, so an operator override cannot leave the
# bootstrap suite and the device's apt suites disagreeing.
target_release_load
# ARMBIAN_SUITE is a SEPARATE knob and must stay one: it names the archive the
# kernel/DTB/U-Boot/firmware .debs are fetched from (BSP-deb provenance), which
# Armbian versions on its own schedule. Deriving it from RELEASE would repoint the
# boot stack at a suite that may not carry the RK35xx vendor BSP at all.
ARMBIAN_APT_URL="${ARMBIAN_APT_URL:-https://apt.armbian.com}"
ARMBIAN_SUITE="${ARMBIAN_SUITE:-bookworm}"  # suite-literal-ok: Armbian BSP-deb provenance, NOT the userspace suite — see the comment above and manifests/target-release.env
# ---------------------------------------------------------------------------
# Builder selection (task 9). The CANONICAL build runs mkosi inside a pinned
# Debian trixie container baked from ci/Dockerfile; native host mkosi is
# opt-in only (--native / MKOSI_NATIVE=1). Rationale: mkosi 26 (the
# .mkosi-version pin) needs Python >= 3.12, which a non-Debian host lacks
# apt/keyring for and which an older target rootfs release could not provide —
# one pinned trixie builder gives a reproducible toolchain on any host,
# independently of whatever suite manifests/target-release.env selects.
MKOSI_NATIVE="${MKOSI_NATIVE:-}"
# mkosi pin — single source of truth is .mkosi-version (= 26).
MKOSI_VERSION_PIN="$(tr -d '[:space:]' <"${PIPELINE_DIR}/.mkosi-version" 2>/dev/null || true)"
MKOSI_VERSION_PIN="${MKOSI_VERSION_PIN:-26}"
# Python floor mkosi 26 requires. Trixie ships python3 3.13.x (no python3.12
# package exists there); 3.13 satisfies the >= 3.12 floor.
MKOSI_PYTHON_FLOOR="3.12"
# Dockerfile that bakes the canonical builder (mkosi ${MKOSI_VERSION_PIN} + deps).
MKOSI_BUILDER_DOCKERFILE="${PIPELINE_DIR}/ci/Dockerfile"
# Builder image. An operator MAY pin their own (registry/local) via
# MKOSI_BUILDER_IMAGE — we then honour it verbatim and never auto-build. Unset →
# use, and auto-build when absent, the canonical baked tag.
if [[ -n "${MKOSI_BUILDER_IMAGE:-}" ]]; then
  MKOSI_BUILDER_IMAGE_OVERRIDDEN=1
else
  MKOSI_BUILDER_IMAGE_OVERRIDDEN=0
fi
# The auto-built tag is CONTENT-ADDRESSED over the Dockerfile and Python lock.
# With a constant tag, ensure_builder_image's "already present" short-circuit is
# permanent: every host that built the image once keeps using it for good, so an
# edit to ci/Dockerfile silently never takes effect anywhere. That is not
# hypothetical — it is how the mkosi policy-rc.d patch in that file could have
# been committed, tested green in CI on a cold runner, and changed nothing on the
# machine that actually cuts the artifacts.
if (( MKOSI_BUILDER_IMAGE_OVERRIDDEN == 0 )); then
  builder_inputs="$(cd "$(dirname "${MKOSI_BUILDER_DOCKERFILE}")" &&
    sha256sum Dockerfile mkosi-build-requirements.txt)" || die "cannot hash the canonical mkosi builder inputs"
  MKOSI_BUILDER_IMAGE="ceralive-mkosi-builder:${MKOSI_VERSION_PIN}-$(sha256sum <<<"${builder_inputs}" | cut -c1-12)"
fi

# ---------------------------------------------------------------------------
# STAGE MODULES (lib/stages/) — one module per [N/9] step; this file sequences
# them. EXPLICIT and ORDERED, never a glob (the customize/postinst-lib.sh rule):
# a module lost or never wired up must fail HERE, not halfway through a build as
# `command not found`. The order is PIPELINE order, so a static test that reads
# the orchestrator by TEXT can concatenate entry + modules and still assert
# stage ordering.
# ---------------------------------------------------------------------------
STAGE_DIR="${HERE}/stages"
# shellcheck source=stages/resolve.sh
source "${STAGE_DIR}/resolve.sh"
# shellcheck source=stages/fetch.sh
source "${STAGE_DIR}/fetch.sh"
# shellcheck source=stages/kernel-build.sh
source "${STAGE_DIR}/kernel-build.sh"
# shellcheck source=kernel/only.sh
source "${HERE}/kernel/only.sh"
# shellcheck source=stages/rauc-build.sh
source "${STAGE_DIR}/rauc-build.sh"
# shellcheck source=stages/partition.sh
source "${STAGE_DIR}/partition.sh"
# shellcheck source=stages/bsp-gate.sh
source "${STAGE_DIR}/bsp-gate.sh"
# shellcheck source=stages/mkosi.sh
source "${STAGE_DIR}/mkosi.sh"
# shellcheck source=stages/tar-emit.sh
source "${STAGE_DIR}/tar-emit.sh"
# shellcheck source=stages/boot-verify.sh
source "${STAGE_DIR}/boot-verify.sh"
# shellcheck source=stages/size-gate.sh
source "${STAGE_DIR}/size-gate.sh"
# shellcheck source=stages/firmware-closure-gate.sh
source "${STAGE_DIR}/firmware-closure-gate.sh"
# shellcheck source=stages/packages-lock.sh
source "${STAGE_DIR}/packages-lock.sh"
# shellcheck source=stages/parity.sh
source "${STAGE_DIR}/parity.sh"
# shellcheck source=stages/assemble.sh
source "${STAGE_DIR}/assemble.sh"

usage() {
  cat >&2 <<EOF
Usage: orchestrate.sh --board <board> --manifest <file> [options]

Builds the CeraLive v2 image for <board> from its manifest.

Options:
  --native           build with HOST mkosi instead of the default container
                     (same as MKOSI_NATIVE=1)
  --variant <name>   name a family variant overlay explicitly (default:
                     'default', the family's own default_variant — on rk3588 the
                     production mainline 'edge' track). Never inferred.
  --rootfs-measurement  production ceralive8 content measurement using sealed
                     inputs and approved public device root; no bundle signing

Env:
  INSTALL_BOOT_BSP   1 (default) full device build incl. kernel/DTB/U-Boot/firmware
                     0           config+package parity only (boot BSP via task 17)
  MKOSI_NATIVE       1 = native host mkosi; unset/0 (default) = container builder
  MKOSI_BUILDER_IMAGE  pin a custom builder image (default: auto-built from
                       ci/Dockerfile, tag ceralive-mkosi-builder:${MKOSI_VERSION_PIN})
  CHANNEL VARIANT RELEASE ARMBIAN_APT_URL ARMBIAN_SUITE
  APT_CLIENT_CRT_B64 APT_CLIENT_KEY_B64 APT_GPG_PUBLIC_B64   (CI secrets, mTLS+GPG)
  PASETO_PUBLIC_KEY_B64                                      (CI: device-token Ed25519 PUBLIC key)
  CERALIVE_BUILD_LOCK_TIMEOUT seconds to wait for another build of the same board
EOF
}

acquire_board_lock() {
  local board="$1" lock_file
  [[ "${BUILD_LOCK_TIMEOUT}" =~ ^[0-9]+$ ]] \
    || die "CERALIVE_BUILD_LOCK_TIMEOUT must be a non-negative integer"
  mkdir -p "${BUILD_LOCK_DIR}"
  lock_file="${BUILD_LOCK_DIR}/${board}.lock"
  exec {BUILD_LOCK_FD}>"${lock_file}"
  if ! flock -w "${BUILD_LOCK_TIMEOUT}" "${BUILD_LOCK_FD}"; then
    die "build already active for board '${board}' (lock: ${lock_file})"
  fi
  log_info "build lock acquired for board '${board}'"
}

main() {
  local board="" manifest="" variant="${CERALIVE_KERNEL_VARIANT:-default}"
  local kernel_only=0 release=0 rootfs_measurement=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --board)     board="${2:-}"; shift 2 ;;
      --manifest)  manifest="${2:-}"; shift 2 ;;
      --native)    MKOSI_NATIVE=1; shift ;;
      --kernel-only) kernel_only=1; shift ;;
      --release) release=1; shift ;;
      --rootfs-measurement) rootfs_measurement=1; shift ;;
      --variant)   variant="${2:-}"; shift 2 ;;
      --variant=*) variant="${1#--variant=}"; shift ;;
      -h|--help)   usage; exit 0 ;;
      *) usage; die "unknown argument: $1" ;;
    esac
  done
  [[ -n "${variant}" ]] || die "--variant requires a name (use 'default' for the family's own default track)"

  [[ -n "${board}" ]]    || { usage; die "--board is required"; }
  [[ -n "${manifest}" ]] || { usage; die "--manifest is required"; }
  require_cmd python3
  require_cmd ar
  require_cmd tar
  require_cmd flock
  if (( rootfs_measurement )); then
    (( kernel_only == 0 && release == 0 )) || die "--rootfs-measurement is a separate single-board purpose"
    rootfs_measurement_preflight
  else
    [[ "${CERALIVE_BUILD_PURPOSE:-full}" == full ]] || die "select measurement explicitly with --rootfs-measurement"
    if [[ -n "${CERALIVE_SEALED_INPUTS:-}" ]]; then
      python3 "${HERE}/sealed-inputs.py" refuse-measurement-candidate \
        || die "sealed measurement candidate is not permitted outside --rootfs-measurement"
    fi
  fi
  if (( kernel_only == 0 )); then
    if (( rootfs_measurement == 0 )) && [[ "${DRY_RUN:-0}" != "1" ]]; then
      rauc_pki_resolve "${CERALIVE_BUILD_MODE}" "${CERALIVE_RAUC_PKI_DIR:-}" "${RAUC_KEYRING_FILE:-}"
    fi
    export CERALIVE_RAUC_PKI_DIR RAUC_KEYRING_FILE RAUC_ROOT_SHA256
    acquire_board_lock "${board}"
    prune_local_conf_install_traps
    prune_local_conf_preflight
  fi

  log_info "=== CeraLive v2 build: board='${board}' ==="
  log_info "manifest=${manifest} install_boot_bsp=${INSTALL_BOOT_BSP} channel=${CHANNEL} variant=${VARIANT} kernel_variant=${variant}"
  local apt_proxy
  apt_proxy="$(apt_proxy_url)"
  if [[ -n "${apt_proxy}" ]]; then
    export CERALIVE_APT_PROXY="${apt_proxy}"
    log_info "apt cache: ${apt_proxy} (HTTP fetches; first-party mTLS stays direct)"
  else
    log_info "apt cache: unavailable or disabled — using direct APT"
  fi

  # Cross-stage state. Declared in THIS frame so every stage_* module assigns
  # into one place — the stages are called from here, so bash's dynamic scoping
  # hands them these names exactly as the inline bodies had them.
  local kernel_from_source=0 family_manifest="" mkosi_arch="" rauc_build_dir_host=""
  local kernel_origin=ceralive-kernel
  local ts="" rootfs_tree="" build_version=""
  local out_dir="" artifact=""

  stage_resolve
  if (( rootfs_measurement )); then rootfs_measurement_resolved; fi
  if (( release )); then
    "${CHECK_RELEASE_VARIANT_SH}" --variant "${KERNEL_VARIANT:-${variant}}"
  fi
  if (( kernel_only )); then
    acquire_board_lock "kernel-only-${FAMILY}"
    stage_kernel_only
    return 0
  fi
  if (( release )); then
    export CERALIVE_REQUIRE_KERNEL_APT=1
  fi

  # Staging key = the board MANIFEST STEM: unique by construction, and the same
  # key acquire_board_lock() serialises on. The app subimage rebuilds this exact
  # path from inside its chroot (--extra-tree does not reach a subimage), so the
  # key is forwarded as CERALIVE_BOARD via env_names AND mkosi.conf
  # PassEnvironment=. NOT ${BOARD_ID} — that Armbian BOARD= value equals the stem
  # only on rock-5b-plus, and the app layer keying off it installed ZERO
  # first-party .debs on orange-pi-5-plus. Unrelated to cache/${BOARD_ID} below.
  local staging="${STAGING_ROOT}/${board}"
  export CERALIVE_BOARD="${board}"
  local bsp_dir="${staging}/bsp" firstparty_dir="${staging}/firstparty"
  local kernel_build_dir="${staging}/kernel-build"
  local rauc_build_dir="${staging}/rauc-build"

  stage_fetch
  stage_kernel_build
  stage_rauc_build
  # DRY_RUN stages no archives. Exit after both fetch and source-kernel plans
  # have been emitted, before the package partition/BSP gates inspect the
  # intentionally empty staging tree.
  stage_dry_run_plan
  stage_partition
  stage_bsp_gate
  stage_mkosi
  stage_tar_emit
  stage_boot_verify
  stage_size_gate
  stage_firmware_closure_gate
  stage_packages_lock
  stage_parity
  stage_assemble
  if (( rootfs_measurement )); then
    rootfs_measurement_complete
    return 0
  fi

  log_info "[9/9] done"
  log_success "=== build complete: board='${board}' → ${artifact} ==="
}

# ---------------------------------------------------------------------------
# run_mkosi_build <mkosi_arch> <bsp_dir> <firstparty_dir>
#
# Runs `mkosi build` for the full layer chain. CANONICAL path is the pinned trixie
# builder container (mkosi ${MKOSI_VERSION_PIN}); --native/MKOSI_NATIVE=1 opts into
# host mkosi instead. The mode is chosen by select_build_mode(). qemu-user F-flag
# (kernel-global) handles arm64. All board/secret values flow via the environment
# → mkosi Environment= → scripts.
# ---------------------------------------------------------------------------
run_mkosi_build() {
  local mkosi_arch="$1" bsp_dir="$2" firstparty_dir="$3"
  mkdir -p "${MKOSI_DIR}/lib/fetch"
  cp "${HERE}/fetch-debs-auth.sh" "${MKOSI_DIR}/lib/fetch-debs-auth.sh"
  cp "${HERE}/fetch/index.sh" "${MKOSI_DIR}/lib/fetch/index.sh"
  cp "${HERE}/firmware_closure_paths.py" "${MKOSI_DIR}/lib/firmware_closure_paths.py"

  # Per-board, per-privilege-domain mkosi cache leaf (paths.sh::
  # ceralive_mkosi_cache_domain), computed HERE — before env_names — so it can be
  # forwarded as CERALIVE_MKOSI_CACHE_DIR. Relative to MKOSI_DIR, which is exactly
  # $SRCDIR/$CHROOT_SRCDIR inside every subimage script, so a postinst/finalize
  # hook can resolve it as "${SRCDIR}/${CERALIVE_MKOSI_CACHE_DIR}" with no
  # knowledge of mkosi's own cache_key format. See the --cache-directory use
  # below and mkosi/runtime/packages-lock-capture.sh for why this exists: mkosi
  # >= 25 syncs apt's verified InRelease/Packages ONCE into
  # "<cache-directory>/<cache_key>.metadata.cache/lib/apt/lists/" and bind-mounts
  # that into a package-manager-aware sandbox only for the duration of an actual
  # apt/dpkg operation — it is NEVER copied into the built rootfs itself, so
  # /var/lib/apt/lists stays permanently empty inside every subimage regardless
  # of CleanPackageMetadata=. That metadata-cache directory is the one place the
  # real, gpgv-verified index still lives on disk after the sync, and it is a
  # plain subdirectory of $SRCDIR (mkosi/cache/…), reachable from every
  # postinst/finalize hook — chrooted or not — because mkosi re-binds /work
  # (and therefore $CHROOT_SRCDIR) even after a mkosi-chroot re-root into
  # /buildroot.
  local cache_domain
  cache_domain="$(ceralive_mkosi_cache_domain)"
  local cache_dir="cache/${BOARD_ID}/${cache_domain}"

  # The board/product/secret values mkosi must forward into the post-install
  # scripts. Passed as `--environment NAME` CLI flags (bare name = inherit from
  # the invoking environment) so the same set works on host mkosi 26 and the
  # trixie-builder mkosi 25.3 (which disagree on the [Content]/[Build] section).
  local env_names=(
    ARCH RELEASE CHANNEL VARIANT BOARD_ID FAMILY SERIAL_CONSOLE DTB_NAME
    OS_VERSION_ID APT_SUITE APT_SUITE_UPDATES APT_SUITE_SECURITY
    CERALIVE_BUILD_APT_PROXY CERALIVE_SEALED_APT
    CERALIVE_SEALED_MEDIAMTX_SHA256
    INSTALL_BOOT_BSP ARMBIAN_APT_URL ARMBIAN_SUITE
    KERNEL_PACKAGES DTB_PACKAGES UBOOT_PACKAGES FIRMWARE_PACKAGES
    FIRMWARE_SWEEP_PREFIXES FIRMWARE_SWEEP_FILES FIRMWARE_PRESERVED_ROOTS
    KERNEL_VARIANT KERNEL_SOURCE_DTB_DEB_DIR KERNEL_SOURCE_DTB_BOOT_DIR
    KERNEL_SOURCE_KERNEL_RELEASE
    HW_ACCEL_GSTREAMER_PLUGINS GSTREAMER_RUNTIME_PACKAGES
    SHARED_PACKAGES SINGLE_SLOT_FALLBACK
    APT_CLIENT_CRT_B64 APT_CLIENT_KEY_B64 APT_GPG_PUBLIC_B64
    RAUC_ROOT_CA_B64 ADDON_KEYRING_B64 PASETO_PUBLIC_KEY_B64 COMPATIBLE_STRING
    CERALIVE_INTERFACES_eth0 CERALIVE_INTERFACES_eth1 CERALIVE_INTERFACES_wlan0
    CERALIVE_MODEM_PORTS_STATUS CERALIVE_MODEM_PORTS_SLOTS CERALIVE_BOARD_QUIRKS
    CERALIVE_DEBUG_IMAGE CERALIVE_DEBUG_PASSWORD_HASH CERALIVE_IMAGE_BUILD_COMMIT
    CERALIVE_OS_RELEASE_VERSION
    CERALIVE_BENCH_LABELS CERALIVE_BOARD CERALIVE_MKOSI_CACHE_DIR
    CERALIVE_DTB_KEEP_OVERLAYS
    CERALIVE_PRUNE_PATHS_B64 CERALIVE_FIRST_PARTY_NAMES_B64
    SOURCE_DATE_EPOCH
  )
  # Export each (default empty for the secrets) so both `--environment NAME`
  # inheritance and docker `-e NAME` passthrough resolve. DTB_NAME feeds the
  # platform bootloader integration (mkosi.finalize → install-boot.sh): the U-Boot
  # boot.scr / recovery.scr fdtfile and the board env come from the manifest, never
  # hardcoded.
  export ARCH RELEASE CHANNEL VARIANT BOARD_ID FAMILY SERIAL_CONSOLE DTB_NAME
  export INSTALL_BOOT_BSP ARMBIAN_APT_URL ARMBIAN_SUITE
  export KERNEL_PACKAGES DTB_PACKAGES UBOOT_PACKAGES FIRMWARE_PACKAGES
  export FIRMWARE_SWEEP_PREFIXES FIRMWARE_SWEEP_FILES FIRMWARE_PRESERVED_ROOTS
  # Kernel-from-source DTB install mapping. EMPTY on a prebuilt-BSP resolve — a
  # family or variant declaring no `kernel_source:` block — which is what makes
  # the platform layer's copy step a strict no-op there: a source-built kernel
  # ships its DTBs inside the linux-image deb, while an Armbian linux-dtb-*
  # package already puts them where the boot script looks.
  export KERNEL_VARIANT="${KERNEL_VARIANT:-}"
  export KERNEL_SOURCE_DTB_DEB_DIR="${KERNEL_SOURCE_DTB_DEB_DIR:-}"
  export KERNEL_SOURCE_DTB_BOOT_DIR="${KERNEL_SOURCE_DTB_BOOT_DIR:-}"
  # Also the platform layer's /boot artifact gate: an Armbian linux-image-*
  # postinst creates /boot/Image and pulls initramfs-tools in; `make bindeb-pkg`
  # does neither, so the release is what tells the platform layer to do it itself.
  export KERNEL_SOURCE_KERNEL_RELEASE="${KERNEL_SOURCE_KERNEL_RELEASE:-}"
  export HW_ACCEL_GSTREAMER_PLUGINS="${HW_ACCEL_GSTREAMER_PLUGINS:-}"
  export GSTREAMER_RUNTIME_PACKAGES="${GSTREAMER_RUNTIME_PACKAGES:-}"
  export SHARED_PACKAGES="${SHARED_PACKAGES:-}"
  export CERALIVE_IMAGE_BUILD_COMMIT
  export CERALIVE_OS_RELEASE_VERSION="${CERALIVE_OS_RELEASE_VERSION:-}"

  # Todo 29 (update-system-overhaul): the SINGLE prune-paths and first-party
  # origin-name manifests, forwarded base64 (same idiom as APT_GPG_PUBLIC_B64
  # below) so the runtime chroot postinst — which cannot read a path above
  # $SRCDIR — can materialize /usr/lib/ceralive/prune-paths.list and the
  # per-name apt-preferences stanzas without repo access. Empty (not absent) on
  # a standalone `mkosi build` that bypasses this orchestrator: both writers
  # degrade gracefully — see setup_ceralive_repository()/install_apt_preferences().
  export CERALIVE_PRUNE_PATHS_B64
  CERALIVE_PRUNE_PATHS_B64="$(base64 -w0 <"${PIPELINE_DIR}/manifests/prune-paths.list")"
  export CERALIVE_FIRST_PARTY_NAMES_B64
  CERALIVE_FIRST_PARTY_NAMES_B64="$(base64 -w0 <"${PIPELINE_DIR}/manifests/first-party-apt-names.txt")"
  # Stage 4 disk-assembly flag (manifest single_slot_fallback) consumed by
  # lib/assemble-disk.sh; default false (A/B). See mkosi/repart/README.md.
  export SINGLE_SLOT_FALLBACK="${SINGLE_SLOT_FALLBACK:-false}"
  # Opt-in bench PARTLABEL overlay (main() normalizes it). The runtime chroot
  # writes the /data fstab entry and the fallback RAUC slot devices, so it has to
  # reach the SUBIMAGES too — hence the matching mkosi.conf PassEnvironment= entry.
  export CERALIVE_BENCH_LABELS="${CERALIVE_BENCH_LABELS:-0}"
  # See the cache_dir computation at the top of this function for why this exists.
  export CERALIVE_MKOSI_CACHE_DIR="${cache_dir}"
  # Device-tree files the installed-rootfs DTB prune must KEEP beside the board's
  # own ${fdtfile}, space-separated and relative to each pruned directory. Empty
  # on both shipped boards: boot.scr.cmd and recovery.scr.cmd load ${fdtfile} and
  # nothing else, so the CeraLive boot path applies no overlay at all.
  export CERALIVE_DTB_KEEP_OVERLAYS="${CERALIVE_DTB_KEEP_OVERLAYS:-}"
  export APT_CLIENT_CRT_B64="${APT_CLIENT_CRT_B64:-}"
  export APT_CLIENT_KEY_B64="${APT_CLIENT_KEY_B64:-}"
  export APT_GPG_PUBLIC_B64="${APT_GPG_PUBLIC_B64:-}"
  CERALIVE_SEALED_APT=0
  if [[ -n "${CERALIVE_SEALED_INPUTS:-}" ]]; then
    CERALIVE_SEALED_APT=1
    CERALIVE_BUILD_APT_PROXY="http://127.0.0.1:3142"
  elif [[ "${MKOSI_NATIVE:-0}" == 1 ]]; then
    CERALIVE_BUILD_APT_PROXY="$(apt_proxy_url)"
  else
    CERALIVE_BUILD_APT_PROXY="$(apt_proxy_container_url)"
  fi
  export CERALIVE_BUILD_APT_PROXY CERALIVE_SEALED_APT
  export CERALIVE_SEALED_MEDIAMTX_SHA256="${CERALIVE_SEALED_MEDIAMTX_SHA256:-}"

  # RAUC device keyring (task 26): the IMMUTABLE root CA baked in at first flash,
  # committed (PUBLIC) at mkosi/runtime/rauc/ceralive-keyring.pem. Forwarded base64
  # (like the apt GPG key) so the self-contained runtime postinst can write it
  # without repo access.
  RAUC_ROOT_CA_B64="$(base64 -w0 <"${RAUC_KEYRING_FILE}")"
  export RAUC_ROOT_CA_B64

  # Add-on signing keyring (task 24): the PUBLIC add-on keyring baked at
  # /usr/share/ceralive/addon-keyring.gpg so the device can verify optional add-on
  # sysext payloads (.raw + detached .sig). SEPARATE trust domain from the RAUC
  # root CA above — committed (PUBLIC) dev copy at mkosi/runtime/addon-keyring/
  # addon-keyring.gpg. Forwarded base64 (like RAUC_ROOT_CA_B64) so the runtime
  # postinst can write it without repo access. CI injects the real public key.
  local addon_keyring="${MKOSI_DIR}/runtime/addon-keyring/addon-keyring.gpg"
  if [[ -z "${ADDON_KEYRING_B64:-}" && -s "${addon_keyring}" ]]; then
    ADDON_KEYRING_B64="$(base64 -w0 <"${addon_keyring}")"
  fi
  export ADDON_KEYRING_B64="${ADDON_KEYRING_B64:-}"

  # PASETO device-token verification key (ADR-0006 D2): the PUBLIC Ed25519 key the
  # CeraUI backend uses to verify device-control / relay-config tokens. Baked into
  # the ceralive.service runtime env as PASETO_PUBLIC_KEY (its PRESENCE gates real
  # verification; absent → CeraUI runs the MVP opaque-token path). Forwarded base64
  # (like the apt GPG key / add-on keyring) so the self-contained runtime postinst
  # can write it without repo access. The decoded payload is the raw-32-byte Ed25519
  # PUBLIC key in standard base64 (cert-work/paseto/gen-keys.sh → paseto.public.raw.b64).
  # PUBLIC ONLY — there is no committed default and NEVER any k4.secret; CI injects it.
  export PASETO_PUBLIC_KEY_B64="${PASETO_PUBLIC_KEY_B64:-}"

  # RAUC `compatible` — the single source of truth (T12), BOARD-specific not
  # family-wide. A family default (ceralive-rk3588) lets an Orange Pi 5+ bundle
  # install on a Rock 5B+; deriving from board_id and having install-boot.sh +
  # build-bundle.sh read THIS env (no own default) keeps device + bundle in lockstep.
  export COMPATIBLE_STRING="${COMPATIBLE_STRING:-ceralive-${BOARD_ID}}"

  # Deterministic interface naming (postinst-lib.sh::install_interface_naming).
  # The manifest interfaces: block flattens to INTERFACES_ETH0/ETH1/WLAN0; forward
  # each as CERALIVE_INTERFACES_<role> so the runtime postinst emits per-role
  # systemd .link Path= rules. Empty/FIXME values are skipped on-device.
  export CERALIVE_INTERFACES_eth0="${INTERFACES_ETH0:-}"
  export CERALIVE_INTERFACES_eth1="${INTERFACES_ETH1:-}"
  export CERALIVE_INTERFACES_wlan0="${INTERFACES_WLAN0:-}"

  # Fail-closed modem slot-UID naming (udev.sh::generate_modem_slot_uid_rules).
  # The manifest modem_ports: block flattens to MODEM_PORTS_STATUS + one
  # MODEM_PORTS_SLOTS_<NAME> per slot; forward the status and collapse the slot
  # leaves into a single space-separated `name=ID_PATH` list the generator parses.
  # status=unverified (the shipped default) carries no slots -> the generator
  # emits NO slot-uid rules on-device.
  export CERALIVE_MODEM_PORTS_STATUS="${MODEM_PORTS_STATUS:-unverified}"
  local _modem_slots="" _slot_var _slot_name
  for _slot_var in $(compgen -v MODEM_PORTS_SLOTS_ 2>/dev/null || true); do
    _slot_name="${_slot_var#MODEM_PORTS_SLOTS_}"
    [[ -n "${!_slot_var:-}" ]] || continue
    _modem_slots+="${_slot_name,,}=${!_slot_var} "
  done
  export CERALIVE_MODEM_PORTS_SLOTS="${_modem_slots% }"

  # --- CERALIVE_BOARD_QUIRKS (board hardware-quirk dispatch) -----------------
  # Consumed by postinst.d/hardware.sh::apply_board_quirks in the runtime chroot.
  # The manifest `quirks:` block flattens to one QUIRKS_<NAME> param per declared
  # quirk (resolve.py::flatten), so collapse those leaves into a single
  # space-separated `name=value` list — the SAME wire shape as
  # CERALIVE_MODEM_PORTS_SLOTS above, and adopted for the same reason: a subimage
  # chroot cannot see a board manifest at all, so a board-GATED rule either
  # arrives as an env value or it never ships. That is not hypothetical — the M.2
  # SIM quirk's udev rows had a correct producer (customize/quirks.sh) with no
  # ./build path to run it, so they reached no image for the life of the feature.
  # A board with no `quirks:` block resolves no QUIRKS_* params at all, so the
  # value is EMPTY and the runtime writer emits nothing.
  local _quirks="" _quirk_var _quirk_name _quirk_val
  for _quirk_var in $(compgen -v QUIRKS_ 2>/dev/null || true); do
    _quirk_name="${_quirk_var#QUIRKS_}"
    _quirk_val="${!_quirk_var:-}"
    # The wire form is whitespace-separated, so a whitespace-bearing value would
    # be re-split into two bogus tokens in the chroot. Skip it LOUDLY rather than
    # forward something the consumer would silently mis-parse.
    if [[ "${_quirk_val}" =~ [[:space:]] ]]; then
      log_warn "quirks: dropping '${_quirk_name,,}' — its value contains whitespace, which the CERALIVE_BOARD_QUIRKS wire form cannot carry"
      continue
    fi
    _quirks+="${_quirk_name,,}=${_quirk_val} "
  done
  export CERALIVE_BOARD_QUIRKS="${_quirks% }"

  # Already normalized + validated by main()'s resolve_debug_image_flag, which has
  # to run before the runtime package set is resolved. Re-run here so the contract
  # holds no matter which call site changes first — it is idempotent.
  resolve_debug_image_flag

  local env_cli=() n
  for n in "${env_names[@]}"; do env_cli+=(--environment "${n}"); done

  # The target suite is plumbed on the CLI, not left to mkosi.conf's mirrored
  # literal: mkosi expands ${VAR} only in PATH-typed settings, so a
  # `Release=${RELEASE}` there would be taken verbatim. Same shape as
  # --cache-directory below — the CLI value is authoritative, the config literal
  # only keeps a bare `mkosi build` honest and is lockstep-checked by
  # ci/check-suite-literals.sh.
  #
  # Per-board cache isolation (T11): scope the incremental apt cache to this
  # board so concurrent multi-board builds never share one cache dir (the race
  # T12 parallelises on). This CLI flag is the authoritative plumb; it overrides
  # the env-expanded default in mkosi/mkosi.conf and they resolve to the same
  # path. Relative to the mkosi config dir (MKOSI_DIR / /work/mkosi in-container).
  #
  # The second axis is the PRIVILEGE DOMAIN (paths.sh::ceralive_mkosi_cache_domain):
  # a containerized and a --native build own their caches as different uids, and
  # mkosi discards a cache it does not own, so sharing one leaf made every
  # alternation a cold base layer. (cache_domain/cache_dir are computed once, at
  # the top of this function, so CERALIVE_MKOSI_CACHE_DIR can reuse them too.)

  local mkosi_args=(
    --architecture="${mkosi_arch}"
    --release="${RELEASE}"
    --with-network=yes
    "${env_cli[@]}"
    --cache-directory="${cache_dir}"
    --package-directory "${bsp_dir}"
    --extra-tree "${firstparty_dir}:/opt/ceralive-staging"
    --force
    build
  )

  # Native vs containerized invocation lives in stages/mkosi.sh; it reads
  # mkosi_args / env_names / cache_dir out of THIS frame.
  mkosi_invoke
}

main "$@"
