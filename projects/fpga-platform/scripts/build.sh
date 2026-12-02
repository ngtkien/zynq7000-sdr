#!/usr/bin/env bash
# fpga-platform batch build: vivado -mode batch for one board/profile.
# Usage: build.sh [--project-only] [--with-libs] [board] [profile]
#   --project-only  create Vivado project + block design only (no synth/impl)
#   --with-libs     build missing ADI library IPs before the Vivado step
# Defaults: plutosky_7020 bypass
set -euo pipefail

PROJECT_ONLY=0
WITH_LIBS=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --project-only)
      PROJECT_ONLY=1
      shift
      ;;
    --with-libs)
      WITH_LIBS=1
      shift
      ;;
    -h|--help)
      sed -n '2,8p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "unknown option: $1" >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

BOARD=${1:-plutosky_7020}
PROFILE=${2:-bypass}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
BOARDDIR=$ROOT/projects/fpga-platform/boards/$BOARD
BUILD=$ROOT/output/fpga-platform/${BOARD}-${PROFILE}

[[ -d $BOARDDIR ]] || { echo "unknown board: $BOARD"; exit 1; }

export ADI_HDL_DIR=$ROOT/thirdparty/analogdevicesinc/hdl
export FPGA_PLATFORM_DIR=$ROOT/projects/fpga-platform
export FPGA_PLATFORM_PROFILE=$PROFILE
export ADI_IGNORE_VERSION_CHECK=1
export REQUIRED_VIVADO_VERSION=2026.1
# shellcheck source=projects/fpga-platform/scripts/adi-libs.sh
source "$ROOT/projects/fpga-platform/scripts/adi-libs.sh"
if missing=$(fpga_platform_adi_ips_missing "$ADI_HDL_DIR"); [[ -n "$missing" ]]; then
  if [[ $WITH_LIBS -eq 1 ]]; then
    "$ROOT/projects/fpga-platform/scripts/build-libs.sh"
  else
    fpga_platform_require_adi_libs
  fi
fi
# shellcheck source=projects/fpga-platform/scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vivado

mkdir -p "$BUILD"
cp "$BOARDDIR"/system_project.tcl "$BOARDDIR"/system_bd.tcl \
   "$BOARDDIR"/system_top.v "$BOARDDIR"/system_constr.xdc "$BUILD/"

cd "$BUILD"
if [[ $PROJECT_ONLY -eq 1 ]]; then
  export FPGA_PLATFORM_PROJECT_ONLY=1
  log_tag=project
  echo "== fpga-platform project-only: $BOARD/$PROFILE"
else
  log_tag=build
  export ADI_GENERATE_UTILIZATION=1
  if [[ -z "${ADI_MAX_THREADS:-}" ]]; then
    export ADI_MAX_THREADS=$(nproc)
  fi
  echo "== fpga-platform build: $BOARD/$PROFILE"
fi
echo "   build dir: $BUILD"
echo "   adi hdl:   $ADI_HDL_DIR ($(git -C "$ADI_HDL_DIR" rev-parse --short HEAD 2>/dev/null))"
vivado -mode batch -source system_project.tcl -notrace \
  -log "$BUILD/vivado-${log_tag}.log" -journal "$BUILD/vivado-${log_tag}.jou"
if [[ $PROJECT_ONLY -eq 1 ]]; then
  xpr=$(find "$BUILD" -maxdepth 2 -name '*.xpr' | head -1)
  echo "== project ready in $BUILD"
  [[ -n $xpr ]] && echo "   GUI: vivado \"$xpr\""
else
  echo "== build finished, artifacts in $BUILD"
fi
