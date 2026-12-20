import json
import os
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

import h2.connection
import h2.errors
import loop_cost
import mixed_workload

BENCH = loop_cost.PROFILES["bench"]


def run(engine="mysql", loop_s=4.0, server_ms=400.0, calls=100, **extra):
    result = {"engine": engine, "agents": 25, "turns": 1, "calls": calls, "elapsed_s": 10.0,
              "loop_cpu_s": loop_s / 10, "host_cpu_s": loop_s / 5}
    if engine == "mysql":
        result["server"] = {"statements": 1200, "cpu_ms": server_ms, "wait_ms": server_ms * 1.2}
    return result | extra


def request(agent, outputs):
    items = [{"role": "user", "content": [{"text": mixed_workload.user_text(agent, 0)}]}]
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

        self.assertEqual(items(loop_cost.sse_events("r1", True, BENCH)), ["message", "function_call"])
        self.assertEqual(items(loop_cost.sse_events("r1", False, BENCH)), ["message"])
        self.assertEqual(loop_cost.sse_events("r1", False, BENCH)[-1], b"data: [DONE]\n\n")

    def test_profiles_size_replies_and_tool_output(self):
        def done(events, kind):
            payloads = [json.loads(e[6:]) for e in events if e.startswith(b"data: {")]
            return next(p["item"] for p in payloads if p["type"] == "response.output_item.done" and p["item"]["type"] == kind)

        for name, profile in loop_cost.PROFILES.items():
            with self.subTest(profile=name):
                events = loop_cost.sse_events("r1", True, profile)
                self.assertEqual(len(done(events, "message")["content"][0]["text"]), profile.reply_bytes)
                self.assertEqual(json.loads(done(events, "function_call")["arguments"])["cmd"], profile.command)
        real = loop_cost.PROFILES["real"]
        self.assertIn(f"head -c {real.output_bytes}", real.command)

class CostTest(unittest.TestCase):
    def test_mysql_latency_splits_elapsed_time_and_replaces_only_the_commit_timer(self):
        cost = {"query_ms": 8000, "commit_ms": 100, "inline_commits": 5,
                "round_trips": 500, "sql_bytes": 12300, "calls_per_committed_group": [25, 50, 25]}
        local = run(mysql_cost=cost, commits=100, added_rtt_ms=0)
        delayed = local | {"added_rtt_ms": 0.5}
        row = loop_cost.per_call(delayed)
        self.assertEqual(row["outside_queries_ms_per_call"], 20)
        self.assertEqual(row["query_gap_ms_per_call"], 75.2)
        self.assertEqual(row["modeled_3ms_commit_ms_per_call"], 102)
        self.assertNotIn("modeled_3ms_commit_ms_per_call", loop_cost.per_call(local))
        for other in (local, run(), delayed | {"added_rtt_ms": 1}):
            with self.assertRaisesRegex(ValueError, "workload"):
                loop_cost.compare([delayed], [other])

    def test_compare_reports_commit_causes_only_for_fully_measured_sides(self):
        cost = {"query_ms": 8000, "commit_ms": 100, "inline_commits": 5,
                "round_trips": 500, "sql_bytes": 12300, "calls_per_committed_group": [25, 50, 25]}
        legacy = run(mysql_cost=cost, commits=100, added_rtt_ms=0.5)

        def measured(count):
            causes = {"queue_observation": count, "pass_end": 100 - count}
            return legacy | {"mysql_cost": cost | {"commit_causes": causes}}

        current = [measured(20), measured(40)]
        key = "commit_queue_observation_per_call"
        for base, head, expected in (([legacy], current, ["n/a", "0.3", "n/a"]),
                                     (current, [legacy], ["0.3", "n/a", "n/a"]),
                                     ([legacy, measured(0)], current, ["n/a", "0.3", "n/a"]),
                                     (current, [measured(0)], ["0.3", "0", "-100.0%"]),
                                     ([legacy], [legacy], None)):
            with self.subTest(expected=expected):
                report = loop_cost.compare(base, head)
                self.assertEqual(report.regressed, [])
                rows = [line.split()[1:] for line in report.lines if line.startswith(key)]
                self.assertEqual(rows, [] if expected is None else [expected])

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

    def test_per_call_splits_server_cpu_by_target_list_and_counts_commits(self):
        row = loop_cost.per_call(run(off_list={"statements": 500, "cpu_ms": 300.0, "top": []}, commits=150))
        self.assertEqual((row["off_list_cpu_ms_per_call"], row["on_list_cpu_ms_per_call"], row["commits_per_call"]),
                         (3.0, 1.0, 1.5))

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

