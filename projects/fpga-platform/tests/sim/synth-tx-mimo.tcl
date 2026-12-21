# Invoke with vivado -mode batch -source from a disposable output directory.
set base [file normalize [file join [file dirname [info script]] ../..]]
foreach src {ofdm_phy/ofdm_fft_sdf ofdm_phy/ofdm_tx_modulator ofdm_phy/ofdm_async_fifo
             user_slot/dfe_tx_cfr_ramp ofdm_mimo/ofdm_tx_alamouti
             ofdm_mimo/ofdm_tx_pair_dac ofdm_mimo/ofdm_tx_mimo} {
  read_verilog [file join $base rtl $src.v]
}
synth_design -top ofdm_tx_mimo -mode out_of_context -part xc7z020clg400-2
create_clock -name mailbox -period 10 [get_ports clk]
create_clock -name samples -period 100 [get_ports l_clk]
# These paths are asynchronous. Bound pointer skew as well as delay.
foreach dir {rd wr} {
  set src [get_cells [format {dac/fifo/%s_gray_reg_reg[*]} $dir]]
  set dst [get_cells [format {dac/fifo/%s_gray_sync1_reg_reg[*]} $dir]]
  if {[llength $src] != 11 || [llength $dst] != 11} { error "Check FIFO synchronizer names" }
  set_max_delay -datapath_only -from $src -to $dst 4.0
  set_bus_skew -from $src -to $dst 4.0
}
set_max_delay -datapath_only -from [get_cells dac/start_toggle_reg] -to [get_cells {dac/start_sync_reg[0]}] 8.0
set_max_delay -datapath_only -from [get_cells done_ack_reg] -to [get_cells tx/source/axi_done_sync1_r_reg] 8.0
report_utilization -file utilization.rpt
report_cdc -details -file cdc.rpt
report_timing_summary -file timing.rpt
if {[lsearch -exact $argv -route] >= 0} {
  opt_design
  place_design
  route_design
  report_timing_summary -file routed.rpt
  report_bus_skew -file skew.rpt
  report_route_status -file route_status.rpt
  if {[llength [get_timing_paths -slack_lesser_than 0]]} {error "Timing failure"}
}
