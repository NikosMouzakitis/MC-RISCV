"""rtos_isr.py -- cost of the FreeRTOS tick handler inside HI jobs, measured.

usage: python3 scripts/rtos_isr.py <elf> <pctrace.csv>

The trace (tb +PCTRACE, cycles inside HI jobs) shows every interrupt taken in
a job: the cancelled instruction's cycle, then the trap handler from its entry
(freertos_risc_v_trap_handler) to its mret. Per instance: cycles from the
cancelled cycle to the mret inclusive (the time the job loses), and the
handler's shared requests (cycles with hi_req). Prints min / max of both.
"""
import csv, subprocess, sys

elf, tr = sys.argv[1], sys.argv[2]
nm = subprocess.run(["riscv64-unknown-elf-nm", elf], capture_output=True, text=True).stdout
H = int(next(l.split()[0] for l in nm.splitlines() if l.endswith(" freertos_risc_v_trap_handler")), 16)
dis = subprocess.run(["riscv64-unknown-elf-objdump", "-d", elf], capture_output=True, text=True).stdout
MRET = {int(l.split(":")[0], 16) for l in dis.splitlines() if "\tmret" in l}
costs, reqs = [], []
start = None
with open(tr) as f:
    rd = csv.reader(f); next(rd)
    for i, (pc, first, req) in enumerate(rd):
        pc, first, req = int(pc, 16), int(first), int(req)
        if first and pc == H and start is None:
            start, nreq = i - 1, 0                     # the cancelled cycle before the entry
        if start is not None:
            nreq += req
            if first and pc in MRET:
                costs.append(i - start + 1); reqs.append(nreq); start = None
if not costs:
    print("no interrupt inside the jobs"); sys.exit(0)
print(f"{len(costs)} handler runs in jobs: cycles min {min(costs)} max {max(costs)}, shared request cycles min {min(reqs)} max {max(reqs)}")