class TargetListTest(unittest.TestCase):
    def test_only_plain_target_statements_are_on_the_list(self):
        cases = (
            ("START TRANSACTION", True), ("COMMIT", True),
            ("UPDATE `store` SET `commit_seq` = IF ( `epoch` = ? AND `commit_seq` = ? , `commit_seq` + ?, ... ) WHERE `slot` = ?", True),
            ("SELECT `s` . `session_ref` , `state` . `detail` FROM SESSION `s` LEFT JOIN `session_state` `state` ON "
             "`state` . `session_ref` = `s` . `session_ref` WHERE `s` . `session_ref` IN (...)", True),
            ("INSERT INTO `conversation_entry` ( `session_ref` , `session_position` ) VALUES (...)", True),
            ("UPDATE `action_operation` SET `resolution_code` = ? WHERE `action_id` = ?", True),
            ("WITH `said` AS ( SELECT `m` . `session_ref` FROM `admission` `m` ) SELECT * FROM `said`", False),
            ("INSERT INTO `conversation_entry` ( `session_ref` ) SELECT `op` . `session_ref` FROM `model_call` `op`", False),
            ("UPDATE `session_state` SET `state_version` = `state_version` WHERE `session_ref` = ? AND "
             "( ( SELECT CASE WHEN COUNT ( * ) = ? THEN ? END FROM `content` `c` ) < ? )", False),
            ("SELECT `a` . `x` FROM `action_operation` `a` JOIN `model_call` `o` ON ? JOIN SESSION `s` ON ?", False),
            ("INSERT INTO `model_output_item` ( `operation_id` ) VALUES (...)", False),
            ("SELECT `content_id` FROM `content` WHERE `digest` IN (...)", False),
            ("SAVEPOINT `rui_write`", False), ("SELECT ?", False),
            ("CREATE TABLE `store` ( `slot` INT8 NOT NULL )", None), ("ALTER TABLE `turn` ADD COLUMN `x` INT8", None),
            ("SET @? = ? , @? = ?", None), ("SET @r1 = ?", None), ("PREPARE `s00ab` FROM ?", None),
            ("SET NAMES `utf8mb4` COLLATE `utf8mb4_0900_bin`", False), ("EXECUTE `s00ab` USING @`r1`", False))
        for statement, expected in cases:
            with self.subTest(statement=statement[:60]):
                self.assertIs(loop_cost.on_target_list(statement), expected)

    def test_off_list_sums_only_off_list_statements(self):
        digests = [{"count": 10, "cpu_ms": 1.0, "statement": "COMMIT"},
                   {"count": 30, "cpu_ms": 9.0, "statement": "WITH `x` AS ( SELECT ? ) SELECT * FROM `x`"},
                   {"count": 5, "cpu_ms": 2.0, "statement": "SAVEPOINT `rui_write`"},
                   {"count": 1, "cpu_ms": 4.0, "statement": "CREATE TABLE `t` ( `a` INT8 )"}]
        result = loop_cost.off_list(digests)
        self.assertEqual((result["statements"], result["cpu_ms"]), (35, 11.0))
        self.assertEqual([t["count"] for t in result["top"]], [30, 5])

    def test_commits_count_only_commit_digests(self):
        digests = [{"count": 10, "cpu_ms": 1.0, "statement": "COMMIT"},
                   {"count": 7, "cpu_ms": 1.0, "statement": "START TRANSACTION"},
                   {"count": 3, "cpu_ms": 1.0, "statement": "SELECT `commit_seq` FROM `store`"}]
        self.assertEqual(loop_cost.commits(digests), 10)

    def test_digests_cover_only_the_workload_interval(self):
        def sample(digest, n, cpu, elapsed, rows):
            return dict(digest=digest, count=n, cpu_ms=cpu, elapsed_ms=elapsed, rows_examined=rows,
                        statement='SELECT `shared_truncated_prefix`')

        setup = sample('a', 3, 1.5, 2, 10)
        before = [setup, sample('b', 2, .5, 1, 5)]
        new = sample('c', 4, 3, 4, 12)
        after = [setup, sample('b', 12, 2.5, 8, 9), new]
        self.assertEqual(loop_cost.digests_delta(before, after), [sample('b', 10, 2, 7, 4), new])

    def test_compare_fails_any_rise_in_off_list_statements(self):
        def counted(off):
            return run(off_list={"statements": off, "cpu_ms": 100.0, "top": []})

        for head, regressed in ((1200, []), (1230, []), (1300, ["off_list_statements_per_call"]), (900, [])):
            with self.subTest(head=head):
                self.assertEqual(loop_cost.compare([counted(1200)], [counted(head)]).regressed, regressed)


