# add_mc.tcl -- run by build.sh after the Icicle reference design has been
# generated: adds the MC-RISCV SoC (mc_apb_cdc around mc_fpga_top) as an APB
# target on FIC3 at 0x4100_0000 (slot 1 of FIC_3_0x4xxx_xxxx, 16 MB, the SoC
# decodes the low 20 address bits), clocks it from its own CCC at MC_FREQ MHz, default 25
# (the SoC meets timing up to about 39 MHz; FIC3 runs at 50 MHz and the
# crossing is in mc_apb_cdc), then runs synthesis, place and route, timing
# and programming data, and exports a FlashPro Express job for the fabric
# and sNVM only. Nothing is programmed.
set root  $::env(MC_ROOT)
set build $::env(MC_BUILD)
set ref   "$build/ref"
set freq  [expr {[info exists ::env(MC_FREQ)] ? $::env(MC_FREQ) : 25}]
set top   {MC_RISCV_ICICLE}
cd $ref
source ./script_support/additional_configurations/functions.tcl

set prj [lindex [glob $ref/BASE_DESIGN*/*.prjx] 0]
open_project -file $prj
set project_dir [file dirname $prj]

# ---------------- the RTL, with a bus interface for SmartDesign ----------------
foreach f [lsort [glob $build/src/*.v $build/src/*.sv]] {
    import_files -convert_EDN_to_HDL 0 -library {work} -hdl_source $f
}
build_design_hierarchy
create_hdl_core -file "$project_dir/hdl/mc_apb_cdc.v" -module {mc_apb_cdc} -library {work} -package {}
hdl_core_add_bif -hdl_core_name {mc_apb_cdc} -bif_definition {APB:AMBA:AMBA2:slave} -bif_name {APB_TARGET} -signal_map {\
"PADDR:paddr" \
"PENABLE:penable" \
"PWRITE:pwrite" \
"PRDATA:prdata" \
"PWDATA:pwdata" \
"PREADY:pready" \
"PSLVERR:pslverr" \
"PSELx:psel" }

# ---------------- its clock, from the board's 50 MHz reference ----------------
create_and_configure_core -download_core -core_vlnv {Actel:SgCore:PF_CCC:*} -component_name {MC_CCC} -params [subst {\
"PLL_IN_FREQ_0:50" \
"GL0_0_IS_USED:true" \
"GL0_0_OUT_FREQ:$freq" \
"GL0_0_FABCLK_USED:true" \
"GL1_0_IS_USED:false" \
"GL2_0_IS_USED:false" \
"GL3_0_IS_USED:false" }]

set sd_name {CLOCKS_AND_RESETS}
open_smartdesign -sd_name $sd_name
sd_instantiate_component -sd_name $sd_name -component_name {MC_CCC} -instance_name {MC_CCC_0}
sd_create_scalar_port -sd_name $sd_name -port_name {MC_CLK} -port_direction {OUT}
sd_connect_pins -sd_name $sd_name -pin_names {"CLKINT_REF_CLK_50MHz:Y" "MC_CCC_0:REF_CLK_0"}
sd_connect_pins -sd_name $sd_name -pin_names {"MC_CCC_0:OUT0_FABCLK_0" "MC_CLK"}
sd_connect_pins -sd_name $sd_name -pin_names {"RESET_FIC_3_CLK:PLL_POWERDOWN_B" "MC_CCC_0:PLL_POWERDOWN_N_0"}
sd_mark_pins_unused -sd_name $sd_name -pin_names {MC_CCC_0:PLL_LOCK_0}
save_smartdesign -sd_name $sd_name
generate_component -component_name $sd_name

# ---------------- FIC3: open slot 1 (0x4100_0000 - 0x41FF_FFFF) ----------------
# Reconfigure the CoreAPB3 in place and export its slot 1 from
# FIC_3_ADDRESS_GENERATION (the reference's DRI_CCC_DEMO uses the same slot).
configure_core -component_name {FIC_3_0x4xxx_xxxx} -params {"APBSLOT1ENABLE:true"}
set sd_name {FIC_3_ADDRESS_GENERATION}
open_smartdesign -sd_name $sd_name
sd_update_instance -sd_name $sd_name -instance_name {FIC_3_0x4xxx_xxxx_0}
sd_connect_pin_to_port -sd_name $sd_name -pin_name {FIC_3_0x4xxx_xxxx_0:APBmslave1} -port_name {FIC_3_0x41xx_xxxx}
save_smartdesign -sd_name $sd_name
generate_component -component_name $sd_name

set sd_name {FIC_3_PERIPHERALS}
open_smartdesign -sd_name $sd_name
sd_update_instance -sd_name $sd_name -instance_name {FIC_3_ADDRESS_GENERATION_1}
sd_create_scalar_port -sd_name $sd_name -port_name {MC_CLK} -port_direction {IN}
sd_instantiate_hdl_core -sd_name $sd_name -hdl_core_name {mc_apb_cdc} -instance_name {MC_RISCV_0}
sd_connect_pins -sd_name $sd_name -pin_names {"FIC_3_ADDRESS_GENERATION_1:FIC_3_0x41xx_xxxx" "MC_RISCV_0:APB_TARGET"}
sd_connect_pins -sd_name $sd_name -pin_names {"PCLK" "MC_RISCV_0:pclk"}
sd_connect_pins -sd_name $sd_name -pin_names {"PRESETN" "MC_RISCV_0:presetn"}
sd_connect_pins -sd_name $sd_name -pin_names {"MC_CLK" "MC_RISCV_0:mclk"}
sd_mark_pins_unused -sd_name $sd_name -pin_names {MC_RISCV_0:led_run}
sd_mark_pins_unused -sd_name $sd_name -pin_names {MC_RISCV_0:led_done}
save_smartdesign -sd_name $sd_name
generate_component -component_name $sd_name

set sd_name $top
open_smartdesign -sd_name $sd_name
sd_update_instance -sd_name $sd_name -instance_name {CLOCKS_AND_RESETS}
sd_update_instance -sd_name $sd_name -instance_name {FIC_3_PERIPHERALS_1}
sd_connect_pins -sd_name $sd_name -pin_names {"CLOCKS_AND_RESETS:MC_CLK" "FIC_3_PERIPHERALS_1:MC_CLK"}
save_smartdesign -sd_name $sd_name
generate_component -component_name $sd_name
build_design_hierarchy
set_root -module ${top}::work

# The derived constraints include the new CCC's clock; FIC3's clock is
# already its own asynchronous group there, so the crossing is not timed.
derive_constraints_sdc
save_project

# ---------------- the flow ----------------
run_tool -name {SYNTHESIZE}
run_tool -name {PLACEROUTE}
run_tool -name {VERIFYTIMING}
configure_tool -name {CONFIGURE_PROG_OPTIONS} -params {back_level_version:0} \
    -params design_version:0 -params silicon_signature:1c1c1e
run_tool -name {GENERATEPROGRAMMINGDATA}
export_fpe_job $top "$build/job" "FABRIC_SNVM" 1 0
save_project
