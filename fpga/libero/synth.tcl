# synth.tcl -- standalone Libero SoC synthesis, place & route and timing of
# mc_fpga_top (single-cycle HI core, or Ibex: IBEX=1 run.sh) for the Icicle
# kit's PolarFire SoC.
# Run from the repository root:  make libero   (or fpga/libero/run.sh)
# The sources are copies of the RTL with `define FPGA prepended
# (made by run.sh in build/libero[_ibex]/src, listed in files.txt in compile
# order), so the tool sees the FPGA build.
set root   [pwd]
set bdir   "$root/[expr {[info exists ::env(MC_BUILD)] ? $::env(MC_BUILD) : {build/libero}}]"
set proj   "$bdir/proj"
set period [expr {[info exists ::env(MC_PERIOD)] ? $::env(MC_PERIOD) : 26.0}]

new_project -location $proj -name {mc_fpga} -project_description {} \
    -block_mode 0 -standalone_peripheral_initialization 0 -use_relative_path 0 \
    -hdl {VERILOG} -family {PolarFireSoC} -die {MPFS250T} -package {FCVG484} \
    -speed {STD} -die_voltage {1.05} -part_range {EXT}

set fh [open "$bdir/files.txt"]
set hdl {}
foreach f [split [string trim [read $fh]] "\n"] { create_links -hdl_source "$root/$f"; lappend hdl "$root/$f" }
close $fh
create_links -sdc "$bdir/mc_fpga.sdc"
build_design_hierarchy
set_root -module {mc_fpga_top::work}

# synthesis compiles the sources in the order of files.txt (packages first)
set args {}
foreach f $hdl { lappend args -file $f }
organize_tool_files -tool {SYNTHESIZE} {*}$args -module {mc_fpga_top::work} -input_type {source}
organize_tool_files -tool {SYNTHESIZE}   -file "$bdir/mc_fpga.sdc" -module {mc_fpga_top::work} -input_type {constraint}
organize_tool_files -tool {PLACEROUTE}   -file "$bdir/mc_fpga.sdc" -module {mc_fpga_top::work} -input_type {constraint}
organize_tool_files -tool {VERIFYTIMING} -file "$bdir/mc_fpga.sdc" -module {mc_fpga_top::work} -input_type {constraint}

run_tool -name {SYNTHESIZE}
run_tool -name {PLACEROUTE}
run_tool -name {VERIFYTIMING}
save_project
