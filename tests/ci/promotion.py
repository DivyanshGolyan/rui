#!/usr/bin/env python3
"""Explain a red promotion step: rank the batch's commits as its suspects, or bisect it by hand.

A promotion qualifies main HEAD against the batch since `stable`, the last
promoted release. When a job fails, `suspects` reads the job's failure record
(steps.py, run_selected.py) and ranks the batch's commits by how the selector
reaches each failed step's targets: a commit whose own source or script a
target runs ranks first, then one the selector's import, link or path rules
reach it through, then one a fallback or coverage rule alone selects. No step
is replayed. A failed step's log tail rides in the record and prints beside
the ranking.

`bisect` is the manual path: a named step's recorded command is replayed at
the batch's first-parent commits by binary search, capped at BISECT_CAP_SECONDS.
Replay output goes to files. The verdict never turns a promotion green.
"""
import argparse
from concurrent.futures import ProcessPoolExecutor
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import time

from git_command import git
import build_files
import fixture_reach
from promotion_lines import BISECT_PREFIX, EXCERPT_PREFIX, SUSPECT_PREFIX
import select_tests
import steps
from qualification import matrix_targets

BISECT_CAP_SECONDS = 90 * 60
TOP_SUSPECTS = 5
SNAPSHOT_WORKERS = 4
UNATTRIBUTED = "unattributed"
SNAPSHOT = ("src", "tests", "build", "build.zig", "build.zig.zon")
TIER_LABELS = {select_tests.DIRECT: "tier a (own source)", select_tests.GRAPH: "tier b (import or rule)",
               select_tests.BROAD: "tier c (fallback)", UNATTRIBUTED: "unattributed (the selector could not read this commit)"}


def targets_of(step_name):
    return [target for word in step_name.split() if not word.startswith("-") for target, _ in matrix_targets(word)]


def fetch(base, head):
    if git("rev-parse", "--is-shallow-repository") == "true":
        git("fetch", "--quiet", "--unshallow", "--no-tags", "origin", head)
    for sha in (base, head):
        if subprocess.run(["git", "cat-file", "-e", f"{sha}^{{commit}}"], capture_output=True).returncode:
            git("fetch", "--quiet", "--no-tags", "origin", sha)


def batch(base, head):
    if subprocess.run(["git", "merge-base", "--is-ancestor", base, head]).returncode:
        raise SystemExit(f"{base} is not an ancestor of {head}; the batch has no linear history")
    listed = git("rev-list", "--first-parent", "--reverse", f"{base}..{head}")
    return listed.split() if listed else []


GENERIC_TOKENS = frozenset({
    "error", "errors", "failed", "failure", "failures", "fails", "fail", "test", "tests", "testing", "expected",
    "actual", "output", "stdout", "stderr", "assert", "assertion", "exit", "process", "command", "replay",
    "passed", "passes", "return", "returns", "function", "import", "public", "private", "string", "value",
    "values", "none", "true", "false", "traceback", "during", "before", "after", "should", "could", "would",
    "there", "their", "which", "where", "while", "never", "always", "build", "python", "unittest", "files",
    "file", "lines", "line", "error:", "ERROR", "FAIL", "PASS", "result", "results", "status", "failing",
})
FILE_TOKEN = re.compile(r"[A-Za-z_][\w-]*\.(?:go|zig|py|sh|ts|c|h|cjs|json|md|yml|txt)\b")
PATH_TOKEN = re.compile(r"[\w.-]+(?:/[\w.-]+)+\.\w+")
QUOTED_TOKEN = re.compile(r'"([^"\n]{5,80})"')
WORD_TOKEN = re.compile(r"[A-Za-z_]\w{4,}")
LOG_TOKENS_SHOWN = 4


FAILURE_LINE = re.compile(r"FAIL|panic|[Ee]rror|assert|[Ee]xpected|Traceback|\b[\w/.-]+\.(?:go|zig|py|sh|cjs|ts):\d+")
IDENTIFIER_TOKEN = re.compile(r"[a-z]+_\w+|[A-Z][a-z]+[A-Z]\w*|[a-z]+[A-Z]\w*|[A-Za-z_]\w*\.\w+")


def tokens_of(text):
    found = set(PATH_TOKEN.findall(text)) | set(FILE_TOKEN.findall(text)) | set(QUOTED_TOKEN.findall(text))
    found |= set(WORD_TOKEN.findall(text))
    return {token for token in found if token not in GENERIC_TOKENS}


def log_tokens_of(excerpt):
    failing = "\n".join(line for line in excerpt if FAILURE_LINE.search(line))
    found = set(PATH_TOKEN.findall(failing)) | set(FILE_TOKEN.findall(failing)) | set(QUOTED_TOKEN.findall(failing))
    found |= set(IDENTIFIER_TOKEN.findall(failing))
    return {token for token in found if token not in GENERIC_TOKENS}


