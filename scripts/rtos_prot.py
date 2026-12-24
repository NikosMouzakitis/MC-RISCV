"""rtos_prot.py -- the protections (AMC, credit, with and without lookahead) under FreeRTOS.

For every program of results/rtos_tacle.csv (TACLeBench as the periodic HI
task under FreeRTOS on the single-cycle core, LO traffic on), the same
variants as the bare-metal interrupt runs (scripts/tacle_run.py irq):
  amc        the AMC C_LO switch
  amc_la     AMC + request lookahead (LA-ST+irq)
  credit     the interference credit X = C_HI - C0*
  credit_la  credit + lookahead
Demand (as in the bare-metal runs): C_HI = 1.05 C0. A job stretched from C0 to C_HI
meets at most n = ceil(C_HI/P) - floor(C0/P) more ticks of period P, each
at most C_isr cycles with m shared accesses, so the protections use
C0* = C0 + n C_isr and A* = A + n m. C_isr and m are measured in the job
in isolation (tb isr_cyc_max / isr_acc_max, every handler run of the job),
A is the job's own shared accesses (tb job_acc_in). C_isr and m: the
maximum over every program (the same kernel code), so that a job shorter
than a tick still gets the handler's cost. Infeasible: C0* > C_HI.
Checks: every run ok, unsound 0, and a feasible program meets C_HI.
Output: results/rtos_prot[_K].csv (RTOS_KSHARED=1: kernel data shared);
RTOS_IBEX=1: Ibex as the HI core (results/ibex_rtos_prot[_K].csv; the tb
measures its handler from the interrupt decision to the interrupted task's
next instruction in ID after mret)
usage: python3 scripts/rtos_prot.py [name ...]
"""
import csv, math, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
import keep

IBEX = os.environ.get("RTOS_IBEX") == "1"     # Ibex as the HI core (vectored builds _rtosv[K])
TAG = "ibex_" if IBEX else ""
SIM = os.environ.get("RTOS_SIM", "build/vl_ibex/lat4/tb" if IBEX else "build/vl/lat4/tb")
LAT, N_LO, SLACK, TICK = 4, 3, 5, 10000
KSH = os.environ.get("RTOS_KSHARED") == "1"
SFX = ("_rtosv" if IBEX else "_rtos") + ("K" if KSH else "")
MAXCYC = 3_000_000_000
ONLY = set(sys.argv[1:])
KNOWN_UB = {"fft", "cjpeg_transupp"}

OUT = os.environ.get("RTOS_OUT", "results")
src = os.environ.get("RTOS_SRC") or f"{OUT}/{TAG}rtos_tacle{'_K' if KSH else ''}.csv"
rows_in = [r for r in csv.DictReader(open(src)) if r["ok"] == "1" and (not ONLY or r["name"] in ONLY)]

def run(h, **kw):
    args = [f"+HEX=sw/freertos/hex/{h}.hex", f"+MAXCYC={MAXCYC}"] + [f"+{k.upper()}={v}" for k, v in kw.items()]
    out = keep.run([SIM] + args)
    m = re.search(r"^RESULT (.*)$", out, re.M)
    r = {k: int(v) for k, v in (f.split("=") for f in m.group(1).split()) if k != "crc"} if m else {}
    r["ok"] = int(bool(m) and r.get("halted") == 1 and r.get("jobs") == 2 and "LATE RELEASE" not in out
                  and (r.get("exit") == 0 or (r.get("exit") == 3 and h.split("_rtos")[0] in KNOWN_UB)))
    return r

# the AMC / credit configuration, as scripts/tacle_run.py
def interference(R, A, L, n, B, P):
    return A * n * L if P == 0 else min(A * n * L, (math.ceil(R / P) + 1) * n * B * L)

def amc_clo(c0, A, c_hi):
    b_none = c0 + A * N_LO * LAT
    lo, hi, best = 0, c_hi, None
    while lo <= hi:
        mid = (lo + hi) // 2
        if min(b_none, mid + c0 + LAT, c0 + LAT + interference(mid, A, LAT, N_LO, 0, 0)) <= c_hi:
            best, lo = mid, mid + 1
        else:
            hi = mid - 1
    return best

def amc_cfg(c0, A, c_hi):
    clo = amc_clo(c0, A, c_hi)
    return dict(clo=clo, bmcfg=3) if clo is not None else dict(mode=1)

def alone(row):
    return run(row["name"] + SFX, lo=0, lapred=0)

def one(row):
    n = row["name"]; h = n + SFX
    st = f"build/freertos/{h}_w{LAT}.st"
    a0 = A0[n]
    c0, A = a0["job_max"], a0["job_acc_in"]
    cisr, m = CISR, M_ISR
    c_hi = int(c0 * (1 + SLACK / 100))
    nx = math.ceil(c_hi / TICK) - c0 // TICK
    c0s, As = c0 + nx * cisr, A + nx * m
    X = max(0, c_hi - c0s)
    amc = amc_cfg(c0s, As, c_hi)
    base = dict(policy=2, budget=0, period=0)
    v = dict(amc=dict(base, **amc), amc_la=dict(base, **dict(amc, bmcfg=amc.get("bmcfg", 0) | 8), lapred=3, stab=st),
             credit=dict(base, bmcfg=4, credit=X), credit_la=dict(base, bmcfg=12, credit=X, lapred=3, stab=st))
    res = {k: run(h, **kw) for k, kw in v.items()}
    infeasible = int(c0s > c_hi)
    bad = int(not a0["ok"]) + sum(int(not r["ok"] or r.get("unsound", 0) > 0 or (not infeasible and r["job_max"] > c_hi))
                                  for r in res.values())
    out = dict(name=n, c0=c0, A=A, c_isr=cisr, isr_acc=m, c_hi=c_hi, extra_ticks=nx, c0_star=c0s, infeasible=infeasible,
               la_lo=row["la_lo"])
    for k, r in res.items():
        out[f"{k}_job"], out[f"{k}_lo"] = r.get("job_max", -1), r.get("lo_job", -1)
    out["unsound"] = sum(r.get("unsound", 0) for r in res.values())
    out["violations"] = bad
    print(f"{n:16s} C0 {c0} C_isr {cisr} m {m} {'INFEASIBLE ' if infeasible else ''}| LO: LA {row['la_lo']} "
          f"AMC {out['amc_lo']} +LA {out['amc_la_lo']} credit {out['credit_lo']} +LA {out['credit_la_lo']} | violations {bad}",
          flush=True)
    return out

with ThreadPoolExecutor(max_workers=int(os.environ.get("RTOS_JOBS", max(1, (os.cpu_count() or 4) - 2)))) as pool:
    A0 = dict(zip([r["name"] for r in rows_in], pool.map(alone, rows_in)))
    # the handler is the same kernel code in every program: its cost is the
    # maximum over every handler run inside every job of every program
    CISR = max(a.get("isr_cyc_max", 0) for a in A0.values())
    M_ISR = max(a.get("isr_acc_max", 0) for a in A0.values())
    print(f"tick handler: C_isr {CISR} cycles, {M_ISR} shared accesses (max over {len(A0)} programs)", flush=True)
    rows = list(pool.map(one, rows_in))
out = f"{OUT}/{TAG}rtos_prot{'_K' if KSH else ''}{'_partial' if ONLY else ''}.csv"
with open(out, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
print(f"{len(rows)} programs, infeasible {sum(r['infeasible'] for r in rows)}, "
      f"violations {sum(r['violations'] for r in rows)}, unsound {sum(r['unsound'] for r in rows)} -> {out}")
