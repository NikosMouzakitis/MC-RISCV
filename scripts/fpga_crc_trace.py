#!/usr/bin/env python3
"""fpga_crc_trace.py -- ties the execution signature (crc= in the RESULT line
of tb_mc_soc.v and tb_fpga.v, computed in hardware by rtl/fpga/mc_meas.v) to
the reference simulator: for each program the core's +COMMIT trace must
(1) give the same CRC-32 when computed here from the trace, and
(2) match scripts/iss.py instruction by instruction.
Then a CRC read from the board proves that the board executed exactly the
instruction stream that the reference simulator accepts.

Covers bare-metal TACLe, timer-interrupt builds and FreeRTOS (local and
shared kernel), with LO traffic and lookahead on. Traces go to a scratch
directory and are deleted after each program.
usage: python3 scripts/fpga_crc_trace.py [--limit C0] [--tmp dir] [name ...]
"""
import csv, os, re, struct, subprocess, sys, tempfile, zlib
from concurrent.futures import ThreadPoolExecutor

SIM = "build/vl/lat4/tb"
LIMIT = int(sys.argv[sys.argv.index("--limit") + 1]) if "--limit" in sys.argv else 300_000
TMP = sys.argv[sys.argv.index("--tmp") + 1] if "--tmp" in sys.argv else tempfile.gettempdir()
skip = {sys.argv[i + 1] for i, a in enumerate(sys.argv) if a in ("--limit", "--tmp")}
ONLY = {a for a in sys.argv[1:] if not a.startswith("--") and a not in skip}

def sym(elf, name):
    out = subprocess.run(["riscv64-unknown-elf-nm", elf], capture_output=True, text=True).stdout
    m = re.search(rf"^([0-9a-f]+) \w {re.escape(name)}$", out, re.M)
    return int(m.group(1), 16) if m else None

def trace_crc(path):
    c = 0
    with open(path) as f:
        for line in f:
            pc, ins, rd, v = line.split()
            rd = int(rd)
            c = zlib.crc32(struct.pack("<4I", int(pc, 16), int(ins, 16), rd, int(v, 16) if rd else 0), c)
    return c

jobs = []
mc = ["+POLICY=2", "+BUDGET=0", "+PERIOD=0", "+BMCFG=8"]
for r in csv.DictReader(open("results/tacle_alone.csv")):
    n = r["name"]
    if r["ok"] == "1" and int(r["c0"]) <= LIMIT and (not ONLY or n in ONLY):
        jobs.append(("bare", n, f"sw/tacle/hex/{n}.hex", f"build/tacle/{n}_w4.st", 2, None))
        if os.path.exists(f"build/tacle/{n}_tick_w4.st"):
            jobs.append(("tick", n, f"sw/tacle/hex/{n}_tick.hex", f"build/tacle/{n}_tick_w4.st", 3,
                         sym(f"build/tacle/{n}_tick.elf", "tacle_tick")))
for sfx, src in (("_rtos", "results/rtos_tacle.csv"), ("_rtosK", "results/rtos_tacle_K.csv")):
    if not os.path.exists(src):                     # rtos_run.py on a subset writes *_partial.csv
        src = src.replace(".csv", "_partial.csv")
    for r in csv.DictReader(open(src)):
        n = r["name"]
        if r["ok"] == "1" and int(r["c0"]) <= LIMIT and (not ONLY or n in ONLY):
            h = n + sfx
            jobs.append(("rtos" + sfx[5:], n, f"sw/freertos/hex/{h}.hex", f"build/freertos/{h}_w4.st", 3,
                         sym(f"build/freertos/{h}.elf", "freertos_risc_v_trap_handler")))

def one(j):
    kind, n, hx, st, lp, handler = j
    tr = os.path.join(TMP, f"crc_{kind}_{n}.trace")
    out = subprocess.run([SIM, f"+HEX={hx}", f"+STAB={st}", f"+LAPRED={lp}", "+MAXCYC=3000000000",
                          f"+COMMIT={tr}"] + mc, capture_output=True, text=True).stdout
    tb_crc = int(re.search(r"crc=([0-9a-f]+)", out).group(1), 16)
    py_crc = trace_crc(tr)
    iss = subprocess.run([sys.executable, "scripts/iss.py", hx, tr] + (["--irq", hex(handler)] if handler else []),
                         capture_output=True, text=True).stdout.strip().splitlines()
    os.remove(tr)
    iss_ok = bool(iss) and "instructions match the reference" in iss[-1]
    return dict(kind=kind, name=n, tb_crc=f"{tb_crc:08x}", trace_crc=f"{py_crc:08x}",
                instructions=re.match(r"(\d+)", iss[-1]).group(1) if iss_ok else "",
                iss=iss[-1] if iss else "", ok=int(tb_crc == py_crc and iss_ok))

with ThreadPoolExecutor(max_workers=max(1, (os.cpu_count() or 4) - 2)) as pool:
    rows = list(pool.map(one, jobs))
for r in rows:
    if not r["ok"]:
        print(f"FAIL {r['kind']} {r['name']}: tb {r['tb_crc']} trace {r['trace_crc']} iss: {r['iss']}")
out = "results/fpga_crc_trace" + ("_partial" if ONLY else "") + ".csv"
with open(out, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
bad = sum(1 - r["ok"] for r in rows)
print(f"{len(rows)} traces, {len(rows) - bad} ok (tb CRC = trace CRC, ISS matches), "
      f"{sum(int(r['instructions'] or 0) for r in rows)} instructions -> {out}")
sys.exit(1 if bad else 0)
