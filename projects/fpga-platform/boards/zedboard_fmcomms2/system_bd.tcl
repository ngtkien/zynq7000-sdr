###############################################################################
## fpga-platform — ZedBoard + AD-FMCOMMS2/3 (xc7z020clg484-1) block design
##
## Derived from hdl_2026_r1 projects/common/zed/zed_system_bd.tcl and
## projects/fmcomms2/common/fmcomms2_bd.tcl, adapted so:
##   1) zed_system_bd peripherals stay at stock ADI Kuiper DTB addresses;
##   2) axi_ad9361, util_cpack2, util_upack2, and AXI DMACs run directly in
##      axi_ad9361/l_clk (omitting util_wfifo/util_rfifo/util_clkdiv so gated
##      0x07A5 bursts with arbitrary word counts never stall in an 8-sample FIFO);
##   3) user_slot_0 @ 0x43C00000 supports all shared fpga-platform profiles
##      (bypass, dfe_rf, ofdm_phy, ofdm_trx_siso, ofdm_rx_mimo).
##
## SPDX short identifier: ADIBSD
###############################################################################

# Vivado message overrides (after adi_xilinx_msg.tcl inside adi_project_create).
if {[info exists ::env(FPGA_PLATFORM_DIR)]} {
  set _fpga_platform_msg [file normalize \
    [file join $::env(FPGA_PLATFORM_DIR) scripts fpga_platform_vivado_msg.tcl]]
  if {[file exists $_fpga_platform_msg]} {
    source $_fpga_platform_msg
  }
}

set fpga_profile [expr {[info exists ::env(FPGA_PLATFORM_PROFILE)] ? $::env(FPGA_PLATFORM_PROFILE) : "bypass"}]
puts "INFO: fpga-platform zedboard_fmcomms2 profile = $fpga_profile"
if {$fpga_profile ne "bypass" && $fpga_profile ne "dfe_rf" && $fpga_profile ne "ofdm_phy" && $fpga_profile ne "ofdm_trx_siso" && $fpga_profile ne "ofdm_rx_mimo"} {
  error "ERROR: unknown FPGA_PLATFORM_PROFILE '$fpga_profile' (expected bypass, dfe_rf, ofdm_phy, ofdm_trx_siso, or ofdm_rx_mimo)"
}

# Stock ZedBoard PS7 + HDMI + I2S + SPDIF + IIC_FMC + SYSID shell
source $ad_hdl_dir/projects/common/zed/zed_system_bd.tcl
source $ad_hdl_dir/projects/scripts/adi_pd.tcl

# Keep ADI Kuiper sysid compatible with [fmcomms2] on [zed] while tagging profile
ad_ip_parameter axi_sysid_0 CONFIG.ROM_ADDR_BITS 9
ad_ip_parameter rom_sys_0 CONFIG.PATH_TO_FILE "$mem_init_sys_file_path/mem_init_sys.txt"
ad_ip_parameter rom_sys_0 CONFIG.ROM_ADDR_BITS 9

set _orig_project_name [expr {[info exists project_name] ? $project_name : "zedboard_fmcomms2"}]
set project_name "fmcomms2_zed"
sysid_gen_sys_init_file "fpga-platform:${fpga_profile}"
set project_name $_orig_project_name

# AD9361 FMC LVDS ports + TDD sync ports
create_bd_port -dir I rx_clk_in_p
create_bd_port -dir I rx_clk_in_n
create_bd_port -dir I rx_frame_in_p
create_bd_port -dir I rx_frame_in_n
create_bd_port -dir I -from 5 -to 0 rx_data_in_p
create_bd_port -dir I -from 5 -to 0 rx_data_in_n

create_bd_port -dir O tx_clk_out_p
create_bd_port -dir O tx_clk_out_n
create_bd_port -dir O tx_frame_out_p
create_bd_port -dir O tx_frame_out_n
create_bd_port -dir O -from 5 -to 0 tx_data_out_p
create_bd_port -dir O -from 5 -to 0 tx_data_out_n

create_bd_port -dir O enable
create_bd_port -dir O txnrx
create_bd_port -dir I up_enable
create_bd_port -dir I up_txnrx

create_bd_port -dir O tdd_sync_o
create_bd_port -dir I tdd_sync_i
create_bd_port -dir O tdd_sync_t

