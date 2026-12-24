#!/usr/bin/env python3
"""side_table.py -- link-time lookahead side table for the MC-RISCV HI core (LA-ST).

usage: python3 scripts/side_table.py <elf> <hex> <out.hex> [W] [--handler sym] [--trace commit.txt]

For every instruction word at address pc the tool writes one 33-bit entry:
  bit 32     q    : the next W instructions from pc CAN be quiet (no path ends
                    in an unknown instruction or a certain shared access)
  bits 31..0 mask : the registers whose value at pc must be a "safe local
                    pointer" (< 0x1000_0000 - (W+1)*2048) for every path to be
                    quiet
  bit 33     qi   : (only with --handler) the window stays quiet even if an
                    interrupt is taken before any of its instructions, see below
The hardware (rtl/lookahead_st.v) only checks, every cycle,
  hi_quiet = ~irq_en & q[pc] & ((mask[pc] & ~safe) == 0)
where safe[] is the one-bit-per-register shadow already kept for lookahead2.

The analysis explores every path of W instructions from pc. Each register is
tracked symbolically as
  ("R", r)  : the value register r had at pc, plus a small offset (addi/mv)
  ("C", v)  : a constant known at link time (lui, auipc, jal link, x0, addi)
  None      : unknown
A load/store is quiet when its base is ("C", v) with v+imm not in 0x2xxx_xxxx,
or ("R", r) -- then r joins the mask. Anything else fails the path.

Control flow: branches follow both successors, jal its target. A call (jal
ra) pushes its return address; ret then goes there. A ret with the original
ra (("R", 1), i.e. the function returns to its caller) goes to every return
site of the activations that can be at the start of the window (rsites below:
from the control flow, not from the symbols). This relies on the ABI (a function returns to
its caller). Programs with an indirect call (jalr with a link register) get no
such returns: the return sites are not known. CSR, SYSTEM, FENCE and other
indirect jumps fail the path.

Interrupts (--handler sym, the trap handler in mtvec, direct mode): an
interrupt taken before instruction k of the window cancels it and runs the
handler; the cycles of the window are then k window instructions + handler
instructions (the core clears MIE on entry). This is quiet when
  * the handler's own window is quiet: its entry h (q, mask_h) -- the
    hardware reads entry h too and checks mask_h against the safe bits
    NOW, and
  * every register r of mask_h still holds its value of now (("R", r), with
    addi offsets) or a safe constant at every k of every path: bit qi.
The offsets of the window prefix and of the handler add up, so the safe limit
for this case is 0x1000_0000 - (2W+2)*2048 (the hardware keeps a second
safe-bit vector with this limit).

--trace replays a commit trace (tb +COMMIT) and checks per instruction that
"table quiet" implies "really quiet" (no shared access in the next W
instructions). It prints the coverage against that oracle.
"""
import subprocess, sys
from functools import lru_cache

args = [a for a in sys.argv[1:] if not a.startswith("--")]
TRACE = sys.argv[sys.argv.index("--trace") + 1] if "--trace" in sys.argv else None
HANDLER = sys.argv[sys.argv.index("--handler") + 1] if "--handler" in sys.argv else None
# fault injection: claim the handler quiet without analysing it
MUTANT_HANDLER = "--mutant-handler-quiet" in sys.argv
for a in (TRACE, HANDLER):
    if a:
        args.remove(a)
elf, hexf, outf = args[:3]
W = int(args[3]) if len(args) > 3 else 4
LIMIT = 0x10000000 - (W + 1) * 2048
LIMIT_IRQ = 0x10000000 - (2 * W + 2) * 2048
M32 = 0xFFFFFFFF

def in_shared(a):
    return a >> 28 == 2

def irq_const_safe(v):
    """qi rule: a constant in a handler-mask register is safe for window + handler"""
    return v < LIMIT_IRQ

def reg_safe(v):
    """run-time check of a mask register (the hardware's per-register bit)"""
    return v < LIMIT

mem = [int(l, 16) for l in (x.strip() for x in open(hexf)) if l]

# ---- function symbols: entry -> (start, end) ----
syms = {}
named = {}
code_end = None
for line in subprocess.run(["riscv64-unknown-elf-nm", "-S", "--defined-only", "-n", elf],
                           capture_output=True, text=True, check=True).stdout.splitlines():
    f = line.split()
    named[f[-1]] = int(f[0], 16)
    if f[-1] == "_code_end":
        code_end = int(f[0], 16)
    if len(f) == 4 and f[2] in "TtWw":
        syms.setdefault(int(f[0], 16), int(f[0], 16) + int(f[1], 16))
    elif len(f) == 3 and f[1] in "Tt":
        syms.setdefault(int(f[0], 16), None)
