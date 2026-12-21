import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import run_selected
from select_tests import ExecutionBatch, execution_batches, execution_groups


class NativePartitionTest(unittest.TestCase):
    def test_ci_96_both_partitions_run_once_and_fail_closed(self):
        targets = ["admission-debug-integration", "check-full", "future-integration", "test-full"]
        batches = [["check-full", "-Dcheck-part=execution"], ["future-integration"],
                   ["admission-debug-integration"], ["test-full"], ["check-full", "-Dcheck-part=callers"]]
        cases = (
            (targets, batches),
            (["check-full"], [["check-full", "-Dcheck-part=execution"],
                              ["check-full", "-Dcheck-part=callers"]]),
            (["test-logic", "check-full"], [["check-full", "-Dcheck-part=execution"],
                                            ["test-logic"], ["check-full", "-Dcheck-part=callers"]]),
        )
        for selected, expected in cases:
            with self.subTest(selected=selected):
                self.assertEqual(execution_batches(selected, "both"), expected)
        for selected in ([], ["test-logic"]):
            with self.subTest(selected=selected), self.assertRaises(ValueError):
                execution_batches(selected, "both")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            zig = root / "zig"
            zig.write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
log = Path(os.environ["BATCH_LOG"])
rows = json.loads(log.read_text()) if log.exists() else []
rows.append(sys.argv[1:])
log.write_text(json.dumps(rows))
sys.exit(1 if str(len(rows) - 1) == os.environ["FAIL_BATCH"] else 0)
''')
            zig.chmod(0o755)
            for failed in (None, *range(len(batches))):
                with self.subTest(failed=failed):
                    log = root / "batches.json"
                    log.unlink(missing_ok=True)
                    record = root / "rui-failed-steps.jsonl"
                    record.unlink(missing_ok=True)
                    env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                               BATCH_LOG=str(log), FAIL_BATCH=str(failed), RUNNER_TEMP=str(root))
                    env.pop("GITHUB_STEP_SUMMARY", None)
                    env.pop("GITHUB_EVENT_NAME", None)
                    result = subprocess.run([sys.executable, "-B", "tests/ci/run_selected.py",
                                             json.dumps(targets), "--check-part", "both",
                                             "--ci-artifacts", "compiled"],
                                            env=env, capture_output=True, text=True, timeout=20)
                    self.assertEqual(result.returncode, 0 if failed is None else 1, result.stdout + result.stderr)
                    actual = json.loads(log.read_text())
                    expected = batches if failed is None else batches[:failed + 1]
                    self.assertEqual(actual, [["build", *batch, "-Dci-artifacts=compiled", "--summary", "all",
                                               "--test-timeout", "5m"] for batch in expected])
                    if failed is None:
                        self.assertFalse(record.exists())
                    else:
                        rows = [json.loads(line) for line in record.read_text().splitlines() if line.strip()]
                        self.assertEqual([row["name"] for row in rows], [" ".join(batches[failed])], rows)
            result = subprocess.run([sys.executable, "-B", "tests/ci/run_selected.py",
                                     json.dumps(["test-logic"]), "--check-part", "both"],
                                    capture_output=True, text=True, timeout=20)
            self.assertNotEqual(result.returncode, 0)


    def test_exact_clock_pair_runs_together_without_other_batches(self):
        selected = ["check-full", "server-delivery-integration", "transport-h2-integration", "test-full", "test-logic"]
        combined = execution_batches(selected, "both", parallel_clock_witnesses=True)
        self.assertEqual(combined, [
            ["check-full", "-Dcheck-part=execution"], ["test-logic"],
            ["server-delivery-integration", "test-full"], ["transport-h2-integration"],
            ["check-full", "-Dcheck-part=callers"],
        ])
        absent = [target for target in selected if target != "test-full"]
        self.assertEqual(execution_batches(absent, "both", parallel_clock_witnesses=True),
                         execution_batches(absent, "both"))

    def test_execution_after_the_unit_gate_keeps_every_other_batch(self):
        selected = ["check-full", "server-delivery-integration", "test-full", "test-logic"]
        normal = execution_batches(selected, "both", parallel_clock_witnesses=True)
        processes = execution_batches(selected, "both", parallel_clock_witnesses=True, execution_processes_only=True)
        self.assertEqual(processes, [[*normal[0], "-Dfull-execution=processes"], *normal[1:]])

    def test_mac_overlap_runs_timed_host_targets_alone(self):
        flags = ["-Dcheck-part=execution", "-Dfull-execution=processes"]
        exclusive = ExecutionBatch(["check-full", *flags], "exclusive")
        skills = ExecutionBatch(["skills-integration"])
        for targets, shared in (
            (["check-full", "skills-integration", "test-logic", "transport-h2-integration"], ["test-logic"]),
            (["check-full", "skills-integration", "transport-h2-integration"], []),
        ):
            with self.subTest(targets=targets):
                ordinary = execution_batches(targets, "both", execution_processes_only=True)
                grouped = execution_groups(ordinary, overlap_darwin_execution=True)
                self.assertEqual(grouped, [(ExecutionBatch(["check-full", *shared, *flags], "batch"), skills, exclusive),
                                           *((ExecutionBatch(batch),) for batch in ordinary[2:])])
                self.assertEqual(execution_groups(ordinary), [(ExecutionBatch(batch),) for batch in ordinary])
        targets = ["check-full", "skills-integration", "test-logic", "transport-h2-integration"]
        grouped = execution_groups(execution_batches(targets, "both", execution_processes_only=True),
                                   overlap_darwin_execution=True)
        for failures in ({"batch": 2}, {"skills": 4}, {"exclusive": 3}, {"batch": 2, "skills": 4, "exclusive": 3}, {}):
            with self.subTest(failures=failures), tempfile.TemporaryDirectory() as directory:
                path = Path(directory)
                (path / run_selected.RELEASE_EXECUTABLE).touch()
                zig = path / "zig"
                zig.write_text('''#!/usr/bin/env python3
