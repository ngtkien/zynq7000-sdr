#!/usr/bin/env bash
# Launch hybrid FPGA+Host OFDM OTA file-transfer RX on PlutoSky (role from bench-env.sh).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
# shellcheck source=lib/bench-env.sh
source "$ROOT/scripts/lib/bench-env.sh"
ofdm_load_bench_env "$ROOT"
ofdm_resolve_python

RX_IP="${RX_IP:-${RX_URI#ip:}}"
SAMPLE_RATE="${OFDM_SAMPLE_RATE:-10000000}"
RATE_MBPS="${OFDM_RATE_MBPS:-24}"
OUT_DIR="${OFDM_FILE_OUT_DIR:-$ROOT/results/ofdm-ota/rx-files}"

exec "$PYTHON" "$OTA_DIR/ofdm_file_transfer.py" \
  --mode rx \
  --out-dir "$OUT_DIR" \
  --rx-ip "$RX_IP" \
  --sample-rate "$SAMPLE_RATE" \
  --rate "$RATE_MBPS" \
  "$@"
