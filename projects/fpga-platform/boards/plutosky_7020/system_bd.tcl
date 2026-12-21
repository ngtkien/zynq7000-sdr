###############################################################################
## fpga-platform — PlutoSky 7020 block design script
##
## Derived from hdl_2026_r1 projects/pluto/system_bd.tcl with the PlutoSky-7020
## hardware deltas applied (source: vendor patch plutosky-7020-plutosdr-fw-v0.38):
##   - package clg400, MIO bank0 3.3V, ENET0 on MIO 16..27 + MDIO 52..53
##   - UART1 on MIO 8..9, SD0 enabled (50 MHz), USB0 reset on MIO 46
##   - DDR MT41K256M16 32-bit bus, HP address segments widened to 1 GiB
##   - AD9361 LVDS interface (CMOS_OR_LVDS_N=0), ADC_INIT_DELAY 30
##
## Deliberate deviation from the vendor design: the axi_tdd engine (present in
## the modern upstream pluto design) is KEPT. It is disabled by default in FDD
## operation, costs little logic, and provides microsecond burst/TDD control
## for later RF front-end optimization profiles.
##
## SPDX short identifier: ADIBSD (derived from Analog Devices pluto project)
###############################################################################

# Vivado message overrides (after adi_xilinx_msg.tcl inside adi_project_create).
if {[info exists ::env(FPGA_PLATFORM_DIR)]} {
  set _fpga_platform_msg [file normalize \
    [file join $::env(FPGA_PLATFORM_DIR) scripts fpga_platform_vivado_msg.tcl]]
  if {[file exists $_fpga_platform_msg]} {
    source $_fpga_platform_msg
  }
}

# create board design
source $ad_hdl_dir/projects/common/xilinx/adi_fir_filter_bd.tcl
source $ad_hdl_dir/library/axi_tdd/scripts/axi_tdd.tcl

# default ports

create_bd_intf_port -mode Master -vlnv xilinx.com:interface:ddrx_rtl:1.0 ddr
create_bd_intf_port -mode Master -vlnv xilinx.com:display_processing_system7:fixedio_rtl:1.0 fixed_io

create_bd_port -dir O spi0_csn_2_o
create_bd_port -dir O spi0_csn_1_o
create_bd_port -dir O spi0_csn_0_o
create_bd_port -dir I spi0_csn_i
create_bd_port -dir I spi0_clk_i
create_bd_port -dir O spi0_clk_o
create_bd_port -dir I spi0_sdo_i
create_bd_port -dir O spi0_sdo_o
create_bd_port -dir I spi0_sdi_i

create_bd_port -dir I -from 17 -to 0 gpio_i
create_bd_port -dir O -from 17 -to 0 gpio_o
create_bd_port -dir O -from 17 -to 0 gpio_t

create_bd_port -dir O spi_csn_o
create_bd_port -dir I spi_csn_i
create_bd_port -dir I spi_clk_i
create_bd_port -dir O spi_clk_o
create_bd_port -dir I spi_sdo_i
create_bd_port -dir O spi_sdo_o
create_bd_port -dir I spi_sdi_i

create_bd_port -dir O txdata_o
create_bd_port -dir I tdd_ext_sync

# instance: sys_ps7

ad_ip_instance processing_system7 sys_ps7

# ps7 settings — PlutoSky 7020 (clg400), see README.md truth table

ad_ip_parameter sys_ps7 CONFIG.PCW_PRESET_BANK0_VOLTAGE {LVCMOS 3.3V}
ad_ip_parameter sys_ps7 CONFIG.PCW_PRESET_BANK1_VOLTAGE {LVCMOS 1.8V}
ad_ip_parameter sys_ps7 CONFIG.PCW_PACKAGE_NAME clg400
ad_ip_parameter sys_ps7 CONFIG.PCW_GPIO_MIO_GPIO_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_ENET0_PERIPHERAL_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_ENET0_ENET0_IO "MIO 16 .. 27"
ad_ip_parameter sys_ps7 CONFIG.PCW_ENET0_GRP_MDIO_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_ENET0_GRP_MDIO_IO "MIO 52 .. 53"

ad_ip_parameter sys_ps7 CONFIG.PCW_USE_S_AXI_HP1 1
ad_ip_parameter sys_ps7 CONFIG.PCW_USE_S_AXI_HP2 1
ad_ip_parameter sys_ps7 CONFIG.PCW_EN_CLK1_PORT 1
ad_ip_parameter sys_ps7 CONFIG.PCW_EN_RST1_PORT 1
ad_ip_parameter sys_ps7 CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ 100.0
ad_ip_parameter sys_ps7 CONFIG.PCW_FPGA1_PERIPHERAL_FREQMHZ 200.0

