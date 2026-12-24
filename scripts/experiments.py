#!/usr/bin/env python3
"""experiments.py — run every MC-RISCV experiment and write CSVs to results/.

usage: python3 scripts/experiments.py build/tb_mc_soc_lat4.out
(expects sw/hi_task.hex and sw/hi_task_sw{1,2,4,8,16,32}.hex; `make results` builds them)

  results/policies.csv   E1  arbitration policies: HI worst case vs bound, LO bandwidth
  results/monitor.csv    E2  overrun -> HI mode: hardware vs software polling
  results/clo_sweep.csv  E3  HI job worst case vs C_LO: no monitor / HW / SW
  results/trace_*.csv    E4  per-cycle bus traces of one run (for the timeline)
  results/lat_*.csv      E1  latency of every HI bus access, per policy
  results/crit.csv       E5  critical sections: HW vs interrupt-driven SW monitor
  results/crit_raw.csv   E5  every (block size, C_LO) run behind crit.csv
  results/defer.csv      E6  immediate vs deferred (next-period) mode switch
  results/credit.csv     E7  interference credit (plain / paced) vs C_LO mode switch
  results/lookahead.csv  E8  request lookahead added to AMC / credit (LAT=4)
  results/lookahead_lat.csv E8 lookahead alone at LAT=2/4/8
"""
import csv, math, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

SIM = sys.argv[1]
OUT = "results"
N_LO = 3
SW_K = [1, 2, 4, 8, 16, 32]
ATTACK = dict(policy=2, budget=4, period=100)   # LO mode setting for E2-E4
CLO = 3600                                      # optimistic HI budget for E2/E4

def run(hexfile="sw/hi_task.hex", sim=None, **kw):
    args = [f"+HEX={hexfile}"] + [f"+{k.upper()}={v}" for k, v in kw.items()]
    out = subprocess.run(["vvp", "-n", sim or SIM] + args, capture_output=True, text=True).stdout
    m = re.search(r"^RESULT (.*)$", out, re.M)
    if not m:
        sys.exit("no RESULT line:\n" + out)
    r = {k: int(v) for k, v in (f.split("=") for f in m.group(1).split()) if k != "crc"}
    if not r["halted"] or r["exit"] != 0 or "check ok" not in out:
        sys.exit(f"run failed {hexfile} {kw}:\n{out}")
    return r

def write(name, rows):
    with open(os.path.join(OUT, name), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=rows[0].keys())
        w.writeheader(); w.writerows(rows)
    print(f"  wrote {OUT}/{name} ({len(rows)} rows)")

def interference(R, A, L, n, B, P):
    """max LO interference on a HI job window of length R (MC, LO mode)"""
    if P == 0:
        return A * n * L
    return min(A * n * L, (math.ceil(R / P) + 1) * n * B * L)

def bound(policy, mode, B, P, C0, A, L, n):
    if n == 0 or (policy == 2 and mode == 1):
        return C0
    if policy == 0 or (policy == 2 and P == 0):
        return C0 + A * n * L
    if policy == 1:
        return C0 + A * (L - 1)
    R = C0
    for _ in range(1000):
        Rn = C0 + interference(R, A, L, n, B, P)
        if Rn == R:
            break
        R = Rn
    return R

os.makedirs(OUT, exist_ok=True)

# ---------------- reference: the HI task alone ----------------
alone = run(lo=0)
C0, A, L = alone["job_max"], alone["job_acc"], alone["lat"]
print(f"reference: C0={C0} cycles, A={A} shared accesses/job, LAT={L}")

