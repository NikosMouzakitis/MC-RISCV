#!/usr/bin/env python3
"""fpga_check.py -- the FPGA build of the single-cycle SoC
(rtl/fpga, synchronous block RAM, hardware measurement unit, APB loader;
tb/tb_fpga.v) must give the same numbers as the simulation model
(tb/tb_mc_soc.v), run by run.

Runs, for every program (C0 below a limit), several configurations on both
builds and compares every key of the RESULT line that both print:
  bare-metal TACLe (LA-ST):    alone, rr, la, amc, credit_la
  timer-interrupt builds:      la, credit_la            (LA-ST+irq)
  FreeRTOS (_rtos, _rtosK):    rr, la, amc_la, credit_la (LA-ST+irq)
and the FreeRTOS la runs once more after another program on the same
"board" (+PREHEX), to check that state left by a previous run does not matter.
Output: results/fpga_check.csv; exit status 1 on any mismatch.
usage: python3 scripts/fpga_check.py [--ibex] [--limit C0] [--fpga BIN | --board USER@HOST] [--out CSV] [name ...]
  --alone: the zero-delay check: each program without LO traffic and with lookahead alone (+LAOUT); on the
  FPGA side both runs must take the same cycles, job by job, with the same CRC
  --ibex: Ibex "small" as the HI core (reference build/vl_ibex, FPGA build build/vl_fpga_ibex; the
  vectored builds _tickv, _rtosv, _rtosvK; output results/fpga_check_ibex.csv)
  --board root@<board-ip> runs the FPGA side on the Icicle kit (fpga/host/mc_host.c over ssh, one
  run at a time; the board must carry fpga/icicle's design)
  --fpga build/vl_fpga_cdc/lat4/tb checks the Icicle build (APB clock crossing)
"""
import csv, json, os, re, subprocess, sys, threading
from concurrent.futures import ThreadPoolExecutor

def opt(name, default):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default
IBEX = "--ibex" in sys.argv
ALONE = "--alone" in sys.argv                       # only lookahead alone (at all times) against the run without LO traffic
SIM = "build/vl_ibex/lat4/tb" if IBEX else "build/vl/lat4/tb"
FPGA = opt("--fpga", "build/vl_fpga_ibex/lat4/tb" if IBEX else "build/vl_fpga/lat4/tb")  # *_cdc: the Icicle build
LIMIT = int(opt("--limit", 10_000_000))
OUT = opt("--out", "results/fpga_check_ibex.csv" if IBEX else "results/fpga_check.csv")
TAG, V = ("ibex_", "v") if IBEX else ("", "")         # Ibex: result files and vectored builds
BOARD = opt("--board", None)                        # e.g. root@<board-ip>: the Icicle kit
BDIR = "/root/mc-riscv"
VALS = {sys.argv[i + 1] for i, a in enumerate(sys.argv[:-1]) if a in ("--fpga", "--limit", "--out", "--board")}
ONLY = {a for a in sys.argv[1:] if not a.startswith("--") and a not in VALS}
MAXCYC = 3_000_000_000
BOARD_ONLY = "--board-only" in sys.argv             # fill CACHE with the board side first; run again without it to compare with the simulation

SSH = ["ssh", "-o", "BatchMode=yes", "-o", "ControlMaster=auto", "-o", "ControlPersist=600",
       "-o", "ControlPath=/tmp/mc-board-%r@%h"]
board_lock = threading.Lock()                        # one SoC on the board: one run at a time

CACHE = os.environ.get("CACHE")                      # file: every finished run is stored at once and not repeated (delete it after a change of design or programs)
DONE, clock = {}, threading.Lock()
if CACHE and os.path.exists(CACHE):
    DONE = {tuple(k): v for k, v in map(json.loads, open(CACHE))}

def result(binary, args):
    k = (("board" if binary == "board" else binary), *args)
    if k in DONE:
        return DONE[k]
    v = run_one(binary, args)
    if CACHE and v:
        with clock, open(CACHE, "a") as f:
            f.write(json.dumps([k, v]) + "\n")
    return v