ad_ip_parameter sys_ps7 CONFIG.PCW_GPIO_EMIO_GPIO_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_GPIO_EMIO_GPIO_IO 18
ad_ip_parameter sys_ps7 CONFIG.PCW_SPI1_PERIPHERAL_ENABLE 0
ad_ip_parameter sys_ps7 CONFIG.PCW_I2C0_PERIPHERAL_ENABLE 0
ad_ip_parameter sys_ps7 CONFIG.PCW_SD0_PERIPHERAL_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_SDIO_PERIPHERAL_FREQMHZ 50
ad_ip_parameter sys_ps7 CONFIG.PCW_UART1_PERIPHERAL_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_UART1_UART1_IO {MIO 8 .. 9}
ad_ip_parameter sys_ps7 CONFIG.PCW_I2C1_PERIPHERAL_ENABLE 0
ad_ip_parameter sys_ps7 CONFIG.PCW_QSPI_PERIPHERAL_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_QSPI_GRP_SINGLE_SS_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_SPI0_PERIPHERAL_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_SPI0_SPI0_IO EMIO
ad_ip_parameter sys_ps7 CONFIG.PCW_TTC0_PERIPHERAL_ENABLE 0
ad_ip_parameter sys_ps7 CONFIG.PCW_USE_FABRIC_INTERRUPT 1
ad_ip_parameter sys_ps7 CONFIG.PCW_USB0_PERIPHERAL_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_GPIO_MIO_GPIO_IO MIO
ad_ip_parameter sys_ps7 CONFIG.PCW_USB0_RESET_IO {MIO 46}
ad_ip_parameter sys_ps7 CONFIG.PCW_USB0_RESET_ENABLE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_IRQ_F2P_INTR 1
ad_ip_parameter sys_ps7 CONFIG.PCW_IRQ_F2P_MODE REVERSE
ad_ip_parameter sys_ps7 CONFIG.PCW_MIO_0_PULLUP {enabled}
ad_ip_parameter sys_ps7 CONFIG.PCW_MIO_9_PULLUP {enabled}
ad_ip_parameter sys_ps7 CONFIG.PCW_MIO_10_PULLUP {enabled}
ad_ip_parameter sys_ps7 CONFIG.PCW_MIO_11_PULLUP {enabled}
ad_ip_parameter sys_ps7 CONFIG.PCW_MIO_48_PULLUP {enabled}
ad_ip_parameter sys_ps7 CONFIG.PCW_MIO_49_PULLUP {disabled}
ad_ip_parameter sys_ps7 CONFIG.PCW_MIO_53_PULLUP {enabled}

# DDR MT41K256M16 HA-125 (32-bit bus, 1 GiB total on PlutoSky 7020)

ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_PARTNO {MT41K256M16 RE-125}
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_BUS_WIDTH {32 Bit}
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_USE_INTERNAL_VREF 0
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_TRAIN_WRITE_LEVEL 1
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_TRAIN_READ_GATE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_TRAIN_DATA_EYE 1
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_DQS_TO_CLK_DELAY_0 0.048
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_DQS_TO_CLK_DELAY_1 0.050
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_BOARD_DELAY0 0.241
ad_ip_parameter sys_ps7 CONFIG.PCW_UIPARAM_DDR_BOARD_DELAY1 0.240

ad_ip_instance ilconcat sys_concat_intc
ad_ip_parameter sys_concat_intc CONFIG.NUM_PORTS 16

ad_ip_instance proc_sys_reset sys_rstgen
ad_ip_parameter sys_rstgen CONFIG.C_EXT_RST_WIDTH 1

# system reset/clock definitions

# add external spi

ad_ip_instance axi_quad_spi axi_spi
ad_ip_parameter axi_spi CONFIG.C_USE_STARTUP 0
ad_ip_parameter axi_spi CONFIG.C_NUM_SS_BITS 1
ad_ip_parameter axi_spi CONFIG.C_SCK_RATIO 8

ad_connect  sys_cpu_clk sys_ps7/FCLK_CLK0
ad_connect  sys_200m_clk sys_ps7/FCLK_CLK1
ad_connect  sys_cpu_reset sys_rstgen/peripheral_reset
ad_connect  sys_cpu_resetn sys_rstgen/peripheral_aresetn
ad_connect  sys_cpu_clk sys_rstgen/slowest_sync_clk
ad_connect  sys_rstgen/ext_reset_in sys_ps7/FCLK_RESET0_N

# interface connections

ad_connect  ddr sys_ps7/DDR
ad_connect  gpio_i sys_ps7/GPIO_I
ad_connect  gpio_o sys_ps7/GPIO_O
ad_connect  gpio_t sys_ps7/GPIO_T
ad_connect  fixed_io sys_ps7/FIXED_IO

# ps7 spi connections

ad_connect  spi0_csn_2_o sys_ps7/SPI0_SS2_O
ad_connect  spi0_csn_1_o sys_ps7/SPI0_SS1_O
ad_connect  spi0_csn_0_o sys_ps7/SPI0_SS_O
ad_connect  spi0_csn_i sys_ps7/SPI0_SS_I
ad_connect  spi0_clk_i sys_ps7/SPI0_SCLK_I
ad_connect  spi0_clk_o sys_ps7/SPI0_SCLK_O
ad_connect  spi0_sdo_i sys_ps7/SPI0_MOSI_I
ad_connect  spi0_sdo_o sys_ps7/SPI0_MOSI_O
ad_connect  spi0_sdi_i sys_ps7/SPI0_MISO_I