# AD9361 core (LVDS DDR 2R2T, fmcomms2/zed ADC_INIT_DELAY=23, TDD_DISABLE=1)
ad_ip_instance axi_ad9361 axi_ad9361
ad_ip_parameter axi_ad9361 CONFIG.ID 0
ad_ip_parameter axi_ad9361 CONFIG.CMOS_OR_LVDS_N 0
ad_ip_parameter axi_ad9361 CONFIG.MODE_1R1T 0
ad_ip_parameter axi_ad9361 CONFIG.ADC_INIT_DELAY 23
ad_ip_parameter axi_ad9361 CONFIG.TDD_DISABLE 1
ad_ip_parameter axi_ad9361 CONFIG.DAC_DDS_TYPE 1
ad_ip_parameter axi_ad9361 CONFIG.DAC_DDS_CORDIC_DW 14

ad_connect $sys_iodelay_clk axi_ad9361/delay_clk
ad_connect axi_ad9361/l_clk axi_ad9361/clk
ad_connect rx_clk_in_p axi_ad9361/rx_clk_in_p
ad_connect rx_clk_in_n axi_ad9361/rx_clk_in_n
ad_connect rx_frame_in_p axi_ad9361/rx_frame_in_p
ad_connect rx_frame_in_n axi_ad9361/rx_frame_in_n
ad_connect rx_data_in_p axi_ad9361/rx_data_in_p
ad_connect rx_data_in_n axi_ad9361/rx_data_in_n
ad_connect tx_clk_out_p axi_ad9361/tx_clk_out_p
ad_connect tx_clk_out_n axi_ad9361/tx_clk_out_n
ad_connect tx_frame_out_p axi_ad9361/tx_frame_out_p
ad_connect tx_frame_out_n axi_ad9361/tx_frame_out_n
ad_connect tx_data_out_p axi_ad9361/tx_data_out_p
ad_connect tx_data_out_n axi_ad9361/tx_data_out_n
ad_connect enable axi_ad9361/enable
ad_connect txnrx axi_ad9361/txnrx
ad_connect up_enable axi_ad9361/up_enable
ad_connect up_txnrx axi_ad9361/up_txnrx

# TDD sync block matching fmcomms2_bd.tcl
ad_ip_instance util_tdd_sync util_ad9361_tdd_sync
ad_ip_parameter util_ad9361_tdd_sync CONFIG.TDD_SYNC_PERIOD 10000000
ad_connect $sys_cpu_clk util_ad9361_tdd_sync/clk
ad_connect $sys_cpu_resetn util_ad9361_tdd_sync/rstn
ad_connect util_ad9361_tdd_sync/sync_out axi_ad9361/tdd_sync
ad_connect util_ad9361_tdd_sync/sync_mode axi_ad9361/tdd_sync_cntr
ad_connect tdd_sync_t axi_ad9361/tdd_sync_cntr
ad_connect tdd_sync_o util_ad9361_tdd_sync/sync_out
ad_connect tdd_sync_i util_ad9361_tdd_sync/sync_in

# Pack / Unpack & DMACs directly on axi_ad9361/l_clk (matches plutosky_7020)
ad_ip_instance util_cpack2 cpack { \
  NUM_OF_CHANNELS 4 \
  SAMPLE_DATA_WIDTH 16 \
}
ad_connect axi_ad9361/l_clk cpack/clk
ad_connect axi_ad9361/rst   cpack/reset

# AXI_SLICE_SRC=1 / AXI_SLICE_DEST=1 isolates RAMB36E1 clock-to-out at 250 MHz on -1 speed-grade xc7z020clg484-1 silicon.
ad_ip_instance axi_dmac axi_ad9361_adc_dma
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_TYPE_SRC 2
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_TYPE_DEST 0
ad_ip_parameter axi_ad9361_adc_dma CONFIG.CYCLIC 0
ad_ip_parameter axi_ad9361_adc_dma CONFIG.SYNC_TRANSFER_START 1
ad_ip_parameter axi_ad9361_adc_dma CONFIG.AXI_SLICE_SRC 1
ad_ip_parameter axi_ad9361_adc_dma CONFIG.AXI_SLICE_DEST 1
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_2D_TRANSFER 0
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_SG_TRANSFER 1
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_DATA_WIDTH_SRC 64
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_DATA_WIDTH_SG 64
ad_ip_parameter axi_ad9361_adc_dma CONFIG.CACHE_COHERENT $CACHE_COHERENCY

