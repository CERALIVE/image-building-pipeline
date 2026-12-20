#!/usr/bin/env bash
# Exercise parity input resolution through direct, STATIC discovery and stub-SSH LIVE.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
# shellcheck source=tests/lib/parity-fixture.bash
source "${HERE}/lib/parity-fixture.bash"

# Model a completed producer whose asynchronous status is already gone at
# EOF. Drain only this isolated shell's children, not the test runner's.
inventory_after_reap() (
  # shellcheck source=lib/shared/parity-inputs.sh
  source "${PIPELINE_DIR}/lib/shared/parity-inputs.sh"
  local -a entries=()
  local rc=0 last=off pipe=off
  if [[ "$2" == on ]]; then shopt -s lastpipe; else shopt -u lastpipe; fi
  if [[ "$3" == on ]]; then set -o pipefail; else set +o pipefail; fi
  mapfile() { builtin mapfile "$@" && wait; }
  emit_paths() { printf 'first.list\0two\nlines.list\0'; return "$1"; }
  parity_read_inventory entries emit_paths "$1" || rc=$?
  if shopt -q lastpipe; then last=on; fi
  if [[ -o pipefail ]]; then pipe=on; fi
  printf 'restored lastpipe=%s pipefail=%s\n' "${last}" "${pipe}"
  [[ "${#entries[@]}" == 2 && "${entries[0]}" == first.list && "${entries[1]}" == $'two\nlines.list' ]] || return 99
  return "${rc}"
)
for lastpipe in on off; do
  for pipefail in on off; do
    options="restored lastpipe=${lastpipe} pipefail=${pipefail}"
    expect 'complete inventory survives child reaping' 0 "${options}" inventory_after_reap 0 "${lastpipe}" "${pipefail}"
    expect 'partial inventory still fails after child reaping' 23 "${options}" inventory_after_reap 23 "${lastpipe}" "${pipefail}"
  done
done

prepare_parity_smoke_fixture
write_legacy 'Type=wlan'
mv -- "${legacy}" "${WORK}/legacy-fallback"
modem_asset=/usr/share/usb_modeswitch/12d1:1f01
printf '%s\n' "${modem_asset}" >>"${root}/var/lib/dpkg/info/ceralive-modem-support.list"

# Exercise file and directory inputs against the same five entry points.
# Put targets outside the old transfer set, including a multi-hop path with
# an intermediate symlink and "..". Corrupt the target, not the link, when
# the target is usable; otherwise inject an independent defect.
matrix_defect() {
  case "$1" in
    naming) cp "${WORK}/legacy-fallback" "$2/10-ceralive-wlan0.link" ;;
    ledger|info) printf '%s\n' "${modem_asset}" >"$3/second-owner.list" ;;
    status) : >"$2" ;;
    exec) chmod 0644 "$2" ;;
    vendor) rm "$2/multi-user.target.wants/chrony.service" ;;
    routing) printf '104 wlan0\n' >"$2" ;;
    udev) : >"$2/${modem_rule##*/}" ;;
    apt) : >"$2/armbian.sources" ;;
    *) return 1 ;;
  esac
}

matrix_links() {
  local category="$1" path="$2" defect="$3" kind entry target result diagnostic info_dir parent required
  for kind in regular relative absolute chain dangling loop escape wrong-type; do
    cp -a "${WORK}/symlink-baseline" "${root}"
    entry="${root}${path}"
    target="${entry}"
    info_dir="${root}/var/lib/dpkg/info"
    result=0 diagnostic=''
    required='required parity input'
    case "${category}" in
      naming) required='naming directory' ;;
      status) required='dpkg status' ;;
      exec) required='ExecStart target missing/not executable' ;;
      routing) required='rt_tables' ;;
    esac
    mkdir -p "${root}/parity-targets/branch"
    if [[ "${kind}" != regular ]]; then
      target="${root}/parity-targets/backing file"
      mv -- "${entry}" "${target}"
      parent="$(realpath --relative-to="$(dirname "${entry}")" "${root}")"
      case "${kind}" in
        relative) ln -s "${parent}/parity-targets/backing file" "${entry}" ;;
        absolute) ln -s '/parity-targets/backing file' "${entry}" ;;
        chain)
          ln -s branch "${root}/parity-targets/hop"
          ln -s "${parent}/parity-targets/hop/../backing file" "${entry}" ;;
        dangling)
          ln -s /parity-targets/absent "${entry}"
          case "${category}" in
            ledger|routing) ;;
            *) result=1 diagnostic="${required}" ;;
          esac ;;
        loop)
          ln -s /parity-targets/loop "${entry}"
          ln -s loop "${root}/parity-targets/loop"
          result=1 diagnostic='symlink loop' ;;
        escape)
          ln -s "${parent}/../outside-target" "${entry}"
          result=1 diagnostic='escapes rootfs' ;;
        wrong-type)
          if [[ -d "${target}" ]]; then
            : >"${root}/parity-targets/other"
          else
            mkdir "${root}/parity-targets/other"
          fi
          ln -s /parity-targets/other "${entry}"
          case "${category}" in
            ledger) ;;
            *) result=1 diagnostic="${required}" ;;
          esac ;;
      esac
    fi
    if [[ "${category}" == info ]]; then info_dir="${target}"; fi
    matrix_case "${category}-${kind}-clean" "${result}" "${diagnostic}"
    case "${kind}" in
      regular|relative|absolute|chain) matrix_defect "${category}" "${target}" "${info_dir}" ;;
      wrong-type)
        if [[ "${category}" == ledger ]]; then
          matrix_defect ledger "${target}" "${info_dir}"
        elif [[ "${category}" == apt ]]; then
          write_legacy 'Type=wlan'
        else
          : >"${root}/etc/apt/sources.list.d/armbian.sources"
        fi ;;
      *)
        if [[ "${category}" == apt || "${category}" == status ]]; then
          write_legacy 'Type=wlan'
        else
          : >"${root}/etc/apt/sources.list.d/armbian.sources"
        fi ;;
    esac
    if [[ "${result}" == 0 ]]; then
      diagnostic="${defect}"
      if [[ "${kind}" == dangling ]]; then diagnostic='Armbian pool leaked'; fi
    fi
    matrix_case "${category}-${kind}-defective" 1 "${diagnostic}"
    rm -rf -- "${root}"
  done
}

