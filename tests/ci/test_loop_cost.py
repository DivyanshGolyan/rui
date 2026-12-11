import json
import os
import tempfile
import threading
import unittest
from pathlib import Path

import loop_cost

BENCH = loop_cost.PROFILES["bench"]


def run(engine="mysql", loop_s=4.0, server_ms=400.0, calls=100, **extra):
    result = {"engine": engine, "agents": 25, "turns": 1, "calls": calls, "elapsed_s": 10.0,
              "loop_cpu_s": loop_s / 10, "host_cpu_s": loop_s / 5}
    if engine == "mysql":
        result["server"] = {"statements": 1200, "cpu_ms": server_ms, "wait_ms": server_ms * 1.2}
    return result | extra


def request(agent, outputs):
    items = [{"role": "user", "content": [{"text": loop_cost.user_text(agent, 0)}]}]
    items += [{"type": "function_call_output", "output": "ok"}] * outputs
    return json.dumps({"input": items}).encode()


class ModelTest(unittest.TestCase):
    def test_classify_names_the_agent_and_the_turns_last_call(self):
        for outputs, last in ((0, False), (BENCH.calls_per_turn - 2, False), (BENCH.calls_per_turn - 1, True)):
            with self.subTest(outputs=outputs):
                self.assertEqual(loop_cost.classify(request(417, outputs), BENCH.calls_per_turn), loop_cost.Request(417, last))

    def test_classify_counts_only_tool_results_after_the_latest_user_message(self):
        earlier = request(3, BENCH.calls_per_turn - 1)[:-2]
        body = earlier + b"," + request(3, 0)[len(b'{"input": ['):]
        self.assertEqual(loop_cost.classify(body, BENCH.calls_per_turn), loop_cost.Request(3, False))

    def test_classify_leaves_unknown_requests_unowned(self):
        self.assertEqual(loop_cost.classify(b'{"input":[]}', BENCH.calls_per_turn), loop_cost.Request(None, False))

    def test_events_wait_for_the_first_token_then_follow_the_token_rate(self):
        first = loop_cost.FIRST_TOKEN_S
        self.assertEqual(loop_cost.due_events(10.0, 10.0 + first - 0.01, 50), 0)
        self.assertEqual(loop_cost.due_events(10.0, 10.0 + first, 50), 1)
        self.assertEqual(loop_cost.due_events(10.0, 10.0 + first + 1.0, 50), loop_cost.TOKENS_PER_S + 1)
        self.assertEqual(loop_cost.due_events(10.0, 10.0 + first + 60, 50), 50)

    def test_streamed_reply_ends_with_a_bash_call_unless_last(self):
        def items(events):
            done = [json.loads(e[6:]) for e in events if e.startswith(b"data: {")]
            return [p["item"]["type"] for p in done if p["type"] == "response.output_item.done"]

        self.assertEqual(items(loop_cost.sse_events("r1", True, BENCH, 1)), ["message", "function_call"])
        self.assertEqual(items(loop_cost.sse_events("r1", False, BENCH, 1)), ["message"])
        self.assertEqual(loop_cost.sse_events("r1", False, BENCH, 1)[-1], b"data: [DONE]\n\n")

    def test_profiles_size_replies_and_tool_output(self):
        def done(events, kind):
            payloads = [json.loads(e[6:]) for e in events if e.startswith(b"data: {")]
            return next(p["item"] for p in payloads if p["type"] == "response.output_item.done" and p["item"]["type"] == kind)

        real = loop_cost.PROFILES["real"]
        for profile in (BENCH, real):
            with self.subTest(profile=profile):
                message = done(loop_cost.sse_events("r1", True, profile, 1), "message")
                self.assertEqual(len(message["content"][0]["text"]), profile.reply_bytes)
        self.assertIn("head -c 4096", real.command(1))
        self.assertIn(f"head -c {150 * 1024}", real.command(real.big_every))
        self.assertEqual(BENCH.command(1), BENCH.command(16))


