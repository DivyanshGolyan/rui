import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest

import quarantine
import run_selected

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))
from host_process import wait_for

ANY_FLAKE = dict(signature="any flake")
FAILED_STEP = "error: process exited with code 1\nfailed command: sh tests/integration/check.sh"
STUB_ZIG = """#!{python}
import os, signal, subprocess, sys, time
from pathlib import Path
scratch = Path({scratch!r})
if {siblings}:
    stubborn = "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print(flush=True); time.sleep(60)"
    holder = subprocess.Popen([sys.executable, "-c", stubborn], stdout=subprocess.PIPE, stderr=sys.stdout)
    holder.stdout.readline()
    escaped = subprocess.Popen(["sleep", "60"], start_new_session=True)
    (scratch / "pids").write_text(f"{{os.getpid()}} {{holder.pid}} {{escaped.pid}}")
print({printed!r}, flush=True)
time.sleep({lasting})
print("sibling finished", flush=True)
raise SystemExit({status})
"""


def running(pid):
    try:
        return Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()[0] != "Z"
    except FileNotFoundError:
        return False


@unittest.skipUnless(sys.platform == "linux", "only the Linux PR job stops early")
class StopAtFirstFailureTest(unittest.TestCase):

    def selected(self, scratch, *options, printed=FAILED_STEP, status=1, lasting=0.2, siblings=False, flakes=()):
        directory = Path(scratch)
        shutil.copy2(quarantine.__file__, directory / "quarantine.py")
        (directory / "quarantine.json").write_text(json.dumps({"flakes": list(flakes)}))
        zig = directory / "zig"
        zig.write_text(STUB_ZIG.format(python=sys.executable, scratch=scratch, siblings=siblings,
                                       printed=printed, lasting=lasting, status=status))
        zig.chmod(0o755)
        environment = dict(os.environ, PATH=f"{scratch}{os.pathsep}{os.environ['PATH']}", RUNNER_TEMP=scratch,
                           PYTHONPATH=os.pathsep.join((scratch, str(ROOT / "tests/ci"))),
                           GITHUB_STEP_SUMMARY=str(directory / "summary"))
        cli = [sys.executable, "-B", "-m", "run_selected", '["codex-h2-integration"]', *options]
        return cli, dict(cwd=ROOT, env=environment, text=True)

    def reap(self, scratch):
        pids = Path(scratch, "pids")
        for pid in map(int, pids.read_text().split() if pids.exists() else ()):
            if running(pid):
                os.kill(pid, signal.SIGKILL)

    def test_a_failed_step_ends_the_build_while_siblings_hold_the_pipe(self):
        with tempfile.TemporaryDirectory() as scratch:
            cli, options = self.selected(scratch, "--stop-at-first-failure", lasting=60, siblings=True)
            try:
                result = subprocess.run(cli, capture_output=True, timeout=30, **options)
                zig, holder, escaped = map(int, Path(scratch, "pids").read_text().split())
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertNotIn("sibling finished", result.stdout)
                self.assertIn(run_selected.STOPPED, result.stdout)
                wait_for(lambda: not (running(zig) or running(holder)), "the build's group ended with the stop", timeout=10)
                self.assertTrue(running(escaped), "the stop returned because every pipe holder had exited")
                recorded = json.loads(Path(scratch, "rui-failed-steps.jsonl").read_text())["excerpt"]
                self.assertIn("failed command: sh tests/integration/check.sh", recorded)
                self.assertIn(run_selected.STOPPED, recorded)
            finally:
                self.reap(scratch)

    def test_the_build_runs_to_its_end_unless_a_stop_is_safe_and_earned(self):
        flag = "--stop-at-first-failure"
        for label, args, stub in (
            ("no flag", (), {}),
            ("stderr from a passing step", (flag,),
             dict(printed="failed command: sh tests/integration/check.sh", status=0)),
            ("lines apart", (flag,), dict(printed=FAILED_STEP.replace("\n", "\nnote\n"))),
            ("quarantine entry", (flag,), dict(flakes=[ANY_FLAKE])),
            ("quarantine entry and admission", (flag, "--quarantine", "admission"), dict(flakes=[ANY_FLAKE])),
            ("automatic retry", (flag, "--retry"), {}),
        ):
            with self.subTest(label), tempfile.TemporaryDirectory() as scratch:
                cli, options = self.selected(scratch, *args, **stub)
                result = subprocess.run(cli, capture_output=True, timeout=30, **options)
                self.assertEqual(result.returncode, stub.get("status", 1), result.stderr)
                self.assertEqual(result.stdout.count("sibling finished"), 2 if "--retry" in args else 1)
                self.assertNotIn(run_selected.STOPPED, result.stdout)

    def test_cancelling_the_runner_ends_the_build_it_put_in_its_own_group(self):
        with tempfile.TemporaryDirectory() as scratch:
            cli, options = self.selected(scratch, "--stop-at-first-failure", printed="compiling",
                                         lasting=60, siblings=True)
            try:
                with subprocess.Popen(cli, stdout=subprocess.PIPE, **options) as runner:
                    for line in runner.stdout:
                        if line == "compiling\n":
                            break
                    runner.terminate()
                    self.assertEqual(runner.wait(timeout=30), 128 + signal.SIGTERM)
                zig, holder, _ = map(int, Path(scratch, "pids").read_text().split())
                wait_for(lambda: not (running(zig) or running(holder)), "the build ended with the cancelled runner", timeout=10)
            finally:
                self.reap(scratch)


if __name__ == "__main__":
    unittest.main()
