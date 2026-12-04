#!/usr/bin/env bash
# Run this in a normal desktop terminal (boards must be reachable).
# Captures a 30 s accepted-config RF sample, then rebuilds the sendable tarball.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/bench-env.sh
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
export TX_URI="${TX_URI:-ip:192.168.5.201}"
export RX_URI="${RX_URI:-ip:192.168.5.200}"
export VIDEO_TX_DURATION="${VIDEO_TX_DURATION:-30}"

# Qt / Wayland helpers when launched from a GUI session
if [[ -z "${WAYLAND_DISPLAY:-}" && -z "${DISPLAY:-}" ]]; then
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  if [[ -S "${XDG_RUNTIME_DIR}/wayland-1" ]]; then
    export WAYLAND_DISPLAY=wayland-1
    export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-wayland}"
  elif [[ -S "${XDG_RUNTIME_DIR}/wayland-0" ]]; then
    export WAYLAND_DISPLAY=wayland-0
    export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-wayland}"
  fi
  # Common Hyprland/Xwayland display
  export DISPLAY="${DISPLAY:-:1}"
fi

echo "==> IIO probe"
iio_info -u "$TX_URI" >/tmp/iio-tx-delivery.txt
iio_info -u "$RX_URI" >/tmp/iio-rx-delivery.txt
sed -n '1,8p' /tmp/iio-tx-delivery.txt
sed -n '1,8p' /tmp/iio-rx-delivery.txt

echo "==> capture + package"
exec "$ROOT/scripts/capture-and-package-qpsk-video.sh"
