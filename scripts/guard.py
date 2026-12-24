#!/usr/bin/env python3
"""guard.py -- runs a long experiment under a permanent check of memory and processor temperature.

usage: python3 scripts/guard.py <command ...>
env: G_CPUS (4)  processors the command may use        G_MEM (16)   GB it may use (limits of the kernel)
     G_HOT (78) / G_COOL (65)  pause above / continue below, deg C      G_MAX (88)  end the command
     G_FREE (12) / G_MINFREE (6)  GB of free memory: pause below / end the command below
     G_LOG (build/guard.log)

The command and all its children run in a cgroup of their own. Twice a second the guard reads
the temperature and the available memory; it freezes the whole group (nothing is lost, the
simulations go on later and count the same cycles) or, at the second limit, kills it. If the
temperature cannot be read, it does not start or it kills. If the guard itself dies, the
group is killed. Only this group is ever touched. Exit code: that of the command, 99 = killed.
"""
import glob, os, signal, subprocess, sys, time

E = lambda k, d: float(os.environ.get(k, d))
CPUS, MEM, HOT, COOL, MAX, FREE, MINFREE = E("G_CPUS", 4), E("G_MEM", 16), E("G_HOT", 78), E("G_COOL", 65), E("G_MAX", 88), E("G_FREE", 12), E("G_MINFREE", 6)
LOG = os.environ.get("G_LOG", "build/guard.log")
UNIT = f"mcguard-{os.getpid()}.scope"


def temp():
    t = [int(open(f).read()) / 1000 for h in glob.glob("/sys/class/hwmon/hwmon*") if open(h + "/name").read().strip() in ("k10temp", "coretemp") for f in glob.glob(h + "/temp*_input")]
    return max(t)                                     # no sensor: ValueError


def avail():
    return next(int(l.split()[1]) for l in open("/proc/meminfo") if l.startswith("MemAvailable")) / 2**20


def log(s):
    with open(LOG, "a") as f: f.write(time.strftime("%F %T ") + s + "\n"); f.flush(); os.fsync(f.fileno())


def main():
    os.makedirs(os.path.dirname(LOG) or ".", exist_ok=True)
    t, m = temp(), avail()
    if t >= HOT or m <= FREE: log(f"not started: {t:.0f} C, {m:.0f} GB free"); return 99
    # outside the group, in a session of its own: it must not be frozen with the command
    subprocess.Popen(["bash", "-c", f"while kill -0 {os.getpid()} 2>/dev/null; do sleep 1; done; systemctl --user -q is-active {UNIT} && systemctl --user kill -s KILL {UNIT}"],
                     start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    p = subprocess.Popen(["systemd-run", "--user", "--scope", "-q", "--unit", UNIT, "-p", f"MemoryMax={int(MEM * 1024)}M", "-p", "MemorySwapMax=0", "-p", f"CPUQuota={int(CPUS * 100)}%",
                          "--"] + sys.argv[1:])
    log(f"start {t:.0f} C, {m:.0f} GB free, {CPUS:g} CPUs, {MEM:g} GB: {' '.join(sys.argv[1:])}")
    cg = None
    for _ in range(50):
        try: c = "/sys/fs/cgroup" + open(f"/proc/{p.pid}/cgroup").read().strip().split("::", 1)[1]
        except OSError: break
        if c.endswith(UNIT): cg = c; break
        time.sleep(0.05)
    if not cg and p.poll() is None: p.kill(); log("no cgroup, killed"); return 99
    freeze = lambda on: open(cg + "/cgroup.freeze", "w").write("1" if on else "0")

    def end(why):
        log("KILLED: " + why)
        try: open(cg + "/cgroup.kill", "w").write("1")
        except OSError: pass
        p.wait(); return 99

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(end("guard was asked to stop")))
    signal.signal(signal.SIGINT, lambda *_: sys.exit(end("guard was asked to stop")))
    frozen, top, low, since, paused = False, 0, 1e9, time.time(), 0
    while p.poll() is None:
        try: t, m = temp(), avail()
        except (OSError, ValueError) as x: return end(f"cannot read the sensors: {x}")
        top, low = max(top, t), min(low, m)
        if t >= MAX or m <= MINFREE: return end(f"{t:.0f} C, {m:.1f} GB free")
        try:
            if not frozen and (t >= HOT or m <= FREE): freeze(True); frozen = True; t0 = time.time(); log(f"pause    {t:.0f} C, {m:.0f} GB free")
            elif frozen and t <= COOL and m > FREE + 1: freeze(False); frozen = False; paused += time.time() - t0; log(f"continue {t:.0f} C after {time.time() - t0:.0f} s")
        except OSError:
            if p.poll() is None: time.sleep(0.2)
        if time.time() - since > 60: log(f"now {t:.0f} C, highest {top:.0f} C, least free {low:.0f} GB, paused {paused:.0f} s in total"); since, top, low = time.time(), 0, 1e9
        time.sleep(0.5)
    log(f"end, exit {p.returncode}, paused {paused:.0f} s"); return p.returncode


if __name__ == "__main__": sys.exit(main())
