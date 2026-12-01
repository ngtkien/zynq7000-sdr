#!/usr/bin/env bash
# Live-video RX launcher (Mac or Linux). Start this BEFORE TX.
# Default board: ip:192.168.5.200
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/bench-env.sh
[[ -f "$ROOT/scripts/lib/bench-env.sh" ]] && { source "$ROOT/scripts/lib/bench-env.sh"; ofdm_load_bench_env "$ROOT"; }
# shellcheck source=lib/linux-gui-env.sh
source "$ROOT/scripts/lib/linux-gui-env.sh"
ofdm_detect_linux_gui

RX_DIR="$ROOT/rf-demos/live-video/RX"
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
exec python3 video_rx.py --rx-uri "$RX_URI"
