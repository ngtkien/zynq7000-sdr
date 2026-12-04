#!/usr/bin/env bash
# Launch 2-board hybrid FPGA+Host OFDM OTA file transfer (>=256 KB, SHA-256 verified).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }

TX_IP="${TX_IP:-192.168.5.200}"
RX_IP="${RX_IP:-192.168.5.201}"
SAMPLE_RATE="${OFDM_SAMPLE_RATE:-10000000}"
RATE_MBPS="${OFDM_RATE_MBPS:-24}"
MODE="${OFDM_FILE_MODE:-both}"
OUT_DIR="${OFDM_FILE_OUT_DIR:-$ROOT/results/ofdm-ota/rx-files}"
DEFAULT_FILE="$ROOT/results/ofdm-ota/test-payload-260k.bin"
if [[ ! -f "$DEFAULT_FILE" ]]; then
  DEFAULT_FILE="$REPO/projects/samples/sample.mp4"
fi
if [[ ! -f "$DEFAULT_FILE" ]]; then
  DEFAULT_FILE="$ROOT/rf-demos/qpsk-file-transfer/TX/sample.jpg"
fi

if [[ "$MODE" == "rx" ]]; then
  exec python3 "$OTA_DIR/ofdm_file_transfer.py" \
    --mode rx \
    --out-dir "$OUT_DIR" \
    --rx-ip "$RX_IP" \
    --sample-rate "$SAMPLE_RATE" \
    --rate "$RATE_MBPS" \
    "$@"
fi

exec python3 "$OTA_DIR/ofdm_file_transfer.py" \
  --mode "$MODE" \
  --file "${OFDM_FILE:-$DEFAULT_FILE}" \
  --out-dir "$OUT_DIR" \
  --tx-ip "$TX_IP" \
  --rx-ip "$RX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --rate "$RATE_MBPS" \
  "$@"
