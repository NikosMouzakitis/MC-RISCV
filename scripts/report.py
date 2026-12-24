#!/usr/bin/env python3
"""report.py — build results/report.html (figures) from the CSVs of experiments.py.

usage: python3 scripts/report.py results results/report.html
No third-party packages: the page draws its own SVG charts.
"""
import csv, json, os, sys

RES, OUT = sys.argv[1], sys.argv[2]

def rd(name):
    with open(os.path.join(RES, name)) as f:
        return list(csv.DictReader(f))

meta = rd("meta.csv")[0]
C0, CLO, LAT = int(meta["C0"]), int(meta["CLO"]), int(meta["LAT"])
pol = rd("policies.csv")
mon = rd("monitor.csv")
clo = rd("clo_sweep.csv")
share = rd("lo_share.csv")

def job_window(trace_file, job_index=5):
    """bus segments [start, end, owner] and mode spans of one HI job"""
    rows = rd(trace_file)
    starts, ends, prev = [], [], 0
    for r in rows:
        j = int(r["job"])
        if j and not prev: starts.append(int(r["cycle"]))
        if prev and not j: ends.append(int(r["cycle"]))
        prev = j
    s, e = starts[job_index], ends[job_index]
    t0 = s
    segs, mode_spans = [], []
    cur, cs = None, None
    mcur, ms = 0, None
    for r in rows:
        c = int(r["cycle"])
        if c < s - 10: continue
        if c > e + 10: break
        o, m = int(r["owner"]), int(r["mode"])
        if o != cur:
            if cur is not None and cur >= 0: segs.append([cs - t0, c - t0, cur])
            cur, cs = o, c
        if m != mcur:
            if mcur: mode_spans.append([ms - t0, c - t0])
            mcur, ms = m, c
    if cur is not None and cur >= 0: segs.append([cs - t0, e + 10 - t0, cur])
    if mcur: mode_spans.append([ms - t0, e + 10 - t0])
    return dict(len=e - s, segs=segs, hi=mode_spans)

data = dict(
    C0=C0, CLO=CLO, LAT=LAT, A=int(meta["A"]), budget=int(meta["budget"]), period=int(meta["period"]),
    pol=[dict(name=r["config"], obs=float(r["slowdown_pct"]), bound=float(r["bound_pct"]),
              job=int(r["job_max"]), bnd=int(r["bound"]), lo=float(r["lo_bus_pct"]),
              acc=int(r["hi_lat_max"])) for r in pol],
    mon=[dict(name=r["variant"], k=r["poll_every"], ovh=float(r["overhead_pct"]),
              lat=int(r["switch_lat"]), iso=int(r["iso_lat"]), job=int(r["job_max"])) for r in mon],
    clo=[dict(clo=int(r["clo"]), none=int(r["none"]), hw=int(r["hw"]), sw=int(r["sw8"]), irq=int(r["irq"]),
              bhw=int(r["bound_hw"]), bnone=int(r["bound_none"])) for r in clo],
    share=[dict(name=r["config"], m=[int(r["m1"]), int(r["m2"]), int(r["m3"])]) for r in share],
    tl=dict(none=job_window("trace_none.csv"), hw=job_window("trace_hw.csv")),
    crit=[dict({k: int(v) for k, v in r.items() if k != "setting"}, setting=r["setting"]) for r in rd("crit.csv")],
)
craw = rd("crit_raw.csv")
CRIT_K = 32
data["critclo"] = [dict(clo=int(r["clo"]), hw=int(r["hw_job"]), sw=int(r["sw_job"]),
                        bhw=int(r["bound_hw"]), bsw=int(r["bound_sw"]))
                   for r in craw if r["setting"] == "regulated" and int(r["k"]) == CRIT_K]

