#!/usr/bin/env bash
#
# realhw-smoke.sh — RK3588 real-hardware parity boot/service smoke harness.
#
# THE STAGE-1 ACCEPTANCE GATE. Passing this harness on real RK3588 hardware is
# what authorizes retiring the legacy monolithic ../build.sh for RK3588 (and is
# the foundation task 38's CI real-HW smoke builds on). It does NOT replace the
# manifest unit suite (run-tests) — it proves the *built image actually boots
# and runs* on a board, with full parity against today's Armbian image.
#
# Two independent modes, selected by environment:
#
#   STATIC mode (NO hardware) — validates an image ARTIFACT the orchestrator
#     produces. Drive with IMAGE_PATH=<dir|.tar|.img|.img.xz>. Verifies, without
#     ever booting it:
#       * artifact exists + sha256 matches its .sha256 sidecar (if present)
#       * structure: .img → GPT/MBR partition table (sfdisk/sgdisk);
#                    .tar → archive listing (tar -t); dir → tree present
#       * materializes the rootfs (extract .tar / loop-mount .img / use dir),
#         then runs lib/parity-check.sh against it (packages / ceralive user +
#         groups / services / retired SRTLA routing absent / udev / apt — the
#         task-16 checklist)
#       * first-party binaries staged in the rootfs (/usr/bin/cerastream,
#         srtla_send) when the first-party layer is present
#       * board-quirk artifacts present in the rootfs (HDMI-capture udev rule,
#         ModemManager SIM-detection rows, and USB power rule) as specified by
#         the board manifest
#
#   LIVE mode (hardware REQUIRED) — SSH-based assertions against a booted board.
#     Drive with BOARD_IP=<ip> (SSH_USER/SSH_PORT optional). Asserts:
#       * the board reaches login (SSH connects, BatchMode key auth)
#       * the main app unit is active — handles BOTH ceralive.service AND
#         ceraui.service (whichever the first-party package ships)
#       * `id ceralive` resolves (the unified service account)
#       * binaries present + answer --version: cerastream, srtla_send
#       * board-quirk hardware, driven by manifests/boards/<BOARD>.yaml quirks:
#           hdmi_input_emi_shield     → a /dev/video* capture node exists
#           m2_modem_sim_workaround   → ModemManager sees a modem OR a modem
#                                       device node (/dev/cdc-wdm*, ttyUSB*) exists
#           usb_power_optimization    → the CeraLive udev hardware rule is applied
#       * FULL PARITY: rsyncs the parity-relevant subtree off the live board into
#         a local rootfs and runs lib/parity-check.sh on it — the same gate the
#         STATIC artifact passes, now proven on the real running system.
#
# If neither BOARD_IP nor IMAGE_PATH is set, STATIC mode auto-discovers the most
# recent artifact under images/<BOARD>/ and falls back to the mkosi build tree
# (build/runtime, else build/platform). Every selected tree must pass parity;
# discovery failure or a partial tree is a hard failure.
#
# DESIGN (inherited from common.sh + task-16 parity-check.sh):
#   * strict mode from common.sh; ERR trap dropped — this script COLLECTS
#     failures and owns its exit code (exit 0 only on zero hard FAILs).
#   * NO `|| true` swallowing. Expected-to-sometimes-fail probes are wrapped in
#     `if cmd; then pass; else fail/warn; fi` so set -e never silently eats them.
#   * ZERO hardcoded board logic: board quirks are READ from the board manifest.
#
# Env:
#   BOARD          board name (default rock-5b-plus) — selects the manifest whose
#                  quirks drive the hardware assertions
#   BOARD_IP       set → LIVE mode (SSH target)
#   SSH_USER       SSH user for LIVE mode (default root)
#   SSH_PORT       SSH port for LIVE mode (default 22)
#   IMAGE_PATH     set → STATIC mode (dir | .tar | .img | .img.xz)
#   PARITY_CHECK_SH override path to lib/parity-check.sh
#
# shellcheck shell=bash

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"