def run_one(binary, args):
    if binary == "board":
        with board_lock:
            cmd = SSH + [BOARD, f"cd {BDIR} && ./mc_host " + " ".join(args)]
            out = subprocess.run(cmd, capture_output=True, text=True).stdout
    else:
        out = subprocess.run([binary] + args, capture_output=True, text=True).stdout
    m = re.search(r"^RESULT (.*)$", out, re.M)
    return dict(f.split("=") for f in m.group(1).split()) if m else {}

def cfgs(c0, irq):
    lp = 3 if irq else 2
    mc = dict(policy=2, budget=0, period=0)
    return {"alone": dict(lo=0, lapred=lp), "rr": dict(lapred=lp),
            "la": dict(mc, bmcfg=8, lapred=lp),       # hi_quiet observed and free grants counted, other LO requests NOT blocked
            "la_alone": dict(mc, bmcfg=12, credit=0, lapred=lp, laout=1),    # lookahead alone, at all times; only with --alone
            "amc": dict(mc, bmcfg=3, clo=max(1, c0 * 6 // 10), lapred=lp),
            "amc_la": dict(mc, bmcfg=11, clo=max(1, c0 * 6 // 10), lapred=lp),
            "credit_la": dict(mc, bmcfg=12, credit=max(1, c0 // 20), lapred=lp)}

jobs = []
for r in csv.DictReader(open(f"results/{TAG}tacle_alone.csv")):
    n, c0 = r["name"], int(r["c0"])
    if r["ok"] != "1" or c0 > LIMIT or (ONLY and n not in ONLY):
        continue
    cf = cfgs(c0, False)
    for k in ("alone", "la_alone") if ALONE else ("alone", "rr", "la", "amc", "credit_la"):
        jobs.append(("bare", n, k, f"sw/tacle/hex/{n}.hex", f"build/tacle/{n}_w4.st", cf[k], None))
    if os.path.exists(f"build/tacle/{n}_tick{V}_w4.st"):
        cf = cfgs(c0, True)
        for k in ("alone", "la_alone") if ALONE else ("la", "credit_la"):
            jobs.append(("tick", n, k, f"sw/tacle/hex/{n}_tick{V}.hex", f"build/tacle/{n}_tick{V}_w4.st", cf[k], None))
for sfx, src in ((f"_rtos{V}", f"results/{TAG}rtos_tacle.csv"), (f"_rtos{V}K", f"results/{TAG}rtos_tacle_K.csv")):
    if not os.path.exists(src):                     # rtos_run.py on a subset writes *_partial.csv
        src = src.replace(".csv", "_partial.csv")
    for r in csv.DictReader(open(src)):
        n, c0 = r["name"], int(r["c0"])
        if r["ok"] != "1" or c0 > LIMIT or (ONLY and n not in ONLY):
            continue
        h = n + sfx
        cf = cfgs(c0, True)
        for k in ("alone", "la_alone") if ALONE else ("rr", "la", "amc_la", "credit_la"):
            jobs.append(("rtos" + sfx[5 + len(V):], n, k, f"sw/freertos/hex/{h}.hex", f"build/freertos/{h}_w4.st", cf[k], None))
        # another program first (fft, or bsort for fft itself); on a subset without
        # them, any other program that was built; none: no such run
        built = [p for p in ("fft", "bsort", *sorted(ONLY)) if p != n
                 and os.path.exists(f"sw/freertos/hex/{p}{sfx}.hex") and os.path.exists(f"build/freertos/{p}{sfx}_w4.st")]
        if built and not ALONE:
            pre = built[0]
            jobs.append(("rtos" + sfx[5 + len(V):], n, "la_after_" + pre, f"sw/freertos/hex/{h}.hex", f"build/freertos/{h}_w4.st",
                         cf["la"], (f"sw/freertos/hex/{pre}{sfx}.hex", f"build/freertos/{pre}{sfx}_w4.st")))

def arglist(j):
    return [f"+HEX={j[3]}", f"+STAB={j[4]}", f"+MAXCYC={MAXCYC}"] + [f"+{a.upper()}={v}" for a, v in j[5].items()]
if BOARD and all(("board", *arglist(j)) in DONE for j in jobs if not j[6]) and not any(j[6] for j in jobs):
    FPGA = "board"                                  # every board run is stored already: the board is not needed
elif BOARD:
    # copy the programs and side tables, and build mc_host, on the board
    files = sorted({f for j in jobs for f in (j[3], j[4]) + (j[6] or ())} | {"fpga/host/mc_host.c"})
    tar = subprocess.run(["tar", "-cf", "-"] + files, capture_output=True, check=True).stdout
    subprocess.run(SSH + [BOARD, f"mkdir -p {BDIR} && tar -xmf - -C {BDIR} && "
                   f"gcc -O2 -o {BDIR}/mc_host {BDIR}/fpga/host/mc_host.c"], input=tar, check=True)
    FPGA = "board"

def one(j):
    kind, n, k, hx, st, kw, pre = j
    args = arglist(j)
    b = result(FPGA, args + ([f"+PREHEX={pre[0]}", f"+PRESTAB={pre[1]}"] if pre else []))
    a = b if BOARD_ONLY else result(SIM, args)
    keys = [x for x in b if x in a]
    diff = [f"{x}:{a[x]}/{b[x]}" for x in keys if a[x] != b[x]]
    ok = bool(a) and bool(b) and a.get("halted") == "1" and not diff
    row = dict(kind=kind, name=n, config=k, keys=len(keys), halted=a.get("halted", ""),
               cycles=a.get("cycles", ""), match=int(ok), diff=" ".join(diff))
    if ALONE:                                       # as measured on the FPGA side
        row.update({"fpga_" + x: b.get(x, "") for x in ("cycles", "jobs", "job_min", "job_max", "irqs", "unsound", "crc", "lo_acc", "lo_job")})
    return row

with ThreadPoolExecutor(max_workers=int(os.environ.get("JOBS", max(1, (os.cpu_count() or 4) - 2)))) as pool:
    rows = []
    for r in pool.map(one, jobs):
        rows.append(r)
        if not r["match"]:
            print(f"MISMATCH {r['kind']} {r['name']} {r['config']}: {r['diff'] or 'no result / not halted'}", flush=True)
out = OUT.replace(".csv", "_partial.csv") if ONLY else OUT.replace(".csv", "_boardonly.csv") if BOARD_ONLY else OUT
with open(out, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
bad = sum(1 - r["match"] for r in rows)
if ALONE:
    # zero delay on the FPGA itself: with lookahead alone the run equals the run without LO load
    by = {(r["kind"], r["name"], r["config"]): r for r in rows}
    same = ("cycles", "jobs", "job_min", "job_max", "irqs", "crc")
    pairs = [(r, by[r["kind"], r["name"], "alone"]) for r in rows if r["config"] == "la_alone"]
    late = [a for a, b in pairs if a["fpga_unsound"] != "0" or not a["fpga_cycles"] or any(a["fpga_" + x] != b["fpga_" + x] for x in same)]
    for a in late:
        print(f"DELAYED {a['kind']} {a['name']}")
    bad += len(late)
    print(f"{len(pairs)} runs with lookahead alone against the same run without LO load, both on the FPGA side: {len(late)} differ; "
          f"LO accesses {sum(int(a['fpga_lo_acc'] or 0) for a, b in pairs)}, runs without any {sum(a['fpga_lo_acc'] == '0' for a, b in pairs)}")
print(f"{len(rows)} runs ({len({r['name'] for r in rows})} programs), {sum(r['match'] for r in rows)} identical, "
      f"{bad} mismatches, keys compared per run {min(r['keys'] for r in rows)}-{max(r['keys'] for r in rows)} -> {out}")
sys.exit(1 if bad else 0)