ad_ip_instance util_upack2 tx_upack { \
  NUM_OF_CHANNELS 4 \
  SAMPLE_DATA_WIDTH 16 \
}
ad_connect axi_ad9361/l_clk tx_upack/clk
ad_connect axi_ad9361/rst   tx_upack/reset

ad_ip_instance axi_dmac axi_ad9361_dac_dma
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_TYPE_SRC 0
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_TYPE_DEST 1
ad_ip_parameter axi_ad9361_dac_dma CONFIG.CYCLIC 1
ad_ip_parameter axi_ad9361_dac_dma CONFIG.AXI_SLICE_SRC 1
ad_ip_parameter axi_ad9361_dac_dma CONFIG.AXI_SLICE_DEST 1
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_2D_TRANSFER 0
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_SG_TRANSFER 1
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_DATA_WIDTH_DEST 64
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_DATA_WIDTH_SG 64
ad_ip_parameter axi_ad9361_dac_dma CONFIG.CACHE_COHERENT $CACHE_COHERENCY

# User DSP slot @ 0x43C00000 (shared RTL across plutosky_7020 & zedboard_fmcomms2)
if {$fpga_profile eq "dfe_rf"} {
  set _slot_dir [file normalize [file join $::env(FPGA_PLATFORM_DIR) rtl user_slot]]
  add_files -norecurse [list \
    [file join $_slot_dir dfe_dc_blocker.v] \
    [file join $_slot_dir dfe_iq_comp.v] \
    [file join $_slot_dir dfe_tx_cfr_ramp.v] \
    [file join $_slot_dir dfe_pwr_meter.v] \
    [file join $_slot_dir user_slot_axi_csr.v] \
    [file join $_slot_dir user_slot_dfe_rf.v]]
  update_compile_order -fileset sources_1

  create_bd_cell -type module -reference user_slot_dfe_rf user_slot_0
  ad_connect axi_ad9361/l_clk user_slot_0/l_clk
  ad_connect axi_ad9361/rst   user_slot_0/l_rst

  # RX ch0 spliced, RX ch1 direct
  ad_connect axi_ad9361/adc_valid_i0  user_slot_0/rx_in_valid_i0
  ad_connect axi_ad9361/adc_enable_i0 user_slot_0/rx_in_enable_i0
  ad_connect axi_ad9361/adc_data_i0   user_slot_0/rx_in_data_i0
  ad_connect axi_ad9361/adc_valid_q0  user_slot_0/rx_in_valid_q0
  ad_connect axi_ad9361/adc_enable_q0 user_slot_0/rx_in_enable_q0
  ad_connect axi_ad9361/adc_data_q0   user_slot_0/rx_in_data_q0

  ad_connect user_slot_0/rx_out_enable_i0 cpack/enable_0
  ad_connect user_slot_0/rx_out_data_i0   cpack/fifo_wr_data_0
  ad_connect user_slot_0/rx_out_enable_q0 cpack/enable_1
  ad_connect user_slot_0/rx_out_data_q0   cpack/fifo_wr_data_1
  ad_connect user_slot_0/rx_out_valid_i0  cpack/fifo_wr_en

  ad_connect axi_ad9361/adc_enable_i1 cpack/enable_2
  ad_connect axi_ad9361/adc_data_i1   cpack/fifo_wr_data_2
  ad_connect axi_ad9361/adc_enable_q1 cpack/enable_3
  ad_connect axi_ad9361/adc_data_q1   cpack/fifo_wr_data_3
} elseif {$fpga_profile eq "ofdm_phy" || $fpga_profile eq "ofdm_trx_siso"} {
  set _slot_dir [file normalize [file join $::env(FPGA_PLATFORM_DIR) rtl user_slot]]
  set _ofdm_dir [file normalize [file join $::env(FPGA_PLATFORM_DIR) rtl ofdm_phy]]
  set _ofdm_rtl [list \
    [file join $_slot_dir dfe_dc_blocker.v] \
    [file join $_slot_dir dfe_iq_comp.v] \
    [file join $_slot_dir dfe_tx_cfr_ramp.v] \
    [file join $_slot_dir dfe_pwr_meter.v] \
    [file join $_ofdm_dir ofdm_async_fifo.v] \
    [file join $_ofdm_dir ofdm_stf_sync.v] \
    [file join $_ofdm_dir ofdm_cordic20.v] \
    [file join $_ofdm_dir ofdm_lts_corr.v] \
    [file join $_ofdm_dir ofdm_fft_sdf.v] \
    [file join $_ofdm_dir ofdm_chan_eq.v] \
    [file join $_ofdm_dir ofdm_demap_deint.v] \
    [file join $_ofdm_dir ofdm_viterbi_k7.v] \
    [file join $_ofdm_dir ofdm_descram_fcs.v] \
    [file join $_ofdm_dir ofdm_rx_decoder.v] \
    [file join $_ofdm_dir ofdm_frame_gate.v] \
    [file join $_ofdm_dir ofdm_phy_csr.v] \
    [file join $_ofdm_dir user_slot_ofdm_phy.v]]
  if {$fpga_profile eq "ofdm_trx_siso"} {
    lappend _ofdm_rtl \
      [file join $_ofdm_dir ofdm_tx_modulator.v] \
      [file join $_ofdm_dir user_slot_ofdm_trx_siso.v]
  }
  add_files -norecurse $_ofdm_rtl
  add_files -fileset constrs_1 -norecurse [file join $_ofdm_dir ofdm_phy_cdc.xdc]
  if {$fpga_profile eq "ofdm_trx_siso"} {
    add_files -fileset constrs_1 -norecurse [file join $_ofdm_dir ofdm_trx_siso_cdc.xdc]
  }
  update_compile_order -fileset sources_1

  if {$fpga_profile eq "ofdm_trx_siso"} {
    create_bd_cell -type module -reference user_slot_ofdm_trx_siso user_slot_0
  } else {
    create_bd_cell -type module -reference user_slot_ofdm_phy user_slot_0
  }
  ad_connect axi_ad9361/l_clk user_slot_0/l_clk
  ad_connect axi_ad9361/rst   user_slot_0/l_rst

  # RX ch0 spliced; ch1 gated off to prevent unaligned interleaving in ofdm_gate_en=1
  ad_connect axi_ad9361/adc_valid_i0  user_slot_0/rx_in_valid_i0
  ad_connect axi_ad9361/adc_enable_i0 user_slot_0/rx_in_enable_i0
  ad_connect axi_ad9361/adc_data_i0   user_slot_0/rx_in_data_i0
  ad_connect axi_ad9361/adc_valid_q0  user_slot_0/rx_in_valid_q0
  ad_connect axi_ad9361/adc_enable_q0 user_slot_0/rx_in_enable_q0
  ad_connect axi_ad9361/adc_data_q0   user_slot_0/rx_in_data_q0

  ad_connect user_slot_0/rx_out_enable_i0 cpack/enable_0
  ad_connect user_slot_0/rx_out_data_i0   cpack/fifo_wr_data_0
  ad_connect user_slot_0/rx_out_enable_q0 cpack/enable_1
  ad_connect user_slot_0/rx_out_data_q0   cpack/fifo_wr_data_1
  ad_connect user_slot_0/rx_out_valid_i0  cpack/fifo_wr_en

  ad_connect GND cpack/enable_2
  ad_connect axi_ad9361/adc_data_i1 cpack/fifo_wr_data_2
  ad_connect GND cpack/enable_3
  ad_connect axi_ad9361/adc_data_q1 cpack/fifo_wr_data_3
} elseif {$fpga_profile eq "ofdm_rx_mimo"} {
  set _slot_dir [file normalize [file join $::env(FPGA_PLATFORM_DIR) rtl user_slot]]
  set _ofdm_dir [file normalize [file join $::env(FPGA_PLATFORM_DIR) rtl ofdm_phy]]
  set _mimo_dir [file normalize [file join $::env(FPGA_PLATFORM_DIR) rtl ofdm_mimo]]
  add_files -norecurse [list \
    [file join $_slot_dir dfe_dc_blocker.v] \
    [file join $_slot_dir dfe_iq_comp.v] \
    [file join $_slot_dir dfe_tx_cfr_ramp.v] \
    [file join $_slot_dir dfe_pwr_meter.v] \
    [file join $_ofdm_dir ofdm_async_fifo.v] \
    [file join $_ofdm_dir ofdm_stf_sync.v] \
    [file join $_ofdm_dir ofdm_cordic20.v] \
    [file join $_ofdm_dir ofdm_lts_corr.v] \
    [file join $_ofdm_dir ofdm_fft_sdf.v] \
    [file join $_ofdm_dir ofdm_chan_eq.v] \
    [file join $_ofdm_dir ofdm_demap_deint.v] \
    [file join $_ofdm_dir ofdm_viterbi_k7.v] \
    [file join $_ofdm_dir ofdm_descram_fcs.v] \
    [file join $_ofdm_dir ofdm_frame_gate.v] \
    [file join $_mimo_dir ofdm_mimo_csr.v] \
    [file join $_mimo_dir ofdm_mimo_chan_eq.v] \
    [file join $_mimo_dir ofdm_mimo_rx_decoder.v] \
    [file join $_mimo_dir user_slot_ofdm_mimo.v]]
  add_files -fileset constrs_1 -norecurse [file join $_mimo_dir ofdm_mimo_cdc.xdc]
  update_compile_order -fileset sources_1

  create_bd_cell -type module -reference user_slot_ofdm_mimo user_slot_0
  ad_connect axi_ad9361/l_clk user_slot_0/l_clk
  ad_connect axi_ad9361/rst   user_slot_0/l_rst

  # Dual-channel (ch0 + ch1) synchronized through user_slot_0 (7 l_clk latency)
  ad_connect axi_ad9361/adc_valid_i0  user_slot_0/rx_in_valid_i0
  ad_connect axi_ad9361/adc_enable_i0 user_slot_0/rx_in_enable_i0
  ad_connect axi_ad9361/adc_data_i0   user_slot_0/rx_in_data_i0
  ad_connect axi_ad9361/adc_valid_q0  user_slot_0/rx_in_valid_q0
  ad_connect axi_ad9361/adc_enable_q0 user_slot_0/rx_in_enable_q0
  ad_connect axi_ad9361/adc_data_q0   user_slot_0/rx_in_data_q0

  ad_connect axi_ad9361/adc_valid_i1  user_slot_0/rx_in_valid_i1
  ad_connect axi_ad9361/adc_enable_i1 user_slot_0/rx_in_enable_i1
  ad_connect axi_ad9361/adc_data_i1   user_slot_0/rx_in_data_i1
  ad_connect axi_ad9361/adc_valid_q1  user_slot_0/rx_in_valid_q1
  ad_connect axi_ad9361/adc_enable_q1 user_slot_0/rx_in_enable_q1
  ad_connect axi_ad9361/adc_data_q1   user_slot_0/rx_in_data_q1

  ad_connect user_slot_0/rx_out_enable_i0 cpack/enable_0
  ad_connect user_slot_0/rx_out_data_i0   cpack/fifo_wr_data_0
  ad_connect user_slot_0/rx_out_enable_q0 cpack/enable_1
  ad_connect user_slot_0/rx_out_data_q0   cpack/fifo_wr_data_1
  ad_connect user_slot_0/rx_out_valid_i0  cpack/fifo_wr_en

  ad_connect user_slot_0/rx_out_enable_i1 cpack/enable_2
  ad_connect user_slot_0/rx_out_data_i1   cpack/fifo_wr_data_2
  ad_connect user_slot_0/rx_out_enable_q1 cpack/enable_3
  ad_connect user_slot_0/rx_out_data_q1   cpack/fifo_wr_data_3
} else {
  # bypass (direct 2R2T AD9361 <-> DMA)
  ad_connect axi_ad9361/adc_enable_i0 cpack/enable_0
  ad_connect axi_ad9361/adc_data_i0   cpack/fifo_wr_data_0
  ad_connect axi_ad9361/adc_enable_q0 cpack/enable_1
  ad_connect axi_ad9361/adc_data_q0   cpack/fifo_wr_data_1
  ad_connect axi_ad9361/adc_valid_i0  cpack/fifo_wr_en

  ad_connect axi_ad9361/adc_enable_i1 cpack/enable_2
  ad_connect axi_ad9361/adc_data_i1   cpack/fifo_wr_data_2
  ad_connect axi_ad9361/adc_enable_q1 cpack/enable_3
  ad_connect axi_ad9361/adc_data_q1   cpack/fifo_wr_data_3
}

