#!/usr/bin/env python3
"""st_check.py -- side tables: size statistics, and an instruction-level soundness check.

For every TACLeBench program that passes (results/tacle_alone.csv):
  * table statistics (W = 4): code words, entries with q = 1, distinct entries
    (a dictionary-compressed table needs ceil(log2(distinct)) bits per word)
  * for programs with C0 < 1 M cycles: run the simulator with +COMMIT and replay
    the trace with scripts/side_table.py --trace, which fails if any retired
    instruction is "table quiet" while a shared access follows within W
    instructions (prints the coverage against that oracle)
Writes results/st_check.csv.  usage: python3 scripts/st_check.py
IBEX=1: the traces come from the Ibex SoC (build/vl_ibex/lat4/tb, RVFI retirement
port) -> results/ibex_st_check.csv
"""
import csv, math, os, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

W = 4
IBEX = os.environ.get("IBEX") == "1"
SIM, TAG = ("build/vl_ibex/lat4/tb", "ibex_") if IBEX else ("build/vl/lat4/tb", "")
alone = [r for r in csv.DictReader(open("results/tacle_alone.csv")) if r["ok"] == "1"]

def code_words(n):
    out = subprocess.run(["riscv64-unknown-elf-nm", f"build/tacle/{n}.elf"], capture_output=True, text=True).stdout
    return int(next(l.split()[0] for l in out.splitlines() if l.endswith(" _code_end")), 16) // 4

def one(r):
    n = r["name"]
    st = f"build/tacle/{n}_w{W}.st"
    subprocess.run([sys.executable, "scripts/side_table.py", f"build/tacle/{n}.elf", f"sw/tacle/hex/{n}.hex",
                    st, str(W)], check=True, capture_output=True)
    cw = code_words(n)
    e = [int(l, 16) for l in open(st)][:cw]
    row = dict(name=n, code_words=cw, q_entries=sum(x >> 32 & 1 for x in e), distinct=len(set(e)),
               index_bits=max(1, math.ceil(math.log2(len(set(e))))), checked=0, trace_instr="", trace_oracle_pct="",
               trace_table_pct="", sound="")
    if int(r["c0"]) < 1_000_000:
        with tempfile.NamedTemporaryFile(suffix=".tr", dir="build") as tr:
            subprocess.run([SIM, f"+HEX=sw/tacle/hex/{n}.hex", "+LO=0", f"+COMMIT={tr.name}",
                            "+MAXCYC=2000000000"], capture_output=True, check=True)
            out = subprocess.run([sys.executable, "scripts/side_table.py", f"build/tacle/{n}.elf",
                                  f"sw/tacle/hex/{n}.hex", os.devnull, str(W), "--trace", tr.name],
                                 capture_output=True, text=True).stdout
        m = re.search(r"trace: (\d+) instructions, oracle ([\d.]+)%, table ([\d.]+)%", out)
        row.update(checked=1, sound=int(bool(m) and "UNSOUND" not in out))
        if m:
            row.update(trace_instr=m.group(1), trace_oracle_pct=m.group(2), trace_table_pct=m.group(3))
    print(row, flush=True)
    return row

with ThreadPoolExecutor(max_workers=6) as pool:
    rows = list(pool.map(one, alone))
with open(f"results/{TAG}st_check.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
print(f"checked {sum(r['checked'] for r in rows)} programs, unsound {sum(r['checked'] and not r['sound'] for r in rows)}")
