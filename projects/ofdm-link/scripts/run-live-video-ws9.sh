#!/usr/bin/env bash
# Launch the GNU Radio live-video demo on Hyprland workspace 9.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TX_DIR="$ROOT/gnuradio/live-video/TX"
RX_DIR="$ROOT/gnuradio/live-video/RX"
WS="${OFDM_DEMO_WS:-9}"

if [[ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
  for d in /run/user/"$(id -u)"/hypr/*/; do
    export HYPRLAND_INSTANCE_SIGNATURE="$(basename "$d")"
    break
  done
fi
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [[ -z "${WAYLAND_DISPLAY:-}" ]]; then
  for sock in "$XDG_RUNTIME_DIR"/wayland-*; do
    [[ -S "$sock" ]] || continue
    export WAYLAND_DISPLAY="$(basename "$sock")"
    break
  done
fi
export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-wayland}"
export DISPLAY="${DISPLAY:-:1}"
export PYTHONUNBUFFERED=1

hyprctl dispatch workspace "$WS" >/dev/null

pkill -f "$RX_DIR/r2_camera_only_rx.py" 2>/dev/null || true
pkill -f "$TX_DIR/r2_camera_only_tx.py" 2>/dev/null || true
sleep 0.4

(
  cd "$RX_DIR"
  exec python3 r2_camera_only_rx.py
) &
RX_PID=$!
sleep 3
(
  cd "$TX_DIR"
  exec python3 r2_camera_only_tx.py --source-mode test
) &
TX_PID=$!

for _ in 1 2 3 4 5 6; do
  sleep 1
  hyprctl clients -j | python3 - "$WS" <<'PY'
import json, sys, subprocess
ws = sys.argv[1]
clients = json.load(sys.stdin)
for c in clients:
    title = c.get("title") or ""
    if title not in ("Live Video Receiver B",) and not title.startswith("Live video player") and "camera_only" not in title.lower():
        # also catch generic python TX windows if titled differently
        if "Live Video" not in title and "video" not in title.lower():
            continue
    cur = str((c.get("workspace") or {}).get("id"))
    if cur == ws:
        continue
    addr = c.get("address")
    if addr:
        subprocess.run(["hyprctl", "dispatch", "movetoworkspacesilent", f"{ws},address:{addr}"], check=False)
PY
done

echo "live-video demo on workspace $WS (rx=$RX_PID tx=$TX_PID)"
wait