ad_connect axi_ad9361/l_clk              axi_ad9361_adc_dma/fifo_wr_clk
ad_connect cpack/packed_fifo_wr          axi_ad9361_adc_dma/fifo_wr
ad_connect cpack/packed_sync             axi_ad9361_adc_dma/sync
ad_connect cpack/fifo_wr_overflow        axi_ad9361/adc_dovf
ad_connect $sys_cpu_resetn               axi_ad9361_adc_dma/m_dest_axi_aresetn
ad_connect $sys_cpu_resetn               axi_ad9361_adc_dma/m_sg_axi_aresetn

# TX path: DMA -> tx_upack -> (optional user_slot_0 ch0) -> axi_ad9361
ad_connect axi_ad9361/dac_enable_i0 tx_upack/enable_0
ad_connect axi_ad9361/dac_enable_q0 tx_upack/enable_1
ad_connect axi_ad9361/dac_enable_i1 tx_upack/enable_2
ad_connect axi_ad9361/dac_enable_q1 tx_upack/enable_3

if {$fpga_profile ne "bypass"} {
  ad_connect axi_ad9361/dac_enable_i0 user_slot_0/tx_enable_i0
  ad_connect axi_ad9361/dac_valid_i0  user_slot_0/tx_valid_i0
  ad_connect tx_upack/fifo_rd_data_0  user_slot_0/tx_in_data_i0
  ad_connect user_slot_0/tx_out_data_i0 axi_ad9361/dac_data_i0

  ad_connect axi_ad9361/dac_enable_q0 user_slot_0/tx_enable_q0
  ad_connect axi_ad9361/dac_valid_q0  user_slot_0/tx_valid_q0
  ad_connect tx_upack/fifo_rd_data_1  user_slot_0/tx_in_data_q0
  ad_connect user_slot_0/tx_out_data_q0 axi_ad9361/dac_data_q0
} else {
  ad_connect tx_upack/fifo_rd_data_0 axi_ad9361/dac_data_i0
  ad_connect tx_upack/fifo_rd_data_1 axi_ad9361/dac_data_q0
}