class HostMemoryTest(unittest.TestCase):
    def test_memory_summary_takes_the_peak_and_the_last_sample(self):
        self.assertEqual(loop_cost.memory_summary([3000, 5000, 4000]), {"peak": 5000, "end": 4000})
        with self.assertRaisesRegex(ValueError, "Host exited before the first read"):
            loop_cost.memory_summary([])

    def test_per_call_carries_the_peak_only_when_the_run_measured_it(self):
        self.assertEqual(loop_cost.per_call(run(host_private_dirty_kib={"peak": 10000, "end": 9000}))["host_private_dirty_peak_kib"],
                         10000)
        self.assertNotIn("host_private_dirty_peak_kib", loop_cost.per_call(run()))

    def test_compare_shows_the_peak_without_gating_it(self):
        base = [run(host_private_dirty_kib={"peak": 10000, "end": 9000})]
        head = [run(host_private_dirty_kib={"peak": 20000, "end": 9000}),
                run(host_private_dirty_kib={"peak": 14000, "end": 9000})]
        report = loop_cost.compare(base, head)
        self.assertEqual(report.regressed, [])
        rows = [line.split() for line in report.lines if line.startswith("host_private_dirty_peak_kib")]
        self.assertEqual(rows, [["host_private_dirty_peak_kib", "10000", "17000", "+70.0%"]])

    def test_compare_marks_an_older_file_without_the_peak_as_not_available(self):
        report = loop_cost.compare([run()], [run(host_private_dirty_kib={"peak": 17000, "end": 9000})])
        rows = [line.split() for line in report.lines if line.startswith("host_private_dirty_peak_kib")]
        self.assertEqual(rows, [["host_private_dirty_peak_kib", "n/a", "17000", "n/a"]])

    @unittest.skipUnless(os.path.exists("/proc/self/smaps_rollup"), "needs procfs smaps_rollup")
    def test_sampler_reads_a_live_host_and_fails_a_gone_one(self):
        self.assertGreater(loop_cost.MemorySampler(os.getpid()).start().finish()["peak"], 0)
        gone = subprocess.Popen([sys.executable, "-c", "pass"])
        gone.wait()
        with self.assertRaises(ValueError):
            loop_cost.MemorySampler(gone.pid).start().finish()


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
        every = os.sched_getaffinity(0) if hasattr(os, "sched_getaffinity") else None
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
        self.assertIsInstance(self.measure("/usr/bin/false", mysql), RuntimeError)
        self.assertTrue(mysql.dropped)

    def test_a_host_that_never_starts_is_reported(self):
        self.measure("/usr/bin/false")


