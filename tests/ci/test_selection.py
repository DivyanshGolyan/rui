import ast
import functools
import json
import re
import os
from contextlib import ExitStack
from itertools import combinations
from pathlib import Path
import signal
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace
from textwrap import dedent
from unittest.mock import patch

import build_files
import fixture_reach
from dependency_replay import with_entry
from select_tests import (ACCEPTANCE_INPUTS, BOOTSTRAP_INPUTS, BROAD, BUILD_HUB, BUILD_MODULES, CACHE_POLICY,
                          CHECK_COVERS, CI_RUNNABLE, CONTENT_RULES, DEEP_MODULES, DEEP_MODULES_TEST,
                          DEPENDENCY_MANIFEST, DIAGNOSTIC_INTEGRATIONS, DIRECT, EXTRA_OWN_FILES, FIXTURES,
                          FIXTURE_COVERS, FIXTURE_ROW, FIXTURE_TABLE, FUNCTIONAL_CORES, GRAPH, HOST, INSTALLER_PATHS,
                          LINUX_ONLY, LIVE_RULES, MIXED_WORKLOAD_IMPORTS, MODULES, POLICY_SELF_CHECKS,
                          PR_UNIT_ROOTS, RENDERER_HARNESSES, ROOT, RULES, SCREEN_TARGETS, SETUP_PARTS,
                          STATEMENT_TABLE, STORE_MYSQL_TIMES, TEST_CODE, UNIT_ROOTS, UPGRADE_CHECK_PATHS,
                          UPGRADE_PATHS, Graph, Tables, attribute, changed_dependencies, ci_policy, covers,
                          dependency_entries, documentation, execution_batches, fixture_rows,
                          live_mysql_suites, matches, mysql_provisioning, select, setup_requirements, tooling,
                          tree_fixture_literals, tree_graph, unchanged_self_checks, unit_source, uses_live_mysql)
from strict_paths import strict
from platform_boundary import MAC_PATHS
from qualification import LONG_GATES, NATIVE, SHARDS_BESIDE_LONG_GATE, qualification, shards

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "integration"))
from host_process import dispose_all, wait_for


AVAILABLE = set(build_files.steps())


CODE_UNITS = frozenset({
    "astra_review", "caller_errors.TrustedPending", "comments", "conflict_alert", "deep_modules_allowance", "docs_only",
    "flake_sources.FlakeSourcesTest", "fresh_candidate", "historical_upgrade_artifact",
    "release_under_test", "screens_cleanup", "sparse_checkouts", "typescript_policy",
})
HOST_UNITS = frozenset({
    "case_deadline", "policy_suite", "prepush", "prepush_red", "store_shards.LauncherTest", "unit_reach",
    "stop_at_first_failure", "fixture_user", "control_fixture", "loop_cost",
})
VERIFY_UNITS = frozenset({
    "verify_rui", "verify_rui_build_here", "verify_rui_host_serve", "verify_rui_seed_fixture", "verify_rui_shots",
})
BUILD_UNITS = frozenset({
    "build_artifact", "carry_results", "ci_plan", "coverage", "pr_shape", "promote_native_partitions", "promotion",
    "quarantine.ListedTest", "quarantine.RunSelectedTest", "rsql_collector_fingerprint",
    "selection.AssertedTextSelectionTest", "selection.BinarySourceSelectionTest", "selection.RuleMatchTest",
    "admission", "agent_hooks", "unit_roots",
})
RELEASE_UNITS = frozenset({"release.PlanTest", "release_publication", "installer_boundary"})
POLICY_UNITS = {short: f"test_{short}" for short in (
    CODE_UNITS | HOST_UNITS | VERIFY_UNITS | BUILD_UNITS | RELEASE_UNITS | {
        "build_transport", "selection.FullCheckPartitionTest", "client_locality", "formal_models",
        "store_engine_boundary"})}
CI_CODE_UNITS = frozenset(POLICY_UNITS) - {"formal_models", "client_locality"}
FIXTURE_TREE_UNITS = frozenset({
    "caller_errors.TrustedPending", "deep_modules_allowance", "docs_only", "flake_sources.FlakeSourcesTest",
    "pr_shape", "selection.AssertedTextSelectionTest", "selection.BinarySourceSelectionTest", "admission",
    "agent_hooks", "release.PlanTest", "case_deadline", "prepush", "prepush_red", "unit_reach",
    "control_fixture", "stop_at_first_failure", "verify_rui",
})
ALWAYS_RUN_CLASSES = (
    "test_caller_errors.CallerErrors", "test_flake_sources.SleepOrderingTest", "test_quarantine.ListTest",
    "test_release.InstallerTemplateTest", "test_selection.RealTablesTest", "test_selection.SelectionTest", "test_store_shards.ExclusiveOwnerTest",
)
SOURCE_LINTS = (
    "test_content_owner", "test_host_settings_locality", "test_import_architecture", "test_key_reads",
    "test_platform_boundary", "test_provider_locality", "test_store_schema_version",
)
POLICY_PROBES = {
    **{short: "tests/ci/unnamed_probe.py" for short in CI_CODE_UNITS},
    **{short: "build/unit.zig" for short in BUILD_UNITS},
    **{short: "tests/integration/host_process.py" for short in HOST_UNITS},
    **{short: ".claude/skills/verify-rui/scripts/frames.json" for short in VERIFY_UNITS},
    **{short: "release/platforms.json" for short in RELEASE_UNITS},
    "build_transport": "src/build_transport.sh", "selection.FullCheckPartitionTest": "tests/integration/check.sh",
    "client_locality": "src/cli.zig", "formal_models": "tests/formal/mysql_ownership/MysqlOwnership.tla",
    "store_engine_boundary": "src/store/schema.zig",
}
REPO_PATH = re.compile(r"(?:src|release|docs|tests|research|clients|screen-emulator|\.github|\.claude)/\S+"
                       r"|build(?:\.zig\S*|/\S*)|install\.sh|openapi\.json|README\.md")


def short_names(units):
    by_unit = {unit: short for short, unit in POLICY_UNITS.items()}
    return [by_unit[unit] for unit in units]


def named_paths(patterns):
    tracked = subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.split()
    included = [pattern for pattern in patterns if not pattern.startswith("!")]
    named = {pattern for pattern in included if not any(char in pattern for char in "*?[")}
    named |= {path for path in tracked if matches(path, patterns)}
    return sorted(path for path in named if matches(path, patterns))


class AssertedTextSelectionTest(unittest.TestCase):
    def test_fixture_reader_collects_python_fstring_and_shell_literals(self):
        from select_tests import tree_fixture_literals

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "fixture.py").write_text(dedent('''
                import helper
                # "Comments are not asserted text"
                expected = "A plain Python literal"
                screen = f"Waiting for session: {session_id} has finished drawing"
                ignored = b"Bytes are not string literals"
            '''))
            (root / "fixture.sh").write_text(
                "printf '%s' \"A shell double-quoted literal\"\n"
                "test \"$output\" = 'A shell single-quoted literal'\n")
            (root / "helper.py").write_text('import nested\nmessage = "A helper waits for this message"\n')
            (root / "nested.py").write_text('message = "A nested helper checks this message"\n')
            fixtures = {"sample-integration": (("fixture.py", "fixture.sh", "absent.py"), (), ()),
                        "other-integration": (("fixture.py",), (), ())}
            graph = Graph.__new__(Graph)
            graph.python = {"fixture.py": {"helper.py"}, "helper.py": {"nested.py"}}
            graph.tables = Tables((), (), fixtures, {})
            with patch("select_tests.ROOT", root), patch("select_tests.tree_graph", return_value=graph):
                literals = tree_fixture_literals.__wrapped__()
            python = {"A plain Python literal", "Waiting for session:", "has finished drawing",
                      "A helper waits for this message", "A nested helper checks this message"}
            self.assertEqual(literals, {"other-integration": python,
                                       "sample-integration": python | {"A shell double-quoted literal",
                                                                        "A shell single-quoted literal"}})

    def test_fixture_reader_bounds_shared_text_by_production_file_count(self):
        from select_tests import tree_uncommon_texts

        text = "A fixture waits for this message"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src").mkdir()
            test_code = ["src/source_test.zig", "src/other_tests.zig",
                         "src/store/tests/session.zig", "src/store/sqlite_tests/retry.zig"]
            for name in test_code:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(json.dumps(text))
            for count in range(5):
                with self.subTest(production_files=count):
                    names = list(test_code)
                    for index in range(count):
                        name = f"src/owner{index}.zig"
                        (root / name).write_text(json.dumps(text) + "\n" + json.dumps(text))
                        names.append(name)
                    tracked = "\0".join(names).encode() + b"\0"
                    for index in range(3):
                        (root / f"src/silent{index}.zig").write_text("")
                        tracked += f"src/silent{index}.zig\0".encode()
                    with (patch("select_tests.ROOT", root),
                          patch("select_tests.subprocess.check_output", return_value=tracked)):
                        uncommon = tree_uncommon_texts.__wrapped__((text,))
                    self.assertEqual(uncommon, {text} if count < 3 else set())

    def test_test_code_covers_single_files_and_per_domain_folders(self):
        for path in ("src/area/tests.zig", "src/area/sqlite_tests.zig", "src/area/tests/case.zig",
                     "src/area/sqlite_tests/case.zig", "src/other/tests/nested/case.zig"):
            with self.subTest(path=path):
                self.assertTrue(matches(path, TEST_CODE))
        for path in ("src/area/Area.zig", "src/area/testsuite.zig"):
            with self.subTest(path=path):
                self.assertFalse(matches(path, TEST_CODE))

    def test_asserted_text_ownership_domain(self):
        from select_tests import script_literals

        linux = min(LINUX_ONLY & FIXTURES.keys())
        graph = SimpleNamespace(targets=lambda path: {"test-logic"}, host=set(),
                                live_conformance=set(), reached={"test-store": set()},
                                compiled=set(), live_mysql=set(), cores=set(),
                                tables=Tables(RULES, LIVE_RULES, FIXTURES, UNIT_ROOTS))
        text = "A fixture waits for this message"
        path = "src/render.zig"
        cases = [
            ("removed", path, repr(text), (text, "Replacement message"), True, True),
            ("still present elsewhere", path, repr(text), (text + text, text), True, True),
            ("added", path, repr(text), ("", text), True, True),
            ("unchanged occurrence, other lines changed", path, repr(text),
             (text + " old line", text + " new line"), True, True),
            ("absent both", path, repr(text), ("old line", "new line"), True, False),
            ("identifier", path, repr("long_identifier"), ("long_identifier", ""), True, False),
            ("no contents", path, repr(text), (text, ""), False, False),
            ("deleted file", path, repr(text), (text, None), True, True),
            ("added file", path, repr(text), (None, text), True, True),
            ("non-source", "tests/render.zig", repr(text), (text, ""), True, False),
            ("f-string constant", path, 'f"Waiting for session: {session_id}"',
             ("Waiting for session: ", ""), True, True),
        ]
        cases += [(f"length {length}", path, repr("  " + "x" * (length - 2) + " y  "),
                   ("x" * (length - 2) + " y", ""), True, length >= 12) for length in range(3, 14)]
        cases += [(f"test code {name}", name, repr(text), (text, ""), True, False)
                  for name in named_paths(TEST_CODE)]
        for label, changed, script, texts, supplied, expected in cases:
            with self.subTest(case=label):
                strings = script_literals(script, ".py")
                table = {"host-launch-integration": strings, linux: strings}
                contents = {changed: tuple(json.dumps(value) if value is not None else None for value in texts)} if supplied else {}
                baseline = select([changed], "review", AVAILABLE, graph, contents, fixture_literals={})
                result = select([changed], "review", AVAILABLE, graph, contents, fixture_literals=table)
                self.assertEqual(set(result["targets"]) - set(baseline["targets"]),
                                 {"host-launch-integration", linux} if expected else set())
                self.assertEqual(set(result["native_targets"]) - set(baseline["native_targets"]),
                                 {"host-launch-integration"} if expected else set())
                reason = "Asserted text: a fixture waits for text this file draws"
                self.assertEqual(set(result["reasons"]) - set(baseline["reasons"]),
                                 {reason} if expected else set())
                self.assertTrue(set(baseline["targets"]) <= set(result["targets"]))
                self.assertTrue(set(baseline["native_targets"]) <= set(result["native_targets"]))

    def test_source_strings_include_quotes_and_multiline_but_not_comments(self):
        from select_tests import source_strings

        source = '\n'.join([
            '// "Comment text is not drawn"',
            'const label = "A quoted screen message";',
            r'const escaped = "A quote: \" and a path: \\";',
            r'    \\First multiline screen line',
            r'    \\Second multiline screen line',
            'identifier_text_is_not_drawn',
        ])
        self.assertEqual(source_strings(source), '\n'.join([
            "A quoted screen message", r'A quote: \" and a path: \\',
            "First multiline screen line", "Second multiline screen line",
        ]))

    def test_only_changed_source_prose_gets_a_prevalence_scan(self):
        graph = SimpleNamespace(targets=lambda path: {"test-logic"}, host=set(),
                                live_conformance=set(), reached={"test-store": set()},
                                compiled=set(), live_mysql=set(), cores=set(),
                                tables=Tables(RULES, LIVE_RULES, FIXTURES, UNIT_ROOTS))
        text = "A fixture waits for this message"
        table = {"host-launch-integration": {text, "Other unrelated screen prose"}}
        with (patch("select_tests.tree_fixture_literals", return_value=table) as scripts,
              patch("select_tests.tree_uncommon_texts", return_value={text}) as prevalence):
            result = select(["src/render.zig"], "review", AVAILABLE, graph,
                            {"src/render.zig": (json.dumps(text), json.dumps(text))})
            self.assertIn("host-launch-integration", result["targets"])
            prevalence.assert_called_once_with((text,))
            scripts.assert_called_once_with()
            for path in ("tests/ci/policy.py", "src/render.zig", "src/render_test.zig"):
                scripts.reset_mock()
                prevalence.reset_mock()
                select([path], "review", AVAILABLE, graph)
                scripts.assert_not_called()
                prevalence.assert_not_called()
        with (patch("select_tests.tree_fixture_literals", return_value=table),
              patch("select_tests.tree_uncommon_texts", return_value=set())):
            result = select(["src/render.zig"], "review", AVAILABLE, graph,
                            {"src/render.zig": (json.dumps(text), json.dumps(text))})
            self.assertNotIn("host-launch-integration", result["targets"])

    def test_main_reads_changed_source_text(self):
        from contextlib import redirect_stdout
        from io import StringIO
        from select_tests import main

        path = "src/render.zig"
        with (patch.object(sys, "argv", ["select_tests.py", "--base", "base", "--head", "head"]),
              patch("select_tests.build_files.steps", return_value=AVAILABLE),
              patch("select_tests.changed_paths", return_value=([path], "base-commit")),
              patch("select_tests.subprocess.check_output", return_value="head-commit\n"),
              patch("select_tests.revision_text", side_effect=["Old fixture message", "New fixture message"]) as read,
              patch("select_tests.select", return_value={}) as selected,
              redirect_stdout(StringIO())):
            main()
        self.assertEqual(read.call_args_list,
                         [unittest.mock.call("base-commit", path), unittest.mock.call("head-commit", path)])
        self.assertEqual(selected.call_args.kwargs["contents"],
                         {path: ("Old fixture message", "New fixture message")})

class BinarySourceSelectionTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.git("init", "-q")
        self.git("config", "user.email", "selector@example.invalid")
        self.git("config", "user.name", "Selector regression")
        self.write("src/logic_tests.zig", b"const cores = .{\n};\n")
        script = next(script for scripts, _, _ in FIXTURES.values() for script in scripts if script.endswith(".py"))
        self.write(script, b'expected = "A fixture waits for this message"\n')

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.root), *args])

    def write(self, name, data):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "Selector fixture")
        return self.git("rev-parse", "HEAD").decode().strip()

    def plan(self, base):
        module = str(Path(__file__).resolve().parent)
        command = ("import sys; from pathlib import Path; "
                   f"sys.path.insert(0, {module!r}); import select_tests; "
                   "select_tests.ROOT = Path.cwd(); select_tests.main()")
        result = subprocess.run([sys.executable, "-c", command, "--base", base],
                                cwd=self.root, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)

    def test_revision_text_preserves_octets_newlines_and_absence(self):
        from select_tests import revision_text

        raw = bytes(range(256)) + b"\r\nCRLF\rCR\nLF"
        name = "src/fixtures/all octets.bin"
        self.write(name, raw)
        head = self.commit()
        previous = Path.cwd()
        try:
            os.chdir(self.root)
            text = revision_text(head, name)
            absent = revision_text(head, "src/absent.bin")
        finally:
            os.chdir(previous)
        self.assertIsInstance(text, str)
        self.assertEqual(text.encode("utf-8", "surrogateescape"),
                         raw.replace(b"\r\n", b"\n").replace(b"\r", b"\n"))
        self.assertIsNone(absent)

    def test_binary_add_edit_delete_preserve_graph_and_fallback_selection(self):
        name = "src/fixtures/all octets.bin"
        prose = b'"A fixture waits for this message"\n'
        for graph in (True, False):
            for operation in ("add", "edit", "delete"):
                for octets in (b"ASCII control", bytes(range(256))):
                    with self.subTest(graph=graph, operation=operation, binary=len(octets) == 256):
                        self.write("src/logic_tests.zig", b"const cores = .{\n};\n" +
                                   (b'const image = @embedFile("fixtures/all octets.bin");\n' if graph else b""))
                        (self.root / name).unlink(missing_ok=True)
                        if operation != "add":
                            self.write(name, prose + octets)
                        base = self.commit()
                        if operation == "delete":
                            (self.root / name).unlink()
                        else:
                            self.write(name, (prose if operation == "add" else b"edited") + octets)
                        self.commit()
                        result = self.plan(base)
                        target = "test-logic" if graph else "check"
                        for field in ("targets", "native_targets"):
                            self.assertIn(target, result[field])
                        self.assertIn("Asserted text: a fixture waits for text this file draws", result["reasons"])
                        self.assertIn("Import graph: the unit roots and fixtures that reach the changed file"
                                      if graph else "Source no import or rule reaches: full fallback", result["reasons"])

    def test_unchanged_binary_prose_counts_toward_prevalence(self):
        prose = b'"A fixture waits for this message"\n'
        self.write("src/render.zig", prose)
        self.write("src/fixtures/unchanged.bin", prose + bytes(range(256)))
        base = self.commit()
        self.write("src/render.zig", prose + b"// edited\n")
        self.commit()
        self.assertIn("Asserted text: a fixture waits for text this file draws", self.plan(base)["reasons"])
        self.write("src/other.zig", prose)
        base = self.commit()
        self.write("src/render.zig", prose + b"// edited again\n")
        self.commit()
        self.assertNotIn("Asserted text: a fixture waits for text this file draws", self.plan(base)["reasons"])


class WorkflowEntrypointsTest(unittest.TestCase):
    def test_no_workflow_uses_a_native_schedule(self):
        workflows = sorted(Path(".github/workflows").glob("*.y*ml"))
        self.assertTrue(workflows)
        for path in workflows:
            with self.subTest(workflow=path.name):
                text = path.read_text()
                self.assertNotRegex(text, r"(?m)^\s*schedule\s*:")
                self.assertNotRegex(text, r"github\.event_name\s*==\s*[\"']schedule[\"']")

    def test_no_workflow_triggers_on_pull_request_target(self):
        # GitHub: the default Actions policy refuses pull_request_target on public repositories,
        # so such a run ends in startup_failure with no jobs and no log.
        for path in sorted(Path(".github/workflows").glob("*.y*ml")):
            with self.subTest(workflow=path.name):
                self.assertNotIn("pull_request_target", path.read_text())

    def test_removed_scheduled_wrappers_have_no_live_references(self):
        removed = ("daily-macos.yml", "cold-acceptance.yml",
                   "Daily changed-main macOS", "Scheduled cold acceptance")
        paths = [*Path(".github").rglob("*.y*ml"),
                 *Path("docs/contracts").glob("*.md"),
                 *Path("docs/verification").glob("*.md"),
                 Path("tests/ci/platform_boundary.py")]
        for name in removed[:2]:
            self.assertFalse(Path(".github/workflows", name).exists(), name)
        for path in paths:
            with self.subTest(path=str(path)):
                for name in removed:
                    self.assertNotIn(name, path.read_text())


class RuleMatchTest(unittest.TestCase):
    def test_a_lone_change_to_any_path_a_rule_names_selects_that_rule(self):
        failures = []
        for patterns, checks, native, reason in RULES:
            for path in named_paths(patterns):
                if checks and not select([path], "development", AVAILABLE)["targets"]:
                    failures.append((path, reason, "selected nothing in development"))
                review = select([path], "review", AVAILABLE)
                for family, wanted in (("targets", checks), ("native_targets", native)):
                    missing = {target for target in wanted if not covers(target, set(review[family]))}
                    if missing:
                        failures.append((path, reason, family, sorted(missing)))
        self.assertEqual(failures, [])

    def test_every_path_a_live_rule_names_selects_a_target_that_starts_its_server(self):
        for patterns, *_, served_by in LIVE_RULES:
            for path in named_paths(patterns):
                for phase in ("development", "review"):
                    with self.subTest(path=path, phase=phase):
                        self.assertTrue(served_by & set(select([path], phase, AVAILABLE)["targets"]))


