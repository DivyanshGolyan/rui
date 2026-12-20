from pathlib import Path
import contextlib
import io
import os
import resource
import subprocess
import sys
import tempfile
import unittest

from host_memory import (BUSY_BUDGET, BUSY_ROW, COMPARABLE, FIXTURE_DESCRIPTORS, HEADLINE_AGENTS, HEADLINE_BUDGET,
                         MIN_RAMP_RUNS, PER_AGENT_BUDGET, RAMP_FROM, RAMP_RUNS, RAMP_TO, RUNS, Ramp, Readings, SCENARIOS,
                         Work, raise_descriptor_limit, ramp_runs, summary, verdict)

MACHINE = {"image": "ubuntu24 20261101.1", "cpu": "Example CPU @ 2.10GHz", "kernel": "6.8.0", "glibc": "glibc 2.39"}
BUDGET_KIB = (RAMP_TO - RAMP_FROM) * PER_AGENT_BUDGET // 1024
BASE = 3_000
HEADLINE_KIB = HEADLINE_BUDGET // 1024
BUSY_KIB = BUSY_BUDGET // 1024
BUSY_WITHIN = [10_000] * RUNS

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
    def test_ci_90_per_agent_verdict_over_its_whole_domain(self):
        over_by_one = BUDGET_KIB + 1
        cases = (
            ("median well within budget", runs(3000, 3000, 3000, 3000, 3000), True, 3000 * 1024 // 900, "median of 5"),
            ("median exactly at budget", runs(*[BUDGET_KIB] * 5), True, PER_AGENT_BUDGET, "within"),
            ("median 1 KiB of slope over budget", runs(*[over_by_one] * 5), False, 4097, "4,096-byte budget"),
            ("bimodal step at ramp_from cannot lower an over-budget median", runs(
                over_by_one, over_by_one, over_by_one, over_by_one, over_by_one - 200), False, 4097, "4,096-byte budget"),
            ("bimodal step at ramp_to cannot raise a within median", runs(
                BUDGET_KIB, BUDGET_KIB, BUDGET_KIB, BUDGET_KIB, BUDGET_KIB + 200), True, PER_AGENT_BUDGET, "within"),
            (f"{MIN_RAMP_RUNS} of {RAMP_RUNS} runs is measured", runs(3000, 3100, 2900), True, 3000 * 1024 // 900,
             f"median of {MIN_RAMP_RUNS}"),
            (f"one run short of {MIN_RAMP_RUNS}", runs(*[3000] * (MIN_RAMP_RUNS - 1)), False, None,
             f"{MIN_RAMP_RUNS - 1} of {RAMP_RUNS} ramp runs completed"),
            ("no ramp completed", [], False, None, f"0 of {RAMP_RUNS} ramp runs completed"),
            ("negative slope is measured and reported as is", runs(-1000, -1000, -1000, -1000, -1000), True,
             -1000 * 1024 // 900, "bytes"),
            ("an even run count takes the upper middle", runs(BUDGET_KIB, BUDGET_KIB, over_by_one, over_by_one),
             False, 4097, "4,097 bytes"),
            ("a not-measured reason fails and is quoted", "the model listing never held", False, None,
             "per-agent cost not measured: the model listing never held"),
            ("total exactly at the headline budget", [Ramp(HEADLINE_KIB - 3000, HEADLINE_KIB)] * 5, True,
             3000 * 1024 // 900, "within the 8,500,000-byte headline budget"),
            ("total 1 KiB over the headline budget fails though per agent is within",
             [Ramp(HEADLINE_KIB - 2999, HEADLINE_KIB + 1)] * 5, False, 3000 * 1024 // 900,
             "past the 8,500,000-byte headline budget"),
            ("one low run cannot pull an over-headline median under", [Ramp(4000, HEADLINE_KIB + 1)] * 4 +
             [Ramp(1000, 4000)], False, (HEADLINE_KIB + 1 - 4000) * 1024 // 900, "past the 8,500,000-byte headline budget"),
        )
        for name, ramps, passes, per_agent, fragment in cases:
            with self.subTest(case=name):
                judged = verdict(ramps, BUSY_WITHIN)
                self.assertEqual(judged.within, passes)
                self.assertEqual(judged.per_agent, per_agent)
                self.assertIn(fragment, judged.line)
                self.assertTrue(judged.line.startswith("Host memory gate " + ("passed" if passes else "failed")), judged.line)


class BusyVerdictTest(unittest.TestCase):
    def test_ci_95_busy_verdict_over_its_whole_domain(self):
        good = runs(3000, 3000, 3000, 3000, 3000)
        busy_row = f"{BUSY_ROW} take "
        cases = (
            ("busy median well within budget", good, [10_000] * RUNS, True,
             f"{busy_row}10,240,000 bytes, within the 12,000,000-byte busy budget."),
            ("busy median exactly at budget", good, [BUSY_KIB] * RUNS, True,
             f"{busy_row}11,999,232 bytes, within the 12,000,000-byte busy budget."),
            ("busy median 1 KiB over budget fails though the waiting agents pass", good, [BUSY_KIB + 1] * RUNS, False,
             f"{busy_row}12,000,256 bytes, past the 12,000,000-byte busy budget."),
            ("one high busy run cannot fail a within median", good, [10_000] * 4 + [12_000] * 3, True,
             f"{busy_row}10,240,000 bytes, within"),
            ("one low busy run cannot pass an over-budget median", good, [12_000] * 4 + [1_000] * 3, False,
             f"{busy_row}12,288,000 bytes, past"),
            ("busy not measured fails and is quoted", good, "a Bash call did not print 'worked'", False,
             f"The row for {BUSY_ROW} was not measured: a Bash call did not print 'worked'."),
            ("busy row absent fails", good, "not run", False, f"was not measured: not run."),
            ("failed per-agent measure fails whatever busy reads", "the model listing never held", [10_000] * RUNS,
             False, "per-agent cost not measured: the model listing never held"),
            ("too few ramp runs fails whatever busy reads", runs(3000), [10_000] * RUNS, False,
             "1 of 5 ramp runs completed"),
        )
        for name, ramps, busy_runs, passes, fragment in cases:
            with self.subTest(case=name):
                judged = verdict(ramps, busy_runs)
                self.assertEqual(judged.within, passes)
                self.assertIn(fragment, judged.line)
                self.assertTrue(judged.line.startswith("Host memory gate " + ("passed" if passes else "failed")), judged.line)

        with self.subTest(case="a measured busy row keeps the per-agent figure in the line"):
            judged = verdict(good, "not run")
            self.assertIsNotNone(judged.per_agent)
            self.assertIn(f"an agent waiting on the model costs {judged.per_agent:,} bytes", judged.line)


class HeadlineTest(unittest.TestCase):
    def test_ci_93_readme_headline_is_the_gated_budget(self):
        readme = (Path(__file__).resolve().parents[2] / "README.md").read_text()
        headline = f"Run {HEADLINE_AGENTS:,} agents from your app in {HEADLINE_BUDGET / 1_000_000:g} MB."
        self.assertIn("\n" + headline + "\n", readme)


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
                    self.assertTrue(verdict(result, BUSY_WITHIN, budget=10**9).within)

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

        @contextlib.contextmanager
        def refused(binary, root, store):
            raise RuntimeError(f"Host exited before ready; stdout=b''; stderr_tail=b'{HOST_REFUSAL}'")
            yield  # pragma: no cover

        result = quietly(lambda: ramp_runs(Path("rui"), Path("root"), raise_limit=lambda: FIXTURE_DESCRIPTORS, open_ramp=refused))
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


class WorkTest(unittest.TestCase):
    def test_ci_94_busy_row_counts_only_bash_that_printed(self):
        def request(last):
            return {"input": [{"role": "developer", "content": [{"type": "input_text", "text": "system"}]}, last,
                              {"role": "developer", "content": [{"type": "input_text", "text": "context"}]}]}

        def output(text):
            return request({"type": "function_call_output", "call_id": "c", "output": text})

        def user(text):
            return request({"role": "user", "content": [{"type": "input_text", "text": text}]})

        cases = (
            ("work message gets a Bash call", user("work0-1"), b"function_call", 0, 0, None),
            ("wait message is held open", user("wait-1"), None, 0, 1, None),
            ("successful Bash counts", output("Bash succeeded. Exit code: 0.\nstdout:\nworked"), b"done", 1, 0, None),
            ("failed Bash fails the row", output("Bash failed. Exit code: 1.\nstderr:\nno"), b"done", 0, 0, "Bash failed"),
            ("refused Bash fails the row", output("Bash was not run: refused"), b"done", 0, 0, "not run"),
        )
        for name, sent, payload, answered, held, failure in cases:
            with self.subTest(case=name):
                work = Work(Path("gate"), Path("started"))
                answer = work(sent, 1)
                if payload is None:
                    self.assertIsNone(answer)
                else:
                    self.assertIn(payload, answer)
                self.assertEqual((work.answered, work.held), (answered, held))
                if failure is None:
                    self.assertTrue(work.reached(answered, "answered"))
                else:
                    with self.assertRaisesRegex(AssertionError, failure):
                        work.reached(0, "answered")


class MemoryTableTest(unittest.TestCase):
    def test_ci_92_memory_table_and_exit_status_over_its_rows(self):
        version = "rui 0.70.0 (abc123)"
        ramps = runs(3000, 3000, 3000, 3000, 3000)
        judged = verdict(ramps, BUSY_WITHIN)

        with self.subTest(case="measured ramp with every publish-only row measured"):
            readings = Readings({"Empty Host": [2188, 2184, 2192], "Model listing held at start": [10, 20],
                                 "MCP tool listing held at start": [30, 40], BUSY_ROW: [10000] * 7}, ramps)
            text = summary(version, MACHINE, readings, judged)
            self.assertIn(f"Measured on {version} on ubuntu24 20261101.1, Example CPU @ 2.10GHz, "
                          "kernel 6.8.0, glibc 2.39.", text)
            self.assertIn("| Empty Host | Private_Dirty | 3 | 2188 | 2184-2192 |", text)
            self.assertIn("| 100 agents waiting on the model | Private_Dirty | 5 |", text)
            self.assertIn("| 1,000 agents waiting on the model | Private_Dirty | 5 |", text)
            self.assertIn(f"| {BUSY_ROW} | Private_Dirty | 7 | 10000 | 10000-10000 |", text)
            self.assertIn("| Model listing held at start | Anonymous | 2 | 15 | 10-20 |", text)
            self.assertIn(f"Per agent ({RAMP_FROM:,} -> {RAMP_TO:,} waiting agents, same Host): {judged.per_agent:,} bytes "
                          "median of 5", text)
            self.assertIn(COMPARABLE, text)
            self.assertTrue(text.endswith(judged.line))

        with self.subTest(case="ramp did not run"):
            not_run = verdict("no ramp run started")
            text = summary(version, MACHINE, Readings({}, "no ramp run started"), not_run)
            self.assertIn("| 1,000 agents waiting on the model | Private_Dirty | not measured: no ramp run started | | |", text)
            self.assertIn(f"Per agent ({RAMP_FROM:,} -> {RAMP_TO:,} waiting agents, same Host): not measured.", text)
            self.assertTrue(text.endswith(not_run.line))

        with self.subTest(case="publish-only failure leaves the verdict and its line as they were"):
            text = summary(version, MACHINE, Readings({"Empty Host": "timed out | twice"}, ramps), judged)
            self.assertIn("| Empty Host | Private_Dirty | not measured: timed out / twice | | |", text)
            self.assertTrue(judged.within)
            self.assertTrue(text.endswith(judged.line))

        with self.subTest(case="busy row follows the 1,000 agent row"):
            self.assertEqual(SCENARIOS[1].name, BUSY_ROW)
            readings = Readings({}, ramps)
            text = summary(version, MACHINE, readings, judged)
            self.assertLess(text.index("| 1,000 agents waiting on the model |"), text.index(f"| {BUSY_ROW} |"))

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


if __name__ == "__main__":
    unittest.main()
