# shellcheck shell=bash

stage_provision_units() {
  local root="$1" layer path target
  local -a layers=("${RUNTIME}/../mkosi.skeleton" "${RUNTIME}/../mkosi.extra") paths=()
  for layer in base platform runtime app; do
    layers+=("${RUNTIME}/../mkosi.images/${layer}/mkosi.skeleton"
             "${RUNTIME}/../mkosi.images/${layer}/mkosi.extra")
    if [[ "${layer}" == runtime ]]; then layers+=(install); fi
  done
  IFS=: read -ra paths <<<"${PROVISION_UNIT_PATH}"
  paths+=(/etc/systemd/system-preset /run/systemd/system-preset
          /usr/local/lib/systemd/system-preset /usr/lib/systemd/system-preset)
  for layer in "${layers[@]}"; do
    if [[ "${layer}" == install ]]; then
      install_provision_units "${root}" "${RUNTIME}" || return 1
      continue
    fi
    for path in /lib/systemd/system /lib/systemd/system-preset "${paths[@]}"; do
      [[ -d "${layer}${path}" ]] || continue
      target="${root}${path}"
      if [[ "${path}" == /lib/* ]]; then target="${root}/usr${path}"; fi
      mkdir -p "${target}" && cp -a "${layer}${path}/." "${target}/" || return 1
    done
  done
  stage_provision_peers "${root}"
}

install_provision_units() {
  local root="$1" source="$2" unit
  for unit in ceralive-provision.service ceralive-provision-connect.service ceralive-portal.socket \
      ceralive-portal@.service; do
    install -D -m 0644 "${source}/${unit}" "${root}/etc/systemd/system/${unit}" || return 1
  done
}

stage_provision_peers() {
  local root="$1" target unit
  mkdir -p "${root}/usr/lib" || return 1
  ln -s usr/lib "${root}/lib" || return 1
  # The verifier dumps effective graph edges only when the peers can be loaded.
  target="${root}/usr/lib/systemd/system"
  mkdir -p "${target}" || return 1
  for unit in basic.target sysinit.target sockets.target shutdown.target multi-user.target \
      NetworkManager.service ceralive-migrate-data.service ceralive.service; do
    if [[ ! -e "${target}/${unit}" && ! -L "${target}/${unit}" ]]; then
      printf '[Unit]\nDescription=Fixture %s\nDefaultDependencies=no\n' "${unit}" >"${target}/${unit}" || return 1
      if [[ "${unit}" == *.service ]]; then
        printf '[Service]\nType=oneshot\nRemainAfterExit=yes\nExecStart=/usr/bin/true\n' >>"${target}/${unit}" || return 1
      fi
    fi
  done
  install -D -m 0755 /usr/bin/true "${root}/usr/bin/true" || return 1
  install -D -m 0755 "${PROVISION}" "${root}/usr/local/sbin/ceralive-provision" &&
    install -D -m 0755 "${RUNTIME}/ceralive-portal.sh" "${root}/usr/local/sbin/ceralive-portal"
}

# Match the system unit paths in systemd.unit(5), including paths the verifier
# would normally replace with its own generated directories.
PROVISION_UNIT_PATH=/etc/systemd/system.control:/run/systemd/system.control:/run/systemd/transient:/run/systemd/generator.early:/etc/systemd/system:/etc/systemd/system.attached:/run/systemd/system:/run/systemd/system.attached:/run/systemd/generator:/usr/local/lib/systemd/system:/usr/lib/systemd/system:/run/systemd/generator.late
PROVISION_HANDLER=ceralive-portal@0-192.168.42.1:80-192.168.42.2:50000.service

provision_systemd() {
  env -i PATH=/usr/bin:/bin LC_ALL=C TERM=dumb TMPDIR="${SANDBOX}" \
    SYSTEMD_LOG_LEVEL=debug SYSTEMD_LOG_COLOR=0 SYSTEMD_UNIT_PATH="${PROVISION_UNIT_PATH}" \
    SYSTEMD_ENVIRONMENT_GENERATOR_PATH= SYSTEMD_GENERATOR_PATH= "$@"
}

provision_unit_block() {
  awk -v name="$1" '
    /^[[:space:]]*[^[:alnum:][:space:]]+ Unit / {active = ($NF == name ":"); next}
    active {print}
  ' <<<"$2"
}

provision_unit_command() {
  awk -v label="$1:" '
    $NF == label { command = 1; next }
    command && /Command Line:/ { sub(/^[[:space:]]*Command Line:[[:space:]]*/, ""); print; next }
    { command = 0 }
  '
}

