#!/usr/bin/env bash
#
# udev-rule-basename-shadow.test.sh — no image-owned /etc/udev/rules.d file may
# share a BASENAME with a packaged /usr/lib/udev/rules.d file.
#
# WHY THIS IS ITS OWN GATE. udev resolves rules by basename across its whole
# search path and the /etc tier wins outright, so a collision replaces the
# packaged rules completely — and it does so INVISIBLY to package tooling:
# `dpkg -S` on the packaged path still names ceralive-modem-support and
# `dpkg --verify` still passes, because the packaged file is present and
# byte-intact. It is simply never read. No dpkg check can catch this class, which
# is why the property is asserted structurally here and against a real emitted
# rootfs by lib/parity-check.sh §E.
#
# The negative leg is the point of the file: it injects a real collision into a
# fixture rootfs and requires the SHIPPED scan to reject it, so a check that
# stopped firing fails this suite instead of the fleet.
#
# Profile: contract-test (docs/shell-profiles.md) — collect, then own the exit code.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"

# shellcheck source=tests/lib/assertions.sh
source "${HERE}/lib/assertions.sh"
# shellcheck source=lib/shared/parity-inputs.sh
source "${PIPELINE_DIR}/lib/shared/parity-inputs.sh"
# shellcheck source=tests/manifest-helpers.bash
source "${HERE}/manifest-helpers.bash"

LEDGER="${PIPELINE_DIR}/manifests/modem-support-ownership.txt"
PARITY="${PIPELINE_DIR}/lib/parity-check.sh"
COMMON_SH="${PIPELINE_DIR}/lib/common.sh"

# Every tracked writer that can create a file under /etc/udev/rules.d. Listed
# EXPLICITLY rather than globbed, for the same reason postinst-lib.sh lists its
# modules explicitly: a writer that is renamed or dropped must fail loudly here
# instead of quietly leaving the scan with nothing to read.
UDEV_WRITERS=(
  "mkosi/customize/udev.sh"
  "mkosi/customize/quirks.sh"
  "mkosi/customize/postinst.d/hardware.sh"
  "mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
)

WORK="$(mktemp -d "${TMPDIR:-/tmp}/udev-shadow.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

echo "== udev rule basename shadow =="

# --- 1. every declared writer exists (non-vacuity of the scan below) ----------
writer_paths=()
for w in "${UDEV_WRITERS[@]}"; do
  if [[ -f "${PIPELINE_DIR}/${w}" ]]; then
    writer_paths+=("${PIPELINE_DIR}/${w}")
    ok "udev writer present: ${w}"
  else
    bad "declared udev writer is missing: ${w}"
  fi
done

# --- 2. image-owned basenames, read from the WRITERS (not from the ledger) ----
# Deriving these from the ledger would make the next assertion circular: a writer
# that started emitting an unledgered colliding basename has to be catchable.
#
# Matching a full `/etc/udev/rules.d/<name>.rules` literal is NOT enough — the
# slot-UID generator composes its path from a `${rules_dir}` variable so the
# directory and the basename never appear on one line, and a literal-path scan
# silently misses it. These four writers only ever write into the admin tier, so
# every `.rules` basename they name is image-owned. Comment lines are stripped
# first so prose naming the PACKAGED file cannot read as a collision.
image_basenames="$(sed -e 's/#.*//' "${writer_paths[@]}" 2>/dev/null \
  | grep -oE '[A-Za-z0-9._+-]+\.rules' | sort -u)"
if [[ -n "${image_basenames}" ]]; then
  ok "image-owned /etc/udev/rules.d basenames discovered: $(tr '\n' ' ' <<<"${image_basenames}")"
else
  bad "no /etc/udev/rules.d basename found in any writer — the scan would pass vacuously"
fi

# --- 3. packaged basenames, read from the ownership ledger --------------------
packaged_basenames="$(modem_support_ledger_rows "${LEDGER}" \
  | awk -F'\t' -v owner="${MODEM_SUPPORT_OWNER_PACKAGE}" \
      '$1 == owner && $2 ~ /^\/usr\/lib\/udev\/rules\.d\// { n = split($2, p, "/"); print p[n] }' \
  | sort -u)"
if [[ -n "${packaged_basenames}" ]]; then
  ok "packaged /usr/lib/udev/rules.d basenames declared: $(tr '\n' ' ' <<<"${packaged_basenames}")"
