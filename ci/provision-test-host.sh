#!/usr/bin/env bash
# Source from the repository root in a strict Bash step. Callers own the
# Python environment, package source, RAUC install destination and engine.
set -euo pipefail

install_test_requirements() {
  pip install --quiet --requirement ci/requirements-ci.txt
}

rauc_pin_field() {
  awk -F= -v key="$1" '$1 == key {print $2; exit}' manifests/rauc-deb-versions.txt
}

read_rauc_pin() {
  RAUC_PIN_VERSION="$(rauc_pin_field UPSTREAM_VERSION)"
  RAUC_PIN_URL="$(rauc_pin_field UPSTREAM_URL)"
  RAUC_PIN_SHA256="$(rauc_pin_field UPSTREAM_SHA256)"
  if ! [[ "$RAUC_PIN_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$RAUC_PIN_SHA256" =~ ^[0-9a-f]{64}$ && \
          "$RAUC_PIN_URL" == "https://github.com/rauc/rauc/releases/download/v${RAUC_PIN_VERSION}/rauc-${RAUC_PIN_VERSION}.tar.xz" ]]; then
    echo "::error::invalid manifests/rauc-deb-versions.txt: expected a dotted numeric UPSTREAM_VERSION, 64 lowercase hex UPSTREAM_SHA256 and the exact versioned GitHub release UPSTREAM_URL" >&2
    return 1
  fi
}

build_test_rauc() {
  local work="$1"
  curl -fsSL --retry 3 --retry-all-errors --connect-timeout 30 --max-time 300 "$RAUC_PIN_URL" -o "$work/rauc.tar.xz"
  printf '%s  %s\n' "$RAUC_PIN_SHA256" "$work/rauc.tar.xz" | sha256sum -c -
  mkdir -p "$work/source"
  tar -xf "$work/rauc.tar.xz" -C "$work/source" --strip-components=1
  meson setup "$work/build" "$work/source" --prefix=/usr/local \
    -Dtests=false -Dgpt=enabled -Dstreaming=true -Djson=enabled \
    -Dsystemdunitdir=/usr/lib/systemd/system \
    -Ddbussystemservicedir=/usr/share/dbus-1/system-services \
    -Ddbuspolicydir=/usr/share/dbus-1/system.d
  meson compile -C "$work/build"
}

verify_test_rauc() {
  # D-Bus and systemd must both start the pinned binary, not a distro copy.
  grep -Fq 'Exec=/usr/local/libexec/rauc-service.sh' /usr/share/dbus-1/system-services/de.pengutronix.rauc.service
  grep -Fq 'exec /usr/local/bin/rauc service' /usr/local/libexec/rauc-service.sh
  grep -Fq 'ExecStart=/usr/local/bin/rauc ' /usr/lib/systemd/system/rauc.service
  test "$(command -v rauc)" = /usr/local/bin/rauc
  test "$(rauc --version)" = "rauc ${RAUC_PIN_VERSION}"
  if ! getent passwd ceralive-ota >/dev/null; then
    sudo useradd --system --no-create-home --shell /usr/sbin/nologin ceralive-ota
  fi
  test "$(id -u ceralive-ota)" != 0
  rauc --version
}

reload_test_bus() {
  sudo busctl call --system org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus ReloadConfig
}

pull_test_image() {
  local attempt
  for attempt in 1 2 3 4; do
    "$1" pull "$2" && return 0
    if (( attempt < 4 )); then
      sleep $((attempt * 10))
    fi
  done
  return 1
}