class BuildModuleTest(unittest.TestCase):

    def test_every_build_module_is_mapped(self):
        modules = {path.relative_to(build_files.ROOT).as_posix()
                   for path in [*build_files.files(), *build_files.ROOT.glob(SETUP_PARTS),
                                *build_files.ROOT.glob(".github/actions/setup/*/*.cjs")]}
        self.assertEqual(modules - {"build.zig"}, BUILD_MODULES.keys())

    def test_a_hub_module_edit_selects_what_a_build_zig_edit_does(self):
        hub = select([BUILD_HUB], "review", AVAILABLE)
        for module, targets in BUILD_MODULES.items():
            if targets == BUILD_HUB:
                with self.subTest(module=module):
                    self.assertEqual(select([module], "review", AVAILABLE), hub)

    def test_checks_read_every_build_file(self):
        read = re.compile(r"""build\.zig["']\)\.read_text\(""")
        readers = [path.name for path in Path(__file__).parent.glob("*.py") if read.search(path.read_text())]
        self.assertEqual(readers, [], "read the build with build_files.steps() or build_files.source()")

    def test_a_module_edit_selects_the_targets_it_defines(self):
        selectable = ({target for _, checks, native, _ in RULES for target in (*checks, *native)}
                      | UNIT_ROOTS.keys() | FIXTURES.keys() | CHECK_COVERS | {"check", "check-full", "test-full"})
        defined = build_files.steps()
        for module, targets in BUILD_MODULES.items():
            with self.subTest(module=module):
                result = select([module], "review", AVAILABLE)
                selected = set(result["targets"])
                self.assertEqual(result["typecheck_macos"], module.endswith(".zig"))
                owned = {step for step, owner in defined.items() if owner == module}
                self.assertEqual(bool(selected), bool(owned & selectable) or bool(targets), module)
                self.assertLessEqual(set(targets) if targets != BUILD_HUB else set(), AVAILABLE)
                required = owned & selectable
                if targets != BUILD_HUB:
                    required |= set(targets)
                self.assertTrue(all(covers(target, selected) for target in required), (module, required, selected))


class DeepModulesSelectionTest(unittest.TestCase):
    def test_every_production_source_selects_deep_modules_on_the_pr_tier_and_in_promotion(self):
        from ci_plan import plan
        from docs_only import ChangeKind
        from select_tests import covers
        sources = sorted(path.relative_to(ROOT).as_posix() for path in (ROOT / "src").rglob("*.zig"))
        self.assertGreater(len(sources), 100)
        for path in sources:
            with self.subTest(path=path):
                result = select([path], "review", AVAILABLE)
                self.assertIn("deep-modules", result["fast_targets"])
                self.assertTrue(covers("deep-modules", set(result["targets"])))
                ready = plan(result, event_name="pull_request", draft=False, promotion=False,
                             change_kind=ChangeKind.NORMAL).outputs
                self.assertIn("deep-modules", ready["targets"])
                promoted = plan(result, event_name="workflow_dispatch", draft=False, promotion=True,
                                change_kind=ChangeKind.NORMAL).outputs
                self.assertIn("deep-modules", promoted["targets"])

    def test_each_step_runs_for_exactly_the_paths_its_table_names(self):
        linted = {path for path in named_paths(DEEP_MODULES) if not documentation(path)}
        tested = named_paths(DEEP_MODULES_TEST)
        for path in {*named_paths(DEEP_MODULES), *tested, "README.md"}:
            with self.subTest(path=path):
                expected = {step for step, named in (("deep-modules", path in linted),
                                                     ("deep-modules-test", path in tested)) if named}
                fast = set(select([path], "review", AVAILABLE)["fast_targets"])
                self.assertEqual(fast & {"deep-modules", "deep-modules-test"}, expected)


class RealTablesTest(unittest.TestCase):
    POLICY = (
        ((BUILD_HUB,), "targets", {"check-full", "admission-debug-integration", "test-full", "login-signal-integration",
                                  "current-facts-integration", "server-delivery-integration"}),
        ((BUILD_HUB,), "native_targets", {"check-full", "admission-debug-integration", "test-full",
                                          "current-facts-integration", "server-delivery-integration"}),
        ((".github/actions/setup/action.yml",), "targets", {"check-full"}),
        (("src/client.zig", "src/ResponseTiming.zig"), "targets", {"test-full"}),
        (("src/client.zig", "src/ResponseTiming.zig"), "native_targets", {"test-full"}),
        (("src/upgrade_new.zig", "src/UpgradeNew.zig"), "native_targets", {"upgrade-integration"}),
        (("tests/integration/host_process.py",), "fast_targets", {"host-process-test"}),
    )

    def test_deliberate_choices_about_named_paths(self):
        for paths, family, expected in self.POLICY:
            for path in paths:
                with self.subTest(path=path, family=family):
                    selected = set(select([path], "review", AVAILABLE)[family])
                    self.assertLessEqual(expected, selected)
                    if "test-full" in expected:
                        self.assertTrue(covers("test-native", selected), "test-full alone runs only the deadline witness")
        self.assertEqual(select(["tests/integration/previous_release_upgrade.py"], "review", AVAILABLE)["targets"], [])
        self.assertIn("check-full", NATIVE)

    def test_each_fixture_input_alone_selects_its_target(self):
        compiled = tree_graph().every
        for target, (scripts, executables, owners) in FIXTURES.items():
            for path in (*scripts, *executables, *(path for path in named_paths(owners) if path in compiled)):
                with self.subTest(target=target, path=path):
                    result = select([path], "review", AVAILABLE)
                    self.assertTrue(covers(target, set(result["targets"])), (path, target, result["targets"]))
                    if target not in LINUX_ONLY:
                        self.assertTrue(covers(target, set(result["native_targets"])), result["native_targets"])
                    if path in scripts:
                        self.assertTrue(covers(target, set(result["fast_targets"])), result["fast_targets"])

    def test_each_unit_root_source_selects_every_gate_the_build_runs_it_in(self):
        for row in build_files.unit_root_rows(include_probes=True):
            if row.get("filtered_only"):
                continue
            selected = set(select([row["source"]], "review", AVAILABLE)["targets"])
            for gate, part in row["owners"]:
                if part == "all" and gate in PR_UNIT_ROOTS | {"mysql-wire-integration"}:
                    with self.subTest(gate=gate, path=row["source"]):
                        self.assertIn(gate, tree_graph().targets(row["source"]))
                        self.assertTrue(covers(gate, selected))

    def test_installer_and_upgrade_inputs_run_only_their_own_fixtures_in_development(self):
        inputs = {"installer-integration": set(named_paths(INSTALLER_PATHS)), "upgrade-integration": set(named_paths(UPGRADE_PATHS))}
        for path in sorted(set().union(*inputs.values())):
            with self.subTest(path=path):
                self.assertEqual(set(select([path], "development", AVAILABLE)["targets"]) & inputs.keys(),
                                 {target for target, paths in inputs.items() if path in paths})

    def test_every_fixture_table_row_is_read_as_a_row(self):
        table = (ROOT / FIXTURE_TABLE).read_text()
        self.assertEqual(fixture_rows(FIXTURE_ROW.sub("", table), table), set(BUILD_MODULES[FIXTURE_TABLE]))

    def test_every_live_mysql_fixture_gets_a_server(self):
        graph = tree_graph()
        self.assertTrue(graph.live_mysql)
        for suite in graph.live_mysql:
            with self.subTest(suite=suite):
                self.assertTrue(shards([suite], mysql_suites=graph.live_mysql)["include"][0]["live_mysql"])


