#!/usr/bin/env python3
"""la_unit_cost.py -- logic of the COMPLETE lookahead units (syn/la_unit_cost.v): the rule plus the logic that keeps the
safe bits (and ra for LA2) at the core's register write port. Same Yosys flow as la_cost.py and ibex_cost.py, which count
the rule alone (column "rule"). Writes results/la_unit_cost.csv.  usage: python3 scripts/la_unit_cost.py
"""
import csv, re, subprocess
S = "rtl/lookahead.v rtl/lookahead2.v rtl/lookahead_st.v syn/la_unit_cost.v"
def cost(top, **p):
    ch = "".join(f"chparam -set {k} {v} {top}; " for k, v in p.items())
    o = subprocess.run(["yosys", "-p", f"read_verilog -sv {S}; {ch}synth -top {top} -flatten -lut 6; stat"], capture_output=True, text=True, check=True).stdout
    o = o[o.rindex("Printing statistics"):]
    return int(re.findall(r"\$lut\s+(\d+)", o)[-1]), sum(int(n) for n in re.findall(r"\$_S?DFF\w*\s+(\d+)", o))
rows = []
for name, w, top, rule, p in [("LA1", 4, "lookahead", "lookahead", {})] + [("LA2", 4, "la2_unit", "lookahead2", {"AW": 17})] + \
        [("LA-ST", w, "la_st_unit", "lookahead_st", {"IRQ": 0}) for w in (4, 8, 16)] + [("LA-ST+irq", w, "la_st_unit", "lookahead_st", {"IRQ": 1}) for w in (4, 8, 16)] + \
        [("LA-ST+irq (Ibex)", w, "la_st_unit_ibex", None, {}) for w in (4, 8, 16)]:
    l, f = cost(top, W=w, **p)
    r = cost(rule, **({"W": w} if rule != "lookahead_st" else {}), **p)[0] if rule else ""
    rows.append(dict(unit=name, W=w, luts=l, rule=r, flops=f)); print(rows[-1], flush=True)
with open("results/la_unit_cost.csv", "w", newline="") as f:
    wr = csv.DictWriter(f, fieldnames=rows[0].keys()); wr.writeheader(); wr.writerows(rows)
