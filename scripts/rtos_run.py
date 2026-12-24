"""rtos_run.py -- TACLeBench programs as the periodic HI task under FreeRTOS
on the single-cycle HI core. For every program of the bare-metal runs:

  build   sw/freertos/tacle_rtos.c + FreeRTOS (scripts/freertos_build.py);
          kernel data in local RAM (<name>_rtos) or, RTOS_KSHARED=1, in
          shared memory like every global (<name>_rtosK)
  table   scripts/side_table.py, W = L, handler = the port's trap handler
  alone   LO=0, LAPRED=0: C0 (the job time in isolation) and the oracle
          LO=0, LAPRED=3: LA-ST+irq quiet share; the job must take C0
  blk     LO traffic on, LO blocked inside the HI jobs: the reference
  la      LO traffic on, lookahead only (no other protection): each job must
          take exactly as long as in blk; LO accesses inside the HI jobs.
          (Against C0 a job may differ by a tick handler: LO traffic outside
          the jobs delays the tick entry, by the HI core's bus access in
          flight, so a tick can fall just inside or outside the job: column
          jitter = max job - C0.)
  rr      LO traffic on, round robin, no protection: the job's slowdown

OUTSIDE=1 (default): la is enforced outside the jobs too and is compared with the run alone:
every job and the whole run take the same cycles. OUTSIDE=0 is the first design, with blk as the reference.

Checks per program: self-check (or a known platform-dependent result),
both jobs released on their tick, la jobs == blk jobs and LAPRED=3 alone jobs ==
LAPRED=0 alone jobs, job by job (a job released at a different tick phase is
counted in phase_jobs instead), the HI core never waits for an LO access in a la
job beyond the release blocking L-1 (la_stall_max), unsound == 0 in every run.
Output: results/rtos_tacle[_K].csv, with the bare-metal light-tick results
(results/tacle_irq.csv) next to them. RTOS_IBEX=1: the same on Ibex "small"
(vectored mtvec, the timer slot as the handler entry, MTIE only), output
results/ibex_rtos_tacle[_K].csv next to results/ibex_tacle_irq.csv.
usage: python3 scripts/rtos_run.py [name ...]
"""
import csv, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
import keep

LAT = 4
KSH = os.environ.get("RTOS_KSHARED") == "1"
IBEX = os.environ.get("RTOS_IBEX") == "1"      # Ibex "small": vectored builds (<name>_rtosv[K])
SIM = f"build/vl_ibex/lat{LAT}/tb" if IBEX else f"build/vl/lat{LAT}/tb"
OUTSIDE = os.environ.get("OUTSIDE", "1") == "1"  # lookahead enforced outside the jobs too
SFX = "_rtos" + ("v" if IBEX else "") + ("K" if KSH else "")
TAG = "ibex_" if IBEX else ""
MAXCYC = 3_000_000_000
ONLY = set(sys.argv[1:])
EXCLUDE = {"susan", "ammunition"}                       # as in tacle_run.py
KNOWN_UB = {"fft", "cjpeg_transupp"}
HANDLER = "rtos_vec_mti" if IBEX else "freertos_risc_v_trap_handler"   # Ibex: the timer slot
B = "build/freertos"

names = [r["name"] for r in csv.DictReader(open("build/tacle/build.csv"))
         if r["built"] == "1" and r["name"] not in EXCLUDE and (not ONLY or r["name"] in ONLY)]
bare = {r["name"]: r for r in csv.DictReader(open(f"results/{TAG}tacle_irq.csv"))}

def run(hexname, **kw):
    args = [f"+HEX=sw/freertos/hex/{hexname}.hex", f"+MAXCYC={MAXCYC}"] + [f"+{k.upper()}={v}" for k, v in kw.items()]
    out = keep.run([SIM] + args)
    m = re.search(r"^RESULT (.*)$", out, re.M)
    r = {k: int(v) for k, v in (f.split("=") for f in m.group(1).split()) if k != "crc"} if m else {}
    sc = re.search(r"self-check (\d+)", out)
    r["selfcheck"] = int(sc.group(1)) if sc else -1
    r["late"] = int("LATE RELEASE" in out)
    r["jl"] = [(int(c), int(ph)) for c, ph in re.findall(r"job \d+: (\d+) cycles, phase (\d+)", out)]
    r["ok"] = int(bool(m) and r.get("halted") == 1 and r.get("jobs") == 2 and not r["late"]
                  and (r.get("exit") == 0 or (r.get("exit") == 3 and hexname.split("_rtos")[0] in KNOWN_UB)))
    return r

def prep(n):
    h = n + SFX
    subprocess.run([sys.executable, "scripts/freertos_build.py", "--bench", n, "-q"] + ((["--kernel-shared"] if KSH else []) + (["--ibex"] if IBEX else [])),
                   check=True, capture_output=True)
    st = f"{B}/{h}_w{LAT}.st"
    subprocess.run([sys.executable, "scripts/side_table.py", f"{B}/{h}.elf", f"sw/freertos/hex/{h}.hex", st, str(LAT),
                    "--handler", HANDLER], check=True, capture_output=True)
    return h, st

