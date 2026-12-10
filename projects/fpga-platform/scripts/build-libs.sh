#!/usr/bin/env bash
# Build the ADI library IPs required by fpga-platform boards (plutosky_7020, zedboard_fmcomms2).
# Usage: build-libs.sh [plutosky_7020|zedboard_fmcomms2|all]
set -euo pipefail

BOARD=${1:-all}
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
HDL=${ADI_HDL_DIR:-$ROOT/thirdparty/analogdevicesinc/hdl}
# shellcheck source=projects/fpga-platform/scripts/adi-libs.sh
source "$ROOT/projects/fpga-platform/scripts/adi-libs.sh"

export ADI_IGNORE_VERSION_CHECK=1
export REQUIRED_VIVADO_VERSION=2026.1
# shellcheck source=projects/fpga-platform/scripts/vivado-env.sh
source "$ROOT/projects/fpga-platform/scripts/vivado-env.sh"
fpga_platform_prepare_vivado

LOGD=$ROOT/output/fpga-platform/p0-libs
mkdir -p "$LOGD"

fail=0
while IFS= read -r ip; do
  [[ -n "$ip" ]] || continue
  name=$(basename "$ip")
  echo "== build $ip ($BOARD)"
  if make -C "$HDL/library/$ip" > "$LOGD/$name.log" 2>&1; then
    echo "   PASS $ip"
  else
    echo "   FAIL $ip (see $LOGD/$name.log)"
    fail=1
  fi
done < <(fpga_platform_adi_ips_for_board "$BOARD")
exit $fail
