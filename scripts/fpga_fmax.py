#!/usr/bin/env python3
"""fpga_fmax.py -- clock of the FPGA platform with and without the lookahead unit -> results/fpga_fmax.csv
Reads the timing reports of builds in build/fmax/i<ibex>_n<nola>, each made with
  IBEX=<0|1> NOLA=<0|1> BUILD=build/fmax/i<..>_n<..> fpga/libero/run.sh 20.0
and of two with both table entries read at the positive clock edge (table_read = full), build/fmax/i<ibex>_full:
  IBEX=<0|1> STFULL=1 BUILD=build/fmax/i<..>_full fpga/libero/run.sh 20.0
"""
import csv, re
rows = []
for i in (0, 1):
    for n, v in ((0, "n0"), (0, "full"), (1, "n1")):
        D = f"build/fmax/i{i}_{v}/proj/designer/mc_fpga_top/"
        s = re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", open(D + "mc_fpga_top_max_timing_multi_corner.xml").read()))
        slack = float(re.search(r"clk 20\.000 50\.000 (-?[\d.]+) ", s)[1])
        p = re.search(r"Path 1 (\S+) (\S+) [\d.]+ -?[\d.]+ [\d.]+ [\d.]+ [\d.]+ ([\d.]+) ", s)
        luts = re.search(r"Fabric Logic\s*\|\s*(\d+)", open(D + "mc_fpga_top_compile_netlist_resources.rpt").read())[1]
        rows.append(dict(core=("sc", "ibex")[i], lookahead=1 - n, table_read={'n0': 'half', 'full': 'full', 'n1': ''}[v], constraint_ns=20.0, slack_ns=slack, min_period_ns=p[3], fmax_mhz=f"{1000 / float(p[3]):.1f}", fabric_luts=luts, slowest_from=p[1], slowest_to=p[2]))
with open("results/fpga_fmax.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
for r in rows: print(r)