def change_tokens(patch):
    tokens, path = {}, None
    for line in patch.splitlines():
        if line.startswith("diff --git a/"):
            path = line.rsplit(" b/", 1)[-1]
            tokens[path] = tokens_of(path)
        elif path is not None and line[:1] in ("+", "-") and line[:3] not in ("+++", "---"):
            tokens[path] |= tokens_of(line[1:])
    return tokens


def common_tokens(entries):
    if len(entries) < 4:
        return frozenset()
    seen = {}
    for entry in entries:
        for token in set().union(*entry.get("tokens", {}).values()):
            seen[token] = seen.get(token, 0) + 1
    return frozenset(token for token, count in seen.items() if count > len(entries) / 2)


def rank(targets, entries, limit=TOP_SUSPECTS, log=frozenset()):
    shared_away = common_tokens(entries)
    log = frozenset(log) - shared_away
    ranked = []
    for position, entry in enumerate(entries):
        best, files = None, []
        for path, reaches in entry["paths"].items():
            tiers = [reaches[target] for target in targets if target in reaches]
            if not tiers:
                continue
            tier = min(tiers)
            if best is None or tier < best:
                best, files = tier, [path]
            elif tier == best:
                files.append(path)
        matched = {path: hits for path, tokens in entry.get("tokens", {}).items()
                   if (hits := (tokens & log) - shared_away)}
        shared = set().union(*matched.values()) if matched else set()
        if entry.get("error") and targets:
            best = UNATTRIBUTED
        elif best is None and not shared or entry.get("error"):
            continue
        ranked.append(dict(sha=entry["sha"], subject=entry["subject"], tier=best, log=sorted(shared),
                           files=sorted(set(files) | set(matched)), position=position))
    ranked.sort(key=lambda suspect: (suspect["tier"] == UNATTRIBUTED, 0 if suspect["log"] else 1,
                                     -len(suspect["log"]), rank_tier(suspect["tier"]), -suspect["position"]))
    return ranked[:limit]


def rank_tier(tier):
    return 3 if tier is None or tier == UNATTRIBUTED else tier


def pull_request(subject):
    match = re.search(r"\(#(\d+)\)\s*$", subject)
    return f"PR #{match[1]}" if match else "no PR number in the subject"


def reason(suspect):
    parts = []
    if suspect["log"]:
        shown = ", ".join(suspect["log"][:LOG_TOKENS_SHOWN])
        parts.append(f"log match on {len(suspect['log'])} token{'s' if len(suspect['log']) != 1 else ''} ({shown})")
    if suspect["tier"] is not None:
        parts.append(TIER_LABELS[suspect["tier"]])
    return ", ".join(parts) or "log match"


def suspect_lines(name, targets, ranked, size):
    if size == 0:
        return [f"{SUSPECT_PREFIX}{name}: no commits between the base and head, so nothing to rank"]
    if not ranked and not targets:
        return [f"{SUSPECT_PREFIX}{name}: not a selector target; read its log"]
    if not ranked:
        return [f"{SUSPECT_PREFIX}{name}: none of the {size} batch commits selects {', '.join(targets)}; "
                "read the failed step's log"]
    return [f"{SUSPECT_PREFIX}{name}: {number}. {suspect['sha']} {pull_request(suspect['subject'])}, "
            f"{reason(suspect)}: {suspect['subject']}" + (f"; touched {', '.join(suspect['files'])}" if suspect["files"] else "")
            for number, suspect in enumerate(ranked, 1)]


def snapshot_attribution(sha):
    paths, parent = select_tests.changed_paths(f"{sha}^1", sha)
    subject = git("log", "-1", "--format=%s", sha)
    patch = subprocess.run(["git", "diff", "--no-renames", "-U0", parent, sha], cwd=select_tests.ROOT, check=True,
                           capture_output=True, text=True, errors="surrogateescape").stdout
    entry = dict(sha=sha, subject=subject, paths={}, tokens=change_tokens(patch))
    if not paths:
        return entry
    with tempfile.TemporaryDirectory(prefix="promotion-snapshot-") as scratch:
        root = Path(scratch)
        listed = git("ls-tree", "--name-only", sha, cwd=select_tests.ROOT).split()
        present = [name for name in listed if name in SNAPSHOT]
        archive = subprocess.run(["git", "archive", "--format=tar", sha, *present], cwd=select_tests.ROOT,
                                 check=True, capture_output=True).stdout
        tarfile.open(fileobj=io.BytesIO(archive)).extractall(root, filter="data")

        def read(name):
            return (root / name).read_text(encoding="utf-8", errors="surrogateescape") if (root / name).is_file() else None

        names = sorted(path.relative_to(root).as_posix() for path in root.rglob("*") if path.is_file())
        contents = select_tests.revision_contents(paths, parent, sha)
        entry["paths"] = attribute_paths(paths, root, names, read, contents)
    return entry


