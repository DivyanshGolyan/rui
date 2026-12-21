import unittest

from host_history import HELD, Checkpoints, metrics, plateau, transfer_peak


class HostHistoryTest(unittest.TestCase):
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
    def test_report_keeps_transfer_and_sustained_values_separate(self):
        import host_memory

        machine = {"image": "example", "cpu": "example", "kernel": "example", "glibc": "example"}
        runs = [host_memory.Ramp(3000, 6000)] * 5
        judged = host_memory.verdict(runs, [9000])
        row = {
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
        trials = [metrics(dict(row, round2=n)) for n in [12100, 12300, 12200]]
        text = host_memory.summary("test", machine, host_memory.Readings({}, runs, trials), judged)
        self.assertIn("Changed catalog, sampled peak | Private_Dirty | 3 | 19000", text)
        self.assertIn("Reuse growth, first to third batch | Private_Dirty | 3 | 200 | 100-300", text)
        self.assertTrue(text.endswith(judged.line))
        self.assertTrue(judged.within)
        invalid = host_memory.summary("test", machine, host_memory.Readings({}, runs, "pressure"), judged)
        self.assertIn("not measured: pressure", invalid)
        self.assertNotIn("third batch", invalid)
