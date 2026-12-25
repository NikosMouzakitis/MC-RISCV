#!/usr/bin/env python3
"""la_fuzz.py -- random programs against the lookahead of the single-core platform.

usage: python3 scripts/la_fuzz.py <sc|ibex> <L> <programs> [first seed]     env JOBS (4), OUTSIDE=0: lookahead only inside the job
       MUT=short: the table is made for windows one instruction too short; MUT=handler: every
       handler counts as quiet (each must break promises)
The generator makes random RV32IM code with short
distances between accesses; pointers into the shared memory, around its start, around the limit
of a "safe" pointer, below address 0 and into the local RAM, changed by random offsets, copied,
loaded from memory; branches, loops, nested and tail calls, functions that fall into the next
one, mul/div, a timer interrupt at a random period whose handler uses no shared memory, uses it late, or stores
at once through a register (tp) that the program keeps changing,
sections with interrupts off.
Runs per program: alone; LA-ST (LAPRED 2), LA-ST+irq (3) and LA1 (0) as the only protection, LA2
too where its simulator exists; credit with a random X and LA-ST+irq; plain fixed priority. The
LO masters issue back-to-back accesses. Checked in every cycle by the testbench: quiet in cycle t
-> no HI request in t..t+L-1. Checked here: with lookahead alone the same cycles, result and
checksum of all retired instructions as alone; with the credit: waiting <= max(X - 1, L - 1),
and without interrupts job = alone + waiting and the same result (not the checksum: the program
reads its own duration at the end).
"""
import csv, os, random, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
CORE, L_, N, S0 = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]) if len(sys.argv) > 4 else 0
IBEX, MUT = CORE == "ibex", os.environ.get("MUT", "")
SIM = f"build/vl_l{'i' if IBEX else ''}/lat{L_}/tb"
OUT = os.environ.get("OUTSIDE", "1") == "1"                       # lookahead enforced outside the job too
if os.environ.get("SIMDIR"): SIM = SIM.replace("build/", os.environ["SIMDIR"] + "/", 1)
ACR = os.environ.get("AIPCR") == "1"                         # also AIP under the credit, without and with LA-ST+irq
SIM2 = f"build/vl{'_ibex' if IBEX else ''}/lat{L_}/tb"          # with LA2 (its tree of 2^L - 1 instructions)
B, T = f"build/fuzz1/{CORE}{L_}{MUT}", "riscv64-unknown-elf"
os.makedirs(B, exist_ok=True)
TMP = ["t0", "t1", "t2", "a1", "a2", "a3", "a4", "a5"]         # data
PTR = ["s2", "s3", "s4", "s5", "s6", "a6", "a7", "t3", "t4"]   # always an address whose +-0x400 harms nothing
LIM = 0x10000000 - (L_ + 1) * 2048


