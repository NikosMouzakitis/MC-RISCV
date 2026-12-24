#!/usr/bin/env python3
"""tacle_run.py -- run TACLeBench programs as the HI task on the RTL (Verilator).

usage: python3 scripts/tacle_run.py <phase> [name ...]
  alone : each program alone (no LO traffic): correctness, C0, accesses,
          lookahead quiet % vs oracle quiet %          -> results/tacle_alone.csv
  mech  : for the programs that pass: RR, lookahead only, and at slack 5%
          AMC / AMC+LA / credit / credit+LA            -> results/tacle_mech.csv
          (LA = straight-line predictor, LA2 = lookahead2: +LAPRED=1)
  st    : side-table lookahead (LA-ST, +LAPRED=2): builds the tables with
          scripts/side_table.py, adds quiet3_pct to tacle_alone.csv and the
          la3 / amc_la3 / credit_la3 columns to tacle_mech.csv (the other
          columns are kept)
  irq   : interrupts ON: the <name>_tick builds (TACLE_TICK, RTOS-like timer
          tick, see wrap.c), simulator build/vl_irq/lat<L>/tb. Alone: quiet %
          of LA1, LA2, LA-ST and LA-ST with the interrupt extension
          (+LAPRED=3, table with --handler tacle_tick); then, at slack 5%,
          LA-ST-irq only (HI == C0 checked), AMC, AMC+LA-ST-irq, credit,
          credit+LA-ST-irq                                -> results/tacle_irq.csv
          Interrupts in the analysis: the tick is in phase with each job
          (as a task released by the tick). Whatever the phase, a window of
          length R holds at most ceil(R/P) and at least floor(R/P) ticks, so
          a job stretched up to C_hi sees at most
          n_x = ceil(C_hi/P) - floor(C0/P) more ticks than in C0, each at most
          C_isr = 1 + n + n_mem*L cycles (handler: n instructions, straight
          line, every load/store counted as shared), so every mechanism uses
          C0* = C0 + n_x*C_isr as the HI demand (X = C_hi - C0*; AMC C_LO
          from C0* and A* = A + n_x*n_mem).
          Release blocking: between jobs LO is not restricted, so an LO
          access granted just before BM_START may still hold the memory for
          up to L-1 cycles of the job (any non-preemptive memory; the bounds
          include it). The lookahead-only check is therefore
          C0 <= HI <= C0 + L - 1 (release_block = HI - C0). With interrupts
          a shift of up to L-1 cycles against the tick schedule may add one
          tick: HI <= C0 + L - 1 + C_isr * (ceil((C0+L-1)/P) - floor(C0/P)).
          Systems with C0* > C_hi (the slack cannot absorb the extra ticks)
          are infeasible for every mechanism: infeasible = 1, not counted.
          TACLE_VAR=<suffix> (default _tick) selects another interrupt build
          (scripts/irq_sweep.sh); the output is results/tacle_irq<suffix>.csv
          for suffixes other than _tick.
          TACLE_IRQ_FAST=1 skips LA1/LA2/LA-ST without the interrupt
          extension (with MIE = 1 the hardware gates them to 0 by construction);
          their columns are then empty.

Simulator: build/vl/lat<L>/tb (make vsim LAT=<L>); LAT=4 unless TACLE_LAT is set.
"""
import csv, math, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

PHASE = sys.argv[1]
ONLY = sys.argv[2:]
LAT = int(os.environ.get("TACLE_LAT", "4"))
SIM = os.environ.get("TACLE_SIM", f"build/vl/lat{LAT}/tb")
TAG = os.environ.get("TACLE_TAG", "")      # e.g. "ibex_" -> results/ibex_tacle_*.csv
N_LO = 3
MAXCYC = int(os.environ.get("TACLE_MAXCYC", 2_000_000_000))   # tb counts the run in 64 bits
# anagram never resets its heap pointer (anagram_freeHeapPos) and its malloc
# has no bound: TACLeBench runs a program once, our harness runs it three times
# (self-check + 2 jobs), so from the second run on it writes and reads past its
# 18000-byte heap, into whatever follows in .bss. wrap.c therefore keeps the
# interrupt handler's data in .data (before .bss); with the handler's data
# right after the heap, the job's work depended on them (checked: the same
# deviation with no lookahead grant at all, none with the data moved).
KNOWN_UB_IRQ = {}
KNOWN_UB = {"fft": "float -> unsigned long of a negative value", "cjpeg_transupp": "result differs on RV32"}

