from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = (ROOT / "build.zig.zon").read_text()

SQLITE_BEFORE = ('        .sqlite = .{\n'
                 '            .url = "https://www.sqlite.org/2026/sqlite-amalgamation-3530400.zip",\n'
                 '            .hash = "N-V-__8AAGVtrgCcOcmjrOJnagmnRyMrcKaOo09KbU-vu8w8",\n        },\n')
SQLITE_AFTER = ('        .sqlite = .{\n'
                '            .url = "https://www.sqlite.org/2026/sqlite-amalgamation-3540100.zip",\n'
                '            .hash = "N-V-__8AAETTsABEodUZZFAyfdAm9hEyqBXuLw9pRSO0vFh9",\n        },\n')


def with_entry(manifest, name, block):
    replaced, count = re.subn(rf"        \.{name} = \.\{{\n.*?\n        \}},\n", lambda _: block, manifest, count=1, flags=re.S)
    if count != 1:
        raise AssertionError(f"build.zig.zon has no dependency entry {name}")
    return replaced


def sqlite_bump():
    return with_entry(MANIFEST, "sqlite", SQLITE_BEFORE), with_entry(MANIFEST, "sqlite", SQLITE_AFTER)
