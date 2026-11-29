#!/usr/bin/env bash
# Build the ADI library IPs required by the plutosky_7020 base shell.
# P0 smoke test: verifies hdl_2026_r1 IPs package cleanly under Vivado 2026.1.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
HDL=${ADI_HDL_DIR:-$ROOT/thirdparty/analogdevicesinc/hdl}
IPS=(axi_ad9361 axi_dmac axi_tdd util_pack/util_cpack2 util_pack/util_upack2)

export ADI_IGNORE_VERSION_CHECK=1
export PATH=/opt/Xilinx/2026.1/Vivado/bin:$PATH

LOGD=$ROOT/output/fpga-platform/p0-libs
mkdir -p "$LOGD"

fail=0
for ip in "${IPS[@]}"; do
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
