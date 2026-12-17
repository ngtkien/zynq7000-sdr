# ZedBoard xc7z020clg484-1 bypass/dfe_rf rx_clk constraint:
# 250.0 MHz l_clk (full 61.44 MSPS 2R2T LVDS DDR).
create_clock -period 4.000 -name rx_clk [get_ports rx_clk_in_p]
