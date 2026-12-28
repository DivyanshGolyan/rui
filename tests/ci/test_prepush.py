import ast
import contextlib
from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import build_files
import prepush
import select_tests

ROOT = prepush.ROOT

SOURCE_CHECKS = {"tests/ci: test_import_architecture.py", "tests/ci: test_provider_locality.py",
                 "tests/ci: test_flake_sources.py",
                 "tests/ci: test_platform_boundary.py", "tests/ci: test_fixture_literals.py"}
FIXTURE_CHECKS = {"tests/ci: test_flake_sources.py",
                  "tests/ci: test_platform_boundary.py", "tests/ci: test_store_schema_fixtures.py",
                  "tests/ci: test_fixture_literals.py"}

WHITESPACE = [sys.executable, "-B", "tests/ci/prepush.py", "--fix-whitespace", "BASE"]

AVAILABLE = set(build_files.steps())


class PrepushTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.addCleanup(patch.stopall)
        patch.object(prepush, "ROOT", self.root).start()
        patch.object(prepush, "previous_red", return_value=(None, [])).start()

    def file(self, path, text=""):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def commands(self, paths, deleted=()):
        for path in paths:
            if path not in deleted:
                self.file(path)
        return dict(prepush.checks(paths, AVAILABLE, "BASE"))

    def test_focused_and_full_policy_use_the_current_users_python_and_checkout(self):
        paths = ["tests/integration/previous_release_upgrade.py"]
        caller = ["env", f"PYTHONPATH={self.root / 'tests/integration'}{os.pathsep}extra", sys.executable, "-B"]
        lane = [str(self.root / prepush.fixture_user.COMMAND), "prepush", "--ref", "HEAD", "--",
                "env", "PYTHONPATH=tests/integration", "python3", "-B"]
        environment = {"PYTHONPATH": "extra"}
        for uid, python in ((1000, caller), (0, lane)):
            with self.subTest(uid=uid):
                quick = dict(prepush.checks(paths, AVAILABLE, "BASE", "quick", euid=uid, environ=environment))
                self.assertEqual(quick["tests/ci: test_previous_release_upgrade.py"],
                                 [*python, "-m", "unittest", "discover", "-s", "tests/ci", "-p", "test_previous_release_upgrade.py"])
                suite = self.full_plan(paths, uid, environ=environment)["tests/ci (CI policy suite)"]
                self.assertEqual(suite[:-1], [*python, "tests/ci/policy_suite.py", "--skips"])
                self.assertEqual(json.loads(suite[-1]), select_tests.select(paths, "development", AVAILABLE)["policy_skips"])

    def full_plan(self, paths, uid, *, mysql=False, environ=None):
        return dict(prepush.checks(paths, AVAILABLE, "BASE", "full", mysql=mysql, euid=uid, environ=environ))

    def test_full_development_uses_the_lane_for_process_fixtures_and_unfiltered_shards(self):
        for path, target in (("tests/integration/installer_integration.py", "installer-integration"),
                             ("src/client.zig", "test-native"), ("src/server.zig", "test"),
                             ("src/store/rsql.zig", None)):
            with self.subTest(path=path):
                direct = self.full_plan([path], 1000)
                root = self.full_plan([path], 0)
                build = direct["development selection"]
                self.assertEqual(build[:2], ["zig", "build"])
                self.assertIn(target or "test-logic", build)
                prefix = [str(self.root / prepush.fixture_user.COMMAND), "prepush", "--ref", "HEAD", "--"] if target else []
                self.assertEqual(root["development selection"], [*prefix, *build])
                self.assertEqual(root["unfiltered unit compile"], direct["unfiltered unit compile"])
                self.assertEqual(root["unfiltered unit compile"][:3], ["zig", "build", "ci-build"])
                if path.startswith("src/"):
                    self.assertEqual(root["macOS type check"][:3], ["zig", "build", "typecheck-macos"])

    def test_full_live_build_passes_mysql_settings_to_the_lane_by_name(self):
        settings = "tests/integration/settings_integration.py"
        store = "src/store/rsql.zig"
        variables = prepush.live_engines.ENGINES["mysql"]
        environment = {name: "private value" for name in variables}
        for paths, targets in (([settings], ["settings-integration"]), ([store], ["test-store"]),
                               ([settings, store], ["settings-integration", "test-store"])):
            with self.subTest(paths=paths):
                direct = self.full_plan(paths, 1000, mysql=True, environ=environment)["live MySQL"]
                self.assertEqual(direct, ["env", prepush.live_engines.REQUIRE + "=mysql", "zig", "build", *targets, "--summary", "line"])
                self.assertIsInstance(self.full_plan(paths, 0)["live MySQL"], prepush.Skipped)
                command = self.full_plan(paths, 0, mysql=True, environ=environment)["live MySQL"]
                self.assertNotIn("private value", " ".join(command))
                self.assertEqual(command[0], str(self.root / prepush.fixture_user.COMMAND))
                action, lane, ref, keep, payload = prepush.fixture_user.parse(command[1:])
                self.assertEqual((action, lane, ref), ("run", "prepush", "HEAD"))
                self.assertCountEqual(keep, variables)
                self.assertEqual(payload, direct)

    def test_generated_settings_metadata_is_checked_against_head(self):
        (self.root / "clients/ts/node_modules").mkdir(parents=True)
        artifact = "clients/ts/src/settings-kinds.ts"
        results = [subprocess.CompletedProcess([], 0), subprocess.CompletedProcess([], 0),
                   subprocess.CompletedProcess([], 0, stdout=artifact + "\n")]
        with patch.object(prepush.subprocess, "run", side_effect=results) as run, redirect_stdout(io.StringIO()) as out:
            self.assertEqual(1, prepush.regenerate())
        self.assertEqual(["zig", "build", "-j1", "openapi", "--summary", "none"], run.call_args_list[0].args[0])
        diff = run.call_args_list[-1].args[0]
        self.assertEqual(["git", "diff", "--name-only", "HEAD", "--", *prepush.GENERATED], diff)
        self.assertIn(artifact, diff)
        self.assertIn(artifact, out.getvalue())

    def test_a_merge_of_main_checks_only_what_the_merge_resolved(self):
        def run(*args):
            return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True, text=True).stdout.strip()
        run("init", "-q", "-b", "main")
        run("config", "user.email", "t@t")
        run("config", "user.name", "t")
        for name in ("shared", "ours", "theirs"):
            self.file(name, "base\n")
        run("add", "-A")
        run("commit", "-qm", "base")
        run("checkout", "-qb", "branch")
        self.file("ours", "branch\n")
        self.file("shared", "branch\n")
        run("commit", "-qam", "branch")
        pushed = run("rev-parse", "HEAD")
        run("checkout", "-q", "main")
        self.file("theirs", "main\n")
        self.file("shared", "main\n")
        run("commit", "-qam", "main")
        run("checkout", "-q", "branch")
        subprocess.run(["git", "merge", "-q", "main"], cwd=self.root, capture_output=True)
        self.file("shared", "resolved\n")
        run("commit", "-qam", "merge main")
        merge = run("rev-parse", "HEAD")
        self.assertEqual(prepush.merge_only_paths(merge, {pushed}, "main"), ["shared"])
        self.assertIsNone(prepush.merge_only_paths(merge, {"0" * 40}, "main"), "a new branch, or its own commit is new too")
        with redirect_stdout(io.StringIO()):
            prepush.run([], "quick", "BASE", reusable=False)
        self.assertIsNone(prepush.read_receipt()["tree"],
                          "a merge-scoped receipt covers no later push, such as the same HEAD to a new branch")
        run("checkout", "-q", "main")
        self.assertEqual(prepush.merge_only_paths(merge, {pushed}, "main"), ["shared"])
        self.assertIsNone(prepush.merge_only_paths("main", {pushed}, "main"), "not a merge")

    def test_red_reruns_compile_no_zig_outside_full(self):
        planned = [("unit", ["env", "x", "zig", "build", "test"]), ("python", ["python3", "-m", "unittest"]),
                   ("skipped", prepush.Skipped("why"))]
        quick = dict(prepush.red_scope(planned, "quick"))
        self.assertIsInstance(quick["unit"], prepush.Skipped)
        self.assertEqual(quick["python"], ["python3", "-m", "unittest"])
        self.assertEqual(quick["skipped"].reason, "why")
        self.assertEqual(dict(prepush.red_scope(planned, "full"))["unit"], ["env", "x", "zig", "build", "test"])

    def test_local_feedback_refuses_a_push_of_another_checkouts_commit(self):
        head, other = "a" * 40, "b" * 40
        self.assertIsNone(prepush.other_checkout([head], head))
        self.assertIsNone(prepush.other_checkout([head, head], head))
        for pushed in ([other], [head, other]):
            with self.subTest(pushed=pushed):
                refusal = prepush.other_checkout(pushed, head)
                self.assertIn(other[:12], refusal)
                self.assertIn("whose HEAD is the pushed commit", refusal)

    def test_default_and_hook_are_feedback_only(self):
        paths = ["src/store/schema.zig", "src/cli_args.zig", "tests/integration/activity_integration.py"]
        self.commands(paths)
        for mode in ("default", "quick"):
            with self.subTest(mode=mode):
                commands = dict(prepush.checks(paths, AVAILABLE, "BASE", mode))
                self.assertFalse({"development selection", "macOS type check", "unfiltered unit compile",
                                  "TypeScript client", "tests/ci"} & commands.keys())
                self.assertTrue({"whitespace", "zig fmt", "schema rules", "undefined Python names"} <= commands.keys())
                self.assertIsInstance(commands["hosted acceptance"], prepush.Skipped)
                self.assertIn("not evaluated", commands["hosted acceptance"].reason)

    def test_shared_inputs_keep_focused_feedback_without_a_policy_sweep(self):
        self.file("tests/ci/test_prepush.py")
        commands = self.commands(["tests/ci/prepush.py", ".github/workflows/check.yml"])
        self.assertIn("tests/ci: test_prepush.py", commands)
        self.assertNotIn("tests/ci", commands)
        self.assertNotIn("development selection", commands)

    def test_compiler_backed_acceptance_proof_remains_focused_local_feedback(self):
        for path in select_tests.ACCEPTANCE_INPUTS:
            for mode in ("default", "quick"):
                with self.subTest(path=path, mode=mode):
                    self.file("tests/ci/native_acceptance_test.py")
                    self.commands([path])
                    commands = dict(prepush.checks([path], AVAILABLE, "BASE", mode))
                    self.assertIn("tests/ci: native_acceptance_test.py", commands)
                    self.assertNotIn("tests/ci", commands)

    def test_verify_rui_map_inputs_select_the_map_test(self):
        for path in (".claude/skills/verify-rui/scripts/frames.json",
                     ".claude/skills/verify-rui/features/README.md",
                     ".claude/skills/verify-rui/features/frames.md",
                     ".claude/skills/verify-rui/features/new-feature.md"):
            for deleted in ((), (path,)):
                with self.subTest(path=path, deleted=deleted):
                    commands = self.commands([path], deleted=deleted)
                    self.assertIn("tests/ci: test_verify_rui_map.py", commands)
                    self.assertIn("test_verify_rui_map.py", commands["tests/ci: test_verify_rui_map.py"])

    def test_skill_and_source_changes_select_the_skill_name_test(self):
        for path in (".claude/skills/verify-example/SKILL.md", ".claude/skills/verify-rui/features/frames.md",
                     "src/store/Store.zig", "tests/formal/example/Example.tla"):
            for deleted in ((), (path,)):
                with self.subTest(path=path, deleted=deleted):
                    self.commands([path], deleted=deleted)
                    checks = dict(prepush.checks([path], AVAILABLE, "BASE", "default"))
                    self.assertIn("test_skill_names.py", checks["tests/ci: test_skill_names.py"])

    def test_upgrade_fixture_changes_select_their_existing_policy_consumers(self):
        for path, consumer in (
            ("tests/integration/previous_release_upgrade.py", "test_previous_release_upgrade.py"),
            ("tests/integration/host_serve_dialect.py", "test_previous_release_upgrade.py"),
            ("tests/integration/upgrade_integration.py", "test_upgrade_fixture.py"),
        ):
            for mode in ("default", "quick"):
                for deleted in ((), (path,)):
                    with self.subTest(path=path, mode=mode, deleted=deleted):
                        if deleted:
                            (self.root / path).unlink(missing_ok=True)
                        self.commands([path], deleted=deleted)
                        checks = dict(prepush.checks([path], AVAILABLE, "BASE", mode))
                        self.assertIn("tests/ci: " + consumer, checks)
                        self.assertIn(consumer, checks["tests/ci: " + consumer])

    def test_docs_only_select_whitespace(self):
        self.assertEqual(self.commands(["AGENTS.md"]), {"whitespace": WHITESPACE})

    def test_generation_uses_the_emitter_import_closure(self):
        files = {
            "src/logic_tests.zig": "const cores = .{\n};\n",
            "src/openapi_main.zig": 'const api = @import("openapi.zig");',
            "src/openapi.zig": 'const wire = @import("protocol.zig");',
            "src/protocol.zig": "", "src/Root.zig": "",
        }
        graph = select_tests.Graph(files, files.__getitem__)
        def full(paths):
            for path in paths:
                self.file(path)
            return dict(prepush.checks(paths, AVAILABLE, "BASE", "full"))
        with patch.object(prepush, "tree_graph", return_value=graph):
            self.assertIn("generated files", full(["src/protocol.zig"]))
            self.assertNotIn("generated files", full(["src/Root.zig"]))
            self.assertIn("generated files", full(["openapi.json"]))
            self.assertNotIn("generated files", self.commands(["openapi.json"]), "default feedback generates no files")

    def test_core_boundary_runs_in_every_mode_for_a_checked_file(self):
        graph = select_tests.tree_graph()
        self.assertTrue(graph.cores)
        self.assertLess(graph.cores, graph.boundary)
        self.assertIn("src/http1/Parser.zig", graph.boundary)
        expected = ["zig", "build", "-j1", "test-logic-only",
                    "-Dtest-filter=within the core boundary", "--summary", "line"]
        self.file("build.zig.zon", '.{ .dependencies = .{ .far = .{ .url = "u", .hash = "far-1" } } }')
        self.file("zig-pkg/far-1/build.zig")
        unfetched = {"HOME": str(self.root), "ZIG_LOCAL_PKG_DIR": "absent"}
        with patch.object(prepush, "tree_graph", return_value=graph):
            for mode in ("default", "quick", "full"):
                def planned(path, zig="zig", environ={"HOME": str(self.root)}):
                    return dict(prepush.checks([path], AVAILABLE, "BASE", mode, which=lambda _: zig, environ=environ))
                for path in sorted(graph.boundary):
                    with self.subTest(mode=mode, path=path):
                        self.assertEqual(planned(path)["core boundary"], expected)
                path = min(graph.cores)
                for zig, environ, reason in ((None, {"HOME": str(self.root)}, "zig is not on PATH"),
                                             ("zig", unfetched, "no local copy of far")):
                    with self.subTest(mode=mode, reason=reason):
                        skipped = planned(path, zig, environ)["core boundary"]
                        self.assertIsInstance(skipped, prepush.Skipped)
                        self.assertIn(reason, skipped.reason)
                for path in ("src/server.zig", "docs/example.md", "tests/ci/prepush.py"):
                    with self.subTest(mode=mode, path=path):
                        self.assertNotIn("core boundary", planned(path))

    def test_client_changes_defer_broad_client_checks(self):
        commands = self.commands(["clients/ts/src/index.ts"])
        self.assertNotIn("TypeScript client", commands)
        self.assertIn("hosted acceptance", commands)

    def test_client_locality_inputs_run_the_gate_and_self_checks(self):
        for path in ("src/client.zig", "src/nested/client_rule.zig", "clients/ts/src/client.ts",
                     "clients/ts/src/nested/client.ts", "tests/ci/client_locality.py",
                     "tests/ci/test_client_locality.py", "tests/ci/caller_errors.py", "tests/ci/host_settings_locality.py",
                     "tests/ci/select_tests.py", "tests/ci/import_architecture.py"):
            for mode in ("default", "quick"):
                for deleted in (False, True):
                    with self.subTest(path=path, mode=mode, deleted=deleted):
                        if deleted:
                            (self.root / path).unlink(missing_ok=True)
                        else:
                            self.file(path)
                        commands = dict(prepush.checks([path], AVAILABLE, "BASE", mode))
                        self.assertEqual(commands["client locality"],
                                         [sys.executable, "-B", "tests/ci/client_locality.py"])
                        self.assertIn("test_client_locality.py", commands["tests/ci: test_client_locality.py"])
        for path in ("docs/example.md", "clients/ts/README.md", "tests/integration/activity_integration.py"):
            with self.subTest(path=path):
                commands = dict(prepush.checks([path], AVAILABLE, "BASE"))
                self.assertNotIn("client locality", commands)
                self.assertNotIn("tests/ci: test_client_locality.py", commands)

    def test_deep_modules_allowance_runs_for_its_inputs(self):
        for path in ("tests/ci/deep_modules.allow", "tests/ci/deep_modules_allowance.py",
                     "tests/ci/test_deep_modules_allowance.py"):
            with self.subTest(path=path):
                commands = dict(prepush.checks([path], AVAILABLE, "BASE", "quick"))
                self.assertEqual(commands["deep-modules allowance"],
                                 [sys.executable, "-B", "tests/ci/deep_modules_allowance.py"])
                self.assertIn("test_deep_modules_allowance.py", commands["tests/ci: test_deep_modules_allowance.py"])
        self.assertNotIn("deep-modules allowance", self.commands(["docs/example.md"]))
        policy = (Path(__file__).resolve().parents[2] / ".github/actions/policy/checks.sh").read_text()
        self.assertIn(" python3 -B tests/ci/deep_modules_allowance.py\n", policy)

    def test_default_feedback_builds_deep_modules_only_for_its_input(self):
        lint = prepush.zig_build_check(shutil.which("zig"), [], "deep-modules")
        cases = {
            "src/store.zig": True,
            "src/store/rsql.zig": True,
            "tests/ci/deep_modules.allow": True,
            "tests/ci/deep_modules/Lints.zig": True,
            "build/deep_modules.zig": True,
            "build.zig": True,
            "build/unit.zig": False,
            "tests/ci/prepush.py": False,
            "tests/integration/activity_integration.py": False,
            "docs/example.md": False,
        }
        for path, runs in cases.items():
            for mode in ("default", "quick", "full"):
                with self.subTest(path=path, mode=mode):
                    self.file(path)
                    planned = list(prepush.checks([path], AVAILABLE, "BASE", mode))
                    commands = dict(planned)
                    self.assertEqual(commands.get("deep-modules"), lint if runs else None)
                    builds = [command for _, command in planned
                              if isinstance(command, list) and command[:2] == ["zig", "build"]]
                    built = runs and not isinstance(lint, prepush.Skipped)
                    if mode != "full":
                        self.assertEqual(builds, [lint] if built else [])
                    else:
                        self.assertEqual(sum("deep-modules" in command for command in builds), int(built))

    def test_deep_modules_is_skipped_without_zig_or_a_local_copy_of_each_pinned_package(self):
        self.file("build.zig.zon", """.{
    .dependencies = .{
        .near = .{ .url = "u", .hash = "near-1" },
        .far = .{ .url = "u", .hash = "far-1" },
        .optional = .{ .url = "u", .hash = "optional-1", .lazy = true },
    },
}""")
        home = self.root / "home"
        cases = {
            "nothing fetched": ({}, (), ["near", "far"]),
            "local directory": ({}, ("zig-pkg/near-1/build.zig",), ["far"]),
            "local override": ({"ZIG_LOCAL_PKG_DIR": str(self.root / "pkg")}, ("pkg/near-1/x", "pkg/far-1/x"), []),
            "default cache": ({}, ("home/.cache/zig/p/near-1.tar.gz", "home/.cache/zig/p/far-1.tar.gz"), []),
            "XDG cache": ({"XDG_CACHE_HOME": str(self.root / "xdg")}, ("xdg/zig/p/near-1.tar.gz",), ["far"]),
            "cache override": ({"ZIG_GLOBAL_CACHE_DIR": str(self.root / "global")},
                               ("global/p/far-1.tar.gz",), ["near"]),
        }
        for name, (environ, files, missing) in cases.items():
            with self.subTest(name):
                for path in files:
                    self.file(path)
                self.assertEqual(prepush.missing_packages({"HOME": str(home), **environ}), missing)
                for path in files:
                    (self.root / path).unlink()
                    if path.endswith(("/build.zig", "/x")):
                        (self.root / path).parent.rmdir()
        self.assertEqual(prepush.zig_build_check("zig", [], "deep-modules")[:3], ["zig", "build", "deep-modules"])
        for zig, missing, texts in ((None, [], ["zig is not on PATH"]),
                                    ("zig", ["far"], ["far", "bash src/fetch_dependencies.sh"])):
            with self.subTest(zig=zig, missing=missing):
                skipped = prepush.zig_build_check(zig, missing, "deep-modules")
                self.assertIsInstance(skipped, prepush.Skipped)
                self.assertTrue(skipped.reason.endswith("PR CI runs it"))
                for text in texts:
                    self.assertIn(text, skipped.reason)

    def test_a_source_edit_without_zig_skips_each_zig_command_and_keeps_the_python_checks(self):
        self.file("src/store.zig")
        with_zig, without = (dict(prepush.checks(["src/store.zig"], AVAILABLE, "BASE", which=lambda _: found))
                             for found in ("zig", None))
        self.assertEqual(list(without), list(with_zig))
        for name in ("zig fmt", "deep-modules"):
            self.assertIn("zig is not on PATH", without[name].reason)
        python = {name: command for name, command in with_zig.items()
                  if name not in ("zig fmt", "deep-modules", "hosted acceptance")}
        self.assertTrue({"whitespace", "flake sources", "comments", "tests/ci: test_store_conformance.py"} <= python.keys())
        for name, command in python.items():
            self.assertEqual(without[name], command)
            self.assertNotIn("zig", command)

    def test_store_boundary_scans_outside_store_keep_conformance_focused(self):
        boundary = "tests/ci: test_store_engine_boundary.py"
        conformance = "tests/ci: test_store_conformance.py"
        for path in ("src/server.zig", "src/ui/probe.sql"):
            with self.subTest(path=path):
                commands = self.commands([path])
                self.assertNotIn(conformance, commands)
                self.assertIn("FormatWriteTest.test_format_writers_match_the_shrink_only_ratchet", commands[boundary])
                baseline = "BaselineReferenceTest.test_baseline_references_match_the_shrink_only_ratchet"
                self.assertEqual(baseline in commands[boundary], path.endswith(".zig"))
        for path in ("src/store/domain/probe.zig", "tests/ci/caller_errors.py", "tests/ci/import_architecture.py"):
            with self.subTest(path=path):
                self.assertNotIn("-k", self.commands([path])[boundary])
        self.assertNotIn(boundary, self.commands(["docs/example.md"]))

    def test_edits_select_the_tree_checks_that_read_them(self):
        locality = ("test_host_start_locality.py", "*")
        temporary = ("test_harness_contracts.py", "TemporaryDirectoryTest")
        live = ("test_prepush.py",
                "PrepushTest.test_full_runs_a_live_need_only_through_its_own_root_and_skips_every_other")
        graph = {("test_selection.py", f"SelectionTest.{name}") for name in (
            "test_bash_lifecycle_values_keep_portable_checks",
            "test_every_functional_core_selects_the_boundary_check",
            "test_native_conformance_dependencies_keep_live_mysql",
            "test_registered_cores_reach_only_unit_roots_unless_a_fixture_names_them",
            "test_store_code_imports_no_protocol",
            "test_store_tests_reach_no_client_reply_decoder",
            "test_store_tests_reach_no_store_caller",
            "test_unit_roots_follow_store_imports")}
        duplicates = ("test_selection.py", "SelectionTest.test_ci_test_methods_cannot_silently_replace_another_check")
        imported = ("test_selection.py",
                    "SelectionTest.test_each_policy_self_check_is_selected_by_every_module_it_imports")
        policy = {duplicates, imported}
        stdin = ("test_harness_contracts.py", "ChildInputTest.test_no_fixture_closes_a_child_stdin_itself")
        imports = ("test_harness_contracts.py", "FixtureImportTest.test_no_fixture_module_imports_another")
        entry = ("test_harness_contracts.py",
                 "FixtureEntryTest.test_every_fixture_entry_refuses_root_before_it_starts")
        every = {locality, temporary, live, stdin, imports, entry, *graph, *policy}
        sources = {locality, temporary, live, *graph}
        fixtures = {stdin, imports, entry}
        cases = {
            "src/server.zig": sources,
            "src/server_execution.zig": sources,
            "src/store/wire/mysql_connection.zig": sources,
            "tests/ci/select_tests.py": {live, *graph, *policy},
            "tests/ci/build_files.py": {live, *graph, *policy},
            "build/unit.zig": {live, imports, *graph},
            "tests/ci/pr_shape.py": policy,
            "tests/integration/new_integration.py": {*fixtures, imported},
            "tests/integration/new_integration.sh": fixtures,
            "tests/qualification/direct-pty/run.py": {imports, entry},
            "research/probe.py": {imports},
            ".claude/skills/verify-rui/scripts/verify-rui": {imported},
            "docs/example.md": set(),
        }
        for path, expected in cases.items():
            with self.subTest(path=path):
                selected = {(module, test) for module, tests in prepush.policy_tests([path]).items() for test in tests}
                self.assertEqual(selected & every, expected)

    def test_comment_lint_runs_for_its_inputs(self):
        comments_command = [sys.executable, "-B", "tests/ci/comments.py", "--base", "BASE"]
        for path in ("tests/ci/comments.allow", "tests/ci/comment_lex.py", "tests/ci/comment_rule.py"):
            with self.subTest(path=path):
                self.file(path)
                commands = dict(prepush.checks([path], AVAILABLE, "BASE", "quick"))
                self.assertEqual(commands["comments"], comments_command)
        with self.subTest(path="src/store.zig"):
            self.file("src/store.zig")
            commands = dict(prepush.checks(["src/store.zig"], AVAILABLE, "BASE", "quick"))
            self.assertEqual(commands["comments"], comments_command + ["src/store.zig"])
        with self.subTest(path="src/store.zig with a lint input"):
            self.file("src/store.zig")
            self.file("tests/ci/comment_lex.py")
            commands = dict(prepush.checks(["src/store.zig", "tests/ci/comment_lex.py"], AVAILABLE, "BASE", "quick"))
            self.assertEqual(commands["comments"], comments_command)
        with self.subTest(path="deleted in-scope file"):
            commands = dict(prepush.checks(["src/gone.zig"], AVAILABLE, "BASE", "quick"))
            self.assertEqual(commands["comments"], comments_command + ["src/gone.zig"])
        self.assertNotIn("comments", self.commands(["docs/example.md"]))
        policy = (Path(__file__).resolve().parents[2] / ".github/actions/policy/checks.sh").read_text()
        self.assertIn(" python3 -B tests/ci/comments.py\n", policy)

    def test_trusted_main_alone_runs_each_gate_and_its_tests(self):
        commands = self.commands(["tests/ci/trusted_main.py"])
        for gate in ("caller errors", "flake sources", "client locality", "deep-modules allowance", "loop debt", "comments"):
            with self.subTest(gate=gate):
                self.assertIn(gate, commands)
                module = Path(commands[gate][2]).stem
                self.assertIn(f"tests/ci: test_{module}.py", commands)
        self.assertEqual(commands["comments"][3:], ["--base", "BASE"])
        self.assertIn("schema rules", commands)
        for module in ("unit_reach", "schema_rules", "store_schema_version"):
            self.assertIn(f"tests/ci: test_{module}.py", commands)

    def test_sleep_policy_selects_the_moved_owner(self):
        for path in ("src/store/creator_tests.zig", "tests/integration/host_process.py"):
            with self.subTest(path=path):
                checks = prepush.policy_tests([path])
                self.assertIn("SleepOrderingTest.test_tree_matches_the_shrink_only_allowlist",
                              checks["test_flake_sources.py"])
                self.assertNotIn("SleepOrderingTest.test_tree_matches_the_shrink_only_allowlist",
                                 checks.get("test_harness_contracts.py", set()))

    def test_flake_sources_run_for_scanned_inputs_and_deletions(self):
        for path in ("src/example.zig", "build.zig", "tests/integration/example.py", "clients/ts/test/example.test.ts",
                     "tests/ci/flake_sources.json", "tests/ci/flake_sources.py"):
            with self.subTest(path=path):
                commands = dict(prepush.checks([path], AVAILABLE, "BASE", "quick"))
                self.assertEqual(commands["flake sources"],
                                 [sys.executable, "-B", "tests/ci/flake_sources.py"])
        self.assertNotIn("flake sources", self.commands(["docs/example.md"]))
        policy = (Path(__file__).resolve().parents[2] / ".github/actions/policy/checks.sh").read_text()
        self.assertIn(" python3 -B tests/ci/flake_sources.py\n", policy)

    def test_deleted_files_select_owner_checks_not_file_tools(self):
        commands = self.commands(["src/cli_args.zig"], deleted=["src/cli_args.zig"])
        self.assertIn("caller errors", commands)
        self.assertNotIn("zig fmt", commands)

    def test_explicit_policy_routes_name_existing_test_modules_and_filters(self):
        for _, tests in prepush.SOURCE_POLICY:
            for module, pattern in tests:
                with self.subTest(module=module, pattern=pattern):
                    tree = ast.parse((ROOT / "tests/ci" / module).read_text())
                    methods = [f"{node.name}.{child.name}" for node in tree.body if isinstance(node, ast.ClassDef)
                               for child in node.body if isinstance(child, ast.FunctionDef) and child.name.startswith("test_")]
                    self.assertTrue(methods)
                    if pattern != "*":
                        self.assertTrue(any(pattern in method for method in methods))

    def test_the_unfiltered_unit_compile_is_ci_unit_producer_command(self):
        import build_artifact
        with patch.dict(os.environ, {"RUNNER_TEMP": str(self.root), "GITHUB_EVENT_NAME": "push"}), \
                patch.object(build_artifact, "compile_command", wraps=build_artifact.compile_command) as command, \
                patch.object(build_artifact.subprocess, "run") as run:
            build_artifact.build(["test"], "unit")
            command.assert_called_once_with(["test"], "unit", pr_mode=False)
            ci = run.call_args.args[0]
            command.reset_mock()
            local = prepush.unit_compile()
            command.assert_called_once_with(["test"], "unit", jobs=1)
        without_jobs = lambda args: [arg for arg in args if not arg.startswith("-j")]
        self.assertEqual(without_jobs(local[:-2]), without_jobs(ci[:ci.index("--prefix")]))
        self.assertEqual([arg for arg in local if arg.startswith("-j")], ["-j1"])
        self.assertNotIn("-Dtest-filter", " ".join(local))

    def test_local_unit_compile_keeps_llvm_even_in_a_pr_environment(self):
        with patch.dict(os.environ, GITHUB_EVENT_NAME="pull_request"):
            self.assertNotIn("-Dpr-ci=true", prepush.unit_compile())


    def test_full_adds_the_unit_compile_and_live_mysql_only_with_a_server(self):
        paths = ["src/store/rsql.zig"]
        default = self.commands(paths)
        without = self.full_plan(paths, 1000)
        with_server = self.full_plan(paths, 1000, mysql=True)
        for full in (without, with_server):
            focused = {name for name in default if name.startswith("tests/ci:")}
            self.assertEqual(set(full) - set(default), {"tests/ci (CI policy suite)", "generated files", "development selection", "macOS type check", "unfiltered unit compile", "live MySQL"})
            self.assertEqual(set(default) - set(full), focused)
            self.assertEqual({name: full[name] for name in default if name not in focused},
                             {name: command for name, command in default.items() if name not in focused})
            self.assertEqual(full["unfiltered unit compile"], prepush.unit_compile())
        self.assertEqual(with_server["live MySQL"], ["env", "RUI_TEST_REQUIRE_ENGINES=mysql", "zig", "build", "test-store", "--summary", "line"])
        self.assertIsInstance(without["live MySQL"], prepush.Skipped)
        self.assertIn("RUI_TEST_MYSQL_SOCKET", without["live MySQL"].reason)
        self.assertTrue(without["live MySQL"].reason.endswith("so CI runs test-store"))

    def test_full_runs_a_live_need_only_through_its_own_root_and_skips_every_other(self):
        no_root = "no target runs only these tests"
        cases = {
            "src/request_encoding.zig": (None, None),
            "src/store/rsql.zig": (["test-store"], None),
            "src/store/mysql.zig": (["test-store"], None),
            "src/store/Store.zig": (["test-store"], None),
            "tests/integration/settings_integration.py": (["settings-integration"], None),
            "src/host_start.zig": (["settings-integration"], None),
            "src/find_tools_tests.zig": (None, [no_root]),
            "src/read_transcript.zig": (None, [no_root]),
            "src/store/wire/mysql_connection.zig": (["test-store"], ["(mysql-wire-integration)"]),
        }
        for path, (live, left) in cases.items():
            with self.subTest(path=path):
                self.file(path)
                full = self.full_plan([path], 1000, mysql=True)
                command = full.get("live MySQL")
                self.assertEqual(command and command[4:-2], live)
                skipped = full.get("live, CI only")
                if left is None:
                    self.assertIsNone(skipped)
                else:
                    self.assertIsInstance(skipped, prepush.Skipped, "recorded as skipped, never as passed")
                    self.assertTrue(skipped.reason.endswith("CI runs it"))
                    for text in left:
                        self.assertIn(text, skipped.reason)
                default = dict(prepush.checks([path], AVAILABLE, "BASE"))
                self.assertFalse({"live MySQL", "live, CI only"} & set(default))

    def test_the_live_mysql_step_never_runs_a_whole_suite(self):
        candidates = {path for patterns, *_ in select_tests.LIVE_RULES for path in patterns if "*" not in path and not path.startswith("!")}
        candidates |= {"src/store/rsql.zig", "src/store/Store.zig", "src/store/schema.zig", "src/store.zig"}
        candidates |= select_tests.tree_graph().live_conformance
        for path in sorted(candidates):
            with self.subTest(path=path):
                self.file(path)
                command = dict(prepush.checks([path], AVAILABLE, "BASE", "full", mysql=True)).get("live MySQL")
                if command:
                    self.assertFalse(set(command) & {"test", "test-native", "check", "check-full"}, command)
                    self.assertFalse(any(word.startswith("-Dtest-filter") for word in command))

    def test_only_a_zig_source_edit_loads_the_reach_map_and_an_unknown_map_plans_without_one(self):
        def unreachable():
            raise AssertionError("loaded the reach map for an edit outside src/*.zig")

        self.assertIsNone(prepush.reach_map(["AGENTS.md", "tests/ci/prepush.py", "src/c/shim.c"], unreachable))
        self.assertEqual(prepush.reach_map(["src/Store.zig"], lambda: {"fixtures": {}}), {"fixtures": {}})
        with redirect_stderr(io.StringIO()) as error:
            self.assertIsNone(prepush.reach_map(["src/Store.zig"], lambda: prepush.fixture_reach.UNKNOWN))
        self.assertIn("no fixture reach map", error.getvalue())

    def test_mysql_is_reachable_only_through_a_listening_named_socket_with_a_password(self):
        path = str(self.root / "m.sock")
        environ = {"RUI_TEST_MYSQL_SOCKET": path, "RUI_TEST_MYSQL_ROOT_PASSWORD": "pw"}
        self.assertFalse(prepush.mysql_reachable(environ), "nothing listens")
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(path)
            server.listen()
            self.assertTrue(prepush.mysql_reachable(environ))
            self.assertFalse(prepush.mysql_reachable({"RUI_TEST_MYSQL_SOCKET": path}))
            self.assertFalse(prepush.mysql_reachable({}))

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.root), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                              check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, path, text, message):
        self.file(path, text)
        self.git("add", "-A")
        self.git("commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def receipt_repository(self):
        self.git("init", "-q")
        self.commit("a", "1\n", "root")
        return self.git("rev-parse", "HEAD^{tree}")

    def run_checks(self, *commands, base="BASE"):
        with redirect_stdout(io.StringIO()):
            return prepush.run([(f"check {index}", command) for index, command in enumerate(commands)], "default", base)

    def test_a_receipt_covers_only_its_clean_tree_with_every_command_passed(self):
        tree = self.receipt_repository()
        results = self.run_checks(["true"], prepush.Skipped("no server"))
        self.assertEqual(results, [{"name": "check 0", "command": ["true"], "exit": 0}, {"name": "check 1", "skipped": "no server"}])
        receipt = prepush.read_receipt()
        self.assertEqual((receipt["tree"], receipt["base"], receipt["mode"]), (tree, "BASE", "default"))
        self.assertTrue(prepush.receipt_path().is_relative_to((self.root / ".git").resolve()), "untracked, per checkout")
        self.assertTrue(prepush.receipt_covers(receipt, [(tree, "BASE"), (tree, "BASE")]), "same tree")
        self.assertFalse(prepush.receipt_covers(receipt, [(tree, "OTHER")]), "same tree checked against another merge base")
        changed = self.commit("a", "2\n", "change")
        self.assertFalse(prepush.receipt_covers(receipt, [(self.git("rev-parse", f"{changed}^{{tree}}"), "BASE")]), "changed tree")
        self.assertFalse(prepush.receipt_covers(receipt, [(tree, "BASE"), (self.git("rev-parse", "HEAD^{tree}"), "BASE")]),
                         "one of two pushed trees changed")
        head = (self.git("rev-parse", "HEAD^{tree}"), "BASE")

        self.run_checks(["true"], ["false"])
        self.assertFalse(prepush.receipt_covers(prepush.read_receipt(), [head]), "a failed command")
        for commands in ((), (prepush.Skipped("no server"),)):
            with self.subTest(commands=commands):
                self.run_checks(*commands)
                self.assertFalse(prepush.receipt_covers(prepush.read_receipt(), [head]), "a run that ran nothing passes nothing")

    def test_a_dirty_working_tree_never_yields_a_receipt_matching_head(self):
        tree = self.receipt_repository()
        for dirty in (lambda: self.file("a", "edited\n"), lambda: self.file("untracked", "new\n")):
            with self.subTest():
                dirty()
                self.run_checks(["true"])
                self.assertIsNone(prepush.read_receipt()["tree"])
                self.assertFalse(prepush.receipt_covers(prepush.read_receipt(), [(tree, "BASE")]))
                self.git("checkout", "-q", "--", ".")
                self.git("clean", "-qfd")
        self.run_checks(["sh", "-c", "echo changed > a"])
        self.assertFalse(prepush.receipt_covers(prepush.read_receipt(), [(tree, "BASE")]), "a check that dirtied the tree")
        self.git("checkout", "-q", "--", ".")
        self.run_checks(["true"])
        self.assertTrue(prepush.receipt_covers(prepush.read_receipt(), [(tree, "BASE")]))

    def test_an_incomplete_status_cannot_certify_a_prepush_receipt(self):
        tree = self.receipt_repository()
        self.run_checks(["true"])
        self.assertTrue(prepush.receipt_covers(prepush.read_receipt(), [(tree, "BASE")]))
        self.file("private/untracked")
        directory = self.root / "private"
        self.addCleanup(directory.chmod, directory.stat().st_mode)
        directory.chmod(0o111)
        if os.access(directory, os.R_OK):
            self.skipTest("requires directory read restrictions")
        with self.assertRaisesRegex(subprocess.SubprocessError, "private"):
            self.run_checks(["true"])
        self.assertFalse(prepush.receipt_covers(prepush.read_receipt(), [(tree, "BASE")]))

    def test_failed_rerun_with_incomplete_final_status_forces_the_next_push_to_run(self):
        self.git("init", "-q", "-b", "main")
        base = self.commit("note.md", "base\n", "base")
        self.git("switch", "-qc", "feature")
        self.commit("note.md", "change\n", "change")
        key = (self.git("rev-parse", "HEAD^{tree}"), base)
        self.run_checks(["true"], base=base)
        self.assertTrue(prepush.receipt_covers(prepush.read_receipt(), [key]))

        excludes = self.root / ".git" / "excludes"
        self.git("config", "core.excludesFile", str(excludes))
        with self.assertRaisesRegex(subprocess.SubprocessError, "excludes"):
            self.run_checks(["sh", "-c", "ln -s excludes .git/excludes; exit 1"], base=base)
        excludes.unlink()
        receipt = prepush.read_receipt()
        self.assertIsNone(receipt["tree"])
        self.assertEqual(receipt["results"][0]["exit"], 1)
        self.assertFalse(prepush.receipt_covers(receipt, [key]), "the next push runs its checks")

    def test_a_plan_cannot_certify_a_different_commit(self):
        self.receipt_repository()
        base = self.git("rev-parse", "HEAD")
        head = self.commit("b", "first", "first")
        self.commit("c", "second", "second")
        with self.assertRaises(SystemExit) as result:
            prepush.run([("first only", ["true"])], "default", base, planned_head=head)
        tree = self.git("rev-parse", "HEAD^{tree}")
        self.assertFalse(prepush.receipt_covers(prepush.read_receipt(), [(tree, base)]))
        self.assertNotEqual(result.exception.code, 0)

    def test_pushing_a_tree_with_a_passing_receipt_does_not_run_the_checks_again(self):
        self.git("init", "-q", "-b", "main")
        self.commit("a", "1\n", "root")
        self.git("checkout", "-qb", "feature")
        head = self.commit("b", "1\n", "feature")
        tree = self.git("rev-parse", "HEAD^{tree}")
        planned = patch.object(prepush, "checks", side_effect=lambda paths, *_: iter([("probe", ["true"])] if paths else [])).start()

        def run(*argv, pushed=None):
            environ = {"RUI_PREPUSH_PUSHED": f" {pushed}"} if pushed else {}
            with patch("sys.argv", ["prepush.py", *argv]), patch.dict(os.environ, environ), contextlib.chdir(self.root), \
                    redirect_stdout(io.StringIO()) as output, self.assertRaises(SystemExit) as result:
                prepush.main()
            return result.exception.code, output.getvalue()

        def push(sha):
            before = planned.call_count
            code, output = run("--quick", "--base", "main", pushed=sha)
            self.assertEqual(code, 0)
            return planned.call_count > before, output

        self.assertEqual(run("--base", "HEAD")[0], 0)
        self.assertEqual(prepush.read_receipt()["results"], [], "the diff against HEAD is empty")
        self.assertTrue(push(head)[0], "a receipt against another base, which ran nothing, does not cover the push")
        ran, output = push(head)
        self.assertFalse(ran, "the same tree and base again: nothing runs")
        self.assertIn(f"run on tree {tree} against {self.git('merge-base', 'HEAD', 'main')} passed", output)
        self.commit("a", "2\n", "change")
        self.assertFalse(push(head)[0], "pushing the old commit still matches its tree and base")
        self.assertTrue(push(self.git("rev-parse", "HEAD"))[0], "a new tree runs the checks")
        self.git("checkout", "-q", "--orphan", "unrelated")
        orphan = self.commit("c", "1\n", "no history shared with main")
        self.git("checkout", "-q", "feature")
        self.assertIsNone(prepush.pushed_key(orphan, "main"))
        code, _ = run("--quick", "--base", "main", pushed=orphan)
        self.assertIn("whose HEAD is the pushed commit", code, "an uncovered commit other than HEAD is refused, not judged by HEAD's tree")

    def test_a_failed_whitespace_check_reports_git_errors_without_editing_files(self):
        self.git("init", "-q")
        self.file("a.md", "original\n")
        base = self.commit("z.md", "original\n", "base")
        self.file("a.md", "changed  \n")
        self.commit("z.md", "unreadable\n", "change")
        missing = self.git("rev-parse", "HEAD:z.md")
        (self.root / ".git/objects" / missing[:2] / missing[2:]).unlink()
        for ref, diagnostic in (("missing-base", "missing-base"), (base, missing)):
            with self.subTest(ref=ref), redirect_stderr(io.StringIO()) as error:
                self.assertNotEqual(prepush.fix_whitespace(ref), 0)
                self.assertEqual((self.root / "a.md").read_text(), "changed  \n")
                self.assertIn(diagnostic, error.getvalue())

    def test_whitespace_in_committed_lines_is_fixed_in_the_working_tree_and_still_fails(self):
        self.git("init", "-q")
        self.file("clean.zig", "const a = 1;\n")
        self.file("lines.zig", "const a = 1;\n")
        self.file("probe.patch", "context\n")
        self.file("edited.md", "one\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        base = self.git("rev-parse", "HEAD")
        self.assertEqual(prepush.fix_whitespace(base), 0)
        self.file("lines.zig", "const a = 1;  \nconst b = 2;\t\nconst c = 3; // keep  inner spaces\n\n\n")
        self.file("probe.patch", "context\n+added \n")
        self.file("edited.md", "one\ntwo \n")
        self.git("add", "-A")
        self.git("commit", "-qm", "whitespace")
        self.file("edited.md", "zero\none\ntwo \n")
        with redirect_stdout(io.StringIO()) as output:
            self.assertEqual(prepush.fix_whitespace(base), 1)
        self.assertEqual((self.root / "lines.zig").read_text(),
                         "const a = 1;\nconst b = 2;\nconst c = 3; // keep  inner spaces\n")
        self.assertEqual((self.root / "probe.patch").read_text(), "context\n+added \n")
        self.assertEqual((self.root / "edited.md").read_text(), "zero\none\ntwo \n")
        self.assertIn("Fixed whitespace in the working tree of lines.zig:", output.getvalue())
        self.git("commit", "-qam", "fixed")
        self.file("probe.patch", "context\n")
        self.file("edited.md", "one\n")
        self.git("commit", "-qam", "reverted")
        self.assertEqual(prepush.fix_whitespace(base), 0)

    def test_a_hook_run_leaves_the_pushing_repository_before_its_checks_start_git(self):
        self.git("init", "-q")
        pushing = self.root / "pushing"
        subprocess.run(["git", "init", "-q", str(pushing)], check=True)
        hook = {"GIT_DIR": str(pushing / ".git"), "GIT_WORK_TREE": str(pushing), "GIT_INDEX_FILE": str(pushing / ".git/index")}
        with patch.dict(os.environ, hook):
            self.assertEqual(Path(self.git("rev-parse", "--absolute-git-dir")), (pushing / ".git").resolve(),
                             "git -C does not outrank a hook's repository")
            prepush.leave_hook_repository()
            self.assertEqual(Path(self.git("rev-parse", "--absolute-git-dir")), (self.root / ".git").resolve())

    def installed_hook(self):
        self.git("init", "-q")
        hooks = self.root / "hooks"
        self.git("config", "core.hooksPath", str(hooks))
        with redirect_stdout(io.StringIO()):
            prepush.install_hook()
        return hooks / "pre-push"

    def run_hook(self, hook, *local_shas, env=None):
        rows = "".join(f"refs/heads/x {sha} refs/heads/x {'0' * 40}\n" for sha in local_shas)
        return subprocess.run([hook, "origin", "url"], cwd=self.root, env=env, input=rows, text=True, capture_output=True)

    def test_installed_hook_needs_a_checkout_only_for_nondeletions(self):
        hook = self.installed_hook()
        update, deletion = "a" * 40, "0" * 40
        absent = self.run_hook(hook, update)
        self.assertEqual(absent.returncode, 0, "a checkout without prepush.py needs no checks")

        broken = dict(os.environ, GIT_DIR=str(self.root / "missing"))
        lookup = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=self.root, env=broken,
                                text=True, capture_output=True)
        self.assertNotEqual(lookup.returncode, 0)
        for refs in ((update,), (deletion, update)):
            with self.subTest(refs=refs):
                failed = self.run_hook(hook, *refs, env=broken)
                self.assertEqual((failed.returncode, failed.stderr), (lookup.returncode, lookup.stderr))
        skipped = self.run_hook(hook, deletion, env=broken)
        self.assertEqual((skipped.returncode, skipped.stderr), (0, ""))

    def test_installed_hook_runs_quick_checks_for_each_push_but_not_a_deletion(self):
        hook = self.installed_hook()
        self.file("tests/ci/prepush.py", "import os, pathlib, sys\n"
                  "pathlib.Path(__file__).with_name('ran').write_text(' '.join(sys.argv[1:]) + ':' + os.environ['RUI_PREPUSH_PUSHED'])\n")
        ran = self.root / "tests/ci/ran"

        def push(*local_shas):
            ran.unlink(missing_ok=True)
            self.run_hook(hook, *local_shas).check_returncode()
            return ran.read_text() if ran.exists() else None

        self.assertEqual(push("a" * 40), f"--quick: {'a' * 40}", "an older prepush.py sees only --quick")
        self.assertEqual(push("a" * 40, "0" * 40, "b" * 40), f"--quick: {'a' * 40} {'b' * 40}")
        self.assertIsNone(push("0" * 40), "deleting a remote branch pushes nothing to check")

    def test_hook_installer_upgrades_only_known_rui_hooks(self):
        hook = self.installed_hook()
        for previous in prepush.PREVIOUS_HOOKS:
            hook.write_text(previous)
            with redirect_stdout(io.StringIO()):
                prepush.install_hook()
            self.assertEqual(hook.read_text(), prepush.HOOK, "an earlier Rui hook is upgraded")
        hook.write_text("#!/bin/sh\nexit 0\n")
        with self.assertRaises(SystemExit):
            prepush.install_hook()
        self.assertEqual(hook.read_text(), "#!/bin/sh\nexit 0\n", "another hook is never replaced")

    def test_cached_feedback_retains_ci_deferrals_without_an_executed_pass(self):
        tree = self.receipt_repository()
        self.run_checks(["true"], prepush.Skipped("upgrade-integration needs an exclusive ordinary hosted runner UID"))
        receipt = prepush.read_receipt()
        self.assertEqual(receipt["scope"], "local-feedback")
        self.assertNotIn("exit", receipt["results"][1])
        head = self.git("rev-parse", "HEAD")
        with patch("sys.argv", ["prepush.py", "--quick"]), \
                patch.dict(os.environ, {prepush.PUSHED: head}), \
                patch.object(prepush, "pushed_key", return_value=(tree, "BASE")), \
                patch.object(prepush, "checks", side_effect=AssertionError("reran cached feedback")), \
                redirect_stdout(io.StringIO()) as output, self.assertRaises(SystemExit) as result:
            prepush.main()
        self.assertEqual(result.exception.code, 0)
        self.assertIn("Hosted acceptance was not evaluated", output.getvalue())
        self.assertIn("upgrade-integration needs an exclusive ordinary hosted runner UID", output.getvalue())

    def test_uid_global_upgrade_is_deferred_in_every_local_mode(self):
        self.file("src/upgrade.zig")
        for mode in ("default", "quick", "full"):
            with self.subTest(mode=mode):
                commands = dict(prepush.checks(["src/upgrade.zig"], AVAILABLE, "BASE", mode))
                for command in commands.values():
                    if not isinstance(command, prepush.Skipped):
                        self.assertNotIn("upgrade-integration", command)
                self.assertIn("upgrade-integration", commands["hosted acceptance"].reason)
                self.assertIn("exclusive ordinary hosted runner UID", commands["hosted acceptance"].reason)

    def test_empty_diff_runs_nothing(self):
        self.assertEqual(self.commands([]), {})

    def test_plan_does_not_execute_checks(self):
        self.file("build.zig")
        with patch("sys.argv", ["prepush.py", "--plan"]), patch.object(prepush, "changed_paths", return_value=(["AGENTS.md"], "BASE")), patch.object(prepush.subprocess, "check_output", return_value="BASE\n"), patch.object(prepush.subprocess, "run") as run, redirect_stdout(io.StringIO()) as output:
            with self.assertRaises(SystemExit) as result:
                prepush.main()
        self.assertEqual(result.exception.code, 0)
        run.assert_not_called()
        plan = json.loads(output.getvalue())
        self.assertEqual(plan["base"], "BASE")
        self.assertEqual(plan["paths"], ["AGENTS.md"])
        self.assertEqual([check["name"] for check in plan["checks"]], ["whitespace"])

    def test_execution_runs_each_command_once_and_reports_failures(self):
        self.file("build.zig")
        checks = [("first", ["sh", "-c", "echo first >> calls; exit 1"]),
                  ("second", ["sh", "-c", "echo second >> calls"])]
        with patch("sys.argv", ["prepush.py"]), \
             patch.object(prepush, "changed_paths", return_value=(["file"], "BASE")), \
             patch.object(prepush, "git", return_value="BASE"), \
             patch.object(prepush, "checks", return_value=iter(checks)), \
             patch.object(prepush, "clean_tree", return_value=None), \
             patch.object(prepush, "receipt_path", return_value=self.root / "receipt"), \
             redirect_stdout(io.StringIO()) as output, self.assertRaises(SystemExit) as result:
            prepush.main()
        self.assertEqual(result.exception.code, 1)
        self.assertEqual((self.root / "calls").read_text().splitlines(), ["first", "second"])
        self.assertEqual(json.loads(output.getvalue().splitlines()[-1]), {"failed": ["first"], "skipped": []})
        self.assertEqual([result["exit"] for result in json.loads((self.root / "receipt").read_text())["results"]], [1, 0])


if __name__ == "__main__":
    unittest.main()