def run(name, hexname=None, **kw):
    args = [f"+HEX=sw/tacle/hex/{hexname or name}.hex", f"+MAXCYC={MAXCYC}"] + [f"+{k.upper()}={v}" for k, v in kw.items()]
    out = subprocess.run([SIM] + args, capture_output=True, text=True).stdout
    m = re.search(r"^RESULT (.*)$", out, re.M)
    r = {k: int(v) for k, v in (f.split("=") for f in m.group(1).split()) if k != "crc"} if m else {}
    sc = re.search(r"self-check (\d+)", out)
    r["selfcheck"] = int(sc.group(1)) if sc else -1
    # programs whose self-check depends on the platform (undefined behaviour in
    # C, see README); the core was verified against scripts/iss.py for them
    ub_ok = name in KNOWN_UB and bool(m) and r.get("halted") == 1
    r["ok"] = int(bool(m) and r.get("halted") == 1 and ("check ok" in out or ub_ok))
    return r

# susan: its local arrays overflow the ~80 KB stack left in the 128 KB local RAM
EXCLUDE = {"susan": "stack overflow (large local arrays)",
           "ammunition": "too long to simulate (678 M cycles per job, 3 runs > MAXCYC)"}
names = [r["name"] for r in csv.DictReader(open("build/tacle/build.csv")) if r["built"] == "1" and r["name"] not in EXCLUDE]
groups = {r["name"]: r["group"] for r in csv.DictReader(open("build/tacle/build.csv"))}
if ONLY:
    names = [n for n in names if n in ONLY]

def interference(R, A, L, n, B, P):
    if P == 0:
        return A * n * L
    return min(A * n * L, (math.ceil(R / P) + 1) * n * B * L)

def amc_clo(c0, A, c_hi):
    """largest C_LO whose bound (no LO regulation) still meets c_hi"""
    b_none = c0 + A * N_LO * LAT
    lo, hi, best = 0, c_hi, None
    while lo <= hi:                       # the bound is monotone in C_LO
        mid = (lo + hi) // 2
        if min(b_none, mid + c0 + LAT, c0 + LAT + interference(mid, A, LAT, N_LO, 0, 0)) <= c_hi:
            best, lo = mid, mid + 1
        else:
            hi = mid - 1
    return best

def stab(name, handler=None):
    """side table for the program, W = LAT"""
    out = f"build/tacle/{name}_w{LAT}.st"
    subprocess.run([sys.executable, "scripts/side_table.py", f"build/tacle/{name}.elf",
                    f"sw/tacle/hex/{name}.hex", out, str(LAT)] + (["--handler", handler] if handler else []),
                   check=True, capture_output=True)
    return out

def amc_cfg(c0, A, c_hi):
    clo = amc_clo(c0, A, c_hi)
    return dict(clo=clo, bmcfg=3) if clo is not None else dict(mode=1)

os.makedirs("results", exist_ok=True)
def table(f):
    """a run of only some programs must not replace the table of all of them"""
    return f.replace(".csv", "_partial.csv") if ONLY else f
