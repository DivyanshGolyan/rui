#!/usr/bin/env python3
"""Record when this runner stops scheduling a sleeping process, with load and swap at that moment.

usage: stall_witness.py LOG

Runs until terminated. A fixture that times out while this log shows a stall over its window was
starved by the machine, not slowed by the Host.
"""

import os
import signal
import subprocess
import sys
import threading
import time
import tempfile
import fcntl

INTERVAL = 0.25
STALL = 1.0
PERIOD = 30.0
MAX_BYTES = 256 * 1024


def stall(previous, now, interval=INTERVAL, threshold=STALL):
    late = now - previous - interval
    return late if late >= threshold else None


def swap():
    try:
        return subprocess.run(["sysctl", "-n", "vm.swapusage"], capture_output=True, text=True,
                              timeout=5).stdout.strip() or "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def line(kind, extra=""):
    load = " ".join(f"{value:.2f}" for value in os.getloadavg())
    return f"{time.strftime('%H:%M:%S', time.gmtime())}Z {kind}{extra} load={load} swap={swap()}\n"


FSYNC = {"max": 0.0, "slow": 0}


def fsync_probe(log_line):
    handle, name = tempfile.mkstemp(prefix="rui-fsync-probe")
    pace = threading.Event()
    while True:
        os.lseek(handle, 0, 0)
        os.write(handle, os.urandom(4096))
        began = time.monotonic()
        fcntl.fcntl(handle, getattr(fcntl, "F_FULLFSYNC", 51))
        took = time.monotonic() - began
        FSYNC["max"] = max(FSYNC["max"], took)
        if took >= 0.5:
            FSYNC["slow"] += 1
            log_line(f"fullfsync took={took:.2f}s")
        pace.wait(0.25)


def vm():
    try:
        out = subprocess.run(["vm_stat"], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return "vm=unknown"
    keep = ("Pages free", "Pages occupied by compressor", "Pageouts", "Swapouts", "Compressions", "Decompressions")
    return "vm=" + ",".join(l.split(":")[1].strip().rstrip(".") for l in out.splitlines() if l.startswith(keep))


def run(path, clock=time.monotonic, sleep=time.sleep, running=lambda: True):
    written = 0
    with open(path, "a", encoding="utf-8") as log:
        def record(text):
            nonlocal written
            if written + len(text) <= MAX_BYTES:
                log.write(text)
                log.flush()
                written += len(text)

        lock = threading.Lock()
        def safe(text):
            with lock:
                record(text)
        threading.Thread(target=fsync_probe, args=(lambda extra: safe(line("fsync", " " + extra)),), daemon=True).start()
        record(line("start"))
        periodic = clock()
        while running():
            asleep = clock()
            sleep(INTERVAL)
            woke = clock()
            if (late := stall(asleep, woke)) is not None:
                safe(line("stall", f" late={late:.2f}s {vm()}"))
            if woke - periodic >= PERIOD:
                safe(line("sample", f" fsyncmax={FSYNC['max']:.2f}s {vm()}"))
                FSYNC["max"] = 0.0
                periodic = woke


def main(argv):
    if len(argv) != 2:
        raise SystemExit(__doc__)
    os.makedirs(os.path.dirname(os.path.abspath(argv[1])), exist_ok=True)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    run(argv[1])


if __name__ == "__main__":
    main(sys.argv)