class MixedWorkloadTest(unittest.TestCase):
    def test_isolated_bash_turns_have_no_tool_delay_or_competing_session(self):
        mixed = loop_cost.mixed_workload
        with self.assertRaises(ValueError):
            mixed.Window(2, profile=mixed.ISOLATED)
        window = mixed.Window(1, profile=mixed.ISOLATED)
        window.start(0)
        for i in range(4):
            now = window.begin + i
            call = window.request(0, now, str(i))
            self.assertEqual(call.tool, 'bash' if i % 2 == 0 else None)
            self.assertEqual(call.delay, 0)
            window.sent(0, call, now, now + call.duration_s)
        result = window.result()
        self.assertEqual(result['responses'], {'bash': 2, 'answer': 2})
        self.assertEqual(result['turnaround_ms']['bash']['p50'], 750)

    def test_session_plans_are_independent_of_the_order_workers_run(self):
        mixed = loop_cost.mixed_workload
        left, right = mixed.Window(2), mixed.Window(2)
        self.assertEqual(left.offsets, right.offsets)
        self.assertNotEqual(*left.offsets)
        left.start(0)
        right.start(0)
        seen = set()
        for i in range(200):
            a = {k: left.request(k, 4, f'{k}-{i}') for k in [0, 1]}
            b = {k: right.request(k, 4, f'{k}-{i}') for k in [1, 0]}
            self.assertEqual(a, b)
            for call in a.values():
                self.assertLess(call.first_s, call.duration_s)
                if call.tool not in seen:
                    seen.add(call.tool)
                    events = loop_cost.sse_events('id', call.tool is not None, BENCH, call)
                    items = json.loads(events[-2][6:])['response']['output']
                    if call.tool is None:
                        self.assertEqual(len(items), 1)
                    else:
                        self.assertEqual(items[1]['name'], call.tool)
                        self.assertEqual(json.loads(items[1]['arguments']), call.arguments)
        self.assertEqual(seen, {None, 'bash', 'skill', 'read_transcript'})

    def test_window_counts_flushes_and_keeps_slow_followups_crossing_cutoff(self):
        mixed = loop_cost.mixed_workload
        window = mixed.Window(1)
        window.start(10)
        window.plans[0] = iter([mixed.Call(1, 2, 20, None, 0, 0), mixed.Call(1, 2, 20, 'bash', 0, 50)])
        window.sent(0, window.request(0, 10, 'r1'), 10, 12)
        window.sent(0, window.request(0, window.end - 3, 'r2'), window.end - 3, window.end - 1)
        self.assertEqual(window.outstanding(), {'follow_ups': ['r2']})
        with self.assertRaisesRegex(ValueError, 'r2'):
            window.result()
        drain = window.request(0, window.end + 2, 'r3')
        self.assertEqual(window.outstanding(), {'unreported_replies': 1})
        self.assertIsNone(drain.tool)
        window.sent(0, drain, window.end + 2, window.end + 2)
        result = window.result()
        self.assertEqual(result['responses'], {'bash': 1})
        self.assertEqual(result['turnaround_ms']['bash']['p50'], 3000)
        saved = 'r3\tanswer\t-\nr2\ttool_proposals\tsucceeded\nr1\tanswer\t-\n'
        window.verify(saved)
        for invalid in ['', saved.replace('succeeded', 'failed'), saved.replace('r3', 'r2'), saved + saved]:
            with self.assertRaises(ValueError):
                window.verify(invalid)

    def test_bash_overhead_subtracts_each_commands_intended_sleep(self):
        mixed = loop_cost.mixed_workload
        window = mixed.Window(1)
        window.start(0)
        window.plans[0] = iter([mixed.Call(1, 2, 20, 'bash', 25, 50), mixed.Call(1, 2, 20, 'bash', 0, 50),
                                mixed.Call(1, 2, 20, 'skill', 0, 50), mixed.Call(1, 2, 20, None, 0, 0)])
        now = window.begin
        for response_id, gap in (('r1', 25.4), ('r2', 0.6), ('r3', 0.2)):
            window.sent(0, window.request(0, now, response_id), now, now)
            now += gap
        window.sent(0, window.request(0, now, 'r4'), now, now)
        result = window.result()
        self.assertAlmostEqual(result['turnaround_ms']['bash_wait']['p50'], 25400)
        self.assertEqual(result['bash_overhead_ms']['n'], 2)
        self.assertAlmostEqual(result['bash_overhead_ms']['p50'], 500)
        self.assertAlmostEqual(result['bash_overhead_ms']['p99'], 600)

    def test_followups_match_their_proposal_even_when_flush_reports_arrive_late(self):
        mixed = loop_cost.mixed_workload
        for late in (False, True):
            for overlap in (False, True):
                with self.subTest(late=late, overlap=overlap):
                    window = mixed.Window(1)
                    window.start(0)
                    window.plans[0] = iter(mixed.Call(1, 2, 20, name, 0, 50) for name in ('bash', 'skill'))
                    end = window.end
                    first = window.request(0, end - 8, 'r1')
                    sent = end - 4 if overlap else end - 6
                    if not late:
                        window.sent(0, first, end - 8, sent)
                    second = window.request(0, end - 5, 'r2')
                    if not late:
                        window.sent(0, second, end - 5, end - 3)
                    answer = window.request(0, end + 1, 'r3')
                    self.assertEqual(window.followups, {'r1': ('r2', end - 5), 'r2': ('r3', end + 1)})
                    window.sent(0, answer, end + 1, end + 1)
                    if late:
                        window.sent(0, second, end - 5, end - 3)
                        window.sent(0, first, end - 8, sent)
                    result = window.result()
                    self.assertEqual(result['turnaround_ms']['skill']['p50'], 4000)
                    self.assertEqual(result['flush_overlaps'], {'bash': 1} if overlap else {})
                    if overlap:
                        self.assertNotIn('bash', result['turnaround_ms'])
                    else:
                        self.assertEqual(result['turnaround_ms']['bash']['p50'], 1000)

    def test_mixed_comparison_reports_window_not_a_latency_or_regression_gate(self):
        sample = run(profile='mixed', turns=None, window={'agents': 25, 'calls_per_s': 15, 'provider_late_ms': {'p95': 4},
                                                      'turnaround_ms': {'bash': {'p50': 30}}, 'bash_overhead_ms': {'p99': 7}})
        row = loop_cost.per_call(sample)
        self.assertNotIn('connection_ms_per_call', row)
        self.assertEqual(row['bash_turnaround_ms_p50'], 30)
        self.assertEqual(row['bash_overhead_ms_p99'], 7)
        self.assertEqual(row['window_calls_per_s'], 15)
        self.assertFalse(loop_cost.compare([sample], [sample | {'calls': 12}]).regressed)

    def test_accelerated_schedule_offers_enough_work_for_a_hundred_calls_per_second(self):
        mixed = loop_cost.mixed_workload
        for speed in (1, 2):
            offered = 0
            for agent in range(1000):
                plan = mixed.schedule(agent, speed)
                now = next(plan)
                for call in plan:
                    now += call.duration_s
                    if now >= mixed.WARMUP + mixed.SECONDS:
                        break
                    offered += now >= mixed.WARMUP
                    now += call.delay
            self.assertLess(70 * speed, offered / mixed.SECONDS)
            self.assertGreater(90 * speed, offered / mixed.SECONDS)

    def test_stream_pacing_and_immediate_drain_reply(self):
        call = loop_cost.mixed_workload.Call(1, 3, 128, None, 0, 0)
        self.assertEqual(call.delivery(20, 20, 5), (0, 21))
        self.assertEqual(call.delivery(20, 21, 5), (1, 21.5))
        self.assertEqual(call.delivery(20, 22.9, 5), (4, 23))
        self.assertEqual(call.delivery(20, 23, 5), (5, None))
        self.assertEqual(call._replace(first_s=0, duration_s=0).delivery(20, 20, 5), (5, None))