assert code_end is not None, "no _code_end symbol"
starts = sorted(syms)
ends = {s: (syms[s] or (starts[i + 1] if i + 1 < len(starts) else code_end))
        for i, s in enumerate(starts)}

def func_of(pc):
    best = None
    for s in starts:
        if s <= pc < ends[s]:
            best = s
    return best

def sx(v, b):
    v &= (1 << b) - 1
    return v - (1 << b) if v >> (b - 1) & 1 else v

def word(pc):
    i = pc >> 2
    return mem[i] if 0 <= pc < code_end and i < len(mem) else 0

def imm_j(ins):
    return sx(((ins >> 31) << 20) | (((ins >> 12) & 255) << 12) |
              (((ins >> 20) & 1) << 11) | (((ins >> 21) & 1023) << 1), 21)

def imm_b(ins):
    return sx(((ins >> 31) << 12) | (((ins >> 7) & 1) << 11) |
              (((ins >> 25) & 63) << 5) | (((ins >> 8) & 15) << 1), 13)

# ---- return sites: where may a ret lead, from each instruction? ----
# From the control flow alone, not from symbols (labels inside a function, functions that fall
# or branch into another one, shared tails): every call "jal ra, t" starts an activation at t
# with the return site pc + 4; the activation reaches what follows by falling through, branches
# and jumps, and continues behind the calls it makes. rsites[pc] = the return sites of all
# activations that can be at pc. A jump whose target is not known (switch tables) may lead to
# every instruction of its function (symbol range). Indirect calls: nothing is known.
indirect = False
direct = {}                              # call target -> return sites
for pc in range(0, code_end, 4):
    ins, op, rd = word(pc), word(pc) & 0x7F, (word(pc) >> 7) & 31
    if op == 0x6F and rd == 1:
        direct.setdefault((pc + imm_j(ins)) & M32, set()).add(pc + 4)
    elif op == 0x67 and rd != 0:
        indirect = True

def succ(pc):
    """where the same activation can go on after pc"""
    ins, op, rd = word(pc), word(pc) & 0x7F, (word(pc) >> 7) & 31
    if op == 0x6F:
        t = (pc + imm_j(ins)) & M32
        return [pc + 4] if rd == 1 else [t] if rd == 0 else [t, pc + 4]
    if op == 0x67:
        if (ins >> 15) & 31 == 1 and rd == 0:
            return []                                              # ret
        f = func_of(pc)
        return list(range(f, ends[f], 4)) if f is not None else []
    if op == 0x63:
        return [pc + 4, (pc + imm_b(ins)) & M32]
    return [pc + 4]

rsites = {}
if not indirect:
    for t0, rs in direct.items():
        seen, todo = {t0}, [t0]
        while todo:
            p0 = todo.pop()
            rsites.setdefault(p0, set()).update(rs)
            for n0 in succ(p0):
                if n0 not in seen and 0 <= n0 < code_end:
                    seen.add(n0); todo.append(n0)

# ---- path exploration ----
FAIL = None
HM = 0                  # handler mask: registers the handler needs safe
irq_bad = False         # set when some window position breaks the qi rule

