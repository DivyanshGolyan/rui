from pathlib import Path
from copy import deepcopy
import json
import re
import sys
import unittest

from release_numbers import (WIRE_OWNER, bump_error, main_base, released_tag,
                             wire_contract_at, wire_contract_difference, wire_version, wire_version_at)

ROOT = Path(__file__).resolve().parents[2]
GO_OWNER = re.compile(r'^const WireVersion = "(\d+)"$', re.MULTILINE)
GO_OWNER_FILE = "tests/qualification/measurement/measurement.go"
TS_OWNER = re.compile(r'^export const WIRE_VERSION = "(\d+)";$', re.MULTILINE)
TS_OWNER_FILE = "clients/ts/src/transport.ts"
NAME = "wire_version"
HEADER = r'Wire-Version\\?"?\s*:\s*\\?"?\d'
LITERALS = (
    ("src", (".zig",), re.compile(r'\\"(?:version|vers\\\\u0069on)\\":\s*(?:\\")?\d|\.version\s*=\s*"\d|' + HEADER, re.I)),
    ("tests/integration", (".py", ".sh"), re.compile(
        r"""\\?["']version\\?["']\s*:\s*\\?["']?\d|\bversion\s*=\s*["']\d|\[["']version["']\]\s*==?\s*["']\d|"""
        + HEADER, re.I)),
    ("tests/qualification", (".go",), re.compile(r'\bVersion:\s*"\d|\\?"version\\?":\s*\\?"?\d|' + HEADER, re.I)),
)


def wire_contract_error(tag, released, candidate, released_document, candidate_document):
    difference = wire_contract_difference(released_document, candidate_document)
    if difference is not None and candidate <= released:
        return (f"wire contract differs from release {tag} (wire_version {released}) at {difference}, "
                f"but wire_version is {candidate}; set src/wire_version.zig to {released + 1}, "
                "regenerate openapi.json")
    return None


def literal_findings(root):
    findings = []
    for directory, suffixes, pattern in LITERALS:
        for path in sorted((root / directory).rglob("*")):
            if path.suffix not in suffixes:
                continue
            for number, line in enumerate(path.read_text().splitlines(), 1):
                if pattern.search(line):
                    findings.append(f"{path.relative_to(root)}:{number}: {line.strip()[:120]}")
    return findings


