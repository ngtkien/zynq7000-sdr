#!/usr/bin/env bash
# Build the ADI library IPs required by the plutosky_7020 base shell.
# P0 smoke test: verifies hdl_2026_r1 IPs package cleanly under Vivado 2026.1.
set -euo pipefail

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
for ip in "${FPGA_PLATFORM_ADI_IPS[@]}"; do
  name=$(basename "$ip")
  echo "== build $ip"
  if make -C "$HDL/library/$ip" > "$LOGD/$name.log" 2>&1; then
    echo "   PASS $ip"
  else
    echo "   FAIL $ip (see $LOGD/$name.log)"
    fail=1
  fi
done
exit $fail