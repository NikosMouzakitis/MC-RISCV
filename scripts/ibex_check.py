#!/usr/bin/env python3
"""ibex_check.py -- run every TACLeBench program alone (no LO traffic, no
lookahead) on the SoC with lowRISC Ibex as the HI core, and compare with the
single-cycle core.

For each program: self-check, job time C0 (Ibex) against C0 of the single-cycle
core (results/tacle_alone.csv), and shared accesses per job (must be equal: the
same binary makes the same loads and stores). Programs with C0 < ISS_MAX cycles
are also checked instruction by instruction against scripts/iss.py from the
RVFI retirement trace.

Usage: python3 scripts/ibex_check.py [program ...]
Writes results/ibex_alone.csv.
"""
import csv, os, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

SIM = os.environ.get("IBEX_SIM", "build/vl_ibex/lat4/tb")
MAXCYC = 2_000_000_000
ISS_MAX = int(os.environ.get("ISS_MAX", "3000000"))
EXCLUDE = {"susan", "ammunition"}          # as in scripts/tacle_run.py

single = {r["name"]: r for r in csv.DictReader(open("results/tacle_alone.csv"))}
names = [r["name"] for r in csv.DictReader(open("build/tacle/build.csv"))
         if r["built"] == "1" and r["name"] not in EXCLUDE]
if sys.argv[1:]:
    names = [n for n in names if n in sys.argv[1:]]


def run(name):
    hexf = f"sw/tacle/hex/{name}.hex"
    sc = single.get(name, {})
    c0_sc = int(sc.get("job_max", sc.get("c0", 0)) or 0)
    check_iss = 0 < c0_sc < ISS_MAX
    with tempfile.NamedTemporaryFile(suffix=".commit", delete=False) as t:
        trace = t.name
    args = [SIM, f"+HEX={hexf}", f"+MAXCYC={MAXCYC}", "+LO=0"] + ([f"+COMMIT={trace}"] if check_iss else [])
    out = subprocess.run(args, capture_output=True, text=True).stdout
    m = re.search(r"^RESULT (.*)$", out, re.M)
    r = {k: int(v) for k, v in (f.split("=") for f in m.group(1).split()) if k != "crc"} if m else {}
    row = dict(name=name, ok=int(bool(m) and r.get("halted") == 1 and "check ok" in out),
               illegal=int("Illegal instruction" in out),
               c0_ibex=r.get("job_max", 0), c0_single=c0_sc,
               acc_ibex=r.get("job_acc", 0), acc_single=int(sc.get("acc", 0) or 0),
               jitter=r.get("job_max", 0) - r.get("job_min", 0))
    row["slowdown"] = round(row["c0_ibex"] / row["c0_single"], 3) if row["c0_single"] else ""
    if check_iss and row["ok"]:
        iss = subprocess.run(["python3", "scripts/iss.py", hexf, trace], capture_output=True, text=True).stdout
        row["iss"] = "match" if "match the reference" in iss and "MISMATCH" not in iss else iss.strip().splitlines()[-1][:80]
    else:
        row["iss"] = "-"
    os.unlink(trace)
    return row


with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
    rows = list(pool.map(run, names))
for r in rows:
    print(f"{r['name']:16s} {'ok ' if r['ok'] else 'BAD'} C0 ibex {r['c0_ibex']:10d} single {r['c0_single']:10d}"
          f" x{r['slowdown']!s:6s} acc {r['acc_ibex']:8d}/{r['acc_single']:8d} jitter {r['jitter']:3d} iss {r['iss']}")
with open("results/ibex_alone.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0])); w.writeheader(); w.writerows(rows)
ok = sum(r["ok"] for r in rows)
print(f"{ok} of {len(rows)} pass; shared accesses equal in "
      f"{sum(r['acc_ibex'] == r['acc_single'] for r in rows)}; ISS match in "
      f"{sum(r['iss'] == 'match' for r in rows)} of {sum(r['iss'] != '-' for r in rows)} checked; wrote results/ibex_alone.csv")
