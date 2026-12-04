#!/usr/bin/env bash
# Live-video RX launcher (Linux or macOS). Start this BEFORE TX.
# Default board: ip:192.168.5.200
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/bench-env.sh
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"
ofdm_detect_linux_gui

RX_DIR="$ROOT/rf-demos/qpsk-live-video/RX"
RX_URI="${RX_URI:-ip:192.168.5.200}"
RX_GAIN="${VIDEO_RX_GAIN:-35}"
BIT_RATE="${VIDEO_BIT_RATE:-2048000}"
GAIN_MODE="${VIDEO_RX_GAIN_MODE:-manual}"
NO_FPGA_TELEMETRY="${VIDEO_NO_FPGA_TELEMETRY:-0}"
NO_AUTOSTART="${VIDEO_RX_NO_AUTOSTART:-0}"
METRICS_LOG="${VIDEO_RX_METRICS_LOG:-}"
WS="${OFDM_DEMO_WS:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rx-uri) RX_URI="$2"; shift 2 ;;
    --rx-gain) RX_GAIN="$2"; shift 2 ;;
    --bit-rate) BIT_RATE="$2"; shift 2 ;;
    --gain-mode) GAIN_MODE="$2"; shift 2 ;;
    --no-fpga-telemetry) NO_FPGA_TELEMETRY=1; shift ;;
    --no-autostart) NO_AUTOSTART=1; shift ;;
    --metrics-log) METRICS_LOG="$2"; shift 2 ;;
    --workspace) WS="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--rx-uri ip:...] [--rx-gain DB] [--bit-rate BPS] [--gain-mode manual|slow_attack] [--no-autostart] [--no-fpga-telemetry] [--metrics-log PATH] [--workspace WS]"
      exit 0 ;;
    *) echo "Unknown: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$WS" ]] && ofdm_hypr_goto_workspace "$WS"

if declare -F ofdm_resolve_gnuradio_python >/dev/null; then
  ofdm_resolve_gnuradio_python
else
  PYTHON="${PYTHON:-python3}"
fi

if [[ -n "$METRICS_LOG" ]]; then
  METRICS_LOG="$("$PYTHON" -c 'import os,sys; print(os.path.abspath(os.path.expanduser(sys.argv[1])))' "$METRICS_LOG")"
  echo "[ofdm-link] metrics-log=$METRICS_LOG"
fi

echo "[ofdm-link] live-video RX $RX_URI gain=${RX_GAIN}dB mode=${GAIN_MODE} bitrate=${BIT_RATE}bps"
cd "$RX_DIR"
args=(--rx-uri "$RX_URI" --rx-gain "$RX_GAIN" --bit-rate "$BIT_RATE" --gain-mode "$GAIN_MODE")
if [[ "$NO_FPGA_TELEMETRY" == "1" ]]; then
  args+=(--no-fpga-telemetry)
fi
if [[ "$NO_AUTOSTART" == "1" ]]; then
  args+=(--no-autostart)
fi
if [[ -n "$METRICS_LOG" ]]; then
  args+=(--metrics-log "$METRICS_LOG")
fi
exec "$PYTHON" video_rx.py "${args[@]}"