class SelectionTest(unittest.TestCase):
    def graph(self, files, fixtures=None, rules=(), live_rules=(), unit_roots=None):
        tree = {"src/logic_tests.zig": "const cores = .{\n};\n", **files}
        tables = Tables((*rules, *(rule[:4] for rule in live_rules)), tuple(live_rules), fixtures or {},
                        {**dict.fromkeys(PR_UNIT_ROOTS, ()), **(unit_roots or {})})
        return Graph(tree, tree.__getitem__, tables)

    def select(self, graph, *paths, phase="review", linux_only=frozenset(), **options):
        options.setdefault("fixture_literals", {})
        result = select(list(paths), phase, AVAILABLE | graph.tables.fixtures.keys(), graph, **options)
        self.assertEqual(result["phase"], phase)
        self.assertEqual(result["native_required"], bool(result["native_targets"]))
        self.assertLessEqual(set(result["server_targets"]), set(result["targets"]))
        if phase == "development":
            self.assertEqual("test-logic" in result["targets"], bool(result["targets"]), "development always runs the logic tests")
            for review_only in ("native_targets", "mac_required", "upgrade_required", "cache_execution_checks"):
                self.assertFalse(result[review_only], review_only)
            review = select(list(paths), "review", AVAILABLE | graph.tables.fixtures.keys(), graph, **options)
            self.assertLessEqual(set(review["targets"]) & graph.tables.unit_roots.keys(), set(result["targets"]))
        if len(paths) > 1:
            backwards = select(list(reversed(paths)), phase, AVAILABLE | graph.tables.fixtures.keys(), graph, **options)
            self.assertEqual(backwards, result, "the order of the changed files decided something")
        rules_agree = all(set(native) == set(checks) - LINUX_ONLY for _, checks, native, _ in graph.tables.rules)
        if phase == "review" and rules_agree:
            self.assertEqual(set(result["native_targets"]), set(result["targets"]) - LINUX_ONLY - linux_only)
        if phase == "review" and not result["whole_suite_gates"]:
            roots = {*result["targets"], *(("test-native",) if "test" in result["targets"] else ())}
            self.assertEqual(PR_UNIT_ROOTS & set(result["fast_targets"]) - {"test-store"},
                             PR_UNIT_ROOTS & roots - {"test-store"})
        if options.get("contents"):
            unread = select(list(paths), phase, AVAILABLE | graph.tables.fixtures.keys(), graph, fixture_literals={})
            decided_by_path = ("mac_required", "typecheck_macos", "upgrade_required", "unit_compile_required",
                               "linux_memory_checks", "manual_checks", "policy_skips", "loadgen", "retry")
            for field in decided_by_path:
                self.assertGreaterEqual(result[field], unread[field], f"{field}: reading {paths} turned it off")
        return result

    def test_a_script_selects_the_fixtures_that_import_or_read_it(self):
        fixtures = {"one-integration": (("tests/integration/one.py",), (), ()),
                    "two-integration": (("tests/integration/two.py",), (), ())}
        graph = self.graph({
            "tests/integration/one.py": 'import os, helper\nfrom other import thing\n# src/commented.txt\n'
                                        'read("src/named.txt")\npath = root / "src" / "joined.txt"\n',
            "tests/integration/two.py": "import other\n",
            "tests/integration/helper.py": "from nested import value\n",
            "tests/integration/nested.py": "",
            "tests/integration/other.py": "",
            "src/commented.txt": "", "src/named.txt": "", "src/joined.txt": "",
        }, fixtures)
        for path in ("tests/integration/helper.py", "tests/integration/nested.py", "src/named.txt", "src/joined.txt"):
            with self.subTest(path=path):
                result = self.select(graph, path)
                for family in ("targets", "native_targets"):
                    self.assertIn("one-integration", result[family])
                    self.assertNotIn("two-integration", result[family])
        self.assertEqual(self.select(graph, "tests/integration/nested.py")["fast_targets"], ["one-integration"])
        shared = self.select(graph, "tests/integration/other.py")
        for family in ("targets", "native_targets", "fast_targets"):
            self.assertLessEqual(fixtures.keys(), set(shared[family]), family)
        self.assertIn("check", self.select(graph, "src/commented.txt")["targets"])

    def test_unit_roots_follow_imports_test_imports_and_embedded_files(self):
        module, source = next(iter(MODULES.items()))
        graph = self.graph({
            "src/native.zig": f'const a = @import("a.zig");\nconst std = @import("std");\nconst m = @import("{module}");',
            "src/a.zig": 'const text = @embedFile("prose.txt");\ntest { _ = @import("only_tested.zig"); }',
            "src/only_tested.zig": "", "src/prose.txt": "",
            "src/store/entry.zig": 'const s = @import("shared.zig");', "src/store/shared.zig": "",
        }, unit_roots={"test-native": ("src/native.zig",), "test-store": ("src/store/entry.zig",)})
        for path in ("src/a.zig", "src/only_tested.zig", "src/prose.txt", source):
            with self.subTest(path=path):
                result = self.select(graph, path)
                for family in ("targets", "native_targets"):
                    self.assertIn("test-native", result[family])
                    self.assertNotIn("test-store", result[family])
        result = self.select(graph, "src/store/shared.zig")
        for family in ("targets", "native_targets"):
            self.assertIn("test-store", result[family])
        result = self.select(graph, "src/a.zig")
        self.assertIn("deep-modules", result["targets"])
        self.assertNotIn("deep-modules", result["native_targets"])
        self.assertIn("Import graph: the unit roots and fixtures that reach the changed file", result["reasons"])

    def test_every_mix_of_suites_that_reach_a_file_all_run(self):
        roots = {"test-logic": "src/logic.zig", "test-native": "src/native.zig"}
        fixtures = {name: ((f"tests/integration/{name}.py",), (), ()) for name in ("one", "two")}
        importers = {**roots, **{name: scripts[0] for name, (scripts, _, _) in fixtures.items()}}
        for size in range(1, len(importers) + 1):
            for reaching in combinations(importers, size):
                sources = {path: "" if suite not in reaching else 'const s = @import("shared.zig");' if suite in roots
                           else 'read("src/shared.zig")\n' for suite, path in importers.items()}
                graph = self.graph({**sources, "src/shared.zig": ""}, fixtures,
                                   unit_roots={suite: (path,) for suite, path in roots.items()})
                result = self.select(graph, "src/shared.zig")
                for family, expected in (("targets", set(reaching)), ("native_targets", set(reaching)),
                                         ("fast_targets", roots.keys() & set(reaching))):
                    with self.subTest(reaching=reaching, family=family):
                        self.assertEqual(importers.keys() & set(result[family]), expected)

    def test_only_a_store_path_keeps_the_store_root_on_a_pr(self):
        graph = self.graph({"src/store/owned.zig": "", "src/outside.zig": ""},
                           unit_roots={"test-store": ("src/store/owned.zig", "src/outside.zig")})
        for path, fast in (("src/store/owned.zig", True), ("src/outside.zig", False)):
            with self.subTest(path=path):
                result = self.select(graph, path)
                self.assertIn("test-store", result["targets"])
                self.assertEqual("test-store" in result["fast_targets"], fast)

    def test_a_fixture_is_driven_by_what_its_owner_reaches_and_by_the_owners_callers(self):
        files = {
            "src/cli.zig": 'const o = @import("owner.zig");\nconst s = @import("screen.zig");',
            "src/server.zig": 'const r = @import("relay.zig");',
            "src/relay.zig": 'const o = @import("owner.zig");',
            "src/owner.zig": 'const l = @import("leaf.zig");\nconst c = @import("core.zig");\n'
                             'const h = @import("host_only.zig");\ntest { _ = @import("owner_test.zig"); }',
            "src/screen.zig": "", "src/leaf.zig": "", "src/core.zig": "", "src/owner_test.zig": "",
            "src/host_only.zig": "",
            "src/actor.zig": 'const u = @import("used_by_actor.zig");', "src/used_by_actor.zig": "",
            "src/logic_tests.zig": 'const cores = .{\n    .{ "core.zig", @import("core.zig") },\n};\n',
        }
        files["src/cli.zig"] += '\nconst h = @import("owner_view.zig");'
        files["src/owner_view.zig"] = ""
        files["src/owner.zig"] += '\nconst f = @import("owner_testing.zig");'
        files["src/owner_testing.zig"] = ""
        fixtures = {"one-integration": ((), ("src/actor.zig",), ("src/owner.zig",))}
        graph = self.graph(files, fixtures, unit_roots={"test-logic": ("src/logic_tests.zig", "src/core.zig"),
                                                        "test-native": tuple(files)})
        for path, driven in (("src/owner.zig", True), ("src/leaf.zig", True), ("src/cli.zig", True),
                             ("src/actor.zig", True), ("src/used_by_actor.zig", True), ("src/core.zig", False),
                             ("src/screen.zig", False), ("src/owner_view.zig", False), ("src/relay.zig", False),
                             ("src/owner_test.zig", False),
                             ("src/owner_testing.zig", False)):
            with self.subTest(path=path):
                self.assertEqual("one-integration" in self.select(graph, path)["targets"], driven)
        owned = self.graph(files, {"one-integration": ((), (), ("src/core.zig",))})
        self.assertIn("one-integration", self.select(owned, "src/core.zig")["targets"])

    def test_a_target_that_is_a_unit_gate_and_a_fixture_keeps_both_reaches(self):
        gate = "mysql-wire-integration"
        graph = self.graph({"src/wire.zig": "", "tests/integration/one.py": ""},
                           {gate: (("tests/integration/one.py",), (), ())}, unit_roots={gate: ("src/wire.zig",)})
        for path in ("src/wire.zig", "tests/integration/one.py"):
            with self.subTest(path=path):
                self.assertIn(gate, self.select(graph, path)["targets"])

    def test_a_linux_only_fixture_has_no_native_run(self):
        linux = min(LINUX_ONLY & FIXTURES.keys())
        graph = self.graph({"tests/integration/one.py": ""}, {linux: (("tests/integration/one.py",), (), ())})
        result = self.select(graph, "tests/integration/one.py")
        self.assertEqual(result["targets"], [linux])
        self.assertEqual(result["native_targets"], [])
        self.assertFalse(result["native_required"])

    def test_a_rule_adds_its_targets_to_what_it_names(self):
        reason = "A made-up rule"
        graph = self.graph({}, {"one-integration": ((), (), ())},
                           rules=((("made/*", "!made/skipped*"), ("one-integration",), (), reason),))
        result = self.select(graph, "made/input")
        self.assertEqual((result["targets"], result["native_targets"], result["reasons"]),
                         (["one-integration"], [], [reason]))
        self.assertEqual(self.select(graph, "made/skipped")["targets"], ["check"])

    def test_a_live_rule_starts_its_server_in_every_phase(self):
        reason = "A made-up server"
        served = frozenset({"one-integration"})
        fixtures = {"one-integration": ((), (), ())}
        rule = (("made/*",), ("one-integration",), (), reason, served)
        graph = self.graph({}, fixtures, live_rules=(rule,))
        for phase in ("development", "review"):
            with self.subTest(phase=phase):
                result = self.select(graph, "made/input", phase=phase)
                self.assertIn("one-integration", result["targets"])
                self.assertEqual(result["server_targets"], ["one-integration"])
                self.assertEqual(result["live_needs"], [["one-integration", reason]])
        unserved = self.graph({}, fixtures, live_rules=((*rule[:4], frozenset({"absent"})),))
        with self.assertRaisesRegex(ValueError, reason):
            self.select(unserved, "made/input")

    def test_an_unknown_path_fails_closed(self):
        for path in ("src/unnamed_probe.zig", "tests/integration/unnamed_probe.py", "unnamed/probe.bin"):
            with self.subTest(path=path):
                result = self.select(self.graph({}), path)
                self.assertEqual((result["targets"], result["native_targets"]), (["check"], ["check"]))
                self.assertEqual(set(result["fast_targets"]) - {"deep-modules"}, PR_UNIT_ROOTS)
                self.assertTrue(result["native_required"])

    def test_documentation_tooling_and_ci_policy_select_no_target(self):
        graph = self.graph({"src/logic_tests.zig": 'const cores = .{\n};\nconst t = @embedFile("embedded.md");',
                            "src/embedded.md": ""}, unit_roots={"test-logic": ("src/logic_tests.zig",)})
        for path in ("UNNAMED.md", "docs/unnamed/probe", "research/unnamed/probe", "src/embedded.md",
                     ".agents/unnamed_probe", "tests/ci/unnamed_probe.py", ".github/workflows/unnamed_probe.yml",
                     "tests/formal/unnamed_probe.tla", *DIAGNOSTIC_INTEGRATIONS):
            for phase in ("development", "review"):
                with self.subTest(path=path, phase=phase):
                    result = self.select(graph, path, phase=phase)
                    self.assertEqual((result["targets"], result["native_targets"]), ([], []))

    def test_development_runs_the_reached_unit_roots_and_leaves_fixtures_and_native_runs_out(self):
        script = "tests/integration/one.py"
        graph = self.graph({"src/owner.zig": "", "src/cli.zig": "", script: ""},
                           {"one-integration": ((script,), ("src/owner.zig",), ())},
                           unit_roots={"test-native": ("src/owner.zig",)})
        result = self.select(graph, "src/owner.zig", phase="development")
        self.assertEqual(result["targets"], ["test-logic", "test-native"])
        self.assertEqual(result["native_targets"], [])
        self.assertFalse(result["mac_required"] or result["upgrade_required"])
        self.assertEqual(self.select(graph, script, phase="development")["targets"], ["test-logic"])
        for fixture, patterns in (("upgrade-integration", UPGRADE_PATHS), ("installer-integration", INSTALLER_PATHS)):
            path = next(path for path in named_paths(patterns) if path.startswith("src/") and path.endswith(".zig"))
            graph = self.graph({path: ""}, unit_roots={"test-native": (path,)})
            self.assertLessEqual({"test-native", fixture}, set(self.select(graph, path, phase="development")["targets"]))

    def test_a_broad_gate_replaces_only_the_checks_it_covers(self):
        fixtures = {name: ((f"tests/integration/{name}.py",), (), ()) for name in ("one", "two", "outside")}
        graph = self.graph({**{f"tests/integration/{name}.py": "" for name in fixtures},
                            "src/logic.zig": ""}, fixtures,
                           rules=((("made/full",), ("check-full",), ("check-full",), "A made-up gate"),),
                           unit_roots={"test-logic": ("src/logic.zig",)})
        scripts = [f"tests/integration/{name}.py" for name in fixtures]
        with patch("select_tests.CHECK_COVERS", {"one", "unselected"}):
            result = self.select(graph, "made/full", "src/logic.zig", *scripts)
        self.assertEqual(result["targets"], ["check-full", "deep-modules", "outside", "test-logic", "two"])
        self.assertEqual(self.select(graph, "made/full", "unnamed/probe")["targets"], ["check-full"])
        self.assertTrue(covers("check", {"check-full"}))
        with patch("select_tests.FIXTURE_COVERS", {"one": {"two"}}):
            result = self.select(graph, *scripts)
        for family in ("targets", "native_targets", "fast_targets"):
            self.assertEqual(result[family], ["one", "outside"])

    def test_only_a_gate_that_runs_a_unit_root_stands_in_for_it(self):
        ran = {"test": {"test-native", "test-store"}, "check": {"test", "test-native", "test-store", "test-http"},
               "check-full": {"test", "test-native", "test-store", "test-http", "check"}}
        gates = {"test", "test-full", "test-logic", "test-native", "test-store", "test-http", "check", "check-full"}
        for gate in gates:
            with self.subTest(gate=gate):
                self.assertEqual({target for target in gates if covers(target, {gate})}, {gate} | ran.get(gate, set()))

    def test_a_broad_gate_keeps_the_logic_root_and_every_fixture_it_does_not_cover(self):
        nested = set().union(*FIXTURE_COVERS.values())
        separate = {"test-logic", *(FIXTURES.keys() - CHECK_COVERS - nested)}
        self.assertGreater(len(separate - LINUX_ONLY), 1)
        for gate in ("check", "check-full"):
            with self.subTest(gate=gate):
                checks = (gate, "test-logic", *FIXTURES)
                graph = self.graph({}, rules=((("made/gate",), checks, tuple({*checks} - LINUX_ONLY), "A made-up gate"),))
                self.assertEqual(set(self.select(graph, "made/gate")["targets"]), {gate} | separate)

    def test_the_native_and_store_roots_together_are_one_gate_that_starts_the_store_server(self):
        rule = (("src/store/live.zig",), ("test-store",), (), "A made-up server", frozenset({"test", "test-store"}))
        graph = self.graph({"src/owned.zig": "", "src/store/live.zig": ""}, live_rules=(rule,),
                           unit_roots={"test-native": ("src/owned.zig",), "test-store": ("src/store/live.zig",)})
        for phase, others in (("development", {"test-logic"}), ("review", {"deep-modules"})):
            with self.subTest(phase=phase):
                self.assertEqual(set(self.select(graph, "src/store/live.zig", phase=phase)["targets"]), {"test-store"} | others)
                result = self.select(graph, "src/owned.zig", "src/store/live.zig", phase=phase)
                self.assertEqual(set(result["targets"]), {"test"} | others)
                self.assertEqual(result["server_targets"], ["test"])
        both = self.graph({"src/owned.zig": ""}, unit_roots=dict.fromkeys(("test-native", "test-store"), ("src/owned.zig",)))
        self.assertEqual(self.select(both, "src/owned.zig")["server_targets"], [])
        self.assertEqual(self.select(graph, "src/store/live.zig")["server_targets"], ["test-store"])

    def test_a_full_gate_also_runs_its_live_mysql_fixtures(self):
        graph = self.graph({"tests/integration/one.py": "import live_engines\nenv.get(live_engines.MYSQL_SOCKET)\n"},
                           {"one": (("tests/integration/one.py",), (), ())},
                           rules=((("made/full",), ("check-full",), (), "A made-up gate"),))
        with patch("select_tests.CHECK_COVERS", {"one", "unselected"}):
            result = self.select(graph, "made/full")
        self.assertEqual(result["targets"], ["check-full", "one"])
        self.assertEqual(result["mysql_suites"], ["one"])
        self.assertIn("Live MySQL fixtures also run in a MySQL-enabled Linux job", result["reasons"])

    def test_a_selected_target_the_build_lacks_is_an_error(self):
        graph = self.graph({}, rules=((("made/*",), ("absent-integration",), (), "A made-up rule"),))
        with self.assertRaisesRegex(ValueError, "absent"):
            self.select(graph, "made/input")

    def test_each_tracked_file_asks_for_exactly_the_special_handling_its_path_lists(self):
        graph, tracked = self.graph({}), named_paths(("*",))
        listed = {"upgrade_required": set(named_paths(UPGRADE_CHECK_PATHS)), "mac_required": set(named_paths(MAC_PATHS)),
                  "strict": set(strict(tracked))}
        for path in tracked:
            result = select([path], "review", AVAILABLE, graph, contents={path: ("", "")}, fixture_literals={})
            result["strict"] = not result["retry"]
            counts_as = {path} | ({BUILD_HUB} if BUILD_MODULES.get(path) == BUILD_HUB else set())
            self.assertEqual({job for job in listed if result[job]}, {job for job in listed if counts_as & listed[job]}, path)
        for path in {min(set(tracked) & paths) for paths in listed.values()}:
            self.select(graph, path, phase="development")

    def test_a_special_path_decides_for_the_whole_change(self):
        graph, ordinary = self.graph({}), "src/unnamed_probe.zig"
        for path, retry, mac in (("src/store/unnamed_probe.zig", False, False), ("src/server_probe.zig", False, False),
                                 ("src/unnamed_probe.c", True, True), ("release/unnamed_probe.sh", True, True),
                                 ("tests/integration/unnamed_probe.py", True, False)):
            for paths in ((path,), (ordinary, path)):
                with self.subTest(paths=paths):
                    result = self.select(graph, *paths)
                    self.assertEqual((result["retry"], result["mac_required"]), (retry, mac))
        self.assertTrue(self.select(graph, ordinary)["retry"])

    def test_an_ordinary_file_asks_for_no_special_job(self):
        graph = self.graph({})
        for path in ("src/unnamed_probe.zig", "tests/integration/unnamed_probe.py",
                     "clients/ts/src/unnamed_probe.ts", "docs/unnamed_probe.md"):
            result = self.select(graph, path)
            for job in ("mac_required", "upgrade_required", "unit_compile_required", "cache_execution_checks",
                        "linux_memory_checks", "manual_checks", "loadgen", "mysql_migration", "mysql_tests"):
                with self.subTest(path=path, job=job):
                    self.assertFalse(result[job])

    def test_a_fixture_table_edit_selects_the_rows_it_changed_or_everything_the_table_builds(self):
        linux = min(LINUX_ONLY & FIXTURES.keys())
        fixtures = dict.fromkeys(("one", "two", "new", linux), ((), (), ()))
        built = ("one", "two", linux)
        graph = self.graph({}, fixtures, rules=(((FIXTURE_TABLE,), built, built[:2], "A made-up table"),))
        row = {name: f'    .{{ .step = "{name}", .script = "a" }},\n' for name in fixtures}
        before = "const rows = .{\n" + row["one"] + row["two"] + row[linux] + "};\n"
        for label, after, targets, native in (
                ("one row", before.replace(row[linux], row[linux].replace('"a"', '"b"')), {linux}, set()),
                ("added row", before.replace(row["one"], row["one"] + row["new"]), {"new"}, {"new"}),
                ("removed row", before.replace(row["one"], ""), set(), set()),
                ("outside the rows", before + "// more\n", set(built), set(built[:2]))):
            with self.subTest(label):
                result = self.select(graph, FIXTURE_TABLE, contents={FIXTURE_TABLE: (before, after)})
                self.assertEqual((set(result["targets"]), set(result["native_targets"])), (targets, native))
        self.assertEqual(set(self.select(graph, FIXTURE_TABLE)["targets"]), set(built))

    def test_a_pr_runs_one_fixture_that_ran_each_function_it_edits(self):
        path, other_path = "src/edited.zig", "src/untouched.zig"
        before = "fn run() void {\n    one();\n}\nfn idle() void {}\n"
        contents = {path: (before, before.replace("one()", "two()"))}
        fixtures = dict.fromkeys(("runner", "larger", "bystander"), ((), (), ()))
        graph = self.graph({path: "", other_path: ""}, fixtures, unit_roots={"test-logic": (path,)})
        available = AVAILABLE | fixtures.keys()
        cases = {
            "map names runners": ({"fixtures": {"runner": {path: ["run"]}, "larger": {path: ["run", "idle"]},
                                                "bystander": {path: ["idle"]}}}, {"runner"}, {"runner", "larger"}),
            "map names no runner": ({"fixtures": {"runner": {path: ["idle"]}}}, set(), set()),
            "no map in CI": (fixture_reach.UNKNOWN, set(fixtures), set(fixtures)),
            "no map passed": (None, set(), set()),
        }
        for case, (reach, fast, direct) in cases.items():
            with self.subTest(case=case):
                result = self.select(graph, path, contents=contents, reach=reach, linux_only=set(fixtures))
                self.assertEqual(set(result["fast_targets"]) & fixtures.keys(), fast)
                self.assertLessEqual(fast, set(result["targets"]))
                tiers = attribute(path, graph, available, contents=contents, fixture_literals={}, reach=reach)
                self.assertEqual({target for target in fixtures if tiers.get(target) == DIRECT}, direct)

    def test_only_a_compiled_or_compiler_input_is_type_checked_on_macos(self):
        graph = self.graph({"src/logic_tests.zig": 'const cores = .{\n};\nconst t = @embedFile("embedded.txt") ++ @embedFile("../contract.json");',
                            "src/embedded.txt": "", "contract.json": "", "src/unread.txt": "", "unread.json": ""})
        for path, expected in (("made.zig", True), ("made.zon", True), ("made.c", True), ("made.h", True),
                               ("src/made.patch", True), ("src/made.sh", True), (".github/actions/setup/action.yml", True),
                               ("src/embedded.txt", True), ("contract.json", True),
                               ("src/unread.txt", False), ("unread.json", False), ("made.py", False), ("made.ts", False), ("made.md", False)):
            for phase in ("development", "review"):
                with self.subTest(path=path, phase=phase):
                    self.assertEqual(self.select(graph, path, phase=phase)["typecheck_macos"], expected)
                    self.assertTrue(self.select(graph, path, "made.zig", phase=phase)["typecheck_macos"])

    def test_qualification_code_is_checked_cheaply_and_its_evidence_selects_nothing(self):
        graph = self.graph({})
        for path, targets, manual, memory in (
                ("tests/qualification/linux-memory/probe.py", ["test-logic"], True, True),
                ("tests/qualification/linux-memory/probe.c", ["test-logic"], True, True),
                ("tests/qualification/other/measure.py", ["test-logic"], True, False),
                ("tests/qualification/linux-memory/results.json", [], False, False)):
            with self.subTest(path=path):
                result = self.select(graph, path, linux_only={"test-logic"})
                self.assertEqual((result["targets"], bool(result["manual_checks"]), result["linux_memory_checks"]),
                                 (targets, manual, memory))

    def test_the_mcp_sdk_is_installed_only_to_run_its_consumers(self):
        for target in ("settings-integration", "check", "check-full"):
            with self.subTest(target=target):
                self.assertTrue(setup_requirements([target])["node"])
                self.assertTrue(setup_requirements([target])["mcp_sdk"])
                self.assertFalse(setup_requirements([target], compile_only=True)["mcp_sdk"])

    def test_live_mysql_case_detection_ignores_forwarding_and_provisioning(self):
        for source in (
            'import live_engines\nsocket = env.get(live_engines.MYSQL_SOCKET)',
            'import live_engines as engines\nsocket = env.get(engines.MYSQL_SOCKET)',
            'from live_engines import MYSQL_SOCKET as socket\nvalue = env.get(socket)',
            'import os\nsocket = os.environ.get("RUI_TEST_MYSQL_SOCKET")',
            'import os\nsocket = os.environ["RUI_TEST_MYSQL_SOCKET"]',
            'import os\nsocket = os.environ.get(str("RUI_TEST_MYSQL_SOCKET"))',
        ):
            with self.subTest(source=source):
                self.assertTrue(uses_live_mysql(source, entry=False))
        for source in (
            'import live_engines\nINHERITED = (*live_engines.VARIABLES,)',
            'import live_engines\nMYSQL_LOCAL = live_engines.VARIABLES\nprint(MYSQL_LOCAL, "no MYSQL_ server")',
            '"""RUI_TEST_MYSQL_SOCKET is documented here."""',
        ):
            self.assertFalse(uses_live_mysql(source, entry=True))
        provisioner = ('import live_engines\nif __name__ == "__main__":\n'
                       '    password = env.get(live_engines.MYSQL_ROOT_PASSWORD)')
        self.assertFalse(uses_live_mysql(provisioner, entry=False))
        self.assertTrue(uses_live_mysql(provisioner, entry=True))

    def test_new_helper_case_automatically_provisions_mysql(self):
        fixtures = {
            "sample-integration": (("tests/integration/sample.py",), (), ()),
            "other-integration": (("tests/integration/other.py",), (), ()),
        }
        files = {
            "src/logic_tests.zig": "const cores = .{\n};\n",
            "src/cli.zig": "",
            "tests/integration/sample.py": "import helper\n",
            "tests/integration/other.py": "",
            "tests/integration/helper.py": "import nested\n",
            "tests/integration/nested.py": "",
            "tests/integration/live_engines.py": 'MYSQL_SOCKET = "RUI_TEST_MYSQL_SOCKET"\n',
        }
        for source, expected in (("", False),
                                 ("import live_engines\nsocket = env.get(live_engines.MYSQL_SOCKET)\n", True)):
            with self.subTest(live_case=expected):
                files["tests/integration/nested.py"] = source
                graph = self.graph(files, fixtures)
                result = select(["tests/integration/nested.py"], "review", set(fixtures), graph)
                self.assertEqual(result["targets"], ["sample-integration"])
                rows = shards(result["targets"], mysql_suites=graph.live_mysql)["include"]
                self.assertEqual(rows[0]["live_mysql"], expected)
                self.assertFalse(rows[0]["mysql_dialect"])
                self.assertFalse(shards(["other-integration"], mysql_suites=graph.live_mysql)["include"][0]["live_mysql"])

    def test_typescript_fixture_consumer_provisions_mysql_on_linux_only(self):
        fixture = "clients/ts/test/settings-host.test.ts"
        fixtures = {"ts-client": ((fixture,), (), ())}
        files = {"src/cli.zig": ""}
        for source, expected in (("", False), ("const socket = process.env.RUI_TEST_MYSQL_SOCKET;", True)):
            with self.subTest(live_case=expected):
                files[fixture] = source
                graph = self.graph(files, fixtures)
                self.assertEqual(graph.targets(fixture), {"ts-client"})
                for platform in ("linux", "macos"):
                    rows = shards(["ts-client"], platform, mysql_suites=graph.live_mysql)["include"]
                    self.assertEqual(rows[0]["live_mysql"], expected and platform == "linux")
                    self.assertFalse(rows[0]["mysql_dialect"])

    def test_mysql_provisioning_owner_combinations(self):
        cases = (([], "all", False, False),
                 (["plain"], "all", False, False),
                 (["fixture"], "all", True, False),
                 (["test-native"], "all", False, False),
                 (["test"], "all", True, True),
                 (["test-store"], "all", True, True),
                 (["check"], "all", True, True),
                 (["check-full"], "all", True, True),
                 (["check-full"], "execution", True, True),
                 (["check-full"], "callers", False, False),
                 (["check-full", "fixture"], "callers", True, False),
                 (["check-full", "test-store"], "callers", True, True))
        for targets, part, live, dialect in cases:
            for platform in ("linux", "macos"):
                with self.subTest(targets=targets, part=part, platform=platform):
                    self.assertEqual(mysql_provisioning(targets, part, platform, {"fixture"}),
                                     {"live_mysql": live and platform == "linux",
                                      "mysql_dialect": dialect and platform == "linux"})
                    for row in shards(targets, platform, mysql_suites={"fixture"})["include"]:
                        self.assertEqual(row["live_mysql"], platform == "linux" and (
                            "fixture" in row["targets"] or row["mysql_dialect"]))

    def test_full_callers_keeps_a_separate_live_mysql_shard(self):
        graph = SimpleNamespace(live_mysql={"caller-fixture"})
        with patch("select_tests.CHECK_COVERS", {"caller-fixture"}):
            targets = {"check-full"} | live_mysql_suites(["check-full"], graph.live_mysql)
            self.assertEqual(live_mysql_suites(["check"], graph.live_mysql), set())
        rows = shards(sorted(targets), mysql_suites=graph.live_mysql)["include"]
        callers = next(row for row in rows if row["part"] == "callers")
        self.assertFalse(callers["live_mysql"])
        self.assertFalse(callers["mysql_dialect"])
        fixture = next(row for row in rows if "caller-fixture" in row["targets"])
        self.assertTrue(fixture["live_mysql"])
        self.assertFalse(fixture["mysql_dialect"])

    def test_native_engine_calls_select_live_mysql_for_their_imports(self):
        files = {"src/helper.zig": "", "src/tests.zig": 'test { _ = @import("example.zig"); }'}
        for source, live in (('try t.forEachEngine (run);', True),
                             ('try t.forEachEngineWith // args\n (.{}, run);', True),
                             ('pub fn forEachEngine(run: anytype) void {}', False),
                             ('// t.forEachEngine(run);', False),
                             ('const s = "t.forEachEngine(run)";', False)):
            for phase in ("development", "review"):
                with self.subTest(source=source, phase=phase):
                    files["src/example.zig"] = 'const h = @import("helper.zig");\n' + source
                    graph = self.graph(files, unit_roots={"test-native": ("src/tests.zig",)})
                    result = self.select(graph, "src/helper.zig", phase=phase)
                    self.assertEqual("test" in result["server_targets"], live)
                    if phase == "review":
                        self.assertIn("test" if live else "test-native", result["targets"])

    def test_native_conformance_dependencies_keep_live_mysql(self):
        graph = tree_graph()
        reached = graph.live_conformance & graph.reached["test-native"]
        self.assertTrue(reached)
        for path in reached:
            with self.subTest(path=path):
                result = select([path], "review", AVAILABLE, graph)
                self.assertTrue(any(row["mysql_dialect"] for row in shards(result["targets"], mysql_suites=graph.live_mysql)["include"]))

    def test_prepush_leaves_server_targets_to_ci(self):
        import prepush
        for path in {path for patterns, *_ in LIVE_RULES for path in named_paths(patterns)[:1]}:
            with self.subTest(path=path):
                selected = select([path], "development", AVAILABLE)
                self.assertTrue(selected["server_targets"])
                builds = dict(prepush.checks([path], AVAILABLE, "HEAD", mode="full", which=lambda _: "/bin/zig")).get("development selection", ())
                self.assertEqual(set(selected["targets"]) & set(builds),
                                 set(selected["targets"]) - set(selected["server_targets"]) - {"upgrade-integration"})

    def test_workflow_consumes_mysql_provisioning(self):
        workflow = Path(".github/workflows/check.yml").read_text()

        workers = workflow.split("  linux_early_units:\n", 1)[1].split("  linux:\n", 1)[0]
        units, processes = workers.split("  linux_suites:\n", 1)
        pr = workflow.split("  pr_linux:\n", 1)[1].split("  linux_build:\n", 1)[0]
        self.assertEqual(re.findall(r"RUI_QUERY_GROWTH[:=] *(\w+)", pr), ["sqlite", "sqlite"])
        self.assertIn("RUI_QUERY_GROWTH: mysql", units)
        self.assertIn("mysql: 'true'", units)
        self.assertIn("live_engine_step.py verify mysql", units)
        self.assertIn("LIVE_MYSQL: ${{ matrix.live_mysql &&", processes)
        self.assertIn("if: ${{ !cancelled() && matrix.mysql_dialect && env.RUN_PART != 'processes' }}", processes)
        engines = Path(".github/actions/linux-live-engines/action.yml").read_text()
        self.assertIn("if: ${{ inputs.mysql == 'true' }}", engines)

    def test_every_functional_core_selects_the_boundary_check(self):
        source = (ROOT / FUNCTIONAL_CORES).read_text()
        listed = source.split("const cores = .{", 1)[1].split("\n};", 1)[0]
        cores = re.findall(r'\.\{ "([^"]+\.zig)", @import', listed)
        self.assertTrue(cores)
        for core in cores:
            with self.subTest(core=core):
                self.assertIn("test-logic", select([f"src/{core}"], "review", AVAILABLE)["targets"])

    def test_store_tests_reach_no_store_caller(self):
        graph = tree_graph()
        store = [name for name in graph.every if name.startswith("src/store/")]
        callers = sorted(name for name in graph.closure(graph.every, store)
                         if not name.startswith("src/store/") and "src/store.zig" in graph.every.get(name, ()))
        self.assertEqual(callers, [], "Store tests reach these Store callers; move the tests that "
                         "import them into the callers")

    def test_store_tests_reach_no_client_reply_decoder(self):
        graph = tree_graph()
        self.assertNotIn("src/protocol_reply.zig", graph.reached["test-store"],
                         "Move Store/client decoder contracts to protocol_reply_store_tests.zig")

    def test_store_code_imports_no_protocol(self):
        graph = tree_graph()
        importers = sorted(name for name, imported in graph.production.items()
                           if name.startswith("src/store/") and not matches(name, TEST_CODE)
                           and "src/protocol.zig" in imported)
        self.assertEqual(importers, [], "Store code imports protocol.zig; import the leaf that owns the "
                         "value, and translate wire types where the Host calls the Store")

    def test_registered_cores_reach_only_unit_roots_unless_a_fixture_names_them(self):
        graph = tree_graph()
        self.assertTrue(graph.cores)
        for core in sorted(graph.cores):
            with self.subTest(core=core):
                reached = graph.targets(core) or set()
                compiled = {target for target, files in graph.reached.items() if core in files}
                named = {target for target, owners in graph.owners.items() if core in owners}
                self.assertTrue(named <= reached)
                self.assertEqual(reached - compiled - named, set())

    def test_linux_status_requires_policy_even_without_native_work(self):
        workflow = Path('.github/workflows/check.yml').read_text()
        job = re.search(r'(?ms)^  linux:\n(.*?)(?=^  [a-z_]+:|\Z)', workflow)[1]
        expression = re.search(r'if: \$\{\{ (.*?) \}\}', job)[1]
        expression = re.sub(r'!(?!=)', 'not ', expression.replace('&&', 'and').replace('||', 'or'))
        script = Path('tests/ci/require_linux_parts.sh').read_text()
        cases = []
        for targets in ('[]', ''):
            cases.append((targets, 'success', 'success', 'skipped', 'skipped', False, 'success'))
            for result in ('failure', 'cancelled', 'skipped'):
                cases.extend([
                    (targets, 'success', result, 'skipped', 'skipped', False, 'failure'),
                    (targets, result, 'success', 'skipped', 'skipped', False, 'failure'),
                ])
            for result in ('success', 'failure', 'cancelled'):
                cases.extend([
                    (targets, 'success', 'success', result, 'skipped', False, 'failure'),
                    (targets, 'success', 'success', 'skipped', result, False, 'failure'),
                ])
        cases.append(('["test-logic"]', 'success', 'success', 'success', 'success', False, 'success'))
        for result in ('failure', 'cancelled', 'skipped'):
            cases.extend([
                ('["test-logic"]', 'success', result, 'success', 'success', False, 'failure'),
                ('["test-logic"]', 'success', 'success', result, 'success', False, 'failure'),
                ('["test-logic"]', 'success', 'success', 'success', result, False, 'failure'),
            ])
        cases.append(('[]', 'skipped', 'skipped', 'skipped', 'skipped', True, 'skipped'))
        cases = [(*case, case[3]) for case in cases]
        for result in ('failure', 'cancelled', 'skipped'):
            cases.append(('["test-logic"]', 'success', 'success', 'success', 'success', False, 'failure', result))
        for result in ('success', 'failure'):
            cases.append(('[]', 'success', 'success', 'skipped', 'skipped', False, 'failure', result))
        cases = [(*case, 'false', 'skipped') for case in cases]
        green = ('["check"]', 'success', 'success', 'success', 'success', False)
        cases.append((*green, 'success', 'success', 'true', 'success'))
        for result in ('failure', 'cancelled', 'skipped'):
            cases.append((*green, 'failure', 'success', 'true', result))
        cases.append((*green, 'failure', 'success', 'false', 'success'))
        cases = [(*case, 'false' if case[0] in ('', '[]') else 'true') for case in cases]
        for typecheck, expected in (('skipped', 'success'), ('success', 'failure'), ('failure', 'failure')):
            cases.append(('["test-logic"]', 'success', 'success', 'success', 'success', False, expected,
                          typecheck, 'false', 'skipped', 'false'))
        for typecheck, expected in (('success', 'success'), ('skipped', 'failure'), ('failure', 'failure')):
            cases.append(('[]', 'success', 'success', 'skipped', 'skipped', False, expected,
                          typecheck, 'false', 'skipped', 'true'))
        for (targets, plan, policy, build, native, private, expected, typecheck, split, unit,
             typecheck_selected) in cases:
            with self.subTest(targets=targets, plan=plan, policy=policy, build=build, native=native, private=private,
                              typecheck=typecheck, typecheck_selected=typecheck_selected, split=split, unit=unit):
                needs = SimpleNamespace(plan=SimpleNamespace(result=plan, outputs=SimpleNamespace(targets=targets)))
                github = SimpleNamespace(event=SimpleNamespace(repository=SimpleNamespace(private=private)),
                                         event_name='workflow_call')
                admitted = eval(expression, {'__builtins__': {}, 'always': lambda: True,
                                             'needs': needs, 'github': github})
                if not re.search(r'\b(?:always|success|failure|cancelled)\s*\(', expression):
                    admitted = admitted and all(value == 'success' for value in (plan, policy, build, native, typecheck))
                actual = 'skipped'
                if admitted:
                    result = subprocess.run(['bash', '-e', '-c', script], capture_output=True,
                                            env={**os.environ, 'DRAFT_RUN': 'false', 'TARGETS': targets, 'COMPILE_TARGETS': targets, 'PLAN_RESULT': plan,
                                                 'POLICY_RESULT': policy, 'BUILD_RESULT': build,
                                                 'NATIVE_RESULT': native, 'TYPECHECK_RESULT': typecheck,
                                                 'TYPECHECK': typecheck_selected,
                                                 'SPLIT': split, 'UNIT_RESULT': unit,
                                                 'COMPILE_ONLY': 'false', 'PR_JOB': 'false', 'PR_RESULT': 'skipped',
                                                 'PROMOTION_HEAD': '', 'EARLY_UNITS_RESULT': 'skipped'})
                    actual = 'success' if result.returncode == 0 else 'failure'
                self.assertEqual(actual, expected)

    def test_linux_status_requires_early_units_exactly_when_a_promotion_selects_check_full(self):
        script = Path('tests/ci/require_linux_parts.sh').read_text()
        green = {'DRAFT_RUN': 'false', 'CHANGE_KIND': 'normal', 'PLAN_RESULT': 'success', 'POLICY_RESULT': 'success',
                 'BUILD_RESULT': 'success', 'NATIVE_RESULT': 'success', 'TYPECHECK': 'false', 'TYPECHECK_RESULT': 'skipped',
                 'SPLIT': 'true', 'UNIT_RESULT': 'success', 'COMPILE_ONLY': 'false', 'PR_JOB': 'false', 'PR_RESULT': 'skipped'}
        full, logic = '["check-full", "test-logic"]', '["test-logic"]'
        cases = []
        for early in ('success', 'skipped', 'failure', 'cancelled', ''):
            cases += [('abc123', full, early, early == 'success'),
                      ('abc123', logic, early, early == 'skipped'),
                      ('', full, early, early == 'skipped')]
        for head, targets, early, admitted in cases:
            with self.subTest(head=head, targets=targets, early=early):
                result = subprocess.run(['bash', '-euc', script], capture_output=True, env=dict(
                    green, TARGETS=targets, COMPILE_TARGETS=targets, PROMOTION_HEAD=head, EARLY_UNITS_RESULT=early))
                self.assertEqual(result.returncode == 0, admitted, result.stderr)

    def test_producers_split_only_beside_other_compiles(self):
        from qualification import split_build
        for targets in (["check"], ["check-full"], ["test", "test-logic"], ["test-native", "test-logic"],
                        ["test-store", "test-logic"],
                        ["check", "admission-debug-integration"]):
            self.assertTrue(split_build(targets), targets)
        for targets in ([], ["test"], ["test-native"], ["test-store"], ["test-logic", "admission-debug-integration"]):
            self.assertFalse(split_build(targets), targets)

    def test_macos_builds_once_and_never_splits(self):
        workflow = Path('.github/workflows/check.yml').read_text()
        jobs = dict(re.findall(r'(?ms)^  ([a-z_]+):\n(.*?)(?=^  [a-z_]+:|\Z)', workflow))
        self.assertNotIn('macos_build_unit', jobs)
        self.assertNotIn('macos_split', workflow)
        self.assertNotIn('macos_split', Path('tests/ci/ci_plan.py').read_text())
        job = jobs['macos_build']
        self.assertIn('    needs: plan\n', job)
        self.assertIn('    runs-on: macos-15\n', job)
        self.assertIn('timeout-minutes: 90', job)
        self.assertIn('check-part: compiled\n', job)
        self.assertIn('TARGETS: ${{ needs.plan.outputs.native_targets }}', job)
        self.assertIn('artifact: ${{ steps.publish.outputs.artifact-id }}', job)
        self.assertIn('name: compiled-macos-${{ github.run_attempt }}', job)
        self.assertIn('if-no-files-found: error', job)
        self.assertIn('build "$TARGETS" --part all', job)
        self.assertIn('--external-release', job)
        self.assertIn('--check-part units', job)
        self.assertIn('contains(fromJSON(needs.plan.outputs.native_targets', job)
        self.assertIn('uses: ./.github/actions/setup/fixtures', job)
        self.assertIn("targets: '[\"test-native\", \"test-store\"]'", job)
        suites = jobs['macos_suites']
        self.assertIn('needs: [plan, macos_build, darwin_archive]', suites)
        self.assertIn('    runs-on: macos-15\n', suites)
        self.assertIn('test "$(uname -m)" = arm64', suites)
        self.assertIn('ARTIFACT_ID: ${{ needs.macos_build.outputs.artifact }}', suites)
        self.assertNotIn('UNIT_ARTIFACT_ID', suites)
        restore = 'python3 -B tests/ci/build_artifact.py restore "$TARGETS" --artifact-id "$ARTIFACT_ID"'
        self.assertIn(restore, suites)
        self.assertIn('needs.darwin_archive.outputs.artifact', suites)
        self.assertIn("inputs.release-version != '' && matrix.part == 'both' && '--execution-processes-only'", suites)
        self.assertIn('        timeout-minutes: 45', suites)
        self.assertIn('    timeout-minutes: ${{ inputs.promotion && 300 || 60 }}', suites)
        self.assertIn('needs: [plan, macos_build, macos_suites]', jobs['macos'])
        self.assertNotIn('UNIT_RESULT', jobs['macos'])
        self.assertRegex(jobs['admission'], r'needs: \[[^\n]*\bmacos\b')

    def test_macos_suites_and_aggregate_require_the_build_and_suites(self):
        workflow = Path('.github/workflows/check.yml').read_text()
        suites = re.search(r'(?ms)^  macos_suites:\n(.*?)(?=^  [a-z_]+:|\Z)', workflow)[1]
        gate = re.search(r'(?ms)^  macos:\n(.*?)(?=^  [a-z_]+:|\Z)', workflow)[1]
        expression = re.search(r'if: \$\{\{ (.*?) \}\}', suites)[1]
        self.assertIn('!cancelled()', expression)
        expression = re.sub(r'!(?!=)', 'not ', expression.replace('&&', 'and').replace('||', 'or'))
        expression = expression.replace('inputs.release-version', 'version')
        self.assertIn('always()', gate)
        script = dedent(gate.split('run: |\n', 1)[1].split('\n      - ', 1)[0])
        self.assertNotIn('UNIT', script)
        for build, native in (('success', 'success'), ('failure', 'skipped'), ('cancelled', 'skipped'),
                              ('skipped', 'skipped'), ('success', 'failure'), ('success', 'cancelled'),
                              ('success', 'skipped')):
            with self.subTest(build=build, native=native):
                result = subprocess.run(['bash', '-e', '-c', script], capture_output=True,
                                        env=dict(os.environ, PLAN_RESULT='success', BUILD_RESULT=build,
                                                 NATIVE_RESULT=native))
                self.assertEqual(result.returncode == 0, build == native == 'success')
        needs = SimpleNamespace(plan=SimpleNamespace(outputs=SimpleNamespace(native='true')),
                                macos_build=SimpleNamespace(result='success'),
                                darwin_archive=SimpleNamespace(
                                    result='skipped', outputs=SimpleNamespace(artifact='')))
        self.assertTrue(eval(expression, {'__builtins__': {}, 'cancelled': lambda: False, 'needs': needs, 'version': ''}))
        for archive, artifact, runs in (('success', '17', True), ('success', '', False), ('failure', '', False),
                                        ('cancelled', '', False), ('abandoned', '', False), ('skipped', '', False)):
            with self.subTest(archive=archive, artifact=artifact):
                needs.darwin_archive.result = archive
                needs.darwin_archive.outputs.artifact = artifact
                self.assertEqual(eval(expression, {'__builtins__': {}, 'cancelled': lambda: False, 'needs': needs,
                                                   'version': '1.2.3'}), runs)
        needs.macos_build.result = 'skipped'
        self.assertFalse(eval(expression, {'__builtins__': {}, 'cancelled': lambda: False, 'needs': needs, 'version': ''}))
        needs.macos_build.result = 'success'
        needs.plan.outputs.native = 'false'
        self.assertFalse(eval(expression, {'__builtins__': {}, 'cancelled': lambda: False, 'needs': needs, 'version': ''}))
        needs.plan.outputs.native = 'true'
        self.assertFalse(eval(expression, {'__builtins__': {}, 'cancelled': lambda: True, 'needs': needs, 'version': ''}))
        for plan in ('failure', 'cancelled', 'skipped'):
            result = subprocess.run(['bash', '-e', '-c', script], capture_output=True,
                                    env=dict(os.environ, PLAN_RESULT=plan, BUILD_RESULT='success',
                                             NATIVE_RESULT='success'))
            self.assertNotEqual(result.returncode, 0)

    def test_policy_self_checks_run_only_when_their_inputs_change(self):
        every = set(POLICY_UNITS)
        store = "store_engine_boundary"
        for paths, run in (
                (["src/unnamed_probe.zig", "tests/integration/unnamed_probe.py", "docs/unnamed_probe.md"],
                 {"client_locality"}),
                (["src/store/unnamed_probe.zig"], {"client_locality", store}),
                (["tests/ci/unnamed_probe.py"], CI_CODE_UNITS),
                ([".github/workflows/unnamed_probe.yml"], CI_CODE_UNITS),
                (["tests/formal/unnamed_probe.tla"], {"formal_models"}),
                (["tests/ci/test_formal_models.py"], every - {"client_locality"}),
                (["clients/ts/src/nested/unnamed_probe.ts"], {"client_locality"}),
                ):
            for phase in ("development", "review"):
                with self.subTest(paths=paths, phase=phase):
                    skips = select(paths, phase, AVAILABLE)["policy_skips"]
                    self.assertEqual(set(short_names(skips)), every - run)

    def test_each_policy_self_check_is_selected_by_every_module_it_imports(self):
        @functools.cache
        def imported(path, source):
            names = set()
            for node in ast.walk(ast.parse(source)):
                if isinstance(node, ast.Import):
                    names.update(alias.name for alias in node.names)
                elif isinstance(node, ast.ImportFrom):
                    names.add(node.module)
            files = (next((file for folder in ("tests/ci", "tests/integration")
                           if (file := ROOT / folder / f"{name}.py").is_file()), None) for name in names)
            return {file.relative_to(ROOT).as_posix() for file in files if file}

        for unit, _ in POLICY_SELF_CHECKS:
            root = f"tests/ci/{unit.partition('.')[0]}.py"
            pending = [(root, unit_source(unit))]
            if unit.startswith("test_verify_rui"):
                script = ".claude/skills/verify-rui/scripts/verify-rui"
                pending.append((script, (ROOT / script).read_text()))
            reached = set()
            while pending:
                path, source = pending.pop()
                reached.add(path)
                for found in imported(path, source) - reached:
                    reached.add(found)
                    pending.append((found, (ROOT / found).read_text()))
            missed = sorted(path for path in reached
                            if not path.startswith("tests/ci/") and unit in unchanged_self_checks([path]))
            with self.subTest(unit=unit):
                self.assertEqual(missed, [])

    def test_renderer_harnesses_select_no_blocking_target(self):
        workflow = Path(".github/workflows/renderer-contracts.yml").read_text()
        self.assertNotIn("pull_request", workflow, "promotion alone runs the renderer contracts")
        for path in RENDERER_HARNESSES:
            with self.subTest(path=path):
                result = select([path], "review", AVAILABLE)
                self.assertEqual(result["targets"] + result["native_targets"], [])

    def test_preference_owner_and_fixture_use_canonical_membership(self):
        result = select(["src/preferences.zig"], "review", AVAILABLE)
        for family in ("targets", "native_targets"):
            self.assertTrue({"admission-debug-integration", "preference-policy-integration"} <= set(result[family]))
        for path in ("tests/integration/preference_policy_integration.py",
                     "tests/integration/preference_policy.zig"):
            result = select([path], "review", AVAILABLE)
            self.assertEqual(result["targets"], ["preference-policy-integration"])
            self.assertEqual(result["native_targets"], ["preference-policy-integration"])
            combined = select([path, "tests/integration/host_process.py"], "review", AVAILABLE)
            for family in ("targets", "native_targets"):
                self.assertIn("check", combined[family])
                self.assertNotIn("preference-policy-integration", combined[family])

    def test_every_script_the_build_runs_is_a_declared_fixture(self):
        declared = {script for scripts, _, _ in FIXTURES.values() for script in scripts}
        named = set(re.findall(r'"(tests/integration/[\w]+\.(?:py|sh))"', build_files.source()))
        runners = {"tests/integration/check.sh", "tests/integration/host_process.py"}
        undeclared = {path for path in named - declared - runners if not matches(path, RENDERER_HARNESSES)}
        self.assertEqual(undeclared, set())
        for target in FIXTURES:
            self.assertIn(target, AVAILABLE)

    def test_a_named_import_the_graph_cannot_resolve_is_refused(self):
        files = {"src/logic_tests.zig": "const cores = .{\n};\n",
                 "src/cli.zig": 'const future = @import("future_module");\n'}
        with self.assertRaisesRegex(ValueError, "future_module"):
            Graph(files, files.__getitem__)

    def test_setup_installs_fixture_packages_for_any_target(self):
        self.assertEqual(setup_requirements([]), {"mcp_sdk": False, "node": False, "python": False, "screen": False, "tmux": False})
        self.assertEqual(setup_requirements(["test-logic"]), {"mcp_sdk": False, "node": False, "python": True, "screen": False, "tmux": False})
        self.assertEqual(setup_requirements(["ts-client"]), {"mcp_sdk": False, "node": True, "python": True, "screen": False, "tmux": False})
        imported = set()
        for fixture in (Path(__file__).parents[1] / "integration").glob("*.py"):
            imported |= set(re.findall(r"(?m)^\s*(?:import|from) (h2)\b", fixture.read_text()))
        pinned = {line.split("==")[0] for line in (Path(__file__).parents[1] / "integration/requirements.txt").read_text().split()}
        self.assertLessEqual(imported, pinned)

    def test_artifact_producers_keep_the_screen_source_but_install_no_runtime_tools(self):
        action = Path(".github/actions/setup/fixtures/action.yml").read_text()
        selection = action.split("      run: |\n", 1)[1].split("    - name:", 1)[0]
        targets = json.dumps(["check-full", "ts-client", "upgrade-integration"])
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "requirements"
            for part in ("compiled", "compiled-unit", "execution", "all"):
                with self.subTest(part=part):
                    output.write_text("")
                    result = subprocess.run(["bash", "-c", dedent(selection)], capture_output=True, text=True,
                                            env=dict(os.environ, TARGETS=targets, CHECK_PART=part, GITHUB_OUTPUT=str(output)))
                    self.assertEqual(result.returncode, 0, result.stderr)
                    expected = str(part not in ("compiled", "compiled-unit")).lower()
                    self.assertEqual(dict(line.split("=") for line in output.read_text().splitlines()),
                                     {"mcp_sdk": expected, "node": expected, "python": expected, "screen": "true", "tmux": expected})

    def test_screen_package_is_fetched_only_for_steps_that_run_the_observer(self):
        for targets in ([], ["test-logic"], ["installer-integration"], ["ts-client"]):
            with self.subTest(targets=targets):
                self.assertFalse(setup_requirements(targets)["screen"])
        for targets in (["check"], ["check-full"], ["settings-integration"], ["terminal-restoration-integration"], ["read-image-integration"], ["test-logic", "direct-pty"]):
            with self.subTest(targets=targets):
                self.assertTrue(setup_requirements(targets)["screen"])
        build = build_files.source()
        self.assertLessEqual(SCREEN_TARGETS, set(build_files.steps()))
        observing = tree_graph().targets("tests/integration/terminal_screen.py")
        self.assertLessEqual(observing, SCREEN_TARGETS)
        for target in observing:
            with self.subTest(target=target):
                fixture = FIXTURES[target][0][0]
                row = re.search(r'(?m)^\s*\.\{ \.step = "' + re.escape(target) + r'",[^\n]*$', build)
                if row:
                    self.assertIn(f'.script = "{fixture}"', row[0])
                    self.assertIn('.screen = true', row[0])
                    continue
                run = re.search(r'(\w+)\.addFileArg\(b\.path\("' + re.escape(fixture) + r'"\)\)', build)
                self.assertIsNotNone(run, fixture)
                self.assertIn(f"const {run[1]} = screen_module.screenCommand(", build, fixture)
        root = Path(__file__).parents[2]
        script = (root / "src/fetch_dependencies.sh").read_text()
        self.assertEqual(re.findall(r'(?m)^prepare_dependencies "(.*)"$', script), ['$repo/build.zig.zon'])
        self.assertNotIn("screen-emulator", script)
        manifest = (root / "build.zig.zon").read_text()
        for name in ("ghostty", "screen-emulator"):
            self.assertNotIn(name, manifest)

    def test_tmux_requirement_only_follows_upgrade_target(self):
        for targets in ([], ["check"], ["check-full"], ["installer-integration"], ["test-logic", "check-full"]):
            with self.subTest(targets=targets):
                self.assertFalse(setup_requirements(targets)["tmux"])
        for targets in (["upgrade-integration"], ["check", "upgrade-integration"]):
            with self.subTest(targets=targets):
                self.assertTrue(setup_requirements(targets)["tmux"])

    def test_setup_uses_actual_shard_targets(self):
        for path, jobs in ((".github/workflows/check.yml", ("linux_suites", "macos_suites")),
                           (".github/workflows/qualify-macos.yml", ("qualify",))):
            workflow = Path(path).read_text()
            for job in jobs:
                with self.subTest(path=path, job=job):
                    body = re.split(r"(?m)^  [a-z_]+:\s*$", workflow.split(f"  {job}:\n", 1)[1], 1)[0]
                    setup = body.split("- uses: ./.github/actions/setup", 1)[1].split("      - name:", 1)[0]
                    self.assertIn("targets: ${{ toJSON(matrix.targets) }}", setup)
                    self.assertIn("compiled: 'true'", setup)
        for path, jobs in ((".github/workflows/check.yml", ("linux_build", "macos_build")),
                           (".github/workflows/qualify-macos.yml", ("compile",))):
            workflow = Path(path).read_text()
            for job in jobs:
                with self.subTest(path=path, job=job):
                    body = re.split(r"(?m)^  [a-z_]+:\s*$", workflow.split(f"  {job}:\n", 1)[1], 1)[0]
                    setup = body.split("- uses: ./.github/actions/setup", 1)[1].split("      - name:", 1)[0]
                    self.assertIn("check-part: compiled", setup)
                    self.assertIn("targets: ${{ needs.plan.outputs.", setup)

    def test_tmux_setup_checks_and_installs_real_command(self):
        setup = Path(".github/actions/setup/fixtures/action.yml").read_text()
        step = setup.split("    - name: Install tmux for upgrade integration\n", 1)[1].split("    - uses:", 1)[0]
        self.assertIn("steps.requirements.outputs.tmux == 'true'", step)
        script = dedent(step.split("      run: |\n", 1)[1])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tools = root / "bin"
            tools.mkdir()
            log = root / "log"
            def tool(name, body):
                path = tools / name
                path.write_text("#!/bin/sh\n" + body)
                path.chmod(0o755)
            tool("uname", 'echo "$TEST_OS"\n')
            installer = ("""printf '%s %s\n' "${0##*/}" "$*" >> "$LOG"
if [ "$MODE" = fail ]; then exit 42; fi
if [ "$MODE" != missing ]; then
  case "$*" in *install*) printf '#!/bin/sh\nexit 0\n' > "$TOOLS/tmux"; /bin/chmod +x "$TOOLS/tmux" ;; esac
fi
""")
            tool("brew", installer)
            tool("sudo", installer)
            def run(os_name, mode="ok", present=False):
                tmux = tools / "tmux"
                tmux.unlink(missing_ok=True)
                log.unlink(missing_ok=True)
                if present:
                    tool("tmux", "exit 0\n")
                env = {"PATH": str(tools), "TEST_OS": os_name, "MODE": mode,
                       "LOG": str(log), "TOOLS": str(tools)}
                result = subprocess.run(["/bin/bash", "-c", script], env=env, capture_output=True, text=True)
                return result, log.read_text().splitlines() if log.exists() else []
            for os_name in ("Darwin", "Linux"):
                with self.subTest(os=os_name, present=True):
                    result, calls = run(os_name, present=True)
                    self.assertEqual((result.returncode, calls), (0, []))
            for os_name, expected in (("Darwin", ["brew install tmux"]),
                                      ("Linux", ["sudo apt-get update -q", "sudo apt-get install -yq tmux"])):
                with self.subTest(os=os_name):
                    result, calls = run(os_name)
                    self.assertEqual((result.returncode, calls), (0, expected))
                    self.assertTrue(result.stdout.strip().endswith("/tmux"))
            result, calls = run("FreeBSD")
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(calls, [])
            for os_name in ("Darwin", "Linux"):
                for mode in ("fail", "missing"):
                    with self.subTest(os=os_name, mode=mode):
                        result, calls = run(os_name, mode=mode)
                        self.assertNotEqual(result.returncode, 0)
                        self.assertTrue(calls)

    def test_shards_keep_every_selected_target_and_both_full_parts(self):
        targets = ["check-full", "codex-credential-integration", "test-full", "installer-integration"]
        rows = shards(targets)["include"]
        self.assertEqual(len({row["name"] for row in rows}), len(rows))
        self.assertEqual([row["targets"] for row in rows],
                         [["check-full"], ["check-full"], ["codex-credential-integration"],
                          ["test-full"], ["installer-integration"]])
        self.assertEqual([batch for row in rows for batch in execution_batches(row["targets"], row["part"])],
                         [["check-full", "-Dcheck-part=execution"], ["check-full", "-Dcheck-part=callers"],
                          ["codex-credential-integration"], ["test-full"], ["installer-integration"]])
        self.assertEqual(shards([]), {"include": []})

    def test_long_gate_runs_alone_and_short_suites_share_three_shards(self):
        short = [f"suite-{index}-integration" for index in range(14)]
        for gates in (["check"], ["test"], ["check-full"]):
            with self.subTest(gates=gates):
                rows = shards(sorted(gates + short))["include"]
                packed = [row for row in rows if not LONG_GATES.intersection(row["targets"])]
                alone = [name for gate in gates
                         for name in (("full-execution", "full-callers") if gate == "check-full" else (gate,))]
                self.assertCountEqual([row["name"] for row in rows if row not in packed], alone)
                self.assertEqual(len(packed), SHARDS_BESIDE_LONG_GATE)
                self.assertCountEqual([target for row in packed for target in row["targets"]], short)
        rows = shards(short)["include"]
        self.assertEqual(len(rows), 10)
        self.assertCountEqual([target for row in rows for target in row["targets"]], short)
        self.assertEqual([row["targets"] for row in shards(["test", "test-logic"])["include"]], [["test"], ["test-logic"]])
        self.assertTrue(all(len(row["targets"]) == 1 for row in shards(["check", *short], limit=None)["include"]))

    def test_macos_native_work_is_one_row_without_losing_selected_checks(self):
        rows = qualification("macos")["include"]
        self.assertEqual(len(rows), 1, "one hosted job pays one queue, setup and artifact restore")
        row = rows[0]
        self.assertEqual((row["name"], row["part"]), ("native", "all"))
        batches = execution_batches(row["targets"], row["part"])
        selected = [target for batch in batches for target in batch if not target.startswith("-")]
        self.assertCountEqual(selected, NATIVE)
        self.assertIn(["check-full"], batches)
        self.assertEqual(sum("-Dcheck-part=execution" in batch or "-Dcheck-part=callers" in batch
                             for batch in batches), 0)

    def test_requested_ref_cannot_publish_shared_caches(self):
        read_only = ('qualify-macos.yml', 'previous-release-upgrade.yml', 'release.yml', 'release-build.yml', 'release-platform.yml',
                     'race-sweep.yml', 'store-linux.yml', 'statement-table.yml', 'fixture-reach.yml', 'screens.yml', 'model-catalog.yml')
        for name in read_only:
            with self.subTest(workflow=name):
                workflow = Path('.github/workflows', name).read_text()
                self.assertRegex(workflow, r'(?m)^cache-mode: read$')
                self.assertEqual(len(re.findall(r'(?m)^\s*cache-mode:', workflow)), 1,
                                 'a job override could restore cache-write authority')
                checkouts = re.findall(r'(?ms)^      - uses: actions/checkout@.*?(?=^      - |\Z)', workflow)
                if name == 'release.yml':
                    publisher = re.search(r'(?ms)^  publish:\n(.*?)(?=^  [\w-]+:|\Z)', workflow)[1]
                    self.assertIn("github.ref == 'refs/heads/main'", publisher)
                    self.assertNotIn('uses: ./.github/actions/setup', publisher)
                    self.assertNotIn('uses: actions/cache', publisher)
                    trusted = re.search(r'(?ms)^      - uses: actions/checkout@.*?(?=^      - |\Z)', publisher)[0]
                    self.assertEqual([line.strip() for line in trusted.splitlines()[1:] if line.strip()], [
                        'with:', 'ref: ${{ github.sha }}', 'fetch-depth: 0', 'persist-credentials: true',
                        'token: ${{ secrets.STATEMENT_TABLE_TOKEN || github.token }}',
                    ])
                    self.assertEqual(workflow.count('persist-credentials: true'), 1)
                    checkouts.remove(trusted)
                for checkout in checkouts:
                    self.assertIn('persist-credentials: false', checkout)
                    self.assertNotIn('persist-credentials: true', checkout)
                if name == 'qualify-macos.yml':
                    self.assertIn('workflow_call:', workflow)
                setup_calls = workflow.count('uses: ./.github/actions/setup')
                if name == 'release-platform.yml':
                    transport = Path('.github/actions/setup/transport-cache/action.yml').read_text()
                    self.assertIn('actions/cache/restore@', transport)
                    self.assertNotIn('actions/cache/save@', transport)
                    setup_calls -= workflow.count('uses: ./.github/actions/setup/transport-cache')
                self.assertEqual(workflow.count("publish-caches: 'false'"), setup_calls)
        for path in Path('.github/workflows').glob('*.yml'):
            if path.name not in read_only:
                workflow = path.read_text()
                if path.name == 'check.yml':
                    policy = re.search(r'(?ms)^  policy:\n(.*?)(?=^  [\w-]+:\n|\Z)', workflow).group(1)
                    self.assertNotIn('uses: ./.github/actions/setup', policy)
                    self.assertIn('uses: ./.github/actions/policy', policy)
                    composite = Path('.github/actions/policy/action.yml').read_text()
                    self.assertNotIn('uses: ./.github/actions/setup', composite)
                    producer = re.search(r'(?ms)^  linux_build:\n(.*?)(?=^  [\w-]+:\n|\Z)', workflow)[1]
                    diagnostic_gate = ("publish-caches: ${{ github.ref == 'refs/heads/main' && "
                                       "!(github.event_name == 'workflow_dispatch' && inputs.cache_profile) }}")
                    self.assertIn(diagnostic_gate, producer)
                    self.assertEqual(workflow.count(diagnostic_gate), 1)
                    self.assertIn('tests/ci/cache_snapshot_proof.py', producer)
                    workflow = workflow.replace(diagnostic_gate, '', 1)
                    pr_job = re.search(r'(?ms)^  pr_linux:\n(.*?)(?=^  [\w-]+:\n|\Z)', workflow)[1]
                    self.assertIn("if: ${{ needs.plan.outputs.pr_job == 'true' }}", pr_job)
                    self.assertEqual(pr_job.count("publish-caches: 'false'"), 1)
                    self.assertEqual(pr_job.count('uses: ./.github/actions/setup'), 1)
                    workflow = workflow.replace(pr_job, pr_job.replace("publish-caches: 'false'", ''), 1)
                    for name in ('memory', 'linux_fallback', 'linux_early_units'):
                        reader = re.search(r'(?ms)^  ' + name + r':\n(.*?)(?=^  [\w-]+:\n|\Z)', workflow)[1]
                        self.assertEqual(reader.count("publish-caches: 'false'"), 1, name)
                        self.assertEqual(reader.count('uses: ./.github/actions/setup'), 1, name)
                        workflow = workflow.replace(reader, reader.replace("publish-caches: 'false'", ''), 1)
                if path.name == 'promote.yml':
                    bisect = re.search(r'(?ms)^  bisect:\n(.*?)(?=^  [\w-]+:\n|\Z)', workflow)[1]
                    self.assertEqual(bisect.count("publish-caches: 'false'"), 1)
                    self.assertEqual(bisect.count('uses: ./.github/actions/setup'), 1)
                    workflow = workflow.replace(bisect, bisect.replace("publish-caches: 'false'", ''), 1)
                if path.name == 'cache-maintenance.yml':
                    stock = re.search(r'(?ms)^  stock_maker_arm:\n(.*?)(?=^  [\w-]+:\n|\Z)', workflow)[1]
                    self.assertEqual(stock.count("publish-caches: 'false'"), 1)
                    self.assertIn("publish-maker: 'true'", stock)
                    self.assertIn("github.ref == 'refs/heads/main'", stock)
                    self.assertEqual(stock.count("publish-compiler: 'true'"), 1)
                    self.assertEqual(stock.count("save-only: 'true'"), 1)
                    workflow = workflow.replace(stock, stock.replace("publish-caches: 'false'", ''), 1)
                self.assertNotIn('publish-caches', workflow, f'{path.name} native checks must keep publishing')
        self.assertNotIn('actions/cache', Path('.github/actions/setup/action.yml').read_text())
        setup = Path('.github/actions/setup/caches/action.yml').read_text()
        self.assertNotIn('uses: actions/cache@', setup)
        restores = re.findall(r'(?m)^    - uses: actions/cache/restore@.*\n((?:      .*\n)+)', setup)
        saves = re.findall(r'(?m)^    - uses: actions/cache/save@.*\n((?:      .*\n)+)', setup)
        self.assertEqual(len(restores), 4)
        self.assertEqual(len(saves), 4)
        for restore, save in zip(restores, saves):
            name = re.search(r'id: ([a-z]+)-cache', restore).group(1).upper()
            self.assertIn("inputs.save-only != 'true'", restore)
            self.assertIn(("success()" if name == "PACKAGES" else "always()") + " && inputs.save-only == 'true'", save)
            self.assertIn(f"steps.save-keys.outputs.{name.lower()}-key != ''", save)
            self.assertIn(f'key: ${{{{ steps.save-keys.outputs.{name.lower()}-key }}}}', save)
            path = lambda body: re.search(r'(?ms)^        path: (.*?)(?=^        key:)', body).group(1)
            self.assertEqual(path(restore), path(save))
        self.assertIn("node .github/actions/setup/caches/save-keys.cjs", setup)
        self.assertNotIn('cache_snapshot.py --prune', setup)
        self.assertLess(setup.index('id: save-keys'), setup.index('key: ${{ steps.save-keys.outputs.build-key }}'))
        publication = Path('.github/actions/setup/caches/save-keys.cjs').read_text()
        self.assertIn("'tests/ci/cache_snapshot.py', '--publication-key', key", publication)
        self.assertIn('Object.entries(publicationKeys(env))', publication)

    def test_ci_test_methods_cannot_silently_replace_another_check(self):
        for path in Path('tests/ci').glob('test_*.py'):
            for node in ast.walk(ast.parse(path.read_text())):
                if isinstance(node, ast.ClassDef):
                    methods = [method.name for method in node.body
                               if isinstance(method, (ast.FunctionDef, ast.AsyncFunctionDef))]
                    self.assertEqual(len(methods), len(set(methods)), (str(path), node.name))

    def test_batches_share_builds_but_isolate_timing_witnesses(self):
        targets = ["test", "dispatch-integration", "transport-h2-integration",
                   "test-full", "admission-debug-integration",
                   "host-launch-integration", "check-full", "upgrade-integration", "server-delivery-integration"]
        self.assertEqual(execution_batches(targets), [
            ["test", "dispatch-integration"],
            ["transport-h2-integration"],
            ["test-full"], ["admission-debug-integration"],
            ["host-launch-integration"], ["check-full"], ["upgrade-integration"],
                ["server-delivery-integration"],
        ])
        self.assertEqual(execution_batches([]), [])

    def test_acceptance_owner_edits_always_select_compiler_backed_regression(self):
        for path in ACCEPTANCE_INPUTS:
            with self.subTest(path=path):
                self.assertTrue(Path(path).is_file())
                for phase, expected in (("review", True), ("development", False)):
                    result = select([path], phase, AVAILABLE, contents={path: ("before", "after")})
                    self.assertEqual(result["cache_execution_checks"], expected)

    def test_cache_proof_tracks_cache_policy_not_every_runtime_edit(self):
        def cache(path, before=None, after=None):
            contents = {} if after is None else {path: (before, after)}
            return select([path], "review", AVAILABLE, contents=contents)["cache_execution_checks"]

        for path in CACHE_POLICY:
            self.assertTrue(Path(path).is_file(), path)
            self.assertTrue(cache(path), path)
        for path in ("build.zig", "build/darwin.zig", ".github/actions/setup/action.yml",
                     ".github/workflows/cache-maintenance.yml", ".github/workflows/qualify-macos.yml"):
            self.assertTrue(cache(path), path)
        for path in ("src/store.zig", ".github/main-ruleset.json", "tests/ci/select_tests.py"):
            self.assertFalse(cache(path), path)

        build = "    const run = b.addRunArtifact(tests);\n    run.has_side_effects = true;\n"
        self.assertTrue(cache("build.zig", build, build + "    // A build comment.\n    const other = b.step(\"x\", \"y\");\n"))
        self.assertTrue(cache("build.zig", build, build.replace("    run.has_side_effects = true;\n", "")))
        action = Path(".github/actions/setup/action.yml").read_text()
        fixtures = Path(".github/actions/setup/fixtures/action.yml").read_text()
        self.assertFalse(cache(".github/actions/setup/fixtures/action.yml", fixtures,
                               fixtures.replace("name: Select fixture dependencies", "name: Select the fixture dependencies")))
        caches = Path(".github/actions/setup/caches/action.yml").read_text()
        self.assertTrue(cache(".github/actions/setup/caches/action.yml", caches, caches.replace("~/.cache/zig", "~/.cache/zig2", 1)))
        check = Path(".github/workflows/check.yml").read_text()
        policy = Path(".github/actions/policy/checks.sh").read_text()
        policy_step = "Reject undefined fixture names before native builds"
        self.assertIn(policy_step, policy)
        self.assertFalse(cache(".github/actions/policy/checks.sh", policy, policy.replace(policy_step, policy_step + " here")))
        job = re.search(r"(?ms)^  cache_execution:\n.*?timeout-minutes: (\d+)", check)
        edited = check[:job.start(1)] + "21" + check[job.end(1):]
        self.assertNotEqual(edited, check)
        self.assertTrue(cache(".github/workflows/check.yml", check, edited))
        self.assertIn("\n  cache_execution:\n", check)
        self.assertFalse(cache(".github/workflows/check.yml", check, check.replace("\n  cache_execution:\n", "\n  cache_execution:\n    # Note.\n", 1)))
        actionlint = re.search(r"key: rui-actionlint-.*", check)[0]
        self.assertFalse(cache(".github/workflows/check.yml", check, check.replace(actionlint, actionlint + "-2")))
        self.assertFalse(cache("build/new.zig", None, 'const std = @import("std");\n'))
        self.assertIn('rui-build-v2-macOS-ARM64-*) PREFIX="rui-build-v3-${PREFIX#rui-build-v2-}" ;;', caches)
        deps = re.search(r"(?m)^\s+PREFIX: rui-build-v2-", caches)[0]
        self.assertTrue(cache(".github/actions/setup/caches/action.yml", caches, caches.replace(deps, deps.replace("v2", "v3"))))
        default = re.search(r"(?ms)^  publish-caches:\n.*?default: (.*?)$", action)
        self.assertTrue(cache(".github/actions/setup/action.yml", action,
                              action[:default.start(1)] + "'false'" + action[default.end(1):]))
        upgrade = Path(".github/workflows/previous-release-upgrade.yml").read_text()
        self.assertIn("key: rui-previous-release-", upgrade)
        self.assertTrue(cache(".github/workflows/previous-release-upgrade.yml", upgrade,
                              upgrade.replace("key: rui-previous-release-", "key: rui-previous-release-2-")))
        self.assertTrue(cache("build/new.zig", None, "    run.has_side_effects = true;\n"))

    def test_cache_maintenance_preserves_unowned_and_current_caches(self):
        result = subprocess.run(["node", "--test", "tests/ci/cache_maintenance.test.cjs"],
                                capture_output=True, text=True, timeout=300)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_isolated_full_check_parts_keep_other_selected_work_once(self):
        targets = ["admission-debug-integration", "check-full", "test-full"]
        self.assertEqual(execution_batches(targets, "execution"),
                         [["check-full", "-Dcheck-part=execution"],
                          ["admission-debug-integration"], ["test-full"]])
        self.assertEqual(execution_batches(targets, "callers"), [
            ["admission-debug-integration"], ["check-full", "-Dcheck-part=callers"],
            ["test-full"],
        ])
        with self.assertRaises(ValueError):
            execution_batches(["test-logic"], "execution")

    def test_a_dispatch_selects_from_its_explicit_base(self):
        workflow = Path('.github/workflows/check.yml').read_text()
        prefix = dedent(re.search(
            r'(?s)- name: Select existing targets\n.*?        run: \|\n(          set -euo pipefail\n.*?)'
            r'          python3 tests/ci/select_tests.py', workflow)[1])
        candidate = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
        with patch.dict(os.environ, BASE='1' * 40, EVENT_NAME='workflow_dispatch', CANDIDATE_REF=candidate):
            result = subprocess.run(['bash', '-c', prefix + 'printf "%s" "$BASE"'],
                                    capture_output=True, text=True, check=True)
        self.assertEqual(result.stdout, '1' * 40)