# ---------------- E1: policies ----------------
print("E1 policies")
E1 = [
    ("Alone",           dict(lo=0)),
    ("RR",              dict(policy=0)),
    ("FP",              dict(policy=1)),
    ("MC B=8/P=100",    dict(policy=2, budget=8, period=100)),
    ("MC B=4/P=100",    dict(policy=2, budget=4, period=100)),
    ("MC B=2/P=100",    dict(policy=2, budget=2, period=100)),
    ("MC B=1/P=100",    dict(policy=2, budget=1, period=100)),
    ("MC B=1/P=25",     dict(policy=2, budget=1, period=25)),
    ("MC HI mode",      dict(policy=2, budget=4, period=100, mode=1)),
]
rows = []
for name, kw in E1:
    lat_file = None
    if name in ("RR", "FP", "MC B=1/P=100", "MC HI mode"):
        lat_file = f"{OUT}/lat_{name.split()[0].lower()}{'_hi' if 'HI' in name else ''}.csv"
        kw = dict(kw, latlog=lat_file)
    r = run(**kw)
    n = bin(r["lo"]).count("1")
    b = bound(r["policy"], r["mode"], r["budget"], r["period"], C0, A, L, n)
    rows.append(dict(config=name, job_max=r["job_max"], job_min=r["job_min"], bound=b,
                     slowdown_pct=round(100 * (r["job_max"] - C0) / C0, 1),
                     bound_pct=round(100 * (b - C0) / C0, 1),
                     hi_lat_max=r["hi_lat_max"],
                     lo_bus_pct=round(100 * r["lo_acc"] * L / r["cycles"], 1),
                     latlog=lat_file or ""))
write("policies.csv", rows)

# per-master LO share under FP (starvation)
# (read from a run's console table)
def per_master(**kw):
    args = ["+HEX=sw/hi_task.hex"] + [f"+{k.upper()}={v}" for k, v in kw.items()]
    out = subprocess.run(["vvp", "-n", SIM] + args, capture_output=True, text=True).stdout
    acc = {}
    for m in re.finditer(r"^(\d) (?:HI core|LO gen)\s+(\d+)", out, re.M):
        acc[int(m.group(1))] = int(m.group(2))
    return acc
rows = []
for name, kw in [("RR", dict(policy=0)), ("FP", dict(policy=1)),
                 ("MC B=1/P=100", dict(policy=2, budget=1, period=100))]:
    acc = per_master(**kw)
    rows.append(dict(config=name, m1=acc.get(1, 0), m2=acc.get(2, 0), m3=acc.get(3, 0)))
write("lo_share.csv", rows)

# ---------------- E2: hardware vs software monitor ----------------
print("E2 monitor")
rows = []
none = run(**ATTACK, clo=CLO, bmcfg=0)
rows.append(dict(variant="No monitor", poll_every="", overhead_pct=0.0, job_alone=C0,
                 switch_lat=-1, iso_lat=-1, job_max=none["job_max"], switches=0))
hw = run(**ATTACK, clo=CLO, bmcfg=3)
rows.append(dict(variant="Hardware", poll_every="", overhead_pct=0.0, job_alone=C0,
                 switch_lat=hw["sw_lat_max"], iso_lat=hw["iso_lat_max"],
                 job_max=hw["job_max"], switches=hw["switches"]))
a = run("sw/hi_task_irq.hex", lo=0)
r = run("sw/hi_task_irq.hex", **ATTACK, clo=CLO, bmcfg=0)
rows.append(dict(variant="Software, interrupt", poll_every="irq",
                 overhead_pct=round(100 * (a["job_max"] - C0) / C0, 2), job_alone=a["job_max"],
                 switch_lat=r["sw_lat_max"], iso_lat=r["iso_lat_max"],
                 job_max=r["job_max"], switches=r["switches"]))
for k in SW_K:
    h = f"sw/hi_task_sw{k}.hex"
    a = run(h, lo=0)                                  # overhead: no LO, no overrun
    r = run(h, **ATTACK, clo=CLO, bmcfg=0)
    rows.append(dict(variant=f"Software, every {k}", poll_every=k,
                     overhead_pct=round(100 * (a["job_max"] - C0) / C0, 2), job_alone=a["job_max"],
                     switch_lat=r["sw_lat_max"], iso_lat=r["iso_lat_max"],
                     job_max=r["job_max"], switches=r["switches"]))
write("monitor.csv", rows)

# ---------------- E3: C_LO sweep ----------------
print("E3 C_LO sweep")
n = N_LO
rows = []
for clo in range(3400, 4301, 100):
    r_none = run(**ATTACK, clo=clo, bmcfg=0)
    r_hw = run(**ATTACK, clo=clo, bmcfg=3)
    r_sw = run("sw/hi_task_sw8.hex", **ATTACK, clo=clo, bmcfg=0)
    r_irq = run("sw/hi_task_irq.hex", **ATTACK, clo=clo, bmcfg=0)
    b_none = bound(2, 0, ATTACK["budget"], ATTACK["period"], C0, A, L, n)
    # with the hardware monitor: interference only until C_LO, then <= L
    b_hw = min(b_none, C0 + L + interference(clo, A, L, n, ATTACK["budget"], ATTACK["period"]))
    rows.append(dict(clo=clo, none=r_none["job_max"], hw=r_hw["job_max"], sw8=r_sw["job_max"], irq=r_irq["job_max"],
                     bound_none=b_none, bound_hw=b_hw, overruns_hw=r_hw["ovr"]))
