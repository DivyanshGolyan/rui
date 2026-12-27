import os
import signal
import subprocess
import sys


def stop_group(child, *, term_grace=10):
    for sig, grace in ((signal.SIGTERM, term_grace), (signal.SIGKILL, 10)):
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            break
        try:
            child.wait(timeout=grace)
            break
        except subprocess.TimeoutExpired:
            continue


def main():
    if len(sys.argv) < 3:
        sys.exit("usage: case_deadline.py SECONDS COMMAND...")
    seconds = float(sys.argv[1])
    child = subprocess.Popen(sys.argv[2:], process_group=0)
    try:
        sys.exit(child.wait(timeout=seconds))
    except subprocess.TimeoutExpired:
        print(f"case_deadline: still running after {seconds:g}s; stopping its process group "
              f"(raise RUI_CASE_TIMEOUT_SECONDS only for a case that is slow, not hung)", file=sys.stderr, flush=True)
        stop_group(child)
        sys.exit(124)


if __name__ == "__main__":
    main()