class WireVersionTest(unittest.TestCase):
    def test_no_literal_wire_version_outside_the_owner(self):
        findings = literal_findings(ROOT)
        self.assertEqual(findings, [], "read protocol.wire_version (Zig), host_process.WIRE_VERSION "
                         "(fixtures) or measurement.WireVersion (Go) instead:\n" + "\n".join(findings))

    def test_the_literal_check_sees_each_form(self):
        cases = {
            ".zig": ['"{\\"version\\":\\"4\\",\\"type\\":\\"busy\\"}"', '"{\\"version\\":4}"',
                     '"{\\"vers\\\\u0069on\\":\\"4\\"}"', '"X-Rui-Wire-Version: 4\\r\\n"',
                     '"{\\"version\\": \\"4\\"}"', '.{ .version = "4" }'],
            ".py": ['{"version": "4"}', "{'version': '4'}", 'b\'{"version":"4"}\'', 'dict(version="4")',
                    'page["version"] = "2"', 'value["version"] == "4"', 'b"X-Rui-Wire-Version : 3\\r\\n"',
                    '{"X-Rui-Wire-Version": "4"}'],
            ".go": ['Request{Version: "4"}', '`{"version":"4"}`', '"X-Rui-Wire-Version: 4\\r\\n"', '`{"version": "4"}`'],
        }
        clean = {".zig": ['"{\\"version\\":\\"" ++ protocol.wire_version ++ "\\"}"'],
                 ".py": ['{"version": host_process.WIRE_VERSION}', 'b"version=1\\nstore=\\n"', "version=0 if x else 1"],
                 ".go": ["Request{Version: measurement.WireVersion}", 'const WireVersion = "4"']}
        patterns = {suffix: pattern for _, suffixes, pattern in LITERALS for suffix in suffixes}
        for suffix, lines in cases.items():
            for line in lines:
                self.assertRegex(line, patterns[suffix])
        for suffix, lines in clean.items():
            for line in lines:
                self.assertNotRegex(line, patterns[suffix])

    def test_fixtures_and_qualification_read_the_owner(self):
        owner = wire_version((ROOT / WIRE_OWNER).read_text())
        go = GO_OWNER.search((ROOT / GO_OWNER_FILE).read_text())
        self.assertIsNotNone(go, f"{GO_OWNER_FILE} declares no WireVersion")
        self.assertEqual(int(go[1]), owner, f"{GO_OWNER_FILE} WireVersion must equal {WIRE_OWNER}'s wire_version")
        ts = TS_OWNER.search((ROOT / TS_OWNER_FILE).read_text())
        self.assertIsNotNone(ts, f"{TS_OWNER_FILE} declares no WIRE_VERSION")
        self.assertEqual(int(ts[1]), owner, f"{TS_OWNER_FILE} WIRE_VERSION must equal {WIRE_OWNER}'s wire_version")
        sys.path.insert(0, str(ROOT / "tests/integration"))
        try:
            import host_process
        finally:
            sys.path.remove(str(ROOT / "tests/integration"))
        self.assertEqual(host_process.WIRE_VERSION, str(owner))

    def test_bump_rule(self):
        self.assertIsNone(bump_error(NAME, 4, 4, 4))
        self.assertIsNone(bump_error(NAME, 5, 4, 4), "one past the release is a fresh bump")
        self.assertIsNone(bump_error(NAME, 5, 5, 4), "a PR shares main's unreleased number")
        self.assertIsNotNone(bump_error(NAME, 6, 5, 4), "a second bump before a release")
        self.assertIsNotNone(bump_error(NAME, 6, 4, 4), "a skipped number")
        self.assertIsNone(bump_error(NAME, 4, 4, 2), "main already past the release is not the PR's bump")
        self.assertIsNotNone(bump_error(NAME, 5, 4, 2))
        self.assertIsNotNone(bump_error(NAME, 3, 4, 2), "a downgrade below main")

    def test_wire_contract_comparison(self):
        cases = (
            ("enum added without bump", {"enum": ["old"]}, {"enum": ["old", "new"]}, 22, '$["enum"][1]'),
            ("enum added with bump", {"enum": ["old"]}, {"enum": ["old", "new"]}, 23, None),
            ("documentation at every depth", {"description": "before", "items": [{"summary": "old"}]},
             {"description": "after", "items": [{"summary": "new", "example": 1, "examples": [2]}]}, 22, None),
            ("wire bound changed", {"items": {"x-rui-max-bytes": 10}},
             {"items": {"x-rui-max-bytes": 20}}, 22, '$["items"]["x-rui-max-bytes"]'),
            ("release label only", {"info": {"version": "22"}}, {"info": {"version": "23"}}, 22, None),
            ("nested version is wire", {"items": {"info": {"version": "a"}}},
             {"items": {"info": {"version": "b"}}}, 22, '$["items"]["info"]["version"]'),
            ("wire field removed", {"required": True}, {}, 22, '$["required"]'),
            ("JSON type changed", {"value": 1}, {"value": True}, 22, '$["value"]'),
            ("enum removed", {"enum": ["old", "new"]}, {"enum": ["old"]}, 22, '$["enum"][1]'),
            ("object order only", {"a": 1, "b": 2}, {"b": 2, "a": 1}, 22, None),
        )
        for name, before, after, candidate, path in cases:
            with self.subTest(name=name):
                error = wire_contract_error("v0.88.0", 22, candidate, before, after)
                if path is None:
                    self.assertIsNone(error)
                else:
                    self.assertEqual(error, f"wire contract differs from release v0.88.0 (wire_version 22) at {path}, "
                                     f"but wire_version is {candidate}; set src/wire_version.zig to 23, "
                                     "regenerate openapi.json")

    def test_annotation_changes_at_object_positions_are_ignored(self):
        for spelling in ("description", "summary", "example", "examples"):
            before = {"paths": {"/v1/read": {"post": {spelling: "before"}}},
                      "components": {"schemas": {"Thing": {spelling: "before", "properties": {
                          "field": {"anyOf": [{"type": "string", spelling: "before"}]}}}}}}
            after = deepcopy(before)
            after["paths"]["/v1/read"]["post"][spelling] = "after"
            schema = after["components"]["schemas"]["Thing"]
            schema[spelling] = "after"
            schema["properties"]["field"]["anyOf"][0][spelling] = "after"
            with self.subTest(spelling=spelling):
                self.assertIsNone(wire_contract_error("v0.1.0", 1, 1, before, after))

    def test_annotation_spellings_in_named_maps_are_wire_names(self):
        def document(container, entries):
            if container.startswith("components."):
                return {"components": {container.split(".", 1)[1]: entries}}
            return {container: entries}

        for container in ("properties", "patternProperties", "$defs", "definitions", "dependentSchemas",
                          "components.schemas", "components.parameters", "components.responses", "components.examples",
                          "paths", "responses", "content"):
            for spelling in ("description", "summary", "example", "examples"):
                before = {spelling: {"anyOf": [{"type": "string", "enum": ["old"], "x-rui-max-bytes": 200}]}}
                cases = [("added", {}, before), ("removed", before, {})]
                for constraint, value in (("x-rui-max-bytes", 999), ("enum", ["old", "new"]), ("type", "integer")):
                    after = deepcopy(before)
                    after[spelling]["anyOf"][0][constraint] = value
                    cases.append((constraint, before, after))
                for change, before_entries, after_entries in cases:
                    with self.subTest(container=container, spelling=spelling, change=change):
                        error = wire_contract_error("v0.1.0", 1, 1, document(container, before_entries),
                                                    document(container, after_entries))
                        self.assertIsNotNone(error)
                after = deepcopy(before)
                after[spelling]["description"] = "annotation on a named schema"
                with self.subTest(container=container, spelling=spelling, change="annotation only"):
                    self.assertIsNone(wire_contract_error("v0.1.0", 1, 1, document(container, before),
                                                         document(container, after)))

    def test_annotation_spellings_in_literal_values_are_wire_data(self):
        for keyword in ("const", "enum", "default", "value", "x-rui-contract", "security"):
            for spelling in ("description", "summary", "example", "examples"):
                before_value, after_value = {spelling: "before"}, {spelling: "after"}
                before = {keyword: [before_value] if keyword in ("enum", "security") else before_value}
                after = {keyword: [after_value] if keyword in ("enum", "security") else after_value}
                with self.subTest(keyword=keyword, spelling=spelling):
                    self.assertIsNotNone(wire_contract_error("v0.1.0", 1, 1, before, after))

    def test_wire_contract_changes_bump_wire_version(self):
        tag = released_tag(ROOT)
        if tag is None:
            self.skipTest("no v* release tags in this checkout; the policy job checks out with fetch-depth 0")
        if main_base(ROOT) is None:
            self.skipTest("no origin/main in this checkout to take the merge base from")
        released = wire_contract_at(ROOT, tag)
        if released is None:
            self.skipTest(f"release {tag} has no openapi.json")
        candidate_document = json.loads((ROOT / "openapi.json").read_text())
        error = wire_contract_error(tag, released[0], wire_version((ROOT / WIRE_OWNER).read_text()),
                                    released[1], candidate_document)
        if error:
            self.fail(error)

    def test_wire_version_moves_once_per_release(self):
        tag = released_tag(ROOT)
        if tag is None:
            self.skipTest("no v* release tags in this checkout; the policy job checks out with fetch-depth 0")
        base_commit = main_base(ROOT)
        if base_commit is None:
            self.skipTest("no origin/main in this checkout to take the merge base from")
        released = wire_version_at(ROOT, tag)
        base = wire_version_at(ROOT, base_commit)
        candidate = wire_version((ROOT / WIRE_OWNER).read_text())
        error = bump_error(NAME, candidate, base, released)
        if error:
            self.fail(f"{error} (release {tag}, main at {base_commit[:12]})")


if __name__ == "__main__":
    unittest.main()
