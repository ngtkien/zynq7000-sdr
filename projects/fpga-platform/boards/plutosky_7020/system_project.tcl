###############################################################################
## fpga-platform — PlutoSky 7020 (xc7z020clg400-2) project entrypoint
## Reconstructed for Vivado 2026.1 from hdl_2026_r1 projects/pluto + the
## PlutoSky-7020 vendor hardware deltas (see README.md truth table).
## SPDX short identifier: ADIBSD (derived from Analog Devices pluto project)
###############################################################################

source $::env(ADI_HDL_DIR)/scripts/adi_env.tcl
source $ad_hdl_dir/projects/scripts/adi_project_xilinx.tcl
source $ad_hdl_dir/projects/scripts/adi_board.tcl

adi_project_create plutosky_7020 0 {} "xc7z020clg400-2"

adi_project_files plutosky_7020 [list \
  "system_top.v" \
  "system_constr.xdc" \
  "$ad_hdl_dir/library/common/ad_iobuf.v"]

set_property is_enabled false [get_files  *system_sys_ps7_0.xdc]
adi_project_run plutosky_7020
source $ad_hdl_dir/library/axi_ad9361/axi_ad9361_delay.tcl
