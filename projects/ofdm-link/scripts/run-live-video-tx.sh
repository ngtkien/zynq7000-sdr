#!/usr/bin/env bash
# This Linux PC = live-video TX (board ip:192.168.5.201).
# Start Mac RX first, then run this for >=30s of stream.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECTS="$(cd "$ROOT/.." && pwd)"
# shellcheck source=lib/bench-env.sh
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"
ofdm_detect_linux_gui

TX_DIR="$ROOT/rf-demos/live-video/TX"
TX_URI="${TX_URI:-ip:192.168.5.201}"
DURATION="${VIDEO_TX_DURATION:-30}"
DEFAULT_MP4="$PROJECTS/samples/sample.mp4"
if [[ -z "${VIDEO_SOURCE_MODE:-}" ]]; then
  if [[ -f "$DEFAULT_MP4" ]]; then SOURCE_MODE=file; else SOURCE_MODE=test; fi
else
  SOURCE_MODE="$VIDEO_SOURCE_MODE"
fi
VIDEO_FILE="${VIDEO_FILE:-$DEFAULT_MP4}"
WS="${OFDM_DEMO_WS:-}"

resolve_video_path() {
  local f="$1"
  if [[ -f "$f" ]]; then realpath "$f"; return; fi
  if [[ -f "$PWD/$f" ]]; then realpath "$PWD/$f"; return; fi
  if [[ -f "$PROJECTS/samples/$(basename "$f")" ]]; then
    realpath "$PROJECTS/samples/$(basename "$f")"; return
  fi
  if [[ -f "$PROJECTS/$(basename "$f")" ]]; then
    realpath "$PROJECTS/$(basename "$f")"; return
  fi
  # Fall back to absolute from CWD so Python gets a clear missing path.
  realpath -m "$PWD/$f"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tx-uri) TX_URI="$2"; shift 2 ;;
    --duration) DURATION="$2"; shift 2 ;;
    --source-mode) SOURCE_MODE="$2"; shift 2 ;;
    --video-file) VIDEO_FILE="$2"; SOURCE_MODE=file; shift 2 ;;
    --workspace) WS="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--tx-uri ip:...] [--duration SEC] [--source-mode test|camera|file] [--video-file PATH]"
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

echo "[ofdm-link] live-video TX $TX_URI duration=${DURATION}s mode=$SOURCE_MODE"
[[ "$SOURCE_MODE" == file ]] && echo "[ofdm-link] video-file=$VIDEO_FILE"
echo "[ofdm-link] Ensure Mac RX is already showing the video window on ip:192.168.5.200"

cd "$TX_DIR"
args=(
  --tx-uri "$TX_URI"
  --source-mode "$SOURCE_MODE"
  --duration "$DURATION"
  --bit-rate 1024000
  --video-fps 8
  --max-frame-bytes 10000
  --iio-buffer-size 32768
  --credit-bytes 4096
)
if [[ "$SOURCE_MODE" == file ]]; then
  args+=(--video-file "$VIDEO_FILE")
fi
exec python3 video_tx.py "${args[@]}"
