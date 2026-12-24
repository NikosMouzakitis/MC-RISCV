#!/usr/bin/env python3
"""predict_eval.py -- offline comparison of lookahead predictors, per instruction.

Input: the commit trace of a run (tb +COMMIT=file: pc instr rd value), the
program image. For every retired instruction i we ask: may the arbiter be sure
that instructions i .. i+W-1 make no shared access?

  oracle : the W instructions actually executed make no shared access
  V1     : (hardware today) the W straight-line instructions are OP/OP-IMM/LUI/AUIPC
  REG    : V1, plus a load/store is allowed when its base register is not
           written by an earlier instruction of the window and its current
           value is a safe base (see safe_base: base+imm12 cannot be shared)
  BR     : V1, plus branches/jal: follow both successors (static targets)
  REG+BR : both
  REG+BR+RA : also jalr through ra (x1) only, when ra is not written in the window
  REG+BR+JR : also jalr when its base register is not written in the window
           (target = current register value + imm)
A register is a safe base if its value is below 0x1000_0000 - (W+1)*2048:
then base + imm12, even after W-1 addi steps, cannot reach 0x2xxx_xxxx.
All predictors here are sound by construction; the script checks it.

usage: python3 scripts/predict_eval.py <hex> <commit trace> [W]
"""
import sys
from functools import lru_cache

hexf, trf = sys.argv[1], sys.argv[2]
W = int(sys.argv[3]) if len(sys.argv) > 3 else 4

mem = {}
for i, l in enumerate(x.strip() for x in open(hexf) if x.strip()):
    mem[4 * i] = int(l, 16)

def sx(v, b):
    return v - (1 << b) if v >> (b - 1) & 1 else v

def dec(ins):
    op = ins & 0x7F
    rd, rs1 = (ins >> 7) & 31, (ins >> 15) & 31
    if op in (0x33, 0x13, 0x37, 0x17):
        return ("alu", rd, rs1, 0)
    if op == 0x03:
        return ("mem", rd, rs1, sx(ins >> 20, 12))
    if op == 0x23:
        return ("mem", 0, rs1, sx(((ins >> 25) << 5) | ((ins >> 7) & 31), 12))
    if op == 0x63:
        return ("br", 0, rs1, sx(((ins >> 31) << 12) | (((ins >> 7) & 1) << 11) |
                                 (((ins >> 25) & 63) << 5) | (((ins >> 8) & 15) << 1), 13))
    if op == 0x6F:
        return ("jal", rd, 0, sx(((ins >> 31) << 20) | (((ins >> 12) & 255) << 12) |
                                 (((ins >> 20) & 1) << 11) | (((ins >> 21) & 1023) << 1), 21))
    return ("bad", 0, 0, 0)          # jalr, csr, system, fence: unknown flow

@lru_cache(maxsize=None)
def D(pc):
    return dec(mem.get(pc, 0))

MARGIN = (W + 1) * 2048               # room for W addi steps + the final imm12

def is_shared(a):                     # core_port: only 0x2xxx_xxxx goes to the bus
    return (a >> 28) == 2

def safe_base(v):
    """v + any drift of +-MARGIN stays below 0x1000_0000 (it may wrap below 0,
    to 0xFFFF_xxxx, which is not shared either)"""
    return v < 0x10000000 - MARGIN

def quiet(pc, regs_local, use_reg, use_br, regs=None, use_jr=False):
    """explore all paths of length W from pc. regs_local: bitmask of registers
    whose current value is a safe local base (the hardware shadow bits)"""
    def go(pc, d, safe, written):
        if d == 0:
            return True
        ins = mem.get(pc, 0)
        k, rd, rs1, imm = D(pc)
        op, f3 = ins & 0x7F, (ins >> 12) & 7
        rd_safe = False
        if k == "alu":
            nxt = [pc + 4]
            if use_reg and op == 0x13 and f3 == 0 and (safe >> rs1) & 1:
                rd_safe = True                          # addi from a safe base
            if use_reg and op == 0x37 and safe_base(ins & 0xFFFFF000):
                rd_safe = True                          # lui of a local address
        elif k == "mem":
            if not use_reg or not (safe >> rs1) & 1:
                return False
            nxt = [pc + 4]
        elif k == "br" and use_br:
            nxt = [pc + 4, pc + imm]
        elif k == "jal" and use_br:
            nxt = [pc + imm]
        elif op == 0x67 and use_jr and not (written >> ((ins >> 15) & 31)) & 1 \
                and (use_jr == 2 or (ins >> 15) & 31 == 1):
            rs1, rd = (ins >> 15) & 31, (ins >> 7) & 31
            nxt = [(regs[rs1] + sx(ins >> 20, 12)) & 0xFFFFFFFE]   # value read now
        else:
            return False
        if rd:
            safe = (safe | (1 << rd)) if rd_safe else (safe & ~(1 << rd))
            written |= 1 << rd
        return all(go(n, d - 1, safe, written) for n in nxt)
    return go(pc, W, regs_local, 0)

# replay the trace: register values and the actual shared accesses
regs = [0] * 32
recs = []
for line in open(trf):
    p, ins, rd, val = line.split()
    p, ins, rd, val = int(p, 16), int(ins, 16), int(rd), int(val, 16)
    k, _, rs1, imm = dec(ins)
    shared = k == "mem" and is_shared((regs[rs1] + imm) & 0xFFFFFFFF)
    loc = 0
    for r in range(1, 32):
        if safe_base(regs[r]):
            loc |= 1 << r
    recs.append((p, shared, loc, tuple(regs)))
    if rd:
        regs[rd] = val

n = len(recs)
sh = [r[1] for r in recs]
# oracle: no shared access among i .. i+W-1
nxt_shared = [0] * (n + 1)
cnt = 0
oracle = 0
win = sum(sh[:W])
VARIANTS = (("V1", 0, 0, 0), ("REG", 1, 0, 0), ("BR", 0, 1, 0), ("REG+BR", 1, 1, 0), ("REG+BR+RA", 1, 1, 1), ("REG+BR+JR", 1, 1, 2))
res = dict.fromkeys(["oracle"] + [v[0] for v in VARIANTS], 0)
for i in range(n - W):
    o = win == 0
    res["oracle"] += o
    p, _, loc, rv = recs[i]
    for name, ur, ub, uj in VARIANTS:
        q = quiet(p, loc, ur, ub, rv, uj)
        res[name] += q
        if q and not o:
            print(f"UNSOUND {name} at instruction {i} pc {p:08x}")
            sys.exit(1)
    win += sh[i + W] - sh[i]
m = n - W
print(" ".join(f"{k}={100 * v / m:.1f}" for k, v in res.items()), f"instr={m}")
