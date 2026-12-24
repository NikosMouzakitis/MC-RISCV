"""keep.py -- a simulator run whose output is stored at once, so that an interrupted experiment goes on where it stopped.

KEEP=file (env): every finished run (its output has a RESULT line) is one JSON line in this file; the same run is then
not repeated. The key is the content of the simulator and of every file named in the arguments (+HEX=, +STAB=, ...)
and the other arguments, so a changed design, program or table is always run again. Without KEEP: a plain run.
"""
import functools, hashlib, json, os, subprocess, threading
FILE, LOCK, DONE = os.environ.get("KEEP"), threading.Lock(), {}
if FILE and os.path.exists(FILE):
    for l in open(FILE, errors="replace"):
        try: DONE.update([json.loads(l)])
        except ValueError: pass                       # a line cut off by a power failure
    open(FILE, "a").write("\n")


@functools.lru_cache(None)
def sha(f, stamp): return hashlib.sha1(open(f, "rb").read()).hexdigest()


def run(cmd):
    """stdout of the simulator command (a list)"""
    if FILE:
        k = []
        for a in cmd:
            name, _, f = a.rpartition("=")
            s = os.stat(f) if os.path.isfile(f) else None
            k.append([name, sha(f, (s.st_mtime_ns, s.st_size))] if s else a)
        k = json.dumps(k)
        if k in DONE: return DONE[k]
    o = subprocess.run(cmd, capture_output=True, text=True, errors="replace").stdout
    if FILE and "\nRESULT " in "\n" + o:
        with LOCK, open(FILE, "a") as h: h.write(json.dumps([k, o]) + "\n"); h.flush(); os.fsync(h.fileno())
    return o