# shellcheck source=../lib/common.sh
source "${PIPELINE_DIR}/lib/common.sh"
# shellcheck source=lib/shared/parity-inputs.sh
source "${PIPELINE_DIR}/lib/shared/parity-inputs.sh"

# common.sh installs an ERR trap that exits 1; like parity-check.sh we collect
# failures and report a summary, so drop the trap and own the exit code.
trap - ERR

# ---------------------------------------------------------------------------
# Locations + configuration (env-overridable; nothing product-specific hardcoded
# in logic — quirks come from the manifest, binaries from the package contract).
# ---------------------------------------------------------------------------
PARITY_CHECK_SH="${PARITY_CHECK_SH:-${PIPELINE_DIR}/lib/parity-check.sh}"
BOARDS_DIR="${PIPELINE_DIR}/manifests/boards"
IMAGES_DIR="${PIPELINE_DIR}/images"
MKOSI_BUILD_DIR="${PIPELINE_DIR}/mkosi/build"

BOARD="${BOARD:-rock-5b-plus}"
BOARD_IP="${BOARD_IP:-}"
SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_IDENTITY_FILE="${SSH_IDENTITY_FILE:-}"
SSH_KNOWN_HOSTS_FILE="${SSH_KNOWN_HOSTS_FILE:-}"
IMAGE_PATH="${IMAGE_PATH:-}"

EXPECTED_BINARIES=(/usr/bin/cerastream /usr/bin/srtla_send /usr/bin/srt-live-transmit)
# The main application systemd unit — accept either name (task: "handle both").
APP_SERVICE_CANDIDATES=(ceralive.service ceraui.service)

SSH_BASE_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
[[ -z "${SSH_IDENTITY_FILE}" ]] || SSH_BASE_OPTS+=(-o IdentitiesOnly=yes -i "${SSH_IDENTITY_FILE}")
[[ -z "${SSH_KNOWN_HOSTS_FILE}" ]] || SSH_BASE_OPTS+=(
  -o "UserKnownHostsFile=${SSH_KNOWN_HOSTS_FILE}" -o GlobalKnownHostsFile=/dev/null
)

PASS=0; WARN=0; FAIL=0
pass() { log_success "PASS  $*"; PASS=$((PASS+1)); }
warn() { log_warn    "WARN  $*"; WARN=$((WARN+1)); }
fail() { log_error   "FAIL  $*"; FAIL=$((FAIL+1)); }

