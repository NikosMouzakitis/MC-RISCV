#!/bin/sh
# build.sh -- the Icicle kit reference design (Linux, MSS) with
# the MC-RISCV SoC as an APB peripheral on FIC3 at 0x4100_0000, built in
# Libero batch mode up to timing and programming data. Nothing is programmed.
#
# Usage (from the repository root): fpga/icicle/build.sh
#   ICICLE_REF   the reference design repository (read only; an exported copy
#                of its HEAD is built in build/icicle/ref)
#   LIBERO       the libero binary
#   IBEX=1       the SoC with Ibex as the HI core (build/icicle_ibex): its sources
#                as one file (scripts/fpga_flatten.py, from the file list of the
#                checked build build/vl_fpga_ibex_cdc/lat4, which must exist; VFILES=another list)
#   STFULL=1     both table entries read at the rising clock edge (rtl/fpga/fpga_local_mem.v)
#   MC_FREQ      clock of the SoC in MHz (default 25)
#   BUILD=dir    another build directory
# Output: build/icicle/ (project in build/icicle/ref/BASE_DESIGN_*),
#   logs build/icicle/ref.log and build/icicle/mc.log, FlashPro Express job
#   build/icicle/job/MC_RISCV_ICICLE.job (fabric + sNVM only: the eNVM and
#   with it the Hart Software Services on the board are left untouched).
set -e
R=$(pwd)
B=${BUILD:+$R/$BUILD}; B=${B:-$R/build/icicle$([ "${IBEX:-0}" = 1 ] && echo _ibex)}
REF=${ICICLE_REF:?set ICICLE_REF to a clone of https://github.com/polarfire-soc/icicle-kit-reference-design}
LIBERO=${LIBERO:-/usr/local/microchip/Libero_SoC_2026.1/Libero_SoC/Designer/bin/libero}
export LM_LICENSE_FILE=${LM_LICENSE_FILE:-1702@$(hostname)}

if [ -n "$MC_REUSE_REF" ] && [ -d "$B/ref_clean" ]; then
    # reuse the generated reference design (debugging add_mc.tcl)
    rm -rf "$B/ref" "$B/src" "$B/job" && mkdir -p "$B/src" "$B/job"
    cp -a "$B/ref_clean" "$B/ref"
else
    rm -rf "$B" && mkdir -p "$B/ref" "$B/src" "$B/job"
    git -C "$REF" archive HEAD | tar -x -C "$B/ref"
    git -C "$REF" describe --tags --always > "$B/ref_version.txt"
fi
if [ "${IBEX:-0}" = 1 ]; then
    python3 scripts/fpga_flatten.py ${VFILES:-build/vl_fpga_ibex_cdc/lat4/Vtb_fpga__verFiles.dat} \
        "$B/src/mc_soc_ibex.sv" --exclude mc_apb_cdc.v
    { echo '`define FPGA'; echo '`define IBEX_CORE'; cat rtl/fpga/mc_apb_cdc.v; } > "$B/src/mc_apb_cdc.v"
else
    for f in $(make -s print-rtl-fpga) rtl/fpga/mc_apb_cdc.v; do
        { echo '`define FPGA'; cat "$f"; } > "$B/src/$(basename "$f")"
    done
fi

if [ "${STFULL:-0}" = 1 ]; then
    for f in "$B"/src/*; do { echo '`define ST_FULL'; cat "$f"; } > "$f.tmp"; mv "$f.tmp" "$f"; done
fi

# 1. the reference design, as the board's own: production die, Linux MSS
cd "$B/ref"
if [ ! -d "$B/ref_clean" ] || [ -z "$MC_REUSE_REF" ]; then
    "$LIBERO" SCRIPT:MPFS_ICICLE_KIT_REFERENCE_DESIGN.tcl \
        "SCRIPT_ARGS:MPFS250T+MSS_LINUX+TOP_LEVEL_NAME:MC_RISCV_ICICLE" LOGFILE:"$B/ref.log"
    rm -rf "$B/ref_clean" && cp -a "$B/ref" "$B/ref_clean"
fi
# 2. add the SoC, run the flow, export the job
MC_ROOT="$R" MC_BUILD="$B" "$LIBERO" SCRIPT:"$R/fpga/icicle/add_mc.tcl" LOGFILE:"$B/mc.log"
grep -E "constraints have|Error" "$B/mc.log" | tail -5
