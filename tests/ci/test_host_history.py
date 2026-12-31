import json
import resource
import unittest
from pathlib import Path

from host_history import HELD, Checkpoints, comparable, metrics, plateau, transfer_peak


class HostHistoryTest(unittest.TestCase):
    def test_host_can_raise_inherited_soft_limit(self):
        from busy_host import host_capacity

        original = resource.getrlimit(resource.RLIMIT_NOFILE)
        hard = original[1]
        if hard == resource.RLIM_INFINITY or hard < 1024:
            self.skipTest("requires a finite descriptor ceiling of at least 1024")
        try:
            for soft in (hard, hard // 2):
                resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard))
                for ceiling, capacity in [(None, 48), (11, 11)]:
                    with self.subTest(soft=soft, ceiling=ceiling):
                        ready = {"descriptor_limit": str(hard), "active_capacity": str(capacity)}
                        self.assertEqual(host_capacity(ready, ceiling), (hard, capacity))
        finally:
            resource.setrlimit(resource.RLIMIT_NOFILE, original)

    def test_only_distinct_quiet_observations_from_one_host(self):
        checkpoints = Checkpoints()
        profile = [1, 9, 100, 2, 8192, 0, 8192, HELD]
        self.assertEqual(checkpoints.observe(profile, 8, HELD), 8)
        profile[2] += 1
        for field, value in [
            (0, 2),
            (1, 0),
            (1, 10),
            (2, 100),
            (4, 0),
            (5, 1024),
            (6, 0),
            (7, 6),
            (7, 8),
            (7, HELD | 1 << 30),
            (7, HELD | 1 << 31),
            (7, HELD | 1 << 32),
        ]:
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                bad = profile.copy()
                bad[field] = value
                checkpoints.observe(bad, 8, HELD)
        with self.assertRaises(ValueError):
            checkpoints.observe(profile, 200, HELD)
        profile[7] = 1 << 32
        self.assertEqual(checkpoints.observe(profile, 8, 0), 8)

    def test_incomplete_or_noisy_samples_are_not_measurements(self):
        for values in [[], [1, 2], [1024, 1156, 1024]]:
            with self.assertRaises(ValueError):
                plateau(values)
        self.assertEqual(plateau([100, 116, 104]), 104)
        for readings in [[], [(0, 1)], [(0, 2), (0.2, 4), (0.21, 3)]]:
            with self.assertRaises(ValueError):
                transfer_peak(readings)
        self.assertEqual(transfer_peak([(0, 2), (0.01, 4), (0.02, 3)]), 4)

    def test_only_retained_pages_change_growth(self):
        stable = {
            "mode": "baseline",
            "cold": 6000,
            "warm": 10000,
            "transfer": 19000,
            "refreshed": 11000,
            "rotated": 11500,
            "round0": 12000,
            "round1": 12000,
            "round2": 12000,
            "drain": 9000,
        }
        growth = "Reuse growth, first to third batch"
        self.assertEqual(metrics(stable)[growth], 0)
        self.assertEqual(metrics(dict(stable, transfer=29000))[growth], 0)
        self.assertEqual(metrics(dict(stable, round1=13000, round2=14000))[growth], 2000)
        self.assertEqual(metrics(dict(stable, round2=11000))[growth], -1000)


class HistoryReportTest(unittest.TestCase):
    def test_trials_require_matching_version_order_and_capacity(self):
        row = dict(mode="early", version=5, descriptor_limit=524288, active_capacity=87288)
        for change in [
            dict(mode="late"),
            dict(mode="capped"),
            dict(version=1),
            dict(version=2),
            dict(version=3),
            dict(version=4),
            dict(descriptor_limit=262144),
            dict(active_capacity=11),
        ]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                comparable([row, dict(row, **change), row], "early")

    def test_first_and_repeated_tools_follow_the_selected_order(self):
        row = dict(
            version=5,
            descriptor_limit=524288,
            active_capacity=87288,
            cold=6000,
            read_image_first=7000,
            read_image_repeat=7012,
            watch_github_first=7700,
            watch_github_repeat=7720,
            timer_first=8400,
            timer_repeat=8420,
            warm=11000,
            transfer=18000,
            refreshed=11200,
            rotated=12000,
            round0=12100,
            round1=12200,
            round2=12300,
            completed=12400,
            drain=11800,
        )
        for mode in ["early", "late", "capped"]:
            with self.subTest(mode=mode):
                workload, trials = comparable([dict(row, mode=mode)] * 3, mode)
                self.assertIn("v5 " + mode, workload.label())
                report = trials[0]
                self.assertEqual(report["First watch_github"], 7700)
                self.assertEqual(report["Repeat timer"], 8420)
                self.assertEqual(
                    list(report).index("First read_image") < list(report).index("After tools and clients"),
                    mode != "late",
                )
                self.assertEqual(list(report.values())[-2:], [12400, 11800])
                self.assertEqual(report["Reuse growth, first to third batch"], 200)

    def test_report_keeps_transfer_and_sustained_values_separate(self):
        import host_memory

        machine = {"image": "example", "cpu": "example", "kernel": "example", "glibc": "example"}
        runs = [host_memory.Ramp(3000, 6000)] * 5
        judged = host_memory.verdict(runs, [9000])
        row = {
            "mode": "baseline",
            "cold": 6000,
            "warm": 10000,
            "transfer": 19000,
            "refreshed": 11000,
            "rotated": 11500,
            "round0": 12000,
            "round1": 12000,
            "round2": 12000,
            "drain": 9000,
        }
        rows = [
            dict(row, version=5, descriptor_limit=524288, active_capacity=11, round2=n) for n in [12100, 12300, 12200]
        ]
        for old in (1, 3, 4):
            with self.assertRaises(ValueError):
                comparable([dict(row, version=old) for row in rows], "baseline")
        trials = comparable(rows, "baseline")
        text = host_memory.summary("test", machine, host_memory.Readings({}, runs, trials), judged)
        self.assertIn("v5 baseline, RLIMIT_NOFILE 524288, active capacity 11", text)
        self.assertIn("Changed catalog, sampled peak | Private_Dirty | 3 | 19000", text)
        self.assertIn("Reuse growth, first to third batch | Private_Dirty | 3 | 200 | 100-300", text)
        self.assertTrue(text.endswith(judged.line))
        self.assertTrue(judged.within)
        invalid = host_memory.summary("test", machine, host_memory.Readings({}, runs, "pressure"), judged)
        self.assertIn("not measured: pressure", invalid)
        self.assertNotIn("third batch", invalid)


class LocalToolTest(unittest.TestCase):
    def test_timer_must_reach_cancelled_after_stop(self):
        from busy_host import stop_timer

        for final in ("cancelled", "completed"):
            states = iter([{"state": "attempted", "final": None}, {"state": "resolved", "final": {"code": final}}])
            stops = []

            def cli(*args):
                self.assertIn("worker", args)
                if args[:2] == ("session", "inspect"):
                    return json.dumps({"actions": {"unresolved": [{"tool": "timer", "action": "123"}]}})
                self.assertEqual(args[args.index("--action") + 1], "123")
                if args[:2] == ("action", "read"):
                    return json.dumps(next(states))
                self.assertEqual(args[:2], ("action", "stop"))
                stops.append(args[args.index("--key") + 1])
                return json.dumps({"answer": {"status": "accepted"}})

            with self.subTest(final=final):
                if final == "cancelled":
                    stop_timer(cli, "worker", "example", Path("root"))
                else:
                    with self.assertRaises(AssertionError):
                        stop_timer(cli, "worker", "example", Path("root"))
                self.assertEqual(stops, ["stop-example"])