class FakeClock:
    def __init__(self):
        self.now = 0.0

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class FullCheckPartitionTest(unittest.TestCase):
    @staticmethod
    def wait_for_group_retirement(group, deadline, clock=time):
        def live_members():
            census = subprocess.run(["ps", "-axo", "pgid=,stat="], capture_output=True,
                                    text=True, check=True, timeout=30)
            return [state for pgid, state in (row.split() for row in census.stdout.splitlines())
                    if int(pgid) == group and not state.startswith("Z")]
        wait_for(live_members, f"live driver group {group} to retire", interval=.25, deadline=deadline,
                 ready=lambda live: not live, clock=clock)

    def run_part(self, part, fail="", overlap=False, hold="", timing=False, clock_error="",
                 timeout=300, python_delay=0, fail_at="", native=True, timeout_after_held=False, clock=time,
                 stop_driver=None):
        with ExitStack() as owner:
            root = Path(tempfile.mkdtemp())
            process = None
            retired = False
            disposal_deadline = None

            def dispose_root(kind, failure, traceback):
                try:
                    if process is not None and not retired:
                        self.wait_for_group_retirement(
                            process.pid, disposal_deadline if disposal_deadline is not None
                            else clock.monotonic() + 30, clock)
                    shutil.rmtree(root)
                except BaseException as cleanup:
                    if failure is None:
                        cleanup.add_note(f"retained driver root: {root}")
                        raise
                    failure.add_note(f"driver root disposal failed: {cleanup!r}")
                    failure.add_note(f"retained driver root: {root}")

            owner.push(dispose_root)
            command = '''#!/bin/sh
if [ "$1" = - ]; then exec "$TEST_PYTHON" "$@"; fi
if [ "$(basename "${1:-}")" = host_process.py ] && [ "$2" = exec ]; then shift 2; exec "$@"; fi
if [ "$(basename "${1:-}")" = store_shards.py ]; then shift 2; exec "$1"; fi
if [ "$(basename "${1:-}")" = case_deadline.py ]; then shift 2; exec "$@"; fi
fixture=$(basename "${1:-$0}")
base_fixture=$fixture
case "$fixture" in
    host_status_integration.py)
        test "$#" -eq 4 && test "$3" = status && test "$4" = mysql-admin || exit 47 ;;
    human_cli_integration.py|terminal_restoration_integration.py|canonical_failure_integration.py)
        test "$RUI_TEST_TERMINAL_NOTICE" = notice || exit 46 ;;
esac
case "$fixture" in
    human_cli_integration.py|dispatch_integration.py) fixture="$fixture${3:+:$3}" ;;
esac
identity="$fixture.$2"
printf "%s %s\\n" "$identity" "$$" >> "$GATE_DIR/peer-pids"
if [ "$CHECK_TIMING" = 1 ]; then
    case "$fixture" in
        human_cli_integration.py:callers|preference_policy_integration.py)
            touch "$GATE_DIR/$fixture.started"
            read -r release < "$GATE_DIR/$fixture.release"
            test "$release" = r || exit 45 ;;
    esac
fi
if [ "$CHECK_OVERLAP" = 1 ]; then
    touch "$GATE_DIR/$identity.started"
    case "$TEST_PART:$identity" in
        parallel-execution:dispatch_integration.py:*)
            touch "$GATE_DIR/isolated.started"
            for peer in read_image_integration.py bash_owner_integration.py bash_integration.py \
                    bash_environment_integration.py bash_lifecycle_integration.py bash_recovery_integration.py \
                    codex_integration.py control_integration.py descriptor_capacity_integration.py; do
                test -e "$GATE_DIR/$peer.release.done" || exit 44
            done
            if [ "$fixture" = dispatch_integration.py:core ]; then
                test -e "$GATE_DIR/dispatch_integration.py:independent.release.done" || exit 44
            fi ;;
        parallel-execution:admission_integration.sh.release|parallel-execution:peer_integration.py.release)
            touch "$GATE_DIR/isolated.started"
            test -e "$GATE_DIR/dispatch_integration.py:independent.release.done" &&
                test -e "$GATE_DIR/dispatch_integration.py:core.release.done" || exit 44
            if [ "$base_fixture" = peer_integration.py ]; then
                test -e "$GATE_DIR/admission_integration.sh.release.done" || exit 44
            fi ;;
    esac
    if [ "$base_fixture" = human_cli_integration.py ]; then
        while [ ! -e "$GATE_DIR/activity_integration.py.release.started" ]; do
            sleep 0.01
        done
    fi
    case "$fixture:$2" in
        host_launch_integration.py:*|host_process_test.py:*|host_allocator_test.py:*|admission_integration.sh:debug)
            touch "$GATE_DIR/isolated.started"
            peers="human_cli_integration.py:callers.release human_cli_integration.py:renderer.release
                terminal_restoration_integration.py.release canonical_failure_integration.py.release
                preference_policy_integration.py.preferences
                session_list_integration.py.release conversation_page_integration.py.release
                activity_integration.py.release
                host_status_integration.py.release host_stop_integration.py.release"
            if [ "$TEST_PART" = parallel ]; then
                peers="$peers native. admission_integration.sh.release dispatch_integration.py.release
                    bash_owner_integration.py.release bash_integration.py.release
                    peer_integration.py.release
                    bash_lifecycle_integration.py.release bash_recovery_integration.py.release
                    codex_integration.py.release control_integration.py.release
                    descriptor_capacity_integration.py.release"
            fi
            for peer in $peers; do
                if [ ! -e "$GATE_DIR/$peer.done" ]; then exit 44; fi
            done ;;
    esac
    case " $HOLD_FIXTURE " in
        *" $fixture "*) if [ "$2" != debug ]; then
            read -r release < "$GATE_DIR/hold.$fixture"
            test "$release" = r || exit 45
        fi ;;
    esac
    touch "$GATE_DIR/$identity.done"
fi
printf "%s %s\\n" "$fixture" "$2" >> "$GATE_DIR/invocations"
case " $FAIL_FIXTURE " in *" $fixture "*|*" $base_fixture "*) exit 42 ;; esac
'''
            for name in ("python3", "sh", "native"):
                (root / name).write_text(command)
                (root / name).chmod(0o755)
            invocations = root / "invocations"
            invocations.touch()
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", FAIL_FIXTURE=fail,
                       CHECK_OVERLAP=str(int(overlap)), GATE_DIR=str(root), TEST_PYTHON=sys.executable,
                       HOLD_FIXTURE=hold, TEST_PART=part, CHECK_TIMING=str(int(timing)),
                       RUI_TEST_PAUSE_SOCKET_BINARY="pause-socket")
            if python_delay:
                (root / "sitecustomize.py").write_text(
                    "import os, sys, time\n"
                    f"DELAY = {python_delay!r}\n"
                    "GATE = os.environ['GATE_DIR']\n"
                    "REAL_MONOTONIC_NS = time.monotonic_ns\n"
                    "def claim(role):\n"
                    "    try:\n"
                    "        os.close(os.open(os.path.join(GATE, 'slow-' + role), os.O_CREAT | os.O_EXCL))\n"
                    "    except FileExistsError:\n"
                    "        return False\n"
                    "    return True\n"
                    "if len(sys.argv) == 1 and claim('version'):\n"
                    "    time.sleep(DELAY)\n"
                    "def delayed_monotonic_ns():\n"
                    "    if claim('started' if len(sys.argv) == 1 else 'record'):\n"
                    "        time.sleep(DELAY)\n"
                    "    return REAL_MONOTONIC_NS()\n"
                    "time.monotonic_ns = delayed_monotonic_ns\n")
                env["PYTHONPATH"] = str(root)
            if clock_error:
                (root / "sitecustomize.py").write_text(
                    "import sys, time\n"
                    "def fail_clock():\n    raise OSError('injected clock failure')\n"
                    f"if (len(sys.argv) == 1) == {clock_error == 'start'!r}:\n"
                    "    time.monotonic_ns = fail_clock\n")
                env["PYTHONPATH"] = str(root)
            arguments = (["parallel", str(root / "native") if native else "", "status", "sessions", "activity", "preferences", "notice", "mysql-admin"]
                         if part == "parallel" else
                         ["status", "sessions", "activity", "preferences", part, "notice", "mysql-admin"])
            driver = "tests/integration/check.sh"
            if hold:
                source = Path(driver).read_text()
                wait = '        if wait "$pid"; then'
                self.assertEqual(source.count(wait), 1)
                source = source.replace(wait, '        touch "$GATE_DIR/wait.$name"\n' + wait)
                command = ["/bin/sh", "-c", source, driver, "release", "debug", *arguments]
            else:
                command = ["/bin/sh", driver, "release", "debug", *arguments]
            releases = []
            held_fds = {}
            if timing:
                clock_file = root / "clock"
                clock_file.write_text("10000000000")
                (root / "sitecustomize.py").write_text(
                    "import os, time\nfrom pathlib import Path\n"
                    "time.monotonic_ns = lambda: int(Path(os.environ['GATE_DIR'], 'clock').read_text())\n")
                env.update(PYTHONPATH=str(root), TMPDIR=str(root))
                fixtures = ("human_cli_integration.py:callers", "preference_policy_integration.py")
            deadline = time.monotonic() + timeout
            try:
                if timing:
                    for fixture in fixtures:
                        fifo = root / f"{fixture}.release"
                        os.mkfifo(fifo)
                        releases.append(os.open(fifo, os.O_RDWR | os.O_NONBLOCK))
                elif hold:
                    for name in hold.split():
                        os.mkfifo(root / f"hold.{name}")
                        held_fds[name] = os.open(root / f"hold.{name}", os.O_RDWR | os.O_NONBLOCK)
                        releases.append(held_fds[name])
                with ExitStack() as streams:
                    process = subprocess.Popen(command, env=env, text=True, stdout=subprocess.PIPE,
                                               stderr=subprocess.PIPE, start_new_session=True)
                    streams.push(lambda *exc: dispose_all(process.stdout.close, process.stderr.close))
                    try:
                        try:
                            if timing:
                                def timed_started():
                                    self.assertIsNone(process.poll())
                                    return all((root / f"{fixture}.started").exists() for fixture in fixtures)
                                wait_for(timed_started, "both timed fixtures to start", interval=.005, deadline=deadline)
                                if fail_at == "timed_ready":
                                    self.fail("injected failure at timed_ready")
                                clock_file.with_suffix(".next").write_text("13000000000")
                                clock_file.with_suffix(".next").replace(clock_file)
                                os.write(releases[1], b"r\n")
                                def timing_recorded():
                                    self.assertIsNone(process.poll())
                                    return any(path.read_text().endswith("\n")
                                               for path in root.glob("rui-check.*/preference-policy.status"))
                                wait_for(timing_recorded, "the completed peer to record timing before the inventory wait",
                                         interval=.005, deadline=deadline)
                                if fail_at == "timed_recorded":
                                    self.fail("injected failure at timed_recorded")
                                clock_file.with_suffix(".next").write_text("30000000000")
                                clock_file.with_suffix(".next").replace(clock_file)
                            elif hold:
                                holds = hold.split()
                                def held_started():
                                    self.assertIsNone(process.poll())
                                    return all(any(root.glob(f"{name}.*.started")) for name in holds)
                                wait_for(held_started, f"held {hold} to start", interval=.005, deadline=deadline)
                                if fail_at == "held_ready":
                                    self.fail("injected failure at held_ready")
                                held_names = {
                                    "native": "native",
                                    "admission_integration.sh": "admission",
                                    "dispatch_integration.py": "dispatch",
                                    "dispatch_integration.py:core": "dispatch",
                                    "dispatch_integration.py:independent": "dispatch-independent",
                                    "bash_owner_integration.py": "bash-owner",
                                    "bash_integration.py": "bash",
                                    "peer_integration.py": "peer",
                                    "bash_lifecycle_integration.py": "bash-lifecycle",
                                    "bash_recovery_integration.py": "bash-recovery",
                                    "codex_integration.py": "codex",
                                    "control_integration.py": "control",
                                    "descriptor_capacity_integration.py": "descriptor-capacity",
                                    "host_stop_integration.py": "host-stop",
                                    "human_cli_integration.py:renderer": "human-cli-renderer",
                                }
                                for name in holds:
                                    def held_wait_started(held_name=held_names[name]):
                                        self.assertIsNone(process.poll())
                                        return (root / f"wait.{held_name}").exists()
                                    wait_for(held_wait_started, f"driver to wait for {held_names[name]}",
                                             interval=.005, deadline=deadline)
                                    self.assertFalse((root / "isolated.started").exists())
                                    if not timeout_after_held:
                                        os.write(held_fds[name], b"r\n")
                        finally:
                            if sys.exception() is None and not timeout_after_held:
                                for release in releases:
                                    os.write(release, b"r\n")
                        stdout, stderr = process.communicate(
                            timeout=.001 if timeout_after_held else max(0, deadline - time.monotonic()))
                    except BaseException as failure:
                        failure.add_note(f"driver_pid={process.pid}")
                        disposal_deadline = clock.monotonic() + 30
                        try:
                            if stop_driver is None:
                                os.killpg(process.pid, signal.SIGKILL)
                            else:
                                stop_driver(process, root)
                        except ProcessLookupError:
                            pass
                        except BaseException as cleanup:
                            failure.add_note(f"driver group retirement unconfirmed: {cleanup!r}")
                            try:
                                process.kill()
                            except BaseException as cleanup:
                                failure.add_note(f"driver kill failed: {cleanup!r}")
                        try:
                            process.wait(timeout=30)
                            failure.add_note(f"driver_pid={process.pid}, returncode={process.returncode}")
                        except BaseException as cleanup:
                            failure.add_note(f"driver reap failed: {cleanup!r}")
                        try:
                            self.wait_for_group_retirement(process.pid, disposal_deadline, clock)
                            retired = True
                        except BaseException as cleanup:
                            failure.add_note(f"driver group retirement unconfirmed: {cleanup!r}")
                        try:
                            if retired:
                                stdout, stderr = process.communicate(timeout=10)
                                failure.add_note(f"stdout: {stdout!r}\nstderr: {stderr!r}")
                            else:
                                process.stdout.close()
                                process.stderr.close()
                                failure.add_note("stdout: not drained, driver group unretired")
                        except BaseException as cleanup:
                            failure.add_note(f"driver disposal failed: {cleanup!r}")
                        failure.add_note(f"part={part!r}, failing fixture={fail!r}, overlap={overlap!r}")
                        try:
                            peers = root / "peer-pids"
                            failure.add_note("peer_pids=" + json.dumps(peers.read_text() if peers.exists() else ""))
                            failure.add_note(f"completed invocations: {invocations.read_text()!r}")
                        except BaseException as diagnostic:
                            failure.add_note(f"driver diagnostics unavailable: {diagnostic!r}")
                        raise
                    result = subprocess.CompletedProcess(command, process.returncode, stdout, stderr)
            finally:
                dispose_all(*(lambda fd=fd: os.close(fd) for fd in releases))
            return result, invocations.read_text().splitlines()

    def records(self, result, elapsed=r"\d+\.\d{3}s"):
        found = re.findall(rf"^([a-z-]+) (?:passed|failed): exit=(\d+) elapsed=({elapsed})$",
                           result.stdout + result.stderr, re.MULTILINE)
        return [(name, status, value.removesuffix("s")) for name, status, value in found]

    def test_slow_interpreter_startup_is_not_a_driver_failure(self):
        result, lines = self.run_part("all", "host_allocator_test.py", python_delay=.25)
        self.assertEqual(result.returncode, 42, result.stdout + result.stderr)
        self.assertEqual(lines[-1], "host_allocator_test.py release")
        records = self.records(result)
        self.assertEqual(records[-1][:2], ("host-allocator", "42"))
        self.assertEqual(len(records), len(lines), result.stdout + result.stderr)

    def test_driver_deadline_reaps_and_preserves_the_original_failure(self):
        for part, options, error, message, held in (
            ("parallel", {"hold": "dispatch_integration.py", "overlap": True,
                          "timeout_after_held": True}, subprocess.TimeoutExpired, "",
             ("dispatch_integration.py.release",)),
            ("parallel", {"hold": "dispatch_integration.py", "overlap": True,
                          "fail_at": "held_ready"}, AssertionError, "held_ready",
             ("dispatch_integration.py.release",)),
            ("callers", {"timing": True, "fail_at": "timed_ready"}, AssertionError, "timed_ready",
             ("human_cli_integration.py:callers.release", "preference_policy_integration.py.preferences")),
            ("callers", {"timing": True, "fail_at": "timed_recorded"}, AssertionError, "timed_recorded",
             ("human_cli_integration.py:callers.release",)),
        ):
            with self.subTest(part=part, message=message):
                with self.assertRaises(error) as rejected:
                    self.run_part(part, **options)
                if message:
                    self.assertEqual(str(rejected.exception), f"injected failure at {message}")
                notes = "\n".join(rejected.exception.__notes__)
                self.assertNotIn("driver disposal failed", notes)
                self.assertIn("completed invocations:", notes)
                self.assertIn("stdout:", notes)
                driver = re.search(r"driver_pid=(\d+), returncode=(-?\d+)", notes)
                self.assertIsNotNone(driver, notes)
                with self.assertRaises(ChildProcessError):
                    os.waitpid(int(driver[1]), os.WNOHANG)
                peers = dict(line.split() for line in json.loads(next(
                    note.removeprefix("peer_pids=") for note in rejected.exception.__notes__
                    if note.startswith("peer_pids=")
                )).splitlines())
                for identity in held:
                    self.assertIn(identity, peers)
                    def peer_state(identity=identity):
                        observed = subprocess.run(["ps", "-o", "stat=", "-p", peers[identity]],
                                                  capture_output=True, text=True, timeout=30)
                        self.assertIn(observed.returncode, (0, 1), observed.stderr)
                        self.assertFalse(observed.stderr)
                        return observed.stdout.strip()
                    wait_for(peer_state, f"held peer {identity} to retire", timeout=30, interval=.005,
                             ready=lambda state: not state or state.startswith("Z"))

    def test_disposal_and_diagnostic_faults_preserve_the_primary_failure(self):
        read_text = Path.read_text

        def diagnostic_failure(path, *args, **kwargs):
            if path.name == "peer-pids":
                raise OSError("injected diagnostic read failure")
            return read_text(path, *args, **kwargs)

        for fault in ("diagnostic", "retirement"):
            with self.subTest(fault=fault):
                rejected = None
                try:
                    with patch.object(Path, "read_text", diagnostic_failure) if fault == "diagnostic" else patch(
                            "os.killpg", side_effect=PermissionError("injected group retirement failure")):
                        with self.assertRaisesRegex(AssertionError, "injected failure at held_ready") as rejected:
                            self.run_part("parallel", overlap=True, hold="dispatch_integration.py",
                                          fail_at="held_ready", clock=FakeClock())
                    notes = "\n".join(rejected.exception.__notes__)
                    driver = re.search(r"driver_pid=(\d+), returncode=(-?\d+)", notes)
                    self.assertIsNotNone(driver, notes)
                    with self.assertRaises(ChildProcessError):
                        os.waitpid(int(driver[1]), os.WNOHANG)
                    self.assertIn("injected diagnostic read failure" if fault == "diagnostic"
                                  else "driver group retirement unconfirmed", notes)
                finally:
                    raised = getattr(rejected, "exception", None)
                    if raised is not None and raised.__notes__:
                        driver = re.search(r"driver_pid=(\d+)", "\n".join(raised.__notes__))
                        if driver:
                            self.wait_for_group_retirement(int(driver[1]), time.monotonic() + 30)
                        for note in raised.__notes__:
                            if note.startswith("retained driver root: "):
                                shutil.rmtree(note.removeprefix("retained driver root: "))

    def test_root_disposal_requires_the_whole_group_to_retire(self):
        run, rmtree = subprocess.run, shutil.rmtree
        mkdtemp = tempfile.mkdtemp
        for delivery in ("delayed", "lost"):
            with self.subTest(delivery=delivery):
                group = None
                root = None
                observed_live = False
                held_writer = None
                held_pid = None
                stop_ready = False

                def make_root(*args, **kwargs):
                    nonlocal root
                    directory = mkdtemp(*args, **kwargs)
                    root = Path(directory)
                    return directory

                def live_members():
                    census = run(["ps", "-axo", "pid=,pgid=,stat="], capture_output=True,
                                 text=True, check=True, timeout=30)
                    return [int(pid) for pid, pgid, state in (row.split() for row in census.stdout.splitlines())
                            if int(pgid) == group and not state.startswith("Z")]

                def release_held():
                    nonlocal held_writer
                    if held_writer is not None:
                        os.write(held_writer, b"r\n")
                        os.close(held_writer)
                        held_writer = None

                def leader_only(process, fixture_root):
                    nonlocal group, held_writer, held_pid, stop_ready
                    group = process.pid
                    try:
                        peers = dict(line.split() for line in (fixture_root / "peer-pids").read_text().splitlines())
                        held_pid = int(peers["dispatch_integration.py.release"])
                        self.assertIn(held_pid, live_members())
                        held_writer = os.open(fixture_root / "hold.dispatch_integration.py", os.O_WRONLY | os.O_NONBLOCK)
                        wait_for(lambda: (fixture_root / "wait.native").exists(),
                                 "driver to finish launching its batch", interval=.005, timeout=20)
                    except BaseException:
                        (fixture_root / "activity_integration.py.release.started").touch()
                        raise
                    process.kill()
                    stop_ready = True

                def census_then_deliver(*args, **kwargs):
                    nonlocal observed_live
                    result = run(*args, **kwargs)
                    if held_pid is not None and held_pid in live_members():
                        observed_live = True
                        if delivery == "delayed":
                            release_held()
                    return result

                def delete_after_retirement(path, *args, **kwargs):
                    nonlocal root
                    root = Path(path)
                    self.assertFalse(live_members(), "root deleted while a descendant can still write")
                    return rmtree(path, *args, **kwargs)

                try:
                    with patch("tempfile.mkdtemp", side_effect=make_root), patch(
                            "subprocess.run", side_effect=census_then_deliver), patch(
                            "shutil.rmtree", side_effect=delete_after_retirement):
                        with self.assertRaisesRegex(AssertionError, "^injected failure at held_ready$") as rejected:
                            self.run_part("parallel", overlap=True, hold="dispatch_integration.py",
                                          fail_at="held_ready", clock=FakeClock(), stop_driver=leader_only)
                    self.assertTrue(stop_ready, "the batch must be launched before stopping the owned driver")
                    self.assertTrue(observed_live, "the counterexample must contain a live descendant")
                    notes = rejected.exception.__notes__
                    self.assertTrue(any(note.startswith("stdout:") for note in notes), notes)
                    retained = [note.removeprefix("retained driver root: ") for note in notes
                                if note.startswith("retained driver root: ")]
                    if delivery == "lost":
                        self.assertEqual(len(retained), 1, notes)
                        root = Path(retained[0])
                        self.assertTrue(root.is_dir())
                        self.assertTrue(any("driver group retirement unconfirmed" in note for note in notes), notes)
                    else:
                        self.assertFalse(retained, notes)
                        self.assertIsNotNone(root)
                        self.assertFalse(root.exists())
                finally:
                    release_held()
                    if group is not None:
                        self.wait_for_group_retirement(group, time.monotonic() + 30)
                    if root is not None and root.exists():
                        rmtree(root)

    def test_root_cleanup_failure_is_secondary_only_when_the_body_failed(self):
        rmtree = shutil.rmtree
        for failed in (False, True):
            with self.subTest(failed=failed):
                root = None

                def refuse_cleanup(path):
                    nonlocal root
                    root = Path(path)
                    raise OSError("injected root cleanup failure")

                try:
                    with patch("shutil.rmtree", side_effect=refuse_cleanup):
                        with self.assertRaisesRegex(
                                AssertionError if failed else OSError,
                                "injected failure at held_ready" if failed else "injected root cleanup failure") as rejected:
                            self.run_part("parallel", overlap=True, hold="dispatch_integration.py",
                                          fail_at="held_ready" if failed else "")
                    self.assertTrue(root.is_dir())
                    self.assertIn(f"retained driver root: {root}", rejected.exception.__notes__)
                finally:
                    if root is not None:
                        rmtree(root)

    def test_elapsed_belongs_to_invocation_not_inventory_wait(self):
        for part in ("callers", "parallel"):
            for fail in ("", "preference_policy_integration.py"):
                with self.subTest(part=part, fail=fail):
                    result, _ = self.run_part(part, fail=fail, timing=True)
                    self.assertEqual(result.returncode, int(bool(fail)), result.stdout + result.stderr)
                    records = {name: (status, elapsed) for name, status, elapsed in self.records(result)}
                    self.assertEqual(records["preference-policy"], ("42" if fail else "0", "3.000"))
                    self.assertEqual(records["human-cli"], ("0", "20.000"))

    def test_parts_are_disjoint_and_cover_the_unchanged_full_gate(self):
        expected = {
            "admission_integration.sh release", "dispatch_integration.py release",
            "read_image_integration.py release",
            "bash_owner_integration.py release", "bash_integration.py release",
            "peer_integration.py release", "bash_environment_integration.py release",
            "human_cli_integration.py release", "preference_policy_integration.py preferences",
            "request_wait_integration.py release", "pause_socket_test.py pause-socket",
            "bash_lifecycle_integration.py release", "bash_recovery_integration.py release",
            "codex_integration.py release", "control_integration.py release",
            "session_list_integration.py release", "conversation_page_integration.py release",
            "activity_integration.py release", "history_import_integration.py release",
            "descriptor_capacity_integration.py release", "host_status_integration.py release",
            "host_launch_integration.py release", "host_stop_integration.py release",
            "admission_integration.sh debug", "host_process_test.py ",
            "host_allocator_test.py release", "settings_integration.py release",
        }
        outputs = {}
        for part in ("all", "execution", "parallel-execution", "parallel-execution-batch",
                     "parallel-execution-exclusive", "callers", "parallel"):
            result, lines = self.run_part(part)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(lines), len(set(lines)), lines)
            records = self.records(result)
            self.assertEqual(len(records), len(lines), result.stdout + result.stderr)
            self.assertEqual(len({name for name, _, _ in records}), len(lines))
            self.assertTrue(all(status == "0" for _, status, _ in records))
            outputs[part] = set(lines)
        self.assertEqual(outputs["all"], expected)
        parallel_expected = expected - {"human_cli_integration.py release"} | {
            "human_cli_integration.py:callers release", "human_cli_integration.py:renderer release",
            "terminal_restoration_integration.py release", "canonical_failure_integration.py release",
        }
        self.assertEqual(outputs["parallel"], parallel_expected | {"native "})
        phases = {"dispatch_integration.py:independent release", "dispatch_integration.py:core release"}
        self.assertEqual(outputs["parallel-execution"], outputs["execution"] - {"dispatch_integration.py release"} | phases)
        exclusive = {"admission_integration.sh release", "peer_integration.py release"} | phases
        self.assertEqual(outputs["parallel-execution-exclusive"], exclusive)
        self.assertEqual(outputs["parallel-execution-batch"], outputs["parallel-execution"] - exclusive)
        self.assertEqual(outputs["execution"] & outputs["callers"], set())
        self.assertEqual(outputs["execution"] | outputs["callers"], parallel_expected)
        self.assertIn("dispatch_integration.py release", outputs["execution"])
        self.assertIn("human_cli_integration.py:callers release", outputs["callers"])
        self.assertIn("human_cli_integration.py:renderer release", outputs["callers"])

    def test_parallel_execution_runs_at_most_one_fixture_per_cpu(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "running").mkdir()
            stub = """#!/bin/sh
if [ "$1" = - ]; then exec "$TEST_PYTHON" "$@"; fi
if [ "$(basename "${1:-}")" = host_process.py ] && [ "$2" = exec ]; then shift 2; exec "$@"; fi
if [ "$(basename "${1:-}")" = case_deadline.py ]; then shift 2; exec "$@"; fi
mkdir "$GATE_DIR/running/$$"
ls "$GATE_DIR/running" | wc -l >> "$GATE_DIR/concurrency"
mkfifo "$GATE_DIR/release.$$"
touch "$GATE_DIR/held.$$"
read -r _ < "$GATE_DIR/release.$$"
rmdir "$GATE_DIR/running/$$"
echo "$(basename "$1") $3" >> "$GATE_DIR/invocations"
rm "$GATE_DIR/held.$$"
case "$(basename "$1")" in control_integration.py) exit 42 ;; esac
"""
            for name in ("python3", "sh"):
                (root / name).write_text(stub)
                (root / name).chmod(0o755)
            (root / "getconf").write_text("#!/bin/sh\necho 2\n")
            (root / "getconf").chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", GATE_DIR=str(root),
                       TEST_PYTHON=sys.executable, RUI_TEST_PAUSE_SOCKET_BINARY="pause-socket")
            fixtures = len(self.run_part("parallel-execution-batch")[1])
            self.assertEqual(fixtures, 9)
            with subprocess.Popen(["/bin/sh", "tests/integration/check.sh", "release", "debug", "status", "sessions",
                                   "activity", "preferences", "parallel-execution-batch", "notice", "mysql-admin"],
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as driver:
                try:
                    for released in range(fixtures):
                        held = lambda: sorted(root.glob("held.*"))
                        wait_for(lambda: len(held()) >= min(2, fixtures - released), "fixtures to fill the slots",
                                 timeout=60)
                        marker = held()[0]
                        with open(root / marker.name.replace("held.", "release."), "w") as release:
                            release.write("r\n")
                        wait_for(lambda: not marker.exists(), f"{marker.name} to finish", timeout=60)
                    output = driver.communicate(timeout=60)[0]
                finally:
                    if driver.poll() is None:
                        driver.kill()
            self.assertEqual(driver.returncode, 1, output)
            self.assertEqual(len((root / "invocations").read_text().splitlines()), fixtures, output)
            self.assertIn("control failed: exit=42", output)
            self.assertLessEqual(max(map(int, (root / "concurrency").read_text().split())), 2)

    def test_callers_overlap_private_fixtures_then_drain_before_deadline_cases(self):
        for part in ("callers", "parallel"):
            result, _ = self.run_part(part, overlap=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_parallel_gate_without_native_composition_omits_unit_execution(self):
        result, lines = self.run_part("parallel", native=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("native ", lines)
        self.assertIn("dispatch_integration.py release", lines)
        self.assertIn("human_cli_integration.py:callers release", lines)

    def failed_records(self, result, lines, elapsed=r"\d+\.\d{3}s"):
        records = self.records(result, elapsed)
        self.assertEqual(len(records), len(lines), result.stdout + result.stderr)
        self.assertTrue({status for _, status, _ in records} <= {"0", "42"}, result.stdout + result.stderr)
        return {name for name, status, _ in records if status == "42"}

    def test_parallel_gate_drains_native_and_execution_peers(self):
        peers = ("native", "admission_integration.sh", "dispatch_integration.py",
                 "bash_owner_integration.py", "bash_integration.py", "peer_integration.py",
                 "bash_lifecycle_integration.py",
                 "bash_recovery_integration.py", "codex_integration.py", "control_integration.py",
                 "descriptor_capacity_integration.py")
        result, _ = self.run_part("parallel", overlap=True, hold=" ".join(peers))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_parallel_execution_drains_failed_peers_before_stale_socket_fixtures(self):
        for part in ("parallel-execution", "parallel-execution-exclusive"):
            with self.subTest(part=part):
                result, lines = self.run_part(part, fail="dispatch_integration.py peer_integration.py",
                                              overlap=True, hold="" if part.endswith("exclusive") else
                                              "bash_integration.py control_integration.py")
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(self.failed_records(result, lines), {"dispatch", "dispatch-independent", "peer"})
                self.assertEqual(lines[-4:], ["dispatch_integration.py:independent release",
                                              "dispatch_integration.py:core release",
                                              "admission_integration.sh release", "peer_integration.py release"])

    def test_failure_or_invalid_part_cannot_report_success(self):
        complete = {}
        for part in ("callers", "parallel"):
            result, lines = self.run_part(part)
            self.assertEqual(result.returncode, 0)
            complete[part] = set(lines)
        callers_batch = ("human_cli_integration.py preference_policy_integration.py session_list_integration.py "
                         "conversation_page_integration.py activity_integration.py host_status_integration.py "
                         "host_stop_integration.py terminal_restoration_integration.py canonical_failure_integration.py")
        callers_failed = {"human-cli", "human-cli-renderer", "terminal-restoration", "canonical-failure",
                          "preference-policy", "session-list", "conversation-page", "activity", "host-status",
                          "host-stop"}
        for part, fail, failed in (
            ("callers", callers_batch, callers_failed),
            ("parallel", f"{callers_batch} dispatch_integration.py native admission_integration.sh",
             callers_failed | {"dispatch", "native", "admission", "admission-debug"}),
            ("callers", "host_launch_integration.py host_process_test.py host_allocator_test.py",
             {"host-launch", "host-process", "host-allocator"}),
        ):
            with self.subTest(part=part, fail=fail):
                result, lines = self.run_part(part, fail)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(self.failed_records(result, lines), failed)
                self.assertEqual(set(lines), complete[part])
        for part, fixture, name in (("all", "dispatch_integration.py", "dispatch"),
                                    ("all", "host_status_integration.py", "host-status"),
                                    ("all", "host_allocator_test.py", "host-allocator"),
                                    ("execution", "dispatch_integration.py", "dispatch")):
            with self.subTest(part=part, fixture=fixture):
                result, lines = self.run_part(part, fixture)
                self.assertEqual(result.returncode, 42, result.stdout + result.stderr)
                self.assertEqual(lines[-1].split()[0], fixture)
                self.assertEqual(self.failed_records(result, lines), {name})
        result, lines = self.run_part("not-a-part")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(lines, [])
        self.assertEqual(self.records(result), [])

    def test_failure_still_drains_a_held_peer_before_isolated_cases(self):
        for part in ("callers", "parallel"):
            for held in ("host_stop_integration.py", "human_cli_integration.py:renderer"):
                result, _ = self.run_part(part, fail="preference_policy_integration.py",
                                          overlap=True, hold=held)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                records = {name: status for name, status, _ in self.records(result)}
                self.assertEqual(records["preference-policy"], "42")
                self.assertEqual(records["host-stop"], "0")
                self.assertEqual(records["human-cli-renderer"], "0")
                self.assertEqual(records["host-launch"], "0")

    def test_clock_failure_preserves_fixture_results(self):
        batch_fail = "preference_policy_integration.py host_launch_integration.py"
        batch_failed = {"preference-policy", "host-launch"}
        for clock_error in ("start", "finish"):
            for part, fail, returncode, failed in (
                ("all", "", 0, set()),
                ("all", "preference_policy_integration.py", 42, {"preference-policy"}),
                ("callers", "", 0, set()),
                ("callers", batch_fail, 1, batch_failed),
                ("parallel", "", 0, set()),
                ("parallel", batch_fail, 1, batch_failed),
            ):
                with self.subTest(clock_error=clock_error, part=part, fail=fail):
                    result, lines = self.run_part(part, fail=fail, clock_error=clock_error)
                    self.assertEqual(result.returncode, returncode, result.stdout + result.stderr)
                    self.assertEqual(self.failed_records(result, lines, elapsed="unavailable"), failed)


class PolicySelfCheckTableTest(unittest.TestCase):
    def skipped(self, paths, phase="development"):
        return set(short_names(select(paths, phase, AVAILABLE)["policy_skips"]))

    def test_table_names_the_declared_units(self):
        self.assertEqual({unit for unit, _ in POLICY_SELF_CHECKS}, set(POLICY_UNITS.values()))

    def test_each_tooling_entry_carries_the_ci_code_globs(self):
        table = dict(POLICY_SELF_CHECKS)
        for short in CI_CODE_UNITS:
            with self.subTest(unit=short):
                self.assertTrue({"tests/ci/*", ".github/*"} <= set(table[POLICY_UNITS[short]]))

    def test_source_only_change_skips_the_modules_that_do_not_read_src(self):
        run = {"client_locality"}
        for phase in ("development", "review"):
            with self.subTest(phase=phase):
                self.assertEqual(self.skipped(["src/unnamed_probe.zig"], phase), set(POLICY_UNITS) - run)

    def test_each_declared_module_runs_for_a_change_to_its_own_input(self):
        table = dict(POLICY_SELF_CHECKS)
        self.assertEqual(set(POLICY_PROBES), set(POLICY_UNITS))
        for short, path in POLICY_PROBES.items():
            with self.subTest(unit=short, path=path):
                self.assertTrue(matches(path, table[POLICY_UNITS[short]]))
                self.assertNotIn(short, self.skipped([path]))

    def test_a_declared_unit_also_runs_for_a_path_its_own_code_names(self):
        named = "src/store/migrations.zig"
        unit, other = "release.PlanTest", "coverage"
        table = dict(POLICY_SELF_CHECKS)
        for short in (unit, other):
            self.assertFalse(matches(named, table[POLICY_UNITS[short]]))
        self.assertNotIn(unit, self.skipped([named]))
        self.assertIn(other, self.skipped([named]))

    def test_a_class_entry_reads_no_other_test_class(self):
        own = unit_source("test_selection.RuleMatchTest")
        self.assertIn("class RuleMatchTest", own)
        self.assertIn("class FakeClock", own)
        self.assertIn("POLICY_PROBES", own)
        self.assertNotIn("class SelectionTest", own)
        self.assertNotIn("class AssertedTextSelectionTest", own)

    def test_undeclared_modules_and_classes_always_run(self):
        declared = {unit.split(".")[0] for unit in POLICY_UNITS.values()}
        undeclared = {path.stem for path in Path(__file__).parent.glob("test_*.py")} - declared
        for unit in SOURCE_LINTS:
            self.assertIn(unit, undeclared)
        for paths in ([], ["src/unnamed_probe.zig"], ["tests/ci/policy.py"], ["build.zig"],
                      [".github/workflows/check.yml"], ["docs/contracts/store.md"]):
            with self.subTest(paths=paths):
                skipped_units = select(paths, "development", AVAILABLE)["policy_skips"]
                self.assertFalse(undeclared & {unit.split(".")[0] for unit in skipped_units})
                prefixes = tuple(unit + "." for unit in skipped_units)
                self.assertEqual([name for name in ALWAYS_RUN_CLASSES if f"{name}.".startswith(prefixes)], [])

    def test_the_classes_that_always_run_exist(self):
        for name in ALWAYS_RUN_CLASSES:
            module, kind = name.split(".")
            with self.subTest(name=name):
                self.assertIn(f"\nclass {kind}(", (Path(__file__).parent / f"{module}.py").read_text())

    def test_no_change_skips_every_declared_unit(self):
        self.assertEqual(self.skipped([]), set(POLICY_UNITS))

    def test_repo_paths_read_by_each_module_match_its_inputs(self):
        table = dict(POLICY_SELF_CHECKS)
        tracked = set(subprocess.run(["git", "ls-files"], capture_output=True, text=True, check=True).stdout.split())
        for short, unit in POLICY_UNITS.items():
            with self.subTest(unit=unit):
                literals = {node.value for node in ast.walk(ast.parse(unit_source(unit)))
                            if isinstance(node, ast.Constant) and isinstance(node.value, str)}
                paths = {value for value in literals if REPO_PATH.fullmatch(value)}
                outside = {value for value in paths
                           if not (matches(value, table[unit]) or matches(f"{value}/x", table[unit]))}
                for value in outside & tracked:
                    self.assertEqual(unchanged_self_checks([value]).count(unit), 0, value)
                if short not in FIXTURE_TREE_UNITS:
                    self.assertEqual(sorted(outside - tracked), [],
                                     f"{unit} names paths none of its declared inputs match")
                if short in ("promotion", "store_engine_boundary"):
                    self.assertEqual(sorted(outside), [], f"{unit} reads only what it declares")


class HostMemoryGateInputsSelectionTest(unittest.TestCase):
    def test_bench_and_its_imports_select_the_memory_gate(self):
        for path in named_paths(EXTRA_OWN_FILES["host-memory"]):
            with self.subTest(path=path):
                self.assertTrue(select([path], "review", AVAILABLE)["linux_memory_checks"])

    def test_unrelated_change_does_not_select_the_memory_gate(self):
        for path in ("src/unnamed_probe.zig", "tests/ci/unnamed_probe.py", "tests/integration/unnamed_probe.py"):
            with self.subTest(path=path):
                self.assertFalse(select([path], "review", AVAILABLE)["linux_memory_checks"])


class LoadgenSelectionTest(unittest.TestCase):
    def test_loadgen_source_selects_loadgen_and_the_memory_gate_not_the_full_check(self):
        for path in ("harness-bench/loadgen/unnamed/probe.go", "harness-bench/loadgen/unnamed/probe_test.go"):
            with self.subTest(path=path):
                result = select([path], "review", AVAILABLE)
                self.assertTrue(result["loadgen"])
                self.assertTrue(result["linux_memory_checks"])
                self.assertNotIn("check", result["targets"])
                self.assertNotIn("check", result["native_targets"])
                self.assertNotIn("Unclassified path: full PR set and the full check", result["reasons"])

    def test_loadgen_tree_change_selects_the_loadgen_check(self):
        for phase in ("development", "review"):
            with self.subTest(phase=phase):
                self.assertTrue(select(["harness-bench/loadgen/unnamed/probe.go"], phase, AVAILABLE)["loadgen"])

    def test_harness_bench_source_selects_the_loadgen_check_not_the_full_check(self):
        for path in ("harness-bench/bench/unnamed_probe.py", "harness-bench/harnesses/unnamed/probe.ts"):
            with self.subTest(path=path):
                result = select([path], "review", AVAILABLE)
                self.assertTrue(result["loadgen"])
                self.assertFalse(result["linux_memory_checks"])
                self.assertNotIn("check", result["targets"])
                self.assertNotIn("Unclassified path: full PR set and the full check", result["reasons"])

    def test_unrelated_change_does_not_select_the_loadgen_check(self):
        for path in ("src/unnamed_probe.zig", "tests/ci/unnamed_probe.py", "harness-bench/UNNAMED.md",
                     "harness-bench/loadgen/unnamed.md"):
            with self.subTest(path=path):
                self.assertFalse(select([path], "review", AVAILABLE)["loadgen"])

    def test_prepush_runs_loadgen_vet_and_tests_when_go_is_on_path(self):
        import prepush
        found = prepush.loadgen_check("/usr/local/go/bin/go")
        self.assertIn("cd harness-bench/loadgen && go vet ./... && go test ./...", found)

    def test_prepush_reports_loadgen_skipped_without_go(self):
        import prepush
        self.assertIsInstance(prepush.loadgen_check(None), prepush.Skipped)

    def test_prepush_wires_loadgen_check_to_the_go_on_path(self):
        import prepush
        found = [command for name, command in prepush.checks(["harness-bench/loadgen/unnamed/probe.go"], AVAILABLE, "HEAD")
                 if name == "loadgen"]
        self.assertEqual(found, [prepush.loadgen_check(shutil.which("go"))])

    def test_prepush_runs_the_harness_bench_tests_with_the_loadgen_check(self):
        import prepush
        planned = dict(prepush.checks([MIXED_WORKLOAD_IMPORTS[-1]], AVAILABLE, "HEAD"))
        self.assertEqual(planned["harness-bench"][-5:],
                         ["discover", "-s", "harness-bench/bench", "-t", "harness-bench"])
        self.assertIn("loadgen", planned)
        self.assertIn("tests/ci: test_mixed_workload.py", planned)

    def test_prepush_has_no_loadgen_check_for_unrelated_change(self):
        import prepush
        names = [name for name, _ in prepush.checks(["src/unnamed_probe.zig"], AVAILABLE, "HEAD")]
        self.assertNotIn("loadgen", names)


MANIFEST = (ROOT / "build.zig.zon").read_text()
PR_ROOTS = sorted(PR_UNIT_ROOTS)
MANIFEST_PR_SET = sorted(PR_UNIT_ROOTS | {"deep-modules"})
BUILD_MODULE_PATHS = tuple(BUILD_MODULES)
CONTENT_RULE_PATHS = tuple(pattern for patterns, _ in CONTENT_RULES.values() for pattern in patterns)


class LinkedDependencySelectionTest(unittest.TestCase):
    def manifest_change(self, before, after, paths=(DEPENDENCY_MANIFEST,)):
        return select(list(paths), "review", AVAILABLE, contents={DEPENDENCY_MANIFEST: (before, after)})

    def test_each_package_selects_exactly_the_targets_its_link_set_names(self):
        links = tree_graph().links
        self.assertTrue(links, "build/link_table.json records no link sets")
        for package in sorted({name for packages in links.values() for name in packages}):
            with self.subTest(package=package):
                entry = dependency_entries(MANIFEST)[package]
                bumped = with_entry(MANIFEST, package, f"        .{package} = .{{\n"
                                                       f"            .url = {entry['url']},\n"
                                                       f'            .hash = "N-V-edited-{package}",\n        }},\n')
                result = self.manifest_change(MANIFEST, bumped)
                linkers = {target for target, packages in links.items() if package in packages} & set(AVAILABLE)
                expected = linkers & CI_RUNNABLE
                baseline = set(self.manifest_change(MANIFEST, MANIFEST.replace('.version = "0.1.0"', '.version = "0.1.1"', 1))["targets"])
                added = set(result["targets"]) - baseline
                self.assertEqual({target for target in expected - baseline if not covers(target, set(result["targets"]))}, set())
                self.assertEqual({target for target in added if not covers(target, expected | {"test"})}, set())
                self.assertEqual({root for root in PR_UNIT_ROOTS if root in linkers} - set(result["fast_targets"]), set())
                self.assertEqual(set(result["fast_targets"]) & PR_UNIT_ROOTS - linkers - {"test-logic"}, set())
                self.assertIn("Dependency: the build targets that link a changed build.zig.zon package", result["reasons"])
                self.assertNotIn("Unclassified path: full PR set and the full check", result["reasons"])

    def test_a_new_dependency_no_target_links_selects_the_full_pr_set(self):
        added = MANIFEST.replace(".dependencies = .{",
                                 ".dependencies = .{\n        .unlinked = .{\n"
                                 '            .url = "https://example.invalid/unlinked.tar.gz",\n'
                                 '            .hash = "N-V-unlinked",\n        },', 1)
        result = self.manifest_change(MANIFEST, added)
        self.assertEqual(result["fast_targets"], MANIFEST_PR_SET)
        self.assertIn("build.zig.zon: a changed package the link table does not know, or an unreadable manifest: full PR set",
                      result["reasons"])

    def test_an_unreadable_manifest_selects_the_full_pr_set(self):
        truncated = MANIFEST[: MANIFEST.index(".vaxis")]
        self.assertEqual(self.manifest_change(MANIFEST, truncated)["fast_targets"], MANIFEST_PR_SET)
        self.assertEqual(self.manifest_change(None, MANIFEST)["fast_targets"], MANIFEST_PR_SET)

    def test_a_manifest_without_a_contents_diff_selects_the_full_pr_set(self):
        self.assertEqual(select([DEPENDENCY_MANIFEST], "review", AVAILABLE)["fast_targets"], MANIFEST_PR_SET)

    def test_manifest_edit_outside_dependencies_keeps_bootstrap_selection(self):
        after = MANIFEST.replace('.version = "0.1.0"', '.version = "0.1.1"', 1)
        self.assertEqual(changed_dependencies(MANIFEST, after), [])
        self.assertEqual(self.manifest_change(MANIFEST, after)["fast_targets"], ["deep-modules", "test-logic"])

    def test_every_manifest_dependency_is_linked_by_some_target(self):
        linked = {name for packages in tree_graph().links.values() for name in packages}
        self.assertEqual(set(dependency_entries(MANIFEST)), linked)

    def test_unknown_new_file_selects_the_full_pr_set(self):
        result = select(["notes/unclassified_new_file.bin"], "review", AVAILABLE)
        self.assertEqual(result["fast_targets"], PR_ROOTS)
        self.assertIn("Unclassified path: full PR set and the full check", result["reasons"])

    def test_docs_and_test_only_changes_keep_small_selections(self):
        for path in ("docs/verification/gates.md", "README.md"):
            with self.subTest(path=path):
                self.assertEqual(select([path], "review", AVAILABLE)["fast_targets"], [])
        result = select(["tests/ci/test_selection.py"], "review", AVAILABLE)
        self.assertEqual(result["fast_targets"], [])
        self.assertNotIn("Unclassified path: full PR set and the full check", result["reasons"])

    def test_diagnostic_integrations_exist_and_no_graph_edge_reaches_them(self):
        graph = tree_graph()
        for path in DIAGNOSTIC_INTEGRATIONS:
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file())
                self.assertFalse(graph.targets(path))

    def test_every_tracked_path_is_classified_or_selects_the_full_pr_set(self):
        graph = tree_graph()
        rules = [patterns for patterns, *_ in RULES] + [patterns for patterns, *_ in LIVE_RULES]
        failures = []
        tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files"], capture_output=True, text=True, check=True).stdout.split()
        self.assertGreater(len(tracked), 1000)
        for path in tracked:
            if documentation(path) or tooling(path):
                if select([path], "review", AVAILABLE, graph=graph)["fast_targets"]:
                    failures.append((path, "declared small class selects a PR target"))
                continue
            explicit = (ci_policy(path) or path.startswith(("tests/qualification/", "harness-bench/"))
                        or path in DIAGNOSTIC_INTEGRATIONS or graph.targets(path)
                        or any(matches(path, patterns) for patterns in rules)
                        or matches(path, BOOTSTRAP_INPUTS) or path in BUILD_MODULE_PATHS
                        or matches(path, CONTENT_RULE_PATHS)
                        or (path.startswith("tests/integration/") and Path(path).stem.replace("_", "-") in AVAILABLE))
            result = select([path], "review", AVAILABLE, graph=graph)
            if explicit:
                if "Unclassified path: full PR set and the full check" in result["reasons"]:
                    failures.append((path, "explicit path reached the unclassified fallback"))
            elif result["fast_targets"] != PR_ROOTS:
                failures.append((path, result["fast_targets"]))
        self.assertEqual(failures, [])


class SuspectAttributionTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.graph = tree_graph()
        cls.available = set(build_files.steps())
        cls.literals = tree_fixture_literals()

    def reach(self, path, contents=None):
        return attribute(path, self.graph, self.available, contents=contents, fixture_literals=self.literals)

    def test_a_targets_own_script_or_source_is_direct(self):
        for target, (scripts, _, _) in FIXTURES.items():
            with self.subTest(target=target):
                self.assertEqual(self.reach(scripts[0])[target], DIRECT)

    def test_the_verify_rui_skill_reaches_no_build_target_its_consumers_are_policy_tests(self):
        self.assertEqual(self.reach(".claude/skills/verify-rui/scripts/verify-rui"), {})
        self.assertEqual(self.reach(".claude/skills/verify-rui/scripts/frames.json"), {})

    def test_host_memory_is_attribution_only_over_its_domain(self):
        from select_tests import PR_SELECTED_TARGETS, PROMOTION_CORE_TARGETS, PROMOTION_EXTRA_TARGETS
        cases = (
            (named_paths(EXTRA_OWN_FILES["host-memory"])[0], "host-memory", DIRECT),
            (HOST, "host-memory", GRAPH),
            (min(self.graph.tests), "host-memory", None),
        )
        for path, target, expected in cases:
            with self.subTest(path=path):
                self.assertEqual(self.reach(path).get(target), expected)
        self.assertNotIn("host-memory", PR_SELECTED_TARGETS | PROMOTION_EXTRA_TARGETS | PROMOTION_CORE_TARGETS | CHECK_COVERS)
        self.assertNotIn("host-memory", FIXTURES)
        for paths in ([HOST], named_paths(EXTRA_OWN_FILES["host-memory"]), [BUILD_HUB]):
            with self.subTest(selected=paths):
                self.assertNotIn("host-memory", select(paths, "review", AVAILABLE)["targets"])

    def test_a_changed_package_reaches_the_targets_that_link_it_even_outside_the_pr_tier(self):
        package, target = next((package, target) for target, packages in sorted(self.graph.links.items())
                               if target in self.available - CI_RUNNABLE for package in sorted(packages))
        entry = dependency_entries(MANIFEST)[package]
        after = with_entry(MANIFEST, package, f"        .{package} = .{{\n            .url = {entry['url']},\n"
                                              f'            .hash = "N-V-edited-{package}",\n        }},\n')
        reach = self.reach(DEPENDENCY_MANIFEST, contents={DEPENDENCY_MANIFEST: (MANIFEST, after)})
        self.assertEqual(reach[target], GRAPH)

    def test_an_unclassified_path_reaches_only_by_fallback(self):
        reach = self.reach("src/unlisted_new_source.zig")
        self.assertEqual(reach["check"], BROAD)
        self.assertEqual(set(reach.values()), {BROAD})


class PolicyPrepushTest(unittest.TestCase):
    def test_prepush_takes_its_policy_skips_from_the_same_select(self):
        source = (Path(__file__).parent / "prepush.py").read_text()
        self.assertIn("from select_tests import", source)
        self.assertIn('select(paths, "development", available)["policy_skips"]', source)



class MysqlTestModulesTest(unittest.TestCase):
    def test_always_listed_changed_sources_and_their_importing_tests(self):
        import tempfile
        from pathlib import Path
        from select_tests import MYSQL_ALWAYS, mysql_test_modules
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/store/tests").mkdir(parents=True)
            (root / "src/store/tests/tool_set.zig").write_text('const o = @import("../domain/tool_offer.zig");')
            (root / "src/store/tests/other.zig").write_text('const o = @import("../domain/tool_offering.zig");')
            self.assertEqual(mysql_test_modules(["src/store/domain/tool_offer.zig", "src/tool_name.zig", "docs/x.md"], root),
                             sorted({"store.domain.tool_offer.", "store.tests.tool_set.", *MYSQL_ALWAYS}))
            self.assertEqual(mysql_test_modules([], root), sorted(MYSQL_ALWAYS))

    def test_the_store_plan_tests_run_on_mysql_whatever_store_source_changed(self):
        from select_tests import mysql_test_modules
        for path in ("src/store/unnamed_probe.zig", "src/store/domain/unnamed_probe.zig"):
            with self.subTest(path=path):
                self.assertIn("store.archive_tests.", mysql_test_modules([path]))
                self.assertIn("store.engine.Mysql.", mysql_test_modules([path]))

    def test_an_importer_reached_only_through_a_hub_keeps_just_its_quick_and_unrecorded_tests(self):
        from select_tests import MYSQL_HUB_IMPORTERS, STORE_MYSQL_TIMES, mysql_test_modules, mysql_test_names
        speeds = {"quick": 0.999, "slow": 1.0, "unrecorded": None}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src/store/tests").mkdir(parents=True)
            (root / "tests/ci").mkdir(parents=True)
            importers = {"plain_user": '@import("../plain.zig"); @import("../hub.zig");'}
            importers.update({f"hub_user_{index}": '@import("../hub.zig");' for index in range(MYSQL_HUB_IMPORTERS - 1)})
            for name, source in importers.items():
                (root / f"src/store/tests/{name}.zig").write_text(source)
            modules = {"changed": "store.hub.", "non-hub importer": "store.tests.plain_user.",
                       "hub importer": "store.tests.hub_user_0."}
            inventory = [f"{module}test.{speed} case" for module in modules.values() for speed in speeds]
            (root / STORE_MYSQL_TIMES).write_text(json.dumps(
                {f"{module}test.{speed} case": seconds for module in modules.values()
                 for speed, seconds in speeds.items() if seconds is not None}))
            selection = mysql_test_modules(["src/store/hub.zig", "src/store/plain.zig"], root)
            chosen = set(mysql_test_names(selection, inventory, root))
            for source, module in modules.items():
                for speed in speeds:
                    with self.subTest(source=source, speed=speed):
                        self.assertEqual(f"{module}test.{speed} case" in chosen,
                                         (source, speed) != ("hub importer", "slow"))
            (root / "src/store/tests/hub_user_0.zig").unlink()
            self.assertNotIn("~", "".join(mysql_test_modules(["src/store/hub.zig"], root)))

    def test_the_hubs_of_the_tree(self):
        from select_tests import MYSQL_HUB_IMPORTERS, STORE_TESTS, importing_tests
        tests = {path.name: path.read_text(encoding="utf-8") for path in (ROOT / STORE_TESTS).glob("*.zig")}
        hubs = {str(path.relative_to(ROOT)) for path in (ROOT / "src/store").rglob("*.zig")
                if len(importing_tests(str(path), tests)) >= MYSQL_HUB_IMPORTERS}
        self.assertEqual(hubs, {"src/store/Store.zig", "src/store/testing.zig", "src/store/tests.zig"})

    def test_a_hub_alone_selects_no_slow_test_of_an_unrelated_module(self):
        from select_tests import MYSQL_ALWAYS, STORE_MYSQL_TIMES, mysql_test_modules, mysql_test_names
        times = json.loads((ROOT / STORE_MYSQL_TIMES).read_text(encoding="utf-8"))
        aggregate = "store.tests.test_0"
        inventory = [*times, aggregate]
        slow = {name for name, seconds in times.items() if seconds >= 1}
        hubs = {"src/store/Store.zig": "store.Store.", "src/store/testing.zig": "store.testing.",
                "src/store/tests.zig": "store.tests.test"}
        for path, own in hubs.items():
            with self.subTest(path=path):
                chosen = mysql_test_names(mysql_test_modules([path]), inventory)
                related = (own, *MYSQL_ALWAYS)
                self.assertEqual([name for name in chosen if name in slow and not name.startswith(related)], [])
                self.assertTrue(any(not name.startswith(related) for name in slow))
                self.assertTrue(any(name.startswith("store.tests.tool_set.") for name in chosen))
                if path == "src/store/tests.zig":
                    self.assertIn(aggregate, chosen)


class StoreLiveMysqlLegTest(unittest.TestCase):
    def selection(self, path, contents=None):
        return select([path], "review", AVAILABLE, contents=contents, reach=fixture_reach.load("none"))

    def test_store_sources_without_a_migration_step_or_a_mysql_leg_still_run_live_mysql(self):
        for path in ("src/store/unnamed_probe.zig", "src/store/domain/unnamed_probe.zig"):
            with self.subTest(path=path):
                result = self.selection(path, {path: ("", "pub const probe = 1;\n")})
                self.assertTrue(result["mysql_migration"])
                self.assertIn("test-store", result["fast_targets"])
                self.assertIn("store.archive_tests.", result["mysql_tests"])

    def test_a_comment_or_store_test_edit_alone_runs_no_live_mysql_leg(self):
        cases = (("src/store/domain/unnamed_probe.zig", ("pub const a = 1;\n", "// a note\npub const a = 1;\n")),
                 ("src/store/sqlite_tests/unnamed_probe.zig", ("", 'test "sqlite only" {}')))
        for path, contents in cases:
            with self.subTest(path=path):
                self.assertFalse(self.selection(path, {path: contents})["mysql_migration"])

    def test_a_change_outside_the_store_runs_no_live_mysql_leg(self):
        for path in ("src/unnamed_probe.zig",):
            with self.subTest(path=path):
                result = self.selection(path, {path: ("", "pub const probe = 1;\n")})
                self.assertFalse(result["mysql_migration"])
                self.assertEqual(result["mysql_tests"], [])


class StatementTableOnlyTest(unittest.TestCase):
    def ready(self, *paths):
        selected = select(list(paths), "review", AVAILABLE, contents={path: ("", "pub const probe = 1;\n") for path in paths},
                          reach=fixture_reach.load("none"))
        from ci_plan import plan
        from docs_only import ChangeKind
        planned = plan(selected, event_name="pull_request", draft=False, promotion=False,
                       change_kind=ChangeKind.NORMAL)
        return selected, planned.outputs, planned.selection["reasons"]

    def test_the_table_alone_compiles_the_product_and_unit_binaries_and_runs_no_suite(self):
        selected, ready, reasons = self.ready(STATEMENT_TABLE)
        self.assertEqual(ready["targets"], ["deep-modules"])
        self.assertEqual(ready["linux_compile_targets"], ["deep-modules", "install", "test-native", "test-store"])
        self.assertTrue(ready["pr_job"])
        self.assertFalse(ready["pr_fused"])
        self.assertFalse(ready["pr_mysql_migration"])
        self.assertLessEqual({"test-native", "test-store"}, set(selected["fast_targets"]),
                             "carry_results must still see that the table reaches these suites")
        self.assertEqual(reasons, ["Generated statement table alone: compile rui and the unit binaries, "
                                   "run deep-modules and no suite"])

    def test_only_a_ready_pr_uses_the_table_exception(self):
        from ci_plan import plan
        from docs_only import ChangeKind
        table = STATEMENT_TABLE
        selected = select([table], "review", AVAILABLE, contents={table: ("", "pub const probe = 1;\n")},
                          reach=fixture_reach.load("none"))
        manual = dict(event_name="workflow_dispatch", draft=False, promotion=False)
        for name, mode in (("draft", dict(event_name="pull_request", draft=True, promotion=False)),
                           ("promotion", dict(manual, promotion=True)),
                           ("focused", manual),
                           ("full", dict(manual, full_selection=True)),
                           ("macOS targets", dict(manual, native_targets=["test-logic"])),
                           ("Linux targets", dict(manual, linux_targets=["test-logic"])),
                           ("compile only", dict(manual, compile_only=True))):
            with self.subTest(name):
                planned = plan(selected, change_kind=ChangeKind.NORMAL, **mode)
                ordinary = plan(dict(selected, compile_instead=[]), change_kind=ChangeKind.NORMAL, **mode)
                self.assertEqual(planned.outputs, ordinary.outputs)
                self.assertEqual(planned.selection["reasons"], selected["reasons"])

    def test_the_table_with_a_store_file_runs_its_suites(self):
        selected, ready, reasons = self.ready(STATEMENT_TABLE, "src/store/domain/unnamed_probe.zig")
        self.assertEqual(ready["targets"], selected["fast_targets"])
        self.assertEqual(ready["linux_compile_targets"], ready["targets"])
        self.assertLessEqual({"test-native", "test-store"}, set(ready["targets"]))
        self.assertTrue(ready["pr_mysql_migration"])
        self.assertEqual(reasons, selected["reasons"])


class UnitHarnessSelectionTest(unittest.TestCase):
    def test_live_mysql_timings_select_only_store_on_the_pr(self):
        result = select([STORE_MYSQL_TIMES], "review", AVAILABLE)
        self.assertEqual(result["fast_targets"], ["test-store"])
        self.assertEqual(result["native_targets"], [])

    def test_runner_and_launcher_changes_run_the_sharded_roots_on_the_pr(self):
        from select_tests import UNIT_HARNESS
        for path in UNIT_HARNESS:
            with self.subTest(path=path):
                result = select([path], "review", AVAILABLE)
                self.assertLessEqual({"test-native", "test-store"}, set(result["fast_targets"]))


if __name__ == "__main__":
    unittest.main()
