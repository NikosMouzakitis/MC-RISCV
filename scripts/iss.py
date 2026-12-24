#!/usr/bin/env python3
"""iss.py -- a small RV32IM reference simulator, compared in lockstep with the
core's commit trace (tb +COMMIT=file). Stops at the first instruction whose
next PC or written register value differs from the reference.

usage: python3 scripts/iss.py <program.hex> <commit trace> [max instructions] [--irq <handler addr>]
                                                                        [--vec <mtvec base>]

--irq: interrupts (and ecall, which traps to the same handler). The core takes an interrupt in the first cycle of an
instruction and cancels it; the trace still lists that cancelled instruction,
right before the handler's first instruction. So a line followed by the
handler address (where the reference would not go) is a cancelled instruction:
the reference does not execute it and takes the interrupt there (mepc := its
PC); mret returns to mepc. An ecall traps there too (mepc := its PC). CSR writes
to mepc are modelled (an RTOS saves mepc and restores it, +4 after an ecall,
before mret); reads of mepc are checked. Everything else is still checked.

Values the reference cannot know are taken from the trace: CSR reads (mcycle,
...) and loads from MMIO (0x1xxx_xxxx). Memory: local RAM from the hex image (the rest NOP,
like the tb),
shared memory at 0x2000_0000.

--vec (Ibex, vectored mtvec; RVFI trace): an interrupt enters the timer slot
base + 0x1C and the interrupted instruction is not listed, so a trace line at
the slot where the reference is elsewhere is an interrupt (mepc := the
reference's PC); an ecall retires and traps to base. Run the core with +LO=0 (no LO traffic).
"""
import sys

IRQ = None
EXC = None                              # --vec: Ibex, vectored mtvec
if "--irq" in sys.argv:
    i = sys.argv.index("--irq"); IRQ = int(sys.argv[i + 1], 0); del sys.argv[i:i + 2]
if "--vec" in sys.argv:
    i = sys.argv.index("--vec"); EXC = int(sys.argv[i + 1], 0); IRQ = EXC + 0x1C; del sys.argv[i:i + 2]
hexf, trf = sys.argv[1], sys.argv[2]
MAXN = int(sys.argv[3]) if len(sys.argv) > 3 else 10**12
mepc = 0
irqs = 0
M32 = 0xFFFFFFFF

mem = bytearray(b"\x13\x00\x00\x00" * (32768))  # local RAM 0x0000_0000, filled with NOP like the tb
shm = bytearray(256 * 1024)            # shared 0x2000_0000
with open(hexf) as f:
    for i, l in enumerate(x.strip() for x in f if x.strip()):
        mem[4 * i:4 * i + 4] = int(l, 16).to_bytes(4, "little")

def region(a):
    if a < len(mem):
        return mem, a
    if 0x20000000 <= a < 0x20000000 + len(shm):
        return shm, a - 0x20000000
    return None, a

def ld(a, n):
    buf, o = region(a)
    if buf is None:
        return None                     # MMIO: take the value from the trace
    return int.from_bytes(buf[o:o + n], "little")

def st(a, v, n):
    buf, o = region(a)
    if buf is not None:
        buf[o:o + n] = (v & ((1 << (8 * n)) - 1)).to_bytes(n, "little")

def sx(v, b):
    v &= (1 << b) - 1
    return v - (1 << b) if v >> (b - 1) else v

x = [0] * 32
pc = 0
n = 0
def s32(v):
    return sx(v, 32)

def lines():
    with open(trf) as f:
        prev = None
        for line in f:
            cur = line.split()
            cur = (int(cur[0], 16), int(cur[1], 16), int(cur[2]), int(cur[3], 16))
            if prev is not None:
                yield prev, cur
            prev = cur
        if prev is not None:
            yield prev, None

