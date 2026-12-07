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

    def witness(self, readings):
        clock = iter(readings)
        ticks = iter([True] * ((len(readings) - 1) // 2) + [False])
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "stalls.log"
            stall_witness.run(log, clock=lambda: next(clock), sleep=lambda _: None, running=lambda: next(ticks))
            return [line.split()[1] for line in log.read_text().splitlines()]

    def test_on_time_wakes_log_only_the_start(self):
        self.assertEqual(self.witness([0.0, 0.0, 0.25, 0.25, 0.5]), ["start"])

    def test_a_late_wake_logs_a_stall(self):
        self.assertEqual(self.witness([0.0, 0.0, 0.25, 0.25, 9.25]), ["start", "stall"])

    def test_slow_collection_between_sleeps_is_not_lateness(self):
        self.assertEqual(self.witness([0.0, 0.0, 9.0, 11.0, 11.25, 13.25, 13.5, 40.0, 40.25]),
                         ["start", "stall", "sample"])

    def test_memory_reads_free_megabytes_page_ins_and_compressions_from_vm_stat(self):
        report = ("Mach Virtual Memory Statistics: (page size of 16384 bytes)\n"
                  "Pages free:                                5120.\n"
                  "Pages active:                            200000.\n"
                  "Pageins:                                 123456.\n"
                  "Compressions:                              7890.\n")
        self.assertEqual(stall_witness.vm_pressure(report), "free=80M pageins=123456 compressions=7890")
        self.assertEqual(stall_witness.vm_pressure(""), "unknown")

if __name__ == "__main__":
    unittest.main()
