#!/usr/bin/env python3
"""Shard existing targets without changing their assertions or build graph."""
import argparse
import json


RESOURCES = (
    "measure-repeat-work", "measure-admission", "measure-message-admission",
    "measure-model-dispatch", "measure-model-output", "measure-model-retry",
    "measure-model-queue", "measure-model-control", "measure-call-classification",
    "measure-execution-service",
)
NATIVE = (
    "check-full", "test-logic", "admission-debug-integration", "dispatch-debug-integration",
    "transport-h2-integration", "codex-h2-integration", "codex-credential-integration",
    "current-facts-integration", "server-delivery-integration", "test-full",
    "measurement-check", "installer-integration",
)
LINUX_SHARDS = 10
LONG_GATES = frozenset(("check", "check-full", "test"))
SHARDS_BESIDE_LONG_GATE = 3
UNIT_TARGETS = frozenset(("test", "test-native", "test-store", "check", "check-full"))
FULL_PARTS = ("execution", "callers")
ISOLATED_MYSQL_TARGETS = frozenset((
    "admission-debug-integration", "cli-image-integration", "current-facts-integration",
    "host-status-integration", "login-signal-integration", "overview-integration", "settings-integration",
    "test-full", "transport-h2-integration",
))
ISOLATED_CLI_GROUPS = (
    frozenset(("human-cli-integration",)),
    frozenset(("chatgpt-login-integration", "codex-credential-integration", "deep-modules", "human-cli-integration",
               "measurement-check", "public-parts-integration", "skills-integration", "test-logic")),
)


def matrix_name(target, part="all"):
    return f"full-{part}" if target == "check-full" and part in FULL_PARTS else target


def matrix_targets(name):
    aliases = {matrix_name("check-full", part): ("check-full", part) for part in FULL_PARTS}
    return tuple(aliases.get(member, (member, "all")) for member in name.split("+") if member)


def split_build(targets):
    return bool(UNIT_TARGETS & set(targets)) and set(targets) not in ({"test"}, {"test-native"}, {"test-store"})


def shards(targets, platform="linux", limit=LINUX_SHARDS, *, mysql_suites=None, split_native_full=False):
    from select_tests import mysql_provisioning, tree_graph
    if mysql_suites is None:
        mysql_suites = tree_graph().live_mysql if platform == "linux" and targets else set()
    mysql_suites = set(mysql_suites)

    def provision(rows):
        for row in rows:
            row.update(mysql_provisioning(row["targets"], row["part"], platform, mysql_suites))
        return {"include": rows}

    if platform == "macos":
        rows = []
        remaining = [t for t in targets if t not in RESOURCES]
        if remaining:
            rows.append(dict(name="native", targets=remaining,
                             part="both" if split_native_full and "check-full" in remaining else "all",
                             resource=False, args=[]))
        rows.extend(shards([t for t in targets if t in RESOURCES], limit=None, mysql_suites=set())["include"])
        return provision(rows)
    rows, packed = [], []
    for target in targets:
        if target == "measure-model-output":
            for scenario in ("growth", "1", "8", "16", "100"):
                args = ["--growth-only"] if scenario == "growth" else ["--capacity", scenario]
                rows.append(dict(name=f"{target}-{scenario}", targets=[target],
                                 part="all", resource=True, args=args))
        elif target == "check-full":
            for part in FULL_PARTS:
                rows.append(dict(name=matrix_name(target, part), targets=[target], part=part, resource=False, args=[]))
        elif target in RESOURCES:
            rows.append(dict(name=target, targets=[target], part="all", resource=True, args=[]))
        else:
            packed.append(target)
    long = [target for target in packed if target in LONG_GATES]
    short = [target for target in packed if target not in LONG_GATES]
    for target in long:
        rows.append(dict(name=target, targets=[target], part="all", resource=False, args=[]))
    if limit is None:
        count = len(short)
    else:
        slots = limit - len(rows)
        if LONG_GATES.intersection(targets):
            slots = min(slots, SHARDS_BESIDE_LONG_GATE)
        count = max(1, min(len(short), slots))
    for shard in range(count if short else 0):
        members = short[shard::count]
        rows.append(dict(name="+".join(members), targets=members, part="all", resource=False, args=[]))
    return provision(rows)