def gen(seed):
    R = random.Random(seed); o = []; lab = [0]; nf = R.randint(2, 6)
    dens = R.choice([.05, .12, .25, .5]); irq_mode = R.choice(["off", "quiet", "shared", "far", "tp", "tp"]); per = R.choice([97, 211, 503, 1009])
    def L(): lab[0] += 1; return f"L{lab[0]}"
    def ptr():                                                 # base: +-0x400 around it stays in mapped memory
        k = R.random()
        if k < .4: return R.choice([0x20000400, 0x20001000, 0x20008000, 0x2000f000, 0x2000fbc0])
        if k < .5: return R.choice([0x20000000, 0x1ffffc00, 0x1fffff00])               # around the start of the shared memory
        if k < .65: return LIM + R.choice([-0x1000, -0x804, -4, 0, 4, 0x800, 0x1000])   # around the limit of a safe pointer (unmapped)
        if k < .7: return 0x0ffffbc0                                                   # just below the devices (unmapped)
        return 0x18000 + 4 * R.randrange(0x400)
    def mem(p=None, shared=None):
        p = p or R.choice(PTR); off = R.randrange(-0x100, 0x100) * 4
        m = R.random(); r = R.choice(TMP)
        if m < .1: return f"lbu {r}, {off + R.randrange(4)}({p})"
        if m < .2: return f"sh {r}, {off + 2 * R.randrange(2)}({p})"
        return f"{R.choice(['lw', 'sw'])} {r}, {off}({p})"
    def alu():
        a, b, c = (R.choice(TMP) for _ in range(3)); k = R.random()
        if k < .1: return f"{R.choice(['mul', 'mulh', 'mulhu', 'mulhsu'])} {a}, {b}, {c}"
        if k < .16: return f"{R.choice(['div', 'rem', 'divu', 'remu'])} {a}, {b}, {R.choice([c, 'x0', 'x0'])}"
        if k < .5: return f"{R.choice(['add', 'sub', 'xor', 'or', 'and', 'sll', 'srl', 'slt'])} {a}, {b}, {c}"
        return f"addi {a}, {b}, {R.randrange(-2048, 2048)}" if k < .9 else f"lui {a}, {R.randrange(1 << 20)}"
    def newptr():
        p = R.choice(PTR); k = R.random()
        if irq_mode == "tp" and R.random() < .3: return [f"li tp, {R.choice([0x20000800, 0x20000c00, 0x1ae00]):#x}"]     # the handler's pointer
        if k < .5: return [f"li {p}, {ptr():#x}"]
        if k < .7: return [f"mv {p}, {R.choice(PTR)}"]
        if k < .85: return [f"lw {p}, {4 * R.randrange(16)}(s0)"]                       # a pointer from memory
        q = R.choice(PTR); d = R.randrange(1, 9) * 4                                    # there and back again
        return [f"addi {p}, {q}, {d}", mem(p), f"addi {p}, {p}, {-d}"]
    def block(n, depth, calls, f):
        for _ in range(n):
            k = R.random()
            if k < dens: o.append(mem())
            elif k < dens + .10: o.extend(newptr())
            elif k < dens + .13: a = 0x20000000 + 4 * R.randrange(0x3f00); o.extend([f"lui t5, {(a + 0x800) >> 12 & 0xfffff:#x}", f"{R.choice(['lw t0', 'sw t1'])}, {((a & 0xfff) ^ 0x800) - 0x800}(t5)"])
            elif k < dens + .145: o.extend([f"li t5, {4 * R.randrange(64)}", f"lw {R.choice(TMP)}, {-4 * R.randrange(65, 512)}(t5)"])   # wraps below 0 (unmapped)
            elif k < dens + .16: o.append(f"lw {R.choice(TMP)}, {R.choice([1, 2, 3, 5]) if IBEX else 4}(s0)")         # misaligned, local (Ibex)
            elif k < dens + .26:                                                        # forward branch, both arms live
                x = L(); o.append(f"{R.choice(['beq', 'bne', 'blt', 'bgeu'])} {R.choice(TMP)}, {R.choice(TMP)}, {x}")
                if depth < 3: block(R.randint(0, 5), depth + 1, calls, f)
                if R.random() < .4: y = L(); o.append(f"j {y}"); o.append(f"{x}:"); block(R.randint(0, 3), 3, [], f); x = y
                o.append(f"{x}:")
            elif k < dens + .30 and depth == 0:                                         # loop, counter in s1
                x = L(); o.append(f"li s1, {R.randint(2, 6)}"); o.append(f"{x}:"); block(R.randint(0, 6), 1, [], f); o.extend(["addi s1, s1, -1", f"bnez s1, {x}"])
            elif k < dens + .36 and calls: o.append(f"jal ra, f{R.choice(calls)}")
            elif k < dens + .38: o.extend(["csrci mstatus, 8", alu(), mem(), "csrsi mstatus, 8" if irq_mode != "off" else "nop"])
            else: o.append(alu())
    o += [".section .text.init,\"ax\"", ".globl _start", ".type _start,@function", "_start:", "la sp, 0x1f000", "la s0, ptab"]
    o += [f"li {p}, {ptr():#x}" for p in PTR] + [f"li {t}, {R.randrange(1 << 32):#x}" for t in TMP] + ["li tp, 0x20000800"]
    o += ["li t6, 0x12000000", "sw x0, 0(t6)"] + ["nop"] * (2 * L_ + 4)             # the job starts; an LO access in flight ends
    if irq_mode != "off":
        o += (["la t6, vec", "addi t6, t6, 1"] if IBEX else ["la t6, hnd"]) + ["csrw mtvec, t6", "li t6, 0x02004000", "sw x0, 4(t6)", f"li t5, {per}", "sw t5, 0(t6)", "li t5, 128", "csrw mie, t5", "csrsi mstatus, 8"]
    o += [f"li s11, {R.randint(20, 40)}", "main_loop:"]
    block(R.randint(15, 60), 0, list(range(nf)), None)
    o += ["addi s11, s11, -1", "beqz s11, 1f", "j main_loop", "1: csrci mstatus, 8", "xor a0, t0, t1", "xor a0, a0, t2", "xor a0, a0, a1", "xor a0, a0, a5", "li t6, 0x12000000", "sw x0, 4(t6)", "lw t5, 16(t6)", "li t6, 0x10000000", "sw t5, 8(t6)", "sw a0, 4(t6)", "j .", ".size _start, .-_start"]
    for f in range(nf):                                        # f calls only higher ones; the last may tail-call
        o += [f".globl f{f}", f".type f{f},@function", f"f{f}:"]; hi = list(range(f + 1, nf)); k = R.random()
        if hi and k < .5: o += ["addi sp, sp, -16", "sw ra, 12(sp)"]; block(R.randint(3, 15), 0 if R.random() < 0 else 1, hi, f); o += ["lw ra, 12(sp)", "addi sp, sp, 16", "ret"]
        elif hi and k < .75: block(R.randint(1, 8), 1, [], f); o += [f"j f{R.choice(hi)}"]
        elif hi and k < .85: block(R.randint(1, 8), 1, [], f)                            # falls into the next function
        elif hi and k < .92: block(R.randint(1, 6), 1, [], f); o += [f"beq t0, t1, f{R.choice(hi)}", f"j f{R.choice(hi)}"]
        else: block(R.randint(1, 12), 1, [], f); o += ["ret"]
        o += [f".size f{f}, .-f{f}"]
    if irq_mode != "off":
        o += [".balign 256", "vec: .rept 7", "j .", ".endr", ".globl vec_mti", "vec_mti: j hnd", ".rept 24", "j .", ".endr", ".globl hnd", ".type hnd,@function", "hnd:"] + (R.choice([[], ["nop"], ["nop", "nop"]]) + [f"sw x0, {4 * R.randrange(16)}(tp)"] if irq_mode == "tp" else []) + ["addi sp, sp, -32", "sw t5, 0(sp)", "sw t6, 4(sp)"]
        o += [{"quiet": "nop", "shared": "", "far": "nop\n" * R.randint(0, 9), "tp": ""}[irq_mode]] + ([f"li t6, 0x20000800", "lw t5, 0(t6)", "addi t5, t5, 1", "sw t5, 0(t6)"] if irq_mode in ("shared", "far") else [])
        o += ["li t6, 0x0200bff8", "lw t5, 0(t6)", f"addi t5, t5, {per}", "li t6, 0x02004000", "sw t5, 0(t6)", "lw t5, 0(sp)", "lw t6, 4(sp)", "addi sp, sp, 32", "mret", ".size hnd, .-hnd"]
    o += [".balign 4", "ptab:"] + [f".word {ptr():#x}" for _ in range(17)] + [".globl _code_end", "_code_end:"]
    return "\n".join(o) + "\n", irq_mode


