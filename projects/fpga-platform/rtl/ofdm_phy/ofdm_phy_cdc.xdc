# Timing constraints for user_slot_ofdm_phy Phase C2 async FIFOs & decoder CDC.
# Loaded only for the ofdm_phy profile (pure XDC commands, no -quiet on existing cells).

# 5) Phase C2 decoder completion toggle synchronizers (s_axi_aclk -> l_clk)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_decoder/*_done_tog* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_frame_gate/*dec_*_done_sync1_reg* && IS_SEQUENTIAL}] \
  4.000

# 6) Phase C2 async FIFO u_rx_to_dec_fifo (l_clk -> s_axi_aclk) Gray pointers & RAM-to-rd_data
# Source clock l_clk is 4.000 ns (250 MHz); Gray pointers must stay <= 1 source period + bounded bus skew.
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_bus_skew \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000

set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_bus_skew \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000

# BRAM mem -> rd_data may pack rd_data into RAMB output register depending on opt_design
set_max_delay -quiet -datapath_only \
  -from [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/mem* && IS_SEQUENTIAL}] \
  -to   [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*u_rx_to_dec_fifo/rd_data* && IS_SEQUENTIAL}] \
  8.000

# 7) Phase C2 async FIFO u_dec_to_rx_fifo (s_axi_aclk -> l_clk) Gray pointers & RAM-to-rd_data
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_bus_skew \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000

set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_bus_skew \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000

set_max_delay -quiet -datapath_only \
  -from [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/mem* && IS_SEQUENTIAL}] \
  -to   [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*u_dec_to_rx_fifo/rd_data* && IS_SEQUENTIAL}] \
  4.000
