#!/usr/bin/env python3
"""release_check.py -- is a delay under lookahead alone caused only by the LO access that was
already in the memory when the job started (release blocking)?

Two runs of the same program are compared cycle by cycle, without and with LO traffic. The
answer is yes only if, in every job, the memory serves the HI core in the same cycles counted
from the start of the job, all of them later by one and the same number d >= 0, the job ends d
later too, and d = max(0, r - f): r = cycles the LO access in flight at the start still needs,
f = cycles until the first HI access of the job in isolation. A delay that arises at any later
access changes d in the middle of the job and is refused.
"""
import itertools, os, subprocess, tempfile


def jobs(cmd, d, tag):
    """yields per cycle of a job: ('hi', cycle in job); at its end ('end', length, r)"""
    f = os.path.join(d, tag); os.mkfifo(f)
    p = subprocess.Popen(cmd + [f"+TRACE={f}"], stdout=subprocess.DEVNULL)
    c0, left, lo = None, 0, False
    with open(f) as h:
        next(h)
        for l in h:
            c, o, _, j = l.split(","); run = j[0] == "1"
            if run and c0 is None: c0, left, lo = int(c), 0, True
            if run:
                lo = lo and o not in ("0", "-1", "4294967295"); left += lo    # idle: -1, in older simulators printed unsigned
                if o == "0": yield "hi", int(c) - c0, 0
            elif c0 is not None:
                yield "end", int(c) - c0, left; c0 = None
    if p.wait(): raise RuntimeError("simulator failed")


def check(alone, loaded, L):
    """alone, loaded: simulator commands. Returns (ok, [delay of each job], reason)"""
    out, d, first = [], None, None
    with tempfile.TemporaryDirectory() as t:
        for a, b in itertools.zip_longest(jobs(alone, t, "a"), jobs(loaded, t, "b")):
            if a is None or b is None or a[0] != b[0]: return False, out, "different accesses"
            s = b[1] - a[1]
            if d is None: d, first = s, a[1]
            if s != d: return False, out, f"job {len(out)}: delay changes from {d} to {s} at cycle {a[1]}"
            if a[0] == "end":
                if d != max(0, b[2] - first) or d > L - 1: return False, out, f"job {len(out)}: delay {d}, access in flight {b[2]}, first HI access {first}"
                out.append(d); d = None
    return bool(out), out, ""
