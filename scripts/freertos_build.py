"""freertos_build.py -- build a FreeRTOS application for the MC-RISCV HI core.

usage: python3 scripts/freertos_build.py <app.c> [extra .c ...] [-o name] [-D...]
                                          [--kernel-shared] [--tick N] [--ibex]
       python3 scripts/freertos_build.py --bench <name> [--tacle dir] [...]
         (sw/freertos/tacle_rtos.c with the TACLeBench program <name>; output
          <name>_rtos, or <name>_rtosK with --kernel-shared; --ibex: Ibex
          build, vectored mtvec and MTIE only, <name>_rtosv[K])

Kernel: third_party/FreeRTOS-Kernel (tasks, list, queue, RISC-V port with the
CLINT mtime/mtimecmp), sw/freertos/FreeRTOSConfig.h. The kernel's objects are
named k_*.o, so link.ld puts their data in the core's local RAM; with
--kernel-shared they are named without the prefix and their data go to shared
memory, like every application global.
Outputs: build/freertos/<name>.{elf,lst,bin}, sw/freertos/hex/<name>.hex
"""
import argparse, os, subprocess, sys

TOOL = "riscv64-unknown-elf"
K = "third_party/FreeRTOS-Kernel"
PORT = f"{K}/portable/GCC/RISC-V"
CFLAGS = ["-march=rv32im_zicsr", "-mabi=ilp32", "-nostdlib", "-nostartfiles", "-ffreestanding",
          "-O1", "-Wall", "-Wno-unused", "-I", "sw/freertos", "-isystem", "sw/freertos/libc", "-I", f"{K}/include", "-I", PORT,
          "-I", f"{PORT}/chip_specific_extensions/RISCV_MTIME_CLINT_no_extensions"]
B = "build/freertos"

def sh(cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        sys.exit(" ".join(cmd) + "\n" + r.stdout + r.stderr)
    return r.stdout

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("srcs", nargs="*")
    ap.add_argument("--bench")
    ap.add_argument("--tacle", default=os.environ.get("TACLE", "../tacle-bench"))
    ap.add_argument("-o", dest="name")
    ap.add_argument("-D", dest="defs", action="append", default=[])
    ap.add_argument("--kernel-shared", action="store_true")
    ap.add_argument("--tick", type=int)
    ap.add_argument("--ibex", action="store_true")   # vectored mtvec, MTIE only: <name>_rtosv[K]
    ap.add_argument("-q", dest="quiet", action="store_true")
    a = ap.parse_args()
    defs = [f"-D{d}" for d in a.defs] + ([f"-DRTOS_TICK={a.tick}"] if a.tick else []) + (["-DRTOS_IBEX"] if a.ibex else [])
    bench_srcs, bdir = [], None
    if a.bench:
        import glob
        bdir = (glob.glob(os.path.join(a.tacle, "bench", "*", a.bench)) or sys.exit(f"no benchmark {a.bench}"))[0]
        bench_srcs = sorted(glob.glob(os.path.join(bdir, "*.c")))
        a.srcs = ["sw/freertos/tacle_rtos.c"] + a.srcs
        defs.append(f"-DBENCH={a.bench}")
    name = a.name or (f"{a.bench}_rtos{'v' if a.ibex else ''}{'K' if a.kernel_shared else ''}" if a.bench
                      else os.path.splitext(os.path.basename(a.srcs[0]))[0])
    od = os.path.join(B, name); os.makedirs(od, exist_ok=True); os.makedirs("sw/freertos/hex", exist_ok=True)
    pre = "" if a.kernel_shared else "k_"
    kern = [f"{K}/tasks.c", f"{K}/list.c", f"{K}/queue.c", f"{PORT}/port.c", f"{PORT}/portASM.S"]
    objs = []
    for s in kern:
        o = os.path.join(od, pre + os.path.basename(s).replace(".", "_") + ".o")
        sh([f"{TOOL}-gcc", *CFLAGS, *defs, "-c", s, "-o", o]); objs.append(o)
    for s in a.srcs + ["sw/freertos/rtos_support.c"]:
        o = os.path.join(od, "a_" + os.path.basename(s).replace(".", "_") + ".o")
        sh([f"{TOOL}-gcc", *CFLAGS, *defs, "-c", s, "-o", o]); objs.append(o)
    for s in bench_srcs:
        o = os.path.join(od, "b_" + os.path.basename(s).replace(".", "_") + ".o")
        sh([f"{TOOL}-gcc", *CFLAGS, "-w", "-Dmain=tacle_entry", "-I", bdir, "-c", s, "-o", o]); objs.append(o)
    elf = os.path.join(B, name + ".elf")
    ld = "sw/freertos/link.ld"
    sh([f"{TOOL}-gcc", *CFLAGS, "-Wl,--no-warn-rwx-segments", "-T", ld, "-o", elf,
        "sw/freertos/crt0.s", *objs, "-lgcc"])
    sh([f"{TOOL}-objcopy", "-O", "binary", "-R", ".bss", "-R", ".lbss", elf, os.path.join(B, name + ".bin")])
    with open(os.path.join(B, name + ".lst"), "w") as f:
        f.write(sh([f"{TOOL}-objdump", "-d", elf]))
    sh(["python3", "scripts/bin2hex.py", os.path.join(B, name + ".bin"), f"sw/freertos/hex/{name}.hex"])
    if not a.quiet:
        print(sh([f"{TOOL}-size", "-A", elf]).strip())

main()