def pack_promotion_callers(matrix):
    # Share one worker among the ordinary process groups. Keep every live
    # engine, long unit/Store run, and dedicated measurement isolated.
    packed, separate = [], []
    for row in matrix["include"]:
        callers = row["part"] == "callers" or len(row["targets"]) > 1
        if callers and not (row["resource"] or row["live_mysql"] or row["live_postgres"] or row.get("groups")):
            packed.append(row)
        else:
            separate.append(row)
    if len(packed) < 2:
        return matrix
    separate.append(dict(
        name="+".join(row["name"] for row in packed),
        targets=sorted({target for row in packed for target in row["targets"]}),
        part="all", resource=False, args=[], live_mysql=False, live_postgres=False, mysql_dialect=False,
        groups=[{"name": row["name"], "targets": row["targets"], "part": row["part"]} for row in packed],
    ))
    return {"include": separate}


def isolated_lane(group):
    part, targets = group["part"], group["targets"]
    if part == "execution" and targets == ["check-full"]:
        return "processes"
    if part == "all":
        if {"host-status-integration", "settings-integration"} <= set(targets) <= ISOLATED_MYSQL_TARGETS:
            return "settings"
        if targets == ["ts-client"]:
            return "typescript"
        if set(targets) in ISOLATED_CLI_GROUPS:
            return "cli"
    return None


def pair_promotion_processes(matrix):
    rows = matrix["include"]
    processes = [row for row in rows if isolated_lane(row) == "processes"]
    engine = [row for row in rows if isolated_lane(row) == "settings" and row["live_mysql"] and not row["resource"]
              and not row["live_postgres"] and not row["mysql_dialect"] and not row.get("groups")]
    if len(processes) != 1 or len(engine) != 1:
        return matrix
    execution, mysql = processes[0], engine[0]
    paired = dict(mysql, name=f"{execution['name']}+{mysql['name']}",
                  targets=sorted({*execution["targets"], *mysql["targets"]}), isolated="processes",
                  groups=[{"name": row["name"], "targets": row["targets"], "part": row["part"]}
                          for row in (execution, mysql)])
    return {"include": [paired if row is mysql else row for row in rows if row is not execution]}


def pair_promotion_clients(matrix):
    paired = []
    for row in matrix["include"]:
        if (row["part"] == "all" and "ts-client" in row["targets"] and not row["resource"] and not row["live_postgres"]
                and not row["mysql_dialect"] and not row.get("groups")):
            cli_targets = [target for target in row["targets"] if target != "ts-client"]
            cli = dict(name="+".join(cli_targets), targets=cli_targets, part="all")
            if isolated_lane(cli) == "cli":
                row = dict(row, isolated="clients", groups=[cli, dict(name="ts-client", targets=["ts-client"], part="all")])
        paired.append(row)
    return {"include": paired}


def qualification(suite, platform):
    targets = []
    if suite in ("footprint", "resources", "all"):
        resources = RESOURCES[:1] if suite == "footprint" else RESOURCES
        macos_only = {"measure-admission", "measure-message-admission",
                      "measure-model-dispatch", "measure-model-retry"}
        targets.extend(target for target in resources
                       if platform == "macos" or target not in macos_only)
    if suite in ("native", "all"):
        targets.extend(NATIVE)
        if platform == "linux":
            targets.extend(("login-signal-integration", "mysql-wire-integration"))
    return shards(targets, platform, limit=None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--targets", help="JSON target array from select_tests.py")
    source.add_argument("--suite", choices=("footprint", "resources", "native", "all"))
    parser.add_argument("--platform", choices=("linux", "macos"), default="linux")
    args = parser.parse_args()
    result = shards(json.loads(args.targets), args.platform) if args.targets is not None else qualification(args.suite, args.platform)
    print(json.dumps(result))


if __name__ == "__main__":
    main()
