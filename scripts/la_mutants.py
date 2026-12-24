#!/usr/bin/env python3
"""la_mutants.py -- the lookahead checks must be able to fail.

Builds two deliberately wrong lookahead2 variants (Verilator) and runs
TACLeBench programs in lookahead-only mode (no budget, no credit: every LO
grant is a lookahead grant). The correct predictor keeps the HI job at exactly
C0; each mutant must delay it.
  short  : window W = LAT-1 instead of LAT
  nobase : loads/stores allowed whatever their base register
Writes results/la_mutants.csv.  usage: python3 scripts/la_mutants.py

IBEX=1: the same on the SoC with Ibex as the HI core (results/ibex_la_mutants.csv),
plus a third mutant
  novalid : the claim is not gated by a valid instruction in ID/EX (after a
            taken branch pc_id holds the flushed fall-through for a cycle),
            run with LA1, LA2 and LA-ST
Every run also reports unsound (cycles with hi_quiet = 1 in which HI requests
within LAT cycles), which must be 0 for the correct predictor.
"""
import csv, glob, os, re, subprocess

PROGS = ["recursion", "fac", "adpcm_dec", "ndes", "huff_enc", "sha", "md5", "bitcount"]
RTL = ["rtl/mc_soc.v", "rtl/mc_xbar.v", "rtl/mc_arbiter.v", "rtl/mc_regs.v", "rtl/budget_monitor.v", "rtl/clint.v",
       "rtl/core_port.v", "rtl/traffic_gen.v", "rtl/lo_core_sys.v", "rtl/aip.v", "rtl/shared_mem.v", "rtl/lookahead.v", "rtl/lookahead_st.v"] + sorted(glob.glob("rtl/core/*.v"))
IBEX = os.environ.get("IBEX") == "1"
if IBEX:
    I, IP, IC = "third_party/ibex", "third_party/ibex/vendor/lowrisc_ip/ip", "third_party/ibex/dv/uvm/core_ibex/common/prim"
    RTL = [r for r in RTL if not r.startswith("rtl/core/")] + ["rtl/ibex_hi_core.sv"]
    PKGS = [f"{IC}/prim_pkg.sv"] + [f"{IP}/prim/rtl/{p}.sv" for p in ("prim_ram_1p_pkg", "prim_secded_pkg",
            "prim_util_pkg", "prim_mubi_pkg", "prim_count_pkg", "prim_cipher_pkg")] + [f"{I}/rtl/ibex_pkg.sv"]
    IFLAGS = ["+define+IBEX_CORE", "+define+RVFI", f"-I{IP}/prim/rtl", f"-I{I}/vendor/lowrisc_ip/dv/sv/dv_utils",
              "-y", f"{I}/rtl", "-y", IC, "-y", f"{IP}/prim/rtl", "-y", f"{IP}/prim_generic/rtl", "-Wno-MULTIDRIVEN"]
else:
    PKGS, IFLAGS = [], []
B = "build/vl_mut_ibex" if IBEX else "build/vl_mut"
os.makedirs(B, exist_ok=True)

src = open("rtl/lookahead2.v").read()
nobase = src.replace("wire base_ok = safe[rs1];", "wire base_ok = 1'b1;")
assert nobase != src
open(f"{B}/lookahead2_nobase.v", "w").write(nobase)

def build(tag, la2, extra, soc="rtl/mc_soc.v"):
    d = f"{B}/{tag}"
    os.makedirs(d, exist_ok=True)
    rtl = [soc if r == "rtl/mc_soc.v" else r for r in RTL]
    subprocess.run(["verilator", "--binary", "-j", "0", "-O3", "-Wno-fatal", "-Wno-lint", "-Wno-style",
                    "--top-module", "tb_mc_soc", "-GLAT=4", *IFLAGS, *extra, "-Mdir", d, "-o", "tb",
                    *PKGS, "tb/tb_mc_soc.v", *rtl, la2], check=True, capture_output=True)
    return f"{d}/tb"

# (tag, simulator, predictors): LAPRED 0 = LA1, 1 = LA2, 2 = LA-ST
sims = [("correct", "build/vl_ibex/lat4/tb" if IBEX else "build/vl/lat4/tb", (1,)),
        ("short", build("short", "rtl/lookahead2.v", ["-GLOOK=3"]), (1,)),
        ("nobase", build("nobase", f"{B}/lookahead2_nobase.v", []), (1,))]
if IBEX:
    soc = open("rtl/mc_soc.v").read()
    nov = soc.replace("wire        la_valid = cpu.la_valid;", "wire        la_valid = 1'b1;")
    assert nov != soc
    open(f"{B}/mc_soc_novalid.v", "w").write(nov)
    sims[0] = ("correct", sims[0][1], (0, 1, 2))
    sims.append(("novalid", build("novalid", "rtl/lookahead2.v", [], f"{B}/mc_soc_novalid.v"), (0, 1, 2)))
c0 = {r["name"]: int(r["c0"]) for r in csv.DictReader(open(f"results/{'ibex_' if IBEX else ''}tacle_alone.csv"))}
NAME = {0: "la1", 1: "", 2: "st"}

def one(p, sim, lp):
    out = subprocess.run([sim, f"+HEX=sw/tacle/hex/{p}.hex", f"+LAPRED={lp}", "+POLICY=2", "+PERIOD=0",
                          "+BMCFG=12", "+CREDIT=0", "+MAXCYC=400000000", f"+STAB=build/tacle/{p}_w4.st"],
                         capture_output=True, text=True).stdout
    return int(re.search(r"job_max=(\d+)", out).group(1)) - c0[p], int(re.search(r"unsound=(\d+)", out).group(1))

from concurrent.futures import ThreadPoolExecutor
with ThreadPoolExecutor(max_workers=os.cpu_count() or 4) as pool:
    futs = {(p, tag, lp): pool.submit(one, p, sim, lp) for p in PROGS for tag, sim, lps in sims for lp in lps}
    res = {k: f.result() for k, f in futs.items()}
rows = []
for p in PROGS:
    row = dict(name=p, c0=c0[p])
    for tag, sim, lps in sims:
        for lp in lps:
            k = tag + (f"_{NAME[lp]}" if NAME[lp] else "")
            row[f"{k}_delay"], row[f"{k}_unsound"] = res[(p, tag, lp)]
    rows.append(row)
    print(row)
with open(f"results/{'ibex_' if IBEX else ''}la_mutants.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