# axi spi connections

ad_connect  sys_cpu_clk  axi_spi/ext_spi_clk
ad_connect  spi_csn_i  axi_spi/ss_i
ad_connect  spi_csn_o  axi_spi/ss_o
ad_connect  spi_clk_i  axi_spi/sck_i
ad_connect  spi_clk_o  axi_spi/sck_o
ad_connect  spi_sdo_i  axi_spi/io0_i
ad_connect  spi_sdo_o  axi_spi/io0_o
ad_connect  spi_sdi_i  axi_spi/io1_i

# interrupts

ad_connect  sys_concat_intc/dout sys_ps7/IRQ_F2P
ad_connect  sys_concat_intc/In15 GND
ad_connect  sys_concat_intc/In14 GND
ad_connect  sys_concat_intc/In13 GND
ad_connect  sys_concat_intc/In12 GND
ad_connect  sys_concat_intc/In11 GND
ad_connect  sys_concat_intc/In10 GND
ad_connect  sys_concat_intc/In9 GND
ad_connect  sys_concat_intc/In8 GND
ad_connect  sys_concat_intc/In7 GND
ad_connect  sys_concat_intc/In6 GND
ad_connect  sys_concat_intc/In5 GND
ad_connect  sys_concat_intc/In4 GND
ad_connect  sys_concat_intc/In3 GND
ad_connect  sys_concat_intc/In2 GND
ad_connect  sys_concat_intc/In1 GND
ad_connect  sys_concat_intc/In0 GND

# iic

create_bd_intf_port -mode Master -vlnv xilinx.com:interface:iic_rtl:1.0 iic_main

ad_ip_instance axi_iic axi_iic_main

ad_connect  iic_main axi_iic_main/iic
ad_cpu_interconnect 0x41600000 axi_iic_main
ad_cpu_interrupt ps-15 mb-15 axi_iic_main/iic2intc_irpt

# ad9361 — LVDS DDR interface (PlutoSky 7020)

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

# ad9361 core(s)

ad_ip_instance axi_ad9361 axi_ad9361
ad_ip_parameter axi_ad9361 CONFIG.ID 0
ad_ip_parameter axi_ad9361 CONFIG.CMOS_OR_LVDS_N 0
ad_ip_parameter axi_ad9361 CONFIG.MODE_1R1T 0
ad_ip_parameter axi_ad9361 CONFIG.ADC_INIT_DELAY 30

ad_ip_instance axi_dmac axi_ad9361_dac_dma
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_TYPE_SRC 0
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_TYPE_DEST 1
ad_ip_parameter axi_ad9361_dac_dma CONFIG.CYCLIC 1
ad_ip_parameter axi_ad9361_dac_dma CONFIG.SYNC_TRANSFER_START 1
ad_ip_parameter axi_ad9361_dac_dma CONFIG.AXI_SLICE_SRC 0
ad_ip_parameter axi_ad9361_dac_dma CONFIG.AXI_SLICE_DEST 0
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_2D_TRANSFER 0
ad_ip_parameter axi_ad9361_dac_dma CONFIG.DMA_DATA_WIDTH_DEST 64

ad_add_interpolation_filter "tx_fir_interpolator" 8 2 1 {61.44} {7.68} \
                             "$ad_hdl_dir/library/util_fir_int/coefile_int.coe"
ad_ip_instance ilslice interp_slice
ad_ip_instance util_upack2 tx_upack

ad_ip_instance axi_dmac axi_ad9361_adc_dma
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_TYPE_SRC 2
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_TYPE_DEST 0
ad_ip_parameter axi_ad9361_adc_dma CONFIG.CYCLIC 0
ad_ip_parameter axi_ad9361_adc_dma CONFIG.SYNC_TRANSFER_START 1
ad_ip_parameter axi_ad9361_adc_dma CONFIG.AXI_SLICE_SRC 0
ad_ip_parameter axi_ad9361_adc_dma CONFIG.AXI_SLICE_DEST 0
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_2D_TRANSFER 0
ad_ip_parameter axi_ad9361_adc_dma CONFIG.DMA_DATA_WIDTH_SRC 64

ad_add_decimation_filter "rx_fir_decimator" 8 2 1 {61.44} {61.44} \
                         "$ad_hdl_dir/library/util_fir_int/coefile_int.coe"
ad_ip_instance ilslice decim_slice
ad_ip_instance util_cpack2 cpack

# connections

