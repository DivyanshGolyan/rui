from pathlib import Path
import contextlib
import errno
import io
import json
import os
import re
import resource
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace

import host_memory
import loop_cost
from host_memory import (COMPARABLE, FIXTURE_DESCRIPTORS, GATE_AGENTS, MIXED_BUDGET,
                         MIN_RAMP_RUNS, MIXED_ROW, PER_AGENT_BUDGET, RAMP_FROM, RAMP_RUNS, RAMP_TO, RUNS, Ramp, Readings,
                         SCENARIOS, WAITING_BUDGET, mcp_listing, raise_descriptor_limit, ramp_runs, reason, restored_process_state, summary,
                         verdict)

MACHINE = {"image": "ubuntu24 20261101.1", "cpu": "Example CPU @ 2.10GHz", "kernel": "6.8.0", "glibc": "glibc 2.39"}
ADDED_AGENTS = RAMP_TO - RAMP_FROM
LAST_DELTA_KIB = (PER_AGENT_BUDGET * ADDED_AGENTS - 1) // 1024
SMALL_DELTA = LAST_DELTA_KIB // 2
BASE = 3_000
TEST_MIXED_BUDGET = 12_000_000
MIXED_WITHIN = [MIXED_BUDGET // 1024] * RUNS

HOST_REFUSAL = ("rui: Host cannot start: descriptor soft limit 64 is below the minimum intake requirement 4,311 "
                "(10 ordinary clients). Rui already tried raising it.")

FAILURES = {
    "before": "the model listing never held",
    "held": "3 model requests held, expected exactly 5",
    "teardown": "Host did not stop within 10 seconds",
}


def ramp_of(delta, base=BASE):
    return Ramp(base, base + delta)


def runs(*deltas):
    return [ramp_of(delta) for delta in deltas]


def scripted_ramp(outcomes):
    remaining = iter(outcomes)
    started = []

    @contextlib.contextmanager
    def fake(binary, root, store):
        outcome = next(remaining)
        started.append(outcome)
        if outcome in ("before", "held"):
            raise RuntimeError(FAILURES[outcome])
        yield Ramp(BASE, BASE + 3000)
        if outcome == "teardown":
            raise RuntimeError(FAILURES[outcome])

    return fake, started


def quietly(call):
    with contextlib.redirect_stderr(io.StringIO()):
        return call()


def run_main(binary, environment=None):
    return subprocess.run([sys.executable, "-B", str(Path(__file__).with_name("host_memory.py")), str(binary)],
                          capture_output=True, text=True, timeout=60, env=environment)


def raise_once(soft, hard, refuse=False):
    limits = {"now": (soft, hard)}
    calls = []

    def setrlimit(which, value):
        calls.append((which, value))
        if refuse:
            raise ValueError("not permitted")
        limits["now"] = value

    returned = raise_descriptor_limit(getrlimit=lambda which: limits["now"], setrlimit=setrlimit)
    return returned, calls


class PerAgentVerdictTest(unittest.TestCase):
    def test_growth_per_added_agent_must_be_below_budget(self):
        for budget, last in ((PER_AGENT_BUDGET, LAST_DELTA_KIB), (3 * 1024, 3 * ADDED_AGENTS - 1)):
            for delta, passes, relation in ((last, True, "below"), (last + 1, False, "at or above"),
                                            (last + 2, False, "at or above")):
                with self.subTest(budget=budget, delta=delta):
                    ramps = [ramp_of(delta)] * RAMP_RUNS
                    judged = verdict(ramps, MIXED_WITHIN, budget=budget)
                    self.assertEqual(judged.within, passes)
                    self.assertEqual(judged.per_agent, delta * 1024 // ADDED_AGENTS)
                    self.assertIn(f"{relation} the {budget:,}-byte budget", judged.line)
                    if budget != PER_AGENT_BUDGET:
                        text = summary("test", MACHINE, Readings({MIXED_ROW: MIXED_WITHIN}, ramps), judged)
                        self.assertNotIn(f"budget {PER_AGENT_BUDGET:,} bytes", text)

    def test_waiting_total_must_be_below_budget_even_with_small_growth(self):
        for budget in (WAITING_BUDGET, 8000 * 1024):
            last = (budget - 1) // 1024
            for total, passes, relation in ((last, True, "below"), (last + 1, False, "at or above"),
                                            (last + 2, False, "at or above")):
                with self.subTest(budget=budget, total=total):
                    ramps = [Ramp(total - SMALL_DELTA, total)] * RAMP_RUNS
                    judged = verdict(ramps, MIXED_WITHIN, waiting_budget=budget)
                    self.assertEqual(judged.within, passes)
                    self.assertEqual(judged.per_agent, SMALL_DELTA * 1024 // ADDED_AGENTS)
                    self.assertIn(f"{total * 1024:,} bytes, {relation} the {budget:,}-byte waiting budget", judged.line)

    def test_ci_90_per_agent_verdict_over_its_whole_domain(self):
        under = LAST_DELTA_KIB
        over = under + 2
        high_total = WAITING_BUDGET // 1024 + 1
        cases = (
            ("median well within budget", [ramp_of(SMALL_DELTA)] * RAMP_RUNS, True, SMALL_DELTA,
             f"median of {RAMP_RUNS}"),
            ("one low run cannot lower an over-budget median", runs(over, over, over, over, over - 200),
             False, over, f"at or above the {PER_AGENT_BUDGET:,}-byte budget"),
            ("one high run cannot raise a within-budget median", runs(under, under, under, under, under + 200),
             True, under, f"below the {PER_AGENT_BUDGET:,}-byte budget"),
            (f"{MIN_RAMP_RUNS} of {RAMP_RUNS} runs is measured", runs(SMALL_DELTA, SMALL_DELTA + 100, SMALL_DELTA - 100),
             True, SMALL_DELTA, f"median of {MIN_RAMP_RUNS}"),
            (f"one run short of {MIN_RAMP_RUNS}", runs(*[3000] * (MIN_RAMP_RUNS - 1)), False, None,
             f"{MIN_RAMP_RUNS - 1} of {RAMP_RUNS} ramp runs completed"),
            ("no ramp completed", [], False, None, f"0 of {RAMP_RUNS} ramp runs completed"),
            ("negative slope is measured and reported as is", runs(-1000, -1000, -1000, -1000, -1000), True,
             -1000, "bytes"),
            ("an even run count takes the upper middle", runs(under, under, over, over),
             False, over, f"{over * 1024 // ADDED_AGENTS:,} bytes"),
            ("a not-measured reason fails and is quoted", "the model listing never held", False, None,
             "per-agent cost not measured: the model listing never held"),
            ("one low run cannot pull an over-budget total under",
             [Ramp(high_total - SMALL_DELTA, high_total)] * 4 + [ramp_of(SMALL_DELTA)],
             False, SMALL_DELTA, f"at or above the {WAITING_BUDGET:,}-byte waiting budget"),
        )
        for name, ramps, passes, delta, fragment in cases:
            with self.subTest(case=name):
                judged = verdict(ramps, MIXED_WITHIN)
                self.assertEqual(judged.within, passes)
                self.assertEqual(judged.per_agent, None if delta is None else delta * 1024 // ADDED_AGENTS)
                self.assertIn(fragment, judged.line)
                self.assertTrue(judged.line.startswith("Host memory gate " + ("passed" if passes else "failed")), judged.line)


class MixedVerdictTest(unittest.TestCase):
    def test_unmeasured_mixed_row_keeps_the_read_and_cleanup_failures(self):
        failure = ValueError("missing Private_Dirty")
        failure.add_note("Host stderr flush failed")
        judged = verdict(runs(3000, 3000, 3000), reason(failure))
        self.assertFalse(judged.within)
        self.assertIn("mixed workload was not measured: missing Private_Dirty", judged.line)
        self.assertIn("Host stderr flush failed", judged.line)
        failure.add_note("x" * 300)
        self.assertEqual(len(reason(failure)), 300)

    def test_mixed_reason_names_both_failed_outputs_alongside_a_short_or_long_primary(self):
        for size in (0, 350):
            with self.subTest(size=size), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / "host.stdout").mkdir()
                (root / "host.stderr").mkdir()
                with subprocess.Popen([sys.executable, "-c", "pass"], stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                    with self.assertRaisesRegex(RuntimeError, "preparation failed") as failure:
                        with loop_cost.serving_host(child, root):
                            raise RuntimeError("load generator failed: preparation failed " + "x" * size)
                detail = reason(failure.exception)
                self.assertLessEqual(len(detail), 300)
                self.assertIn("preparation failed", detail)
                self.assertIn("host.stdout", detail)
                self.assertIn("host.stderr", detail)
                self.assertGreaterEqual(detail.count(os.strerror(errno.EISDIR)), 2)

    def test_mixed_peak_may_equal_its_budget(self):
        for budget in (MIXED_BUDGET, TEST_MIXED_BUDGET, 8000 * 1024):
            last = budget // 1024
            for peak, passes, relation in ((last - 1, True, "within"), (last, True, "within"), (last + 1, False, "past")):
                with self.subTest(budget=budget, peak=peak):
                    judged = verdict([ramp_of(SMALL_DELTA)] * RAMP_RUNS, [peak] * RUNS, mixed_budget=budget)
                    self.assertEqual(judged.within, passes)
                    self.assertIn(f"{peak * 1024:,} bytes, {relation} the {budget:,}-byte mixed-workload budget.", judged.line)

    def test_ci_95_mixed_budget_verdict_over_its_whole_domain(self):
        good = [ramp_of(SMALL_DELTA)] * RAMP_RUNS
        peak = f"At {GATE_AGENTS:,} agents on the mixed workload, the Host's peak private memory is "
        cases = (
            ("peak well within budget", good, [10_000] * RUNS, True,
             f"{peak}10,240,000 bytes, within the {TEST_MIXED_BUDGET:,}-byte mixed-workload budget."),
            ("one high peak cannot fail a within median", good, [10_000] * 4 + [12_000] * 3, True,
             f"{peak}10,240,000 bytes, within"),
            ("one low peak cannot pass an over-budget median", good, [12_000] * 4 + [1_000] * 3, False,
             f"{peak}12,288,000 bytes, past"),
            ("mixed run not measured fails and is quoted", good, "the descriptor limit is 64", False,
             "The peak private memory on the mixed workload was not measured: the descriptor limit is 64."),
            ("mixed row absent fails", good, "not run", False,
             "The peak private memory on the mixed workload was not measured: not run."),
            ("failed per-agent measure fails whatever the mixed workload reads", "the model listing never held", [10_000] * RUNS,
             False, "per-agent cost not measured: the model listing never held"),
            ("too few ramp runs fails whatever the mixed workload reads", runs(3000), [10_000] * RUNS, False,
             f"1 of {RAMP_RUNS} ramp runs completed"),
        )
        for name, ramps, mixed_runs, passes, fragment in cases:
            with self.subTest(case=name):
                judged = verdict(ramps, mixed_runs, mixed_budget=TEST_MIXED_BUDGET)
                self.assertEqual(judged.within, passes)
                self.assertIn(fragment, judged.line)
                self.assertTrue(judged.line.startswith("Host memory gate " + ("passed" if passes else "failed")), judged.line)

        with self.subTest(case="a measured mixed row keeps the per-agent figure in the line"):
            judged = verdict(good, "not run")
            self.assertIsNotNone(judged.per_agent)
            self.assertIn(f"an agent waiting on the model costs {judged.per_agent:,} bytes", judged.line)


class HeadlineTest(unittest.TestCase):
    def test_ci_93_public_pages_state_the_same_headline(self):
        root = Path(__file__).resolve().parents[2]
        found = re.findall(r"^Run ([\d,]+) durable agents at once from your app in ([\d.]+) MB\.$", (root / "README.md").read_text(), re.M)
        self.assertEqual(len(found), 1)
        agents, mb = found[0]
        self.assertIn(f"\nRun {agents} durable agents at once from your app in {mb} MB.\n", (root / "clients/ts/README.md").read_text())
        self.assertIn(f"The README says {agents} durable agents run at once in {mb} MB.", (root / "docs/memory.md").read_text())


class HeldMeasurementTest(unittest.TestCase):
    def test_received_requests_must_still_be_held(self):
        for count in (RAMP_FROM, RAMP_TO):
            with self.subTest(count=count):
                received = frozenset((connection, 1) for connection in range(count))
                live = set(received)
                endpoint = SimpleNamespace(streams=received, held_posts=lambda: frozenset(live))
                host_memory.held_exactly(endpoint, count)
                live.remove((0, 1))
                with self.assertRaises(AssertionError):
                    host_memory.held_exactly(endpoint, count)

    def test_the_same_model_listing_must_stay_open_through_sampling(self):
        calls = {(0, 1)}
        for before, after in ((set(), set()), (calls, set()), (calls, {(0, 3)}), (calls, {(1, 1)}), (calls, calls)):
            with self.subTest(before=before, after=after):
                live = set(before)
                endpoint = SimpleNamespace(
                    request_headers=[{b":path": b"/v1/models"}],
                    held_listings=lambda path: frozenset(live) if path == b"/v1/models" else frozenset(),
                )
                expected = contextlib.nullcontext() if before and before == after else self.assertRaises(AssertionError)
                with expected, host_memory.held_model_listing(endpoint):
                    live.clear()
                    live.update(after)


class CleanRampTest(unittest.TestCase):
    def test_ci_91_only_a_clean_ramp_counts_toward_the_verdict(self):
        outcome_cases = (
            ("every run clean", ["ok"] * RAMP_RUNS, RAMP_RUNS),
            ("failure before the reading, every run", ["before"] * RAMP_RUNS, 0),
            ("held-count shortfall, every run", ["held"] * RAMP_RUNS, 0),
            ("failure at teardown, every run", ["teardown"] * RAMP_RUNS, 0),
            ("teardown failures cannot make up the minimum", ["ok", "ok", "teardown", "teardown", "teardown"], 2),
            ("failures before the reading cannot make up the minimum", ["ok", "ok", "before", "held", "before"], 2),
            ("clean runs reach the minimum", ["ok", "ok", "ok", "teardown", "before"], 3),
        )
        for name, outcomes, counted in outcome_cases:
            with self.subTest(case=name):
                fake, started = scripted_ramp(outcomes)
                result = quietly(lambda: ramp_runs(Path("rui"), Path("root"), raise_limit=lambda: FIXTURE_DESCRIPTORS,
                                                   open_ramp=fake))
                self.assertEqual(started, outcomes)
                if counted == 0:
                    self.assertIsInstance(result, str)
                    self.assertIn(FAILURES[outcomes[-1]], result)
                    judged = verdict(result)
                    self.assertFalse(judged.within)
                    self.assertIsNone(judged.per_agent)
                    self.assertTrue(judged.line.startswith("Host memory gate failed: per-agent cost not measured: "))
                    continue
                self.assertIsInstance(result, list)
                self.assertEqual(len(result), counted)
                if counted < MIN_RAMP_RUNS:
                    judged = verdict(result)
                    self.assertFalse(judged.within)
                    self.assertIsNone(judged.per_agent)
                    self.assertIn(f"{counted} of {RAMP_RUNS} ramp runs completed", judged.line)
                else:
                    self.assertTrue(verdict(result, MIXED_WITHIN, budget=10**9).within)

        shortfall_cases = (
            (FIXTURE_DESCRIPTORS, None),
            (FIXTURE_DESCRIPTORS + 1, None),
            (resource.RLIM_INFINITY, None),
            (FIXTURE_DESCRIPTORS - 1, f"{FIXTURE_DESCRIPTORS - 1:,}"),
        )
        for limit, shown in shortfall_cases:
            with self.subTest(descriptor_limit=limit):
                fake, started = scripted_ramp(["ok"] * RAMP_RUNS)
                result = quietly(lambda: ramp_runs(Path("rui"), Path("root"), raise_limit=lambda: limit, open_ramp=fake))
                if shown is None:
                    self.assertIsInstance(result, list)
                    self.assertEqual(len(started), RAMP_RUNS)
                else:
                    self.assertIsInstance(result, str)
                    self.assertIn("fixture's descriptor limit", result)
                    self.assertIn(shown, result)
                    self.assertIn(f"{FIXTURE_DESCRIPTORS:,}", result)
                    self.assertEqual(started, [])

        class Refused:
            def __init__(self, binary, root, store):
                pass

            def __enter__(self):
                raise RuntimeError(f"Host exited before ready; stdout=b''; stderr_tail=b'{HOST_REFUSAL}'")

            def __exit__(self, *exc):
                return False

        result = quietly(lambda: ramp_runs(Path("rui"), Path("root"), raise_limit=lambda: FIXTURE_DESCRIPTORS, open_ramp=Refused))
        self.assertIsInstance(result, str)
        self.assertIn("rui: Host cannot start: descriptor soft limit 64 is below the minimum intake requirement", result)
        judged = verdict(result)
        self.assertFalse(judged.within)
        self.assertIsNone(judged.per_agent)
        self.assertIn("Host cannot start", judged.line)

        raise_cases = (
            ("soft below hard is raised to hard", 1024, 4096, False, 4096, [(resource.RLIMIT_NOFILE, (4096, 4096))]),
            ("a refused raise keeps the soft limit", 1024, 4096, True, 1024, [(resource.RLIMIT_NOFILE, (4096, 4096))]),
            ("soft equal to hard is left alone", 4096, 4096, False, 4096, []),
        )
        for name, soft, hard, refuse, returned, calls in raise_cases:
            with self.subTest(case=name):
                self.assertEqual(raise_once(soft, hard, refuse), (returned, calls))


class RestoredProcessStateTest(unittest.TestCase):
    def test_ci_96_argv_and_cpus_return_after_a_failed_run(self):
        argv, affinity = list(sys.argv), os.sched_getaffinity(0)
        target = {min(affinity)}
        with self.assertRaises(RuntimeError):
            with restored_process_state():
                sys.argv = ["loop_cost", "measured"]
                os.sched_setaffinity(0, target)
                raise RuntimeError("measure failed")
        self.assertEqual(sys.argv, argv)
        self.assertEqual(os.sched_getaffinity(0), affinity)


class MemoryTableTest(unittest.TestCase):
    def test_too_few_ramps_leave_all_medians_diagnostic(self):
        ramps = [Ramp(5000, 8000), Ramp(5900, 8400)]
        peaks = [11_000, 13_000]
        judged = verdict(ramps, peaks)
        text = summary("test", MACHINE, Readings({MIXED_ROW: peaks}, ramps), judged)
        self.assertFalse(judged.within)
        self.assertIn(f"| {RAMP_TO:,} agents waiting on the model | Private_Dirty | 2 | 8200 | 8000-8400 |", text)
        self.assertIn(f"| {MIXED_ROW} | Private_Dirty | 2 | 12000 | 11000-13000 |", text)
        self.assertIn("All rows are diagnostic", text)
        self.assertIn("average the two middle values", text)
        self.assertNotIn("higher middle", text)
        self.assertTrue(text.endswith(judged.line))

    def test_waiting_total_and_paired_growth_use_their_own_upper_middles(self):
        ramps = [Ramp(5000, 8000), Ramp(5900, 8400), Ramp(6400, 8400), Ramp(3900, 8000)]
        readings = Readings({MIXED_ROW: MIXED_WITHIN, "Empty Host": [10, 20]}, ramps)
        judged = verdict(ramps, MIXED_WITHIN, budget=6 * 1024, waiting_budget=8300 * 1024)
        text = summary("test", MACHINE, readings, judged)
        self.assertFalse(judged.within)
        self.assertIn(f"| {RAMP_TO:,} agents waiting on the model | Private_Dirty | 4 | 8400 | 8000-8400 |", text)
        self.assertIn("higher middle value", text)
        self.assertNotIn("All rows are diagnostic", text)
        self.assertIn(f"{RAMP_TO:,} waiting agents take {8400 * 1024:,} bytes", judged.line)
        self.assertEqual(judged.per_agent, 3000 * 1024 // ADDED_AGENTS)
        self.assertIn(f"{judged.per_agent:,} bytes median of 4", text)
        self.assertIn("| Empty Host | Private_Dirty | 2 | 15 | 10-20 |", text)
        self.assertTrue(text.endswith(judged.line))

    def test_mixed_row_reports_the_peak_that_decides_the_verdict(self):
        ramps = [ramp_of(SMALL_DELTA)] * RAMP_RUNS
        peaks = [11_000, 13_000, 11_000, 13_000]
        budget = 12_500 * 1024
        judged = verdict(ramps, peaks, mixed_budget=budget)
        text = summary("test", MACHINE, Readings({MIXED_ROW: peaks}, ramps), judged)
        self.assertFalse(judged.within)
        self.assertIn(f"| {MIXED_ROW} | Private_Dirty | 4 | 13000 | 11000-13000 |", text)
        self.assertIn(f"{13_000 * 1024:,} bytes, past the {budget:,}-byte mixed-workload budget", text)

    def test_ci_92_memory_table_and_exit_status_over_its_rows(self):
        version = "rui 0.70.0 (abc123)"
        ramps = [ramp_of(SMALL_DELTA)] * RAMP_RUNS
        peak = MIXED_BUDGET // 1024
        mixed = [peak]
        judged = verdict(ramps, mixed)

        with self.subTest(case="measured ramp with every publish-only row measured"):
            readings = Readings({"Empty Host": [2188, 2184, 2192], "Model listing held at start": [10, 20],
                                 "MCP tool listing held at start": [30, 40], MIXED_ROW: mixed}, ramps)
            text = summary(version, MACHINE, readings, judged)
            self.assertIn(f"Measured on {version} on ubuntu24 20261101.1, Example CPU @ 2.10GHz, "
                          "kernel 6.8.0, glibc 2.39.", text)
            self.assertIn("| Empty Host | Private_Dirty | 3 | 2188 | 2184-2192 |", text)
            self.assertIn(f"| {RAMP_FROM:,} agents waiting on the model | Private_Dirty | {RAMP_RUNS} |", text)
            self.assertIn(f"| {RAMP_TO:,} agents waiting on the model | Private_Dirty | {RAMP_RUNS} |", text)
            self.assertIn(f"| {MIXED_ROW} | Private_Dirty | 1 | {peak} | {peak}-{peak} |", text)
            self.assertIn("| Model listing held at start | Anonymous | 2 | 15 | 10-20 |", text)
            self.assertIn(f"Per agent ({RAMP_FROM:,} -> {RAMP_TO:,} waiting agents, same Host): {judged.per_agent:,} bytes "
                          f"median of {RAMP_RUNS}", text)
            self.assertIn(COMPARABLE, text)
            self.assertTrue(text.endswith(judged.line))

        with self.subTest(case="ramp did not run"):
            not_run = verdict("no ramp run started")
            text = summary(version, MACHINE, Readings({}, "no ramp run started"), not_run)
            self.assertIn(f"| {RAMP_TO:,} agents waiting on the model | Private_Dirty | not measured: no ramp run started | | |", text)
            self.assertIn(f"Per agent ({RAMP_FROM:,} -> {RAMP_TO:,} waiting agents, same Host): not measured.", text)
            self.assertTrue(text.endswith(not_run.line))

        with self.subTest(case="publish-only failure leaves the verdict and its line as they were"):
            text = summary(version, MACHINE, Readings({"Empty Host": "timed out | twice", MIXED_ROW: mixed}, ramps), judged)
            self.assertIn("| Empty Host | Private_Dirty | not measured: timed out / twice | | |", text)
            self.assertTrue(judged.within)
            self.assertTrue(text.endswith(judged.line))

        with self.subTest(case="mixed row follows the final waiting row"):
            self.assertEqual(SCENARIOS[1].name, MIXED_ROW)
            readings = Readings({MIXED_ROW: mixed}, ramps)
            text = summary(version, MACHINE, readings, judged)
            self.assertLess(text.index(f"| {RAMP_TO:,} agents waiting on the model |"), text.index(f"| {MIXED_ROW} |"))

        with self.subTest(case="scenario rows have distinct names and smaps fields"):
            self.assertEqual(len({scenario.name for scenario in SCENARIOS}), len(SCENARIOS))
            self.assertTrue({scenario.metric for scenario in SCENARIOS} <= {"Private_Dirty", "Anonymous"})

        with self.subTest(case="absent binary is not measured and exits 1"):
            with tempfile.TemporaryDirectory() as directory:
                result = run_main(Path(directory) / "absent-rui")
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertTrue(result.stdout.startswith("### Host memory\n\nNot measured: "), result.stdout)
            self.assertIn("not measured", result.stdout)
            self.assertIn("not measured", result.stderr)

        with self.subTest(case="notes file gets the same text"):
            with tempfile.TemporaryDirectory() as directory:
                notes = Path(directory) / "notes.md"
                result = run_main(Path(directory) / "absent-rui", {**os.environ, "RUI_HOST_MEMORY_NOTES": str(notes)})
                self.assertEqual(result.returncode, 1)
                self.assertEqual(notes.read_text(), result.stdout)


class McpListingTest(unittest.TestCase):
    def test_long_store_and_short_interface_survive_until_listing_stops(self):
        with tempfile.TemporaryDirectory(prefix="long-" + "x" * 100) as directory:
            root = Path(directory)
            store = root / "store"
            binary = root / "host-fixture"
            binary.write_text(f"#!{sys.executable}\n" + """
import json, pathlib, socket, sys, urllib.parse
stream = sys.stdin.buffer
settings = json.loads(stream.read(int.from_bytes(stream.read(4), 'big')))
store = pathlib.Path(settings['store']['sqlite']['dir'])
store.mkdir()
(store / 'settings').write_text(json.dumps(settings))
url = urllib.parse.urlsplit(settings['tools']['mcp']['silent']['url'])
with socket.create_connection((url.hostname, url.port)) as conn:
    conn.recv(1)
""")
            binary.chmod(0o700)
            with self.assertRaisesRegex(RuntimeError, "abort reading"):
                with mcp_listing(binary, root, store):
                    settings = json.loads((store / "settings").read_text())
                    runtime = Path(settings["interface"]["dir"])
                    self.assertTrue(runtime.is_dir())
                    self.assertLessEqual(len(os.fsencode(runtime)), 94)
                    self.assertFalse(runtime.is_relative_to(root))
                    raise RuntimeError("abort reading")
            self.assertFalse(runtime.exists())
            self.assertTrue(store.is_dir())


if __name__ == "__main__":
    unittest.main()
