#!/usr/bin/env python3
"""compare_run.py -- every protection on every TACLeBench program, side by side.

usage: python3 scripts/compare_run.py pol <sc|ibex> <L> [program ...]   -> results/pol_<core>_L<L>.csv
       python3 scripts/compare_run.py lo  <sc|ibex> <L> [program ...]   -> results/lo_<core>_L<L>.csv
env: JOBS (14), SLACKS ("5"; percent, also "2 5 10 20"), LO_PROGS
     COMPARE_B: folder for the tables and keep.jsonl (build/compare); a second run at the same time needs its own
     OUTSIDE=0: the first design, lookahead alone and AIP enforced only inside the jobs (1: always)
     CFGS="aipcr aipcr_la": only these configurations; SIMDIR=folder: simulators from there; SUFFIX: of the result file
     KEEP=1: every finished run is stored at once in build/compare/keep.jsonl and not repeated after an
     interruption, as long as the simulator, the programs, the table and the settings are the same

pol: masters 1-3 are traffic generators with back-to-back accesses. lo: master 1 is a
core running a TACLeBench program (scripts/lo_build.py) with its globals in the shared
memory, no traffic generators.
Configurations (one row each; slack 0 = does not depend on C_HI):
  alone     no LO traffic (its `quiet` is LA-ST's share of the job)
  rr, fp    round robin / HI first, no protection
  aip       access interval prediction, table of the last two gaps, margin L + 1 (rtl/aip.v)
  aip16     the same, or no HI request for 16 cycles
  la1, la   lookahead only (straight line / side table)
  aipcr, aipcr_la   only with CFGS: aip16 that admits only while credit is left, without / with LA-ST
  credit, credit_la, amc, amc_la   at C_HI = (1 + slack) C0, without / with LA-ST
Checked in every run: the program's own check; job minus its waiting cycles = alone;
la*: job = C0 and no broken promise and the whole run, from
reset to the end, as long as alone (OUTSIDE=0: a longer job
only if scripts/release_check.py shows that all of it is the LO access in flight at the start); credit*, amc*: job <= C_HI; fp, aip*: waiting
<= A (L - 1); rr: <= 3 A L (lo: A L).
"""
import csv, functools, hashlib, json, os, re, subprocess, sys, threading
from concurrent.futures import ThreadPoolExecutor, as_completed
import release_check

PH, CORE, L = sys.argv[1], sys.argv[2], int(sys.argv[3]); ONLY = sys.argv[4:]
os.environ["TACLE_LAT"] = str(L)
SD = os.environ.get("SIMDIR", "")                   # simulators of another build folder (make B=<folder> ...), for all runs
NEW = os.environ.get("CFGS", "").split()            # only these configurations
NLO = 3 if PH == "pol" else 1
OUT = os.environ.get("OUTSIDE", "1") == "1"         # lookahead alone and AIP are enforced outside the jobs too
OUTC = ("la", "la1", "aip", "aip16") if OUT else ()
SIM = f"build/vl_l{'c' if PH == 'lo' else ''}{'i' if CORE == 'ibex' else ''}/lat{L}/tb"
if SD: SIM = SIM.replace("build/", SD + "/", 1)
SLACKS = [int(s) for s in os.environ.get("SLACKS", "5").split()]
LOP = os.environ.get("LO_PROGS", "adpcm_enc sha ndes fir2dim").split() if PH == "lo" else [""]
UB = ("fft", "cjpeg_transupp")                       # own check depends on the platform (tacle_run.py)
SKIP = ("susan", "ammunition")
B = os.environ.get("COMPARE_B", "build/compare"); os.makedirs(B, exist_ok=True); os.makedirs("results", exist_ok=True)
names = [r["name"] for r in csv.DictReader(open("build/tacle/build.csv")) if r["built"] == "1" and r["name"] not in SKIP and (not ONLY or r["name"] in ONLY)]
if (PH == "lo" or L != 4) and not ONLY:             # the main table (pol, L = 4) has all 54; the others leave out test3 and pm,
    big = {r["name"] for r in csv.DictReader(open("results/tacle_alone.csv")) if int(r["c0"]) > 10**8}    # 60 % of all cycles
    names = [n for n in names if n not in big]
groups = {r["name"]: r["group"] for r in csv.DictReader(open("build/tacle/build.csv"))}
LA = dict(policy=2, budget=0, period=0)
MASK = 14 if PH == "pol" else 2


def table(n):
    o = f"{B}/{n}_w{L}.st"
    subprocess.run([sys.executable, "scripts/side_table.py", f"build/tacle/{n}.elf", f"sw/tacle/hex/{n}.hex", f"{o}.{os.getpid()}", str(L)], check=True, capture_output=True)
    os.replace(f"{o}.{os.getpid()}", o)               # at once: another group may be reading the same table
    return o