if True:
    for (tpc, tins, trd, tval), nxt in lines():
        if EXC is not None and tpc == IRQ and pc != IRQ:
            mepc, pc, irqs = pc, IRQ, irqs + 1  # Ibex: the interrupted instruction is not listed
        elif EXC is None and IRQ is not None and nxt is not None and nxt[0] == IRQ and tpc == pc and pc != IRQ:
            ins = ld(pc, 4)
            jal_to_irq = (ins & 0x7F) == 0x6F and (pc + sx(((ins >> 31) << 20) | (((ins >> 12) & 255) << 12) |
                          (((ins >> 20) & 1) << 11) | (((ins >> 21) & 1023) << 1), 21)) & M32 == IRQ
            if ins == 0x00000073:               # ecall: a synchronous trap, not a cancellation
                mepc, pc, n = pc, IRQ, n + 1
                continue
            if not jal_to_irq:                  # cancelled by an interrupt
                if trd != 0:
                    print(f"MISMATCH at instruction {n}: cancelled instruction at {pc:08x} writes x{trd}")
                    sys.exit(1)
                mepc, pc, irqs = pc, IRQ, irqs + 1
                continue
        if tpc != pc:
            print(f"MISMATCH at instruction {n}: core pc {tpc:08x}, reference pc {pc:08x}")
            sys.exit(1)
        ins = ld(pc, 4)
        if ins != tins:
            print(f"MISMATCH at instruction {n}: fetched {tins:08x}, memory holds {ins:08x} at {pc:08x}")
            sys.exit(1)
        op, rd, f3 = ins & 0x7F, (ins >> 7) & 31, (ins >> 12) & 7
        rs1, rs2, f7 = (ins >> 15) & 31, (ins >> 20) & 31, ins >> 25
        a, b = x[rs1], x[rs2]
        immi = sx(ins >> 20, 12)
        imms = sx(((ins >> 25) << 5) | ((ins >> 7) & 31), 12)
        immb = sx(((ins >> 31) << 12) | (((ins >> 7) & 1) << 11) | (((ins >> 25) & 63) << 5) | (((ins >> 8) & 15) << 1), 13)
        immu = ins & 0xFFFFF000
        immj = sx(((ins >> 31) << 20) | (((ins >> 12) & 255) << 12) | (((ins >> 20) & 1) << 11) | (((ins >> 21) & 1023) << 1), 21)
        npc, wr, val = (pc + 4) & M32, False, 0
        if op == 0x37: wr, val = True, immu
        elif op == 0x17: wr, val = True, (pc + immu) & M32
        elif op == 0x6F: wr, val, npc = True, (pc + 4) & M32, (pc + immj) & M32
        elif op == 0x67: wr, val, npc = True, (pc + 4) & M32, ((a + immi) & M32) & ~1
        elif op == 0x63:
            t = {0: a == b, 1: a != b, 4: s32(a) < s32(b), 5: s32(a) >= s32(b), 6: a < b, 7: a >= b}[f3]
            if t: npc = (pc + immb) & M32
        elif op == 0x03:
            addr = (a + immi) & M32
            n_ = {0: 1, 1: 2, 2: 4, 4: 1, 5: 2}[f3]
            v = ld(addr, n_)
            if v is None: v = tval
            elif f3 == 0: v = sx(v, 8) & M32
            elif f3 == 1: v = sx(v, 16) & M32
            wr, val = True, v
        elif op == 0x23:
            addr = (a + imms) & M32
            st(addr, b, {0: 1, 1: 2, 2: 4}[f3])
        elif op == 0x13:
            sh = (ins >> 20) & 31
            val = {0: a + immi, 2: int(s32(a) < immi), 3: int(a < (immi & M32)), 4: a ^ (immi & M32),
                   6: a | (immi & M32), 7: a & (immi & M32), 1: a << sh,
                   5: (s32(a) >> sh) if (ins >> 30) & 1 else (a >> sh)}[f3] & M32
            wr = True
        elif op == 0x33:
            if f7 == 1:
                sa, sb = s32(a), s32(b)
                if f3 == 0: val = a * b
                elif f3 == 1: val = (sa * sb) >> 32
                elif f3 == 2: val = (sa * b) >> 32
                elif f3 == 3: val = (a * b) >> 32
                elif f3 == 4: val = -1 if b == 0 else (sa if (sa == -2**31 and sb == -1) else int(abs(sa) // abs(sb)) * (1 if (sa < 0) == (sb < 0) else -1))
                elif f3 == 5: val = M32 if b == 0 else a // b
                elif f3 == 6: val = sa if b == 0 else (0 if (sa == -2**31 and sb == -1) else sa - int(abs(sa) // abs(sb)) * (1 if (sa < 0) == (sb < 0) else -1) * sb)
                elif f3 == 7: val = a if b == 0 else a % b
            else:
                sh = b & 31
                val = {0: (a - b) if f7 == 0x20 else (a + b), 1: a << sh, 2: int(s32(a) < s32(b)), 3: int(a < b),
                       4: a ^ b, 5: (s32(a) >> sh) if f7 == 0x20 else (a >> sh), 6: a | b, 7: a & b}[f3]
            val &= M32
            wr = True
        elif op == 0x73:
            if ins == 0x30200073:
                npc = mepc                      # mret
            elif ins == 0x00000073 and EXC is not None:
                mepc, npc = pc, EXC             # Ibex: ecall retires, then the exception slot
            if f3 != 0:
                wr, val = True, tval            # CSR read: trust the core (mcycle etc.)
                if (ins >> 20) == 0x341:        # mepc is the reference's own (an RTOS
                    src = rs1 if f3 >= 5 else a  #  restores it before mret)
                    old = mepc
                    mepc = {1: src, 2: old | src, 3: old & ~src}[f3 & 3] & M32 \
                        if (f3 & 3) == 1 or rs1 != 0 else old
                    if rd != 0 and tval != old:
                        print(f"MISMATCH at instruction {n}, pc {pc:08x}: core reads mepc={tval:08x}, reference {old:08x}")
                        sys.exit(1)
        elif op == 0x0F:
            pass                                # fence
        else:
            print(f"instruction {n}: unknown opcode {ins:08x} at {pc:08x}")
        if wr and rd != 0:
            if trd != rd or tval != val:
                print(f"MISMATCH at instruction {n}, pc {pc:08x}, instr {ins:08x}: "
                      f"core writes x{trd}={tval:08x}, reference x{rd}={val:08x}  (rs1 x{rs1}={a:08x}, rs2 x{rs2}={b:08x})")
                sys.exit(1)
            x[rd] = val
        elif trd != 0:
            print(f"MISMATCH at instruction {n}, pc {pc:08x}: core writes x{trd} but reference writes nothing")
            sys.exit(1)
        pc = npc
        n += 1
        if n >= MAXN:
            break
print(f"{n} instructions match the reference" + (f" ({irqs} interrupts)" if IRQ is not None else ""))