if PHASE == "st":
    fa = f"results/{TAG}tacle_alone{'' if LAT == 4 else f'_lat{LAT}'}.csv"
    alone = list(csv.DictReader(open(fa)))
    mech = list(csv.DictReader(open(f"results/{TAG}tacle_mech.csv"))) if LAT == 4 else []
    names = [r["name"] for r in alone if not ONLY or r["name"] in ONLY]
    SLACK = 5
    base = dict(policy=2, budget=0, period=0)
    with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
        tabs = dict(zip(names, pool.map(stab, names)))
        jobs = {}
        for r in alone:
            n = r["name"]
            if n not in tabs:
                continue
            jobs[(n, "alone")] = pool.submit(run, n, lo=0, lapred=2, stab=tabs[n])
        for r in mech:
            n = r["name"]
            if n not in tabs:
                continue
            a = next(x for x in alone if x["name"] == n)
            c0, A = int(a["c0"]), int(a["acc"])
            c_hi = int(c0 * (1 + SLACK / 100)); X = c_hi - c0
            amc = amc_cfg(c0, A, c_hi)
            st = dict(lapred=2, stab=tabs[n])
            jobs[(n, "la3")] = pool.submit(run, n, **base, bmcfg=12, credit=0, **st)
            jobs[(n, "amc_la3")] = pool.submit(run, n, **base, **dict(amc, bmcfg=amc.get("bmcfg", 0) | 8), **st)
            jobs[(n, "credit_la3")] = pool.submit(run, n, **base, bmcfg=12, credit=X, **st)
        res = {k: f.result() for k, f in jobs.items()}
    for r in alone:
        if (r["name"], "alone") in res:
            q = res[(r["name"], "alone")]
            r["quiet3_pct"] = q.get("quiet_pct", 0) if q["ok"] and q.get("job_max") == int(r["c0"]) and not q.get("unsound", 0) else -1
        r.setdefault("quiet3_pct", r.get("quiet3_pct", ""))
        print(f"{r['name']:16s} LA1 {r['quiet_pct']:>3s}%  LA2 {r['quiet2_pct']:>3s}%  LA-ST {r['quiet3_pct']:>3}%  oracle {r['oracle_pct']:>3s}%")
    fa = table(fa)
    with open(fa, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=alone[0].keys()); w.writeheader(); w.writerows(alone)
    bad_total = 0
    for row in mech:
        n = row["name"]
        if (n, "la3") not in res:
            continue
        c0, c_hi = int(row["c0"]), int(row["c_hi"])
        bad = 0; row["st_unsound"] = 0
        for v in ("la3", "amc_la3", "credit_la3"):
            r = res[(n, v)]
            row[f"{v}_job"] = r.get("job_max", -1)
            row[f"{v}_lo"] = r.get("lo_job", -1)
            row["st_unsound"] = int(row["st_unsound"]) + r.get("unsound", 0)
            if not r["ok"] or r.get("unsound", 0) or (v == "la3" and r["job_max"] != c0) or (v != "la3" and r["job_max"] > c_hi):
                bad += 1
        row["st_violations"] = bad
        bad_total += bad
        print(f"{n:16s} LA only LO: LA2 {row['la2_lo']:>8s} LA-ST {row['la3_lo']:8d} | AMC+LA2 {row['amc_la2_lo']:>8s}"
              f" +LA-ST {row['amc_la3_lo']:8d} | credit+LA2 {row['credit_la2_lo']:>8s} +LA-ST {row['credit_la3_lo']:8d} | violations {bad}")
    if mech:
        with open(table(f"results/{TAG}tacle_mech.csv"), "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=mech[0].keys()); w.writeheader(); w.writerows(mech)
    print(f"wrote {fa}" + (f" and results/{TAG}tacle_mech.csv ({bad_total} violations)" if mech else ""))

elif PHASE == "irq":
    IBEX = "vl_ibex" in SIM                 # Ibex: vectored builds and its handler cost
    VAR = os.environ.get("TACLE_VAR", "_tickv" if IBEX else "_tick")
    if "TACLE_SIM" not in os.environ:
        SIM = f"build/vl_irq/lat{LAT}/tb"
    built = {r["name"] for r in csv.DictReader(open(f"build/tacle/build{VAR}.csv")) if r["built"] == "1"}
    names = [n for n in names if n in built]
    SLACK = 5
    TICK = int(os.environ.get("TACLE_TICK", "10000"))
    base = dict(policy=2, budget=0, period=0)

    def isr_cost(n):
        """handler length and load/store count, from the listing (straight line to mret)"""
        lst = open(f"build/tacle/{n}{VAR}.lst").read()
        body = lst.split("<tacle_tick>:\n", 1)[1].split("\n\n", 1)[0].splitlines()
        ins = [l.split("\t")[2].split()[0] for l in body if l.count("\t") >= 2]
        assert ins[-1] == "mret" and not any(i[0] in "bj" for i in ins), f"{n}: handler not straight line"
        nmem = sum(i in ("lw", "lh", "lhu", "lb", "lbu", "sw", "sh", "sb") for i in ins)
        if IBEX:
            # Ibex (doc/03_reference/pipeline_details, 1-cycle instruction
            # memory): entry 3 (flush + fetch of the vector slot), slot jump 3,
            # load/store L + 2 (grant after up to L cycles, response the next),
            # mret 3, any other instruction 1
            return 3 + 3 + (len(ins) - nmem - 1) + nmem * (LAT + 2) + 3, nmem
        return 1 + len(ins) + nmem * LAT, nmem

    def demand(n, c0, A):
        c_hi = int(c0 * (1 + SLACK / 100))
        cisr, nmem = isr_cost(n)
        nx = math.ceil(c_hi / TICK) - c0 // TICK
        return c_hi, c0 + nx * cisr, A + nx * nmem, nx, cisr

    with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
        HSYM = "tacle_vec_mti" if VAR.startswith(("_tickv", "_tv")) else "tacle_tick"   # vectored builds: the slot
        tabs = dict(zip(names, pool.map(lambda n: stab(n + VAR, HSYM), names)))
        PREDS = (0, 3) if os.environ.get("TACLE_IRQ_FAST") else (0, 1, 2, 3)
        al = {(n, p): pool.submit(run, n, n + VAR, lo=0, lapred=p, stab=tabs[n])
              for n in names for p in PREDS}
        al = {k: f.result() for k, f in al.items()}
        jobs = {}
        for n in names:
            r0 = al[(n, 0)]
            if not r0["ok"]:
                continue
            c0, A = r0["job_max"], r0["job_acc"]
            c_hi, c0s, As, _, _ = demand(n, c0, A)
            X = max(0, c_hi - c0s)
            amc = amc_cfg(c0s, As, c_hi)
            st = dict(lapred=3, stab=tabs[n])
            jobs[(n, "la")] = pool.submit(run, n, n + VAR, **base, bmcfg=12, credit=0, **st)
            jobs[(n, "amc")] = pool.submit(run, n, n + VAR, **base, **amc)
            jobs[(n, "amc_la")] = pool.submit(run, n, n + VAR, **base, **dict(amc, bmcfg=amc.get("bmcfg", 0) | 8), **st)
            jobs[(n, "credit")] = pool.submit(run, n, n + VAR, **base, bmcfg=4, credit=X)
            jobs[(n, "credit_la")] = pool.submit(run, n, n + VAR, **base, bmcfg=12, credit=X, **st)
        res = {k: f.result() for k, f in jobs.items()}
    rows = []
    for n in names:
        r0 = al[(n, 0)]
        row = dict(group=groups[n], name=n, ok=r0["ok"], c0=r0.get("job_max", 0), irqs=r0.get("irqs", 0),
                   quiet1_pct=al[(n, 0)].get("quiet_pct", 0),
                   quiet2_pct=al[(n, 1)].get("quiet_pct", 0) if (n, 1) in al else "",
                   quiet3_pct=al[(n, 2)].get("quiet_pct", 0) if (n, 2) in al else "",
                   quiet4_pct=al[(n, 3)].get("quiet_pct", 0),
                   oracle_pct=r0.get("oracle_pct", 0))
        bad = sum(1 for p in (1, 2, 3) if (n, p) in al and al[(n, p)].get("job_max") != row["c0"])  # alone: predictor never changes HI
        row["unsound"] = sum(al[k].get("unsound", 0) for k in al if k[0] == n)
        bad += sum(1 for k in al if k[0] == n and al[k].get("unsound", 0))           # hi_quiet claimed, HI requested
        row["alone_pred_mismatch"] = bad
        if r0["ok"]:
            c0 = row["c0"]
            c_hi, c0s, _, nx, cisr = demand(n, c0, r0["job_acc"])
            row.update(c_hi=c_hi, c0_star=c0s, extra_ticks=nx, c_isr=cisr)
            row["isr_pct_ub"] = round(100 * row["irqs"] * cisr / max(1, r0.get("cycles", 1)), 2)  # time in handlers, upper bound
            for v in ("la", "amc", "amc_la", "credit", "credit_la"):
                r = res[(n, v)]
                row[f"{v}_job"] = r.get("job_max", -1)
                row[f"{v}_lo"] = r.get("lo_job", -1)
                row["unsound"] += r.get("unsound", 0)
                bad += int(r.get("unsound", 0) > 0)
                la_ub = c0 + LAT - 1 + cisr * (math.ceil((c0 + LAT - 1) / TICK) - c0 // TICK)
                if not r["ok"] or (v == "la" and not r["job_max"] <= la_ub) or \
                        (v != "la" and r["job_max"] > c_hi and c0s <= c_hi):
                    bad += 1
            row["infeasible"] = int(c0s > c_hi)
            row["release_block"] = res[(n, "la")].get("job_max", c0) - c0
        if n in KNOWN_UB_IRQ:
            row["violations_ub"], bad = bad, 0
        row["violations"] = bad
        rows.append(row)
        print(f"{n:16s} {'ok ' if r0['ok'] else 'BAD'} irqs {row['irqs']:6d}  quiet LA1 {row['quiet1_pct']:3d}% LA2 {row['quiet2_pct']!s:>3}%"
              f" LA-ST {row['quiet3_pct']!s:>3}% LA-ST-irq {row['quiet4_pct']:3d}% oracle {row['oracle_pct']:3d}%"
              + (f" | LO: LA {row['la_lo']:8d} AMC {row['amc_lo']:8d} +LA {row['amc_la_lo']:8d} credit {row['credit_lo']:8d} +LA {row['credit_la_lo']:8d}" if r0["ok"] else "")
              + f" | violations {bad}")
    keys = list(dict.fromkeys(k for r in rows for k in r))
    out = f"results/{TAG}tacle_irq{'' if VAR in ('_tick', '_tickv') else VAR}{'' if LAT == 4 else f'_lat{LAT}'}.csv"
    out = table(out)
    with open(out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=keys); w.writeheader(); w.writerows(rows)
    print(f"{sum(r['ok'] for r in rows)} of {len(rows)} pass; wrote {out} "
          f"({sum(r['violations'] for r in rows)} violations)")

elif PHASE == "alone":
    with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
        res = dict(zip(names, pool.map(lambda n: run(n, lo=0), names)))
        res2 = dict(zip(names, pool.map(lambda n: run(n, lo=0, lapred=1), names)))
    rows = []
    for n in names:
        r = res[n]
        rows.append(dict(group=groups[n], name=n, ok=r["ok"], selfcheck=r["selfcheck"],
                         c0=r.get("job_max", 0), acc=r.get("job_acc", 0),
                         acc_per_kcyc=round(1000 * r.get("job_acc", 0) / max(1, r.get("job_max", 1)), 1),
                         quiet_pct=r.get("quiet_pct", 0), quiet2_pct=res2[n].get("quiet_pct", 0),
                         oracle_pct=r.get("oracle_pct", 0),
                         unsound=r.get("unsound", 0) + res2[n].get("unsound", 0)))
        print(f"{groups[n]:10s} {n:16s} {'ok ' if r['ok'] else 'BAD'} self-check {r['selfcheck']:3d}  C0 {rows[-1]['c0']:10d}"
              f"  acc {rows[-1]['acc']:8d}  quiet {rows[-1]['quiet_pct']:3d}%  LA2 {rows[-1]['quiet2_pct']:3d}%  oracle {rows[-1]['oracle_pct']:3d}%")
    out = f"results/{TAG}tacle_alone{'' if LAT == 4 else f'_lat{LAT}'}.csv"
    out = table(out)
    with open(out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
    print(f"{sum(r['ok'] for r in rows)} of {len(rows)} pass; wrote {out}")

elif PHASE == "mech":
    LS = "" if LAT == 4 else f"_lat{LAT}"
    alone = {r["name"]: r for r in csv.DictReader(open(f"results/{TAG}tacle_alone{LS}.csv")) if r["ok"] == "1"}
    names = [n for n in names if n in alone]
    SLACK = 5
    VARS = ("rr", "la", "la2", "amc", "amc_la", "amc_la2", "credit", "credit_la", "credit_la2")
    jobs = {}
    with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
        for n in names:
            c0, A = int(alone[n]["c0"]), int(alone[n]["acc"])
            c_hi = int(c0 * (1 + SLACK / 100)); X = c_hi - c0
            clo = amc_clo(c0, A, c_hi)
            amc = dict(clo=clo, bmcfg=3) if clo is not None else dict(mode=1)
            base = dict(policy=2, budget=0, period=0)
            jobs[(n, "rr")] = pool.submit(run, n, policy=0)
            jobs[(n, "la")] = pool.submit(run, n, **base, bmcfg=12, credit=0)
            jobs[(n, "amc")] = pool.submit(run, n, **base, **amc)
            jobs[(n, "amc_la")] = pool.submit(run, n, **base, **dict(amc, bmcfg=amc.get("bmcfg", 0) | 8))
            jobs[(n, "credit")] = pool.submit(run, n, **base, bmcfg=4, credit=X)
            jobs[(n, "credit_la")] = pool.submit(run, n, **base, bmcfg=12, credit=X)
            jobs[(n, "la2")] = pool.submit(run, n, **base, bmcfg=12, credit=0, lapred=1)
            jobs[(n, "amc_la2")] = pool.submit(run, n, **base, **dict(amc, bmcfg=amc.get("bmcfg", 0) | 8), lapred=1)
            jobs[(n, "credit_la2")] = pool.submit(run, n, **base, bmcfg=12, credit=X, lapred=1)
        res = {k: f.result() for k, f in jobs.items()}
    rows = []
    for n in names:
        c0 = int(alone[n]["c0"]); c_hi = int(c0 * (1 + SLACK / 100))
        row = dict(group=groups[n], name=n, c0=c0, c_hi=c_hi, quiet_pct=alone[n]["quiet_pct"],
                   oracle_pct=alone[n]["oracle_pct"])
        bad = 0
        for v in VARS:
            r = res[(n, v)]
            row[f"{v}_job"] = r.get("job_max", -1)
            row[f"{v}_lo"] = r.get("lo_job", -1)
            row["unsound"] = row.get("unsound", 0) + r.get("unsound", 0)
            if not r["ok"] or r.get("unsound", 0):          # hi_quiet claimed, HI requested
                bad += 1
            elif v in ("la", "la2") and r["job_max"] != c0:
                bad += 1                                  # lookahead must not delay HI
            elif v not in ("rr", "la", "la2") and r["job_max"] > c_hi:
                bad += 1
        row["violations"] = bad
        rows.append(row)
        print(f"{n:16s} RR +{100 * (row['rr_job'] - c0) / c0:5.1f}% | LA only LO {row['la_lo']:8d} LA2 {row['la2_lo']:8d}"
              f" | 5% slack LO: AMC {row['amc_lo']:8d} +LA {row['amc_la_lo']:8d} +LA2 {row['amc_la2_lo']:8d}"
              f" | credit {row['credit_lo']:8d} +LA {row['credit_la_lo']:8d} +LA2 {row['credit_la2_lo']:8d} | violations {bad}")
    out = table(f"results/{TAG}tacle_mech{LS}.csv")
    with open(out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
    print(f"wrote {out} ({len(rows)} programs, {sum(r['violations'] for r in rows)} violations)")
