#!/usr/bin/env python3
"""unsound_check.py -- the testbench's cycle-level soundness monitor on every program.

The testbench counts `unsound`: cycles in which hi_quiet = 1 while the HI core
requests the shared bus within the next L cycles (it must be 0). The single-
cycle results of tacle_run.py predate that counter, so this script reruns the
lookahead-only runs of every program that passes (results/tacle_alone.csv) with
it, at L = W = 4, no LO traffic needed (hi_quiet does not depend on it):
  LA1, LA2           <name>.hex, interrupts off
  LA-ST              <name>.hex, side table
  LA-ST+irq          <name>_tick.hex (timer every 10^4 cycles), handler-aware table
and checks unsound = 0 and job time = C0 (the predictor never changes HI timing).
Writes results/unsound_check.csv.  usage: python3 scripts/unsound_check.py
(Ibex: results/ibex_tacle_*.csv already record unsound for all its runs.)
"""
import csv, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

SIM, W = "build/vl/lat4/tb", 4
alone = [r for r in csv.DictReader(open("results/tacle_alone.csv")) if r["ok"] == "1"]
irq_c0 = {r["name"]: int(r["c0"]) for r in csv.DictReader(open("results/tacle_irq.csv")) if r["ok"] == "1"}

def stab(hexname, handler=None):
    out = f"build/tacle/{hexname}_w{W}_uc.st"
    subprocess.run([sys.executable, "scripts/side_table.py", f"build/tacle/{hexname}.elf", f"sw/tacle/hex/{hexname}.hex",
                    out, str(W)] + (["--handler", handler] if handler else []), check=True, capture_output=True)
    return out

def sim(hexname, *args):
    out = subprocess.run([SIM, f"+HEX=sw/tacle/hex/{hexname}.hex", "+MAXCYC=2000000000", "+LO=0", *args],
                         capture_output=True, text=True).stdout
    m = re.search(r"^RESULT (.*)$", out, re.M)
    return {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", m.group(1))} if m else {}

def one(r):
    n = r["name"]
    runs = {"la1": (n, "+LAPRED=0"), "la2": (n, "+LAPRED=1"), "la_st": (n, "+LAPRED=2", f"+STAB={stab(n)}"),
            "la_st_irq": (n + "_tick", "+LAPRED=3", f"+STAB={stab(n + '_tick', 'tacle_tick')}")}
    row = dict(name=n)
    for k, (h, *a) in runs.items():
        x = sim(h, *a)
        c0 = int(r["c0"]) if k != "la_st_irq" else irq_c0.get(n, -1)
        row[f"{k}_unsound"] = x.get("unsound", -1)
        row[f"{k}_exact"] = int(x.get("job_max", -2) == c0)
        row[f"{k}_quiet_pct"] = x.get("quiet_pct", -1)
    print(row, flush=True)
    return row

with ThreadPoolExecutor() as pool:
    rows = list(pool.map(one, sorted(alone, key=lambda r: -int(r["c0"]))))
with open("results/unsound_check.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
bad = sum(r[k] != 0 for r in rows for k in r if k.endswith("_unsound")) + \
      sum(r[k] != 1 for r in rows for k in r if k.endswith("_exact"))
print(f"{len(rows)} programs, {4 * len(rows)} runs, {bad} failures")
