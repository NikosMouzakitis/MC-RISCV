#!/usr/bin/env python3
"""jump_tables.py -- check of the assumption behind the return sites of side_table.py: every jump through a register that is not a
return stays in its function. For each such jump in the benchmark programs of the experiments it reads the jump table (absolute entries, or
relative to the table as in libgcc) and checks every entry. usage: python3 scripts/jump_tables.py  -> results/jump_tables.csv"""
import csv, re, subprocess, sys
T = "riscv64-unknown-elf-"
s = open("scripts/tacle_run.py").read(); EXCLUDE = eval(s[s.index("EXCLUDE = {") + 10:s.index("}", s.index("EXCLUDE = {")) + 1])      # the programs of the experiments
names = [r["name"] for r in csv.DictReader(open("build/tacle/build.csv")) if r["built"] == "1" and r["name"] not in EXCLUDE]
def out(*c): return subprocess.run(c, capture_output=True, text=True, check=True).stdout
rows, bad, calls = [], 0, 0
for n in names:
    e = f"build/tacle/{n}.elf"; code, cur, seq = {}, None, []
    for l in out(T + "objdump", "-d", "-M", "no-aliases", e).splitlines():
        if m := re.match(r"[0-9a-f]+ <(.*)>:", l): cur = m[1]
        if m := re.match(r"\s*([0-9a-f]+):\t[0-9a-f]+\s+(\S+)\t?(\S*)", l): code[int(m[1], 16)] = cur; seq.append((int(m[1], 16), m[2], m[3].split(","), cur))
    mem = {}
    for l in out(T + "objdump", "-s", e).splitlines():
        if m := re.match(r" ([0-9a-f]+) ((?:[0-9a-f]{8} ){1,4})", l):
            for i, w in enumerate(m[2].split()): mem.setdefault(int(m[1], 16) + 4 * i, int.from_bytes(bytes.fromhex(w), "little"))
    for k, (pc, op, a, fn) in enumerate(seq):
        if op != "jalr": continue
        if a[0] != "zero": calls += 1; continue
        if a[1] == "0(ra)": continue
        # backwards inside the function: the bases that were formed (lui/auipc + addi) and the last comparison with a constant
        base, bound, rel = None, None, seq[k - 1][1] == "add"
        for j in range(k - 1, -1, -1):
            p, o, b, f = seq[j]
            if f != fn: break
            if base is None and o == "addi" and seq[j - 1][1] in ("lui", "auipc") and seq[j - 1][2][0] == b[1]:
                hi = int(seq[j - 1][2][1], 16) << 12; base = (hi + (seq[j - 1][0] if seq[j - 1][1] == "auipc" else 0) + int(b[2])) & 0xFFFFFFFF
            if base is None and bound is None and o == "addi" and b[1] == "zero" and int(b[2]) >= 64: base = int(b[2])   # table at a small address
            if bound is None and o == "bltu":                    # bltu limit, index -> default
                for q in range(j - 1, max(j - 12, -1), -1):
                    if seq[q][1] == "addi" and seq[q][2][0] == b[0] and seq[q][2][1] == "zero": bound = int(seq[q][2][2]) + 1; break
            if bound is None and o == "andi": bound = int(b[2]) + 1    # index masked: x & 7
        if base is None or bound is None: rows.append((n, fn, f"{pc:x}", "?", 0, "NOT READ")); bad += 1; continue
        t = [(mem[base + 4 * i] + (base if rel else 0)) & 0xFFFFFFFF for i in range(bound)]
        ok = all(code.get(x) == fn for x in t); bad += not ok
        rows.append((n, fn, f"{pc:x}", "relative" if rel else "absolute", bound, "ok" if ok else "LEAVES"))
open("results/jump_tables.csv", "w").write("program,function,jump,entries_are,entries,result\n" + "".join(",".join(map(str, r)) + "\n" for r in rows))
print(*rows, sep="\n"); print(len(names), "programs,", len({r[0] for r in rows}), "with jumps,", len(rows), "jumps, indirect calls", calls, "| CHECK", "FAIL" if bad or calls else "OK"); sys.exit(bool(bad or calls))
