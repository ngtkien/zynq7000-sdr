#!/usr/bin/env bash
# fpga-platform batch build: vivado -mode batch for one board/profile.
# Usage: build.sh [board] [profile]    (defaults: plutosky_7020 bypass)
set -euo pipefail

BOARD=${1:-plutosky_7020}
PROFILE=${2:-bypass}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
BOARDDIR=$ROOT/projects/fpga-platform/boards/$BOARD
BUILD=$ROOT/output/fpga-platform/${BOARD}-${PROFILE}

[[ -d $BOARDDIR ]] || { echo "unknown board: $BOARD"; exit 1; }

export ADI_HDL_DIR=$ROOT/thirdparty/analogdevicesinc/hdl
export ADI_IGNORE_VERSION_CHECK=1
export PATH=/opt/Xilinx/2026.1/Vivado/bin:$PATH

mkdir -p "$BUILD"
cp "$BOARDDIR"/system_project.tcl "$BOARDDIR"/system_bd.tcl \
   "$BOARDDIR"/system_top.v "$BOARDDIR"/system_constr.xdc "$BUILD/"

cd "$BUILD"
echo "== fpga-platform build: $BOARD/$PROFILE"
echo "   build dir: $BUILD"
echo "   adi hdl:   $ADI_HDL_DIR ($(git -C "$ADI_HDL_DIR" rev-parse --short HEAD 2>/dev/null))"
vivado -mode batch -source system_project.tcl -notrace \
  -log "$BUILD/vivado-build.log" -journal "$BUILD/vivado-build.jou"
echo "== build finished, artifacts in $BUILD"