ad_connect  rx_clk_in_p axi_ad9361/rx_clk_in_p
ad_connect  rx_clk_in_n axi_ad9361/rx_clk_in_n
ad_connect  rx_frame_in_p axi_ad9361/rx_frame_in_p
ad_connect  rx_frame_in_n axi_ad9361/rx_frame_in_n
ad_connect  rx_data_in_p axi_ad9361/rx_data_in_p
ad_connect  rx_data_in_n axi_ad9361/rx_data_in_n
ad_connect  tx_clk_out_p axi_ad9361/tx_clk_out_p
ad_connect  tx_clk_out_n axi_ad9361/tx_clk_out_n
ad_connect  tx_frame_out_p axi_ad9361/tx_frame_out_p
ad_connect  tx_frame_out_n axi_ad9361/tx_frame_out_n
ad_connect  tx_data_out_p axi_ad9361/tx_data_out_p
ad_connect  tx_data_out_n axi_ad9361/tx_data_out_n
ad_connect  enable axi_ad9361/enable
ad_connect  txnrx axi_ad9361/txnrx
ad_connect  up_enable axi_ad9361/up_enable
ad_connect  up_txnrx axi_ad9361/up_txnrx

ad_connect  axi_ad9361/tdd_sync GND
ad_connect  sys_200m_clk axi_ad9361/delay_clk
ad_connect  axi_ad9361/l_clk axi_ad9361/clk

set fpga_profile [expr {[info exists ::env(FPGA_PLATFORM_PROFILE)] ? $::env(FPGA_PLATFORM_PROFILE) : "bypass"}]
puts "INFO: fpga-platform profile = $fpga_profile"
if {$fpga_profile ne "bypass" && $fpga_profile ne "dfe_rf" && $fpga_profile ne "sa_fft" && $fpga_profile ne "sa_fft8k" && $fpga_profile ne "ofdm_phy" && $fpga_profile ne "ofdm_trx_siso" && $fpga_profile ne "ofdm_rx_mimo" && $fpga_profile ne "ofdm_tx_mimo"} {
  error "ERROR: unknown FPGA_PLATFORM_PROFILE '$fpga_profile' (expected bypass, dfe_rf, sa_fft, sa_fft8k, ofdm_phy, ofdm_trx_siso, ofdm_tx_mimo, or ofdm_rx_mimo)"
}

