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
if declare -F ofdm_resolve_gnuradio_python >/dev/null; then
  ofdm_resolve_gnuradio_python
else
  PYTHON="${PYTHON:-python3}"
fi

RX_DIR="$ROOT/rf-demos/qpsk-live-video/RX"
TX_DIR="$ROOT/rf-demos/qpsk-live-video/TX"
PROJECTS="$(cd "$ROOT/.." && pwd)"
RX_URI="${RX_URI:-ip:192.168.5.200}"
TX_URI="${TX_URI:-ip:192.168.5.201}"
TX_ATTEN="${VIDEO_TX_ATTENUATION:-20}"
RX_GAIN="${VIDEO_RX_GAIN:-35}"
BIT_RATE="${VIDEO_BIT_RATE:-2048000}"
JPEG_QUALITY="${VIDEO_JPEG_QUALITY:-82}"
MAX_FRAME_BYTES="${VIDEO_MAX_FRAME_BYTES:-22000}"
CREDIT_BYTES="${VIDEO_CREDIT_BYTES:-8192}"
GAIN_MODE="${VIDEO_RX_GAIN_MODE:-manual}"
DEFAULT_MP4="$PROJECTS/samples/sample.mp4"
if [[ -z "${VIDEO_SOURCE_MODE:-}" ]]; then
  if [[ -f "$DEFAULT_MP4" ]]; then SOURCE_MODE=file; else SOURCE_MODE=test; fi
else
  SOURCE_MODE="$VIDEO_SOURCE_MODE"
fi

ofdm_hypr_prepare_dual "$OFDM_DEMO_WS" "qpsk-video-rx" "video_rx.py" "qpsk-video-tx" "video_tx.py"

(
  cd "$RX_DIR"
  exec "$PYTHON" video_rx.py --rx-uri "$RX_URI" --rx-gain "$RX_GAIN" --bit-rate "$BIT_RATE" --gain-mode "$GAIN_MODE"
) &
RX_PID=$!
sleep 4
(
  cd "$TX_DIR"
  tx_args=(
    --tx-uri "$TX_URI"
    --tx-attenuation "$TX_ATTEN"
    --source-mode "$SOURCE_MODE"
    --duration "$VIDEO_TX_DURATION"
    --bit-rate "$BIT_RATE"
    --video-fps 8
    --jpeg-quality "$JPEG_QUALITY"
    --max-frame-bytes "$MAX_FRAME_BYTES"
    --iio-buffer-size 32768
    --credit-bytes "$CREDIT_BYTES"
  )
  [[ "$SOURCE_MODE" == file ]] && tx_args+=(--video-file "$DEFAULT_MP4")
  exec "$PYTHON" video_tx.py "${tx_args[@]}"
) &
TX_PID=$!
echo "[ofdm-link] live-video ws$OFDM_DEMO_WS rx=$RX_PID tx=$TX_PID duration=${VIDEO_TX_DURATION}s"
ofdm_hypr_finish_dual "$OFDM_DEMO_WS" "$RX_PID" "qpsk-video-rx" "$TX_PID" "qpsk-video-tx" "tx_then_rx" \
  "Live Video Transmitter A" "Live Video Receiver B" "Live video player" "PlutoSky live video"
