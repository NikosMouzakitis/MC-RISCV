#!/usr/bin/env python3
"""fpga_wall.py -- run time in seconds on the board, measured by Linux, with lookahead alone and without LO load.

Shows that the SoC runs at the clock it was built for, and that the HI program takes the same time, not only the
same number of cycles, with and without LO masters. Long programs only: Linux looks for the end of a run every 0.2 ms or so.
usage: python3 scripts/fpga_wall.py --board root@<board-ip> [--ibex] [--min C0] --out CSV
(after scripts/fpga_check.py --board, which copies mc_host and the programs to the board)
"""
import csv, re, subprocess, sys
opt = lambda n, d=None: sys.argv[sys.argv.index(n) + 1] if n in sys.argv else d
IBEX = "--ibex" in sys.argv; LO, HI = int(opt("--min", 5_000_000)), int(opt("--max", 300_000_000)); REP = 3
rows = []
for r in csv.DictReader(open(f"results/{'ibex_' if IBEX else ''}tacle_alone.csv")):
    n, c0 = r["name"], int(r["c0"])
    if r["ok"] != "1" or not LO <= c0 <= HI: continue
    for cfg, a in (("alone", "+LO=0 +LAPRED=2"), ("la_alone", "+POLICY=2 +BUDGET=0 +PERIOD=0 +BMCFG=12 +CREDIT=0 +LAPRED=2 +LAOUT=1")):
        for k in range(REP):
            o = subprocess.run(["ssh", "-o", "BatchMode=yes", opt("--board"), f"cd /root/mc-riscv && ./mc_host +HEX=sw/tacle/hex/{n}.hex +STAB=build/tacle/{n}_w4.st +MAXCYC=3000000000 {a}"],
                               capture_output=True, text=True).stdout
            d = dict(f.split("=") for l in re.findall(r"^(?:WALL|RESULT) (.*)$", o, re.M) for f in l.split())
            assert d.get("halted") == "1", (n, cfg, o[-300:])
            rows.append(dict(name=n, config=cfg, run=k, cycles=d["cycles"], seconds=d["seconds"], mhz=d["mhz"], lo_acc=d["lo_acc"], crc=d["crc"])); print(rows[-1], flush=True)
with open(opt("--out"), "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
bad = 0
for n in dict.fromkeys(r["name"] for r in rows):
    x = {c: [r for r in rows if r["name"] == n and r["config"] == c] for c in ("alone", "la_alone")}
    bad += len({(r["cycles"], r["crc"]) for c in x for r in x[c]}) != 1
    t = {c: min(float(r["seconds"]) for r in x[c]) for c in x}
    print(f"{n:16s} {t['alone']:.6f} s alone, {t['la_alone']:.6f} s with LO load, difference {1e6 * (t['la_alone'] - t['alone']):+.0f} us")
print(f"clock {min(float(r['mhz']) for r in rows):.3f} to {max(float(r['mhz']) for r in rows):.3f} MHz; programs whose cycles or checksum differ: {bad}")
sys.exit(bool(bad))