def one(n):
    h, st = prep(n)
    a0 = run(h, lo=0, lapred=0)
    a3 = run(h, lo=0, lapred=3, stab=st)
    # reference: the same LO traffic, LO fully blocked inside the jobs (never
    # quiet). Outside the jobs both runs are identical, so the release phase
    # (the tick entry waits for the bus access in flight) is the same too
    blk = run(h, policy=2, budget=0, period=0, bmcfg=12, credit=0, lapred=0)
    la = run(h, policy=2, budget=0, period=0, bmcfg=12, credit=0, lapred=3, stab=st, **(dict(laout=1) if OUTSIDE else {}))
    rr = run(h, policy=0)
    c0 = a0.get("job_max", 0)
    ok = int(a0["ok"] and a3["ok"] and blk["ok"] and la["ok"] and rr["ok"])
    # violations, job by job (alone: LAPRED=3 vs LAPRED=0; with LO traffic: la
    # vs the blocked reference). Job 0 has the same history in both runs. A
    # later job can be released at a different tick phase: the LO traffic
    # before it differs, and the tick waits for the bus access in flight (on
    # Ibex a load of the LO task can wait for the round robin, about 3L
    # cycles). That release jitter comes from the RTOS and the traffic outside
    # the job, not from the lookahead, and on Ibex it changes the job time a
    # little (the interrupt entry cost depends on the interrupted instruction).
    # So: a job released at the same phase must take the same time (jobs at a
    # different phase are counted in phase_jobs), and in every la job the HI
    # core must not wait for the bus longer than the release blocking L-1
    # (stall_max: cycles the HI core waited for an LO access in one job)
    def cmp(x, y):
        if len(x["jl"]) != len(y["jl"]):
            return 1, 0
        bad, nph = 0, 0
        for (cx, px), (cy, py) in zip(x["jl"], y["jl"]):
            if px == py:
                bad += int(cx != cy)
            else:
                nph += 1
        return bad, nph
    v1, p1 = cmp(a3, a0)
    v2, p2 = cmp(la, a3 if OUTSIDE else blk)
    viol = v1 + v2 + int(la.get("stall_max", 0) > LAT - 1)
    if OUTSIDE:   # nothing in the whole run, kernel and ticks included, may differ from the run without LO traffic
        viol += p2 + int(la.get("stall_max", 1) != 0) + int(la.get("cycles") != a3.get("cycles"))
    phase_jobs = p1 + p2
    uns = sum(r.get("unsound", 0) for r in (a0, a3, blk, la, rr))
    b = bare.get(n, {})
    row = dict(name=n, ok=ok, selfcheck=a0["selfcheck"], c0=c0, c0_jobmin=a0.get("job_min", 0), irqs=a0.get("irqs", 0),
               quiet_pct=a3.get("quiet_pct", 0), oracle_pct=a0.get("oracle_pct", 0),
               blk_job=blk.get("job_max", 0), la_job=la.get("job_max", 0), la_lo=la.get("lo_job", 0),
               rr_job=rr.get("job_max", 0), phase_jobs=phase_jobs, la_stall_max=la.get("stall_max", 0),
               rr_stall_max=rr.get("stall_max", 0), jitter=(la.get("job_max", 0) if OUTSIDE else max(blk.get("job_max", 0), la.get("job_max", 0))) - c0,
               violations=viol, unsound=uns,
               bare_c0=b.get("c0", ""), bare_quiet_pct=b.get("quiet4_pct", ""), bare_la_lo=b.get("la_lo", ""))
    print(f"{n:16s} ok={ok} c0={c0} quiet={row['quiet_pct']}% (bare {row['bare_quiet_pct']}) "
          f"blk/la={row['blk_job']}/{row['la_job']} phase_jobs={phase_jobs} stall={row['la_stall_max']}/{row['rr_stall_max']} jit={row['jitter']} la_lo={row['la_lo']} viol={viol} unsound={uns}", flush=True)
    return row

with ThreadPoolExecutor(max_workers=int(os.environ.get("RTOS_JOBS", max(1, (os.cpu_count() or 4) - 2)))) as pool:
    rows = list(pool.map(one, names))
OUT = os.environ.get("RTOS_OUT", "results")
os.makedirs(OUT, exist_ok=True)
out = f"{OUT}/{TAG}rtos_tacle{'_K' if KSH else ''}.csv"
if ONLY:
    out = out.replace(".csv", "_partial.csv")
with open(out, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
bad = [r["name"] for r in rows if not r["ok"] or r["violations"] or r["unsound"]]
print(f"{len(rows)} programs, ok {sum(r['ok'] for r in rows)}, violations {sum(r['violations'] for r in rows)}, "
      f"unsound {sum(r['unsound'] for r in rows)}; not clean: {bad}  -> {out}")
