#!/usr/bin/env bash
# One-command Phase 1 long-range field run: TX + RX + logging + plots, clean stop.
# Defaults: in-band 2.45 GHz, 5 MSPS QPSK 1/2 (3.0 Mbps), 1x2 MRC, H.265 350 kbps.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/bench-env.sh
source "$ROOT/scripts/lib/bench-env.sh"
ofdm_load_bench_env "$ROOT"
ofdm_resolve_python

exec "$PYTHON" "$ROOT/rf-demos/ofdm-ota/run_long_range_field.py" \
  --tx-ip "$TX_IP" --rx-ip "$RX_IP" "$@"