else
  bad "the ownership ledger declares no packaged udev rules file — nothing to shadow, check would be vacuous"
fi

# --- 4. THE PROPERTY: the two sets are disjoint -------------------------------
collisions="$(comm -12 <(printf '%s\n' "${image_basenames}") <(printf '%s\n' "${packaged_basenames}"))"
if [[ -z "${collisions}" ]]; then
  ok "no packaged udev basename is shadowed by an image-owned /etc/udev/rules.d file"
else
  bad "SHADOWED basename(s): $(tr '\n' ' ' <<<"${collisions}") — the packaged rules would never be read"
fi

# --- 5. every image basename a writer emits is declared in the ledger ---------
while IFS= read -r base; do
  [[ -n "${base}" ]] || continue
  if modem_support_ledger_rows "${LEDGER}" \
      | awk -F'\t' -v owner="${MODEM_SUPPORT_OWNER_IMAGE}" -v p="/etc/udev/rules.d/${base}" \
        '$1 == owner && $2 == p { found = 1 } END { exit found ? 0 : 1 }'; then
    ok "ledger declares image-owned ${base}"
  else
    bad "writer emits /etc/udev/rules.d/${base} but the ownership ledger does not declare it"
  fi
done <<<"${image_basenames}"

# --- 6. POSITIVE: the shipped scan clears a rootfs modelled on the real one ---
clean="${WORK}/clean"
mkdir -p "${clean}/etc/udev/rules.d" "${clean}/usr/lib/udev/rules.d"
while IFS= read -r base; do
  [[ -n "${base}" ]] && printf '# image-owned\n' >"${clean}/etc/udev/rules.d/${base}"
done <<<"${image_basenames}"
while IFS= read -r base; do
  [[ -n "${base}" ]] && printf '# packaged\n' >"${clean}/usr/lib/udev/rules.d/${base}"
done <<<"${packaged_basenames}"

if clean_out="$(udev_shadow_scan_rootfs "${clean}")"; then
  ok "shipped udev_shadow_scan_rootfs passes on the real basename set"
else
  bad "shipped scan reported a collision on the real basename set: ${clean_out}"
fi

# --- 7. NEGATIVE: inject a real collision; the SHIPPED scan must reject it -----
# This is what proves the check has teeth. The injected file is a byte-plausible
# generated override with the packaged basename — exactly the shape that makes the
# packaged rules unreadable while dpkg keeps reporting them as installed and intact.
victim="$(head -n1 <<<"${packaged_basenames}")"
dirty="${WORK}/dirty"
cp -a "${clean}" "${dirty}"
printf '# CERALIVE-GENERATED: modem-udev\n' >"${dirty}/etc/udev/rules.d/${victim}"

if dirty_out="$(udev_shadow_scan_rootfs "${dirty}")"; then
  bad "NON-VACUITY FAILED — the shipped scan accepted an injected /etc/udev/rules.d/${victim} shadowing the packaged file"
else
  ok "shipped scan REJECTS an injected collision on ${victim}"
  if grep -qF "${victim}" <<<"${dirty_out}"; then
    ok "the rejection names the shadowed basename (${victim})"
  else
    bad "the rejection did not name the shadowed basename: ${dirty_out}"
  fi
  if grep -qF "${dirty}/usr/lib/udev/rules.d/${victim}" <<<"${dirty_out}"; then
    ok "the rejection names the packaged file being shadowed"
  else
    bad "the rejection did not name the packaged path: ${dirty_out}"
  fi
fi

# --- 8. a deliberate SYMLINK from the admin tier is not a collision -----------
# Pointing /etc at the packaged file is how an operator pins precedence on
# purpose; treating it as a shadow would make the honest form unusable.
linked="${WORK}/linked"
cp -a "${clean}" "${linked}"
ln -sf "/usr/lib/udev/rules.d/${victim}" "${linked}/etc/udev/rules.d/${victim}"
if udev_shadow_scan_rootfs "${linked}" >/dev/null; then
  ok "an /etc symlink to the packaged rules file is not reported as a shadow"
else
  bad "an /etc symlink to the packaged rules file was wrongly reported as a shadow"
fi

