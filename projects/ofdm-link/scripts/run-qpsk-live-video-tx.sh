#!/usr/bin/env bash
# Live-video TX launcher (Linux or macOS). Start RX first, then run TX.
# Default board: ip:192.168.5.201
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECTS="$(cd "$ROOT/.." && pwd)"
# shellcheck source=lib/bench-env.sh
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"
ofdm_detect_linux_gui
if declare -F ofdm_resolve_gnuradio_python >/dev/null; then
  ofdm_resolve_gnuradio_python
else
  PYTHON="${PYTHON:-python3}"
fi

TX_DIR="$ROOT/rf-demos/qpsk-live-video/TX"
TX_URI="${TX_URI:-ip:192.168.5.201}"
DURATION="${VIDEO_TX_DURATION:-30}"
DEFAULT_MP4="$PROJECTS/samples/sample.mp4"
if [[ -z "${VIDEO_SOURCE_MODE:-}" ]]; then
  if [[ -f "$DEFAULT_MP4" ]]; then SOURCE_MODE=file; else SOURCE_MODE=test; fi
else
  SOURCE_MODE="$VIDEO_SOURCE_MODE"
fi
VIDEO_FILE="${VIDEO_FILE:-$DEFAULT_MP4}"
METRICS_LOG="${VIDEO_TX_METRICS_LOG:-}"
TX_ATTEN="${VIDEO_TX_ATTENUATION:-20}"
BIT_RATE="${VIDEO_BIT_RATE:-2048000}"
JPEG_QUALITY="${VIDEO_JPEG_QUALITY:-82}"
MAX_FRAME_BYTES="${VIDEO_MAX_FRAME_BYTES:-22000}"
CREDIT_BYTES="${VIDEO_CREDIT_BYTES:-8192}"
LISTEN_PORT="${VIDEO_NET_PORT:-4701}"
ANDROID_BIND="${VIDEO_NET_BIND:-127.0.0.1}"
ANDROID_TOKEN="${VIDEO_NET_TOKEN:-}"
NO_FPGA_TELEMETRY="${VIDEO_NO_FPGA_TELEMETRY:-0}"
AUTO_EXIT="${VIDEO_TX_AUTO_EXIT:-0}"
NO_AUTOSTART="${VIDEO_TX_NO_AUTOSTART:-0}"
WS="${OFDM_DEMO_WS:-}"

resolve_abs_path() {
  "$PYTHON" -c 'import os, sys; print(os.path.abspath(os.path.expanduser(sys.argv[1])))' "$1"
}

resolve_video_path() {
  local f="$1"
  local base
  base="$(basename "$f")"
  if [[ -f "$f" ]]; then resolve_abs_path "$f"; return; fi
  if [[ -f "$PWD/$f" ]]; then resolve_abs_path "$PWD/$f"; return; fi
  if [[ -f "$PROJECTS/samples/$base" ]]; then
    resolve_abs_path "$PROJECTS/samples/$base"; return
  fi
  if [[ -f "$PROJECTS/$base" ]]; then
    resolve_abs_path "$PROJECTS/$base"; return
  fi
  resolve_abs_path "$f"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tx-uri) TX_URI="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --source-mode) SOURCE_MODE="$2"; shift 2 ;;
    --listen-port) LISTEN_PORT="$2"; shift 2 ;;
    --android-bind) ANDROID_BIND="$2"; shift 2 ;;
    --android-token) ANDROID_TOKEN="$2"; shift 2 ;;
    --video-file) VIDEO_FILE="$2"; SOURCE_MODE=file; shift 2 ;;
    --metrics-log) METRICS_LOG="$2"; shift 2 ;;
    --tx-attenuation) TX_ATTEN="$2"; shift 2 ;;
    --bit-rate) BIT_RATE="$2"; shift 2 ;;
    --jpeg-quality) JPEG_QUALITY="$2"; shift 2 ;;
    --max-frame-bytes) MAX_FRAME_BYTES="$2"; shift 2 ;;
    --no-fpga-telemetry) NO_FPGA_TELEMETRY=1; shift ;;
    --auto-exit) AUTO_EXIT=1; shift ;;
    --no-autostart) NO_AUTOSTART=1; shift ;;
    --workspace) WS="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--tx-uri ip:...] [--duration SEC] [--source-mode test|camera|file|net] [--listen-port PORT] [--android-bind IP] [--android-token TOK] [--video-file PATH] [--tx-attenuation DB] [--bit-rate BPS] [--jpeg-quality Q] [--max-frame-bytes BYTES] [--auto-exit] [--no-autostart] [--no-fpga-telemetry] [--metrics-log PATH] [--workspace WS]"
      exit 0 ;;
    *) echo "Unknown: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$WS" ]] && ofdm_hypr_goto_workspace "$WS"

if [[ "$SOURCE_MODE" == file ]]; then
  VIDEO_FILE="$(resolve_video_path "$VIDEO_FILE")"
  if [[ ! -f "$VIDEO_FILE" ]]; then
    echo "Video file not found: $VIDEO_FILE" >&2
    echo "Tried default: $DEFAULT_MP4" >&2
    exit 1
  fi
fi

if [[ -n "$METRICS_LOG" ]]; then
  METRICS_LOG="$(resolve_abs_path "$METRICS_LOG")"
fi

echo "[ofdm-link] live-video TX $TX_URI duration=${DURATION}s atten=${TX_ATTEN}dB bitrate=${BIT_RATE}bps q=${JPEG_QUALITY} max=${MAX_FRAME_BYTES}B mode=$SOURCE_MODE"
[[ "$SOURCE_MODE" == file ]] && echo "[ofdm-link] video-file=$VIDEO_FILE"
[[ "$SOURCE_MODE" == net ]] && echo "[ofdm-link] android-listen=$ANDROID_BIND:$LISTEN_PORT"
[[ -n "$METRICS_LOG" ]] && echo "[ofdm-link] metrics-log=$METRICS_LOG"
echo "[ofdm-link] Ensure RX is already running on the RX host"

cd "$TX_DIR"
args=(
  --tx-uri "$TX_URI"
  --tx-attenuation "$TX_ATTEN"
  --source-mode "$SOURCE_MODE"
  --listen-port "$LISTEN_PORT"
  --android-bind "$ANDROID_BIND"
  --duration "$DURATION"
  --bit-rate "$BIT_RATE"
  --video-fps 8
  --jpeg-quality "$JPEG_QUALITY"
  --max-frame-bytes "$MAX_FRAME_BYTES"
  --iio-buffer-size 32768
  --credit-bytes "$CREDIT_BYTES"
)
if [[ -n "$ANDROID_TOKEN" ]]; then
  args+=(--android-token "$ANDROID_TOKEN")
fi
if [[ "$NO_FPGA_TELEMETRY" == "1" ]]; then
  args+=(--no-fpga-telemetry)
fi
if [[ "$AUTO_EXIT" == "1" ]]; then
  args+=(--auto-exit)
fi
if [[ "$NO_AUTOSTART" == "1" ]]; then
  args+=(--no-autostart)
fi
if [[ "$SOURCE_MODE" == file ]]; then
  args+=(--video-file "$VIDEO_FILE")
fi
if [[ -n "$METRICS_LOG" ]]; then
  args+=(--metrics-log "$METRICS_LOG")
fi
exec "$PYTHON" video_tx.py "${args[@]}"