mkdir -p "${root}${modem_asset%/*}" "${root}/usr/lib/systemd/system/multi-user.target.wants"
: >"${root}${modem_asset}"
ln -s /unused-chrony-unit "${root}/usr/lib/systemd/system/multi-user.target.wants/chrony.service"
rm "${root}/etc/systemd/system/chrony.service"
mv "${root}" "${WORK}/symlink-baseline"
: >"${WORK}/outside-target"
matrix_links naming /etc/systemd/network 'unexpected naming entry: 10-ceralive-wlan0.link'
matrix_links ledger "${modem_asset}" "DOUBLE OWNERSHIP — ${modem_asset}"
matrix_links status /var/lib/dpkg/status 'Debian packages MISSING'
matrix_links info /var/lib/dpkg/info "DOUBLE OWNERSHIP — ${modem_asset}"
matrix_links exec /opt/ceralive/app 'ExecStart target missing/not executable'
matrix_links vendor /usr/lib/systemd/system 'service(s) not enabled: chrony'
matrix_links routing /etc/iproute2/rt_tables 'rt_tables still reserves'
matrix_links udev /etc/udev/rules.d 'shadowed udev rule basename(s)'
matrix_links apt /etc/apt/sources.list.d 'Armbian pool leaked'

# Directory inventories alone cannot make these leaf links work. Keep their
# basenames (especially the dpkg package name) while reading the backing nodes.
cp -a "${WORK}/symlink-baseline" "${root}"
mkdir "${root}/parity-targets"
for leaf in /etc/passwd /usr/bin/sudo /etc/systemd/system/ceralive.service \
    /var/lib/dpkg/info/ceralive-modem-support.list \
    /etc/udev/rules.d/99-ceralive-hardware.rules \
    /etc/apt/sources.list.d/debian.sources "${modem_rule}"; do
  mv -- "${root}${leaf}" "${root}/parity-targets/${leaf##*/}"
  ln -s "/parity-targets/${leaf##*/}" "${root}${leaf}"
done
matrix_case linked-leaves 0 ''
printf '%s\n' "${modem_asset}" >"${root}/parity-targets/collision.list"
ln -s /parity-targets/collision.list "${root}/var/lib/dpkg/info/second-owner.list"
matrix_case linked-leaves-double-ownership 1 "DOUBLE OWNERSHIP — ${modem_asset}"
rm -- "${root}/var/lib/dpkg/info/second-owner.list"
: >"${root}/etc/udev/rules.d/${modem_rule##*/}"
matrix_case linked-packaged-rule-shadow 1 'shadowed udev rule basename(s)'
rm -- "${root}/etc/udev/rules.d/${modem_rule##*/}"
for rule in $'.ignored\nextra.rules' $'42-real\nextra.rules'; do
  : >"${root}/etc/udev/rules.d/${rule}"
  ln -s -- "${rule}" "${root}/usr/lib/udev/rules.d/${rule}"
  case "${rule}" in
    .*) matrix_case hidden-packaged-rule-loop 0 '' ;;
    *) matrix_case visible-packaged-rule-loop 1 'symlink loop' ;;
  esac
  rm -- "${root}/etc/udev/rules.d/${rule}" "${root}/usr/lib/udev/rules.d/${rule}"
done
rm -- "${root}/parity-targets/debian.sources"
matrix_case dangling-deb822-source 1 'deb822 Debian apt sources missing'
mv -- "${root}/parity-targets/99-ceralive-hardware.rules" "${root}/parity-targets/debian.sources"
matrix_case dangling-hardware-rule 1 'udev hardware-access rules missing'

# ".." after a link climbs from the link's physical target, so the status here
# is physical/status. A lexical collapse would read lexical/status instead.
rm -rf -- "${root}"
cp -a "${WORK}/symlink-baseline" "${root}"
mkdir -p "${root}/parity-targets/physical/dir" "${root}/parity-targets/lexical"
ln -s /parity-targets/physical/dir "${root}/parity-targets/lexical/via"
mv -- "${status}" "${root}/parity-targets/physical/status"
: >"${root}/parity-targets/lexical/status"
ln -s /parity-targets/lexical/via/../status "${status}"
matrix_case physical-dotdot-clean 0 ''
mv -- "${root}/parity-targets/physical/status" "${root}/parity-targets/lexical/status"
: >"${root}/parity-targets/physical/status"
matrix_case physical-dotdot-defective 1 'Debian packages MISSING'

parity_test_summary 'parity-input-links'
