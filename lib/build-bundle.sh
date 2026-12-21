#!/usr/bin/env bash
# Build a signed verity/adaptive RAUC OS bundle from a full-size ext4 slot image.
# The root signing key never enters the builder; the leaf and chain sign the bundle.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${HERE}/common.sh"
# shellcheck source=lib/disk/slot-image.sh
source "${HERE}/disk/slot-image.sh"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
IMAGES_DIR="${PIPELINE_DIR}/images"
SOURCE_DATE_EPOCH="$(resolve_source_date_epoch "${PIPELINE_DIR}")"
export SOURCE_DATE_EPOCH

[[ -n "${CERALIVE_RAUC_PKI_DIR:-}" ]] \
  || die "CERALIVE_RAUC_PKI_DIR is required (resolve it with rauc-pki-contract.sh)"
RAUC_PKI_DIR="${CERALIVE_RAUC_PKI_DIR}"
RAUC_ROOT_CA="${RAUC_PKI_DIR}/root-ca.pem"
RAUC_CHAIN="${RAUC_PKI_DIR}/chain.pem"
RAUC_LEAF_CERT="${RAUC_PKI_DIR}/leaf-signing.pem"
RAUC_LEAF_KEY="${RAUC_PKI_DIR}/leaf-signing.key"
RAUC_ROOT_KEY="${RAUC_PKI_DIR}/root-ca.key"
RAUC_VERIFY_OPTS=(-C keyring:check-purpose=codesign)

usage() {
  printf 'Usage: build-bundle.sh <board> <rootfs-tree>\n' >&2
}

assert_pki() {
  local f
  for f in "${RAUC_ROOT_CA}" "${RAUC_CHAIN}" "${RAUC_LEAF_CERT}" "${RAUC_LEAF_KEY}"; do
    [[ -s "${f}" ]] || die "RAUC PKI file missing or empty: ${f}"
  done
}

assert_no_root_signing() {
  local rendered="$*"
  [[ "${rendered}" != *"$(basename "${RAUC_ROOT_KEY}")"* ]] \
    || die "REFUSING to sign: root-ca.key must stay offline"
  [[ "${rendered}" == *leaf-signing.key* ]] \
    || die "signing invocation does not use leaf-signing.key"
}

write_manifest() {
  local path="$1" compatible="$2" version="$3"
  cat >"${path}" <<EOF
[update]
compatible=${compatible}
version=${version}

[bundle]
format=verity

[image.rootfs]
filename=rootfs.ext4
adaptive=block-hash-index
EOF
}

