#!/usr/bin/env bash
# One-host Hyprland convenience: launch 720p OFDM OTA RX and TX GUIs on workspace 9.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
export OFDM_DEMO_WS="${OFDM_DEMO_WS:-9}"

if [[ -f "$ROOT/scripts/lib/linux-gui-env.sh" ]]; then
  source "$ROOT/scripts/lib/linux-gui-env.sh"
  ofdm_detect_linux_gui
  ofdm_hypr_goto_workspace "$OFDM_DEMO_WS"
fi

RX_IP="${RX_IP:-192.168.5.201}"
TX_IP="${TX_IP:-192.168.5.200}"
SAMPLE_RATE="${OFDM_SAMPLE_RATE:-20000000}"
FREQ_HZ="${OFDM_FREQ_HZ:-2495000000}"
RATE_MBPS="${OFDM_RATE_MBPS:-24}"
RX_GAIN="${OFDM_RX_GAIN:-35}"
TX_ATTEN="${OFDM_TX_ATTEN:-10}"
FPS="${OFDM_VIDEO_FPS:-13.5}"
QUALITY="${OFDM_JPEG_QUALITY:-80}"
DEFAULT_VIDEO="$REPO/projects/samples/sample.mp4"
[[ -f "$DEFAULT_VIDEO" ]] || DEFAULT_VIDEO="$ROOT/rf-demos/qpsk-live-video/TX/sample.mp4"
VIDEO_FILE="${VIDEO_FILE:-$DEFAULT_VIDEO}"

pkill -f "$OTA_DIR/ofdm_live_video.py.*--role rx" 2>/dev/null || true
pkill -f "$OTA_DIR/ofdm_live_video.py.*--role tx" 2>/dev/null || true
sleep 0.3

python3 "$OTA_DIR/ofdm_live_video.py" \
  --role rx \
  --rx-ip "$RX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --freq "$FREQ_HZ" \
  --rate "$RATE_MBPS" \
  --rx-gain "$RX_GAIN" &
RX_PID=$!

sleep 2.5

python3 "$OTA_DIR/ofdm_live_video.py" \
  --role tx \
  --tx-ip "$TX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --freq "$FREQ_HZ" \
  --rate "$RATE_MBPS" \
  --tx-atten "$TX_ATTEN" \
  --fps "$FPS" \
  --quality "$QUALITY" \
  --video-file "$VIDEO_FILE" &
TX_PID=$!

if declare -F ofdm_hypr_pin_titles >/dev/null 2>&1; then
  ofdm_hypr_pin_titles "$OFDM_DEMO_WS" "PlutoSky OFDM OTA RX" "PlutoSky OFDM OTA TX" &
fi

echo "[ofdm-link] ofdm-ota live-video ws$OFDM_DEMO_WS rx=$RX_PID tx=$TX_PID"
wait "$RX_PID" "$TX_PID" || true