ad_connect axi_ad9361/l_clk rx_fir_decimator/aclk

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

  # RX ch0 splice: axi_ad9361 -> user_slot_0 -> rx_fir_decimator
  ad_connect axi_ad9361/adc_valid_i0  user_slot_0/rx_in_valid_i0
  ad_connect axi_ad9361/adc_enable_i0 user_slot_0/rx_in_enable_i0
  ad_connect axi_ad9361/adc_data_i0   user_slot_0/rx_in_data_i0
  ad_connect axi_ad9361/adc_valid_q0  user_slot_0/rx_in_valid_q0
  ad_connect axi_ad9361/adc_enable_q0 user_slot_0/rx_in_enable_q0
  ad_connect axi_ad9361/adc_data_q0   user_slot_0/rx_in_data_q0

  ad_connect user_slot_0/rx_out_valid_i0  rx_fir_decimator/valid_in_0
  ad_connect user_slot_0/rx_out_enable_i0 rx_fir_decimator/enable_in_0
  ad_connect user_slot_0/rx_out_data_i0   rx_fir_decimator/data_in_0
  ad_connect user_slot_0/rx_out_valid_q0  rx_fir_decimator/valid_in_1
  ad_connect user_slot_0/rx_out_enable_q0 rx_fir_decimator/enable_in_1
  ad_connect user_slot_0/rx_out_data_q0   rx_fir_decimator/data_in_1
} elseif {$fpga_profile eq "sa_fft" || $fpga_profile eq "sa_fft8k"} {
  set _slot_dir [file normalize [file join $::env(FPGA_PLATFORM_DIR) rtl sa_fft]]
  set _ofdm_dir [file normalize [file join $::env(FPGA_PLATFORM_DIR) rtl ofdm_phy]]
  add_files -norecurse [list \
    [file join $_slot_dir sa_defs.vh] \
    [file join $_slot_dir sa_nco_mixer.v] \
    [file join $_slot_dir sa_cic_decim.v] \
    [file join $_slot_dir sa_window.v] \
    [file join $_slot_dir sa_fft_engine.v] \
    [file join $_slot_dir sa_zerospan.v] \
    [file join $_slot_dir sa_csr.v] \
    [file join $_ofdm_dir ofdm_async_fifo.v] \
    [file join $_ofdm_dir ofdm_fft_sdf.v] \
    [file join $_slot_dir user_slot_sa_fft.v] \
    [file join $_slot_dir user_slot_sa_fft8k.v]]
  add_files -fileset constrs_1 -norecurse [file join $_slot_dir sa_cdc.xdc]
  set_property include_dirs [list $_slot_dir] [get_filesets sources_1]
  update_compile_order -fileset sources_1

  if {$fpga_profile eq "sa_fft8k"} {
    create_bd_cell -type module -reference user_slot_sa_fft8k user_slot_0
  } else {
    create_bd_cell -type module -reference user_slot_sa_fft user_slot_0
  }
  ad_connect axi_ad9361/l_clk user_slot_0/l_clk
  ad_connect axi_ad9361/rst   user_slot_0/l_rst

  # RX ch0 splice: axi_ad9361 -> user_slot_0 -> rx_fir_decimator
  ad_connect axi_ad9361/adc_valid_i0  user_slot_0/rx_in_valid_i0
  ad_connect axi_ad9361/adc_enable_i0 user_slot_0/rx_in_enable_i0
  ad_connect axi_ad9361/adc_data_i0   user_slot_0/rx_in_data_i0
  ad_connect axi_ad9361/adc_valid_q0  user_slot_0/rx_in_valid_q0
  ad_connect axi_ad9361/adc_enable_q0 user_slot_0/rx_in_enable_q0
  ad_connect axi_ad9361/adc_data_q0   user_slot_0/rx_in_data_q0

  ad_connect user_slot_0/rx_out_valid_i0  rx_fir_decimator/valid_in_0
  ad_connect user_slot_0/rx_out_enable_i0 rx_fir_decimator/enable_in_0
  ad_connect user_slot_0/rx_out_data_i0   rx_fir_decimator/data_in_0
  ad_connect user_slot_0/rx_out_valid_q0  rx_fir_decimator/valid_in_1
  ad_connect user_slot_0/rx_out_enable_q0 rx_fir_decimator/enable_in_1
  ad_connect user_slot_0/rx_out_data_q0   rx_fir_decimator/data_in_1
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

  # RX ch0 splice: axi_ad9361 -> user_slot_0 -> rx_fir_decimator
  ad_connect axi_ad9361/adc_valid_i0  user_slot_0/rx_in_valid_i0
  ad_connect axi_ad9361/adc_enable_i0 user_slot_0/rx_in_enable_i0
  ad_connect axi_ad9361/adc_data_i0   user_slot_0/rx_in_data_i0
  ad_connect axi_ad9361/adc_valid_q0  user_slot_0/rx_in_valid_q0
  ad_connect axi_ad9361/adc_enable_q0 user_slot_0/rx_in_enable_q0
  ad_connect axi_ad9361/adc_data_q0   user_slot_0/rx_in_data_q0

  ad_connect user_slot_0/rx_out_valid_i0  rx_fir_decimator/valid_in_0
  ad_connect user_slot_0/rx_out_enable_i0 rx_fir_decimator/enable_in_0
  ad_connect user_slot_0/rx_out_data_i0   rx_fir_decimator/data_in_0
  ad_connect user_slot_0/rx_out_valid_q0  rx_fir_decimator/valid_in_1
  ad_connect user_slot_0/rx_out_enable_q0 rx_fir_decimator/enable_in_1
  ad_connect user_slot_0/rx_out_data_q0   rx_fir_decimator/data_in_1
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

  # RX ch0 splice: axi_ad9361 -> user_slot_0 -> rx_fir_decimator
  ad_connect axi_ad9361/adc_valid_i0  user_slot_0/rx_in_valid_i0
  ad_connect axi_ad9361/adc_enable_i0 user_slot_0/rx_in_enable_i0
  ad_connect axi_ad9361/adc_data_i0   user_slot_0/rx_in_data_i0
  ad_connect axi_ad9361/adc_valid_q0  user_slot_0/rx_in_valid_q0
  ad_connect axi_ad9361/adc_enable_q0 user_slot_0/rx_in_enable_q0
  ad_connect axi_ad9361/adc_data_q0   user_slot_0/rx_in_data_q0

  ad_connect user_slot_0/rx_out_valid_i0  rx_fir_decimator/valid_in_0
  ad_connect user_slot_0/rx_out_enable_i0 rx_fir_decimator/enable_in_0
  ad_connect user_slot_0/rx_out_data_i0   rx_fir_decimator/data_in_0
  ad_connect user_slot_0/rx_out_valid_q0  rx_fir_decimator/valid_in_1
  ad_connect user_slot_0/rx_out_enable_q0 rx_fir_decimator/enable_in_1
  ad_connect user_slot_0/rx_out_data_q0   rx_fir_decimator/data_in_1

  # RX ch1 splice: axi_ad9361 -> user_slot_0 (-> cpack below)
  ad_connect axi_ad9361/adc_valid_i1  user_slot_0/rx_in_valid_i1
  ad_connect axi_ad9361/adc_enable_i1 user_slot_0/rx_in_enable_i1
  ad_connect axi_ad9361/adc_data_i1   user_slot_0/rx_in_data_i1
  ad_connect axi_ad9361/adc_valid_q1  user_slot_0/rx_in_valid_q1
  ad_connect axi_ad9361/adc_enable_q1 user_slot_0/rx_in_enable_q1
  ad_connect axi_ad9361/adc_data_q1   user_slot_0/rx_in_data_q1
} else {
  ad_connect axi_ad9361/adc_valid_i0 rx_fir_decimator/valid_in_0
  ad_connect axi_ad9361/adc_enable_i0 rx_fir_decimator/enable_in_0
  ad_connect axi_ad9361/adc_data_i0 rx_fir_decimator/data_in_0
  ad_connect axi_ad9361/adc_valid_q0 rx_fir_decimator/valid_in_1
  ad_connect axi_ad9361/adc_enable_q0 rx_fir_decimator/enable_in_1
  ad_connect axi_ad9361/adc_data_q0 rx_fir_decimator/data_in_1
}

