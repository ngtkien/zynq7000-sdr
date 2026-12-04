# Timing constraints for user_slot_0 closed-loop CDC (s_axi_aclk <-> l_clk / rx_clk).
# Matches both user_slot_axi_csr (dfe_rf) and ofdm_phy_csr (ofdm_phy) u_csr instances.
# ofdm_phy-specific FIFO and decoder CDC constraints live in rtl/ofdm_phy/ofdm_phy_cdc.xdc.
# Pure XDC commands (no Tcl 'if' blocks) using sequential cell endpoints.

# 1) 2-FF request toggle synchronizers (s_axi_aclk -> l_clk)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/*_req_tog_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/* && (NAME =~ *cfg_req_sync1_reg* || NAME =~ *clr_tog_sync1_reg* || NAME =~ *snap_req_sync1_reg*) && IS_SEQUENTIAL}] \
  4.000

# 1b) Two-domain reset handshake request/ack (s_axi_aclk -> l_clk)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/* && (NAME =~ *axi_rst_req_reg* || NAME =~ *axi_lrst_ack_reg*) && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/* && (NAME =~ *lclk_axi_rst_sync1_reg* || NAME =~ *lclk_lrst_ack_sync1_reg*) && IS_SEQUENTIAL}] \
  4.000

# 2) Quasi-static config holding registers held stable across cfg_req <-> cfg_ack
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/cfg_hold_* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/lclk_* && NAME !~ *lclk_axi_* && NAME !~ *lclk_lrst_* && NAME !~ *lclk_fifo_rst* && IS_SEQUENTIAL}] \
  4.000

# 3) 2-FF acknowledge toggle synchronizers (l_clk -> s_axi_aclk)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/*_ack_tog_reg* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/*_ack_sync1_reg* && IS_SEQUENTIAL}] \
  8.000

# 3b) Two-domain reset handshake ack/req (l_clk -> s_axi_aclk)
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/* && (NAME =~ *lclk_axi_ack_reg* || NAME =~ *lclk_lrst_req_reg*) && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/* && (NAME =~ *axi_lclk_ack_sync1_reg* || NAME =~ *axi_lrst_req_sync1_reg*) && IS_SEQUENTIAL}] \
  8.000

# 4) Coherent ping-pong telemetry snapshot registers held stable across snap_req <-> snap_ack
set_max_delay -datapath_only \
  -from [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/snap_* && NAME !~ *snap_req* && NAME !~ *snap_ack* && IS_SEQUENTIAL}] \
  -to   [get_cells -hier -filter {NAME =~ *user_slot_0/*u_csr/axi_stat_* && IS_SEQUENTIAL}] \
  8.000
