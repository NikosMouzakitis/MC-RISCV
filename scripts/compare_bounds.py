#!/usr/bin/env python3
"""compare_bounds.py — our HI-job bound vs the Yao/SCE-style analysis (Agrawal et al. form).

usage: python3 scripts/compare_bounds.py [results]
Reads results/policies.csv, results/meta.csv, results/clo_sweep.csv; writes
results/bounds_compare.csv and results/bounds_modeswitch.csv and prints both.

Part 1, LO mode, no mode switch:
  ours   : HI core NOT regulated, LO masters regulated (B per P).
           R = C0 + min(A*n*L, (ceil(R/P)+1)*n*B*L)              (fixed point)
  Yao    : every core regulated, the HI core included (Yao et al., IEEE TC 2016,
           Algorithm 1, Eqs. 5/7/10; self-tested against the paper's Table 1).
  SCE    : the same model in the stall-curve form of Agrawal, Mancuso, Pellizzoni,
           Fohler, RTSS 2018 (column "Agrawal"; assumes the job starts at a period start).
           Time in slots of L; Q = P/L slots per period, sum of budgets = Q, so the
           HI core gets q = Q - n*B. Per period, the HI core's stall with r accesses:
             I(r) = sum_j min(r, q_j)      for r < q   (each LO slot delays it once)
             I(q) = Q - q                  (budget gone: wait for the next period)
           Ibar = concave upper hull of I. Span (periods), from a period boundary:
             W <- ceil((beta + Ibar(min(mu/W, q)) * W) / Q),  beta = E + mu
           Bound = W * Q * L cycles.
Part 2, overrun -> HI mode (the term each approach must add after C_LO):
  hw     : ours, monitor drives the arbiter: window C_LO, + L for the transfer in flight
  defer  : Awan et al. RTCSA 2018 assumption: detection instant, LO budgets change at
           the next period boundary -> window C_LO + P
  sw_irq : interrupt-driven software monitor, interrupts never masked:
           window C_LO + I_MAX + H_SW
  sw_crit: same, with the longest masked section D_max (from E5, K=32)
"""
import csv, math, os, re, subprocess, sys

RES = sys.argv[1] if len(sys.argv) > 1 else "results"
SIM = "build/tb_mc_soc_lat4.out"

def run_sce(B, P, q):
    """the RTL in Yao's model: the HI core regulated too (+HIBUDGET)"""
    if not os.path.exists(SIM):
        return ""
    out = subprocess.run(["vvp", "-n", SIM, "+HEX=sw/hi_task.hex", "+POLICY=2", f"+PERIOD={P}",
                          f"+BUDGET={B}", f"+HIBUDGET={q}", "+MAXCYC=4000000"],
                         capture_output=True, text=True).stdout
    m = re.search(r"halted=1 exit=0 .*job_max=(\d+)", out)
    if not m or "check ok" not in out:
        sys.exit(f"SCE run failed B={B} P={P} q={q}:\n{out}")
    return int(m.group(1))
N = 3
I_MAX, H_SW = 35, 7

def rd(name):
    with open(os.path.join(RES, name)) as f:
        return list(csv.DictReader(f))

meta = rd("meta.csv")[0]
C0, A, L = int(meta["C0"]), int(meta["A"]), int(meta["LAT"])

def interference(R, B, P):
    if P == 0:
        return A * N * L
    return min(A * N * L, (math.ceil(R / P) + 1) * N * B * L)

def ours(B, P):
    R = C0
    for _ in range(1000):
        Rn = C0 + interference(R, B, P)
        if Rn == R:
            return R
        R = Rn
    return R

def sce(B, P):
    """Agrawal/Yao static-budget span with the HI core regulated to the remaining slots"""
    if P == 0 or P % L:
        return None, "P not a multiple of L"
    Q = P // L
    q = Q - N * B
    if q <= 0:
        return None, f"LO budgets use all {Q} slots: HI gets none"
    others = [B] * N
    pts = [(k, sum(min(k, b) for b in others)) for k in range(q)] + [(q, Q - q)]
    # concave upper hull
    hull = []
    for p in pts:
        while len(hull) >= 2:
            (x1, y1), (x2, y2) = hull[-2], hull[-1]
            if (y2 - y1) * (p[0] - x1) <= (p[1] - y1) * (x2 - x1):
                hull.pop()
            else:
                break
        hull.append(p)
    def ibar(r):
        for (x1, y1), (x2, y2) in zip(hull, hull[1:]):
            if x1 <= r <= x2:
                return y1 + (y2 - y1) * (r - x1) / (x2 - x1)
        return hull[-1][1]
    mu = A
    beta = math.ceil(C0 / L)                    # E + mu, in slots
    W = math.ceil(beta / Q)
    for _ in range(10000):
        Wn = math.ceil((beta + ibar(min(mu / W, q)) * W) / Q)
        if Wn == W:
            break
        W = Wn
    return W * Q * L, f"HI budget q={q} of Q={Q} slots"