ad_connect axi_ad9361/l_clk cpack/clk
ad_connect axi_ad9361/rst cpack/reset

if {$fpga_profile eq "ofdm_phy" || $fpga_profile eq "ofdm_trx_siso"} {
  # Enforce single-channel (ch0) RX capture in ofdm_phy / ofdm_trx_siso so ofdm_gate_en=1
  # cannot pack unbuffered/misaligned ch1 samples alongside gated ch0.
  ad_connect GND cpack/enable_2
  ad_connect axi_ad9361/adc_data_i1 cpack/fifo_wr_data_2
  ad_connect GND cpack/enable_3
  ad_connect axi_ad9361/adc_data_q1 cpack/fifo_wr_data_3
} elseif {$fpga_profile eq "ofdm_rx_mimo"} {
  # Dual-channel (ch0 + ch1) RX capture synchronized through user_slot_0 (7 l_clk delay)
  ad_connect user_slot_0/rx_out_enable_i1 cpack/enable_2
  ad_connect user_slot_0/rx_out_data_i1   cpack/fifo_wr_data_2
  ad_connect user_slot_0/rx_out_enable_q1 cpack/enable_3
  ad_connect user_slot_0/rx_out_data_q1   cpack/fifo_wr_data_3
} else {
  ad_connect axi_ad9361/adc_enable_i1 cpack/enable_2
  ad_connect axi_ad9361/adc_data_i1 cpack/fifo_wr_data_2
  ad_connect axi_ad9361/adc_enable_q1 cpack/enable_3
  ad_connect axi_ad9361/adc_data_q1 cpack/fifo_wr_data_3
}

ad_connect cpack/enable_0 rx_fir_decimator/enable_out_0
ad_connect cpack/enable_1 rx_fir_decimator/enable_out_1
ad_connect cpack/fifo_wr_data_0 rx_fir_decimator/data_out_0
ad_connect cpack/fifo_wr_data_1 rx_fir_decimator/data_out_1
ad_connect rx_fir_decimator/valid_out_0 cpack/fifo_wr_en

ad_connect axi_ad9361_adc_dma/fifo_wr cpack/packed_fifo_wr
ad_connect axi_ad9361/up_adc_gpio_out decim_slice/Din
ad_connect rx_fir_decimator/active decim_slice/Dout

ad_connect  axi_ad9361/l_clk tx_fir_interpolator/aclk