KEEP, LOCK, DONE = f"{B}/keep.jsonl" if os.environ.get("KEEP") == "1" else None, threading.Lock(), {}
if KEEP and os.path.exists(KEEP):
    for l in open(KEEP, errors="replace"):
        try: DONE.update([json.loads(l)])
        except ValueError: pass                       # a line cut off by a power failure
    open(KEEP, "a").write("\n")


@functools.lru_cache(None)
def sha(f): return hashlib.sha1(open(f, "rb").read()).hexdigest()


def sim(n, prog, **kw):
    if not KEEP: return simulate(n, prog, **kw)
    fs = [SIM, f"sw/tacle/hex/{n}.hex", f"{B}/{n}_w{L}.st"] + ([f"sw/locore/hex/{prog}@20013000.hex"] if prog else [])
    key = json.dumps([n, prog, sorted(kw.items()), [sha(f) for f in fs]])
    if key in DONE: return DONE[key]
    r = simulate(n, prog, **kw)
    if r["ok"]:
        with LOCK, open(KEEP, "a") as f: f.write(json.dumps([key, r]) + "\n"); f.flush(); os.fsync(f.fileno())
    return r


def command(n, prog, **kw):
    a = [SIM, f"+HEX=sw/tacle/hex/{n}.hex", f"+STAB={B}/{n}_w{L}.st", "+MAXCYC=3000000000"] + [f"+{k.upper()}={v}" for k, v in kw.items()]
    if prog: a.append(f"+LOHEX=sw/locore/hex/{prog}@20013000.hex")
    return a


def simulate(n, prog, **kw):
    a = command(n, prog, **kw)
    o = subprocess.run(a, capture_output=True, text=True, errors="replace").stdout
    m = re.search(r"^RESULT (.*)$", o, re.M)
    r = {k: int(v) for k, v in (f.split("=") for f in m[1].split()) if k != "crc"} if m else {}
    r["ok"] = int(bool(m) and r["halted"] == 1 and ("check ok" in o or n in UB))
    c = re.search(r"^LOCORE (.*)$", o, re.M)
    r["lc"] = {k: int(v) for k, v in (f.split("=") for f in c[1].split())} if c else {}
    return r


def amc(c0, A, chi):                                  # largest C_LO that still meets C_HI (tacle_run.py amc_clo)
    best = None; lo, hi = 0, chi
    while lo <= hi:
        m = (lo + hi) // 2
        if min(c0 + A * NLO * L, m + c0 + L, c0 + L + A * NLO * L) <= chi: best, lo = m, m + 1
        else: hi = m - 1
    return dict(clo=best, bmcfg=3) if best is not None else dict(mode=1)


def outside(r):                                       # LO accesses per 1000 cycles while no job runs (bare metal: start-up, init, print)
    t = r["cycles"] - r["job_min"] - r["job_max"]
    return round(1000 * (r["lo_acc"] - r["lo_job"]) / t, 2) if r.get("ok") and r["jobs"] == 2 and t > 0 else ""


def cfgs(c0, A):
    c = {("rr", 0): dict(policy=0), ("fp", 0): dict(policy=1),
         ("aip16", 0): dict(**LA, bmcfg=12, credit=0, aip=2, aipm=L + 1, pred=16),
         ("la", 0): dict(**LA, bmcfg=12, credit=0, lapred=2)}
    if PH == "pol":
        c[("aip", 0)] = dict(**LA, bmcfg=12, credit=0, aip=2, aipm=L + 1)
        c[("la1", 0)] = dict(**LA, bmcfg=12, credit=0, lapred=0)
    for k in c:
        if k[0] in OUTC: c[k]["laout"] = 1
    for s in SLACKS:
        chi = int(c0 * (1 + s / 100)); X = chi - c0; k = amc(c0, A, chi)
        c[("credit", s)] = dict(**LA, bmcfg=4, credit=X)
        c[("credit_la", s)] = dict(**LA, bmcfg=12, credit=X, lapred=2)
        if PH == "pol":
            c[("amc", s)] = dict(**LA, **k)
            c[("amc_la", s)] = dict(**LA, **dict(k, bmcfg=k.get("bmcfg", 0) | 8), lapred=2)
        if NEW:                                       # AIP-16 only while credit is left; the same and LA-ST
            for j, w in ((1, "aipcr"), (2, "aipcr_la")): c[(w, s)] = dict(**LA, bmcfg=12, credit=X, lapred=2, aip=2, aipm=L + 1, pred=16, aipcr=j)
    return {k: v for k, v in c.items() if not NEW or k[0] in NEW}


