from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
import host_process
from store_rounds_cases import idle_round_trips


class Clock:
    def __init__(self, *wakeups):
        self.now = 0
        self.wakeups = iter(wakeups)

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now = max(self.now + seconds, next(self.wakeups, 0))


class IdleRoundTripsTest(unittest.TestCase):
    def test_activity_counts_for_five_seconds_after_the_first_post_warmup_sample(self):
        for first in (2, 3, 8):
            with self.subTest(first=first):
                clock = Clock(1, first, first + 1, first + 4.9, first + 5)
                queries = (1, first - 0.1, first + 1, first + 4.99)

                def count():
                    return sum(at <= clock.now for at in queries)

                self.assertEqual(idle_round_trips(count, clock), 2)

    def test_quiet_still_requires_a_full_interval_after_a_late_sample(self):
        clock = Clock(8, 12.9, 13)
        self.assertEqual(idle_round_trips(lambda: 0, clock), 0)
        self.assertGreaterEqual(clock.now, 13)

    def test_waiting_for_the_baseline_count_does_not_measure_idle_time(self):
        clock = Clock(2, 7, 9)

        def count():
            clock.now = max(clock.now, 4)
            return int(clock.now >= 8)

        self.assertEqual(idle_round_trips(count, clock), 1)

    def test_a_stalled_poll_cannot_certify_quiet(self):
        for wakeups in ((30,), (2, 30)):
            with self.subTest(wakeups=wakeups), self.assertRaises(host_process.WaitTimeout):
                idle_round_trips(lambda: 0, Clock(*wakeups))