def step(pc, d, regs, stack, org):
    """returns the mask needed on all paths from here, or FAIL (d: what is left of the window)"""
    global irq_bad
    if d <= 0:
        return 0
    if HM:              # an interrupt may be taken before this instruction
        for r in range(32):
            if HM >> r & 1:
                v = regs[r]
                if not (v == ("R", r) or (v is not None and v[0] == "C" and irq_const_safe(v[1]))):
                    irq_bad = True
    ins = word(pc)
    op, rd, f3 = ins & 0x7F, (ins >> 7) & 31, (ins >> 12) & 7
    rs1 = (ins >> 15) & 31
    b = regs[rs1]
    mask = 0

    def wr(val):
        if rd == 0:
            return regs
        r = list(regs); r[rd] = val
        return tuple(r)

    def go(npc, nregs, nstack=stack, norg=org):
        return step(npc & M32, d - 1, nregs, nstack, norg)

    if op == 0x13:                                          # OP-IMM
        imm = sx(ins >> 20, 12)
        if f3 == 0 and b is not None:
            val = ("C", (b[1] + imm) & M32) if b[0] == "C" else b   # addi
        else:
            val = None
        return go(pc + 4, wr(val))
    if op == 0x33:                                          # OP
        return go(pc + 4, wr(None))
    if op == 0x37:                                          # LUI
        return go(pc + 4, wr(("C", ins & 0xFFFFF000)))
    if op == 0x17:                                          # AUIPC
        return go(pc + 4, wr(("C", (pc + (ins & 0xFFFFF000)) & M32)))
    if op in (0x03, 0x23):                                  # load / store
        imm = sx(ins >> 20, 12) if op == 0x03 else sx(((ins >> 25) << 5) | rd, 12)
        if b is None:
            return FAIL
        if b[0] == "C":
            if in_shared((b[1] + imm) & M32):
                return FAIL                                 # certain shared access
        else:
            mask = 1 << b[1]
        r = go(pc + 4, wr(None) if op == 0x03 else regs)
        return FAIL if r is FAIL else r | mask
    if op == 0x63:                                          # branch
        a = go(pc + 4, regs)
        if a is FAIL:
            return FAIL
        c = go(pc + imm_b(ins), regs)
        return FAIL if c is FAIL else a | c
    if op == 0x6F:                                          # jal
        t = (pc + imm_j(ins)) & M32
        nregs = wr(("C", pc + 4))
        if rd == 1:
            return go(t, nregs, stack + ((pc + 4, org),), t)
        return go(t, nregs)
    if op == 0x67:                                          # jalr
        imm = sx(ins >> 20, 12)
        if b is not None and b[0] == "C":                   # known target
            t = (b[1] + imm) & ~1 & M32
            if rd == 0 and rs1 == 1 and stack and stack[-1][0] == t:
                return go(t, regs, stack[:-1], stack[-1][1])
            if rd == 0 and t not in direct and func_of(t) == func_of(pc):
                return go(t, regs)                     # jump inside the function
            return FAIL
        if b == ("R", 1) and rd == 0 and rs1 == 1 and imm == 0 and not stack:
            sites = rsites.get(org)                         # return to the caller
            if not sites:
                return FAIL
            m = 0
            for s in sorted(sites):
                r = go(s, regs, (), s)
                if r is FAIL:
                    return FAIL
                m |= r
            return m
        return FAIL
    return FAIL                                             # CSR, SYSTEM, FENCE, unknown

ID = tuple([("C", 0)] + [("R", r) for r in range(1, 32)])
hq = False
if HANDLER:
    h = named[HANDLER]
    mh = 0 if MUTANT_HANDLER else step(h, W, ID, (), h)
    hq = mh is not FAIL
    HM = mh if hq else 0
table, qis = [], []
for pc in range(0, 4 * len(mem), 4):
    if pc >= code_end:
        table.append((0, 0)); qis.append(0)
        continue
    irq_bad = False
    m = step(pc, W, ID, (), pc)
    table.append((0, 0) if m is FAIL else (1, m))
    qis.append(int(hq and m is not FAIL and not irq_bad))

if HANDLER and MUTANT_HANDLER:
    table[named[HANDLER] >> 2] = (1, 0)     # fault injection: the handler's own entry lies too
with open(outf, "w") as f:
    for (q, m), qi in zip(table, qis):
        f.write(f"{(qi << 33) | (q << 32) | m:09x}\n")

ncode = code_end // 4
nq = sum(q for q, _ in table[:ncode])
regs_used = 0
for q, m in table[:ncode]:
    regs_used |= m
print(f"side_table: W={W} code {ncode} words, q=1 at {nq} ({100 * nq // max(ncode, 1)}%), "
      f"indirect calls: {'yes' if indirect else 'no'}, mask registers: "
      f"{[r for r in range(32) if regs_used >> r & 1]}")
if HANDLER:
    print(f"handler {HANDLER} at {named[HANDLER]:#x}: window {'quiet, mask ' + hex(HM) if hq else 'NOT quiet'}; "
          f"qi=1 at {sum(qis[:ncode])} of {nq} quiet entries")

if TRACE:
    regs = [0] * 32
    recs = []
    for line in open(TRACE):
        p, ins, rd, val = line.split()
        p, ins, rd, val = int(p, 16), int(ins, 16), int(rd), int(val, 16)
        op = ins & 0x7F
        shared = False
        if op in (0x03, 0x23):
            imm = sx(ins >> 20, 12) if op == 0x03 else sx(((ins >> 25) << 5) | ((ins >> 7) & 31), 12)
            shared = in_shared((regs[(ins >> 15) & 31] + imm) & M32)
        safe = sum(1 << r for r in range(32) if reg_safe(regs[r]))
        recs.append((p, shared, safe))
        if rd:
            regs[rd] = val
    n = len(recs)
    win = sum(r[1] for r in recs[:W])
    orc = st = 0
    for i in range(n - W):
        p, _, safe = recs[i]
        q, m = table[p >> 2]
        tq = q and not (m & ~safe)
        o = win == 0
        orc += o
        st += tq
        if tq and not o:
            print(f"UNSOUND at instruction {i} pc {p:08x}")
            sys.exit(1)
        win += recs[i + W][1] - recs[i][1]
    print(f"trace: {n - W} instructions, oracle {100 * orc / (n - W):.1f}%, "
          f"table {100 * st / (n - W):.1f}%  (sound)")
