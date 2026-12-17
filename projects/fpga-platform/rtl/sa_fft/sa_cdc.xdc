# Timing constraints for the sa_fft slot CDC paths (rx_clk <-> clk_fpga_0).
# Patterns use "*user_slot_0/*" so they resolve in the post-synthesis netlist
# where the BD wrapper inserts an "inst" hierarchy level under the slot.
# Pure XDC commands (no Tcl if blocks).

# 1) Config toggle and quasi-static config bus (clk_fpga_0 -> rx_clk)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*cfg_tog_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*tog_s1_reg* && IS_SEQUENTIAL}] \
  8.000
set_false_path -hold \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*cfg_tog_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*tog_s1_reg* && IS_SEQUENTIAL}]

set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*cfg_ftw_hold_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*ftw_l_reg* && IS_SEQUENTIAL}] \
  8.000
set_false_path -hold \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*cfg_ftw_hold_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*ftw_l_reg* && IS_SEQUENTIAL}]

set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*cfg_dec_hold_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*dec_l_reg* && IS_SEQUENTIAL}] \
  8.000
set_false_path -hold \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*cfg_dec_hold_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*dec_l_reg* && IS_SEQUENTIAL}]

set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/cfg_ctrl_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*sa_en_meta_reg* && IS_SEQUENTIAL}] \
  8.000
set_false_path -hold \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/cfg_ctrl_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*sa_en_meta_reg* && IS_SEQUENTIAL}]

# Acknowledge the bundle only after the destination has sampled it.
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*tog_s3_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*ack_s1_reg* && IS_SEQUENTIAL}] \
  8.000

# 2) l_clk heartbeat counter -> 100 MHz synchronizer (rx_clk -> clk_fpga_0)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*hb_cnt_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/hb_s1_reg* && IS_SEQUENTIAL}] \
  8.000
set_false_path -hold \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*hb_cnt_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/hb_s1_reg* && IS_SEQUENTIAL}]

# 3) CDC FIFO u_sa_fifo Gray pointers (rx_clk <-> clk_fpga_0)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_bus_skew \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_false_path -hold \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/wr_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/wr_gray_sync1_reg* && IS_SEQUENTIAL}]

set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_bus_skew \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}] \
  4.000
set_false_path -hold \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/rd_gray_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/rd_gray_sync1_reg* && IS_SEQUENTIAL}]

set_max_delay -quiet -datapath_only \
  -from [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/mem* && IS_SEQUENTIAL}] \
  -to   [get_cells -quiet -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/rd_data* && IS_SEQUENTIAL}] \
  8.000

# 4) FIFO-full synchronizer (rx_clk -> clk_fpga_0)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/wr_full_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*of_s1_reg* && IS_SEQUENTIAL}] \
  8.000
set_false_path -hold \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_sa_fifo/wr_full_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*of_s1_reg* && IS_SEQUENTIAL}]
