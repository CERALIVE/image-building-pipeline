#!/usr/bin/env bash
#
# parity-check.sh — assert a built CeraLive rootfs reproduces today's image.
#
#   parity-check.sh <rootfs-tree> <board-manifest>
#
# The canonical parity reference is the v2 package manifests:
# manifests/packages/shared.list plus every <family>.delta.list — the same
# runtime set mkosi installs and tests/package-migration-coverage.sh guards.
# The checklist verifies, against the built tree:
#
#   A. PACKAGES   every shared.list (+ family delta) package is installed (empty
#                 diff). Class:
#                   debian       — must be installed now (hard FAIL if missing)
#                   platform     — gstreamer1.0-rockchip-ceralive / rockchip-multimedia-config / librga2-ceralive
#                                  (families/rk3588.yaml HW-accel + runtime)
#                   first-party  — CeraLive SRT/ceraui/cerastream/srtla (hard FAIL if missing)
#                 nginx, nginx-common and nginx-light must meet the security floor.
#   B. USER       `ceralive` user exists + is in audio/video/dialout/plugdev/
#                 netdev/sudo/gpio/i2c/spi
#   C. SERVICES   NetworkManager, ModemManager, chrony, avahi-daemon,
#                 systemd-resolved and ceralive-hostname enabled; SSH enabled
#                 by default only on lab debug images
#   D. ROUTING    the retired SRTLA source-policy routing assets are ABSENT
#                 (rt_tables reservations, dhclient hook, NM dispatcher)
#   E. UDEV/APT   udev hardware rules + deb822 Debian sources + apt.ceralive.tv,
#                 plus two properties dpkg itself cannot report: no packaged udev
#                 rules file shadowed by an image-owned /etc basename, and exactly
#                 one owner for every modem-support file present
#   F. NAMING     only the board's Ethernet .link files, rendered by the writer's
#                 own ethernet_link_unit, and the USB73 drop-in
#
# Reads the rootfs without a chroot; uses host dpkg for version validation and comparison.
# Exit 0 only when there are zero hard FAILs.
#
# shellcheck shell=bash

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/common.sh
source "${HERE}/common.sh"
# shellcheck source=lib/shared/manifest-param-lib.sh
source "${HERE}/shared/manifest-param-lib.sh"
# shellcheck source=lib/shared/parity-inputs.sh
source "${HERE}/shared/parity-inputs.sh"
# shellcheck source=mkosi/customize/postinst.d/networking.sh
source "${HERE}/../mkosi/customize/postinst.d/networking.sh"

# common.sh installs an ERR trap that exits 1; this script intentionally collects
# failures and reports a summary, so drop the trap and own the exit code.
trap - ERR

SHARED_LIST="${SHARED_LIST:-${HERE}/../manifests/packages/shared.list}"
PKG_MANIFEST_DIR="${PKG_MANIFEST_DIR:-${HERE}/../manifests/packages}"

# Reference names that the real .deb ships under another name. Without these
# aliases the gate could never clear the app-layer check even after a real
# install — the installed names never match the reference names.
# (The legacy belacoder→ceracoder alias is gone: ceracoder was retired 2026-06-11;
# cerastream — the sole engine — ships under its own package name, no alias needed.)
declare -A PKG_ALIAS=(
  [media-ctl]=v4l-utils         # media-ctl binary ships in v4l-utils on bookworm  # suite-literal-ok: package-availability prose; the binary->package map is the package-list surface, not the target-release mapping
  [ceraui]=ceralive-device      # CeraUI .deb package name = ceralive-device
)
# Rockchip HW GStreamer/RGA — families/rk3588.yaml hw_accel_gstreamer_plugins +
# gstreamer_runtime_packages, installed from URL+SHA pins (platform layer).
PLATFORM_PKGS=" gstreamer1.0-rockchip-ceralive rockchip-multimedia-config librga2-ceralive "
# First-party .debs (App layer) — built upstream, fetched in CI from R2/gh.
# Mirrors fetch-debs.sh REPOS (+ the ceraui alias above).
FIRST_PARTY_PKGS=" libsrt1.5-ceralive ceraui cerastream srtla "

PASS=0; WARN=0; FAIL=0
pass() { log_success "PASS  $*"; PASS=$((PASS+1)); }
warn() { log_warn    "WARN  $*"; WARN=$((WARN+1)); }
fail() { log_error   "FAIL  $*"; FAIL=$((FAIL+1)); }

