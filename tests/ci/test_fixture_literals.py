from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))
try:
    import product_defaults
finally:
    sys.path.remove(str(ROOT / "tests/integration"))

FIXTURES = (("tests/integration", (".py", ".sh")),)
TOOL_LIST_SCANNED = (("src", (".zig",)), ("tests", (".py", ".sh", ".zig", ".go")))
TOOL_OWNER = "src/built_in_tool.zig"
STATEMENT_TABLE = "src/store/rsql_table.zig"
PROSE_WORDS = 5
SMALLEST_NUMBER = 1000
SMALLEST_WINDOW = 100_000
STRING = re.compile(r'''[rbfu]{0,2}"((?:[^"\\\n]|\\.)*)"|[rbfu]{0,2}'((?:[^'\\\n]|\\.)*)\'''')


def files(root, scanned, skip=()):
    for directory, suffixes in scanned:
        for path in sorted((root / directory).rglob("*")):
            relative = str(path.relative_to(root))
            if path.suffix in suffixes and relative not in skip and "node_modules" not in path.parts:
                yield relative, path.read_text(errors="replace").splitlines()


def owned_numbers(root):
    providers = re.search(r"pub const Provider = enum \{([^}]*)\}", (root / "src/provider_name.zig").read_text())
    defaults = product_defaults.DEFAULTS
    numbers = {}
    for name, value in vars(defaults).items():
        if isinstance(value, int):
            numbers[value] = f"DEFAULTS.{name}"
    for provider, tokens in defaults.provider_compaction_triggers.items():
        numbers[tokens] = f"DEFAULTS.provider_compaction_triggers[{provider!r}]"
    models = [(model, repr(model)) for model in product_defaults.catalog_for("openai")
              if product_defaults.context_window(model) >= SMALLEST_WINDOW]
    for model, spelled in [(defaults.recommended_model, "DEFAULTS.recommended_model"), (None, "an unlisted model")] + models:
        numbers.setdefault(product_defaults.context_window(model), f"context_window({spelled})")
        for provider in re.findall(r"\w+", providers[1]):
            numbers.setdefault(product_defaults.compaction_trigger(provider, model), f"compaction_trigger({provider!r}, {spelled})")
    return {value: name for value, name in numbers.items() if value >= SMALLEST_NUMBER}


def number_findings(root, numbers):
    spellings = {spelled: value for value in numbers for spelled in (str(value), f"{value:,}")}
    pattern = re.compile(r"(?<![\w.,])(" + "|".join(map(re.escape, sorted(spellings, key=len, reverse=True)))
                         + r")(?![\w]|[.,]\d)")
    findings = []
    for path, lines in files(root, FIXTURES):
        for number, line in enumerate(lines, 1):
            for match in pattern.finditer(line):
                findings.append(f"{path}:{number}: {match[1]} is {numbers[spellings[match[1]]]}: {line.strip()[:100]}")
    return findings


def words(text):
    return re.findall(r"[A-Za-z0-9_'-]+", text)


def catalog_prose(root):
    source = (root / "src/caller_error.zig").read_text()
    entry = re.compile(r'^\s*\.(\w+) => \.\{.*?\.says = "((?:[^"\\]|\\.)*)", \.next = "((?:[^"\\]|\\.)*)"', re.MULTILINE)
    codes = {}
    for code, says, next_ in entry.findall(source):
        for sentence in re.split(r"(?<=[.?])\s+", says + " " + next_):
            opening = tuple(words(sentence)[:PROSE_WORDS])
            if len(opening) == PROSE_WORDS:
                codes.setdefault(opening, set()).add(code)
    runs = {opening: " or ".join(sorted(names)) for opening, names in codes.items()}
    if not runs:
        raise AssertionError("src/caller_error.zig: no catalog prose found; teach this check the new form")
    return runs


def prose_findings(root, runs):
    findings = []
    for path, lines in files(root, FIXTURES):
        for number, line in enumerate(lines, 1):
            for match in STRING.finditer(line):
                text = words(match[1] if match[1] is not None else match[2] or "")
                code = next((runs[tuple(text[i:i + PROSE_WORDS])] for i in range(len(text) - PROSE_WORDS + 1)
                             if tuple(text[i:i + PROSE_WORDS]) in runs), None)
                if code:
                    findings.append(f"{path}:{number}: [{code}] prose: {line.strip()[:100]}")
                    break
    return findings


def effort_default_findings(root):
    grammar = re.search(r"pub const ReasoningEffort = enum \{([^}]*)\}", (root / "src/model_catalog.zig").read_text())
    if grammar is None:
        raise AssertionError("src/model_catalog.zig declares no ReasoningEffort")
    word = re.compile(r"""["'](?:""" + "|".join(re.findall(r"\w+", grammar[1])) + r""")(?: model default)?["']""")
    findings = []
    for path, lines in files(root, FIXTURES):
        for number, line in enumerate(lines, 1):
            if re.search(r"model[_ ]default", line) and word.search(line):
                findings.append(f"{path}:{number}: {line.strip()[:120]}")
    return findings


def tool_list_findings(root, tools):
    quoted = [re.compile(rf"""["']{tool}["']""") for tool in tools]
    findings = []
    for path, lines in files(root, TOOL_LIST_SCANNED, skip=(TOOL_OWNER, STATEMENT_TABLE)):
        for number, line in enumerate(lines, 1):
            if all(pattern.search(line) for pattern in quoted):
                findings.append(f"{path}:{number}: {line.strip()[:120]}")
    return findings


