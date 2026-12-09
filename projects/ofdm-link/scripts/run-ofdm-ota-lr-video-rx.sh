#!/usr/bin/env bash
# Launch 1 km narrowband H.264/H.265 1x2 MRC OFDM video RX (GUI or --headless/--ansi-video).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OTA_DIR="$ROOT/rf-demos/ofdm-ota"
# shellcheck source=lib/bench-env.sh
source "$ROOT/scripts/lib/bench-env.sh"
ofdm_load_bench_env "$ROOT"

need_gui=1
for arg in "$@"; do
  case "$arg" in
    --headless|--ansi-video|-h|--help) need_gui=0; break ;;
  esac
done
if [[ "$need_gui" -eq 1 && -f "$ROOT/scripts/lib/linux-gui-env.sh" ]]; then
  # shellcheck source=lib/linux-gui-env.sh
  source "$ROOT/scripts/lib/linux-gui-env.sh"
  ofdm_detect_linux_gui
fi
ofdm_resolve_gnuradio_python

RX_IP="${RX_IP:-${RX_URI#ip:}}"

exec "$PYTHON" "$OTA_DIR/ofdm_long_range_video.py" \
  --role rx \
  --rx-ip "$RX_IP" \
  "$@"