import json, os, sys
selected = [arg for arg in sys.argv[2:] if not arg.startswith("-") and "/" not in arg and arg != "all" and arg != "5m"]
if "skills-integration" in selected and len(selected) > 1:
    sys.exit(f"skills-integration shares a Zig invocation with {selected}")
phase = os.environ.get("RUI_DARWIN_EXECUTION_PHASE") or ("skills" if selected == ["skills-integration"] else None)
with open(os.environ["BATCH_LOG"], "a") as log:
    print(json.dumps([sys.argv[2:], os.environ.get("RUI_DARWIN_EXECUTION_PHASE")]), file=log)
print(f"failure diagnostic for {phase}")
sys.exit(json.loads(os.environ["FAIL_PHASES"]).get(phase, 0))
''')
                zig.chmod(0o755)
                log = path / "batches.jsonl"
                env = dict(os.environ, PATH=str(path) + os.pathsep + os.environ["PATH"],
                           BATCH_LOG=str(log), FAIL_PHASES=json.dumps(failures), RUNNER_TEMP=directory)
                for name in ("GITHUB_STEP_SUMMARY", "GITHUB_EVENT_NAME", "RUI_DARWIN_EXECUTION_PHASE"):
                    env.pop(name, None)
                argv = [sys.executable, "-B", "tests/ci/run_selected.py", json.dumps(targets),
                        "--check-part", "both", "--ci-artifacts", directory,
                        "--execution-processes-only", "--overlap-darwin-execution"]
                result = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=20)
                self.assertEqual(result.returncode, next(iter(failures.values()), 0), result.stdout + result.stderr)
                expected = list(grouped[0]) if failures else [item for group in grouped for item in group]
                options = [f"-Dci-artifacts={directory}", f"-Drui-under-test={path / run_selected.RELEASE_EXECUTABLE}",
                           "--summary", "all", "--test-timeout", "5m"]
                actual = [json.loads(line) for line in log.read_text().splitlines()]
                self.assertEqual(actual, [[[*batch.args, *options], batch.process_phase] for batch in expected])
                record = path / "rui-failed-steps.jsonl"
                if failures:
                    names = [json.loads(line)["name"] for line in record.read_text().splitlines()]
                    positions = dict(zip(("batch", "skills", "exclusive"), grouped[0]))
                    self.assertEqual(names, [" ".join(batch.args) for phase, batch in positions.items() if phase in failures])
                else:
                    self.assertFalse(record.exists())

    def test_mac_overlap_keeps_exclusive_evidence_after_a_failure(self):
        targets = ["check-full", "test-logic", "test-full", "transport-h2-integration"]
        ordinary = execution_batches(targets, "both", execution_processes_only=True)
        flags = ["-Dcheck-part=execution", "-Dfull-execution=processes"]
        shared = ExecutionBatch(["check-full", "test-logic", *flags], "batch")
        exclusive = ExecutionBatch(["check-full", *flags], "exclusive")
        grouped = execution_groups(ordinary, overlap_darwin_execution=True)
        self.assertEqual(grouped, [(shared, exclusive), *((ExecutionBatch(batch),) for batch in ordinary[2:])])
        no_shared = [ordinary[0], *ordinary[2:]]
        self.assertEqual(execution_groups(no_shared, overlap_darwin_execution=True),
                         [(ExecutionBatch(batch),) for batch in no_shared])
        for failures in ({"batch": 2}, {"exclusive": 3}, {"batch": 2, "exclusive": 3}, {}):
            with self.subTest(failures=failures), tempfile.TemporaryDirectory() as directory:
                path = Path(directory)
                (path / run_selected.RELEASE_EXECUTABLE).touch()
                zig = path / "zig"
                zig.write_text('''#!/usr/bin/env python3
