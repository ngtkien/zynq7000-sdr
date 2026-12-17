# Post-link implementation-only constraints for PlutoSky 7020 (axi_ad9361 is an OOC blackbox during synth_1).
# Quasi-static FIR bypass control bits crossing from clk_fpga_0 (100 MHz) into rx_clk
set_false_path -from [get_cells {i_system_wrapper/system_i/axi_ad9361/inst/i_rx/i_up_adc_common/up_adc_gpio_out_int_reg[0]}]
set_false_path -from [get_cells {i_system_wrapper/system_i/axi_ad9361/inst/i_tx/i_up_dac_common/up_dac_gpio_out_int_reg[0]}]