def sh(c):
    r = subprocess.run(c, capture_output=True, text=True)
    if r.returncode: raise SystemExit(f"{' '.join(c)}: {(r.stdout + r.stderr)[-400:]}")


def one(seed):
    b = f"{B}/p{seed}"; src, irq = gen(seed); open(b + ".s", "w").write(src)
    sh([f"{T}-gcc", "-march=rv32im_zicsr", "-mabi=ilp32", "-nostdlib", "-nostartfiles", "-Wl,-Ttext=0", "-Wl,--no-warn-rwx-segments", "-o", b + ".elf", b + ".s"])
    sh([f"{T}-objcopy", "-O", "binary", b + ".elf", b + ".bin"]); sh([sys.executable, "scripts/bin2hex.py", b + ".bin", b + ".hex"])
    sh([sys.executable, "scripts/side_table.py", b + ".elf", b + ".hex", b + ".st", str(L_ - (MUT == "short"))] + (["--handler", "vec_mti" if IBEX else "hnd"] if irq != "off" else [])
       + (["--mutant-handler-quiet"] if MUT == "handler" and irq != "off" else []))
    X = random.Random(~seed).choice([0, 3, L_ + 1, 40, 200, 1000])
    LA = ["+POLICY=2", "+BUDGET=0", "+PERIOD=0", "+BMCFG=12"]
    P = {"alone": ["+LO=0", "+LAPRED=3"], "st": LA + ["+CREDIT=0", "+LAPRED=2"], "irq": LA + ["+CREDIT=0", "+LAPRED=3"], "la1": LA + ["+CREDIT=0", "+LAPRED=0"],
         "credit": LA + [f"+CREDIT={X}", "+LAPRED=3"], "fp": ["+POLICY=1"]}
    if OUT:
        for p in ("st", "irq", "la1"): P[p] = P[p] + ["+LAOUT=1"]
    if ACR:
        for j in (1, 2): P[f"acr{j}"] = P["credit"] + ["+AIP=2", f"+AIPM={L_ + 1}", "+PRED=16", f"+AIPCR={j}"]
    if os.path.exists(SIM2) and L_ <= 4 and not OUT: P["la2"] = LA + ["+CREDIT=0", "+LAPRED=1"]
    r = {}
    for p, a in P.items():
        o = subprocess.run([SIM2 if p == "la2" else SIM, f"+HEX={b}.hex", f"+STAB={b}.st", "+MAXCYC=3000000", *a], capture_output=True, text=True, errors="replace").stdout
        r[p] = dict(re.findall(r"(\w+)=(\w+)", next(l for l in o.splitlines() if l.startswith("RESULT"))))
    a = r["alone"]; why = []; I = lambda p, k: int(r[p][k])
    for p in r:
        if r[p]["halted"] != "1" or r[p]["jobs"] != "1": why.append(f"{p} did not end")
        if I(p, "unsound"): why.append(f"{p} broken promise {r[p]['unsound']}")
        if p in ("st", "irq", "la1", "la2") and any(r[p][k] != a[k] for k in ("cycles", "job_max", "exit", "crc", "irqs")): why.append(f"{p} not as alone: {r[p]['job_max']} / {a['job_max']}")
    CR = [p for p in ("credit", "acr1", "acr2") if p in r]
    for p in CR:
        if I(p, "stall_max") > max(X - 1, L_ - 1): why.append(f"{p} {X}: waited {r[p]['stall_max']}")
    for p in CR + ["fp"]:
        if irq == "off" and (I(p, "job_max") != I("alone", "job_max") + I(p, "stall_max") or r[p]["exit"] != a["exit"]): why.append(f"{p}: job is not alone + waiting")
    if not why:
        for e in ("s", "elf", "bin", "hex", "st"): os.remove(f"{b}.{e}")
    return seed, irq, why, I("alone", "job_max"), I("alone", "job_acc_in"), I("alone", "quiet_pct"), I("irq", "lo_job"), I("fp", "stall_max") > 0, I("alone", "irqs")


