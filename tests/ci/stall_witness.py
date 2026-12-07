#!/usr/bin/env python3
"""Record when this runner stops scheduling a sleeping process, with load and memory at that moment.

usage: stall_witness.py LOG

Runs until terminated. A fixture that times out while this log shows a stall over its window was
starved by the machine, not slowed by the Host.
"""

import os
import re
import signal
import subprocess
import sys
import time

INTERVAL = 0.25
STALL = 1.0
PERIOD = 30.0
MAX_BYTES = 256 * 1024


def stall(previous, now, interval=INTERVAL, threshold=STALL):
    late = now - previous - interval
    return late if late >= threshold else None


def memory():
    """Free memory and the running page-in and compression counts; a stall that grows them was memory pressure."""
    try:
        return vm_pressure(subprocess.run(["vm_stat"], capture_output=True, text=True, timeout=5).stdout)
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def vm_pressure(report):
    """vm_stat's page counts as free megabytes, page-ins and compressions (macOS runners have no swap)."""
    size = re.search(r"page size of (\d+) bytes", report)
    counts = dict(re.findall(r"^\"?([A-Za-z -]+?)\"?:\s+(\d+)\.", report, re.MULTILINE))
    if not size or not {"Pages free", "Pageins", "Compressions"} <= counts.keys():
        return "unknown"
    free = int(counts["Pages free"]) * int(size.group(1)) // (1024 * 1024)
    return f"free={free}M pageins={counts['Pageins']} compressions={counts['Compressions']}"


def line(kind, extra=""):
    load = " ".join(f"{value:.2f}" for value in os.getloadavg())
    return f"{time.strftime('%H:%M:%S', time.gmtime())}Z {kind}{extra} load={load} memory={memory()}\n"


def run(path, clock=time.monotonic, sleep=time.sleep, running=lambda: True):
    written = 0
    with open(path, "a", encoding="utf-8") as log:
        def record(text):
            nonlocal written
            if written + len(text) <= MAX_BYTES:
                log.write(text)
                log.flush()
                written += len(text)

        record(line("start"))
        periodic = clock()
        while running():
            asleep = clock()
            sleep(INTERVAL)
            woke = clock()
            if (late := stall(asleep, woke)) is not None:
                record(line("stall", f" late={late:.2f}s"))
            if woke - periodic >= PERIOD:
                record(line("sample"))
                periodic = woke


def main(argv):
    if len(argv) != 2:
        raise SystemExit(__doc__)
    os.makedirs(os.path.dirname(os.path.abspath(argv[1])), exist_ok=True)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    run(argv[1])


if __name__ == "__main__":
    main(sys.argv)
