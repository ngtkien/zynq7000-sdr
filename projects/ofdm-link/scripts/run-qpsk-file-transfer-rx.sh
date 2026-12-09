#!/usr/bin/env bash
# QPSK file-transfer RX launcher (Linux or macOS). Start this BEFORE TX.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/bench-env.sh
source "$ROOT/scripts/lib/bench-env.sh"
ofdm_load_bench_env "$ROOT"
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"
ofdm_detect_linux_gui
ofdm_resolve_gnuradio_python

RX_DIR="$ROOT/rf-demos/qpsk-file-transfer/RX"
RX_FILE="${RX_FILE:-received.jpg}"
WS="${OFDM_DEMO_WS:-}"
extra=()

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] [-- file_rx.py args...]

Options:
  --rx-uri URI     RX Pluto URI (default from bench-env.sh: $RX_URI)
  --out PATH       Received output name under RX/ (default: $RX_FILE)
  --workspace N    On Hyprland only, move to workspace N
  --stop           Quit RX after transfer completes (default: stay open + notify)
  -h, --help       Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rx-uri) RX_URI="$2"; shift 2 ;;
    --out) RX_FILE="$2"; shift 2 ;;
    --workspace) WS="$2"; shift 2 ;;
    --stop) export AUTO_RX_STOP=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; extra+=("$@"); break ;;
    *) extra+=("$1"); shift ;;
  esac
done

[[ -n "$WS" ]] && ofdm_hypr_goto_workspace "$WS"

export RX_URI RX_FILE
export AUTO_RX_STOP="${AUTO_RX_STOP:-0}"
export AUTO_RX_NOTIFY="${AUTO_RX_NOTIFY:-1}"

cd "$RX_DIR"
exec "$PYTHON" file_rx.py --rx-uri "$RX_URI" --out "$RX_FILE" "${extra[@]}"
