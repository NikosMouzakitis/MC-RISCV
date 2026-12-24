#!/usr/bin/env python3
"""ibex_cost.py -- logic cost of the HI cores and of LA-ST(+irq) on Ibex (yosys, 6-input LUTs).

Same yosys command as scripts/la_cost.py (synth -flatten -lut 6), so the two
cores are counted alike:
  * riscv_core (rtl/core), the single-cycle core
  * Ibex v2.1.0 as configured in rtl/ibex_hi_core.sv (syn/ibex_synth_top.sv:
    RV32MFast, RegFileFF, no WB stage, no I-cache, no PMP), converted to
    Verilog with sv2v as in lowRISC's own flow (third_party/ibex/syn)
  * LA-ST / LA-ST+irq (rtl/lookahead_st.v) and, for Ibex, LA-ST+irq with the
    two signals the adaptation adds (instr_valid_id gate, "mie = MTIE only")
The sv2v conversion was checked by simulation: the converted Ibex in the SoC
gives the same RESULT lines as the SystemVerilog sources (see the commit).
Writes results/ibex_cost.csv.  usage: python3 scripts/ibex_cost.py
needs sv2v (SV2V=path, default build/tools/sv2v/sv2v-Linux/sv2v)
"""
import csv, glob, os, re, subprocess

SV2V = os.environ.get("SV2V", "build/tools/sv2v/sv2v-Linux/sv2v")
I = "third_party/ibex"
P = f"{I}/vendor/lowrisc_ip/ip"
C = f"{I}/dv/uvm/core_ibex/common/prim"
PKGS = [f"{C}/prim_pkg.sv"] + [f"{P}/prim/rtl/{p}.sv" for p in
        ("prim_ram_1p_pkg", "prim_secded_pkg", "prim_util_pkg", "prim_mubi_pkg", "prim_count_pkg", "prim_cipher_pkg")] \
       + [f"{I}/rtl/ibex_pkg.sv"]
B = "build/synth_ibex"
os.makedirs(B, exist_ok=True)

def stat(script):
    out = subprocess.run(["yosys", "-p", script], capture_output=True, text=True, check=True).stdout
    out = out[out.rindex("Printing statistics"):]
    luts = int(re.findall(r"\$lut\s+(\d+)", out)[-1])
    flops = sum(int(n) for c, n in re.findall(r"\$_(S?DFF\w*)\s+(\d+)", out))
    return luts, flops

# Ibex -> Verilog (SYNTHESIS: no assertions / DPI, as in syn/syn_yosys.sh)
v = f"{B}/ibex_synth_top.v"
subprocess.run([SV2V, "-DSYNTHESIS", "-DYOSYS", f"-I{P}/prim/rtl", f"-I{I}/vendor/lowrisc_ip/dv/sv/dv_utils",
                "-y", f"{I}/rtl", "-y", C, "-y", f"{P}/prim/rtl", "-y", f"{P}/prim_generic/rtl",
                "--top=ibex_synth_top", *PKGS, "syn/ibex_synth_top.sv", "-w", v], check=True)
# the unused prim_generic_ram_1p keeps a simulation-only $value$plusargs
src = re.sub(r"\$value\$plusargs\([^;]*\);", "show_mem_paths = 1'b0;", open(v).read())
open(v, "w").write(src)
glue = f"{B}/la_st_irq_ibex.sv"
s = open("syn/ibex_synth_top.sv").read()
open(glue, "w").write(s[s.index("module la_st_irq_ibex"):])

rows = []
def add(name, luts_flops, note):
    rows.append(dict(design=name, luts=luts_flops[0], flops=luts_flops[1], note=note))
    print(f"{name:28s} {luts_flops[0]:6d} LUTs {luts_flops[1]:6d} flops  {note}")

core = " ".join(sorted(glob.glob("rtl/core/*.v")))
add("riscv_core", stat(f"read_verilog -sv {core}; synth -top riscv_core -flatten -lut 6; stat"),
    "single-cycle RV32IM, iterative mul/div")
add("ibex", stat(f"read_verilog -sv {v}; synth -top ibex_synth_top -flatten -lut 6; stat"),
    "Ibex v2.1.0 RV32IM, RV32MFast, RegFileFF")
add("LA-ST", stat("read_verilog -sv rtl/lookahead_st.v; synth -top lookahead_st -flatten -lut 6; stat"),
    "side-table check, no interrupts")
add("LA-ST+irq", stat("read_verilog -sv rtl/lookahead_st.v; chparam -set IRQ 1 lookahead_st; "
                      "synth -top lookahead_st -flatten -lut 6; stat"), "single-cycle core (direct mtvec)")
add("LA-ST+irq (Ibex)", stat(f"read_verilog -sv {glue} rtl/lookahead_st.v; synth -top la_st_irq_ibex -flatten -lut 6; stat"),
    "+ instr_valid_id gate + mie = MTIE only")
with open("results/ibex_cost.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
d = {r["design"]: r for r in rows}
print(f"LA-ST+irq: {100 * d['LA-ST+irq']['luts'] / d['riscv_core']['luts']:.1f}% of riscv_core, "
      f"{100 * d['LA-ST+irq (Ibex)']['luts'] / d['ibex']['luts']:.1f}% of Ibex (logic; + 32 safe-bit flops, + the table)")
