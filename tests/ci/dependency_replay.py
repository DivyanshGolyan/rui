import json
from pathlib import Path

from dependency_manifest import dependency_entries, field_spans, string_field

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = (ROOT / "build.zig.zon").read_text()

SQLITE_BEFORE = ('.{\n'
                 '            .url = "https://www.sqlite.org/2026/sqlite-amalgamation-3530400.zip",\n'
                 '            .hash = "N-V-__8AAGVtrgCcOcmjrOJnagmnRyMrcKaOo09KbU-vu8w8",\n        }')
SQLITE_AFTER = ('.{\n'
                '            .url = "https://www.sqlite.org/2026/sqlite-amalgamation-3540100.zip",\n'
                '            .hash = "N-V-__8AAETTsABEodUZZFAyfdAm9hEyqBXuLw9pRSO0vFh9",\n        }')


def with_entry(text, path, value):
    name, *rest = path
    span = field_spans(text)[name]
    if rest:
        value = with_entry(text[span], rest, value)
    return text[:span.start] + value + text[span.stop:]


def repin(manifest, package, *keys):
    entry = dependency_entries(manifest)[package]
    for key in keys:
        value = json.dumps(string_field(entry, key) + "-edited")
        edited = with_entry(manifest, ("dependencies", package, key), value)
        if edited == manifest:
            raise AssertionError(f"unchanged {package}.{key}")
        manifest = edited
    return manifest


def change_version(manifest):
    version = manifest[field_spans(manifest)["version"]]
    return with_entry(manifest, ("version",), '"0.0.1"' if version == '"0.0.0"' else '"0.0.0"')


def sqlite_bump():
    path = ("dependencies", "sqlite")
    return with_entry(MANIFEST, path, SQLITE_BEFORE), with_entry(MANIFEST, path, SQLITE_AFTER)
