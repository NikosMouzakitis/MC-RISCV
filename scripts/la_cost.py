#!/usr/bin/env python3
"""la_cost.py -- logic cost of the lookahead predictors (yosys, 6-input LUTs).

Writes results/la_cost.csv. Only the predictor logic is counted: the extra
instruction-memory read ports (W words for lookahead.v, 2^W-1 for lookahead2.v)
and the SoC's 32 safe bits + ra copy (64 flip-flops) are listed separately.
LA-ST (lookahead_st.v) reads one 33-bit side-table word per cycle (table_bits
per instruction word) and needs only the 32 safe bits; its logic does not
depend on W.
usage: python3 scripts/la_cost.py
"""
import csv, re, subprocess

def luts(src, top, params):
    ch = f"chparam " + " ".join(f"-set {k} {v}" for k, v in params.items()) + f" {top}; " if params else ""
    out = subprocess.run(["yosys", "-p", f"read_verilog -sv {src}; {ch}"
                          f"synth -top {top} -flatten -lut 6; stat"],
                         capture_output=True, text=True, check=True).stdout
    return int(re.findall(r"\$lut\s+(\d+)", out)[-1])

import glob
rows = [dict(predictor="core (reference)", W=0, luts=luts(" ".join(sorted(glob.glob("rtl/core/*.v"))), "riscv_core", {}),
             imem_ports=1, flops=0, table_bits=0)]
for w in (2, 4, 8):
    rows.append(dict(predictor="LA1", W=w, luts=luts("rtl/lookahead.v", "lookahead", {"W": w}),
                     imem_ports=w, flops=0, table_bits=0))
for w in (2, 4):
    rows.append(dict(predictor="LA2", W=w, luts=luts("rtl/lookahead2.v", "lookahead2", {"W": w, "AW": 17}),
                     imem_ports=2 ** w - 1, flops=64, table_bits=0))
st = luts("rtl/lookahead_st.v", "lookahead_st", {})
for w in (4, 8):
    rows.append(dict(predictor="LA-ST", W=w, luts=st, imem_ports=0, flops=32, table_bits=33))
# with interrupts: a second table read (the handler's entry; could be a
# register loaded with mtvec); its safe bits use the limit of 2W+2 steps (a
# design with only this predictor keeps one 32-bit vector; our SoC keeps both)
sti = luts("rtl/lookahead_st.v", "lookahead_st", {"IRQ": 1})
for w in (4, 8):
    rows.append(dict(predictor="LA-ST+irq", W=w, luts=sti, imem_ports=0, flops=32, table_bits=34))
with open("results/la_cost.csv", "w", newline="") as f:
    wr = csv.DictWriter(f, fieldnames=rows[0].keys()); wr.writeheader(); wr.writerows(rows)
for r in rows:
    print(r)
