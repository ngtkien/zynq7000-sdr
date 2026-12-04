#!/usr/bin/env bash
# Portable PlutoSky QPSK file-transfer demo launcher (Hyprland or normal Linux).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/bench-env.sh
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"

TX_DIR="$ROOT/rf-demos/qpsk-file-transfer/TX"
RX_DIR="$ROOT/rf-demos/qpsk-file-transfer/RX"
WS="${OFDM_DEMO_WS:-}"
TX_URI="${TX_URI:-ip:192.168.5.201}"
RX_URI="${RX_URI:-ip:192.168.5.200}"
TX_FILE="${TX_FILE:-sample.jpg}"
RX_FILE="${RX_FILE:-received.jpg}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --tx-uri URI     TX Pluto URI (default: $TX_URI)
  --rx-uri URI     RX Pluto URI (default: $RX_URI)
  --file PATH      File to send, relative to TX/ or absolute (default: $TX_FILE)
  --out PATH       Received output name under RX/ (default: $RX_FILE)
  --workspace N    On Hyprland only, move windows to workspace N
    --stop           Quit TX/RX after transfer completes (default: stay open + notify)
  -h, --help       Show this help

Environment: TX_URI, RX_URI, TX_FILE, RX_FILE, OFDM_DEMO_WS,
  AUTO_TX_DELAY (default 12), AUTO_TX_STOP, AUTO_RX_STOP,
  AUTO_TX_NOTIFY, AUTO_RX_NOTIFY
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tx-uri) TX_URI="$2"; shift 2 ;;
    --rx-uri) RX_URI="$2"; shift 2 ;;
    --file) TX_FILE="$2"; shift 2 ;;
    --out) RX_FILE="$2"; shift 2 ;;
    --workspace) WS="$2"; shift 2 ;;
    --stop) export AUTO_TX_STOP=1 AUTO_RX_STOP=1; shift ;;
    --no-stop) export AUTO_TX_STOP=0 AUTO_RX_STOP=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

ofdm_detect_linux_gui
if declare -F ofdm_resolve_gnuradio_python >/dev/null; then
  ofdm_resolve_gnuradio_python
else
  PYTHON="${PYTHON:-python3}"
fi

# Keep GUIs open by default; notify-send on completion.
export AUTO_TX_STOP="${AUTO_TX_STOP:-0}"
export AUTO_RX_STOP="${AUTO_RX_STOP:-0}"
export AUTO_TX_NOTIFY="${AUTO_TX_NOTIFY:-1}"
export AUTO_RX_NOTIFY="${AUTO_RX_NOTIFY:-1}"
export AUTO_TX_STOP_DELAY="${AUTO_TX_STOP_DELAY:-2}"
export AUTO_RX_STOP_DELAY="${AUTO_RX_STOP_DELAY:-1}"
export AUTO_TX_DELAY="${AUTO_TX_DELAY:-12}"
export TX_URI RX_URI TX_FILE RX_FILE

if [[ ! -f "$TX_DIR/$TX_FILE" && ! -f "$TX_FILE" ]]; then
  if [[ -f "$ROOT/../samples/sample.mp4" ]]; then
    cp -a "$ROOT/../samples/sample.mp4" "$TX_DIR/sample.mp4"
  fi
  if [[ ! -f "$TX_DIR/sample.jpg" && -f "$TX_DIR/sample.mp4" ]] && command -v ffmpeg >/dev/null 2>&1; then
    ffmpeg -y -ss 0.5 -i "$TX_DIR/sample.mp4" -frames:v 1 -update 1 -q:v 3 "$TX_DIR/sample.jpg" >/dev/null 2>&1 || true
  fi
fi
if [[ ! -f "$TX_DIR/$TX_FILE" && ! -f "$TX_FILE" ]]; then
  echo "Missing TX file: $TX_FILE (place it in $TX_DIR/)" >&2
  exit 1
fi

if [[ -n "$WS" ]]; then
  ofdm_hypr_goto_workspace "$WS"
fi

pkill -f "$RX_DIR/file_rx.py" 2>/dev/null || true
pkill -f "$TX_DIR/file_tx.py" 2>/dev/null || true
sleep 0.4

(
  cd "$RX_DIR"
  exec "$PYTHON" file_rx.py --rx-uri "$RX_URI" --out "$RX_FILE"
) &
RX_PID=$!
sleep 3
(
  cd "$TX_DIR"
  exec "$PYTHON" file_tx.py --tx-uri "$TX_URI" --file "$TX_FILE"
) &
TX_PID=$!

if [[ -n "$WS" ]]; then
  ofdm_hypr_pin_titles "$WS" "PlutoSky R2 RX" "PlutoSky R2 TX" &
fi

echo "[ofdm-link] file-transfer started (rx=$RX_PID tx=$TX_PID)"
echo "[ofdm-link] TX $TX_URI file=$TX_FILE | RX $RX_URI out=$RX_FILE"
echo "[ofdm-link] TX auto-starts after ${AUTO_TX_DELAY}s; Qt alert on done (apps stay open)."
wait
