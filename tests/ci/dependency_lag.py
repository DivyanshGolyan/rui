#!/usr/bin/env python3
import os
import re
import subprocess
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import NamedTuple

from conflict_alert import github, pages
from dependency_manifest import dependency_entries, string_field

ISSUE_LABEL = "deps-behind"
MARKER = "<!-- deps-behind -->"
TITLE = "Pinned dependencies behind upstream"
SERIES = {"openssl": 2}
PRERELEASE = re.compile(r"alpha|beta|rc|pre|dev", re.IGNORECASE)
NUMBERS = re.compile(r"\d+(?:\.\d+)*")
RELEASE_URL = re.compile(r"https://github\.com/([^/]+/[^/]+)/releases/download/([^/]+)/.+")
TAG_URL = re.compile(r"https://github\.com/([^/]+/[^/]+)/archive/refs/tags/(.+)\.tar\.gz")
SQLITE_URL = re.compile(r"https://www\.sqlite\.org/\d{4}/sqlite-amalgamation-(\d{7})\.zip")
SQLITE_CANDIDATE = re.compile(r"sqlite-amalgamation-(\d{7})\.zip")
COMMIT_URL = re.compile(r"git\+.+#[0-9a-fA-F]{40}")


class Pin(NamedTuple):
    name: str
    url: str | None


class Source(NamedTuple):
    kind: str
    repo: str | None
    current: str


class Behind(NamedTuple):
    name: str
    source: Source
    latest: str


def pins(manifest):
    entries = dependency_entries(manifest)
    if entries is None:
        raise ValueError("malformed dependency entries")
    return [Pin(name, string_field(fields, "url")) for name, fields in entries.items()]


def tracked(pin):
    if not pin.url:
        return None
    if match := RELEASE_URL.fullmatch(pin.url):
        return Source("releases", match.group(1), match.group(2))
    if match := TAG_URL.fullmatch(pin.url):
        return Source("tags", match.group(1), match.group(2))
    if match := SQLITE_URL.fullmatch(pin.url):
        return Source("sqlite", None, match.group(1))
    return None


class Version(NamedTuple):
    prefix: str
    numbers: tuple[int, ...]


def version(tag):
    match = NUMBERS.search(tag)
    if match is None or PRERELEASE.search(tag, match.end()):
        return None
    try:
        numbers = tuple(int(part) for part in match[0].split("."))
    except ValueError:
        return None
    return Version(tag[:match.start()], numbers)


def newest(name, current, candidates):
    pinned = version(current)
    if pinned is None:
        raise ValueError(f"unsupported pinned version {current!r}")
    width = SERIES.get(name, 0)
    best, latest = pinned.numbers, None
    for tag in candidates:
        found = version(tag)
        if found is None or found.prefix != pinned.prefix:
            continue
        if found.numbers[:width] != pinned.numbers[:width]:
            continue
        if found.numbers > best:
            best, latest = found.numbers, tag
    return latest


def _link(source, version):
    if source.kind == "sqlite":
        return f"[{version}](https://sqlite.org/download.html)"
    return f"[{version}](https://github.com/{source.repo}/releases/tag/{version})"


def body(behind, unchecked, failed, today):
    lines = [MARKER, f"Weekly check of the pins in `build.zig.zon`, as of {today}.", ""]
    if behind:
        lines += ["| Dependency | Pinned | Latest |", "| --- | --- | --- |"]
        lines += [f"| {entry.name} | {entry.source.current} | {_link(entry.source, entry.latest)} |"
                  for entry in behind]
    elif not failed:
        lines.append(f"All checked pins are current as of {today}.")
    lines.append("")
    if unchecked:
        lines += [f"Not checked (pinned to a commit): {', '.join(unchecked)}", ""]
    if failed:
        lines += [f"Could not check: {name} ({reason})" for name, reason in failed] + [""]
    if behind:
        lines.append("The PR that bumps these pins should say `Fixes #N` so merging closes this issue.")
    return "\n".join(lines).rstrip() + "\n"


def candidates(api, source, fetch_text):
    if source.kind == "releases":
        releases = pages(api, f"repos/{source.repo}/releases?")
        return [release["tag_name"] for release in releases
                if not release["draft"] and not release["prerelease"]]
    if source.kind == "tags":
        return [tag["name"] for tag in pages(api, f"repos/{source.repo}/tags?")]
    return SQLITE_CANDIDATE.findall(fetch_text("https://sqlite.org/download.html"))


def _reason(failure):
    text = (getattr(failure, "stderr", "") or str(failure)).strip()
    return text.splitlines()[0] if text else type(failure).__name__


def run(api, repo, manifest, fetch_text, today):
    behind, unchecked, failed, unavailable = [], [], [], []
    checked = 0
    try:
        declared = pins(manifest)
    except ValueError as failure:
        declared = []
        unavailable.append(("build.zig.zon", str(failure)))
    for pin in declared:
        source = tracked(pin)
        if source is None:
            if pin.url and COMMIT_URL.fullmatch(pin.url):
                unchecked.append(pin.name)
            else:
                unavailable.append((pin.name, "unsupported URL" if pin.url else "missing URL"))
            continue
        checked += 1
        try:
            latest = newest(pin.name, source.current, candidates(api, source, fetch_text))
        except (subprocess.CalledProcessError, OSError, ValueError) as failure:
            failed.append((pin.name, _reason(failure)))
            continue
        if latest is not None:
            behind.append(Behind(pin.name, source, latest))

    if checked and len(failed) == checked:
        print("::warning::every upstream check failed")
    failed.extend(unavailable)
    for name, reason in failed:
        print(f"::warning::{name}: {reason}")
    text = body(behind, unchecked, failed, today)
    issues = [issue for issue in pages(api, f"repos/{repo}/issues?labels={ISSUE_LABEL}&state=open")
              if "pull_request" not in issue]
    if issues:
        issue = issues[0]
        if issue["body"] != text:
            api("PATCH", f"repos/{repo}/issues/{issue['number']}", [("body", text)])
            action = f"updated issue #{issue['number']}"
        else:
            action = f"issue #{issue['number']} already current"
    elif behind or failed:
        api("POST", f"repos/{repo}/issues", [("title", TITLE), ("body", text), ("labels[]", ISSUE_LABEL)])
        action = "opened the issue"
    else:
        action = "nothing behind, no issue"
    print(f"behind: {len(behind)} of {checked} checked; not checked: {len(unchecked)}; "
          f"could not check: {len(failed)}; {action}")
    return 0


def fetch_text(url):
    request = urllib.request.Request(url, headers={"User-Agent": "rui-dependency-lag"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read().decode("utf-8", "replace")


def main():
    root = Path(__file__).resolve().parents[2]
    manifest = (root / "build.zig.zon").read_text()
    today = datetime.now(timezone.utc).date().isoformat()
    sys.exit(run(github, os.environ["GITHUB_REPOSITORY"], manifest, fetch_text, today))


if __name__ == "__main__":
    main()
