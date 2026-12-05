###############################################################################
## fpga-platform design tuning (PlutoSky 7020)
###############################################################################

# PlutoSky has no Xilinx board_part entry (part-only flow). Vivado 2026.1 rejects
# reset_property on BOARD_PART; Project 1-5713 is downgraded in fpga_platform_vivado_msg.tcl.
proc fpga_platform_clear_board_part {} {
  return
}

# Implementation timing margin on top of the stock ADI flow (250 MHz rx_clk closure).
proc fpga_platform_impl_tune {} {
  if {[get_runs impl_1 -quiet] eq ""} {
    return
  }
  set run_obj [get_runs impl_1]
  set _prof [expr {[info exists ::env(FPGA_PLATFORM_PROFILE)] ? $::env(FPGA_PLATFORM_PROFILE) : "bypass"}]
  if {$_prof eq "ofdm_trx_siso" || $_prof eq "ofdm_rx_mimo"} {
    catch {set_property STEPS.OPT_DESIGN.ARGS.DIRECTIVE ExploreWithRemap $run_obj}
    catch {set_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE ExtraPostPlacementOpt $run_obj}
    catch {set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true $run_obj}
    catch {set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE Explore $run_obj}
    catch {set_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE AggressiveExplore $run_obj}
    catch {set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true $run_obj}
    catch {set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore $run_obj}
  } else {
    catch {set_property STEPS.OPT_DESIGN.ARGS.DIRECTIVE ExploreWithRemap $run_obj}
    catch {set_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE Explore $run_obj}
    catch {set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true $run_obj}
    catch {set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore $run_obj}
    catch {set_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE AggressiveExplore $run_obj}
    catch {set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true $run_obj}
    catch {set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore $run_obj}
  }
  puts "INFO: fpga-platform impl_1 directives: opt=[get_property STEPS.OPT_DESIGN.ARGS.DIRECTIVE $run_obj] place=[get_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE $run_obj] phys_opt=[get_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED $run_obj]/[get_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE $run_obj] route=[get_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE $run_obj] post_route=[get_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED $run_obj]/[get_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE $run_obj]"
}

# Extra signoff artifacts beside ADI timing_impl.log
proc fpga_platform_signoff_reports {} {
  if {[get_runs impl_1 -quiet] eq ""} {
    return
  }
  if {[catch {open_run impl_1}]} {
    puts "WARNING: fpga-platform could not open impl_1 for signoff reports"
    return
  }
  set outdir [pwd]
  if {[catch {report_bus_skew -warn_on_violation -file ${outdir}/fpga_platform_bus_skew.rpt}]} {
    puts "WARNING: report_bus_skew failed (see Vivado log)"
  } else {
    puts "INFO: wrote ${outdir}/fpga_platform_bus_skew.rpt"
  }
  if {[catch {report_cdc -file ${outdir}/fpga_platform_cdc.rpt}]} {
    puts "WARNING: report_cdc failed (see Vivado log)"
  } else {
    puts "INFO: wrote ${outdir}/fpga_platform_cdc.rpt"
  }
}

proc fpga_platform_source_tooling {} {
  if {![info exists ::env(FPGA_PLATFORM_DIR)]} {
    return
  }
  set script [file normalize \
    [file join $::env(FPGA_PLATFORM_DIR) scripts fpga_platform_design.tcl]]
  if {[info script] ne $script && [file exists $script]} {
    source $script
  }
}