"""Regenerate the shipped model catalog, src/model_catalog_snapshot.zig, from models.dev.

    python3 tests/ci/model_catalog_refresh.py [--source API_JSON] [--zig PATH]

Downloads https://models.dev/api.json (or reads API_JSON), runs `zig build model-catalog`, and exits 3 when
the model facts changed. When only the source name and digest changed, it restores the old file and exits 0.
"""
import argparse
import datetime
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

SNAPSHOT = Path("src/model_catalog_snapshot.zig")
URL = "https://models.dev/api.json"
PROVENANCE = re.compile(r"(?m)^// (Generated projection of .*|Source SHA-256: .*)$")
LISTED = 30
ENTRY = re.compile(r'(?m)^        \.\{ \.id = "([^"]+)"')


def facts(text):
    return PROVENANCE.sub("", text)


def ids(text):
    return set(ENTRY.findall(text))


def summary(old, new):
    before, after = ids(old), ids(new)
    added, removed = sorted(after - before), sorted(before - after)
    changed = sum(1 for line in set(new.splitlines()) - set(old.splitlines()) if ENTRY.match(line)) - len(added)
    return added, removed, changed


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", type=Path)
    parser.add_argument("--zig", default="zig")
    args = parser.parse_args(argv)
    old = SNAPSHOT.read_text()
    with tempfile.TemporaryDirectory() as scratch:
        source = Path(scratch, f"models-dev-api-{datetime.datetime.now(datetime.UTC):%Y%m%d}.json")
        if args.source:
            shutil.copyfile(args.source, source)
        else:
            request = urllib.request.Request(URL, headers={"User-Agent": "rui-model-catalog-refresh"})
            with urllib.request.urlopen(request, timeout=60) as reply:
                source.write_bytes(reply.read())
        subprocess.run([args.zig, "build", "model-catalog", "--", str(source)], check=True)
    new = SNAPSHOT.read_text()
    if facts(new) == facts(old):
        SNAPSHOT.write_text(old)
        print("model catalog: models.dev facts unchanged")
        return 0
    added, removed, changed = summary(old, new)
    print(f"model catalog: {len(added)} added, {len(removed)} removed, {changed} changed")
    for sign, models in (("+", added), ("-", removed)):
        for model in models[:LISTED]:
            print(f"  {sign} {model}")
        if len(models) > LISTED:
            print(f"  {sign} ... {len(models) - LISTED} more")
    return 3


if __name__ == "__main__":
    sys.exit(main())