# find_first <name> [find-predicates…] -- <dir…> — first match, or empty.
#
# NEVER `find … | grep -q .`: find keeps traversing after the match it printed,
# `grep -q` closes the pipe on that first line, find dies of SIGPIPE, and under
# common.sh's `set -o pipefail` the whole condition reads FALSE for a unit that IS
# enabled. Here that mode is a false PASS on the production ssh check — the gate
# would certify an SSH-reachable production image. Capture in a substitution and
# stop find itself with -quit, so nothing closes a pipe early.
find_first() {
  local name="$1"; shift
  local preds=()
  while (( $# )) && [[ "$1" != "--" ]]; do preds+=("$1"); shift; done
  shift || true
  find "$@" -name "${name}" "${preds[@]}" -print -quit 2>/dev/null
}

# Inspect image metadata: X_OK also tests the verifier mount's noexec policy.
image_executable_file() {
  local path="$1" mode
  [[ -f "${path}" ]] || return 1
  mode="$(stat -Lc '%a' -- "${path}")" || return 1
  (( (8#${mode} & 0111) != 0 ))
}

# ---------------------------------------------------------------------------
# read_manifest_packages — echo every active package in the canonical v2 runtime
# package lists: manifests/packages/shared.list plus every <family>.delta.list,
# plus the variant-keyed development.delta.list when CERALIVE_DEBUG_IMAGE=1.
# Comments and blank lines are stripped.
#
# File selection is delegated to common.sh::runtime_pkg_list_files so the debug
# delta cannot leak into a PRODUCTION parity run: a bare `*.delta.list` glob here
# would demand python3/strace/tcpdump/… in every production rootfs and fail the
# [7/9] gate on the very image that is correct.
# ---------------------------------------------------------------------------
read_manifest_packages() {
  local f
  while IFS= read -r f; do
    [[ -n "${f}" ]] || continue
    sed -e 's/#.*//' "${f}" | awk 'NF{print $1}'
  done < <(runtime_pkg_list_files "${SHARED_LIST}" "${PKG_MANIFEST_DIR}")
}

check_interface_naming() {
  local network="$1" manifest="$2" roles role value key rest unit entries entry escaped
  local usb=73-usb-net-by-mac.link.d
  local -A expected_links=(["${usb}/10-ceralive-keep.conf"]=$'[Link]\nNamePolicy=keep mac\n')

  # The writer's input is the resolver's flattened value, so read it with the
  # resolver's own flatten(); which values become a rule, and its bytes, come
  # from the writer's own ethernet_link_unit below.
  if ! roles="$(mktemp)"; then
    fail "cannot create Ethernet role list"
    return
  fi
  if ! python3 - "${manifest}" "${HERE}" "${HERE}/../manifests/schema/board.schema.json" >"${roles}" <<'PY'
import sys

sys.dont_write_bytecode = True  # the source tree may be read-only
sys.path.insert(0, sys.argv[2])
from resolve import flatten, load_json, load_yaml, validate

manifest = sys.argv[1]
board = load_yaml(manifest)
validate(board, load_json(sys.argv[3]), manifest)
for key, value in flatten(board.get("interfaces", {}), "interfaces").items():
    # Bash cannot represent NUL; reject before sending NUL-delimited fields.
    if "\0" in value:
        raise ValueError(f"{key} does not reach the writer unchanged")
    sys.stdout.write(f"{key}\0{value}\0")
PY
  then
    rm -f -- "${roles}"
    fail "cannot read Ethernet roles from board manifest: ${manifest}"
    return
  fi
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    # Use the resolver's actual shell reader and pin trigger. Reject anything
    # transformed in transit instead of guessing at the writer's input.
    read_manifest_param role rest <<<"${key}"$'\t'"${value}"
    if [[ "${value}" != "${rest}" ]] || manifest_param_has_pin "${rest}"; then
      fail "${key} does not reach the writer unchanged"
      rm -f -- "${roles}"
      return
    fi
    role="${role#interfaces_}"
    unit="$(ethernet_link_unit "${role}" "${value}")" || continue
    expected_links["10-ceralive-${role}.link"]="${unit}"$'\n'
  done <"${roles}"
  rm -f -- "${roles}"

  # Keep NUL records and check find's exit status before trusting its output.
  if ! entries="$(mktemp)"; then
    fail "cannot create naming inventory"
    return
  fi
  # Match raw bytes so even non-UTF-8 names and whitespace suffixes are audited.
  if ! LC_ALL=C find "${network}" -regextype posix-extended -mindepth 1 \
    \( -regex '.*/[^/]*\.link(\.d)?[[:space:]]*' -o -path '*.link.d/*' \) -printf '%P\0' >"${entries}"; then
    rm -f -- "${entries}"
    fail "cannot enumerate naming directory: ${network}"
    return
  fi
  local before="${FAIL}"
  while IFS= read -r -d '' entry; do
    if [[ "${entry}" == "${usb}" && -d "${network}/${entry}" && ! -L "${network}/${entry}" ]]; then
      continue
    fi
    if [[ -z "${expected_links[${entry}]+x}" || -L "${network}/${entry}" ]]; then
      printf -v escaped '%q' "${entry}"
      fail "unexpected naming entry: ${escaped}"
    fi
  done <"${entries}"
  rm -f -- "${entries}"
  for entry in "${!expected_links[@]}"; do
    if [[ ! -f "${network}/${entry}" || -L "${network}/${entry}" ]] ||
        ! cmp -s "${network}/${entry}" <(printf '%s' "${expected_links[${entry}]}"); then
      fail "missing or changed naming file: ${entry}"
    fi
  done
  if (( FAIL == before )); then
    pass "board Ethernet rules and USB73 override match; no other image naming rules"
  fi
}

main() {
  local root="${1:-}"
  local manifest="${2:-}"
  [[ $# -eq 2 ]] || die "usage: parity-check.sh <rootfs-tree> <board-manifest>"
  [[ -d "${root}" ]] || die "rootfs tree not found: ${root}"
  parity_has_board_manifest "${manifest}" || die "board manifest missing or unreadable: ${manifest}"
  [[ -f "${SHARED_LIST}" ]] || die "canonical parity reference not found: ${SHARED_LIST}"

  log_info "=== CeraLive parity check ==="
  log_info "rootfs=${root}"
  log_info "reference=${SHARED_LIST}"

  local PARITY_PROBES
  PARITY_PROBES="$(parity_probe_list)" || die "modem ownership ledger unreadable: ${PARITY_MODEM_LEDGER}"
  parity_prepare_inputs "${root}" || die "could not resolve parity inputs in ${root}"
  local status_file="${PARITY_INPUT[${PARITY_STATUS}]:-}" input naming_available=0
  parity_has_required_input "${PARITY_STATUS}" ||
    die "no dpkg status or status unreadable in rootfs (${root}${PARITY_STATUS}) — not a Debian rootfs?"
  while IFS= read -r input; do
    if parity_has_required_input "${input}"; then
      if [[ "${input}" == "${PARITY_NETWORK}/" ]]; then naming_available=1; fi
    elif [[ "${input}" == "${PARITY_NETWORK}/" ]]; then
      fail "naming directory missing, unreadable or not a directory: ${root}${PARITY_NETWORK}"
    else
      fail "required parity input missing, unreadable or wrong type: ${root}${input%/}"
    fi
  done < <(parity_required_paths)

  # Parse the installed package names and versions. A dpkg Status line is three
  # space-separated fields after the colon: <want> <flag> <status>, e.g.
  # "install ok installed" for an ordinary package or "hold ok installed" for
  # one `apt-mark hold`-ed (the kernel-freeze set: librockchip-mpp1,
  # rockchip-multimedia-config, libv4l-0 — see freeze_boot_packages() in
  # mkosi/customize/postinst.d/persistence.sh). A package is genuinely present
  # on disk whenever <flag>=="ok" and <status>=="installed", regardless of
  # <want> — matching only the literal substring "install ok installed" missed
  # every held package and reported it as absent, which is exactly backwards:
  # a held package is MORE certainly installed than an ordinary one, not less.
  local installed_records installed
  installed_records="$(awk '
    /^[^ \t]/ { single_line=0 }
    /^Package:/ {
      if (++package_fields != 1 || $0 != "Package: " $2) malformed=1
      pkg=$2; single_line=1
    }
    /^Status:/ {
      if (++status_fields != 1 || $0 != "Status: " $2 " " $3 " " $4 ||
          $2 !~ /^(unknown|install|hold|deinstall|purge)$/) malformed=1
      eflag=$3; state=$4; single_line=1
    }
    /^Version:/ {
      if (++version_fields != 1 || $0 !~ /^Version: / || index($0, sprintf("%c", 0))) malformed=1
      version=substr($0, 10); single_line=1
    }
    /^[ \t]/ && single_line { malformed=1 }
    function emit_installed() {
      if (eflag == "ok" && state == "installed" && pkg != "")
        print pkg "\t" (malformed ? "!" : version)
    }
    /^$/ {
      emit_installed()
      pkg=""; eflag=""; state=""; version=""
      package_fields=status_fields=version_fields=malformed=single_line=0
    }
    END { emit_installed() }
  ' "${status_file}")"
  installed=" $(cut -f1 <<<"${installed_records}" | sort -u | tr '\n' ' ') "
  local n_installed
  n_installed="$(echo "${installed}" | wc -w)"
  log_info "rootfs has ${n_installed} installed packages"

  # ---- A. PACKAGE PARITY vs v2 manifests ----
  log_info "--- A. package parity (vs v2 manifests: shared.list + family deltas) ---"
  local expected=() p
  while IFS= read -r p; do [[ -n "${p}" ]] && expected+=("${p}"); done \
    < <(read_manifest_packages)
  local n_manifest="${#expected[@]}"
  # The URL-pinned platform packages (family manifest) and the first-party .debs
  # (App layer) live OUTSIDE the runtime package lists, so the gate must add them
  # to the checked set: missing platform packages warn; missing first-party
  # packages fail.
  local platform_arr=() firstparty_arr=()
  read -ra platform_arr   <<< "${PLATFORM_PKGS}"
  read -ra firstparty_arr <<< "${FIRST_PARTY_PKGS}"
  expected+=("${platform_arr[@]}" "${firstparty_arr[@]}")
  log_info "v2 manifests declare ${n_manifest} runtime packages (shared.list + family deltas)"

  local debian_missing=() platform_missing=() firstparty_missing=() check
  for p in "${expected[@]}"; do
    check="${PKG_ALIAS[$p]:-$p}"
    if [[ "${installed}" == *" ${check} "* ]]; then
      continue
    fi
    if [[ "${FIRST_PARTY_PKGS}" == *" ${p} "* ]]; then
      firstparty_missing+=("${p}")
    elif [[ "${PLATFORM_PKGS}" == *" ${p} "* ]]; then
      platform_missing+=("${p}")
    else
      debian_missing+=("${p}")
    fi
  done

  if (( ${#debian_missing[@]} == 0 )); then
    pass "all Debian-sourced shared.list packages installed (diff empty)"
  else
    fail "Debian packages MISSING from rootfs: ${debian_missing[*]}"
  fi

  # First Debian trixie-security revision with the nginx2root fix.
  local nginx_floor=1.26.3-3+deb13u11 version diagnostic
  for p in nginx nginx-common nginx-light; do
    version="$(awk -F '\t' -v pkg="${p}" '
      $1 == pkg { version=substr($0, length(pkg) + 2); count++ }
      END { if (count) print (count == 1 ? version : "!") }
    ' <<<"${installed_records}")"
    if [[ -z "${version}" ]]; then
      fail "nginx security floor: ${p} has no installed version (requires >= ${nginx_floor})"
    # dpkg trims boundary whitespace even in --validate-version.
    elif [[ "${version}" == *[[:space:]]* ]] || ! dpkg --validate-version "${version}" >/dev/null 2>&1; then
      fail "nginx security floor: ${p} has a malformed installed version or status record"
    elif ! diagnostic="$(dpkg --compare-versions "${version}" ge "${nginx_floor}" 2>&1)" || [[ -n "${diagnostic}" ]]; then
      fail "nginx security floor: ${p} ${version} could not be verified at >= ${nginx_floor}${diagnostic:+: ${diagnostic}}"
    fi
  done

  if (( ${#platform_missing[@]} == 0 )); then
    pass "platform GStreamer/RGA packages installed (${PLATFORM_PKGS# })"
  else
    warn "platform packages not installed (need pinned userspace fetch at build time): ${platform_missing[*]}"
  fi
  if (( ${#firstparty_missing[@]} == 0 )); then
    pass "first-party packages installed (libsrt1.5-ceralive/ceraui/cerastream/srtla)"
  else
    fail "first-party packages MISSING from rootfs: ${firstparty_missing[*]}"
  fi

  # ---- B. ceralive USER + GROUPS ----
  log_info "--- B. ceralive user + hardware groups ---"
  if grep -q '^ceralive:' "${PARITY_INPUT[/etc/passwd]:-}" 2>/dev/null; then
    pass "user 'ceralive' exists"
    local grp grp_missing=()
    for grp in sudo audio video dialout plugdev netdev gpio i2c spi; do
      if grep -qE "^${grp}:.*[:,]ceralive(,|$)" "${PARITY_INPUT[/etc/group]:-}" 2>/dev/null; then :; else grp_missing+=("${grp}"); fi
    done
    if (( ${#grp_missing[@]} == 0 )); then
      pass "ceralive is a member of all hardware groups (audio/video/dialout/plugdev/netdev/sudo/gpio/i2c/spi)"
    else
      fail "ceralive NOT in group(s): ${grp_missing[*]}"
    fi
  else
    fail "user 'ceralive' not present in /etc/passwd"
  fi
  if image_executable_file "${PARITY_INPUT[/usr/bin/sudo]:-}"; then
    pass "sudo binary present for CeraUI privileged helper"
  else
    fail "sudo binary missing — CeraUI add-on sudoers drop-in cannot execute"
  fi

  # ---- C. SERVICES ENABLED ----
  log_info "--- C. services enabled ---"
  local svc svc_missing=()
  local admin_units="${PARITY_INPUT[/etc/systemd/system]:-}" vendor_units="${PARITY_INPUT[/usr/lib/systemd/system]:-}"
  for svc in NetworkManager ModemManager chrony avahi-daemon systemd-resolved ceralive-hostname; do
    if [[ -n "$(find_first "${svc}.service" -type l -- \
                  "${admin_units}" "${vendor_units}")" \
       || -n "$(find_first "${svc}.service" -- "${admin_units}")" ]]; then
      :
    else
      svc_missing+=("${svc}")
    fi
  done
  if (( ${#svc_missing[@]} == 0 )); then
    pass "all required services enabled (NetworkManager/ModemManager/chrony/avahi-daemon/systemd-resolved/ceralive-hostname)"
  else
    fail "service(s) not enabled: ${svc_missing[*]}"
  fi

  # ssh.service enablement is image-kind-gated (PR #60 / Todo-42): a production
  # image (CERALIVE_DEBUG_IMAGE != 1) ships ssh NOT enabled — the operator turns
  # SSH on from CeraUI — while a lab debug image (=1) keeps it enabled by default.
  # configure_ssh_enablement() actively `systemctl disable ssh.service`s on
  # production, so assert the correct per-kind invariant rather than a blanket
  # "ssh enabled" (which regressed here once #60 landed disabled-by-default).
  local ssh_enabled=0
  if [[ -n "$(find_first ssh.service -type l -- "${admin_units}")" ]]; then
    ssh_enabled=1
  fi
  if [[ "${CERALIVE_DEBUG_IMAGE:-0}" == "1" ]]; then
    if (( ssh_enabled == 1 )); then
      pass "lab debug image: ssh.service enabled by default"
    else
      fail "lab debug image: ssh.service expected enabled but is not"
    fi
  elif (( ssh_enabled == 0 )); then
    pass "production image: ssh.service NOT enabled by default (operator enables via CeraUI) — Todo-42/PR#60"
  else
    fail "production image: ssh.service is enabled but MUST be disabled-by-default — Todo-42/PR#60"
  fi
  if [[ -n "${PARITY_INPUT[${PARITY_UNIT}]:-}" ]]; then
    if [[ "${PARITY_EXECSTART}" == /* ]] && image_executable_file "${PARITY_INPUT[${PARITY_EXECSTART}]:-}"; then
      pass "ceralive.service ExecStart target exists and is executable (${PARITY_EXECSTART})"
    else
      fail "ceralive.service ExecStart target missing/not executable: ${PARITY_EXECSTART:-<empty>}"
    fi
    local wants="${PARITY_INPUT[${PARITY_WANTS}]:-}"
    if [[ -d "${wants}" && -L "${wants}/ceralive.service" ]]; then
      pass "ceralive.service enabled for multi-user boot"
    else
      fail "ceralive.service is not enabled for multi-user boot"
    fi
  else
    warn "ceralive.service absent — first-party CeraUI package not installed"
  fi

  # ---- D. RETIRED SRTLA SOURCE-POLICY ROUTING ----
  # Inverted from a presence check: the layer is retired (evidence/todo38.md).
  # Bonding pins egress per link with SO_BINDTODEVICE, and on the shipped edge
  # kernel `ip rule` is unsupported, so these assets could only mis-route.
  log_info "--- D. retired SRTLA source-policy routing (must be absent) ---"
  local tables="${PARITY_INPUT[${PARITY_RT_TABLES}]:-}" tables_rc=1
  if [[ -n "${tables}" ]]; then
    if [[ -f "${tables}" ]]; then
      tables_rc=0
      grep -qE '^1(0[0-7]|2[0-4])[[:space:]]+(modem|wlan)[0-7]' "${tables}" || tables_rc=$?
    else
      tables_rc=2
    fi
  fi
  if (( tables_rc == 0 )); then
    fail "rt_tables still reserves the retired SRTLA bonding tables"
  elif (( tables_rc == 1 )); then
    pass "rt_tables carries no retired SRTLA bonding tables"
  else
    fail "rt_tables present but not a readable regular file"
  fi
  if [[ -n "${PARITY_INPUT[${PARITY_DHCP_HOOK}]:-}" ]]; then
    fail "retired dhclient SRTLA source-routing hook is present"
  else
    pass "dhclient SRTLA source-routing hook absent"
  fi
  if [[ -n "${PARITY_INPUT[${PARITY_NM_HOOK}]:-}" ]]; then
    fail "retired NetworkManager SRTLA wifi-routing dispatcher is present"
  else
    pass "NetworkManager SRTLA wifi-routing dispatcher absent"
  fi

  # ---- E. UDEV + APT ----
  log_info "--- E. udev rules + apt sources ---"
  if [[ -f "${PARITY_INPUT[${PARITY_HARDWARE_RULE}]:-}" ]]; then
    pass "udev hardware-access rules present"
  else
    fail "udev hardware-access rules missing"
  fi
  if [[ -f "${PARITY_INPUT[${PARITY_APT}/debian.sources]:-}" ]]; then
    pass "deb822 Debian apt sources present"
  else
    fail "deb822 Debian apt sources missing"
  fi
  if [[ -f "${PARITY_INPUT[${PARITY_APT}/ceralive.sources]:-}" ]]; then
    pass "apt.ceralive.tv repository configured"
  else
    fail "apt.ceralive.tv repository missing"
  fi
  # The build-time Armbian pool must NOT leak into the final image.
  if [[ -f "${PARITY_INPUT[${PARITY_APT}/armbian.sources]:-}" ]]; then
    fail "build-time Armbian pool leaked into the final image apt config"
  else
    pass "no build-time Armbian pool in final image (clean apt config)"
  fi
  # udev resolves rules by BASENAME and /etc wins over /usr/lib, so an image-owned
  # /etc file sharing a packaged basename replaces the packaged rules entirely —
  # while dpkg keeps reporting them installed and intact. No dpkg check can see it.
  local shadowed
  if shadowed="$(udev_shadow_scan_input parity_input_path "${PARITY_UDEV_ADMIN_FILES[@]}")"; then
    pass "no packaged udev rules file is shadowed by an image-owned /etc/udev/rules.d basename"
  else
    fail "shadowed udev rule basename(s): $(tr '\n' '; ' <<<"${shadowed}")"
  fi
  local ownership
  if ownership="$(modem_support_ownership_violations "${root}" "${PARITY_MODEM_LEDGER}" \
      parity_input_path "${PARITY_DPKG_LISTS[@]}")"; then
    pass "every present modem-support file has exactly one owner (no orphans, no double ownership)"
  else
    case "$?" in
      2) fail "cannot verify modem-support ownership inventory" ;;
      *) fail "modem-support ownership violation(s): $(tr '\n' '; ' <<<"${ownership}")" ;;
    esac
  fi

  # ---- F. INTERFACE NAMING ----
  log_info "--- F. deterministic interface naming (.link units) ---"
  if (( naming_available )); then
    check_interface_naming "${PARITY_INPUT[${PARITY_NETWORK}]}" "${manifest}"
  fi

  # ---- summary ----
  log_info "=== parity summary: ${PASS} pass / ${WARN} warn / ${FAIL} fail ==="
  if (( FAIL > 0 )); then
    log_error "PARITY FAILED (${FAIL} hard failure(s))"
    return 1
  fi
  if (( WARN > 0 )); then
    log_warn "parity OK with ${WARN} warning(s); see WARN lines above"
  fi
  log_success "PARITY OK"
  return 0
}

main "$@"
