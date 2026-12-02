# Timing constraints for user_slot_0 closed-loop CDC (sys_cpu_clk <-> l_clk / rx_clk).
# Both domains use handshake-synchronized quasi-static holding registers and 2-FF
# ASYNC_REG synchronizers; bound datapath delay cleanly without false hold checks.

set _us_axi_clk_pins [get_pins -quiet -hier -filter {NAME =~ *user_slot_0*/s_axi_aclk}]
set _us_l_clk_pins   [get_pins -quiet -hier -filter {NAME =~ *user_slot_0*/l_clk}]

if {[llength $_us_axi_clk_pins] > 0 && [llength $_us_l_clk_pins] > 0} {
  set _us_axi_clks [get_clocks -quiet -of_objects $_us_axi_clk_pins]
  set _us_l_clks   [get_clocks -quiet -of_objects $_us_l_clk_pins]

  if {[llength $_us_axi_clks] > 0 && [llength $_us_l_clks] > 0} {
    # 1) 2-FF toggle synchronizer entry points (s_axi_aclk -> l_clk)
    set _us_lclk_sync1 [get_cells -quiet -hier -filter {NAME =~ *user_slot_0*/* && (NAME =~ *cfg_req_sync1_reg* || NAME =~ *clr_tog_sync1_reg* || NAME =~ *snap_req_sync1_reg*)}]
    if {[llength $_us_lclk_sync1] > 0} {
      set_max_delay -datapath_only -from $_us_axi_clks -to [get_pins -quiet -of_objects $_us_lclk_sync1 -filter {REF_PIN_NAME == D}] 4.000
    }

    # 2) Quasi-static config buses held stable across cfg_req toggle -> lclk_cfg_*_reg
    set _us_cfg_hold [get_cells -quiet -hier -filter {NAME =~ *user_slot_0*/*cfg_hold_*_reg*}]
    set _us_cfg_dst  [get_cells -quiet -hier -filter {NAME =~ *user_slot_0*/*lclk_*_reg*}]
    if {[llength $_us_cfg_hold] > 0 && [llength $_us_cfg_dst] > 0} {
      set_max_delay -datapath_only -from $_us_cfg_hold -to [get_pins -quiet -of_objects $_us_cfg_dst -filter {REF_PIN_NAME == D}] 4.000
    }

    # 3) 2-FF toggle synchronizer entry point (l_clk -> s_axi_aclk)
    set _us_axi_sync1 [get_cells -quiet -hier -filter {NAME =~ *user_slot_0*/*snap_ack_sync1_reg*}]
    if {[llength $_us_axi_sync1] > 0} {
      set_max_delay -datapath_only -from $_us_l_clks -to [get_pins -quiet -of_objects $_us_axi_sync1 -filter {REF_PIN_NAME == D}] 8.000
    }

    # 4) Telemetry snapshot holding buses held stable across ping-pong ack -> axi_stat_*_reg
    set _us_snap_src [get_cells -quiet -hier -filter {NAME =~ *user_slot_0*/*snap_*_reg* && NAME !~ *snap_req* && NAME !~ *snap_ack*}]
    set _us_snap_dst [get_cells -quiet -hier -filter {NAME =~ *user_slot_0*/*axi_stat_*_reg*}]
    if {[llength $_us_snap_src] > 0 && [llength $_us_snap_dst] > 0} {
      set_max_delay -datapath_only -from $_us_snap_src -to [get_pins -quiet -of_objects $_us_snap_dst -filter {REF_PIN_NAME == D}] 8.000
    }
  }
}
