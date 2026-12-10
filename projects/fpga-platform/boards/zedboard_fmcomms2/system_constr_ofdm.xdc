# ZedBoard xc7z020clg484-1 (-1 speed grade) OFDM PHY rx_clk constraint:
# 200.0 MHz l_clk = 50.0 MSPS 2R2T LVDS DDR (2.5x above 20 MSPS IEEE 802.11a/g = 80 MHz l_clk).
create_clock -period 5.000 -name rx_clk [get_ports rx_clk_in_p]
