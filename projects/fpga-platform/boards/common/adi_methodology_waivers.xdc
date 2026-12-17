# Methodology waivers for upstream Analog Devices axi_dmac IP constraints.
#
# Upstream ADI axi_dmac _constr.xdc files issue scoped `set_max_delay -datapath_only`
# between $req_clk/$src_clk/$dest_clk (clk_fpga_0 <-> rx_clk) while constraining
# the paths with `-through [get_cells ... *i_request_arb/eot_mem_*]` and
# `*i_store_and_forward/burst_len_mem_reg*`. Vivado flags those 5 rules as TIMING-54
# Critical Warnings solely because clock objects are passed inside a scoped IP XDC.
# All custom fpga-platform user_slot_0 CDC constraints use cell endpoints directly and
# already pass report_methodology with zero TIMING-54 violations.

create_waiver -quiet -type METHODOLOGY -id {TIMING-54} -user "fpga-platform" -desc "ADI axi_dmac scoped max_delay -datapath_only limited via -through internal DMA CDC registers" -objects [get_clocks -quiet { clk_fpga_0 }] -objects [get_clocks -quiet { rx_clk }] -strings { "Max Delay Datapath Only" } -strings { "*" }
create_waiver -quiet -type METHODOLOGY -id {TIMING-54} -user "fpga-platform" -desc "ADI axi_dmac scoped max_delay -datapath_only limited via -through internal DMA CDC registers" -objects [get_clocks -quiet { rx_clk }] -objects [get_clocks -quiet { clk_fpga_0 }] -strings { "Max Delay Datapath Only" } -strings { "*" }