provision_install_snapshot() {
  local root="$1"
  find "${root}/etc/systemd/system" -type l -printf '%P -> %l\n' | LC_ALL=C sort
}

provision_verify() (
  local root="$1" name
  local -a inputs=() targets=(shutdown.target sockets.target multi-user.target)
  # Use an empty cwd so verify cannot prepend an unrelated unit directory.
  cd "${SANDBOX}" || return 1
  while IFS= read -r name; do
    case "${name}" in
      ceralive-provision.service|ceralive-portal.socket|ceralive-portal@.service|\
      "${PROVISION_HANDLER}"|shutdown.target|sockets.target|multi-user.target|*"@."*) continue ;;
      *:*) inputs+=("${root}/usr/bin/true:${name}") ;;
      *) inputs+=("${name}") ;;
    esac
  done < <(find "${root}"/{etc,run,usr/lib,usr/local/lib}/systemd -maxdepth 2 -mindepth 2 \
    \( -type f -o -type l -o -name 'ceralive-portal@*.service.d' \) -printf '%f\t%l\n' 2>/dev/null |
    LC_ALL=C awk -F '\t' '{ if ($1 ~ /^ceralive-portal@.+\.service\.d$/) sub(/\.d$/, "", $1) }
      $1 ~ /\.(service|socket|target|timer|path|mount|automount|slice|swap)$/ &&
      ($2 != "/dev/null" || $1 ~ /^ceralive-portal@.+\.service$/) && !seen[$1]++ {print $1}' |
    LC_ALL=C sort)
  # FILE:NAME handles the colons in the accepted connection name on older hosts.
  # Under --root the copied argument only supplies the name; the loader uses the staged paths.
  provision_systemd systemd-analyze --root="${root}" --man=no --generators=no \
    --recursive-errors=yes verify ceralive-provision.service ceralive-portal.socket \
    "${root}/usr/bin/true:${PROVISION_HANDLER}" "${inputs[@]}" "${targets[@]}"
)

provision_observables() {
  local root="$1" output="$2" mode links mode_root
  local -a opts=(--root="${root}" --no-reload)
  provision_systemd systemctl "${opts[@]}" enable ceralive-provision.service >"${output}/install.log" 2>&1 ||
    { cat "${output}/install.log" >&2; return 1; }
  links="$(provision_install_snapshot "${root}")" || return 1
  printf '%s\n' "${links}" >"${output}/installed"
  # Check both systemd first boot modes, which differ by distribution build.
  for mode in enable-only full; do
    mode_root="${output}/${mode}.root"
    cp -a "${root}" "${mode_root}" || return 1
    provision_systemd systemctl --root="${mode_root}" --no-reload --preset-mode="${mode}" preset-all >"${output}/${mode}.preset" 2>&1 ||
      { cat "${output}/${mode}.preset" >&2; return 1; }
    provision_install_snapshot "${mode_root}" >"${output}/${mode}.links" || return 1
    provision_verify "${mode_root}" >"${output}/${mode}.dump" 2>"${output}/${mode}.err" ||
      { tail -n 40 "${output}/${mode}.err" >&2; return 1; }
    LC_ALL=C awk -v handler="${PROVISION_HANDLER}" -f "${HERE}/lib/provision-observables.awk" \
      "${output}/${mode}.dump" | LC_ALL=C sort >"${output}/${mode}.observed" || return 1
  done
}

check_provision_unit_contracts() {
  local root="${SANDBOX}/unit-root" reference="${SANDBOX}/unit-reference"
  local actual="${SANDBOX}/actual" expected="${SANDBOX}/expected" kind status=0
  mkdir -p "${actual}" "${expected}" || return 1
  stage_provision_units "${root}" &&
    install_provision_units "${reference}" "${HERE}/fixtures/provision-units" &&
    stage_provision_peers "${reference}" || return 1
  provision_observables "${reference}" "${expected}" &&
    provision_observables "${root}" "${actual}" || return 1
  # Some systemd versions omit start limits from the native dump. Check
  # the installed declarations as well as the normalized runtime graph.
  local name
  for name in ceralive-provision{,-connect}.service; do
    awk -F= '/^StartLimitInterval(Sec)?=/ {limit=$2} END {exit !(limit=="0")}' \
      "${root}/etc/systemd/system/${name}" || {
        printf 'Unexpected start limit: %s\n' "$name" >&2
        status=1
      }
  done
  for kind in installed {enable-only,full}.{links,observed}; do
    diff -u --label "expected ${kind}" --label "effective ${kind}" \
      "${expected}/${kind}" "${actual}/${kind}" >&2 || status=1
  done
  provision_unit_block ceralive-provision.service "$(<"${actual}/full.dump")"
  return "${status}"
}
