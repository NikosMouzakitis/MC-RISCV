#!/usr/bin/env python3
"""sweep.py — run the HI task under every arbitration setting, compare the
observed worst case with the analytical bound, write a CSV and a table.

usage: python3 scripts/sweep.py build/tb_mc_soc_lat4.out results/sweep.csv

Analysis (per HI job; A = shared accesses per job, L = memory latency,
n = active LO masters, C0 = job time in isolation):
  RR      : every HI access waits for at most n LO transfers
            R <= C0 + A*n*L
  FP      : at most one LO transfer already in flight (L-1 cycles left)
            R <= C0 + A*(L-1)
  MC / LO : as RR, AND the LO masters get at most sum(B) grants per period P;
            a job of length R overlaps at most ceil(R/P)+1 periods
            R  = C0 + min(A*n*L, (ceil(R/P)+1) * n*B * L)   (fixed point)
  MC / HI : no LO grants at all            R <= C0
"""
import csv, math, re, subprocess, sys

SIM, OUT = sys.argv[1], sys.argv[2]
BASE = ["+HEX=sw/hi_task.hex"]
N_LO = 3

def run(**kw):
    args = BASE + [f"+{k.upper()}={v}" for k, v in kw.items()]
    out = subprocess.run(["vvp", "-n", SIM] + args, capture_output=True, text=True).stdout
    m = re.search(r"^RESULT (.*)$", out, re.M)
    if not m:
        sys.exit("no RESULT line:\n" + out)
    r = {k: int(v) for k, v in (f.split("=") for f in m.group(1).split()) if k != "crc"}
    if not r["halted"] or r["exit"] != 0:
        sys.exit(f"run failed {kw}:\n{out}")
    return r

def bound(policy, mode, B, P, C0, A, L, n):
    if n == 0:
        return C0
    if policy == 0:
        return C0 + A * n * L
    if policy == 1:
        return C0 + A * (L - 1)
    if mode == 1:
        return C0
    if P == 0:
        return C0 + A * n * L
    R = C0
    for _ in range(1000):
        Rn = C0 + min(A * n * L, (math.ceil(R / P) + 1) * n * B * L)
        if Rn == R:
            break
        R = Rn
    return R

alone = run(policy=0, lo=0)
C0, A, L = alone["job_max"], alone["job_acc"], alone["lat"]

configs = [
    ("alone (no LO)",       dict(policy=0, lo=0)),
    ("RR",                  dict(policy=0)),
    ("FP",                  dict(policy=1)),
    ("MC B=8 / P=100",      dict(policy=2, budget=8, period=100)),
    ("MC B=4 / P=100",      dict(policy=2, budget=4, period=100)),
    ("MC B=2 / P=100",      dict(policy=2, budget=2, period=100)),
    ("MC B=1 / P=100",      dict(policy=2, budget=1, period=100)),
    ("MC B=1 / P=25",       dict(policy=2, budget=1, period=25)),
    ("MC HI mode",          dict(policy=2, budget=4, period=100, mode=1)),
]

rows = []
for name, kw in configs:
    r = run(**kw)
    n = bin(r["lo"]).count("1")
    b = bound(r["policy"], r["mode"], r["budget"], r["period"], C0, A, L, n)
    lo_bw = 100.0 * r["lo_acc"] * L / r["cycles"]
    rows.append(dict(config=name, policy=r["policy"], mode=r["mode"], budget=r["budget"],
                     period=r["period"], job_max=r["job_max"],
                     slowdown_pct=round(100.0 * (r["job_max"] - C0) / C0, 1),
                     bound=b, bound_holds=int(r["job_max"] <= b),
                     hi_lat_max=r["hi_lat_max"], lo_bus_pct=round(lo_bw, 1),
                     lo_acc=r["lo_acc"], cycles=r["cycles"]))

with open(OUT, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys())
    w.writeheader(); w.writerows(rows)

print(f"LAT={L}  HI job alone C0={C0} cycles, A={A} shared accesses/job, {N_LO} LO hogs (gap 0)\n")
print(f"{'config':<18}{'HI job max':>11}{'slowdown':>10}{'bound':>8}{'ok':>4}"
      f"{'HI acc max':>11}{'LO bus %':>10}")
for r in rows:
    print(f"{r['config']:<18}{r['job_max']:>11}{r['slowdown_pct']:>9.1f}%{r['bound']:>8}"
          f"{'yes' if r['bound_holds'] else 'NO':>4}{r['hi_lat_max']:>11}{r['lo_bus_pct']:>9.1f}%")
print(f"\nwrote {OUT}")