write("clo_sweep.csv", rows)

# ---------------- E4: traces ----------------
print("E4 traces")
run(**ATTACK, clo=CLO, bmcfg=0, trace=f"{OUT}/trace_none.csv")
run(**ATTACK, clo=CLO, bmcfg=3, trace=f"{OUT}/trace_hw.csv")
print(f"  wrote {OUT}/trace_none.csv, {OUT}/trace_hw.csv")

# ---------------- E5: critical sections ----------------
# The HI job processes its samples in blocks of K with interrupts disabled.
# An interrupt-driven software monitor cannot run until the block ends; the
# hardware monitor switches in 1 cycle regardless. C_LO is swept so the
# overrun falls at every phase of a block, and the worst case is kept.
print("E5 critical sections")
CRITK = [1, 2, 4, 8, 16, 32, 64, 128]
CLOS = list(range(3000, 3901, 30))
I_MAX = 35      # longest instruction (34-cycle divide + 1): interrupt entry wait
H_SW = 7        # handler: 6 instructions up to the MC_MODE store, +1 to take effect

SETTINGS = [("regulated", 4, 100), ("unregulated", 4, 0)]   # LO mode: B/P, P=0 = plain RR

def fixed_point(D0, acc, B, P):
    """worst length of a window with D0 cycles of own work and acc shared accesses"""
    R = D0
    for _ in range(1000):
        Rn = D0 + interference(R, acc, L, n, B, P)
        if Rn == R:
            break
        R = Rn
    return R

with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
    jobs = {}
    for k in CRITK:
        hw_hex, sw_hex = f"sw/hi_task_crit{k}.hex", f"sw/hi_task_irqcrit{k}.hex"
        jobs[(k, "hw_alone")] = pool.submit(run, hw_hex, lo=0)
        jobs[(k, "sw_alone")] = pool.submit(run, sw_hex, lo=0)
        for st, B, P in SETTINGS:
            for clo in CLOS:
                jobs[(st, k, "hw", clo)] = pool.submit(run, hw_hex, policy=2, budget=B, period=P, clo=clo, bmcfg=3)
                jobs[(st, k, "sw", clo)] = pool.submit(run, sw_hex, policy=2, budget=B, period=P, clo=clo, bmcfg=0)
    res = {key: f.result() for key, f in jobs.items()}

