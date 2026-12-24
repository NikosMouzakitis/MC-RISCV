#!/usr/bin/env python3
"""lookahead.py -- how often could the arbiter KNOW that the HI core will not
request the shared bus in the next L+1 cycles?

An LO access granted at cycle t holds the bus for cycles t..t+L. It cannot
delay the HI core if the HI core makes no shared request in that window
("safe window"). Such an LO access would cost the HI job nothing, so it need
not be charged to the interference credit.

Input: a per-cycle trace of a HI job run alone (tb +PCTRACE=...) and the
program image. For every cycle we compare:
  oracle : the HI core really makes no request in t..t+L (upper bound)
  V1     : the next L+1 instructions in straight-line order contain no
           load/store and no control transfer
  V2     : as V1, but follow both paths of conditional branches and the
           target of jal (PC-relative, known at decode); jalr/mret = unsafe
  V3     : as V2, and loads/stores whose base register is sp (x2) count as
           local (stack in the private RAM; relies on the ABI)
A predictor is SOUND if it never calls a cycle safe that the oracle does not.
Every load/store with another base register is assumed shared, because its
address is only known when it executes.

We also count "free LO grants": scanning the job, grant an LO access at each
safe cycle when the bus is free (one access per L cycles).

usage: python3 scripts/lookahead.py build/pctrace.csv sw/hi_task.hex [L ...]
"""
import csv, sys

trace_f, hex_f = sys.argv[1], sys.argv[2]
LS = [int(x) for x in sys.argv[3:]] or [1, 2, 4, 8, 16]

mem = {}
with open(hex_f) as f:
    for i, line in enumerate(l.strip() for l in f if l.strip()):
        mem[4 * i] = int(line, 16)

rows = list(csv.DictReader(open(trace_f)))
pc = [int(r["pc"], 16) for r in rows]
first = [r["first"] == "1" for r in rows]
req = [r["hi_req"] == "1" for r in rows]
T = len(rows)

def sx(v, bits):
    return v - (1 << bits) if v & (1 << (bits - 1)) else v

def kind(ins):
    op = ins & 0x7F
    rs1 = (ins >> 15) & 31
    if op in (0x03, 0x23):                      # load / store
        return ("mem", rs1)
    if op == 0x63:                              # branch
        imm = sx(((ins >> 31) & 1) << 12 | ((ins >> 7) & 1) << 11 |
                 ((ins >> 25) & 0x3F) << 5 | ((ins >> 8) & 0xF) << 1, 13)
        return ("br", imm)
    if op == 0x6F:                              # jal
        imm = sx(((ins >> 31) & 1) << 20 | ((ins >> 12) & 0xFF) << 12 |
                 ((ins >> 20) & 1) << 11 | ((ins >> 21) & 0x3FF) << 1, 21)
        return ("jal", imm)
    if op == 0x67:
        return ("jalr", 0)
    if op == 0x73 and (ins >> 20) == 0x302 and ((ins >> 12) & 7) == 0:
        return ("jalr", 0)                      # mret: target in mepc
    return ("alu", 0)

def safe(p, n, variant):
    """no possible shared request in the next n instructions starting at p"""
    if n == 0:
        return True
    k, x = kind(mem.get(p, 0x13))
    if k == "mem":
        if variant == 3 and x == 2:
            return safe(p + 4, n - 1, variant)
        return False
    if k == "jalr":
        return False
    if k in ("br", "jal") and variant == 1:
        return False
    if k == "br":
        return safe(p + 4, n - 1, variant) and safe(p + x, n - 1, variant)
    if k == "jal":
        return safe(p + x, n - 1, variant)
    return safe(p + 4, n - 1, variant)

print(f"{T} cycles in HI jobs, {sum(1 for i in range(T) if req[i] and (i == 0 or not req[i-1]))} shared requests")
print(f"{'L':>3s} {'oracle':>8s} {'V1':>8s} {'V2':>8s} {'V3':>8s}   free LO grants: {'oracle':>7s} {'V1':>6s} {'V2':>6s} {'V3':>6s}")
for L in LS:
    orc = [not any(req[t:t + L + 1]) and t + L < T for t in range(T)]
    res = {}
    for v in (1, 2, 3):
        # in a stalled cycle the current instruction already counts; start at it either way
        res[v] = [safe(pc[t], L + 1, v) and not req[t] for t in range(T)]
        bad = sum(1 for t in range(T) if res[v][t] and not orc[t])
        if bad:
            print(f"  V{v} UNSOUND at L={L}: {bad} cycles predicted safe but HI requests")
    def grants(ok):
        g, t = 0, 0
        while t < T:
            if ok[t]:
                g += 1; t += L
            else:
                t += 1
        return g
    pct = lambda a: f"{100 * sum(a) / T:7.1f}%"
    print(f"{L:3d} {pct(orc)} {pct(res[1])} {pct(res[2])} {pct(res[3])}   "
          f"{'':15s}{grants(orc):7d} {grants(res[1]):6d} {grants(res[2]):6d} {grants(res[3]):6d}")
