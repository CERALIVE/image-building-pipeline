# shellcheck shell=bash
# Opt-in only. Use the real HTTP handler and unit jobs in a private user
# manager. No system units, physical interfaces or privileged ports.
set -e
reset_state
export CERALIVE_PROVISION_GRACE=0 STUB_CONNECTIVITY=none CERALIVE_CONNECT_FLUSH_DELAY=2
export STUB_PHASE="${2:-flush}"
case "$STUB_PHASE" in entry|flush|drain) ;; *) exit 2 ;; esac
export LAB="$SANDBOX" SYSTEMCTL="$BIN/sc"
install -m755 "$PORTAL" "$BIN/portal"
mkdir -m700 "$LAB"/{units,home,xdg}
mkfifo "$LAB/started" "$LAB/release"

# Pause once before the worker reads the pair, during its flush, or at
# listener stop. Release only after the HTTP client has seen rollback.
make_stub barrier 'if [[ "$1" == "$STUB_PHASE" && ! -e "$LAB/lost" ]]; then' \
  '  echo ready >"$LAB/started"; read -r signal <"$LAB/release"' 'fi'
make_stub sleep 'exec "$LAB/bin/barrier" flush'
make_stub sc \
  'manager=(env -i HOME="$LAB/home" XDG_RUNTIME_DIR="$LAB/xdg" /usr/bin/systemctl --user)' \
  'if [[ "$*" == *"start ceralive-provision-connect.service" ]]; then' \
  '  "${manager[@]}" "$@" || exit 2' \
  '  read -r ack <"$LAB/started" || exit 3' \
  '  echo accepted >"$LAB/lost"; exit 1' \
  'fi' \
  'if [[ "$*" == "stop ceralive-portal.socket" ]]; then "$LAB/bin/barrier" drain; fi' \
  'exec "${manager[@]}" "$@"'
make_stub owner 'export PATH="$LAB/bin:$PATH"' \
  'if [[ "$1" == connect ]]; then "$LAB/bin/barrier" entry; fi' \
  'echo "$1" >>"$LAB/events"' 'exec bash "$CERALIVE_PROVISION_BIN" "$@"'

# Keep the actual job graph. Substitute the installed paths, test address
# and external peers. The UI stand-in competes for the same port.
port=$((25000 + RANDOM % 10000))
for unit in ceralive-provision{,-connect}.service; do
  awk -v bin="$BIN/owner" '/^(RequiresMountsFor|Wants)=|^After=ceralive-migrate/{next}
    {gsub("/usr/local/sbin/ceralive-provision",bin); print}' "$RUNTIME/$unit" >"$LAB/units/$unit"
done
awk -v port="$port" -v drop="$DROPIN" '
  /^ConditionPathExists=/ {print "ConditionPathExists="drop; next}
  /^ListenStream=/ {print "ListenStream=127.0.0.1:"port; next} {print}
' "$RUNTIME/ceralive-portal.socket" >"$LAB/units/ceralive-portal.socket"
awk -v bin="$BIN/portal" '{gsub("/usr/local/sbin/ceralive-portal",bin); print}' \
  "$RUNTIME/ceralive-portal@.service" >"$LAB/units/ceralive-portal@.service"
printf '[Service]\nExecStart=/usr/bin/systemd-socket-activate -l 127.0.0.1:%s /usr/bin/true\n' "$port" >"$LAB/units/ceralive.service"
printf '[Unit]\nWants=ceralive.service\n' >"$LAB/units/default.target"
for t in basic sockets shutdown exit; do printf '[Unit]\nDefaultDependencies=no\n' >"$LAB/units/$t.target"; done

vars=()
for k in ${!CERALIVE_@} ${!STUB_@} ${!FIXTURE_@} OLD_ROW PATH LAB RUNTIME SYSFS_NET SYSTEMCTL NMCLI IP_BIN \
    TIMEOUT_BIN CALL_LOG BOOT_ID_FILE RECOVERY_FIXTURE INVALID_JOB_LOG SUBMISSION; do
  vars+=("$k=${!k}")
done
scope="${LAB##*/}.scope"
coproc {
  exec /usr/bin/systemd-run --user --scope --unit="$scope" --collect -p Delegate=yes \
    env -i "${vars[@]}" HOME="$LAB/home" XDG_RUNTIME_DIR="$LAB/xdg" SYSTEMD_UNIT_PATH="$LAB/units" \
    SYSTEMD_LOG_TARGET=console taskset -c "$(taskset -pc $$ | awk '{print $NF}')" /usr/lib/systemd/systemd --user --unit=default.target >"$LAB/log" 2>&1
}
pid=$COPROC_PID
cleanup_manager() {
  local status=$?
  /usr/bin/systemctl --user stop "$scope" || :
  wait "$pid" || :
  if (( status )); then tail -n 30 "$LAB/log"; fi
  if [[ -d "$LAB/xdg/systemd/inaccessible" ]]; then chmod -R u+rwX "$LAB/xdg/systemd/inaccessible"; fi
  rm -rf -- "$LAB"
}
trap cleanup_manager EXIT
sc() { env -i HOME="$LAB/home" XDG_RUNTIME_DIR="$LAB/xdg" /usr/bin/systemctl --user "$@"; }
await_state() {
  local deadline=$((SECONDS + 30))
  until "$@" 2>/dev/null; do (( SECONDS < deadline )) || return 1; done
}
idle() {
  grep -qx connect-done "$LAB/events" &&
    [[ $(sc show -p ActiveState --value ceralive-provision-connect.service) == inactive &&
       $(sc show -p SubState --value ceralive-provision.service) == exited &&
       -z $(sc list-jobs --no-legend) ]]
}
await_state sc is-active --quiet ceralive.service
sc start ceralive-provision.service
sc is-active --quiet ceralive-portal.socket
exec {release}<>"$LAB/release"
url="http://127.0.0.1:$port/"
response="$(curl --noproxy '*' -fsS --max-time 15 -d 'ssid=HomeNet&psk=fixture-only-pass' "$url")"
[[ "$response" == *'Could not start'* && -s "$LAB/lost" && ! -e "$RUN/submission" && ! -e "$FIXTURE_NM/$SUBMISSION" ]]
printf 'resume\n' >&"$release"
await_state idle
! called "connection up uuid $SUBMISSION ifname" || exit 1
if [[ -e "$FIXTURE_NM/ap-active" ]]; then
  sc is-active --quiet ceralive-portal.socket || { fail 'hotspot has no listener after rollback'; exit 1; }
  response="$(curl --noproxy '*' -fsS --max-time 15 "$url")"
  [[ "$response" == *'<form method="POST"'* ]]
  pass "lost launch reply at $STUB_PHASE: HTTP retry form reachable"
else
  sc is-active --quiet ceralive.service
  pass "lost launch reply at $STUB_PHASE: hotspot gone and UI active"
fi
