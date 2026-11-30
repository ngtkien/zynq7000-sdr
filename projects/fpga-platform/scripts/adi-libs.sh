# shellcheck shell=bash
# Shared ADI library IP list and preflight helpers for fpga-platform.

# IPs that must be packaged (make xilinx) before system_bd.tcl can run.
FPGA_PLATFORM_ADI_IPS=(
  axi_ad9361
  axi_dmac
  axi_tdd
  util_pulse_gen
  util_pack/util_cpack2
  util_pack/util_upack2
)

# Print one missing IP path per line (empty if all present).
fpga_platform_adi_ips_missing() {
  local hdl=${1:?hdl tree root}
  local ip name
  for ip in "${FPGA_PLATFORM_ADI_IPS[@]}"; do
    name=$(basename "$ip")
    if [[ ! -f "$hdl/library/$ip/component.xml" ]]; then
      echo "$ip"
    fi
  done
}

fpga_platform_require_adi_libs() {
  local root hdl missing
  root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
  hdl=${ADI_HDL_DIR:-$root/thirdparty/analogdevicesinc/hdl}
  missing=$(fpga_platform_adi_ips_missing "$hdl")
  if [[ -z "$missing" ]]; then
    return 0
  fi
  echo "error: ADI library IPs are not packaged for Vivado (missing component.xml):" >&2
  while IFS= read -r ip; do
    [[ -n "$ip" ]] && echo "  - library/$ip" >&2
  done <<<"$missing"
  echo "Run once: projects/fpga-platform/scripts/build-libs.sh" >&2
  echo "Or use:   projects/fpga-platform/scripts/build.sh --with-libs ..." >&2
  return 1
}