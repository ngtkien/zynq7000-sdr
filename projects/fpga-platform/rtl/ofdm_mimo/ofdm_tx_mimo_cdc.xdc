# Two-stage Gray pointer synchronizers. Limit the skew to one fast clock.
set_max_delay -datapath_only -from [get_cells -hier -filter {NAME =~ *user_slot_0/*fifo/wr_gray_reg* && IS_SEQUENTIAL}] -to [get_cells -hier -filter {NAME =~ *user_slot_0/*fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] 4.000
set_bus_skew -from [get_cells -hier -filter {NAME =~ *user_slot_0/*fifo/wr_gray_reg* && IS_SEQUENTIAL}] -to [get_cells -hier -filter {NAME =~ *user_slot_0/*fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] 4.000
set_max_delay -datapath_only -from [get_cells -hier -filter {NAME =~ *user_slot_0/*fifo/rd_gray_reg* && IS_SEQUENTIAL}] -to [get_cells -hier -filter {NAME =~ *user_slot_0/*fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] 4.000
set_bus_skew -from [get_cells -hier -filter {NAME =~ *user_slot_0/*fifo/rd_gray_reg* && IS_SEQUENTIAL}] -to [get_cells -hier -filter {NAME =~ *user_slot_0/*fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] 4.000

# FIFO BRAM mem -> rd_data (opt_design may pack rd_data into RAMB output registers).
set_max_delay -quiet -datapath_only \
  -from [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*fifo/mem* && IS_SEQUENTIAL}] \
  -to   [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*fifo/rd_data* && IS_SEQUENTIAL}] \
  4.000

# Quasi-static AXI configuration (s_axi_aclk -> l_clk).
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {(NAME =~ *user_slot_0/*ctrl_reg* || NAME =~ *user_slot_0/*cfr_reg* || NAME =~ *user_slot_0/*lengths_reg* || NAME =~ *user_slot_0/*trims_reg*) && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*cfg_meta_reg* && IS_SEQUENTIAL}] \
  8.000

# Packet + inter-packet gap completion toggle (l_clk -> s_axi_aclk).
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*done_ack_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*axi_done_sync1_r* && IS_SEQUENTIAL}] \
  8.000

# FIFO prefill start toggle (s_axi_aclk -> l_clk).
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*start_toggle_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*start_sync_reg[0]* && IS_SEQUENTIAL}] \
  4.000

# Sticky underrun flag (l_clk -> s_axi_aclk).
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*underrun_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*err_sync_reg[0]* && IS_SEQUENTIAL}] \
  8.000

# Synchronous cross-domain reset handoff (s_axi_aclk <-> l_clk).
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*axi_local_rst_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*arst_to_lclk_sync_reg[0]* && IS_SEQUENTIAL}] \
  4.000
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*lclk_local_rst_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*lrst_to_axi_sync_reg[0]* && IS_SEQUENTIAL}] \
  8.000
