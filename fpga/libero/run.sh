#!/bin/sh
# run.sh -- prepare sources and constraints, then run synth.tcl in Libero batch mode.
# Usage (from the repository root): fpga/libero/run.sh [period_ns]
#   IBEX=1: the SoC with Ibex as the HI core (build/libero_ibex); its file list
#   is the one Verilator used for build/vl_fpga_ibex/lat4 (make that first).
#   NOLA=1: without the lookahead unit and its table, to see what they cost in
#   clock frequency.   STFULL=1: both table entries read at the positive clock
#   edge, so that the lookahead has the whole cycle.   BUILD=dir: another build directory.
set -e
PERIOD=${1:-26.0}
LIBERO=${LIBERO:-/usr/local/microchip/Libero_SoC_2026.1/Libero_SoC/Designer/bin/libero}
export LM_LICENSE_FILE=${LM_LICENSE_FILE:-1702@$(hostname)}
if [ "${IBEX:-0}" = 1 ]; then
    B=build/libero_ibex
    DEFS='`define FPGA
`define IBEX_CORE
`define RVFI
`define SYNTHESIS'
    VF=${VFILES:-build/vl_fpga_ibex/lat4/Vtb_fpga__verFiles.dat}
    [ -f $VF ] || { echo "make build/vl_fpga_ibex/lat4/tb first"; exit 1; }
    # Verilator also parsed modules that only unused generate branches of Ibex
    # name (scrambled RAM for the icache, its PRINCE cipher and LFSR): left out
    FILES=$(grep '^S' $VF | grep -o '"[^"]*"' | tr -d '"' | grep -v '/usr/\|verilated\|tb_fpga' |
            grep -v 'prim_ram_1p\.sv\|prim_ram_1p_adv\|prim_ram_1p_scr\|prim_generic_ram_1p\|prim_prince\|prim_lfsr\|prim_subst_perm')
else
    B=build/libero
    DEFS='`define FPGA'
    FILES=$(make -s print-rtl-fpga)
fi
[ "${NOLA:-0}" = 1 ] && B=${B}_nola && DEFS="$DEFS
\`define NO_LOOKAHEAD"
[ "${STFULL:-0}" = 1 ] && B=${B}_stfull && DEFS="$DEFS
\`define ST_FULL"
B=${BUILD:-$B}
rm -rf $B && mkdir -p $B/src
: > $B/files.txt
# packages first, then the modules, and last the modules that read signals of
# their submodules by hierarchical reference (the compiler needs those
# submodules first); files that are only `included are copied next to the
# sources (the compiler looks there) but not compiled
LAST='ibex_core.sv ibex_top.sv ibex_hi_core.sv mc_soc.v mc_fpga_top.v'
ORDERED=$(echo "$FILES" | tr ' ' '\n' | grep '_pkg\.sv$' || true
          echo "$FILES" | tr ' ' '\n' | grep -v '_pkg\.sv$' | while read f; do
              case " $LAST " in *" $(basename $f) "*) ;; *) echo $f ;; esac; done
          for l in $LAST; do echo "$FILES" | tr ' ' '\n' | grep "/$l\$" || true; done)
for f in $ORDERED; do
    n=$(basename "$f")
    case "$n" in
        *.svh|prim_assert.sv|prim_flop_macros.sv) cp "$f" $B/src/$n ;;
        *) { echo "$DEFS"; cat "$f"; } > $B/src/$n; echo "$B/src/$n" >> $B/files.txt ;;
    esac
done
cat > $B/mc_fpga.sdc <<SDC
create_clock -name {clk} -period $PERIOD [ get_ports { clk } ]
SDC
MC_BUILD=$B MC_PERIOD=$PERIOD "$LIBERO" SCRIPT:fpga/libero/synth.tcl LOGFILE:$B/libero.log
