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
  catch {set_property STEPS.OPT_DESIGN.ARGS.DIRECTIVE ExploreWithRemap $run_obj}
  catch {set_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE Explore $run_obj}
  catch {set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true $run_obj}
  catch {set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore $run_obj}
  catch {set_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE AggressiveExplore $run_obj}
  catch {set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.IS_ENABLED true $run_obj}
  catch {set_property STEPS.POST_ROUTE_PHYS_OPT_DESIGN.ARGS.DIRECTIVE AggressiveExplore $run_obj}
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
  if {[catch {report_cdc -details -file ${outdir}/fpga_platform_cdc.rpt}]} {
    puts "WARNING: report_cdc failed (see Vivado log)"
  } else {
    puts "INFO: wrote ${outdir}/fpga_platform_cdc.rpt"
  }
}

# Synthesis-only run + constraint/CDC/timing audit reports (no impl_1/bitstream).
proc fpga_platform_synth_only {project_name} {
  global ADI_USE_OOC_SYNTHESIS
  global ADI_MAX_OOC_JOBS

  if {[info exists ::env(ADI_MAX_THREADS)] && $::env(ADI_MAX_THREADS) ne ""} {
    set_param general.maxThreads ${::env(ADI_MAX_THREADS)}
    puts "INFO: maxThreads set to ${::env(ADI_MAX_THREADS)}"
  }

  set jobs 1
  if {[info exists ::env(ADI_MAX_OOC_JOBS)] && $::env(ADI_MAX_OOC_JOBS) ne ""} {
    set jobs $::env(ADI_MAX_OOC_JOBS)
  } elseif {[info exists ADI_MAX_OOC_JOBS] && $ADI_MAX_OOC_JOBS ne ""} {
    set jobs $ADI_MAX_OOC_JOBS
  }

  set use_ooc 1
  if {[info exists ADI_USE_OOC_SYNTHESIS]} {
    set use_ooc $ADI_USE_OOC_SYNTHESIS
  }

  set synth_runs [list synth_1]
  if {$use_ooc == 1} {
    set ooc_runs [get_runs -quiet system_*_synth_1]
    if {[llength $ooc_runs] > 0} {
      set synth_runs [concat $ooc_runs [list synth_1]]
    }
  }

  launch_runs -jobs $jobs {*}$synth_runs
  wait_on_run synth_1

  set run_obj [get_runs synth_1]
  set prog [get_property PROGRESS $run_obj]
  set status [get_property STATUS $run_obj]
  puts "INFO: synth_1 finished: project=$project_name progress=$prog status='$status'"
  if {$prog ne "100%" || [string match "*ERROR*" $status]} {
    error "ERROR: synth_1 failed for $project_name (progress=$prog, status='$status')"
  }

  open_run synth_1
  set outdir [pwd]

  report_timing_summary -delay_type min_max -report_unconstrained -check_timing_verbose -max_paths 20 -input_pins -file ${outdir}/timing_synth.log
  puts "INFO: wrote ${outdir}/timing_synth.log"

  if {[catch {report_clocks -file ${outdir}/fpga_platform_synth_clocks.rpt} err]} {
    puts "WARNING: report_clocks failed: $err"
  } else {
    puts "INFO: wrote ${outdir}/fpga_platform_synth_clocks.rpt"
  }

  if {[catch {report_exceptions -file ${outdir}/fpga_platform_synth_exceptions.rpt} err]} {
    puts "WARNING: report_exceptions failed: $err"
  } else {
    puts "INFO: wrote ${outdir}/fpga_platform_synth_exceptions.rpt"
  }

  if {[catch {report_bus_skew -warn_on_violation -file ${outdir}/fpga_platform_synth_bus_skew.rpt} err]} {
    puts "WARNING: report_bus_skew failed: $err"
  } else {
    puts "INFO: wrote ${outdir}/fpga_platform_synth_bus_skew.rpt"
  }

  if {[catch {report_cdc -details -file ${outdir}/fpga_platform_synth_cdc.rpt} err]} {
    puts "WARNING: report_cdc failed: $err"
  } else {
    puts "INFO: wrote ${outdir}/fpga_platform_synth_cdc.rpt"
  }

  if {[catch {report_methodology -file ${outdir}/fpga_platform_synth_methodology.rpt} err]} {
    puts "WARNING: report_methodology failed: $err"
  } else {
    puts "INFO: wrote ${outdir}/fpga_platform_synth_methodology.rpt"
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