def attribute_paths(paths, root, names, read, contents):
    graph = select_tests.Graph(names, read)
    available = set(build_files.steps(root))
    literals = select_tests.fixture_literals_of(graph, read)
    reach = fixture_reach.load()
    return {path: select_tests.attribute(path, graph, available, contents=contents, fixture_literals=literals, reach=reach)
            for path in paths}


def attribute_or_unattributed(sha, attribute=snapshot_attribution):
    try:
        return attribute(sha)
    except Exception as error:
        return dict(sha=sha, subject="(subject unavailable)", paths={}, tokens={}, error=repr(error))


def attributed(shas, attribute=snapshot_attribution):
    workers = min(len(shas), SNAPSHOT_WORKERS, os.cpu_count() or 1)
    if attribute is snapshot_attribution and workers > 1:
        with ProcessPoolExecutor(max_workers=workers) as pool:
            entries = list(pool.map(attribute_or_unattributed, shas))
    else:
        entries = [attribute_or_unattributed(sha, attribute) for sha in shas]
    # The position in first-parent order breaks ties in the report.
    for entry in entries:
        if "error" in entry:
            print(f"{SUSPECT_PREFIX}note: could not attribute {entry['sha']} ({entry['error']}); "
                  "it is listed last as unattributed")
    return entries


def excerpt_lines(name, failed):
    excerpt = failed.get("excerpt") or []
    if not excerpt:
        return []
    return [f"{EXCERPT_PREFIX}{name}: {len(excerpt)} lines of the failed step's output, its failure lines first:",
            *(f"{EXCERPT_PREFIX}{name}: {line}" for line in excerpt),
            f"{EXCERPT_PREFIX}{name}: end of excerpt"]


def suspect_report(failed, entries, known=None):
    if not failed:
        return [f"{SUSPECT_PREFIX}no recorded step failed, so there is nothing to rank; read the job's failed step"]
    lines = []
    for failure in failed:
        targets = [target for target in targets_of(failure["name"]) if known is None or target in known]
        log = log_tokens_of(failure.get("excerpt") or [])
        lines += suspect_lines(failure["name"], targets, rank(targets, entries, log=log), len(entries))
        lines += excerpt_lines(failure["name"], failure)
    return lines


def suspects(base, head, failed_path):
    failed = steps.failures(failed_path) if failed_path else []
    entries, known = [], None
    if failed:
        fetch(base, head)
        entries = attributed(batch(base, head))
        known = set(build_files.steps(select_tests.ROOT))
    print("\n".join(suspect_report(failed, entries, known)))


def capped(good, bad, commits, replays):
    return dict(verdict="capped", first=commits[good + 1], last=commits[bad], narrowed=bad - good,
                batch_passed=good >= 0, replays=replays)


def bisect(commits, base, passes, deadline=None, clock=time.monotonic):
    if not commits:
        return dict(verdict="empty-batch", replays=[])
    replays = []

    def run(sha):
        ok = passes(sha)
        replays.append(dict(sha=sha, passed=ok))
        return ok

    def out_of_time():
        return deadline is not None and clock() >= deadline

    good, bad = -1, len(commits) - 1
    if out_of_time():
        return capped(good, bad, commits, replays)
    if run(commits[bad]):
        return dict(verdict="not-reproduced", replays=replays)
    while bad - good > 1:
        if out_of_time():
            return capped(good, bad, commits, replays)
        middle = (good + bad) // 2
        if run(commits[middle]):
            good = middle
        else:
            bad = middle
    if bad == 0:
        if out_of_time():
            return capped(good, bad, commits, replays)
        if not run(base):
            return dict(verdict="before-batch", replays=replays)
    return dict(verdict="culprit", culprit=commits[bad], replays=replays)


def capped_line(result):
    minutes = BISECT_CAP_SECONDS // 60
    replays = result["replays"]
    if not replays:
        return f"the {minutes}-minute cap left this step unreplayed; read its log"
    count = f"{len(replays)} replay{'s' if len(replays) != 1 else ''}"
    first, last = result["first"], result["last"]
    if not result["batch_passed"]:
        found = f"is {first}" if first == last else f"is one of {first} to {last}"
        return (f"stopped at the {minutes}-minute cap after {count}; the first failing commit {found} "
                f"or before this batch (stable not checked)")
    return (f"stopped at the {minutes}-minute cap after {count}; the first failing commit is one of the "
            f"{result['narrowed']} commits from {first} to {last}")


