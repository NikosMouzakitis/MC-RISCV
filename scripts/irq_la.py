#!/usr/bin/env python3
"""irq_la.py -- lookahead alone with a timer interrupt, enforced at all times.

usage: python3 scripts/irq_la.py [program ...]    env JOBS (4)     -> results/irq_la.csv
For every program, core and handler (scripts/tacle_build.py, scripts/irq_sweep.sh): the program in isolation and with
three traffic generators under LA-ST+irq alone. Every job and the whole run, handlers included,
must take the same number of cycles in both, with the same checksum of all executed instructions,
the same number of interrupts, no HI wait and no broken contract.
"""
import csv, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
B, ONLY = "build/irq_la", sys.argv[1:]
os.makedirs(B, exist_ok=True)
SETS = [("sc", 4, "_tick"), ("sc", 8, "_tick"), ("sc", 4, "_t10000H"), ("sc", 4, "_t2000H"), ("sc", 4, "_t500H"),
        ("ibex", 4, "_tickv"), ("ibex", 8, "_tickv"), ("ibex", 4, "_tv10000H"), ("ibex", 4, "_tv2000H"), ("ibex", 4, "_tv500H")]
SAME = ("cycles", "jobs", "job_min", "job_max", "exit", "irqs", "crc")


def run(sim, a):
    o = subprocess.run([sim, *a], capture_output=True, text=True, errors="replace").stdout
    m = re.search(r"^RESULT (.*)$", o, re.M)
    return dict(f.split("=") for f in m[1].split()) if m else {}


def one(j):
    n, core, L, v = j; h = n + v; st = f"{B}/{h}_{core}{L}.st"; sim = f"build/vl_l{'i' if core == 'ibex' else ''}/lat{L}/tb"
    subprocess.run([sys.executable, "scripts/side_table.py", f"build/tacle/{h}.elf", f"sw/tacle/hex/{h}.hex", st, str(L), "--handler",
                    "tacle_vec_mti" if core == "ibex" else "tacle_tick"], check=True, capture_output=True)
    a = [f"+HEX=sw/tacle/hex/{h}.hex", f"+STAB={st}", "+MAXCYC=3000000000", "+LAPRED=3"]
    x = run(sim, a + ["+LO=0"]); y = run(sim, a + ["+LO=14", "+POLICY=2", "+BUDGET=0", "+PERIOD=0", "+BMCFG=12", "+CREDIT=0", "+LAOUT=1"])
    ok = bool(x) and bool(y) and x["halted"] == y["halted"] == "1" and all(x[k] == y[k] for k in SAME) and y["stall_max"] == y["unsound"] == x["unsound"] == "0"
    if not ok: print("BAD", j, {k: (x.get(k), y.get(k)) for k in SAME + ("halted", "stall_max", "unsound")}, flush=True)
    return dict(core=core, L=L, setting=v, name=n, c0=x.get("job_max"), job=y.get("job_max"), cycles=x.get("cycles"), irqs=x.get("irqs"), quiet=x.get("quiet_pct"), lo=y.get("lo_job"), ok=int(ok))


big = {r["name"]: int(r["c0"]) for r in csv.DictReader(open("results/tacle_alone.csv"))}
J = [(n, *s) for s in SETS for n in big if (not ONLY or n in ONLY) and os.path.exists(f"sw/tacle/hex/{n}{s[2]}.hex") and os.path.exists(f"build/tacle/{n}{s[2]}.elf")]
J.sort(key=lambda j: -big[j[0]])
with ThreadPoolExecutor(int(os.environ.get("JOBS", "4"))) as ex: R = list(ex.map(one, J))
f = f"results/irq_la{'_part' if ONLY else ''}.csv"
with open(f, "w", newline="") as h: w = csv.DictWriter(h, fieldnames=R[0].keys()); w.writeheader(); w.writerows(R)
bad = sum(not r["ok"] for r in R); print({s: sum((r["core"], r["L"], r["setting"]) == s for r in R) for s in SETS}); print(f"{len(R)} pairs, {bad} bad"); print("CHECK", "FAIL" if bad else "OK")