if __name__ == "__main__":
    with ThreadPoolExecutor(int(os.environ.get("JOBS", "4"))) as ex: R = list(ex.map(one, range(S0, S0 + N)))
    bad = [r for r in R if r[2]]
    for r in bad[:6]: print("BAD", r[:3])
    row = dict(core=CORE, L=L_, mutant=MUT, seed0=S0, programs=N, cycles=sum(r[3] for r in R), accesses=sum(r[4] for r in R), interrupts=sum(r[8] for r in R), quiet_pct=round(sum(r[5] for r in R) / N), lo_accesses=sum(r[6] for r in R),
               fp_delays=sum(r[7] for r in R), with_irq=sum(r[1] != "off" for r in R), failed=len(bad), broken=sum("broken" in " ".join(r[2]) for r in bad))
    os.makedirs("results", exist_ok=True); f = f"results/fuzz{'_acr' if ACR else '' if OUT else '_inside'}.csv"
    old = [r for r in csv.DictReader(open(f))] if os.path.exists(f) else []
    old = [r for r in old if (r["core"], r["L"], r["mutant"], r["seed0"]) != (CORE, str(L_), MUT, str(S0))] + [row]
    with open(f, "w", newline="") as h: w = csv.DictWriter(h, fieldnames=row.keys()); w.writeheader(); w.writerows(old)
    print(row); print("CHECK", "OK" if (not bad) != bool(MUT) else "FAIL")