# Temp dirs to clean on exit (extracted tars, loop-mounts, rsync rootfs).
declare -a CLEANUP_DIRS=()
declare -a CLEANUP_MOUNTS=()
cleanup() {
  local m d
  for m in "${CLEANUP_MOUNTS[@]:-}"; do
    [[ -n "${m}" ]] || continue
    if mountpoint -q "${m}" 2>/dev/null; then sudo umount "${m}" 2>/dev/null || umount "${m}" 2>/dev/null || true; fi
  done
  for d in "${CLEANUP_DIRS[@]:-}"; do
    if [[ -n "${d}" && -d "${d}" ]]; then rm -rf "${d}"; fi
  done
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# resolve_manifest — locate the board manifest for ${BOARD}.
# ---------------------------------------------------------------------------
resolve_manifest() {
  local ext f
  for ext in yaml yml; do
    f="${BOARDS_DIR}/${BOARD}.${ext}"
    [[ -f "${f}" ]] && { printf '%s' "${f}"; return 0; }
  done
  return 1
}

# ---------------------------------------------------------------------------
# load_quirks <manifest> — validate the selected board before exporting its quirks.
# Quirks are manifest-driven; the selected board's ID is not.
# ---------------------------------------------------------------------------
load_quirks() {
  local manifest="$1" line key val output resolver
  resolver="$(realpath -e "${PIPELINE_DIR}/lib/resolve.py")" || return 1
  output="$(python3 - "${manifest}" "${resolver%/*}" "${BOARD}" <<'PY'
import sys

sys.dont_write_bytecode = True
manifest, resolver_dir, selected = sys.argv[1:]
sys.path.insert(0, resolver_dir)
from resolve import load_json, load_yaml, validate

board = load_yaml(manifest)
validate(board, load_json(f"{resolver_dir}/../manifests/schema/board.schema.json"), manifest)
# The manifest stem is the board ID except for Orange's stable Armbian ID.
expected = "orangepi5-plus" if selected == "orange-pi-5-plus" else selected
if board["board_id"] != expected:
    sys.exit(f"board manifest identity mismatch: {selected} expects {expected}, got {board['board_id']}")
for key, value in board.get("quirks", {}).items():
    print(f"{key}={value}")
PY
  )" || return 1
  while IFS= read -r line; do
    key="${line%%=*}"; val="${line#*=}"
    [[ -n "${key}" ]] || continue
    export "QUIRK_${key}=${val}"
  done <<<"${output}"
}

quirk() {                                   # quirk <key> → value (or empty)
  local v="QUIRK_$1"; printf '%s' "${!v:-}"
}

# ===========================================================================
# STATIC MODE
# ===========================================================================

# materialize_rootfs <image> <dest_var> — set named var to a readable rootfs tree.
# Handles a directory (used in place), a .tar (extracted), or a .img/.img.xz
# (loop-mounted; needs root). Returns non-zero if the rootfs can't be read.
materialize_rootfs() {
  local img="$1" __out="$2" tmp
  if [[ -d "${img}" ]]; then
    printf -v "${__out}" '%s' "${img}"
    return 0
  fi
  case "${img}" in
    *.tar)
      tmp="$(mktemp -d)"; CLEANUP_DIRS+=("${tmp}")
      if tar -C "${tmp}" -xf "${img}" 2>/dev/null; then
        printf -v "${__out}" '%s' "${tmp}"; return 0
      fi
      fail "could not extract rootfs tar ${img}"; return 1 ;;
    *.img|*.img.xz|*.raw|*.raw.xz)
      local raw="${img}"
      if [[ "${img}" == *.xz ]]; then
        tmp="$(mktemp -d)"; CLEANUP_DIRS+=("${tmp}")
        raw="${tmp}/$(basename "${img%.xz}")"
        xz -dc "${img}" >"${raw}" || { fail "xz decompress failed for ${img}"; return 1; }
      fi
      if ! command -v losetup >/dev/null 2>&1; then
        warn "losetup unavailable — cannot mount ${img}; partition checks only"
        return 1
      fi
      local mnt; mnt="$(mktemp -d)"; CLEANUP_DIRS+=("${mnt}"); CLEANUP_MOUNTS+=("${mnt}")
      # Mount the largest (rootfs) partition. Needs root; warn-degrade if not.
      local sudo_pfx=""; [[ "$(id -u)" -eq 0 ]] || sudo_pfx="sudo"
      local lo
      if ! lo="$(${sudo_pfx} losetup --find --show --partscan "${raw}" 2>/dev/null)"; then
        warn "loop setup needs root/CAP_SYS_ADMIN — skipping rootfs mount of ${img}"
        return 1
      fi
      CLEANUP_MOUNTS=("${lo}" "${CLEANUP_MOUNTS[@]}")
      local part
      part="$(lsblk -nrpo NAME,SIZE "${lo}" 2>/dev/null | tail -n +2 | sort -k2 -h | tail -1 | awk '{print $1}')"
      [[ -n "${part}" ]] || part="${lo}p1"
      if ${sudo_pfx} mount -o ro "${part}" "${mnt}" 2>/dev/null; then
        printf -v "${__out}" '%s' "${mnt}"; return 0
      fi
      warn "could not mount rootfs partition ${part} of ${img}"
      ${sudo_pfx} losetup -d "${lo}" 2>/dev/null || true
      return 1 ;;
    *)
      fail "unrecognized image type: ${img} (want dir | .tar | .img[.xz])"
      return 1 ;;
  esac
}

# static_structure_check <image> — image-file-level checks that never need root.
static_structure_check() {
  local img="$1"
  if [[ -e "${img}" ]]; then
    pass "image artifact exists: ${img}"
  else
    fail "image artifact not found: ${img}"; return
  fi

  # Checksum sidecar (orchestrate.sh emit_artifact writes <artifact>.sha256).
  if [[ -f "${img}.sha256" ]]; then
    if ( cd "$(dirname "${img}")" && sha256sum -c "$(basename "${img}").sha256" >/dev/null 2>&1 ); then
      pass "sha256 matches sidecar ${img}.sha256"
    else
      fail "sha256 MISMATCH against ${img}.sha256 (corrupt/incomplete artifact)"
    fi
  else
    warn "no .sha256 sidecar for ${img} (integrity unverified)"
  fi

  case "${img}" in
    *.xz)
      if xz -t "${img}" >/dev/null 2>&1; then pass "xz integrity OK (${img})"
      else fail "xz integrity check failed (${img})"; fi ;;
  esac

  if [[ -d "${img}" ]]; then
    local PARITY_PROBES=$'/usr\n/etc'
    if parity_prepare_inputs "${img}" &&
        [[ -d "${PARITY_INPUT[/usr]:-}" && -d "${PARITY_INPUT[/etc]:-}" ]]; then
      pass "rootfs directory has the expected top-level layout (usr/ etc/)"
    else
      fail "rootfs directory ${img} missing usr/ or etc/"
    fi
  elif [[ "${img}" == *.tar ]]; then
    if tar -tf "${img}" >/dev/null 2>&1; then
      pass "tar archive listing OK"
      if tar -tf "${img}" 2>/dev/null | grep -cE '(^|\./)(etc/passwd|var/lib/dpkg/status)$' >/dev/null; then
        pass "tar contains a Debian rootfs (etc/passwd + dpkg status)"
      else
        warn "tar listing has no etc/passwd / dpkg status at the root — odd layout"
      fi
    else
      fail "tar archive is unreadable (${img})"
    fi
  elif [[ "${img}" == *.img || "${img}" == *.img.xz || "${img}" == *.raw || "${img}" == *.raw.xz ]]; then
    local raw="${img}" tmp
    if [[ "${img}" == *.xz ]]; then
      tmp="$(mktemp -d)"; CLEANUP_DIRS+=("${tmp}")
      raw="${tmp}/$(basename "${img%.xz}")"
      xz -dc "${img}" >"${raw}" || { fail "xz decompress failed for partition check"; return; }
    fi
    if sgdisk -p "${raw}" >/dev/null 2>&1 || sfdisk -l "${raw}" >/dev/null 2>&1; then
      pass "image has a readable partition table"
      if sfdisk -l "${raw}" 2>/dev/null | grep -ciE 'linux|EFI|fat' >/dev/null; then
        pass "partition table declares a Linux/boot partition"
      else
        warn "partition table has no obvious Linux/boot partition"
      fi
    else
      fail "no readable partition table in ${img}"
    fi
  fi
}

# static_rootfs_assertions <rootfs> — content checks beyond parity-check.sh:
# first-party binaries + manifest-quirk artifacts.
static_rootfs_assertions() {
  local root="$1" b rules hardware
  # Resolve smoke's extra reads using the same root-relative rules as parity.
  local PARITY_PROBES
  printf -v PARITY_PROBES '%s\n' "${EXPECTED_BINARIES[@]}" "${PARITY_UDEV}" "${PARITY_HARDWARE_RULE}"
  if ! parity_prepare_inputs "${root}"; then
    fail "STATIC smoke: could not resolve rootfs inputs"
    return
  fi
  for b in "${EXPECTED_BINARIES[@]}"; do
    if [[ -n "${PARITY_INPUT[${b}]:-}" ]]; then
      pass "binary staged in rootfs: ${b}"
    else
      warn "binary ${b} absent in rootfs (first-party .debs need R2/gh creds — CI mode)"
    fi
  done

  # Manifest-quirk artifacts at the filesystem level (the LIVE-mode hardware
  # assertions check the running result of these same quirks).
  rules="${PARITY_INPUT[${PARITY_UDEV}]:-}"
  hardware="${PARITY_INPUT[${PARITY_HARDWARE_RULE}]:-}"
  if [[ -n "$(quirk hdmi_input_emi_shield)" ]]; then
    if { [[ -f "${hardware}" ]] && grep -qsE 'video4linux|rk_hdmirx' "${hardware}"; } ||
        { [[ -d "${rules}" ]] && grep -rqsE 'video4linux|rk_hdmirx' "${rules}"; }; then
      pass "quirk hdmi_input_emi_shield: HDMI-capture udev rule present in rootfs"
    else
      fail "quirk hdmi_input_emi_shield: no HDMI/video4linux udev rule in rootfs"
    fi
  fi
  if [[ "$(quirk m2_modem_sim_workaround)" == "required" ]]; then
    if [[ -f "${hardware}" ]] && grep -qsF 'QUIRK m2_modem_sim_workaround' "${hardware}"; then
      pass "quirk m2_modem_sim_workaround: ModemManager SIM-detection udev rows present in rootfs"
    else
      fail "quirk m2_modem_sim_workaround: ModemManager SIM-detection udev rows absent in rootfs"
    fi
  fi
  if [[ -n "$(quirk usb_power_optimization)" ]]; then
    if [[ -f "${hardware}" ]]; then
      pass "quirk usb_power_optimization: CeraLive udev hardware rule present in rootfs"
    else
      fail "quirk usb_power_optimization: CeraLive udev hardware rule absent in rootfs"
    fi
  fi
}

# discover_artifact — newest images/<BOARD>/*.rootfs.tar / *.img*, else build tree.
discover_artifact() {
  local cand
  cand="$(find "${IMAGES_DIR}/${BOARD}" -maxdepth 1 -type f \
            \( -name '*.rootfs.tar' -o -name '*.img' -o -name '*.img.xz' \) \
            2>/dev/null | sort | tail -1)"
  if [[ -n "${cand}" ]]; then printf '%s' "${cand}"; return 0; fi
  if [[ -d "${MKOSI_BUILD_DIR}/runtime" ]]; then printf '%s' "${MKOSI_BUILD_DIR}/runtime"; return 0; fi
  if [[ -d "${MKOSI_BUILD_DIR}/platform" ]]; then printf '%s' "${MKOSI_BUILD_DIR}/platform"; return 0; fi
  return 1
}

run_static_mode() {
  local manifest="$1" img="${IMAGE_PATH}"
  if [[ -z "${img}" ]]; then
    if ! img="$(discover_artifact)"; then
      fail "STATIC mode: no IMAGE_PATH and no artifact under ${IMAGES_DIR}/${BOARD}/ or ${MKOSI_BUILD_DIR}/ — nothing to validate"
      return
    fi
    log_info "STATIC mode: auto-discovered artifact ${img}"
  fi

  log_info "=== STATIC mode: validating image artifact (no hardware) ==="
  log_info "image=${img} board=${BOARD}"
  static_structure_check "${img}"

  local root=""
  if materialize_rootfs "${img}" root && [[ -n "${root}" ]]; then
    log_info "materialized rootfs at ${root}"
    log_info "--- running lib/parity-check.sh against the materialized rootfs ---"
    if "${PARITY_CHECK_SH}" "${root}" "${manifest}"; then
      pass "parity-check.sh PASSED against the artifact rootfs"
    else
      fail "parity-check.sh FAILED against the artifact rootfs"
    fi
    static_rootfs_assertions "${root}"
  else
    fail "could not materialize a readable rootfs from ${img} — parity-check.sh did not run"
  fi
}

# ===========================================================================
# LIVE MODE
# ===========================================================================

ssh_run() {                                 # ssh_run <remote-cmd...>
  ssh "${SSH_BASE_OPTS[@]}" -p "${SSH_PORT}" "${SSH_USER}@${BOARD_IP}" "$@"
}

live_login_check() {
  if ssh_run true >/dev/null 2>&1; then
    pass "board reaches login — SSH ${SSH_USER}@${BOARD_IP}:${SSH_PORT} (key auth)"
    return 0
  fi
  fail "cannot SSH to ${SSH_USER}@${BOARD_IP}:${SSH_PORT} — board did not reach login (or key auth not set up)"
  return 1
}

live_service_check() {
  local svc active=""
  for svc in "${APP_SERVICE_CANDIDATES[@]}"; do
    if ssh_run "systemctl is-active ${svc}" 2>/dev/null | grep -q '^active$'; then
      active="${svc}"; break
    fi
  done
  if [[ -n "${active}" ]]; then
    pass "main application unit is active: ${active}"
  else
    fail "no active application unit — neither ${APP_SERVICE_CANDIDATES[*]} is active"
  fi
}

live_user_check() {
  if ssh_run "id ceralive" >/dev/null 2>&1; then
    pass "ceralive service account resolves (id ceralive)"
  else
    fail "ceralive user missing on the booted system (id ceralive failed)"
  fi
}

live_binary_check() {
  local b
  for b in "${EXPECTED_BINARIES[@]}"; do
    if ssh_run "test -x ${b}" >/dev/null 2>&1; then
      pass "binary present + executable: ${b}"
    else
      fail "binary missing on board: ${b}"
      continue
    fi
    # --version must not hang or crash. Accept any exit (some print to stderr/
    # return non-zero on --version) as long as it produces output.
    if ssh_run "${b} --version </dev/null 2>&1 | head -1" 2>/dev/null | grep -q .; then
      pass "${b} --version responds"
    else
      warn "${b} --version produced no output (may not implement --version)"
    fi
  done
}

live_quirk_checks() {
  # hdmi_input_emi_shield → a capture node must exist.
  if [[ -n "$(quirk hdmi_input_emi_shield)" ]]; then
    if ssh_run "ls /dev/video* >/dev/null 2>&1" >/dev/null 2>&1; then
      pass "quirk hdmi_input_emi_shield: /dev/video* capture node present"
    else
      fail "quirk hdmi_input_emi_shield: no /dev/video* capture device on the board"
    fi
  fi
  # m2_modem_sim_workaround → ModemManager sees a modem OR a modem node exists.
  if [[ "$(quirk m2_modem_sim_workaround)" == "required" ]]; then
    if ssh_run "command -v mmcli >/dev/null 2>&1 && mmcli -L 2>/dev/null | grep -qiE 'modem|/Modem/'" >/dev/null 2>&1; then
      pass "quirk m2_modem_sim_workaround: ModemManager sees a modem (mmcli -L)"
    elif ssh_run "ls /dev/cdc-wdm* /dev/ttyUSB* >/dev/null 2>&1" >/dev/null 2>&1; then
      pass "quirk m2_modem_sim_workaround: modem device node present (/dev/cdc-wdm*|ttyUSB*)"
    else
      warn "quirk m2_modem_sim_workaround: no modem detected — verify the M.2 SIM-detection workaround + that a modem is fitted"
    fi
  fi
  # usb_power_optimization → the CeraLive udev hardware rule is applied.
  if [[ -n "$(quirk usb_power_optimization)" ]]; then
    if ssh_run "test -f /etc/udev/rules.d/99-ceralive-hardware.rules" >/dev/null 2>&1; then
      pass "quirk usb_power_optimization: CeraLive udev hardware rule applied on the board"
    else
      fail "quirk usb_power_optimization: CeraLive udev hardware rule missing on the board"
    fi
  fi
}

# live_full_parity — pull the parity-relevant subtree off the live board and run
# the SAME lib/parity-check.sh against it. This is how the full task-16 parity
# gate runs as part of LIVE mode (the harness's authoritative parity proof).
live_full_parity() {
  local manifest="$1"
  if ! command -v rsync >/dev/null 2>&1; then
    fail "rsync not on the host — LIVE full parity-check.sh is required"
    return
  fi
  local work root inputs PARITY_PROBES
  work="$(mktemp -d)" || { fail "LIVE parity: could not create collection directory"; return; }
  CLEANUP_DIRS+=("${work}")
  root="${work}/rootfs"
  inputs="${work}/inputs"
  mkdir -- "${root}" || { fail "LIVE parity: could not create rootfs directory"; return; }
  if ! PARITY_PROBES="$(parity_probe_list)"; then
    fail "LIVE parity: modem ownership ledger unreadable: ${PARITY_MODEM_LEDGER}"
    return
  fi
  # Build the list at the source: the destination cannot tell a genuinely
  # dangling link from a link whose backing node was never requested.
  log_info "--- LIVE full parity: rsyncing parity subtree off the board ---"
  if ! parity_remote_plan | ssh_run 'bash -s' >"${inputs}"; then
    fail "LIVE parity: could not resolve parity inputs on the board"
    return
  fi
  # --files-from does not imply recursion with -a: the shared inventory lists
  # each physical entry explicitly, so directory targets cannot pull siblings.
  if ! rsync -aR --from0 --files-from="${inputs}" -e "ssh ${SSH_BASE_OPTS[*]} -p ${SSH_PORT}" \
      "${SSH_USER}@${BOARD_IP}:/" "${root}/"; then
    fail "LIVE parity: rsync of the parity subtree failed — required parity-check.sh did not run"
    return
  fi
  if "${PARITY_CHECK_SH}" "${root}" "${manifest}"; then
    pass "LIVE parity-check.sh PASSED against the running board's filesystem"
  else
    fail "LIVE parity: parity-check.sh FAILED against the running board's filesystem"
  fi
}

run_live_mode() {
  log_info "=== LIVE mode: real-hardware boot/service assertions ==="
  log_info "target=${SSH_USER}@${BOARD_IP}:${SSH_PORT} board=${BOARD}"
  if ! live_login_check; then
    log_error "board unreachable — skipping remaining LIVE assertions"
    return
  fi
  live_service_check
  live_user_check
  live_binary_check
  live_quirk_checks
  live_full_parity "$1"
}

# ===========================================================================
# MAIN
# ===========================================================================
main() {
  require_cmd python3
  [[ "${BOARD}" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "board name is not a manifest stem: '${BOARD}'"

  local manifest
  if manifest="$(resolve_manifest)" && parity_has_board_manifest "${manifest}"; then
    log_info "board manifest: ${manifest}"
    load_quirks "${manifest}" || die "cannot admit board manifest for '${BOARD}': ${manifest}"
  else
    die "board manifest missing or unreadable for '${BOARD}' under ${BOARDS_DIR}/"
  fi

  [[ -x "${PARITY_CHECK_SH}" ]] || die "parity-check.sh not found/executable at ${PARITY_CHECK_SH}"

  local ran=0
  if [[ -n "${BOARD_IP}" ]]; then
    require_cmd ssh
    run_live_mode "${manifest}"; ran=1
  fi
  if [[ -n "${IMAGE_PATH}" ]]; then
    run_static_mode "${manifest}"; ran=1
  fi
  if (( ran == 0 )); then
    log_info "neither BOARD_IP nor IMAGE_PATH set — defaulting to STATIC mode (auto-discover)"
    run_static_mode "${manifest}"
  fi

  log_info "=== smoke summary: ${PASS} pass / ${WARN} warn / ${FAIL} fail ==="
  if (( FAIL > 0 )); then
    log_error "SMOKE FAILED (${FAIL} hard failure(s)) — this image/board does NOT pass the Stage-1 parity gate"
    return 1
  fi
  if (( WARN > 0 )); then
    log_warn "smoke OK with ${WARN} warning(s); see WARN lines above"
  fi
  log_success "SMOKE OK — Stage-1 parity gate satisfied for board '${BOARD}'"
  return 0
}

main "$@"
