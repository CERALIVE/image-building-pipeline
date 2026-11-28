# shellcheck shell=bash

stage_provision_units() {
  local root="$1" layer path target unit
  local -a layers=("${RUNTIME}/../mkosi.skeleton" "${RUNTIME}/../mkosi.extra") paths=()
  for layer in base platform runtime app; do
    layers+=("${RUNTIME}/../mkosi.images/${layer}/mkosi.skeleton"
             "${RUNTIME}/../mkosi.images/${layer}/mkosi.extra")
    if [[ "${layer}" == runtime ]]; then layers+=(install); fi
  done
  IFS=: read -ra paths <<<"${PROVISION_UNIT_PATH}"
  for layer in "${layers[@]}"; do
    if [[ "${layer}" == install ]]; then
      for unit in ceralive-provision.service ceralive-portal.socket ceralive-portal@.service; do
        install -D -m 0644 "${RUNTIME}/${unit}" "${root}/etc/systemd/system/${unit}" || return 1
      done
      continue
    fi
    for path in /lib/systemd/system "${paths[@]}"; do
      [[ -d "${layer}${path}" ]] || continue
      target="${root}${path}"
      if [[ "${path}" == /lib/systemd/system ]]; then target="${root}/usr/lib/systemd/system"; fi
      mkdir -p "${target}" && cp -a "${layer}${path}/." "${target}/" || return 1
    done
  done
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

provision_unit_properties() {
  local unit="$1" dump="$2" line
  shift 2
  for line; do
    if ! grep -qxF "$(printf '\t\t%s' "${line}")" <<<"${dump}"; then
      printf '%s: expected %s\n' "${unit}" "${line}" >&2
      return 1
    fi
  done
}

provision_unit_edges() {
  local unit="$1" dump="$2" edge
  while IFS= read -r edge; do
    case "${unit}:${edge}" in
      'ceralive-provision.service:After: NetworkManager.service'|\
      'ceralive-provision.service:After: ceralive-migrate-data.service'|\
      'ceralive-provision.service:After: -.mount'|\
      'ceralive-provision.service:Wants: NetworkManager.service'|\
      'ceralive-provision.service:RequiresMountsFor: /data'|\
      'ceralive-portal.socket:Before: sockets.target'|\
      'ceralive-portal.socket:BindsTo: sys-subsystem-net-devices-wlan0.device'|\
      'ceralive-portal.socket:After: sys-subsystem-net-devices-wlan0.device'|\
      'ceralive-portal@probe.service:After: system-ceralive\x2dportal.slice'|\
      'ceralive-portal@probe.service:Requires: system-ceralive\x2dportal.slice'|\
      *':After: basic.target'|*':After: sysinit.target'|*':Requires: sysinit.target'|\
      *':After: system.slice'|*':Requires: system.slice'|*':After: systemd-journald.socket'|\
      *':Before: shutdown.target'|*':Conflicts: shutdown.target') ;;
      *) printf '%s: unexpected relationship %s\n' "${unit}" "${edge}" >&2; return 1 ;;
    esac
  done < <(awk '$1 ~ /^(After|Before|Conflicts|Requires|Requisite|Wants|BindsTo|PartOf|Upholds|OnFailure|OnSuccess|JoinsNamespaceOf|RequiresMountsFor|WantsMountsFor):$/ {print $1, $2}' <<<"${dump}")
  grep -qE '^[[:space:]]*Before: shutdown\.target([[:space:]]|$)' <<<"${dump}" &&
    grep -qE '^[[:space:]]*Conflicts: shutdown\.target([[:space:]]|$)' <<<"${dump}"
}

check_provision_unit_contracts() {
  local root="${SANDBOX}/unit-root" dump unit block labels links line
  local -a names=(ceralive-provision.service ceralive-portal.socket ceralive-portal@probe.service)
  local -a common=('Unit Load State: loaded' 'DefaultDependencies: yes' 'StopWhenUnneeded: no' 'RefuseManualStop: no'
                   'RefuseManualStart: no' 'KillMode: control-group' 'SendSIGKILL: yes'
                   'KillSignal: SIGTERM' 'RestartKillSignal: SIGTERM' 'FinalKillSignal: SIGKILL' 'SendSIGHUP: no')
  local -a services=('Restart: no' 'TimeoutStartFailureMode: terminate' 'TimeoutStopFailureMode: terminate'
                     'WatchdogSec: 0')
  stage_provision_units "${root}" || return 1
  dump="$(provision_systemd systemd-analyze --root="${root}" --man=no --generators=no \
    --recursive-errors=yes verify "${names[@]}" 2>"${SANDBOX}/unit-verify.err")" || {
      printf '%s\n' "$(<"${SANDBOX}/unit-verify.err")" >&2
      return 1
    }
  for unit in "${names[@]}"; do
    block="$(provision_unit_block "${unit}" "${dump}")"
    provision_unit_properties "${unit}" "${block}" "${common[@]}" || return 1
    provision_unit_edges "${unit}" "${block}" || return 1
    if grep -qE '^[[:space:]]*[^[:alnum:][:space:]]+ Exec(StartPre|StartPost|Condition|StopPre|StopPost):' <<<"${block}"; then
      printf '%s: unexpected additional lifecycle command\n' "${unit}" >&2
      return 1
    fi
    case "${unit}" in
      ceralive-provision.service)
        labels=("${services[@]}" 'TimeoutStartSec: 3min' 'RuntimeMaxSec: infinity'
                'StandardInput: null' 'StandardOutput: journal' 'StandardError: inherit')
        for line in 'After: NetworkManager.service' 'After: ceralive-migrate-data.service' \
                    'Wants: NetworkManager.service' 'RequiresMountsFor: /data'; do
          grep -qF "${line} (" <<<"${block}" || return 1
        done
        ;;
      ceralive-portal.socket)
        labels=('BindToDevice: wlan0' 'FreeBind: yes'
                'FileDescriptorName: connection' 'MaxConnections: 16' 'TimeoutSec: 1min 30s' 'RemoveOnStop: no')
        [[ "$(awk '$1 ~ /^Listen/ {print $1, $2}' <<<"${block}")" == 'ListenStream: 192.168.42.1:80' ]] || return 1
        [[ -z "$(provision_unit_command ExecStart <<<"${block}")$(provision_unit_command ExecStop <<<"${block}")" ]] || return 1
        ;;
      ceralive-portal@probe.service)
        labels=("${services[@]}" 'Type: simple' 'RemainAfterExit: no' 'RuntimeMaxSec: 30s'
                'TimeoutStartSec: 1min 30s' 'TimeoutStopSec: 1min 30s'
                'StandardInput: socket' 'StandardOutput: socket' 'StandardError: journal')
        [[ "$(provision_unit_command ExecStart <<<"${block}")" == '/usr/local/sbin/ceralive-portal serve' &&
           -z "$(provision_unit_command ExecStop <<<"${block}")" ]] || return 1
        ;;
    esac
    provision_unit_properties "${unit}" "${block}" "${labels[@]}" || return 1
  done
  # Check the actual link the image installer requests without contacting a manager.
  provision_systemd systemctl --root="${root}" --no-reload enable "${names[0]}" >"${SANDBOX}/unit-enable.log" 2>&1 || return 1
  links="$(find "${root}/etc/systemd/system" -type l -lname '*ceralive-provision.service' -printf '%P\n')" || return 1
  [[ "${links}" == 'multi-user.target.wants/ceralive-provision.service' ]] || return 1
  provision_unit_block "${names[0]}" "${dump}"
}
