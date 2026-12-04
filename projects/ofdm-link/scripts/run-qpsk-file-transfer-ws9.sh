#!/usr/bin/env bash
# Hyprland convenience wrapper: file-transfer demo on workspace 9.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export OFDM_DEMO_WS="${OFDM_DEMO_WS:-9}"
exec "$ROOT/scripts/run-qpsk-file-transfer.sh" --workspace "$OFDM_DEMO_WS" "$@"
