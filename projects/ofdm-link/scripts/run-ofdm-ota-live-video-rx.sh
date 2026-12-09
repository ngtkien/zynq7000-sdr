#!/usr/bin/env bash
# Launch 2-board hybrid FPGA+Host OFDM 720p MJPEG RX GUI on PlutoSky (.200 default via bench-env.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
source "$ROOT/scripts/lib/bench-env.sh"
ofdm_load_bench_env "$ROOT"

need_gui=1
for arg in "$@"; do
  case "$arg" in
    --headless|-h|--help) need_gui=0; break ;;
  esac
done
if [[ "$need_gui" -eq 1 && -f "$ROOT/scripts/lib/linux-gui-env.sh" ]]; then
  source "$ROOT/scripts/lib/linux-gui-env.sh"
  ofdm_detect_linux_gui
fi
ofdm_resolve_python

RX_IP="${RX_IP:-${RX_URI#ip:}}"
SAMPLE_RATE="${OFDM_SAMPLE_RATE:-20000000}"
FREQ_HZ="${OFDM_FREQ_HZ:-2495000000}"
RATE_MBPS="${OFDM_RATE_MBPS:-24}"
RX_GAIN="${OFDM_RX_GAIN:-35}"

exec "$PYTHON" "$OTA_DIR/ofdm_live_video.py" \
  --role rx \
  --rx-ip "$RX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --freq "$FREQ_HZ" \
  --rate "$RATE_MBPS" \
  --rx-gain "$RX_GAIN" \
  "$@"