import json, os, sys
phase = os.environ.get("RUI_DARWIN_EXECUTION_PHASE")
with open(os.environ["BATCH_LOG"], "a") as log:
    print(json.dumps([sys.argv[2:], phase]), file=log)
print(f"failure diagnostic for {phase}")
sys.exit(json.loads(os.environ["FAIL_PHASES"]).get(phase, 0))
''')
                zig.chmod(0o755)
                log = path / "batches.jsonl"
                env = dict(os.environ, PATH=str(path) + os.pathsep + os.environ["PATH"],
                           BATCH_LOG=str(log), FAIL_PHASES=json.dumps(failures), RUNNER_TEMP=directory)
                for name in ("GITHUB_STEP_SUMMARY", "GITHUB_EVENT_NAME", "RUI_DARWIN_EXECUTION_PHASE"):
                    env.pop(name, None)
                argv = [sys.executable, "-B", "tests/ci/run_selected.py", json.dumps(targets),
                        "--check-part", "both", "--ci-artifacts", directory,
                        "--execution-processes-only", "--overlap-darwin-execution"]
                result = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=20)
                self.assertEqual(result.returncode, next(iter(failures.values()), 0), result.stdout + result.stderr)
                expected = [shared, exclusive] if failures else [item for group in grouped for item in group]
                options = [f"-Dci-artifacts={directory}", f"-Drui-under-test={path / run_selected.RELEASE_EXECUTABLE}",
                           "--summary", "all", "--test-timeout", "5m"]
                actual = [json.loads(line) for line in log.read_text().splitlines()]
                self.assertEqual(actual, [[[*batch.args, *options], batch.process_phase] for batch in expected])
                record = path / "rui-failed-steps.jsonl"
                if failures:
                    actual = [json.loads(line) for line in record.read_text().splitlines()]
                    self.assertEqual([row["argv"][:2] for row in actual],
                                     [["env", f"RUI_DARWIN_EXECUTION_PHASE={phase}"] for phase in failures])
                    self.assertTrue(all(row["excerpt"] for row in actual))
                else:
                    self.assertFalse(record.exists())


if __name__ == "__main__":
    unittest.main()