# --- 9. the actual parity gate must refuse a rootfs on this property alone ---
rootfs="${WORK}/parity-rootfs"
if make_parity_rootfs "${rootfs}"; then
  printf 'Package: libsrt1.5-ceralive\nStatus: install ok installed\n\n' >>"${rootfs}/var/lib/dpkg/status"
  board="${PIPELINE_DIR}/manifests/boards/rock-5b-plus.yaml"
  if gate_out="$(env CERALIVE_DEBUG_IMAGE=0 "${PARITY}" "${rootfs}" "${board}" 2>&1)" &&
      [[ "${gate_out}" == *'PARITY OK'* ]]; then
    ok "real parity gate accepts the clean rootfs"
  else
    bad "real parity gate did not accept the clean rootfs: ${gate_out}"
  fi
  basename=42-gate-shadow.rules
  mkdir -p "${rootfs}/usr/lib/udev/rules.d"
  : >"${rootfs}/etc/udev/rules.d/${basename}"
  : >"${rootfs}/usr/lib/udev/rules.d/${basename}"
  rc=0; gate_out="$(env CERALIVE_DEBUG_IMAGE=0 "${PARITY}" "${rootfs}" "${board}" 2>&1)" || rc=$?
  if [[ "${rc}" == 1 && "${gate_out}" == *"shadowed udev rule basename(s): ${basename}"* &&
      "${gate_out}" != *'PARITY OK'* ]]; then
    ok "real parity gate refuses the duplicate admin and vendor basename"
  else
    bad "real parity gate did not refuse the duplicate basename (rc=${rc}): ${gate_out}"
  fi
else
  bad "could not construct the real parity gate's rootfs fixture"
fi

# --- 10. the same legs through the production shared collector and scanner ----
shared_scan() { # <rootfs> — rc 0 clean, 1 shadowed, 2 inputs unresolvable
  local PARITY_PROBES
  PARITY_PROBES="$(parity_probe_list)" || return 2
  parity_prepare_inputs "$1" || return 2
  udev_shadow_scan_input parity_input_path "${PARITY_UDEV_ADMIN_FILES[@]}"
}

rc=0; shared_out="$(shared_scan "${clean}")" || rc=$?
if (( rc == 0 )); then
  ok "shared-input scan passes on the real basename set"
else
  bad "shared-input scan did not pass the real basename set (rc=${rc}): ${shared_out}"
fi

rc=0; shared_out="$(shared_scan "${dirty}")" || rc=$?
if (( rc == 1 )); then
  ok "shared-input scan REJECTS an injected collision on ${victim}"
else
  bad "NON-VACUITY FAILED — shared-input scan returned rc=${rc} for an injected /etc/udev/rules.d/${victim}: ${shared_out}"
fi
if grep -qF "${victim}"$'\t'"${dirty}/etc/udev/rules.d/${victim}"$'\t' <<<"${shared_out}"; then
  ok "the shared-input rejection names the shadowed basename and the admin file"
else
  bad "the shared-input rejection did not name ${victim} and its admin file: ${shared_out}"
fi
if grep -qF $'\t'"/usr/lib/udev/rules.d/${victim}" <<<"${shared_out}"; then
  ok "the shared-input rejection names the packaged image path being shadowed"
else
  bad "the shared-input rejection did not name /usr/lib/udev/rules.d/${victim}: ${shared_out}"
fi

rc=0; shared_out="$(shared_scan "${linked}")" || rc=$?
if (( rc == 0 )); then
  ok "shared-input scan does not report an /etc symlink to the packaged rules file"
else
  bad "shared-input scan wrongly reported an /etc symlink as a shadow (rc=${rc}): ${shared_out}"
fi

# An absolute link inside the image names an image path, not a host one. The
# packaged rule exists only behind such a link, so only an image-rooted read of
# it can see the collision.
rooted="${WORK}/rooted"
cp -a "${dirty}" "${rooted}"
mkdir "${rooted}/vendor-rules"
mv "${rooted}/usr/lib/udev/rules.d/${victim}" "${rooted}/vendor-rules/${victim}"
ln -s "/vendor-rules/${victim}" "${rooted}/usr/lib/udev/rules.d/${victim}"
rc=0; shared_out="$(shared_scan "${rooted}")" || rc=$?
if (( rc == 1 )) && grep -qF "${victim}" <<<"${shared_out}"; then
  ok "shared-input scan resolves an image-absolute packaged link and REJECTS the collision"
