#!/usr/bin/env bash
# Launch hybrid FPGA+Host OFDM OTA file-transfer TX on PlutoSky (role from bench-env.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
# shellcheck source=lib/bench-env.sh
source "$ROOT/scripts/lib/bench-env.sh"
ofdm_load_bench_env "$ROOT"
ofdm_resolve_python

TX_IP="${TX_IP:-${TX_URI#ip:}}"
SAMPLE_RATE="${OFDM_SAMPLE_RATE:-10000000}"
RATE_MBPS="${OFDM_RATE_MBPS:-24}"
DEFAULT_FILE="$ROOT/results/ofdm-ota/test-payload-260k.bin"
if [[ ! -f "$DEFAULT_FILE" ]]; then
  DEFAULT_FILE="$REPO/projects/samples/sample.mp4"
fi
if [[ ! -f "$DEFAULT_FILE" ]]; then
  DEFAULT_FILE="$ROOT/rf-demos/qpsk-file-transfer/TX/sample.jpg"
fi

exec "$PYTHON" "$OTA_DIR/ofdm_file_transfer.py" \
  --mode tx \
  --file "${OFDM_FILE:-$DEFAULT_FILE}" \
  --tx-ip "$TX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --rate "$RATE_MBPS" \
  "$@"