class CostTest(unittest.TestCase):
    def test_loop_is_the_busiest_thread(self):
        self.assertEqual(loop_cost.loop_thread({"10": 0.5, "12": 3.25, "13": 1.0}), ("12", 3.25))

    def test_server_cost_is_the_runs_difference(self):
        before = loop_cost.digest_totals("100\t2000000000\t5000000000\n")
        after = loop_cost.digest_totals("1300\t402000000000\t485000000000\n")
        self.assertEqual(loop_cost.server_delta(before, after), {"statements": 1200, "cpu_ms": 400.0, "wait_ms": 480.0})

    def test_per_call_divides_by_model_calls(self):
        self.assertEqual(loop_cost.per_call(run()), {
            "calls": 100, "elapsed_s": 10.0, "calls_per_s": 10.0, "loop_ms_per_call": 4.0, "host_ms_per_call": 8.0,
            "connection_ms_per_call": 100.0, "server_cpu_ms_per_call": 4.0, "server_wait_ms_per_call": 4.8, "statements_per_call": 12.0})
        self.assertNotIn("server_cpu_ms_per_call", loop_cost.per_call(run("sqlite")))

    def test_compare_gates_loop_server_cpu_and_connection_time(self):
        for head, regressed in (({}, []), ({"loop_s": 4.39}, []), ({"loop_s": 4.5}, ["loop_ms_per_call"]),
                                ({"server_ms": 500.0}, ["server_cpu_ms_per_call"]), ({"elapsed_s": 10.9}, []),
                                ({"elapsed_s": 30.0}, ["connection_ms_per_call"])):
            with self.subTest(head=head):
                self.assertEqual(loop_cost.compare([run()], [run(**head)]).regressed, regressed)
        self.assertEqual(loop_cost.compare([run("sqlite")], [run("sqlite", elapsed_s=30.0)]).regressed, [])

    def test_compare_fails_any_rise_in_statements_per_call(self):
        def statements(count):
            return run(server_ms=400.0) | {"server": {"statements": count, "cpu_ms": 400.0, "wait_ms": 480.0}}

        for head, regressed in ((1200, []), (1240, []), (1260, ["statements_per_call"]), (900, [])):
            with self.subTest(head=head):
                self.assertEqual(loop_cost.compare([statements(1200)], [statements(head)]).regressed, regressed)

    def test_compare_shows_the_target_beside_its_measures(self):
        lines = loop_cost.compare([run()], [run()]).lines
        self.assertTrue(any(line.startswith("statements_per_call") and line.endswith("target 24") for line in lines))
        self.assertTrue(any(line.startswith("connection_ms_per_call") and line.endswith("target 10") for line in lines))
        self.assertFalse(any(line.startswith("loop_ms_per_call") and "target" in line for line in lines))

    def test_compare_judges_medians(self):
        base = [run(loop_s=4.0), run(loop_s=4.1), run(loop_s=9.0)]
        head = [run(loop_s=4.2), run(loop_s=20.0), run(loop_s=4.3)]
        self.assertEqual(loop_cost.compare(base, head).regressed, [])

    def test_compare_refuses_runs_of_different_workloads(self):
        self.assertEqual(loop_cost.compare([run(), run()], [run(), run()]).regressed, [])
        for base, head in (([run("sqlite")], [run()]), ([run()], [run(agents=1000)]), ([run()], [run(turns=2)]),
                           ([run(), run(agents=1000)], [run()]), ([run()], [run(), run(turns=2)]),
                           ([run()], [run(profile="real")])):
            label = [loop_cost.workload(r) for r in base + head]
            with self.subTest(runs=label), self.assertRaises(ValueError):
                loop_cost.compare(base, head)

class FailingMysql:
    url = "mysql://unused/rui_loop_cost_x"

    def __init__(self):
        self.dropped = False

    def create(self, rui):
        raise RuntimeError("database refused")

    def drop(self):
        self.dropped = True


class SetupFailureTest(unittest.TestCase):
    def measure(self, rui, mysql=None):
        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        every = os.sched_getaffinity(0)
        refused = []

        def attempt():
            try:
                loop_cost.measure(Path(rui), "mysql" if mysql else "sqlite", 1, 1, (every, every), mysql, scratch)
            except RuntimeError as error:
                refused.append(error)

        thread = threading.Thread(target=attempt, daemon=True)
        thread.start()
        thread.join(60)
        self.assertFalse(thread.is_alive(), "measure hung after a setup failure")
        self.assertEqual(list(scratch.iterdir()), [])
        self.assertEqual(len(refused), 1)
        return refused[0]

    def test_a_refused_database_is_reported_and_dropped(self):
        mysql = FailingMysql()
        self.assertIsInstance(self.measure("/bin/false", mysql), RuntimeError)
        self.assertTrue(mysql.dropped)

    def test_a_host_that_never_starts_is_reported(self):
        self.measure("/bin/false")


if __name__ == "__main__":
    unittest.main()
