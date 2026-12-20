"""Validate and summarize measurements from the long-lived Linux Host fixture."""

import itertools
import statistics
from dataclasses import dataclass

HELD = 7


@dataclass
class Checkpoints:
    lifetime: int = 0
    sampled_ns: int = 0

    def observe(self, profile, proc_kib, occupied):
        echo, lifetime, stamp, _, display, swap, dirty, dispatch = profile
        if echo != 1 or not lifetime or (self.lifetime and lifetime != self.lifetime) or stamp <= self.sampled_ns:
            raise ValueError("missing, repeated or restarted Host profile")
        # Occupancy occupies bits 0–29. Listing and indexing must both be clear.
        if dispatch & 0xFFFFFFFF != occupied or (occupied and dispatch >> 32):
            raise ValueError("wrong occupancy, background activity or heap release")
        if swap or display != dirty or dirty <= 0 or dirty % 1024:
            raise ValueError("swapped or inconsistent Host profile")
        if abs(proc_kib - dirty // 1024) > 128:
            raise ValueError("Host profile disagrees with smaps_rollup")
        self.lifetime, self.sampled_ns = lifetime, stamp
        return dirty // 1024


def plateau(samples):
    if len(samples) != 3 or max(samples) - min(samples) > 128:
        raise ValueError("incomplete or unstable Host plateau")
    return statistics.median(samples)


def transfer_peak(readings):
    if len(readings) < 3 or any(not 0 < b[0] - a[0] <= 0.1 for a, b in itertools.pairwise(readings)):
        raise ValueError("sparse transfer samples")
    return max(value for _, value in readings)


def metrics(row):
    return {
        "Cold, seven held": row["cold"],
        "After tools and clients": row["warm"],
        "Changed catalog, sampled peak": row["transfer"],
        "After catalog revalidation": row["refreshed"],
        "After first repeated batch": row["round0"],
        "After second repeated batch": row["round1"],
        "After third repeated batch": row["round2"],
        "History growth, cold to third batch": row["round2"] - row["cold"],
        "Reuse growth, first to third batch": row["round2"] - row["round0"],
        "After all calls drain": row["drain"],
    }
