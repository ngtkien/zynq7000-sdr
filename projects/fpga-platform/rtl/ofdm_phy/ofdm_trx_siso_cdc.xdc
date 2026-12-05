# Timing constraints for user_slot_ofdm_trx_siso Phase D1 TX async FIFO & done toggle CDC.
# Loaded only for the ofdm_trx_siso profile alongside ofdm_phy_cdc.xdc.

# 8) Phase D1 TX packet+inter_gap drain completion toggle (l_clk -> s_axi_aclk)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*lclk_tx_done_tog_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_modulator/axi_done_sync1_r* && IS_SEQUENTIAL}] \
  8.000

# 9) Phase D1 async FIFO u_tx_to_dac_fifo (s_axi_aclk -> l_clk) Gray pointers & RAM-to-rd_data
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_bus_skew \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000

set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_bus_skew \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000

set_max_delay -quiet -datapath_only \
  -from [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/mem* && IS_SEQUENTIAL}] \
  -to   [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*u_tx_to_dac_fifo/rd_data* && IS_SEQUENTIAL}] \
  4.000