else
  bad "shared-input scan missed a collision behind an image-absolute packaged link (rc=${rc}): ${shared_out}"
fi

# --- 11. awkward basenames: the one-argument scan is unchanged ---------------
# Every name below shadows a packaged file of the same name. The one-argument
# scan keeps its newline-delimited listing, so a basename with an embedded
# newline is not matched there; that is its existing behavior and must not move.
# Filename eligibility in the shared-input scan is tested separately below.
awkward=('with space.rules' '-leading-dash.rules' 'glob*[x].rules' 'back\slash.rules'
  '.hidden.rules' 'semi;colon #hash.rules' $'tab\there.rules' $'\xff-byte.rules'
  $'42-foo\nbar.rules')
odd="${WORK}/awkward"
for name in "${awkward[@]}"; do
  rm -rf -- "${odd}"
  mkdir -p "${odd}/etc/udev/rules.d" "${odd}/usr/lib/udev/rules.d"
  : >"${odd}/etc/udev/rules.d/${name}"
  : >"${odd}/usr/lib/udev/rules.d/${name}"
  printf -v shown '%q' "${name}"
  row="${name}"$'\t'"${odd}/etc/udev/rules.d/${name}"$'\t'

  want_rc=1 want_out="${row}${odd}/usr/lib/udev/rules.d/${name}"
  if [[ "${name}" == *$'\n'* ]]; then want_rc=0 want_out=''; fi
  rc=0; odd_out="$(udev_shadow_scan_rootfs "${odd}")" || rc=$?
  if [[ "${rc}" == "${want_rc}" && "${odd_out}" == "${want_out}" ]]; then
    ok "one-argument scan keeps its result for ${shown} (rc=${rc})"
  else
    bad "one-argument scan changed for ${shown}: rc=${rc} (want ${want_rc}), output: ${odd_out}"
  fi
done

# --- 12. filename selection and the image-vs-package collision contract ----
# These per-name expectations come from udev, not from the guard's glob.
# Eligible names are read in either tier; /etc wins when both have the name.
# An eligible name in only one tier must not be reported as a collision.
odd="${WORK}/selection"
mkdir -p "${odd}/etc/udev/rules.d" "${odd}/usr/lib/udev/rules.d"
while read -r eligible encoded; do
  printf -v name '%b' "${encoded}"
  printf -v shown '%q' "${name}"
  for placement in admin vendor both; do
    admin="${odd}/etc/udev/rules.d/${name}"
    vendor="${odd}/usr/lib/udev/rules.d/${name}"
    rm -f -- "${admin}" "${vendor}"
    if [[ "${placement}" != vendor ]]; then : >"${admin}"; fi
    if [[ "${placement}" != admin ]]; then : >"${vendor}"; fi
    want_rc=0 want_out=''
    if [[ "${placement}" == both && "${eligible}" == yes ]]; then
      want_rc=1 want_out="${name}"$'\t'"${admin}"$'\t'"/usr/lib/udev/rules.d/${name}"
    fi
    rc=0; odd_out="$(shared_scan "${odd}")" || rc=$?
    if [[ "${rc}" == "${want_rc}" && "${odd_out}" == "${want_out}" ]]; then
      ok "shared-input scan ${placement} ${shown} (rc=${rc})"
    else
      bad "shared-input scan ${placement} ${shown}: rc=${rc} (want ${want_rc}), output: ${odd_out}"
    fi
  done
  rm -f -- "${admin}" "${vendor}"
done <<'CASES'
yes 42-real.rules
yes 42-double-dot..rules
yes with space.rules
yes 42-trailing-space .rules
yes -leading-dash.rules
yes glob*[x].rules
yes glob*[x]?.rules
yes back\\slash.rules
yes semi;colon #hash.rules
yes tab\there.rules
yes \xff-byte.rules
yes café-网.rules
yes \n42-leading.rules
yes 42-foo\nbar.rules
yes 42-before-suffix\n.rules
no 42-after-suffix.rules\n
no .hidden.rules
no .ignored\nextra.rules
no .rules
no 42-trailing-dot.rules.
no 42-no-extension
no 42-wrong-extension.RULES
no 42-backup.rules~
no 42-wrong-extension.rules.bak
CASES

printf '\n== udev rule basename shadow: %d passed, %d failed ==\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