if {$fpga_profile eq "ofdm_tx_mimo"} {
  set _rtl [file join $::env(FPGA_PLATFORM_DIR) rtl]
  foreach src {ofdm_phy/ofdm_fft_sdf ofdm_phy/ofdm_tx_modulator ofdm_phy/ofdm_async_fifo
               user_slot/dfe_tx_cfr_ramp ofdm_mimo/ofdm_tx_alamouti ofdm_mimo/ofdm_tx_pair_dac
               ofdm_mimo/ofdm_tx_mimo ofdm_mimo/user_slot_ofdm_tx_mimo} {
    add_files -norecurse [file join $_rtl $src.v]
  }
  add_files -fileset constrs_1 -norecurse [file join $_rtl ofdm_mimo ofdm_tx_mimo_cdc.xdc]
  update_compile_order -fileset sources_1
  create_bd_cell -type module -reference user_slot_ofdm_tx_mimo user_slot_0
  ad_connect axi_ad9361/l_clk user_slot_0/l_clk
  ad_connect axi_ad9361/rst user_slot_0/l_rst
  ad_connect axi_ad9361/dac_valid_i0 user_slot_0/sample_tick
  foreach {lane index} {i0 0 q0 1} {
    ad_connect axi_ad9361/dac_enable_$lane tx_fir_interpolator/dac_enable_$index
    ad_connect axi_ad9361/dac_valid_$lane tx_fir_interpolator/dac_valid_$index
    ad_connect tx_fir_interpolator/data_out_$index user_slot_0/raw_$lane
  }
  foreach lane {i0 q0 i1 q1} {
    ad_connect user_slot_0/dac_$lane axi_ad9361/dac_data_$lane
  }
} elseif {$fpga_profile eq "dfe_rf"} {
  # TX ch0 splice: tx_fir_interpolator -> user_slot_0 -> axi_ad9361
  ad_connect axi_ad9361/dac_enable_i0 tx_fir_interpolator/dac_enable_0
  ad_connect axi_ad9361/dac_valid_i0  tx_fir_interpolator/dac_valid_0
  ad_connect axi_ad9361/dac_enable_i0 user_slot_0/tx_enable_i0
  ad_connect axi_ad9361/dac_valid_i0  user_slot_0/tx_valid_i0
  ad_connect tx_fir_interpolator/data_out_0 user_slot_0/tx_in_data_i0
  ad_connect user_slot_0/tx_out_data_i0 axi_ad9361/dac_data_i0

  ad_connect axi_ad9361/dac_enable_q0 tx_fir_interpolator/dac_enable_1
  ad_connect axi_ad9361/dac_valid_q0  tx_fir_interpolator/dac_valid_1
  ad_connect axi_ad9361/dac_enable_q0 user_slot_0/tx_enable_q0
  ad_connect axi_ad9361/dac_valid_q0  user_slot_0/tx_valid_q0
  ad_connect tx_fir_interpolator/data_out_1 user_slot_0/tx_in_data_q0
  ad_connect user_slot_0/tx_out_data_q0 axi_ad9361/dac_data_q0
} elseif {$fpga_profile eq "ofdm_phy" || $fpga_profile eq "ofdm_trx_siso" || $fpga_profile eq "ofdm_rx_mimo"} {
  # TX ch0 splice: tx_fir_interpolator -> user_slot_0 -> axi_ad9361
  ad_connect axi_ad9361/dac_enable_i0 tx_fir_interpolator/dac_enable_0
  ad_connect axi_ad9361/dac_valid_i0  tx_fir_interpolator/dac_valid_0
  ad_connect axi_ad9361/dac_enable_i0 user_slot_0/tx_enable_i0
  ad_connect axi_ad9361/dac_valid_i0  user_slot_0/tx_valid_i0
  ad_connect tx_fir_interpolator/data_out_0 user_slot_0/tx_in_data_i0
  ad_connect user_slot_0/tx_out_data_i0 axi_ad9361/dac_data_i0

  ad_connect axi_ad9361/dac_enable_q0 tx_fir_interpolator/dac_enable_1
  ad_connect axi_ad9361/dac_valid_q0  tx_fir_interpolator/dac_valid_1
  ad_connect axi_ad9361/dac_enable_q0 user_slot_0/tx_enable_q0
  ad_connect axi_ad9361/dac_valid_q0  user_slot_0/tx_valid_q0
  ad_connect tx_fir_interpolator/data_out_1 user_slot_0/tx_in_data_q0
  ad_connect user_slot_0/tx_out_data_q0 axi_ad9361/dac_data_q0
} else {
  ad_connect axi_ad9361/dac_enable_i0 tx_fir_interpolator/dac_enable_0
  ad_connect axi_ad9361/dac_valid_i0 tx_fir_interpolator/dac_valid_0
  ad_connect axi_ad9361/dac_data_i0 tx_fir_interpolator/data_out_0
  ad_connect axi_ad9361/dac_enable_q0 tx_fir_interpolator/dac_enable_1
  ad_connect axi_ad9361/dac_valid_q0 tx_fir_interpolator/dac_valid_1
  ad_connect axi_ad9361/dac_data_q0 tx_fir_interpolator/data_out_1
}

ad_connect  axi_ad9361/l_clk tx_upack/clk
ad_connect  axi_ad9361/rst tx_upack/reset

ad_connect  tx_upack/fifo_rd_data_0  tx_fir_interpolator/data_in_0
ad_connect  tx_upack/enable_0  tx_fir_interpolator/enable_out_0
ad_connect  tx_upack/fifo_rd_data_1  tx_fir_interpolator/data_in_1
ad_connect  tx_upack/enable_1  tx_fir_interpolator/enable_out_1

ad_connect axi_ad9361/dac_enable_i1 tx_upack/enable_2

ad_connect axi_ad9361/dac_enable_q1 tx_upack/enable_3
if {$fpga_profile eq "ofdm_tx_mimo"} {
  ad_connect tx_upack/fifo_rd_data_2 user_slot_0/raw_i1
  ad_connect tx_upack/fifo_rd_data_3 user_slot_0/raw_q1
} else {
  ad_connect axi_ad9361/dac_data_i1 tx_upack/fifo_rd_data_2
  ad_connect axi_ad9361/dac_data_q1 tx_upack/fifo_rd_data_3
}

ad_connect tx_upack/s_axis  axi_ad9361_dac_dma/m_axis

ad_ip_instance ilvector_logic logic_or [list \
  C_OPERATION {or} \
  C_SIZE 1]

ad_connect  logic_or/Op1  tx_fir_interpolator/valid_out_0
ad_connect  logic_or/Op2  axi_ad9361/dac_valid_i1
ad_connect  logic_or/Res  tx_upack/fifo_rd_en
ad_connect  tx_upack/fifo_rd_underflow axi_ad9361/dac_dunf

ad_connect axi_ad9361/up_dac_gpio_out interp_slice/Din
ad_connect  tx_fir_interpolator/active interp_slice/Dout

