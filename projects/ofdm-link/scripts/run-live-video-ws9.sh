#!/usr/bin/env bash
# One-host Hyprland convenience: live-video RX+TX on workspace 9 for ~30s.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/bench-env.sh
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
export OFDM_DEMO_WS="${OFDM_DEMO_WS:-9}"
export VIDEO_TX_DURATION="${VIDEO_TX_DURATION:-30}"
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"
ofdm_detect_linux_gui
ofdm_hypr_goto_workspace "$OFDM_DEMO_WS"

RX_DIR="$ROOT/rf-demos/live-video/RX"
TX_DIR="$ROOT/rf-demos/live-video/TX"
RX_URI="${RX_URI:-ip:192.168.5.200}"
TX_URI="${TX_URI:-ip:192.168.5.201}"

pkill -f "$RX_DIR/video_rx.py" 2>/dev/null || true
pkill -f "$TX_DIR/video_tx.py" 2>/dev/null || true
sleep 0.4

(
  cd "$RX_DIR"
  exec python3 video_rx.py --rx-uri "$RX_URI"
) &
RX_PID=$!
sleep 4
(
  cd "$TX_DIR"
  exec python3 video_tx.py --tx-uri "$TX_URI" --source-mode test \
    --duration "$VIDEO_TX_DURATION" --bit-rate 1024000 --video-fps 8 \
    --max-frame-bytes 10000 --iio-buffer-size 32768 --credit-bytes 4096
) &
TX_PID=$!
ofdm_hypr_pin_titles "$OFDM_DEMO_WS" "Live Video Receiver B" "Live video player" "PlutoSky live video" &
echo "[ofdm-link] live-video ws$OFDM_DEMO_WS rx=$RX_PID tx=$TX_PID duration=${VIDEO_TX_DURATION}s"
wait "$TX_PID" || true
echo "[ofdm-link] TX finished; RX still running (Ctrl-C this script or close RX window)"
wait "$RX_PID" || true