raw, rows = [], []
for st, B, P in SETTINGS:
  for k in CRITK:
    c0_hw, c0_sw = res[(k, "hw_alone")]["job_max"], res[(k, "sw_alone")]["job_max"]
    d0 = res[(k, "sw_alone")]["masked_max"]           # one block, no interference
    d_max = fixed_point(d0, 2 * k, B, P)              # one block, worst interference
    lat_bound_sw = d_max + I_MAX + H_SW
    viol = 0
    for clo in CLOS:
        h, w = res[(st, k, "hw", clo)], res[(st, k, "sw", clo)]
        bh = min(bound(2, 0, B, P, c0_hw, A, L, n), c0_hw + L + interference(clo, A, L, n, B, P))
        bs = min(bound(2, 0, B, P, c0_sw, A, L, n), c0_sw + L + interference(clo + lat_bound_sw, A, L, n, B, P))
        viol += (h["job_max"] > bh) + (w["job_max"] > bs) + (h["sw_lat_max"] > 1) \
              + (w["sw_lat_max"] > lat_bound_sw)
        raw.append(dict(setting=st, k=k, clo=clo, hw_job=h["job_max"], sw_job=w["job_max"],
                        hw_lat=h["sw_lat_max"], sw_lat=w["sw_lat_max"],
                        hw_leak=h["leak_max"], sw_leak=w["leak_max"],
                        masked=w["masked_max"], bound_hw=bh, bound_sw=bs))
    mine = [r for r in raw if r["k"] == k and r["setting"] == st]
    rows.append(dict(setting=st, budget=B, period=P, k=k, c0_hw=c0_hw, c0_sw=c0_sw,
                     block_alone=d0, block_bound=d_max,
                     masked_max=max(r["masked"] for r in mine),
                     hw_lat=max(r["hw_lat"] for r in mine), sw_lat=max(r["sw_lat"] for r in mine),
                     sw_lat_bound=lat_bound_sw,
                     hw_leak=max(r["hw_leak"] for r in mine), sw_leak=max(r["sw_leak"] for r in mine),
                     hw_job=max(r["hw_job"] for r in mine), sw_job=max(r["sw_job"] for r in mine),
                     bound_hw=max(r["bound_hw"] for r in mine), bound_sw=max(r["bound_sw"] for r in mine),
                     job_gap=max(r["sw_job"] - r["hw_job"] for r in mine),         # same C_LO, SW - HW
                     bound_gap=max(r["bound_sw"] - r["bound_hw"] for r in mine),
                     violations=viol))
    print(f"  {st:11s} K={k:3d}: block {d0}..{d_max}  lat HW {rows[-1]['hw_lat']}  SW {rows[-1]['sw_lat']} (bound {lat_bound_sw})"
          f"  leak SW {rows[-1]['sw_leak']}  job HW {rows[-1]['hw_job']}  SW {rows[-1]['sw_job']}  violations {viol}")
write("crit_raw.csv", raw)
write("crit.csv", rows)

# ---------------- E6: immediate vs deferred mode switch ----------------
# Deferred = the assumption in Awan et al. (RTCSA 2018): HI mode (LO budgets
# -> 0) starts only at the next regulation-period boundary. Same LO bandwidth
# (B/P = 4/100) at three period lengths; C_LO swept so the overrun falls at
# every phase of the period.
print("E6 deferred mode switch")
E6P = [100, 400, 1000]
with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
    jobs = {}
    for P in E6P:
        B = 4 * P // 100
        jobs[(P, "none")] = pool.submit(run, policy=2, budget=B, period=P, clo=CLOS[-1], bmcfg=0)
        for clo in CLOS:
            for d in (0, 1):
                jobs[(P, d, clo)] = pool.submit(run, policy=2, budget=B, period=P, clo=clo, bmcfg=3, defer=d)
    res6 = {k: f.result() for k, f in jobs.items()}
raw6, rows6 = [], []
for P in E6P:
    B = 4 * P // 100
    b_none = bound(2, 0, B, P, C0, A, L, n)
    for clo in CLOS:
        im, de = res6[(P, 0, clo)], res6[(P, 1, clo)]
        raw6.append(dict(period=P, budget=B, clo=clo,
                         imm_job=im["job_max"], def_job=de["job_max"],
                         imm_lat=im["sw_lat_max"], def_lat=de["sw_lat_max"],
                         imm_leak=im["leak_max"], def_leak=de["leak_max"],
                         def_missed=de["missed"],
                         bound_imm=min(b_none, C0 + L + interference(clo, A, L, n, B, P)),
                         bound_def=min(b_none, C0 + L + interference(clo + P, A, L, n, B, P))))
    mine = [r for r in raw6 if r["period"] == P]
    viol = sum((r["imm_job"] > r["bound_imm"]) + (r["def_job"] > r["bound_def"]) + (r["def_lat"] > P + 1)
               for r in mine)
    rows6.append(dict(period=P, budget=B, no_monitor=res6[(P, "none")]["job_max"], bound_none=b_none,
                      imm_lat=max(r["imm_lat"] for r in mine), def_lat=max(r["def_lat"] for r in mine),
                      imm_leak=max(r["imm_leak"] for r in mine), def_leak=max(r["def_leak"] for r in mine),
                      def_missed=sum(r["def_missed"] for r in mine), runs=10 * len(mine),
                      job_gap=max(r["def_job"] - r["imm_job"] for r in mine),
                      bound_gap=max(r["bound_def"] - r["bound_imm"] for r in mine),
                      imm_job=max(r["imm_job"] for r in mine), def_job=max(r["def_job"] for r in mine),
                      violations=viol))
    print(f"  P={P:5d} B={B:3d}: switch imm {rows6[-1]['imm_lat']} def {rows6[-1]['def_lat']} (no switch before job end: {rows6[-1]['def_missed']}/{rows6[-1]['runs']})  leak imm {rows6[-1]['imm_leak']} def {rows6[-1]['def_leak']}"
          f"  same-C_LO job gap {rows6[-1]['job_gap']}  bound gap {rows6[-1]['bound_gap']}  violations {viol}")
