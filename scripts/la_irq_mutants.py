#!/usr/bin/env python3
"""la_irq_mutants.py -- the interrupt part of the side-table lookahead must be able to fail.

Programs built with TACLE_TICK=10000 TACLE_TICK_EARLY=1 (<name>_tickE): the
tick handler touches shared memory early (8th instruction; Ibex: 5th from the vector slot), interrupts on.
At L = W = 8 (build/vl_irq/lat8/tb), lookahead only (+LAPRED=3, no budget, no
credit: every LO grant is a lookahead grant):
  correct : side_table.py --handler tacle_tick   -> the handler is NOT quiet,
            so no window is quiet while MIE = 1: HI stays within C0 + L - 1
            (L - 1: release blocking by an LO access granted before the job)
  mutant  : side_table.py --mutant-handler-quiet -> claims the handler quiet:
            HI must be delayed
Writes results/la_irq_mutants.csv.  usage: python3 scripts/la_irq_mutants.py

IBEX=1: the same on the Ibex SoC (build/vl_ibex/lat8/tb) with the vectored
builds <name>_tickvE (TACLE_TICK_VEC=1 TACLE_TICK_EARLY=1); the handler entry
is the timer vector slot tacle_vec_mti -> results/ibex_la_irq_mutants.csv.
Every run also reports unsound (must be 0 for the correct table).
"""
import os
import csv, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

PROGS = ["recursion", "fac", "adpcm_dec", "ndes", "huff_enc", "sha", "md5", "bitcount"]
L = 8
IBEX = os.environ.get("IBEX") == "1"
SIM = f"build/vl_ibex/lat{L}/tb" if IBEX else f"build/vl_irq/lat{L}/tb"
SFX, HSYM = ("_tickvE", "tacle_vec_mti") if IBEX else ("_tickE", "tacle_tick")

def table(p, tag):
    out = f"build/tacle/{p}{SFX}_w{L}_{tag}.st"
    flag = ["--mutant-handler-quiet"] if tag == "mutant" else []
    subprocess.run([sys.executable, "scripts/side_table.py", f"build/tacle/{p}{SFX}.elf",
                    f"sw/tacle/hex/{p}{SFX}.hex", out, str(L), "--handler", HSYM] + flag,
                   check=True, capture_output=True)
    return out

def sim(p, *args):
    out = subprocess.run([SIM, f"+HEX=sw/tacle/hex/{p}{SFX}.hex", "+MAXCYC=400000000", *args],
                         capture_output=True, text=True).stdout
    return {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", re.search(r"^RESULT (.*)$", out, re.M).group(1))}

def one(p):
    c0 = sim(p, "+LO=0")
    row = dict(name=p, c0=c0["job_max"], irqs=c0["irqs"])
    for tag in ("correct", "mutant"):
        r = sim(p, "+LAPRED=3", f"+STAB={table(p, tag)}", "+POLICY=2", "+PERIOD=0", "+BMCFG=12", "+CREDIT=0")
        row[f"{tag}_delay"] = r["job_max"] - c0["job_max"]
        row[f"{tag}_lo"] = r["lo_job"]
        row[f"{tag}_unsound"] = r["unsound"]
    return row

with ThreadPoolExecutor() as pool:
    rows = list(pool.map(one, PROGS))
for r in rows:
    print(r)
with open(f"results/{'ibex_' if IBEX else ''}la_irq_mutants.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