ad_connect  axi_ad9361/l_clk axi_ad9361_adc_dma/fifo_wr_clk
ad_connect  axi_ad9361/l_clk axi_ad9361_dac_dma/m_axis_aclk
ad_connect  cpack/fifo_wr_overflow axi_ad9361/adc_dovf

# External TDD — kept from the upstream design (disabled by default in FDD,
# reserved for microsecond burst control in later profiles)

set TDD_CHANNEL_CNT 3
set TDD_DEFAULT_POL 0b110
set TDD_REG_WIDTH 24
set TDD_BURST_WIDTH 24
set TDD_SYNC_WIDTH 0
set TDD_SYNC_INT 0
set TDD_SYNC_EXT 1
set TDD_SYNC_EXT_CDC 1
ad_tdd_gen_create axi_tdd_0 $TDD_CHANNEL_CNT \
                            $TDD_DEFAULT_POL \
                            $TDD_REG_WIDTH \
                            $TDD_BURST_WIDTH \
                            $TDD_SYNC_WIDTH \
                            $TDD_SYNC_INT \
                            $TDD_SYNC_EXT \
                            $TDD_SYNC_EXT_CDC

ad_ip_instance ilvector_logic logic_inv [list \
  C_OPERATION {not} \
  C_SIZE 1]

ad_connect logic_inv/Op1  axi_ad9361/rst
ad_connect logic_inv/Res  axi_tdd_0/resetn
ad_connect axi_ad9361/l_clk axi_tdd_0/clk
ad_connect axi_tdd_0/sync_in tdd_ext_sync
ad_connect axi_tdd_0/tdd_channel_0 txdata_o
ad_connect axi_tdd_0/tdd_channel_1 axi_ad9361_adc_dma/sync
ad_connect axi_tdd_0/tdd_channel_2 axi_ad9361_dac_dma/sync

# interconnects — addresses match the vendor layout so the vendor rootfs
# and devicetree can drive this design unchanged

ad_cpu_interconnect 0x79020000 axi_ad9361
ad_cpu_interconnect 0x7C400000 axi_ad9361_adc_dma
ad_cpu_interconnect 0x7C420000 axi_ad9361_dac_dma
ad_cpu_interconnect 0x7C430000 axi_spi
ad_cpu_interconnect 0x7C440000 axi_tdd_0
if {$fpga_profile eq "dfe_rf" || $fpga_profile eq "sa_fft" || $fpga_profile eq "sa_fft8k"} {
  ad_cpu_interconnect 0x43C00000 user_slot_0 s_axi
} elseif {$fpga_profile eq "ofdm_phy" || $fpga_profile eq "ofdm_trx_siso" || $fpga_profile eq "ofdm_rx_mimo" || $fpga_profile eq "ofdm_tx_mimo"} {
  ad_cpu_interconnect 0x43C00000 user_slot_0 s_axi
}

ad_ip_parameter sys_ps7 CONFIG.PCW_USE_S_AXI_HP1 {1}
ad_connect sys_cpu_clk sys_ps7/S_AXI_HP1_ACLK
ad_connect axi_ad9361_adc_dma/m_dest_axi sys_ps7/S_AXI_HP1

create_bd_addr_seg -range 0x40000000 -offset 0x00000000 \
                    [get_bd_addr_spaces axi_ad9361_adc_dma/m_dest_axi] \
                    [get_bd_addr_segs sys_ps7/S_AXI_HP1/HP1_DDR_LOWOCM] \
                    SEG_sys_ps7_HP1_DDR_LOWOCM

ad_ip_parameter sys_ps7 CONFIG.PCW_USE_S_AXI_HP2 {1}
ad_connect sys_cpu_clk sys_ps7/S_AXI_HP2_ACLK
ad_connect axi_ad9361_dac_dma/m_src_axi sys_ps7/S_AXI_HP2

create_bd_addr_seg -range 0x40000000 -offset 0x00000000 \
                    [get_bd_addr_spaces axi_ad9361_dac_dma/m_src_axi] \
                    [get_bd_addr_segs sys_ps7/S_AXI_HP2/HP2_DDR_LOWOCM] \
                    SEG_sys_ps7_HP2_DDR_LOWOCM

ad_connect sys_cpu_clk axi_ad9361_dac_dma/m_src_axi_aclk
ad_connect sys_cpu_clk axi_ad9361_adc_dma/m_dest_axi_aclk
ad_connect sys_cpu_resetn axi_ad9361_adc_dma/m_dest_axi_aresetn
ad_connect sys_cpu_resetn axi_ad9361_dac_dma/m_src_axi_aresetn

# interrupts

ad_cpu_interrupt ps-13 mb-13 axi_ad9361_adc_dma/irq
ad_cpu_interrupt ps-12 mb-12 axi_ad9361_dac_dma/irq
ad_cpu_interrupt ps-11 mb-11 axi_spi/ip2intc_irpt