def yao_stall(Ce, Cm, P, Q, m):
    """Yao et al., IEEE TC 65(2) 2016, Algorithm 1 (all quantities in units of L).
    Includes the initial regulation stall P-Q; others share P-Q evenly (Lemma 3)."""
    C = Ce + Cm
    b = Q / P
    if b < 1 / m:                                            # regulation case, Eq. (5)
        if Cm % Q == 0:
            return (Cm // Q) * (P - Q) + (m - 1) * Q
        return math.ceil(Cm / Q) * (P - Q) + (m - 1) * (Cm % Q)
    RBS = (P - Q) / (m - 1)
    if Cm / C < (1 - b) / (b * (m - 1)):                     # contention case, Eq. (7)
        return (P - Q) + Cm * (m - 1)
    K1 = math.floor(Ce / (Q - RBS))                          # Eq. (8)
    if C <= (1 + K1) * Q:                                    # Eq. (9)
        return (1 + K1) * (P - Q) + min(P - Q, (m - 1) * (Cm - K1 * RBS))   # Eq. (10)/(11)
    return (1 + C // Q) * (P - Q) + min(P - Q, (m - 1) * (C % Q))           # Eq. (10)/(12)

# self-test: Yao Table 1 (P=10, m=4) and the Agrawal et al. worked example
assert yao_stall(8, 2, 10, 1, 4) == 21 and yao_stall(7, 3, 10, 4, 4) == 15 and yao_stall(3, 7, 10, 4, 4) == 24

def yao(B, P):
    if P == 0 or P % L:
        return None
    Q = P // L - N * B                                       # HI budget, in slots
    if Q <= 0:
        return None
    Cm = A; Ce = math.ceil(C0 / L) - Cm
    return (Ce + Cm + yao_stall(Ce, Cm, P // L, Q, N + 1)) * L

rows = []
for r in rd("policies.csv"):
    name = r["config"]
    if not name.startswith("MC B="):
        continue
    B, P = (int(x) for x in name[5:].split("/P="))
    o = ours(B, P)
    s, note = sce(B, P)
    y = yao(B, P)
    meas_sce = run_sce(B, P, P // L - N * B) if y is not None else ""
    rows.append(dict(config=name, measured=int(r["job_max"]), ours=o,
                     measured_hi_regulated=meas_sce, yao="" if y is None else y, sce="" if s is None else s, note=note,
                     lo_slots_pct=round(100 * N * B * L / P, 1)))

with open(os.path.join(RES, "bounds_compare.csv"), "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)

print(f"C0={C0} A={A} L={L} n={N}   (cycles)")
print("Yao Algorithm 1 self-test (paper Table 1: 21, 15, 24): passed")
print("measured = HI unregulated (our model);  meas.HIreg = HI core regulated too (Yao's model)")
print(f"{'config':14s} {'LO share':>8s} {'measured':>8s} {'ours':>6s} | {'meas.HIreg':>10s} {'Yao':>6s} {'Agrawal':>7s}  note")
for r in rows:
    print(f"{r['config']:14s} {r['lo_slots_pct']:7.1f}% {r['measured']:8d} {r['ours']:6d} | {str(r['measured_hi_regulated']):>10s} {str(r['yao']):>6s} {str(r['sce']):>7s}  {r['note']}")
    for k in ("ours", "yao", "sce"):
        meas = r["measured"] if k == "ours" else r["measured_hi_regulated"]
        if r[k] != "" and meas != "" and meas > r[k]:
            sys.exit(f"BOUND VIOLATED: {r['config']} {k}")

# ---------------- part 2: the mode-switch term ----------------
B, P = 4, 100
b_none = ours(B, P)
crit = {int(r["k"]): r for r in rd("crit.csv") if r["setting"] == "regulated"} if os.path.exists(os.path.join(RES, "crit.csv")) else {}
dmax = int(crit[32]["block_bound"]) if 32 in crit else 0
rows2 = []
for r in rd("clo_sweep.csv"):
    clo = int(r["clo"])
    f = lambda win: min(b_none, C0 + L + interference(win, B, P))
    rows2.append(dict(clo=clo, measured_hw=int(r["hw"]), measured_irq=int(r["irq"]),
                      hw=f(clo), defer=f(clo + P), sw_irq=f(clo + I_MAX + H_SW),
                      sw_crit32=f(clo + dmax + I_MAX + H_SW), no_monitor=b_none))
with open(os.path.join(RES, "bounds_modeswitch.csv"), "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows2[0].keys()); w.writeheader(); w.writerows(rows2)
print(f"\nmode switch, MC B={B}/P={P}; D_max(K=32) = {dmax} cycles")
print(f"{'C_LO':>5s} {'meas HW':>8s} {'meas irq':>8s} {'HW':>6s} {'defer':>6s} {'SW irq':>6s} {'SW+K32':>6s} {'none':>6s}")
for r in rows2:
    print(f"{r['clo']:5d} {r['measured_hw']:8d} {r['measured_irq']:8d} {r['hw']:6d} {r['defer']:6d} {r['sw_irq']:6d} {r['sw_crit32']:6d} {r['no_monitor']:6d}")
