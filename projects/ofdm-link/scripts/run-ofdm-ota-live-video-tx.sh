#!/usr/bin/env bash
# Launch 2-board hybrid FPGA+Host OFDM 720p MJPEG TX on PlutoSky (.200 default).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
if [[ -f "$ROOT/scripts/lib/linux-gui-env.sh" ]]; then
  source "$ROOT/scripts/lib/linux-gui-env.sh"
  ofdm_detect_linux_gui
fi

TX_IP="${TX_IP:-192.168.5.200}"
SAMPLE_RATE="${OFDM_SAMPLE_RATE:-20000000}"
FREQ_HZ="${OFDM_FREQ_HZ:-2495000000}"
RATE_MBPS="${OFDM_RATE_MBPS:-24}"
TX_ATTEN="${OFDM_TX_ATTEN:-10}"
FPS="${OFDM_VIDEO_FPS:-13.5}"
QUALITY="${OFDM_JPEG_QUALITY:-80}"
DEFAULT_VIDEO="$REPO/projects/samples/sample.mp4"
[[ -f "$DEFAULT_VIDEO" ]] || DEFAULT_VIDEO="$ROOT/rf-demos/qpsk-live-video/TX/sample.mp4"
VIDEO_FILE="${VIDEO_FILE:-$DEFAULT_VIDEO}"

exec python3 "$OTA_DIR/ofdm_live_video.py" \
  --role tx \
  --tx-ip "$TX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --freq "$FREQ_HZ" \
  --rate "$RATE_MBPS" \
  --tx-atten "$TX_ATTEN" \
  --fps "$FPS" \
  --quality "$QUALITY" \
  --video-file "$VIDEO_FILE" \
  "$@"
