import os
from pathlib import Path
import signal
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))


def wait_for_group_exit(group, deadline):
    from host_process import WaitTimeout, wait_for

    ps_options = "-eLo" if sys.platform == "linux" else "-axo"
    description = f"process group {group} to stop"
    last_live = None

    def live_members():
        nonlocal last_live
        census = subprocess.run(["ps", ps_options, "pid=,pgid=,stat="], check=True, text=True,
                                stdout=subprocess.PIPE, timeout=max(0, deadline - time.monotonic()))
        if not census.stdout:
            raise ValueError("ps returned no processes")
        last_live = {int(pid) for pid, pgid, state in (row.split() for row in census.stdout.splitlines())
                     if int(pgid) == group and not state.startswith("Z")}
        return last_live

    try:
        wait_for(live_members, description, deadline=deadline, interval=.25,
                 ready=lambda live: not live, drain=False, hosts=False)
    except WaitTimeout as error:
        return str(error)
    except subprocess.TimeoutExpired as error:
        if not last_live or time.monotonic() < deadline:
            raise
        return f"timed out waiting for {description}; last observed {last_live!r}; {error}"


def kill_group(group, *, grace=5, kill=os.killpg):
    try:
        kill(group, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError as error:
        # Darwin: kill(-pgid) of a zombie group is EPERM.
        if pending := wait_for_group_exit(group, time.monotonic() + grace):
            raise PermissionError(error.errno, f"{error.strerror}: {pending}") from error


def stop_group(child, *, term_grace=10):
    failures = []
    # POSIX: an unreaped leader keeps its process group ID reserved through the last signal.
    for sig, grace in ((signal.SIGTERM, term_grace), (signal.SIGKILL, 10)):
        deadline = time.monotonic() + grace
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            break
        except OSError as error:
            failures.append(f"{sig.name} to group {child.pid} failed: {error}")
        try:
            pending = wait_for_group_exit(child.pid, deadline)
        except (OSError, subprocess.SubprocessError, ValueError, ImportError, RuntimeError) as error:
            failures.append(f"group retirement unconfirmed after {sig.name}: {error}")
            continue
        if pending is None:
            break
        if sig == signal.SIGKILL:
            failures.append(f"group retirement unconfirmed after {sig.name}: {pending}")
    try:
        child.wait(timeout=max(0, deadline - time.monotonic()))
    except (OSError, subprocess.TimeoutExpired) as error:
        failures.append(f"could not reap leader {child.pid}: {error}")
    return failures


def main():
    if len(sys.argv) < 3:
        sys.exit("usage: case_deadline.py SECONDS COMMAND...")
    seconds = float(sys.argv[1])
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    child = subprocess.Popen(sys.argv[2:], process_group=0)
    try:
        sys.exit(child.wait(timeout=seconds))
    except subprocess.TimeoutExpired:
        try:
            print(f"case_deadline: still running after {seconds:g}s; stopping its process group "
                  f"(raise RUI_CASE_TIMEOUT_SECONDS only for a case that is slow, not hung)", file=sys.stderr, flush=True)
        finally:
            for failure in stop_group(child):
                print(f"case_deadline: {failure}", file=sys.stderr)
        sys.exit(124)


if __name__ == "__main__":
    main()