# debugfs can exit zero on a failed lookup. Keep absence distinct from an
# unreadable path and take type/mode only from the inode header, not file data.
rk_payload_inode() {
  local slot="$1" path="$2" stat absent
  local header='^Inode:[[:blank:]]+[0-9]+[[:blank:]]+Type:[[:blank:]]+([[:alpha:]]+)[[:blank:]]+Mode:[[:blank:]]+([0-7]{4})[[:blank:]]'
  stat="$(LC_ALL=C debugfs -R "stat ${path}" "${slot}" 2>&1)" || return 1
  [[ "${stat}" != debugfs\ *$'\n'* ]] || stat="${stat#*$'\n'}"
  absent="${stat#"${path}: File not found by ext2_lookup"}"
  if [[ "${absent}" != "${stat}" && "${absent}" =~ ^[[:blank:]]*$ ]]; then return 2; fi
  [[ "${stat}" =~ ${header} ]] || return 1
  printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

rk_payload_require_file() {
  local slot="$1" path="$2" executable="$3" inode mode
  inode="$(rk_payload_inode "${slot}" "${path}")" && [[ "${inode}" == 'regular '* ]] ||
    { printf 'RK3588 bundle rootfs lacks the current v3 %s: missing or not a regular file: %s\n' "${path#/}" "${path}" >&2; return 1; }
  mode="${inode#* }"
  (( (8#${mode} & 0444) != 0 )) ||
    { printf 'RK3588 bundle file is not readable: %s\n' "${path}" >&2; return 1; }
  if [[ "${executable}" == exec ]] && (( (8#${mode} & 0111) == 0 )); then
    printf 'RK3588 bundle entry point is not executable: %s\n' "${path}" >&2
    return 1
  fi
}

# Do not sign a v3 claim about a stale or mixed ext4 payload. Inspect the actual
# slot (including any injected selector), not the input tree. Direct builds
# such as the rollback probe may omit the selector and leave the live v3 one in place.
verify_rk_boot_payload() (
  local slot="$1" boot="$2" tmp path src entry executable inode rc payload=/usr/lib/ceralive/boot
  local label_a label_b role
  local -a known_labels=()
  require_cmd debugfs
  tmp="$(mktemp -d)" || return 1
  trap 'rm -rf -- "${tmp}"' EXIT
  for entry in \
    '/usr/bin/ceralive-boot-state:ceralive-boot-state.sh:exec' \
    '/usr/lib/ceralive/boot-state-core.sh:../boot-state-core.sh:read' \
    '/usr/lib/ceralive/boot-script-abi.sh:boot-script-abi.sh:read' \
    '/usr/lib/rauc/ceralive-pre-install:rauc-pre-install:exec' \
    '/usr/lib/rauc/ceralive-rauc-boot-adapter:ceralive-rauc-boot-adapter.sh:exec' \
    '/usr/lib/rauc/ceralive-post-install:../../runtime/rauc/ceralive-post-install:exec'; do
    IFS=: read -r path src executable <<<"${entry}"
    rk_payload_require_file "${slot}" "${path}" "${executable}" || return 1
    debugfs -R "cat ${path}" "${slot}" 2>/dev/null | cmp -s - "${boot}/${src}" ||
      { printf 'RK3588 bundle rootfs lacks the current v3 %s\n' "${path}" >&2; return 1; }
  done
  # Resolve the policy once for the config checks and the selector comparison.
  # The required mounts and write targets apply even without a selector.
  label_a="$(resolve_partlabel rootfs_a)"
  label_b="$(resolve_partlabel rootfs_b)"
  for path in /etc/rauc/system.conf /etc/fstab; do
    rk_payload_require_file "${slot}" "${path}" read || return 1
    debugfs -R "cat ${path}" "${slot}" 2>/dev/null >"${tmp}/${path##*/}" ||
      { printf 'Cannot read %s from RK3588 bundle rootfs\n' "${path}" >&2; return 1; }
  done
  # The runtime PARTLABEL guard reads the canonical rootfs section/device
  # lines verbatim, even though RAUC accepts more flexible INI syntax.
  awk -v a="${label_a}" -v b="${label_b}" \
    -v single="${SINGLE_SLOT_FALLBACK:-false}" '
      BEGIN {
        handler["[system]:bootloader"] = "custom"
        handler["[handlers]:pre-install"] = "/usr/lib/rauc/ceralive-pre-install"
        handler["[handlers]:bootloader-custom-backend"] = "/usr/lib/rauc/ceralive-rauc-boot-adapter"
        handler["[handlers]:post-install"] = "/usr/lib/rauc/ceralive-post-install"
        slots["[system]:data-directory"] = "/data/ceralive/rauc"
        rootfs("[slot.rootfs.0]", a, "A")
        if (single != "true") rootfs("[slot.rootfs.1]", b, "B")
        allowed["[slot.certs.0]"] = 1
        slots["[slot.certs.0]:device"] = "/data/ceralive/certs/.rauc-certs-slot"
        slots["[slot.certs.0]:type"] = "raw"
      }
      function rootfs(section, label, name) {
        allowed[section] = 1
        slots[section ":device"] = "/dev/disk/by-partlabel/" label
        slots[section ":type"] = "ext4"
        slots[section ":bootname"] = name
      }
      function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
      /^[[:space:]]*\[/ {
        section = trim($0)
        if (section ~ /^\[slot\./ && (!(section in allowed) || ++groups[section] != 1))
          wrong_slot = section
        if (section ~ /^\[slot\.rootfs\./ && $0 != section) wrong_slot = section
        next
      }
      index($0, "=") {
        split_at = index($0, "=")
        key = section ":" trim(substr($0, 1, split_at - 1))
        if (key in handler || key in slots) {
          seen[key]++
          value[key] = trim(substr($0, split_at + 1))
          if (key ~ /^\[slot\.rootfs\..*:device$/ && $0 != "device=" value[key]) wrong_slot = key
        }
      }
      END {
        for (key in handler) if (seen[key] != 1 || value[key] != handler[key]) {
          print "RK3588 bundle rootfs lacks the v3 RAUC handler bindings: " key > "/dev/stderr"
          exit 1
        }
        for (key in slots) if (seen[key] != 1 || value[key] != slots[key]) {
          print "RK3588 partition-label policy mismatch in /etc/rauc/system.conf: " key \
            " requires exactly one " slots[key] " (found " seen[key]+0 ": " value[key] ")" > "/dev/stderr"
          exit 1
        }
        if (wrong_slot != "") {
          print "RK3588 partition-label policy mismatch in /etc/rauc/system.conf: unexpected, duplicate or noncanonical " wrong_slot > "/dev/stderr"
          exit 1
        }
      }
    ' "${tmp}/system.conf" || return 1
  for role in boot data rootfs_a rootfs_b; do
    known_labels+=("$(CERALIVE_BENCH_LABELS=0 resolve_partlabel "${role}")"
                   "$(CERALIVE_BENCH_LABELS=1 resolve_partlabel "${role}")")
  done
  awk -v boot_label="$(resolve_partlabel boot)" -v data_label="$(resolve_partlabel data)" \
    -v known_labels="${known_labels[*]}" '
    BEGIN {
      label["/boot"] = boot_label; label["/data"] = data_label; type["/boot"] = "vfat"; type["/data"] = "ext4"
      n = split(known_labels, known, " ")
      for (i = 1; i <= n; i++) known_label[known[i]] = 1
    }
    function target(path, n, parts, i, depth, stack, result) {
      n = split(path, parts, "/")
      for (i = 1; i <= n; i++) {
        if (parts[i] == "" || parts[i] == ".") continue
        if (parts[i] == "..") { if (depth > 0) depth--; continue }
        stack[++depth] = parts[i]
      }
      for (i = 1; i <= depth; i++) result = result "/" stack[i]
      return result
    }
    /^[[:space:]]*#/ || NF == 0 { next }
    {
      mount = target($2)
      if (mount in label) {
        seen[mount]++
        if ($2 != mount || $1 != "PARTLABEL=" label[mount] || $3 != type[mount] ||
            $4 == "" || $4 ~ /(^|,)(ro|noauto|bind|rbind)(,|$)/) bad[mount] = 1
      } else {
        source = $1
        if (sub(/^(PARTLABEL=|\/dev\/disk\/by-partlabel\/)/, "", source)) {
          gsub(/^"|"$/, "", source)
          if (source in known_label) {
            print "RK3588 partition-label policy mismatch in /etc/fstab: unexpected target " $2 " for " $1 > "/dev/stderr"
            failed = 1
          }
        }
      }
    }
    END {
      for (mount in label) if (seen[mount] != 1 || bad[mount]) {
        print "RK3588 partition-label policy mismatch in /etc/fstab: " mount \
          " requires exactly one writable " type[mount] " mount from PARTLABEL=" label[mount] > "/dev/stderr"
        failed = 1
      }
      exit failed
    }
  ' "${tmp}/fstab" || return 1

  rc=0; inode="$(rk_payload_inode "${slot}" "${payload}")" || rc=$?
  (( rc != 2 )) || return 0
  if (( rc != 0 )) || [[ "${inode}" != 'directory '* ]]; then
    printf 'RK3588 bundle selector lookup failed or is not a directory: %s\n' "${payload}" >&2
    return 1
  fi
  local script_rc=0 sum_rc=0
  rk_payload_inode "${slot}" "${payload}/boot.scr" >/dev/null || script_rc=$?
  rk_payload_inode "${slot}" "${payload}/boot.scr.sha256" >/dev/null || sum_rc=$?
  (( script_rc != 2 || sum_rc != 2 )) || return 0
  rk_payload_require_file "${slot}" "${payload}/boot.scr" read &&
    rk_payload_require_file "${slot}" "${payload}/boot.scr.sha256" read || return 1
  debugfs -R "cat ${payload}/boot.scr" "${slot}" 2>/dev/null >"${tmp}/boot.scr" &&
    debugfs -R "cat ${payload}/boot.scr.sha256" "${slot}" 2>/dev/null >"${tmp}/boot.scr.sha256" &&
    bash "${boot}/boot-script-abi.sh" "${tmp}/boot.scr" &&
    [[ "$(awk 'NR == 1 { print $1 }' "${tmp}/boot.scr.sha256")" == \
       "$(sha256sum "${tmp}/boot.scr" | awk '{ print $1 }')" ]] ||
    { printf 'RK3588 bundle boot.scr payload is not a verified v3 selector with a matching checksum\n' >&2; return 1; }
  # The ABI verifier already checked the 64-byte header and 8-byte length table.
  bash "${boot}/install-boot.sh" selector-source "${label_a}" "${label_b}" >"${tmp}/approved.cmd" &&
    cmp -s -i 72:0 "${tmp}/boot.scr" "${tmp}/approved.cmd" ||
    { printf 'RK3588 bundle boot.scr body does not match the approved selector for this label policy\n' >&2; return 1; }
)

# Stage both directions of the RK3588 boot-generation contract in the signed
# payload. The Orange board ID differs from its manifest stem. Also match the
# signed compatible: the output-directory argument cannot opt an RK3588 target out.
stage_rk_boot_admission() {
  local board="$1" content="$2" target="${3#ceralive-}" boot="${PIPELINE_DIR}/mkosi/platform/boot"
  case "${board}:${target}" in
    rock-5b-plus:*|orangepi5-plus:*|orange-pi-5-plus:*|*:rock-5b-plus|*:orangepi5-plus|*:orange-pi-5-plus) ;;
    *) return 0 ;;
  esac
  verify_rk_boot_payload "${content}/rootfs.ext4" "${boot}" || return 1
  # The slot's fstab and system.conf were just checked against this label set.
  resolve_partlabel boot >"${content}/boot-partlabel" || return 1
  install -m 0755 "${boot}/rauc-install-check" "${content}/install-check.sh" || return 1
  install -m 0644 "${boot}/boot-script-abi.sh" "${boot}/ceralive-boot-state.sh" \
    "${boot}/../boot-state-core.sh" "${content}/" || return 1
  # RAUC gives the pre-install handler the [meta] keys but not the bundle's compatible.
  cat >>"${content}/manifest.raucm" <<EOF

[meta.ceralive]
boot-state-version=3
compatible=$3

[hooks]
filename=install-check.sh
hooks=install-check
EOF
}

# The canonical build already has the builder image; direct/native callers use
# their local RAUC. Verification uses the same keyring and purpose on both paths.
bundle_with_rauc() {
  local content="$1" out="$2" runtime image out_dir
  # RAUC's verity bundler refuses a squashfs payload <= 4096 bytes (bundle.c:
  # "squashfs size (%llu) must be larger than 4096 bytes" — a single dm-verity
  # block has no hash tree to build). A tiny bundle (e.g. the cert-rotation
  # payload) can compress right up against that floor; callers with genuinely
  # small content set RAUC_BUNDLE_MKSQUASHFS_ARGS (e.g. "-noD -noF") so `rauc
  # bundle --mksquashfs-args=` skips data/fragment compression instead of this
  # helper silently failing on input the OS-bundle path never has to worry
  # about. Unset for every other caller — behaviour there is unchanged.
  local -a mksquashfs_opt=()
  [[ -n "${RAUC_BUNDLE_MKSQUASHFS_ARGS:-}" ]] \
    && mksquashfs_opt=("--mksquashfs-args=${RAUC_BUNDLE_MKSQUASHFS_ARGS}")
  if [[ -n "${MKOSI_BUILDER_IMAGE:-}" && "${MKOSI_NATIVE:-0}" != 1 ]]; then
    if command -v docker >/dev/null 2>&1; then runtime=docker
    elif command -v podman >/dev/null 2>&1; then runtime=podman
    else die "no container runtime for canonical RAUC bundle build"; fi
    image="${MKOSI_BUILDER_IMAGE}"
    out_dir="$(dirname "${out}")"
    # ci/Dockerfile deliberately ships no `rauc` (Debian trixie's is 1.13, which
    # cannot build/verify format=verity bundles). This container is AMD64-native
    # (debian:trixie-slim, no arch qualifier), so RAUC_DEB_DIR here MUST be the
    # HOST-NATIVE (amd64) pair stage_rauc_build ([2c/9]) builds at
    # rauc_build_dir_host — never the target board's own rauc pair (which may be
    # a different architecture, e.g. arm64 for RK3588): apt's ordinary default
    # resolution only works because this transaction sees a single self-consistent
    # amd64 rauc+rauc-service pair, with zero foreign-arch candidates.
    [[ -n "${RAUC_DEB_DIR:-}" && -d "${RAUC_DEB_DIR}" ]] \
      || die "RAUC_DEB_DIR is required for the containerized bundle build (the host-native RAUC 1.15.2 .deb pair from stage [2c/9]/lib/build-rauc.sh)"
    assert_no_root_signing rauc bundle --key=/pki/leaf-signing.key
    # /bundle is writable: since RAUC 1.12, `rauc bundle` hard-links the whole
    # content dir into a .rauc-workdir it creates INSIDE it, so a read-only
    # mount here fails every containerized build ("Read-only file system") —
    # not a signing/security boundary, since ${content} is this function's own
    # ephemeral mktemp scratch dir, discarded by build-bundle()'s RETURN trap.
    container_engine "${runtime}" run --rm --cpus=4 --memory=4g \
      -e "SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH}" \
      -e "RAUC_BUNDLE_MKSQUASHFS_ARGS=${RAUC_BUNDLE_MKSQUASHFS_ARGS:-}" \
      -v "${content}:/bundle" -v "${out_dir}:/out" \
      -v "${RAUC_PKI_DIR}:/pki:ro" -v "${RAUC_DEB_DIR}:/rauc-debs:ro" "${image}" \
      bash -euo pipefail -c '
        apt-get update -qq
        # squashfs-tools is only a Suggests: of rauc (bundle CREATION is a
        # build-host operation; unsquashfs alone — a Depends: — is enough on
        # the device to INSTALL one), so this builder needs it named explicitly.
        apt-get install -y --no-install-recommends squashfs-tools /rauc-debs/rauc_*.deb /rauc-debs/rauc-service_*.deb >/dev/null
        extra=()
        [[ -n "${RAUC_BUNDLE_MKSQUASHFS_ARGS:-}" ]] && extra=("--mksquashfs-args=${RAUC_BUNDLE_MKSQUASHFS_ARGS}")
        rauc bundle --cert=/pki/leaf-signing.pem --key=/pki/leaf-signing.key \
          --intermediate=/pki/chain.pem "${extra[@]}" /bundle "/out/$1"
        rauc info -C keyring:check-purpose=codesign \
          --keyring=/pki/root-ca.pem "/out/$1"
      ' _ "$(basename "${out}")"
  else
    require_cmd rauc
    local -a sign_cmd=(rauc bundle --cert="${RAUC_LEAF_CERT}" \
      --key="${RAUC_LEAF_KEY}" --intermediate="${RAUC_CHAIN}" \
      "${mksquashfs_opt[@]}" "${content}" "${out}")
    assert_no_root_signing "${sign_cmd[@]}"
    "${sign_cmd[@]}"
    rauc info "${RAUC_VERIFY_OPTS[@]}" --keyring="${RAUC_ROOT_CA}" "${out}"
  fi
}

build-bundle() {
  [[ $# -eq 2 ]] || { usage; die "expected exactly 2 args, got $#"; }
  local board="$1" rootfs_tree="$2" compatible version ts out_dir out content
  [[ -n "${board}" && -d "${rootfs_tree}" ]] \
    || die "board and a rootfs directory are required (tar/plain input is not an ext4 slot image)"
  local BOARD_ID="$board"
  assert_pki
  compatible="${COMPATIBLE_STRING:-}"
  [[ -n "${compatible}" ]] || die "COMPATIBLE_STRING is unset/empty — refusing a bundle the device would reject"
  version="${BUNDLE_VERSION:-}"
  if [[ -z "${version}" ]]; then
    version="$(GIT_MASTER=1 git -C "${PIPELINE_DIR}" rev-parse --short HEAD 2>/dev/null)" || version=""
  fi
  ts="${BUNDLE_TS:-$(date -u +%Y%m%dT%H%M%SZ)}"
  [[ -n "${version}" ]] || version="${ts}"
  out_dir="${BUNDLE_OUT_DIR:-${IMAGES_DIR}/${board}/bundles}"
  mkdir -p "${out_dir}"
  content="$(mktemp -d "${out_dir}/.bundle-content.XXXXXX")"
  trap 'rm -rf "${content}"' RETURN
  out="${out_dir}/${ts}.raucb"
  BOARD_ID="${board}" SLOT_IMAGE_LABEL=rootfs make_slot_image "${rootfs_tree}" "${content}/rootfs.ext4" \
    || die "failed to make ext4 rootfs slot image"
  write_manifest "${content}/manifest.raucm" "${compatible}" "${version}"
  stage_rk_boot_admission "${board}" "${content}" "${compatible}" || die "failed to stage RK3588 boot admission"
  if ceralive_factory_ab "$BOARD_ID" "${SINGLE_SLOT_FALLBACK:-false}"; then
    install -m 0755 "${PIPELINE_DIR}/mkosi/runtime/ceralive-layout-install-check.sh" "${content}/layout-check"
    # RAUC dispatches one signed install-check. On RK, require both gates.
    if [[ -f "${content}/install-check.sh" ]]; then
      printf '\nexec "${here}/layout-check" "$@"\n' >>"${content}/install-check.sh"
    else
      printf '\n[hooks]\nfilename=layout-check\nhooks=install-check\n' >>"${content}/manifest.raucm"
    fi
  fi
  bundle_with_rauc "${content}" "${out}"
  ( cd "${out_dir}" && sha256sum "$(basename "${out}")" >"$(basename "${out}").sha256" )
  log_success "verity adaptive bundle: ${out}"
  printf '%s\n' "${out}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  case "${1:-}" in
    -h | --help | "") usage; exit 0 ;;
    *) build-bundle "$@" ;;
  esac
fi
