# shellcheck shell=bash
# Shared ADI library IP list and preflight helpers for fpga-platform.

FPGA_PLATFORM_ADI_IPS_COMMON=(
  axi_ad9361
  axi_dmac
  util_pack/util_cpack2
  util_pack/util_upack2
)

FPGA_PLATFORM_ADI_IPS_PLUTOSKY=(
  axi_tdd
  util_pulse_gen
)

FPGA_PLATFORM_ADI_IPS_ZEDBOARD=(
  axi_clkgen
  axi_hdmi_tx
  axi_i2s_adi
  axi_spdif_tx
  axi_sysid
  sysid_rom
  util_i2c_mixer
  util_tdd_sync
)

# Combined default IP list across all supported boards.
FPGA_PLATFORM_ADI_IPS=(
  "${FPGA_PLATFORM_ADI_IPS_COMMON[@]}"
  "${FPGA_PLATFORM_ADI_IPS_PLUTOSKY[@]}"
  "${FPGA_PLATFORM_ADI_IPS_ZEDBOARD[@]}"
)

# Print the ADI library IPs required for one board (or all boards when empty).
fpga_platform_adi_ips_for_board() {
  local board=${1:-all}
  case "$board" in
    plutosky_7020)
      printf '%s\n' "${FPGA_PLATFORM_ADI_IPS_COMMON[@]}" "${FPGA_PLATFORM_ADI_IPS_PLUTOSKY[@]}"
      ;;
    zedboard_fmcomms2)
      printf '%s\n' "${FPGA_PLATFORM_ADI_IPS_COMMON[@]}" "${FPGA_PLATFORM_ADI_IPS_ZEDBOARD[@]}"
      ;;
    all|"")
      printf '%s\n' "${FPGA_PLATFORM_ADI_IPS[@]}"
      ;;
    *)
      echo "error: unknown board '$board' in fpga_platform_adi_ips_for_board" >&2
      return 2
      ;;
  esac
}

# Print one missing IP path per line (empty if all present).
fpga_platform_adi_ips_missing() {
  local hdl=${1:?hdl tree root}
  local board=${2:-all}
  local ip
  while IFS= read -r ip; do
    [[ -n "$ip" ]] || continue
    if [[ ! -f "$hdl/library/$ip/component.xml" ]]; then
      echo "$ip"
    fi
  done < <(fpga_platform_adi_ips_for_board "$board")
}

fpga_platform_require_adi_libs() {
  local board=${1:-all}
  local root hdl missing
  root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
  hdl=${ADI_HDL_DIR:-$root/thirdparty/analogdevicesinc/hdl}
  missing=$(fpga_platform_adi_ips_missing "$hdl" "$board")
  if [[ -z "$missing" ]]; then
    return 0
  fi
  echo "error: ADI library IPs are not packaged for Vivado (missing component.xml):" >&2
  while IFS= read -r ip; do
    [[ -n "$ip" ]] && echo "  - library/$ip" >&2
  done <<<"$missing"
  echo "Run once: projects/fpga-platform/scripts/build-libs.sh $board" >&2
  echo "Or use:   projects/fpga-platform/scripts/build.sh --with-libs $board ..." >&2
  return 1
}
