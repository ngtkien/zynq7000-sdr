#!/usr/bin/env bash
# Live-video RX launcher (Mac or Linux). Start this BEFORE TX.
# Default board: ip:192.168.5.200
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"
ofdm_detect_linux_gui

RX_DIR="$ROOT/gnuradio/live-video/RX"
RX_URI="${RX_URI:-ip:192.168.5.200}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rx-uri) RX_URI="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--rx-uri ip:...]"
      exit 0 ;;
    *) echo "Unknown: $1" >&2; exit 1 ;;
  esac
done

echo "[ofdm-link] live-video RX $RX_URI (wait for video window, then start TX on the other PC)"
cd "$RX_DIR"
exec python3 r2_camera_only_rx.py --rx-uri "$RX_URI"