with ThreadPoolExecutor(int(os.environ.get("JOBS", "14"))) as ex:
    list(ex.map(table, names))
    size = {r["name"]: int(r["c0"]) for r in csv.DictReader(open("results/tacle_alone.csv"))}
    order = sorted(names, key=lambda n: -size.get(n, 0))
    fa = {ex.submit(sim, n, "", lo=0, lapred=2): n for n in order}
    al, J, F, crash = {}, [], [], []
    for f in as_completed(fa):                        # a program's runs start as soon as its run alone is there
        n = fa[f]; al[n] = f.result()
        if "job_max" not in al[n]: crash.append(n); print("BAD alone: no result", n, flush=True); continue   # simulator crashed: the others go on
        for k, kw in cfgs(al[n]["job_max"], al[n]["job_acc_in"]).items():
            for lo in LOP:
                J.append((n, lo, k, kw)); F.append(ex.submit(sim, n, lo, lo=MASK, **kw))
    R = [f.result() for f in F]
rows, bad = [], 0
bad += len(crash); names = [n for n in names if n not in crash]
for n in names:
    a = al[n]
    if not a["ok"] or a["unsound"]: bad += 1; print("BAD alone", n)
    if PH == "pol": rows.append(dict(group=groups[n], name=n, lo_prog="", cfg="alone", slack=0, c0=a["job_max"], acc=a["job_acc_in"], job=a["job_max"], stall=0, lo=0, wrong=a["unsound"], quiet=a["quiet_pct"], oracle=a["oracle_pct"], lo_run="", lo_stall="", violations=0, lo_outside=""))
for (n, lo, (cfg, s), kw), r in zip(J, R):
    c0, A = al[n]["job_max"], al[n]["job_acc_in"]; why = []
    if not r["ok"]: why.append("program check")
    else:
        st, job = r["stall_max"], r["job_max"]
        # the measured jobs of a program may differ by a few cycles, so the longest job and the most
        # waiting can belong to different jobs: compare "time minus waiting", which is taken per job
        if r["alone_max"] != al[n]["alone_max"]: why.append(f"job minus waiting {r['alone_max']} != alone {al[n]['alone_max']}")
        if job > c0 + st: why.append(f"job {job} > C0 {c0} + stalls {st}")
        if cfg in ("la", "la1") and (job != c0 or r["unsound"]):
            ok, ds, reason = release_check.check(command(n, "", lo=0, lapred=2), command(n, lo, lo=MASK, **kw), L) if not OUT and not r["unsound"] and 0 < job - c0 < L else (False, [], "")
            if ok and max(ds) >= job - c0: print("RELEASE", n, lo, cfg, "delay of each job", ds)
            else: why.append(f"not alone: {job - c0}, promises {r['unsound']} {reason}")
        if cfg in ("la", "la1") and OUT and r["cycles"] != al[n]["cycles"]: why.append(f"whole run {r['cycles']} != alone {al[n]['cycles']}")
        if (cfg.endswith("_la") or cfg == "aipcr") and r["unsound"]: why.append("broken promise")
        if s and job > int(c0 * (1 + s / 100)): why.append("C_HI missed")
        if cfg.startswith(("credit", "aipcr")) and st > max(int(c0 * s / 100) - 1, L - 1): why.append("over the credit")
        if cfg[:2] in ("fp", "ai") and st > A * (L - 1): why.append("over A(L-1)")
        if cfg == "rr" and st > NLO * A * L: why.append("over the RR bound")
        if r["lc"] and r["lc"]["bad"]: why.append("LO program check")
    if why: bad += 1; print("BAD", n, lo, cfg, s, why)
    rows.append(dict(group=groups[n], name=n, lo_prog=lo, cfg=cfg, slack=s, c0=c0, acc=A, job=r.get("job_max", -1), stall=r.get("stall_max", -1), lo=r.get("lo_job", -1), wrong=r.get("unsound", -1), quiet=r.get("quiet_pct", -1), oracle="",
                     lo_run=r["lc"].get("run_job", ""), lo_stall=r["lc"].get("stall_job", ""), violations=len(why), lo_outside=outside(r)))
rows.sort(key=lambda r: names.index(r["name"]))
SFX = os.environ.get("SUFFIX", "_part" if ONLY else "")
f = f"results/{PH}_{CORE}_L{L}{SFX}.csv"
with open(f, "w", newline="") as h:
    w = csv.DictWriter(h, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
print(f"{f}: {len(names)} programs, {len(J) + len(al)} runs, violations {bad}"); print("CHECK", "FAIL" if bad else "OK")
