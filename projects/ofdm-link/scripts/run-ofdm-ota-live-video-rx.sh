#!/usr/bin/env bash
# Launch 2-board hybrid FPGA+Host OFDM 720p MJPEG RX GUI on PlutoSky (.201 default).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
if [[ -f "$ROOT/scripts/lib/linux-gui-env.sh" ]]; then
  source "$ROOT/scripts/lib/linux-gui-env.sh"
  ofdm_detect_linux_gui
fi

RX_IP="${RX_IP:-192.168.5.201}"
SAMPLE_RATE="${OFDM_SAMPLE_RATE:-20000000}"
FREQ_HZ="${OFDM_FREQ_HZ:-2495000000}"
RATE_MBPS="${OFDM_RATE_MBPS:-24}"
RX_GAIN="${OFDM_RX_GAIN:-35}"

exec python3 "$OTA_DIR/ofdm_live_video.py" \
  --role rx \
  --rx-ip "$RX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --freq "$FREQ_HZ" \
  --rate "$RATE_MBPS" \
  --rx-gain "$RX_GAIN" \
  "$@"
