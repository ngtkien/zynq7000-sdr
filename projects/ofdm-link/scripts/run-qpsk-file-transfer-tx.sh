#!/usr/bin/env bash
# QPSK file-transfer TX launcher (Linux or macOS). Start RX first, then run TX.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/bench-env.sh
source "$ROOT/scripts/lib/bench-env.sh"
ofdm_load_bench_env "$ROOT"
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"
ofdm_detect_linux_gui
ofdm_resolve_gnuradio_python

TX_DIR="$ROOT/rf-demos/qpsk-file-transfer/TX"
TX_FILE="${TX_FILE:-sample.jpg}"
WS="${OFDM_DEMO_WS:-}"
extra=()

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] [-- file_tx.py args...]

Options:
  --tx-uri URI     TX Pluto URI (default from bench-env.sh: $TX_URI)
  --file PATH      File to send, relative to TX/ or absolute (default: $TX_FILE)
  --workspace N    On Hyprland only, move to workspace N
  --stop           Quit TX after transfer completes (default: stay open + notify)
  -h, --help       Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tx-uri) TX_URI="$2"; shift 2 ;;
    --file) TX_FILE="$2"; shift 2 ;;
    --workspace) WS="$2"; shift 2 ;;
    --stop) export AUTO_TX_STOP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; extra+=("$@"); break ;;
    *) extra+=("$1"); shift ;;
  esac
done

[[ -n "$WS" ]] && ofdm_hypr_goto_workspace "$WS"

if [[ ! -f "$TX_DIR/$TX_FILE" && ! -f "$TX_FILE" ]]; then
  SAMPLE_MP4="$ROOT/../samples/sample.mp4"
  CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/ofdm-link/qpsk-file-transfer"
  if [[ "$TX_FILE" == "sample.jpg" && -f "$SAMPLE_MP4" ]] && command -v ffmpeg >/dev/null 2>&1; then
    mkdir -p "$CACHE_DIR"
    if [[ ! -f "$CACHE_DIR/sample.jpg" ]]; then
      ffmpeg -y -ss 0.5 -i "$SAMPLE_MP4" -frames:v 1 -update 1 -q:v 3 "$CACHE_DIR/sample.jpg" >/dev/null 2>&1 || true
    fi
    if [[ -f "$CACHE_DIR/sample.jpg" ]]; then
      TX_FILE="$CACHE_DIR/sample.jpg"
    fi
  fi
fi

if [[ ! -f "$TX_DIR/$TX_FILE" && ! -f "$TX_FILE" ]]; then
  echo "Missing TX file: $TX_FILE (place it in $TX_DIR/ or pass --file)" >&2
  exit 1
fi

export TX_URI TX_FILE
export AUTO_TX_DELAY="${AUTO_TX_DELAY:-12}"
export AUTO_TX_STOP="${AUTO_TX_STOP:-0}"
export AUTO_TX_NOTIFY="${AUTO_TX_NOTIFY:-1}"

cd "$TX_DIR"
exec "$PYTHON" file_tx.py --tx-uri "$TX_URI" --file "$TX_FILE" "${extra[@]}"