class FakeSocket:
    def __init__(self, *chunks):
        self.chunks = list(chunks)
        self.sent = b""

    def settimeout(self, seconds):
        pass

    def recv(self, size):
        return self.chunks.pop(0) if self.chunks else b""

    def sendall(self, data):
        self.sent += data


def host_chunks(agent, reset=False):
    client = h2.connection.H2Connection()
    client.initiate_connection()
    client.send_headers(1, [(":method", "POST"), (":scheme", "https"), (":authority", "localhost"),
                            (":path", "/v1/responses")])
    client.send_data(1, request(agent, 0), end_stream=True)
    chunks = [client.data_to_send()]
    if reset:
        client.reset_stream(1, error_code=h2.errors.ErrorCodes.CANCEL)
        chunks.append(client.data_to_send())
    return chunks


class LostReplyTest(unittest.TestCase):
    def model(self):
        model = loop_cost.Model(None, BENCH)
        self.addCleanup(model.server_close)
        return model

    def test_read_once_reports_bytes_timeout_retry_or_closed(self):
        import fixture_socket

        class Socket:
            def __init__(self, outcome):
                self.outcome = outcome

            def recv(self, size):
                if isinstance(self.outcome, Exception):
                    raise self.outcome
                return self.outcome

        cases = (
            (b"abc", fixture_socket.BYTES),
            (b"", fixture_socket.CLOSED),
            (TimeoutError(), fixture_socket.TIMEOUT),
            (ssl.SSLWantReadError(), fixture_socket.RETRY),
            (ssl.SSLWantWriteError(), fixture_socket.RETRY),
            (ConnectionResetError(104, "reset by peer"), fixture_socket.CLOSED),
        )
        for outcome, kind in cases:
            with self.subTest(outcome=repr(outcome)):
                read = fixture_socket.read_once(Socket(outcome))
                self.assertEqual(read.kind, kind)
                if kind == fixture_socket.BYTES:
                    self.assertEqual(read.data, b"abc")
                if kind == fixture_socket.CLOSED:
                    self.assertTrue(read.reason)
        self.assertIn("ConnectionResetError", fixture_socket.read_once(Socket(ConnectionResetError(104, "x"))).reason)

    def test_fail_keeps_the_first_reason_and_releases_every_waiting_turn(self):
        model = self.model()
        waiting = [model.expect(agent) for agent in (1, 2)]
        model.fail("port 1: first")
        model.fail("port 2: second")
        self.assertEqual(model.failure, "port 1: first")
        self.assertTrue(all(done.is_set() for done in waiting))

    def test_turn_registered_after_a_failure_does_not_wait(self):
        model = self.model()
        model.fail("port 1: gone")
        self.assertTrue(model.expect(3).is_set())

    def test_connection_closed_with_a_reply_in_flight_fails_the_run(self):
        model = self.model()
        loop_cost.Stream(FakeSocket(*host_chunks(4)), ("127.0.0.1", 0), model)
        self.assertIn(f"port {model.server_address[1]}: connection ended with 1 replies in flight", model.failure)

    def test_host_reset_of_a_reply_in_flight_fails_the_run(self):
        model = self.model()
        loop_cost.Stream(FakeSocket(*host_chunks(7, reset=True)), ("127.0.0.1", 0), model)
        self.assertIn("agent 7 stream 1 was reset by the Host", model.failure)
        self.assertIn("with error code 8", model.failure)

    def test_closed_connection_with_nothing_in_flight_stays_silent(self):
        model = self.model()
        loop_cost.Stream(FakeSocket(), ("127.0.0.1", 0), model)
        self.assertIsNone(model.failure)


if __name__ == "__main__":
    unittest.main()
