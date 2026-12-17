###############################################################################
## fpga-platform — ZedBoard + AD-FMCOMMS2/3 (xc7z020clg484-1) project entrypoint
## Reconstructed for Vivado 2026.1 from hdl_2026_r1 projects/fmcomms2/zed
## with direct l_clk DMAC datapath (no util_wfifo/util_clkdiv) and user_slot_0.
## SPDX short identifier: ADIBSD
###############################################################################

source $::env(ADI_HDL_DIR)/scripts/adi_env.tcl
source $ad_hdl_dir/projects/scripts/adi_project_xilinx.tcl
source $ad_hdl_dir/projects/scripts/adi_board.tcl
set ADI_POST_ROUTE_SCRIPT [file normalize $ad_hdl_dir/projects/scripts/auto_timing_fix_xilinx.tcl]

if {[info exists ::env(FPGA_PLATFORM_DIR)]} {
  source [file join $::env(FPGA_PLATFORM_DIR) scripts fpga_platform_design.tcl]
}

set _zed_board [lindex [lsearch -all -inline [get_board_parts] *zed*] end]
if {$_zed_board eq ""} {
  set _zed_board "not-applicable"
}

adi_project_create zedboard_fmcomms2 0 {} "xc7z020clg484-1" $_zed_board

set _fpga_profile [expr {[info exists ::env(FPGA_PLATFORM_PROFILE)] ? $::env(FPGA_PLATFORM_PROFILE) : "bypass"}]

set _fpga_proj_files [list \
  "system_top.v" \
  "system_constr.xdc" \
  "$ad_hdl_dir/library/common/ad_iobuf.v" \
  "$ad_hdl_dir/projects/common/zed/zed_system_constr.xdc"]

if {[info exists ::env(FPGA_PLATFORM_DIR)]} {
  lappend _fpga_proj_files "$::env(FPGA_PLATFORM_DIR)/boards/common/adi_methodology_waivers.xdc"
}

if {$_fpga_profile eq "dfe_rf" || $_fpga_profile eq "ofdm_phy" || $_fpga_profile eq "ofdm_trx_siso" || $_fpga_profile eq "ofdm_rx_mimo"} {
  lappend _fpga_proj_files "$::env(FPGA_PLATFORM_DIR)/rtl/user_slot/user_slot_cdc.xdc"
}
if {$_fpga_profile eq "ofdm_phy" || $_fpga_profile eq "ofdm_trx_siso" || $_fpga_profile eq "ofdm_rx_mimo"} {
  lappend _fpga_proj_files "system_constr_ofdm.xdc"
} else {
  lappend _fpga_proj_files "system_constr_clk250.xdc"
}

adi_project_files zedboard_fmcomms2 $_fpga_proj_files

# Upstream zed_system_constr.xdc targets PS7 EMIOSPI* pins inside the BD, and
# user_slot_0 CDC XDCs target cells inside the OOC user_slot_0 blackbox, which
# emit pre-link OOC synth_1 Vivado 12-180/12-508 + Project 1-498 warnings; keep
# them for implementation/post-link timing without false synthesis warnings.
foreach _xdc_pat {*zed_system_constr.xdc *user_slot_cdc.xdc *ofdm_phy_cdc.xdc *ofdm_trx_siso_cdc.xdc *ofdm_mimo_cdc.xdc} {
  set _xdc_f [get_files -quiet $_xdc_pat]
  if {$_xdc_f ne ""} {
    set_property USED_IN_SYNTHESIS false $_xdc_f
  }
}

fpga_platform_impl_tune

if {[info exists ::env(FPGA_PLATFORM_PROJECT_ONLY)] && $::env(FPGA_PLATFORM_PROJECT_ONLY) ne ""} {
  puts "INFO: FPGA_PLATFORM_PROJECT_ONLY — project on disk, skipping synth/implementation."
} elseif {[info exists ::env(FPGA_PLATFORM_SYNTH_ONLY)] && $::env(FPGA_PLATFORM_SYNTH_ONLY) ne ""} {
  fpga_platform_synth_only zedboard_fmcomms2
} else {
  adi_project_run zedboard_fmcomms2
  fpga_platform_signoff_reports
  source $ad_hdl_dir/library/axi_ad9361/axi_ad9361_delay.tcl
}
