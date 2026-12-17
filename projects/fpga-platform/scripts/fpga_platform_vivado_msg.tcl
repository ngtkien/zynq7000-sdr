###############################################################################
## fpga-platform Vivado message dispositions (PlutoSky 7020 / Vivado 2026.1)
##
## Applied after Analog Devices adi_xilinx_msg.tcl. Only downgrade messages that
## are benign for this board profile or known upstream ADI TCL patterns.
## Do not hide timing/DRC/CDC issues — see docs/test-plan.md (implementation log).
###############################################################################

# ADI hdl_2026_r1 still advertises 2025.1; we build with 2026.1 after P0 validation.
set_msg_config -id {Common 17-55} -new_severity INFO

# ad_hpmx_interconnect touches CONFIG.NUM_MI before the GP0 axi_interconnect cell
# exists on the first ad_cpu_interconnect call; Vivado still creates the netlist.
set_msg_config -id {BD 5-230} -new_severity INFO

# Upstream pluto BD uses pin-level PS7 GPIO/SPI overrides (not full interface hookup).
# Clear the earlier WARNING rule from adi_xilinx_msg.tcl first so INFO takes precedence.
catch {reset_msg_config -quiet -id {BD 41-1306} -default_severity}
set_msg_config -id {BD 41-1306} -new_severity INFO

# Transient during BD build when user IP repo is still packaging (build-libs.sh).
set_msg_config -id {Ipptcl 7-1638} -new_severity WARNING

# No Xilinx board file for PlutoSky clg400 (part-only builds).
set_msg_config -id {Project 1-5713} -new_severity INFO

# axi_tdd BD module refs; Vivado generates component.xml under .gen/mref on first open.
set_msg_config -id {IP_Flow 19-4318} -new_severity INFO

# Satisfied when batch build runs fpga_platform_signoff_reports (report_bus_skew).
set_msg_config -id {Timing 38-436} -new_severity INFO