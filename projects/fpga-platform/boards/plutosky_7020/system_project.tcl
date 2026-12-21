###############################################################################
## fpga-platform — PlutoSky 7020 (xc7z020clg400-2) project entrypoint
## Reconstructed for Vivado 2026.1 from hdl_2026_r1 projects/pluto + the
## PlutoSky-7020 vendor hardware deltas (see README.md truth table).
## SPDX short identifier: ADIBSD (derived from Analog Devices pluto project)
###############################################################################

source $::env(ADI_HDL_DIR)/scripts/adi_env.tcl
source $ad_hdl_dir/projects/scripts/adi_project_xilinx.tcl
source $ad_hdl_dir/projects/scripts/adi_board.tcl

if {[info exists ::env(FPGA_PLATFORM_DIR)]} {
  source [file join $::env(FPGA_PLATFORM_DIR) scripts fpga_platform_design.tcl]
}

adi_project_create plutosky_7020 0 {} "xc7z020clg400-2"
fpga_platform_clear_board_part

set _fpga_proj_files [list \
  "system_top.v" \
  "system_constr.xdc" \
  "system_constr_impl.xdc" \
  "$ad_hdl_dir/library/common/ad_iobuf.v"]

if {[info exists ::env(FPGA_PLATFORM_DIR)]} {
  lappend _fpga_proj_files "$::env(FPGA_PLATFORM_DIR)/boards/common/adi_methodology_waivers.xdc"
}

if {[info exists ::env(FPGA_PLATFORM_PROFILE)] && $::env(FPGA_PLATFORM_PROFILE) eq "dfe_rf"} {
  lappend _fpga_proj_files "$::env(FPGA_PLATFORM_DIR)/rtl/user_slot/user_slot_cdc.xdc"
} elseif {[info exists ::env(FPGA_PLATFORM_PROFILE)] && ($::env(FPGA_PLATFORM_PROFILE) eq "ofdm_phy" || $::env(FPGA_PLATFORM_PROFILE) eq "ofdm_trx_siso" || $::env(FPGA_PLATFORM_PROFILE) eq "ofdm_rx_mimo")} {
  lappend _fpga_proj_files "$::env(FPGA_PLATFORM_DIR)/rtl/user_slot/user_slot_cdc.xdc"
}

adi_project_files plutosky_7020 $_fpga_proj_files

# OOC blackbox constraints (user_slot_0 CDC, axi_ad9361 false_path, and
# adi_fir_filter_constr.xdc) emit pre-link Vivado 12-180 / Project 1-498
# warnings during synth_1; keep them for implementation and post-synth open_run.
foreach _xdc_pat {*system_constr_impl.xdc *adi_fir_filter_constr.xdc *user_slot_cdc.xdc *ofdm_phy_cdc.xdc *ofdm_trx_siso_cdc.xdc *ofdm_mimo_cdc.xdc *ofdm_tx_mimo_cdc.xdc} {
  set _xdc_f [get_files -quiet $_xdc_pat]
  if {$_xdc_f ne ""} {
    set_property USED_IN_SYNTHESIS false $_xdc_f
  }
}

fpga_platform_impl_tune

if {[info exists ::env(FPGA_PLATFORM_PROJECT_ONLY)] && $::env(FPGA_PLATFORM_PROJECT_ONLY) ne ""} {
  puts "INFO: FPGA_PLATFORM_PROJECT_ONLY — project on disk, skipping synth/implementation."
} elseif {[info exists ::env(FPGA_PLATFORM_SYNTH_ONLY)] && $::env(FPGA_PLATFORM_SYNTH_ONLY) ne ""} {
  fpga_platform_synth_only plutosky_7020
} else {
  adi_project_run plutosky_7020
  fpga_platform_signoff_reports
  source $ad_hdl_dir/library/axi_ad9361/axi_ad9361_delay.tcl
}