ad_connect tx_upack/fifo_rd_data_2 axi_ad9361/dac_data_i1
ad_connect tx_upack/fifo_rd_data_3 axi_ad9361/dac_data_q1

ad_ip_instance ilvector_logic dac_valid_or [list \
  C_OPERATION {or} \
  C_SIZE 1]
ad_connect axi_ad9361/dac_valid_i0   dac_valid_or/Op1
ad_connect axi_ad9361/dac_valid_i1   dac_valid_or/Op2
ad_connect dac_valid_or/Res          tx_upack/fifo_rd_en
ad_connect tx_upack/fifo_rd_underflow axi_ad9361/dac_dunf

ad_connect axi_ad9361/l_clk          axi_ad9361_dac_dma/m_axis_aclk
ad_connect axi_ad9361_dac_dma/m_axis tx_upack/s_axis
ad_connect $sys_cpu_resetn           axi_ad9361_dac_dma/m_src_axi_aresetn
ad_connect $sys_cpu_resetn           axi_ad9361_dac_dma/m_sg_axi_aresetn

# AXI interconnects matching ADI Kuiper zynq-zed-adv7511-ad9361-fmcomms2-3.dts + user_slot_0
ad_cpu_interconnect 0x79020000 axi_ad9361
ad_cpu_interconnect 0x7C400000 axi_ad9361_adc_dma
ad_cpu_interconnect 0x7C420000 axi_ad9361_dac_dma
if {$fpga_profile ne "bypass"} {
  ad_cpu_interconnect 0x43C00000 user_slot_0 s_axi
}

ad_mem_hp1_interconnect $sys_cpu_clk sys_ps7/S_AXI_HP1
ad_mem_hp1_interconnect $sys_cpu_clk axi_ad9361_adc_dma/m_dest_axi
ad_mem_hp1_interconnect $sys_cpu_clk axi_ad9361_adc_dma/m_sg_axi
ad_mem_hp2_interconnect $sys_cpu_clk sys_ps7/S_AXI_HP2
ad_mem_hp2_interconnect $sys_cpu_clk axi_ad9361_dac_dma/m_src_axi
ad_mem_hp2_interconnect $sys_cpu_clk axi_ad9361_dac_dma/m_sg_axi

# Interrupts matching zynq-zed-adv7511-ad9361-fmcomms2-3.dts (57=In13, 56=In12)
ad_cpu_interrupt ps-13 mb-12 axi_ad9361_adc_dma/irq
ad_cpu_interrupt ps-12 mb-13 axi_ad9361_dac_dma/irq
