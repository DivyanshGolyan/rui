"""Model-check Rui's TLA+ models with a pinned TLC.

    python3 tests/formal/check.py            # every model, expected results
    python3 tests/formal/check.py --trace    # also print each violation's path

Each check names a model, a config and the invariants that must hold. A
known finding is an invariant the current design breaks: the check passes
only while it still breaks, so a fix shows up as a failure asking to move
the invariant into the holding list. Each mutation flips one Break switch,
which removes one guard the code has, and must make a named invariant fail:
a rule never seen failing proves nothing.

TLC comes from the release below, verified by its SHA-256, cached under
$XDG_CACHE_HOME/rui (or ~/.cache/rui). Set TLA2TOOLS to use a local jar and
JAVA to pick a Java 11+ binary.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.request

TLC_VERSION = "1.7.4"
TLC_URL = f"https://github.com/tlaplus/tlaplus/releases/download/v{TLC_VERSION}/tla2tools.jar"
TLC_SHA256 = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"
HERE = Path(__file__).resolve().parent

OWNERSHIP = HERE / "mysql_ownership" / "MysqlOwnership.tla"
BACKGROUND = HERE / "background_delivery" / "BackgroundDelivery.tla"
SESSION = BACKGROUND.with_name("SessionDelivery.tla")
PEER = ("Proof", "Causal", "OnlyActivity", "Once", "PairOrder", "OrdinaryInput")
HOST_LINK = HERE / "host_link" / "HostLink.tla"
COHORT = HERE / "cohort_group" / "CohortGroup.tla"
RECOVERY = HERE / "mysql_lanes" / "LaneRecovery.tla"
REPLAY = RECOVERY.with_name("LaneReplay.tla")
LANES = HERE / "mysql_lanes" / "MysqlLanes.tla"
DELIVERY = ("DeliveredAtMostOnce", "ResolvedOnce", "CreditsHeld")
SAFETY = ("TypeOK", "SavedOnce", "SavedMeansSaved", "NoGapInSavedWork", "OnlyLatestOwnerWrites")

RECOVERY_RULES = (
    "LaunchAfterProof", "ToolAfterProof", "ReplyAfterProof", "AcknowledgedSaved", "PermitOnce",
    "CurrentAtLaunch", "NoAmbiguousReplay", "KeepLiveWork", "FreshTicket", "AllLossesCovered", "GroupLimit",
)

CHECKS = (
    ("mysql lanes, independent recovery", RECOVERY, "Recovery.cfg", RECOVERY_RULES, ()),
    ("mysql lanes, full group", RECOVERY, "FullGroup.cfg", RECOVERY_RULES, ()),
    ("mysql lanes, replay suffix", REPLAY, "Replay.cfg",
     ("KnownHolder", "PrefixSettled", "ReplayUnsaved", "ProofBeforeDone"), ()),
    ("mysql ownership, exact lock", OWNERSHIP, "ExactLock.cfg",
     SAFETY + ("NotSavedMeansNotSaved", "RefusedMeansNotSaved", "RerunOnlyUnsaved"), ()),
    ("mysql ownership, advisory lock", OWNERSHIP, "AdvisoryLock.cfg",
     SAFETY, ("RerunOnlyUnsaved", "RefusedMeansNotSaved")),
    ("background delivery, #1550", BACKGROUND, "Pr1550.cfg",
     DELIVERY + ("StopWins",), ()),
    *((f"Session delivery, {case}", SESSION, case + ".cfg", PEER + DELIVERY + ("StopWins",), ())
      for case in ("Local", "Relay", "Siblings", "Twice", "Close", "Orphan", "Import", "Archive")),
    *((f"background delivery, {case}", BACKGROUND, config,
       DELIVERY + ("StopWins", "ClaimedOnce", "NoLiveCutOff"), ())
      for case, config in (("app calls", "AppCalls.cfg"), ("an app call unsafe to replay", "UnsafeApp.cfg"))),
    ("host link, every change read", HOST_LINK, "HostLink.cfg",
     ("TypeOK", "NoStrandedRead", "NoForgottenChange"), ()),
    ("host link, every change read after catching up", HOST_LINK, "HostLinkCaughtUp.cfg",
     ("TypeOK", "NoStrandedRead", "NoForgottenChange"), ()),
    ("cohort group, member failure and outside edits", COHORT, "Cohort.cfg",
     ("TypeOK", "TellAdmittedMeansSaved", "DeclinedNotSaved", "SavedOnlyUnedited"), ()),
    ("mysql lanes, lost lanes and a new owner", LANES, "Lanes.cfg",
     ("TypeOK", "SavedOnce", "SavedMeansSaved", "OnlyLatestOwnerWrites", "NoIdTwice", "NoGapInSavedWork",
      "RedoOnlyUnsaved"), ()),
    ("mysql lanes, two losses", LANES, "LanesTwoLosses.cfg",
     ("TypeOK", "SavedOnce", "SavedMeansSaved", "OnlyLatestOwnerWrites", "NoIdTwice", "NoGapInSavedWork",
      "RedoOnlyUnsaved"), ()),
)

MUTATIONS = (
    (RECOVERY, "SeekSiblingProof", "Recovery.cfg", "SiblingProof"),
    (RECOVERY, "BreakTicket", "Recovery.cfg", "FreshTicket"),
    (RECOVERY, "BreakFence", "FullGroup.cfg", "AllLossesCovered"),
    (RECOVERY, "BreakWake", "Recovery.cfg", "AllLossesCovered"),
    (RECOVERY, "BreakLaunch", "Recovery.cfg", "LaunchAfterProof"),
    (RECOVERY, "BreakTool", "Recovery.cfg", "ToolAfterProof"),
    (RECOVERY, "BreakReply", "Recovery.cfg", "ReplyAfterProof"),
    (RECOVERY, "BreakAck", "Recovery.cfg", "AcknowledgedSaved"),
    (RECOVERY, "BreakConsume", "Recovery.cfg", "PermitOnce"),
    (RECOVERY, "BreakStop", "Recovery.cfg", "CurrentAtLaunch"),
    (RECOVERY, "BreakMessage", "Recovery.cfg", "CurrentAtLaunch"),
    (RECOVERY, "BreakReplay", "Recovery.cfg", "NoAmbiguousReplay"),
    (RECOVERY, "BreakSibling", "Recovery.cfg", "KeepLiveWork"),
    (RECOVERY, "BreakGate", "Recovery.cfg", "AllLossesCovered"),
    (RECOVERY, "BreakHandoff", "Recovery.cfg", "StartAllowed"),
    (RECOVERY, "BreakLimit", "FullGroup.cfg", "GroupLimit"),
    (RECOVERY, "BreakProgress", "Recovery.cfg", "a temporal property"),
    (REPLAY, "BreakHolder", "Replay.cfg", "KnownHolder"),
    (REPLAY, "BreakPrefix", "Replay.cfg", "PrefixSettled"),
    (REPLAY, "BreakReload", "Replay.cfg", "RetryReload"),
    (REPLAY, "BreakDiscard", "Replay.cfg", "TicketFinal"),
    (REPLAY, "BreakProof", "Replay.cfg", "ProofBeforeDone"),
    (REPLAY, "BreakDrain", "Replay.cfg", "StopSafe"),
    (OWNERSHIP, "BreakFenceEpoch", "AdvisoryLock.cfg", "OnlyLatestOwnerWrites"),
    (OWNERSHIP, "BreakLockWait", "ExactLock.cfg", "RerunOnlyUnsaved"),
    (OWNERSHIP, "BreakSettleEpoch", "ExactLock.cfg", "SavedMeansSaved"),
    (OWNERSHIP, "BreakGroupArm", "ExactLock.cfg", "NoGapInSavedWork"),
    (OWNERSHIP, "BreakRedoCheck", "ExactLock.cfg", "RefusedMeansNotSaved"),
    (OWNERSHIP, "BreakGuardRollback", "ExactLock.cfg", "RefusedMeansNotSaved"),
    (SESSION, "BreakStoppedCheck", "Local.cfg", "StopWins"),
    (SESSION, "BreakForward", "Relay.cfg", "a temporal property"),
    (SESSION, "BreakOrder", "Import.cfg", "PairOrder"),
    (SESSION, "BreakDedup", "Twice.cfg", "Once"),
    (SESSION, "BreakRefuse", "Import.cfg", "a temporal property"),
    (SESSION, "BreakGone", "Relay.cfg", "a temporal property"),
    (SESSION, "BreakQuiet", "Close.cfg", "OnlyActivity"),
    (SESSION, "BreakWake", "Close.cfg", "OrdinaryInput"),
    (SESSION, "BreakProof", "Archive.cfg", "Proof"),
    (SESSION, "BreakCustody", "Archive.cfg", "a temporal property"),
    (BACKGROUND, "BreakResolvedGuard", "Pr1550.cfg", "ResolvedOnce"),
    (BACKGROUND, "BreakClaimOnce", "AppCalls.cfg", "ClaimedOnce"),
    (BACKGROUND, "BreakOpenLineCheck", "AppCalls.cfg", "NoLiveCutOff"),
    (BACKGROUND, "BreakReplaySafe", "UnsafeApp.cfg", "ClaimedOnce"),
    (HOST_LINK, "BreakForgetDuringRead", "HostLinkCaughtUp.cfg", "NoForgottenChange"),
    (HOST_LINK, "BreakSupersedeOnChanged", "HostLinkCaughtUp.cfg", "a temporal property"),
    (HOST_LINK, "BreakStoreReprobe", "HostLinkCaughtUp.cfg", "a temporal property"),
    (COHORT, "BreakCountGuard", "Cohort.cfg", "SavedOnlyUnedited"),
    (COHORT, "BreakAnswerReset", "Cohort.cfg", "TellAdmittedMeansSaved"),
    (COHORT, "BreakRedoAlone", "Cohort.cfg", "a temporal property"),
    (LANES, "BreakLaneEpoch", "Lanes.cfg", "OnlyLatestOwnerWrites"),
    (LANES, "BreakLaneLock", "Lanes.cfg", "RedoOnlyUnsaved"),
    (LANES, "BreakMonotone", "Lanes.cfg", "NoIdTwice"),
)


def tla2tools():
    if os.environ.get("TLA2TOOLS"):
        return Path(os.environ["TLA2TOOLS"])
    cache = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "rui"
    jar = cache / f"tla2tools-{TLC_VERSION}.jar"
    if jar.exists() and hashlib.sha256(jar.read_bytes()).hexdigest() == TLC_SHA256:
        return jar
    cache.mkdir(parents=True, exist_ok=True)
    with urllib.request.urlopen(TLC_URL, timeout=60) as response:
        data = response.read()
    digest = hashlib.sha256(data).hexdigest()
    if digest != TLC_SHA256:
        raise RuntimeError(f"{TLC_URL} has SHA-256 {digest}, expected {TLC_SHA256}")
    partial = jar.with_suffix(".partial")
    partial.write_bytes(data)
    partial.replace(jar)
    return jar


def config_text(spec, config, invariants, switch=None, properties=True):
    text = (spec.parent / config).read_text()
    head = text.split("INVARIANTS")[0]
    temporal = text.split("PROPERTIES", 1)[1] if "PROPERTIES" in text and properties else None
    if switch:
        head, count = re.subn(rf"\b{switch} = FALSE\b", f"{switch} = TRUE", head)
        if count != 1:
            raise ValueError(f"{config} has no '{switch} = FALSE'")
    tail = f"PROPERTIES{temporal}" if temporal else ""
    return head + "INVARIANTS\n" + "".join(f"    {name}\n" for name in invariants) + tail


def run(spec, config, invariants, *, jar, switch=None, properties=True):
    with tempfile.TemporaryDirectory() as scratch:
        if spec == SESSION:
            (Path(scratch) / BACKGROUND.name).write_text(BACKGROUND.read_text())
        (Path(scratch) / spec.name).write_text(spec.read_text())
        (Path(scratch) / f"{spec.stem}.cfg").write_text(config_text(spec, config, invariants, switch, properties))
        result = subprocess.run(
            [os.environ.get("JAVA", "java"), f"-Djava.io.tmpdir={scratch}", "-XX:+UseParallelGC", "-cp", str(jar), "tlc2.TLC",
             "-workers", "1", "-lncheck", "final", "-cleanup", "-metadir", str(Path(scratch) / "states"),
             spec.name],
            capture_output=True, text=True, cwd=scratch, timeout=600)
    output = result.stdout + result.stderr
    broken = re.search(r"(?:Invariant|Action property) (\w+) is violated", output)
    if broken:
        return broken.group(1), output
    if "Temporal properties were violated" in output:
        return "a temporal property", output
    if "Deadlock reached" in output:
        return "NoDeadlock", output
    if result.returncode != 0 or "Model checking completed. No error has been found." not in output:
        raise RuntimeError(f"TLC failed on {spec.name} with {config}:\n{output}")
    return None, output


def path_of(output):
    return [f"{n}. {action}" for n, action in re.findall(r"^State (\d+): <(\w+)", output, re.M)]


def known_finding_failure(name, invariant, broken):
    if broken is None:
        return f"{name}: known finding {invariant} now holds; move it to the holding list"
    if broken != invariant:
        return f"{name}: expected {invariant} to break, got {broken}"
    return None


def failures(trace=False, *, workers=1):
    jar = tla2tools().resolve()
    pool = ThreadPoolExecutor(max_workers=workers)
    try:
        checks = []
        for name, spec, config, holding, known in CHECKS:
            model = pool.submit(run, spec, config, holding, jar=jar)
            findings = [(invariant, pool.submit(run, spec, config, (invariant,), jar=jar, properties=False))
                        for invariant in known]
            checks.append((name, model, findings))
        mutations = []
        for spec, switch, config, expected in MUTATIONS:
            holding = next(h for _, s, c, h, _ in CHECKS if s == spec and c == config)
            mutations.append((switch, config, expected, pool.submit(run, spec, config, holding, jar=jar, switch=switch)))

        found = []
        for name, model, findings in checks:
            broken, output = model.result()
            if broken:
                found.append(f"{name}: {broken} breaks:\n  " + "\n  ".join(path_of(output)))
            for invariant, finding in findings:
                broken, output = finding.result()
                mismatch = known_finding_failure(name, invariant, broken)
                if mismatch:
                    found.append(mismatch)
                elif trace:
                    print(f"{name}: known finding {invariant}:\n  " + "\n  ".join(path_of(output)))
        for switch, config, expected, mutation in mutations:
            broken, _ = mutation.result()
            if broken != expected:
                found.append(f"{switch} on {config}: expected {expected} to break, got {broken or 'no violation'}")
        return found
    finally:
        pool.shutdown(cancel_futures=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--trace", action="store_true", help="print each known finding's path")
    found = failures(parser.parse_args().trace)
    for line in found:
        print(line, file=sys.stderr)
    if not found:
        print(f"{len(CHECKS)} models hold their rules, findings unchanged, {len(MUTATIONS)} mutations caught")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
