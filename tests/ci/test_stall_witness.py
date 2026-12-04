import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import stall_witness


class StallWitnessTest(unittest.TestCase):

    def test_a_wake_later_than_the_threshold_past_its_interval_is_a_stall(self):
        self.assertIsNone(stall_witness.stall(10.0, 10.25))
        self.assertIsNone(stall_witness.stall(10.0, 11.24))
        self.assertAlmostEqual(stall_witness.stall(10.0, 11.25), 1.0)
        self.assertAlmostEqual(stall_witness.stall(10.0, 18.25), 8.0)

    def test_the_log_records_start_each_stall_and_a_periodic_sample(self):
        wakes = iter([0.0, 0.25, 9.25, 9.5, 40.0])
        ticks = iter([True, True, True, True, False])
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "stalls.log"
            stall_witness.run(log, clock=lambda: next(wakes), sleep=lambda _: None, running=lambda: next(ticks))
            kinds = [line.split()[1] for line in log.read_text().splitlines()]
        self.assertEqual(kinds, ["start", "stall", "stall", "sample"])


if __name__ == "__main__":
    unittest.main()