class FixtureLiteralsTest(unittest.TestCase):
    def test_no_fixture_restates_an_owned_number(self):
        findings = number_findings(ROOT, owned_numbers(ROOT))
        self.assertEqual(findings, [], "read the value from tests/integration/product_defaults.py instead:\n"
                         + "\n".join(findings))

    def test_no_fixture_restates_caller_error_prose(self):
        findings = prose_findings(ROOT, catalog_prose(ROOT))
        self.assertEqual(findings, [], "assert the line's [code] and the context the invocation supplies, "
                         "not src/caller_error.zig's sentences:\n" + "\n".join(findings))

    def test_no_test_lists_every_built_in_tool(self):
        findings = tool_list_findings(ROOT, product_defaults.BUILT_IN_TOOLS)
        self.assertEqual(findings, [], f"read the list from {TOOL_OWNER} (BuiltInTool, or tools.built_in in Zig) "
                         "instead:\n" + "\n".join(findings))

    def test_no_fixture_restates_a_default_effort(self):
        findings = effort_default_findings(ROOT)
        self.assertEqual(findings, [], "read product_defaults.start_effort(model) instead:\n" + "\n".join(findings))

    def test_each_rule_sees_its_forms(self):
        numbers = {244800: "trigger", 128000: "window"}
        runs = {tuple(words("That option is not supported")): "option_unknown"}
        lines = {
            "tests/integration/pinned.py": [
                '"compaction_trigger": {"state": "value", "value": "244800"},',
                "large = 'x' * 128000",
                'assert "--x: That option is not supported" in stderr',
                "assert b': That option is not supported by this command.' in out",
                "tools = ['bash', 'skill', 'web_search']",
                'assert compact.startswith("244,800 tokens")',
                '(("--model", "m"), "m", "low", "model_default"),',
                'assert row == "low model default"',
                "value = str(compaction_trigger('codex', model))",
                'assert "[option_unknown]" in stderr and "not supported" in stderr',
                "port = 1244800; size = 128000.5; name = 'a_128000'; grouped = '1,244,800'",
                'assert row == f"{start_effort(m)} model default"; assert source == "flag"',
            ],
            "src/store/pinned_tests.zig": ['&.{ "bash", "skill", "web_search" }', "&.{ bash, skill, web_search }"],
        }
        import tempfile
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for path, text in lines.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text("\n".join(text) + "\n")
            line_numbers = lambda findings: [(f.split(":")[0], int(f.split(":")[1])) for f in findings]
            self.assertEqual(line_numbers(number_findings(root, numbers)),
                             [("tests/integration/pinned.py", 1), ("tests/integration/pinned.py", 2),
                              ("tests/integration/pinned.py", 6)])
            self.assertEqual(line_numbers(prose_findings(root, runs)),
                             [("tests/integration/pinned.py", 3), ("tests/integration/pinned.py", 4)])
            (root / "src/model_catalog.zig").write_text("pub const ReasoningEffort = enum { none, low, high };\n")
            self.assertEqual(line_numbers(effort_default_findings(root)),
                             [("tests/integration/pinned.py", 7), ("tests/integration/pinned.py", 8)])
            self.assertEqual(line_numbers(tool_list_findings(root, ["bash", "skill", "web_search"])),
                             [("src/store/pinned_tests.zig", 1), ("tests/integration/pinned.py", 5)])

    def test_unbound_connection_has_no_shipped_facts(self):
        defaults = product_defaults.DEFAULTS
        self.assertEqual(product_defaults.catalog_for(None), {})
        self.assertEqual(product_defaults.context_window(defaults.recommended_model, catalog_provider=None),
                         defaults.unlisted_context_window)

    def test_fact_pickers_find_a_model_in_the_shipped_catalog(self):
        defaults = product_defaults.DEFAULTS
        catalog = product_defaults.catalog_for("openai")
        azure = product_defaults.catalog_for("azure")
        text_id = product_defaults.text_only_model(catalog_provider="azure")
        text_only = azure[text_id]
        self.assertTrue(text_only.chat and text_only.image is False and not text_only.efforts)
        self.assertGreaterEqual(product_defaults.context_window(text_id, catalog_provider="azure"), defaults.unlisted_context_window)
        for owner, rows in (("openai", catalog), ("azure", azure)):
            image = rows[product_defaults.chat_model(catalog_provider=owner, image=True, effortless=True)]
            self.assertTrue(image.chat and image.image is True and not image.efforts)
        split = product_defaults.trigger_differs_model("codex", "openai")
        self.assertIn(defaults.reasoning_effort, catalog[split].efforts)
        self.assertNotEqual(product_defaults.compaction_trigger("codex", split), product_defaults.compaction_trigger("openai", split))
        for listed, unlisted in ((("high", "xhigh"), ()), (("high", "none"), ()), (("high",), ("none",)), (("high",), ("max",))):
            efforts = set(catalog[product_defaults.chat_model(listed=listed, unlisted=unlisted)].efforts)
            self.assertTrue(set(listed) <= efforts and not set(unlisted) & efforts, (listed, unlisted, efforts))

    def test_readers_see_every_owner(self):
        defaults = product_defaults.DEFAULTS
        numbers = owned_numbers(ROOT)
        for owned in (*defaults.provider_compaction_triggers.values(), product_defaults.context_window(defaults.recommended_model)):
            self.assertIn(owned, numbers)
        self.assertTrue(catalog_prose(ROOT))
        self.assertTrue(product_defaults.BUILT_IN_TOOLS)

if __name__ == "__main__":
    unittest.main()