hw = next(m for m in data["mon"] if m["name"] == "Hardware")
sw = [m for m in data["mon"] if m["name"].startswith("Software, every")]
irq = next(m for m in data["mon"] if m["name"] == "Software, interrupt")
none = next(m for m in data["mon"] if m["name"] == "No monitor")
held = sum(1 for p in data["pol"] if p["job"] <= p["bnd"])
fp = next(s for s in data["share"] if s["name"] == "FP")
mc1 = next(p for p in data["pol"] if p["name"] == "MC B=1/P=100")
rr = next(p for p in data["pol"] if p["name"] == "RR")

facts = dict(
    hw_lat=hw["lat"], irq_lat=irq["lat"], speedup=round(irq["lat"] / max(hw["lat"], 1)), irq_ovh=irq["ovh"], irq_job=irq["job"], hw_job=hw["job"], sw_lat_min=min(m["lat"] for m in sw), sw_lat_max=max(m["lat"] for m in sw),
    sw_ovh_min=round(min(m["ovh"] for m in sw), 1), sw_ovh_max=round(max(m["ovh"] for m in sw), 1),
    held=held, total=len(data["pol"]), fp_starved=sum(1 for v in fp["m"] if v == 0),
    rr_bound=rr["bound"], mc_bound=mc1["bound"], mc_lo=mc1["lo"],
    tl_none=data["tl"]["none"]["len"], tl_hw=data["tl"]["hw"]["len"],
)
cr = data["crit"]
gap = max(craw, key=lambda r: (int(r["sw_job"]) - int(r["hw_job"])) / int(r["hw_job"]))
reg = [r for r in craw if r["setting"] == "regulated"]
bg = max(reg, key=lambda r: int(r["bound_sw"]) - int(r["bound_hw"]))
cc = data["critclo"]
facts.update(
    clo_min=min(int(r["clo"]) for r in craw), clo_max=max(int(r["clo"]) for r in craw),
    crit_sw_lat=max(r["sw_lat"] for r in cr), crit_hw_lat=max(r["hw_lat"] for r in cr),
    crit_leak=max(r["sw_leak"] for r in cr),
    gap_k=gap["k"], gap_clo=gap["clo"], gap_set=gap["setting"], gap_hw=gap["hw_job"], gap_sw=gap["sw_job"],
    gap_pct=round(100 * (int(gap["sw_job"]) - int(gap["hw_job"])) / int(gap["hw_job"]), 1),
    bg_k=bg["k"], bg_clo=bg["clo"], bg_hw=bg["bound_hw"], bg_sw=bg["bound_sw"],
    ck=CRIT_K, cc_hw0=cc[0]["hw"], cc_hw1=cc[-1]["hw"], cc_sw0=cc[0]["sw"], cc_sw1=cc[-1]["sw"],
    **(lambda runs: dict(flat_lo=runs[0], flat_hi=runs[1], flat_v=runs[2]))(
        max(((cc[i]["clo"], cc[j]["clo"], cc[i]["sw"]) for i in range(len(cc)) for j in range(i, len(cc))
             if all(cc[m]["sw"] == cc[i]["sw"] for m in range(i, j + 1))), key=lambda t: t[1] - t[0])),
    crit_runs=2 * len(craw), crit_viol=sum(r["violations"] for r in cr),
)
if facts["crit_viol"]:
    sys.exit(f"E5 has {facts['crit_viol']} bound violations: fix before reporting")

html = open(os.path.join(os.path.dirname(__file__), "report_template.html")).read()
blob = json.dumps(dict(data=data, facts=facts)).replace("</", "<\\/")
html = html.replace("/*DATA*/null", blob)
for k, v in facts.items():
    html = html.replace("{{" + k + "}}", f"{v:g}" if isinstance(v, float) else str(v))
for k in ("C0", "CLO", "LAT", "A", "budget", "period"):
    html = html.replace("{{" + k + "}}", str(data[k]))
with open(OUT, "w") as f:
    f.write(html)
print(f"wrote {OUT}")