def describe(result, base, head):
    verdict = result["verdict"]
    if verdict == "culprit":
        subject = git("log", "-1", "--format=%s", result["culprit"])
        return f"first fails at {result['culprit']} ({subject})"
    if verdict == "capped":
        return capped_line(result)
    return {
        "empty-batch": f"no commits between {base} and {head}",
        "not-reproduced": f"did not fail again at {head}; treat it as a flake until it recurs",
        "before-batch": f"fails at {base} too, before this batch; look at the runner or a test that depends on time",
    }[verdict]


def bisect_steps(failed, commits, base, head, replay, deadline, clock=time.monotonic, saved=None):
    results, lines = [], []
    for index, step in enumerate(failed):
        result = bisect(commits, base, lambda sha: replay(index, step, sha), deadline=deadline, clock=clock)
        result.update(step=step["name"], argv=step["argv"])
        results.append(result)
        lines.append(f"{BISECT_PREFIX}{step['name']}: {describe(result, base, head)}")
        if saved:
            saved(results)
    return results, lines


def run_bisect(base, head, failed, logs):
    if not failed:
        print(f"{BISECT_PREFIX}no recorded step failed, so there is nothing to replay; read the job's failed step")
        return
    fetch(base, head)
    commits = batch(base, head)
    logs.mkdir(parents=True, exist_ok=True)
    env = {key: value for key, value in os.environ.items() if key != "GITHUB_STEP_SUMMARY"}

    def replay(index, step, sha):
        git("checkout", "--quiet", "--force", "--detach", sha)
        name = f"{index}-{sha}"
        replay_env = dict(env, STEP_OUTPUT=str(logs / f"{name}-output"))
        with open(logs / f"{name}.log", "w") as log:
            code = subprocess.run(step["argv"], stdout=log, stderr=subprocess.STDOUT, env=replay_env).returncode
        print(f"{step['name']}: replay at {sha}: {'passed' if code == 0 else f'failed (exit {code})'}", flush=True)
        return code == 0

    def save(results):
        verdict = dict(base=base, head=head, batch=len(commits), steps=results)
        (logs / "verdict.json").write_text(json.dumps(verdict, indent=2) + "\n")

    deadline = time.monotonic() + BISECT_CAP_SECONDS
    save([])
    try:
        _, lines = bisect_steps(failed, commits, base, head, replay, deadline, saved=save)
    finally:
        git("checkout", "--quiet", "--force", "--detach", head)
    print("\n".join(lines))
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a") as output:
            print("\n" + "\n".join(lines) + "\n", file=output)


def bisect_targets(step_name):
    targets = targets_of(step_name)
    known = set(build_files.steps(select_tests.ROOT))
    unknown = [target for target in targets if target not in known]
    if not targets or unknown:
        named = ", ".join(unknown) or step_name or "(none)"
        raise SystemExit(f"bisect-step {named!r} is not a build target at HEAD, so there is no zig build command to replay; "
                         "name the selector targets the failed step ran (its space-separated targets)")
    return targets


def manual_steps(step_name):
    from run_selected import command
    return [dict(name=step_name, argv=command(bisect_targets(step_name)))]


def manual_bisect(base, head, step_name, logs):
    run_bisect(base, head, manual_steps(step_name), logs)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    rank_parser = commands.add_parser("suspects", help="rank the batch's commits for each recorded failed step")
    rank_parser.add_argument("--base", required=True, help="last promoted commit (stable)")
    rank_parser.add_argument("--head", required=True, help="promotion candidate (main HEAD)")
    rank_parser.add_argument("--failed", type=Path, default=steps.record_path(), help="the job's failure record")
    bisect_parser = commands.add_parser("bisect", help="manual: replay one step across base..head by binary search")
    bisect_parser.add_argument("--base", required=True, help="commit the batch starts after")
    bisect_parser.add_argument("--head", required=True, help="last commit of the batch")
    bisect_parser.add_argument("--step", required=True, help="the failed step's name: its space-separated targets")
    bisect_parser.add_argument("--logs", required=True, type=Path, help="directory for each replay's output")
    targets_parser = commands.add_parser("bisect-targets", help="print a manual bisect's targets as the setup action takes them")
    targets_parser.add_argument("--step", required=True, help="the failed step's name: its space-separated targets")
    args = parser.parse_args()
    if args.command == "suspects":
        suspects(args.base, args.head, args.failed)
    elif args.command == "bisect-targets":
        print(json.dumps(bisect_targets(args.step)))
    else:
        manual_bisect(args.base, args.head, args.step, args.logs)


if __name__ == "__main__":
    sys.exit(main())
