#!/usr/bin/env python3
"""ibex_fpga_patch.py -- the copy of Ibex's ibex_core.sv used by the FPGA build
(Verilator build/vl_fpga_ibex and Libero), with two edits in the RVFI tracer
(`ifdef RVFI: Ibex's verification port, not the core) that Synplify cannot
compile; the core logic is untouched:
  1. ~(a & b) over two hierarchical references (1-bit, the RVFI trap flag)
     becomes the identical !(a && b): Synplify cannot size ~ over them.
  2. the RVFI extension trace of the performance counters (rvfi_ext_mhpmcounters,
     not connected in rtl/ibex_hi_core.sv) is tied to zero: Synplify does not
     support a hierarchical reference into an array.
The FPGA build is compared run by run with the unmodified Ibex simulation
(scripts/fpga_check.py --ibex), which also covers these edits.
usage: ibex_fpga_patch.py IN OUT
"""
import sys
src, dst = sys.argv[1:3]
s = open(src).read()
edits = [
    ("~(id_stage_i.ebrk_insn & id_stage_i.controller_i.ebreak_into_debug)",
     "!(id_stage_i.ebrk_insn && id_stage_i.controller_i.ebreak_into_debug)", 2),
    ("rvfi_ext_stage_mhpmcounters[i][k]  <= cs_registers_i.mhpmcounter[k+3][31:0];",
     "rvfi_ext_stage_mhpmcounters[i][k]  <= '0;  // FPGA build (scripts/ibex_fpga_patch.py)", 1),
    ("rvfi_ext_stage_mhpmcountersh[i][k] <= cs_registers_i.mhpmcounter[k+3][63:32];",
     "rvfi_ext_stage_mhpmcountersh[i][k] <= '0;  // FPGA build (scripts/ibex_fpga_patch.py)", 1),
]
for a, b, n in edits:
    if s.count(a) != n:
        sys.exit(f"ibex_fpga_patch: expected {n} x {a!r}, found {s.count(a)}")
    s = s.replace(a, b)
open(dst, "w").write(s)
