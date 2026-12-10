#!/usr/bin/env bash
# Runtime-load fpga-platform bypass (or supplied .bit.bin) onto PlutoSky or ZedBoard
# via Zynq FPGA manager. Keeps target rootfs; delegates to load-fpga.sh for
# package safety checks (clg400 vs clg484) and portable sysfs driver rebinding.
#
# Usage:
#   BOARD_IP=192.168.5.200 ./load-bypass-fpga.sh [path/to/system_top.bit.bin]
set -euo pipefail

BOARD_IP=${BOARD_IP:?set BOARD_IP}
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

ARGS=(--ip "$BOARD_IP" --profile bypass)
if [[ $# -ge 1 && -n "$1" ]]; then
  ARGS+=(--bit "$1")
fi
exec "$SCRIPT_DIR/load-fpga.sh" "${ARGS[@]}"
