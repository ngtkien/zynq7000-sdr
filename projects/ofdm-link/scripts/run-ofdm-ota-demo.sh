#!/usr/bin/env bash
# End-to-end 2-board hybrid FPGA+Host OFDM OTA demo suite (.201 TX -> .200 RX default via bench-env.sh).
# Runs: (1) multi-rate benchmark, (2) >=256 KB file transfer with SHA-256 verify,
#       (3) 15s headless 720p MJPEG stream (or GUI if --gui is passed).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
RESULTS_DIR="$ROOT/results/ofdm-ota"
mkdir -p "$RESULTS_DIR"

source "$ROOT/scripts/lib/bench-env.sh"
ofdm_load_bench_env "$ROOT"

TX_IP="${TX_IP:-${TX_URI#ip:}}"
RX_IP="${RX_IP:-${RX_URI#ip:}}"
SAMPLE_RATE="${OFDM_SAMPLE_RATE:-10000000}"
VIDEO_SAMPLE_RATE="${OFDM_VIDEO_SAMPLE_RATE:-20000000}"
VIDEO_FREQ="${OFDM_VIDEO_FREQ:-2495000000}"
VIDEO_RATE="${OFDM_RATE_MBPS:-24}"
VIDEO_FPS="${OFDM_VIDEO_FPS:-13.5}"
DURATION="${OFDM_VIDEO_DURATION:-15}"
GUI_MODE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tx-ip) TX_IP="${2:?missing --tx-ip value}"; shift 2 ;;
    --rx-ip) RX_IP="${2:?missing --rx-ip value}"; shift 2 ;;
    --sample-rate) SAMPLE_RATE="${2:?missing --sample-rate value}"; shift 2 ;;
    --video-sample-rate) VIDEO_SAMPLE_RATE="${2:?missing --video-sample-rate value}"; shift 2 ;;
    --video-freq) VIDEO_FREQ="${2:?missing --video-freq value}"; shift 2 ;;
    --rate) VIDEO_RATE="${2:?missing --rate value}"; shift 2 ;;
    --duration) DURATION="${2:?missing --duration value}"; shift 2 ;;
    --gui) GUI_MODE=1; shift ;;
    -h|--help)
      echo "Usage: $0 [--tx-ip IP] [--rx-ip IP] [--sample-rate 10000000|20000000] [--video-sample-rate 10000000|20000000] [--video-freq HZ] [--rate 18|24] [--duration SEC] [--gui]"
      exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

echo "== [1/3] Multi-rate OTA benchmark (6,12,18,24,36 Mbps @ ${SAMPLE_RATE} Hz) =="
python3 "$OTA_DIR/iio_burst_link.py" \
  --benchmark \
  --tx-ip "$TX_IP" \
  --rx-ip "$RX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --frames 20 \
  --output-json "$RESULTS_DIR/multirate-benchmark.json"

echo "== [2/3] OTA file transfer (>=256 KB, SHA-256 verified) =="
TRANSFER_SRC="$RESULTS_DIR/test-payload-260k.bin"
python3 -c "import os, pathlib, sys; pathlib.Path(sys.argv[1]).write_bytes(os.urandom(262144))" "$TRANSFER_SRC"
python3 "$OTA_DIR/ofdm_file_transfer.py" \
  --mode both \
  --file "$TRANSFER_SRC" \
  --out-dir "$RESULTS_DIR/rx-files" \
  --tx-ip "$TX_IP" \
  --rx-ip "$RX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --rate "$VIDEO_RATE" \
  --metrics-json "$RESULTS_DIR/file-transfer-metrics.json"

echo "== [3/3] 720p MJPEG live video (${VIDEO_RATE} Mbps OFDM @ ${VIDEO_SAMPLE_RATE} Hz, ${VIDEO_FREQ} Hz RF) =="
if [[ "$GUI_MODE" == "1" ]]; then
  if [[ -f "$ROOT/scripts/lib/linux-gui-env.sh" ]]; then
    # shellcheck source=lib/linux-gui-env.sh
    source "$ROOT/scripts/lib/linux-gui-env.sh"
    ofdm_detect_linux_gui
  fi
  exec python3 "$OTA_DIR/ofdm_live_video.py" \
    --role both \
    --tx-ip "$TX_IP" \
    --rx-ip "$RX_IP" \
    --sample-rate "$VIDEO_SAMPLE_RATE" \
    --freq "$VIDEO_FREQ" \
    --rate "$VIDEO_RATE" \
    --fps "$VIDEO_FPS"
else
  python3 "$OTA_DIR/ofdm_live_video.py" \
    --role both \
    --tx-ip "$TX_IP" \
    --rx-ip "$RX_IP" \
    --sample-rate "$VIDEO_SAMPLE_RATE" \
    --freq "$VIDEO_FREQ" \
    --rate "$VIDEO_RATE" \
    --fps "$VIDEO_FPS" \
    --quality 80 \
    --headless \
    --duration "$DURATION" \
    --metrics-json "$RESULTS_DIR/live-video-720p-metrics.json" \
    --save-png "$RESULTS_DIR/live-video-720p-frame.png"
fi
