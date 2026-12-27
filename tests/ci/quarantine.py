#!/usr/bin/env python3
import datetime
import json
from pathlib import Path
import re

from report_issue import failure_evidence, untimed
from strict_paths import strict

LIST = Path(__file__).with_name("quarantine.json")
FIELDS = {"signature", "path", "issue", "owner", "added", "expires"}
MAX_DAYS = 14
NEVER = re.compile(r"store|recovery|upgrade", re.IGNORECASE)
ZIG_TEST = re.compile(r"zig test '(.*)' (?:failed(?: \(\w+\))?|terminated with signal \w+)")
SUMMARY = re.compile(r"^Build Summary: \d+/\d+ steps succeeded \((\d+) failed\)", re.M)
OWNER = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})")


def subject(signature):
    if signature.startswith("zig test "):
        zig = ZIG_TEST.fullmatch(signature)
        return zig[1] if zig else signature
    return signature.split(": ", 1)[0]


def entries(path=LIST):
    return json.loads(path.read_text())["flakes"]


def problems(listed, root):
    found, seen = [], set()
    for index, entry in enumerate(listed):
        name = f"entry {index} ({entry.get('signature', '?')[:60]})"
        if set(entry) != FIELDS:
            found.append(f"{name} has fields {sorted(entry)}, not {sorted(FIELDS)}")
            continue
        if entry["signature"] in seen:
            found.append(f"{name} repeats a signature")
        seen.add(entry["signature"])
        if not (root / entry["path"]).is_file():
            found.append(f"{name} names {entry['path']}, which does not exist")
        if strict([entry["path"]]) or NEVER.search(entry["path"]) or NEVER.search(subject(entry["signature"])):
            found.append(f"{name} is a Store, recovery or upgrade test, which always fails for real")
        if entry["path"].startswith("tests/integration/"):
            path, _, detail = entry["signature"].partition(": ")
            line, _, exception = detail.rpartition(" raised ")
            if path != entry["path"] or not line.strip() or not exception.strip():
                found.append(f"{name}: a fixture's signature needs its path, raising line and exception")
        if not (isinstance(entry["issue"], int) and entry["issue"] > 0):
            found.append(f"{name} needs its tracking issue's number")
        if not (isinstance(entry["owner"], str) and OWNER.fullmatch(entry["owner"])):
            found.append(f"{name} needs an owner's GitHub login")
        try:
            days = (datetime.date.fromisoformat(entry["expires"]) - datetime.date.fromisoformat(entry["added"])).days
        except (TypeError, ValueError):
            found.append(f"{name} needs ISO dates for added and expires")
            continue
        if not 0 < days <= MAX_DAYS:
            found.append(f"{name} expires {days} days after it was added; the most is {MAX_DAYS}")
    return found


def today():
    return datetime.datetime.now(datetime.timezone.utc).date().isoformat()


def listed(output, flakes, day, cases):
    log = untimed(output)
    active = {flake["signature"]: flake for flake in flakes if flake["added"] <= day <= flake["expires"]}
    summary = SUMMARY.search(log)
    if not active or not summary:
        return []
    evidence = failure_evidence(log, cases)
    if evidence.standalone or evidence.other or len(evidence.commands) != int(summary[1]):
        return []
    matched = {}
    for command in evidence.commands:
        if not command.fixtures:
            return []
        for fixture in command.fixtures:
            if not fixture.assertion or (command.first_script and command.first_script != fixture.path):
                return []
            signature = fixture.assertion.signature
            entry = active.get(signature)
            if not entry or entry["path"] != fixture.path:
                return []
            matched[signature] = entry
    return list(matched.values())
