#!/usr/bin/env python3
"""tacle_build.py -- compile TACLeBench programs for the MC-RISCV HI core.

usage: python3 scripts/tacle_build.py <tacle-bench dir> [name ...]

For every benchmark in bench/{kernel,sequential,app,test} (or the names given):
  * compile its .c files with -Dmain=tacle_entry (its main becomes a function)
  * compile sw/tacle/wrap.c with -DBENCH=<name>
  * link with sw/tacle/crt0.s, sw/tacle/link.ld and libgcc (soft float, etc.)
  * write sw/tacle/hex/<name>.hex and build/tacle/<name>.{elf,lst}
and print a table (and build/tacle/build.csv): built or why not, code and
shared-data sizes.

TACLE_TICK=<cycles> (environment): build with a periodic timer interrupt
(an RTOS-like tick, interrupts on for the whole run, see wrap.c); the
outputs are named <name>_tick (build/tacle/build_tick.csv).
"""
import csv, glob, os, re, subprocess, sys

TOOL = "riscv64-unknown-elf"
CFLAGS = ["-march=rv32im_zicsr", "-mabi=ilp32", "-nostdlib", "-nostartfiles",
          "-ffreestanding", "-O1", "-w"]
SRC = sys.argv[1]
ONLY = set(sys.argv[2:])
GROUPS = ["kernel", "sequential", "app", "test"]
B = "build/tacle"
TICK = os.environ.get("TACLE_TICK")
EARLY = os.environ.get("TACLE_TICK_EARLY")       # fault injection: shared access first in the handler
HEAVY = os.environ.get("TACLE_TICK_HEAVY")       # ADC/motor-control-like handler
VEC = os.environ.get("TACLE_TICK_VEC")           # vectored mtvec (Ibex): <name>_tickv
SFX = os.environ.get("TACLE_SFX") or ((("_tickvE" if VEC else "_tickE") if EARLY else "_tickv" if VEC else "_tick") if TICK else "")
WRAPDEF = ([f"-DTICK={TICK}"] + (["-DTICK_EARLY"] if EARLY else []) + (["-DTICK_HEAVY"] if HEAVY else []) + (["-DTICK_VEC"] if VEC else [])) if TICK else []
os.makedirs(B, exist_ok=True)
os.makedirs("sw/tacle/hex", exist_ok=True)

def sh(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    return r.returncode, (r.stdout + r.stderr).strip()

rows = []
for g in GROUPS:
    for d in sorted(glob.glob(os.path.join(SRC, "bench", g, "*"))):
        name = os.path.basename(d)
        if not os.path.isdir(d) or (ONLY and name not in ONLY):
            continue
        srcs = sorted(glob.glob(os.path.join(d, "*.c")))
        objs, err = [], ""
        for c in srcs:
            o = os.path.join(B, f"{name}__{os.path.basename(c)}.o")
            rc, out = sh([f"{TOOL}-gcc", *CFLAGS, "-Dmain=tacle_entry", "-I", d, "-c", c, "-o", o])
            if rc:
                err = "compile: " + out.splitlines()[-1][:120]
                break
            objs.append(o)
        if not err:
            w = os.path.join(B, f"{name}__wrap{SFX}.o")
            rc, out = sh([f"{TOOL}-gcc", *CFLAGS, f"-DBENCH={name}", *WRAPDEF, "-c", "sw/tacle/wrap.c", "-o", w])
            if rc:
                err = "wrap: " + out.splitlines()[-1][:120]
            objs.append(w)
        elf = os.path.join(B, f"{name}{SFX}.elf")
        if not err:
            rc, out = sh([f"{TOOL}-gcc", *CFLAGS, "-Wl,--no-warn-rwx-segments", "-T", "sw/tacle/link.ld",
                          "-o", elf, "sw/tacle/crt0.s", *objs, "-lgcc"])
            if rc:
                m = re.findall(r"(undefined reference to `[^']+'|will not fit[^\n]*|ASSERT[^\n]*|code \+ data[^\n]*)", out)
                err = "link: " + (", ".join(sorted(set(m)))[:160] if m else out.splitlines()[-1][:120])
        text = data = bss = 0
        if not err:
            rc, out = sh([f"{TOOL}-size", "-A", elf])
            sz = {l.split()[0]: int(l.split()[1]) for l in out.splitlines() if l.startswith(".")}
            text, data, bss = sz.get(".text", 0) + sz.get(".rodata", 0), sz.get(".data", 0), sz.get(".bss", 0)
            sh([f"{TOOL}-objcopy", "-O", "binary", "-R", ".bss", elf, os.path.join(B, f"{name}{SFX}.bin")])
            with open(os.path.join(B, f"{name}{SFX}.lst"), "w") as f:
                f.write(sh([f"{TOOL}-objdump", "-d", elf])[1])
            sh(["python3", "scripts/bin2hex.py", os.path.join(B, f"{name}{SFX}.bin"), f"sw/tacle/hex/{name}{SFX}.hex"])
        rows.append(dict(group=g, name=name, built=int(not err), code_bytes=text,
                         shared_bytes=data + bss, error=err))
        print(f"{g:10s} {name:16s} {'ok ' if not err else 'NO '} code {text:6d}  shared {data + bss:6d}  {err}")

done = len(rows), sum(r["built"] for r in rows)
old = os.path.join(B, f"build{SFX}.csv")
if ONLY and os.path.exists(old):                      # some programs only: the rows of the others stay
    new = {r["name"]: r for r in rows}
    rows = [new.pop(r["name"], r) for r in csv.DictReader(open(old))] + list(new.values())
with open(os.path.join(B, f"build{SFX}.csv"), "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=rows[0].keys()); w.writeheader(); w.writerows(rows)
print(f"built {done[1]} of {done[0]}")