write("defer_raw.csv", raw6)
write("defer.csv", rows6)

# ---------------- E7: interference credit vs C_LO mode switch ----------------
# Same guarantee for the HI job: finish within C_HI = C0 * (1 + s).
#  AMC     : hardware switch to HI mode at the largest C_LO the bound allows;
#            after the switch the HI job runs alone, so
#            R <= min(bound_none, C_LO + C0 + L, C0 + L + interference(C_LO))
#  credit  : monitor counts real HI bus-wait cycles, blocks LO at X = C_HI - C0
#            (job = C0 + stalls, so the bound holds by construction)
#  paced   : credit released gradually, +1 cycle every floor(C0 / X) cycles
# Metric: LO grants kept inside HI jobs, LO starvation, HI worst case.
print("E7 interference credit")
SLACK = [2.5, 5, 10, 15, 20, 30]
E7S = [("unregulated", 0, 0), ("regulated", 4, 100)]
def amc_clo(c_hi, B, P):
    best = None
    for clo in range(0, c_hi + 1, 2):
        b = min(bound(2, 0, B, P, C0, A, L, n), clo + C0 + L,
                C0 + L + interference(clo, A, L, n, B, P))
        if b <= c_hi:
            best = clo
    return best
with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
    jobs = {}
    for name, B, P in E7S:
        jobs[(name, "none")] = pool.submit(run, policy=2, budget=B, period=P)
        for sl in SLACK:
            c_hi = int(C0 * (1 + sl / 100)); X = c_hi - C0
            clo = amc_clo(c_hi, B, P)
            jobs[(name, sl, "amc")] = pool.submit(run, policy=2, budget=B, period=P, clo=clo, bmcfg=3)
            jobs[(name, sl, "credit")] = pool.submit(run, policy=2, budget=B, period=P, bmcfg=4, credit=X)
            jobs[(name, sl, "paced")] = pool.submit(run, policy=2, budget=B, period=P, bmcfg=4, credit=X,
                                                    pace=max(1, C0 // X))
    res7 = {k: f.result() for k, f in jobs.items()}
rows7 = []
for name, B, P in E7S:
    nr = res7[(name, "none")]
    for sl in SLACK:
        c_hi = int(C0 * (1 + sl / 100)); X = c_hi - C0
        row = dict(setting=name, budget=B, period=P, slack_pct=sl, c_hi=c_hi, credit=X,
                   amc_clo=amc_clo(c_hi, B, P), none_job=nr["job_max"], none_lo_job=nr["lo_job"])
        for v in ("amc", "credit", "paced"):
            r = res7[(name, sl, v)]
            row.update({f"{v}_job": r["job_max"], f"{v}_lo_job": r["lo_job"],
                        f"{v}_lo_min": r["lo_job_min"], f"{v}_lo_wait": r["lo_wait_max"],
                        f"{v}_lo_total": r["lo_acc"]})
        row["violations"] = sum(row[f"{v}_job"] > c_hi for v in ("amc", "credit", "paced"))
        rows7.append(row)
        print(f"  {name:11s} slack {sl:4}%  C_HI {c_hi}:  LO grants in jobs  AMC {row['amc_lo_job']:5d} (C_LO {row['amc_clo']})"
              f"  credit {row['credit_lo_job']:5d}  paced {row['paced_lo_job']:5d}  | LO max wait  AMC {row['amc_lo_wait']}"
              f"  credit {row['credit_lo_wait']}  paced {row['paced_lo_wait']}  | HI max {row['amc_job']}/{row['credit_job']}/{row['paced_job']}"
              f"  violations {row['violations']}")
write("credit.csv", rows7)

# ---------------- E8: request lookahead ----------------
# The lookahead unit (rtl/lookahead.v) raises hi_quiet when the next LAT
# instructions of the HI core cannot access the shared bus; LO grants made then
# cannot delay the HI core and are allowed in HI mode and beyond the credit.
# (a) LAT=4: every E7 configuration with and without lookahead, plus slack 0.
# (b) LAT=2/4/8: lookahead alone (no other LO access), HI must stay at C0.
print("E8 request lookahead")
LA = 8
SLACK8 = [0] + SLACK
with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
    jobs = {}
    for sl in SLACK8:
        c_hi = int(C0 * (1 + sl / 100)); X = c_hi - C0
        clo = amc_clo(c_hi, 0, 0)
        amc = dict(clo=clo, bmcfg=3) if clo is not None else dict(mode=1)
        base = dict(policy=2, budget=0, period=0)
        jobs[(sl, "amc")] = pool.submit(run, **base, **amc)
        jobs[(sl, "amc_la")] = pool.submit(run, **base, **dict(amc, bmcfg=amc.get("bmcfg", 0) | LA))
        jobs[(sl, "credit")] = pool.submit(run, **base, bmcfg=4, credit=X)
        jobs[(sl, "credit_la")] = pool.submit(run, **base, bmcfg=4 | LA, credit=X)
        if X > 0:
            jobs[(sl, "paced_la")] = pool.submit(run, **base, bmcfg=4 | LA, credit=X, pace=max(1, C0 // X))
    for lat in (2, 4, 8):
        sim = f"build/tb_mc_soc_lat{lat}.out"
        jobs[("L", lat, "alone")] = pool.submit(run, sim=sim, lo=0)
        jobs[("L", lat, "la")] = pool.submit(run, sim=sim, policy=2, budget=0, period=0, bmcfg=4 | LA, credit=0)
        jobs[("L", lat, "rr")] = pool.submit(run, sim=sim, policy=0)
    res8 = {k: f.result() for k, f in jobs.items()}
rows8 = []
for sl in SLACK8:
    c_hi = int(C0 * (1 + sl / 100))
    row = dict(slack_pct=sl, c_hi=c_hi, amc_clo=amc_clo(c_hi, 0, 0))
    for v in ("amc", "amc_la", "credit", "credit_la", "paced_la"):
        r = res8.get((sl, v))
        row.update({f"{v}_lo_job": r["lo_job"] if r else "", f"{v}_lo_wait": r["lo_wait_max"] if r else "",
                    f"{v}_job": r["job_max"] if r else "", f"{v}_free": r["lo_free"] if r else ""})
    row["violations"] = sum(1 for v in ("amc", "amc_la", "credit", "credit_la", "paced_la")
                            if row[f"{v}_job"] != "" and row[f"{v}_job"] > c_hi)
    rows8.append(row)
    print(f"  slack {sl:4}%  LO grants in jobs: AMC {row['amc_lo_job']:5} +LA {row['amc_la_lo_job']:5} | credit {row['credit_lo_job']:5}"
          f" +LA {row['credit_la_lo_job']:5} | paced+LA {row['paced_la_lo_job']!s:>5} | LO max wait credit {row['credit_lo_wait']}"
          f" +LA {row['credit_la_lo_wait']} paced+LA {row['paced_la_lo_wait']} | violations {row['violations']}")
write("lookahead.csv", rows8)
rowsL = []
for lat in (2, 4, 8):
    a, la, rr = res8[("L", lat, "alone")], res8[("L", lat, "la")], res8[("L", lat, "rr")]
    rowsL.append(dict(lat=lat, c0=a["job_max"], la_job=la["job_max"], la_lo_job=la["lo_job"],
                      quiet_pct=la["quiet_pct"], rr_lo_job=rr["lo_job"], rr_job=rr["job_max"],
                      violations=int(la["job_max"] != a["job_max"])))
    print(f"  LAT={lat}: C0 {a['job_max']}, lookahead only: HI {la['job_max']}, LO grants {la['lo_job']} (quiet {la['quiet_pct']}% of cycles); RR: HI {rr['job_max']}, LO {rr['lo_job']}")
write("lookahead_lat.csv", rowsL)

with open(os.path.join(OUT, "meta.csv"), "w") as f:
    f.write("C0,A,LAT,N_LO,CLO,budget,period\n")
    f.write(f"{C0},{A},{L},{N_LO},{CLO},{ATTACK['budget']},{ATTACK['period']}\n")
print("done")
