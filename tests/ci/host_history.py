import itertools
import statistics
from dataclasses import dataclass

HELD = 7
VERSIONS = dict.fromkeys(("baseline", "early", "late", "capped"), 4)
FAMILIES = ("read_image", "watch_github", "timer")


@dataclass
class Checkpoints:
    lifetime: int = 0
    sampled_ns: int = 0

    def observe(self, profile, proc_kib, occupied):
        echo, lifetime, stamp, _, display, swap, dirty, dispatch = profile
        if echo != 1 or not lifetime or (self.lifetime and lifetime != self.lifetime) or stamp <= self.sampled_ns:
            raise ValueError("missing, repeated or restarted Host profile")
        if dispatch & 0xFFFFFFFF != occupied or (occupied and dispatch >> 32):
            raise ValueError(
                f"wrong occupancy, background activity or heap release: dispatch={dispatch}, expected={occupied}"
            )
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


@dataclass(frozen=True)
class Workload:
    mode: str
    descriptor_limit: int
    active_capacity: int

    @classmethod
    def from_row(cls, row):
        mode = row["mode"]
        if row["version"] != VERSIONS[mode]:
            raise ValueError("unexpected Host history version")
        return cls(mode, row["descriptor_limit"], row["active_capacity"])

    def label(self):
        return (
            f"v{VERSIONS[self.mode]} {self.mode}, RLIMIT_NOFILE {self.descriptor_limit}, "
            f"active capacity {self.active_capacity}"
        )


def comparable(rows, mode):
    workload = Workload.from_row(rows[0])
    if workload.mode != mode or any(Workload.from_row(row) != workload for row in rows[1:]):
        raise ValueError("Host history mode or capacity changed between trials")
    return workload, [metrics(row) for row in rows]


def metrics(row):
    result = {"Cold, seven held": row["cold"]}
    tools = {}
    if row["mode"] != "baseline":
        for tool in FAMILIES:
            tools[f"First {tool}"] = row[f"{tool}_first"]
            tools[f"Repeat {tool}"] = row[f"{tool}_repeat"]
    if row["mode"] != "late":
        result.update(tools)
    result.update(
        {
            "After tools and clients": row["warm"],
            "Changed catalog, sampled peak": row["transfer"],
            "After catalog revalidation": row["refreshed"],
            "After 60 rotating senders": row["rotated"],
            "After first repeated batch": row["round0"],
            "After second repeated batch": row["round1"],
            "After third repeated batch": row["round2"],
            "History growth, cold to third batch": row["round2"] - row["cold"],
            "Reuse growth, first to third batch": row["round2"] - row["round0"],
        }
    )
    if row["mode"] == "late":
        result.update(tools)
    if tools:
        result["After all work, seven held"] = row["completed"]
    result["After all calls drain"] = row["drain"]
    return result
