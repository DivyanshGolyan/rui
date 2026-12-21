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
IDENTIFIER = r'"((?:[^"\\]|\\.)+)"'
ENTRY = re.compile(r'^        \.\{ \.model = \.\{ \.provider = ' + IDENTIFIER + r', \.id = ' + IDENTIFIER)


def facts(text):
    return PROVENANCE.sub("", text)


def entries(text):
    rows = {}
    for line in text.splitlines():
        if match := ENTRY.match(line):
            key = tuple(re.sub(r"\\(.)", r"\1", part) for part in match.groups())
            rows[key] = line
    return rows


def summary(old, new):
    before, after = entries(old), entries(new)
    added, removed = sorted(after.keys() - before.keys()), sorted(before.keys() - after.keys())
    changed = sum(before[key] != after[key] for key in before.keys() & after.keys())
    return added, removed, changed


def main(argv=None):
    parser = argparse.ArgumentParser(description="Regenerate src/model_catalog_snapshot.zig from models.dev; exit 3 when its model facts changed.")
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
        for provider, model in models[:LISTED]:
            print(f"  {sign} {provider} {model}")
        if len(models) > LISTED:
            print(f"  {sign} ... {len(models) - LISTED} more")
    return 3


if __name__ == "__main__":
    sys.exit(main())
