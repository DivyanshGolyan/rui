import io
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import tarfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

import pr_shape
import select_tests
import screens_comment


ROOT = Path(__file__).resolve().parents[2]
GOAL = "Goal: #123 Explain the intended change\n"
SKETCH = "## Summary\n```text\nInput -> Owner\n```\n"


def refusal(paths, body, **kwargs):
    return pr_shape.refusal(paths, GOAL + body, **kwargs)


class GoalTest(unittest.TestCase):
    def test_goal_is_required_for_all_paths(self):
        cases = (
            ("Goal: #12 Support the workstream goal", True),
            ("Goal: https://github.com/owner/repo/issues/123 Support the workstream goal", True),
            ("Goal: Support the workstream goal", False),
            ("Goal: #12", False),
            ("Goal: #12 one two", False),
            ("Fixes #12 by restoring the launch binding", True),
            ("Fixes https://github.com/owner/repo/issues/123 by restoring the binding", True),
            ("Fixes #12", False),
            ("Fixes: #12 one two", False),
            ("Fixesx #12 Support the workstream goal", False),
            ("fixes #12 Support the workstream goal", False),
            ("Fixes #12 by restoring it\nGoal: #13 serves the workstream", True),
            ("<!-- Fixes #12 Support the workstream goal -->", False),
            ("No issue: Routine housekeeping", True),
            ("No issue:   ", False),
            ("```text\nGoal: #12 Support the workstream goal\n```", False),
            ("<!-- Goal: #12 Support the workstream goal -->", False),
            ("~~~\nNo issue: housekeeping\n~~~", False),
            ("<!--\nGoal: #12 Support the workstream goal", False),
            ("<!--\nNo issue: Routine housekeeping", False),
        )
        for paths in (["docs/guide.md"], ["src/cli.zig"]):
            for body, accepted in cases:
                with self.subTest(paths=paths, body=body):
                    reason = pr_shape.refusal(paths, body + "\n" + SKETCH)
                    self.assertEqual(reason is None, accepted, reason)


class VisibleTextTest(unittest.TestCase):
    def test_comment_and_fence_states_for_both_consumers(self):
        cases = (
            ("<!--\n{evidence}\n-->", False),
            ("<!--\n{evidence}", False),
            ("```text\n<!--\n```\n{evidence}", True),
            ("```text <!--\n```\n{evidence}", True),
            ("```text\n<!--\n{evidence}", False),
            ("<!--\n```\n-->\n{evidence}", True),
            ("<!-- hidden -->{evidence}<!-- hidden -->", True),
            ("<!-- first --><!-- second -->{evidence}", True),
            ("<!-- first -->{evidence}<!-- second -->", True),
            ("<!-- hidden -->```text <!--\n```\n{evidence}", True),
        )
        consumers = (
            (pr_shape.goal_present, "Goal: #12 Support the workstream goal"),
            (pr_shape.screen_evidence, "No screen change: visible reason"),
            (pr_shape.screen_evidence, "![screen](https://github.com/user-attachments/assets/123)"),
        )
        for template, expected in cases:
            for consumer, evidence in consumers:
                with self.subTest(template=template, evidence=evidence):
                    self.assertEqual(consumer(template.format(evidence=evidence)), expected)

    def test_text_around_multiple_comments_remains_visible(self):
        self.assertEqual(pr_shape.visible_lines("before<!-- one -->middle<!-- two -->after"),
                         ["beforemiddleafter"])
        self.assertEqual(pr_shape.visible_lines("before<!-- open\nclose -->after"),
                         ["before", "after"])


class PrShapeTest(unittest.TestCase):
    def assertRefused(self, paths, body):
        reason = refusal(paths, body)
        self.assertIsInstance(reason, str)
        self.assertIn("## Summary", reason)
        self.assertEqual(len(reason.splitlines()), 1)

    def test_body_refusals_explain_when_an_edit_retries_the_failed_jobs(self):
        sketch = refusal(["src/cli.zig"], "")
        self.assertIn("Add a fenced sketch under ## Summary in the PR body", sketch)
        for reason in (pr_shape.refusal([], ""), refusal([], "closes #42"), sketch, pr_shape.naming_refusal("")):
            with self.subTest(reason=reason):
                self.assertIn("draft", reason)
                self.assertIn("ready PR", reason)
                self.assertIn("run to finish", reason)
                self.assertIn("only if admission failed", reason)
                self.assertIn("plan", reason)
                self.assertIn("neutral", reason)
                self.assertIn("manually", reason)

    def test_only_the_statement_table_branch_edits_the_table(self):
        body = "No issue: regenerate.\n## Summary\n```\ntable\n```"
        self.assertIn("git checkout origin/main", refusal(["src/store/rsql_table.zig"], body))
        self.assertIn("git checkout origin/main",
                      refusal(["src/store/rsql_table.zig"], body, head_ref="claude/lane"))
        self.assertIsNone(refusal(["src/store/rsql_table.zig"], body, head_ref="statement-table/main"))

    def test_src_changes_need_sketch(self):
        for paths in (["src/cli.zig"], ["src/store/Store.zig"],
                      ["README.md", "src/cli.zig", "tests/ci/test_pr_shape.py"]):
            for body in ("", "Describe the change.", "Shape", "The sketch follows."):
                with self.subTest(paths=paths, body=body):
                    self.assertRefused(paths, body)

    def test_summary_sketch_replaces_a_separate_shape_heading(self):
        sketches = (
            "```text\nSign in\n├─ Browser → Explicit copy\n└─ API key → Connect\n```",
            "```\nsubmitForm\n  persistPrompt\n  launchAgent\n```",
            "~~~mermaid\nflowchart LR\n  Input --> Owner\n~~~",
            "````diff\n-old owner\n+shared owner\n````",
        )
        for sketch in sketches:
            for newline in ("\n", "\r\n"):
                body = ("## Summary\n\n" + sketch + "\n\n## Evidence\nBefore and after.\n\n"
                        "## Merge Danger\nTwo-way. Authentication.").replace("\n", newline)
                with self.subTest(sketch=sketch, newline=newline):
                    self.assertIsNone(refusal(["src/cli.zig"], body))

    def test_summary_needs_a_nonempty_closed_sketch_in_its_own_section(self):
        bodies = (
            "## Summary", "## Summary\nFixed the code.",
            "## Summary\n```text\n```", "## Summary\n```text\n  \n```",
            "## Summary\n```text\nInput -> Owner", "## Summary\n~~~text\nInput -> Owner\n```",
            "## Summary\nGeneric prose.\n## Evidence\n```text\nInput -> Owner\n```",
            "# Summary\n```text\nInput -> Owner\n```",
            "Summary\n```text\nInput -> Owner\n```",
            "```text\n## Summary\n```\n```text\nInput -> Owner\n```",
        )
        for body in bodies:
            with self.subTest(body=body):
                self.assertRefused(["src/cli.zig"], body)

    def test_indented_section_headings_end_summary_before_other_sketches(self):
        for indent in (" ", "  ", "   "):
            for level in ("#", "##"):
                body = ("## Summary\nGeneric prose only.\n" + indent + level
                        + " Evidence\n```text\nnot in Summary\n```\n## Merge Danger\nNone.")
                with self.subTest(indent=indent, level=level):
                    self.assertRefused(["src/cli.zig"], body)

    def test_non_src_changes_never_need_shape(self):
        for paths in ([], ["docs/agents/landing.md"], ["tests/ci/pr_shape.py"], ["build.zig"],
                      ["docs/agents/landing.md", "tests/ci/test_pr_shape.py", "build.zig"],
                      ["src"], ["src-other/cli.zig"], ["clients/ts/src/wire.ts"]):
            for body in ("", "Summary", "## Summary"):
                with self.subTest(paths=paths, body=body):
                    self.assertIsNone(refusal(paths, body))


class ClosingReferenceTest(unittest.TestCase):
    def test_only_the_goal_line_may_name_a_closing_reference(self):
        refused = (
            ("Failure before the fix: #2723's linux job", "fix: #2723"),
            ("Closes #5 as well", "Closes #5"),
            ("Context: fixed: owner/repo#7 was the cause", "fixed: owner/repo#7"),
            ("Also resolves https://github.com/owner/repo/issues/9 soon", "resolves https://github.com/owner/repo/issues/9"),
            ("Also closed https://github.com/owner/repo/pull/10 earlier", "closed https://github.com/owner/repo/pull/10"),
            ("Fixes #12 makes the thing finish, and fixes #9 too", "fixes #9"),
            ("- Fixes #12 makes the thing finish", "Fixes #12"),
            ("Fixes: #12 makes the thing finish", "Fixes: #12"),
            ("fixes #12 makes the thing finish", "fixes #12"),
            ("Resolve #4", "Resolve #4"),
        )
        allowed = (
            "Fixes #12 makes the thing finish",
            "Fixes https://github.com/owner/repo/issues/123 by restoring the binding",
            "fixture #3 is unchanged",
            "prefix #4 stays",
            "fix the #9 flake",
            "This change does not close anything here.",
        )
        for line, offending in refused:
            with self.subTest(line=line):
                reason = refusal(["docs/guide.md"], line + "\n")
                self.assertIsNotNone(reason)
                self.assertIn(offending, reason)
                self.assertIn("Reword it without the closing word", reason)
        for line in allowed:
            with self.subTest(line=line):
                self.assertIsNone(refusal(["docs/guide.md"], line + "\n"))

    def test_closing_words_in_fences_and_comments_follow_visible_lines(self):
        hidden = (
            "```text\nFailure before the fix: #2723's linux job\n```\n",
            "<!-- Closes #5 -->\n",
            "<!--\nFixes #12 makes the thing finish\n-->\n",
        )
        for body in hidden:
            with self.subTest(body=body):
                self.assertIsNone(refusal(["docs/guide.md"], body))


class ScreenEvidenceTest(unittest.TestCase):
    def test_ui_sketch_does_not_require_screens(self):
        self.assertIsNone(refusal(["src/overview_view.zig"], SKETCH))


    def test_ui_media_forms_and_exemption(self):
        for evidence in ("![Overview 140x40](https://github.com/user-attachments/assets/123)",
                         '  <img src="https://github.com/user-attachments/assets/123" alt="Overview">',
                         '<video src="https://github.com/user-attachments/assets/123"></video>',
                         "  ![Overview 140x40](https://github.com/user-attachments/assets/123)",
                         "No screen change: the refactor preserves all drawn cells.",
                         "No screen change: reason\r\n"):
            for path in ("src/overview_view.zig", "src/SessionScreen.zig",
                         ".claude/skills/verify-rui/scripts/frames.json"):
                with self.subTest(evidence=evidence, path=path):
                    self.assertTrue(pr_shape.screens_required([path]))
                    self.assertIsNone(pr_shape.screen_refusal(evidence))

    def test_ui_requires_visible_embed_or_nonempty_reason(self):
        for evidence in ("", "No screen change:", "No screen change:   ", "No screen change:\n",
                         "No screen change:\nthere is no reason on the line",
                         "[Overview](https://example.test/a.png)", "https://example.test/a.png",
                         "![Overview](https://example.test/a.png)",
                         '<img src="https://example.test/a.png">', '<video src="https://example.test/a.mp4">',
                         "https://github.com/user-attachments/assets/123",
                         "`![Overview](https://github.com/user-attachments/assets/123)`",
                         "Example: ![Overview](https://github.com/user-attachments/assets/123)",
                         "![Overview][screen]\n\n[screen]: https://github.com/user-attachments/assets/123",
                         "<!--\n![Overview](https://github.com/user-attachments/assets/123)\n-->",
                         "```md\n![Overview](https://github.com/user-attachments/assets/123)\n```",
                         "```\nNo screen change: hidden reason\n```",
                         "<!--\nNo screen change: hidden reason"):
            for path in ("src/overview_view.zig", ".claude/skills/verify-rui/scripts/frames.json"):
                with self.subTest(evidence=evidence, path=path):
                    self.assertTrue(pr_shape.screens_required([path]))
                    reason = pr_shape.screen_refusal(evidence)
                    self.assertIsInstance(reason, str)
                    self.assertIn("'Screens:' line", reason)

    def test_a_ui_pr_names_the_states_ci_captures(self):
        self.assertEqual(pr_shape.named_screens("Goal: x\nScreens: `overview`, settings-connections ,\n"),
                         ["overview", "settings-connections"])
        for body, named in (("Screens: overview", True), ("No screen change: docs only", True),
                            ("![Overview](https://github.com/user-attachments/assets/1)", True),
                            ("Screens:", False), ("<!--\nScreens: overview\n-->", False),
                            ("```\nScreens: overview\n```", False), ("", False)):
            with self.subTest(body=body):
                self.assertEqual(pr_shape.naming_refusal(body) is None, named)

    def test_non_ui_does_not_need_media(self):
        for path in ("src/server.zig", "src/store/Store.zig", "src/cli.zig", "docs/agents/landing.md"):
            with self.subTest(path=path):
                self.assertFalse(pr_shape.screens_required([path]))

    def test_repository_page_links_do_not_replace_embedded_media(self):
        for ref in ("a" * 40, "main", "pr-evidence"):
            for view in ("tree", "blob"):
                self.assertIsInstance(pr_shape.screen_refusal(
                    f"[Screens](https://github.com/owner/repo/{view}/{ref}/capture)"), str)

    def test_graph_classifies_transitive_ui_but_excludes_host_and_test_imports(self):
        graph = select_tests.tree_graph()
        self.assertIn("src/Overview.zig", graph.production["src/cli.zig"])
        paths = pr_shape.ui_paths(graph)
        for path in ("src/TerminalApp.zig", "src/Root.zig", "src/SessionScreen.zig", "src/Composer.zig",
                     "src/widgets/List.zig", "src/theme.zig", "src/overview_view.zig"):
            self.assertIn(path, paths)
        self.assertFalse(paths & graph.host)
        self.assertFalse(paths & graph.tests)
        graph = type("Graph", (), dict(production={"src/Overview.zig": {"src/new_screen.zig", "src/shared.zig"}},
                     host={"src/shared.zig"}, tests=set(), closure=staticmethod(select_tests.Graph.closure)))()
        self.assertEqual(pr_shape.ui_paths(graph), {"src/Overview.zig", "src/new_screen.zig"})

    def test_deleted_ui_paths_use_base_graph(self):
        with patch.object(pr_shape, "revision_ui_paths", return_value={"src/removed_screen.zig"}) as base:
            self.assertTrue(pr_shape.screens_required(["src/removed_screen.zig"], base="old"))
            base.assert_called_once_with("old")


    def test_base_archive_preserves_deleted_ui_edges_and_binary_embeds(self):
        archive = io.BytesIO()
        sources = {"src/Overview.zig": b'const view = @import("removed_screen.zig");\nconst old = @import("old");\n',
                   "src/removed_screen.zig": b'const image = @embedFile("image.bin");\n',
                   "src/image.bin": b"\xff\x80",
                   "src/old/old.zig": b"",
                   "src/logic_tests.zig": b"const cores = .{\n};\n",
                   "tests/ci/select_tests.py": b'OLD = "src/old/old.zig"\nMODULES = {"old": OLD}\nPACKAGES = {"std"}\n'}
        with tarfile.open(fileobj=archive, mode="w") as tree:
            for name, data in sources.items():
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                tree.addfile(entry, io.BytesIO(data))
        with patch("subprocess.check_output", return_value=archive.getvalue()):
            paths = pr_shape.revision_ui_paths.__wrapped__("deleted-ui-base")
        self.assertIn("src/removed_screen.zig", paths)
        self.assertIn("src/image.bin", paths)
        self.assertIn("src/old/old.zig", paths)


class PrShapeMainTest(unittest.TestCase):
    def setUp(self):
        base = patch.object(pr_shape, "revision_ui_paths", return_value=set())
        base.start()
        self.addCleanup(base.stop)

    def test_current_body_wins_and_failed_reads_fall_back(self):
        cases = (
            ("placeholder", {"body": SKETCH}, None, 0, "current PR body from GitHub"),
            (SKETCH, {"body": "placeholder"}, None, 1, "current PR body from GitHub"),
            (SKETCH, None, OSError("offline"), 0, "event payload body"),
            ("placeholder", None, OSError("offline"), 1, "event payload body"),
            (SKETCH, {"body": None}, None, 1, "current PR body from GitHub"),
        )
        for payload, live, failure, expected, source in cases:
            with self.subTest(payload=payload, live=live, failure=failure), \
                 patch.dict(os.environ, {"BASE": "base", "PR_BODY": GOAL + payload,
                                         "GITHUB_REPOSITORY": "owner/repo", "PR_NUMBER": "42"}, clear=True), \
                 patch.object(sys, "argv", ["pr_shape.py"]), \
                 patch.object(select_tests, "changed_paths", return_value=(["src/cli.zig"], "base")), \
                 patch.object(pr_shape, "github", return_value=({"body": GOAL + live["body"]} if live and live["body"] is not None else live), side_effect=failure) as api, \
                 redirect_stdout(io.StringIO()) as stdout, redirect_stderr(io.StringIO()):
                self.assertEqual(pr_shape.main(), expected)
                api.assert_called_once_with("GET", "repos/owner/repo/pulls/42")
                self.assertIn(source, stdout.getvalue())

    def test_argument_overrides_base_environment_and_body_stays_data(self):
        for body, expected in (("", 1), (SKETCH + "$(exit 99)", 0)):
            with self.subTest(body=body), \
                 patch.dict(os.environ, {"BASE": "environment-base", "PR_BODY": GOAL + body}, clear=True), \
                 patch.object(sys, "argv", ["pr_shape.py", "argument-base"]), \
                 patch.object(select_tests, "changed_paths", return_value=(["src/cli.zig"], "base")) as changed, \
                 redirect_stderr(io.StringIO()) as stderr:
                self.assertEqual(pr_shape.main(), expected)
                changed.assert_called_once_with("argument-base", "HEAD")
                if expected:
                    self.assertIn("## Summary", stderr.getvalue())
                    self.assertEqual(len(stderr.getvalue().splitlines()), 1)
                else:
                    self.assertEqual(stderr.getvalue(), "")

    def test_base_environment_and_missing_body(self):
        with patch.dict(os.environ, {"BASE": "environment-base"}, clear=True), \
             patch.object(sys, "argv", ["pr_shape.py"]), \
             patch.object(select_tests, "changed_paths", return_value=(["README.md"], "base")) as changed, \
             redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(pr_shape.main(), 1)
            changed.assert_called_once_with("environment-base", "HEAD")
            self.assertIn("Goal:", stderr.getvalue())

    def test_screens_mode_reads_live_body_without_diff(self):
        for body, expected in (("No screen change: unchanged", 0), ("", 1)):
            with self.subTest(body=body), patch.dict(os.environ, {"PR_BODY": "stale", "PR_NUMBER": "42", "GITHUB_REPOSITORY": "o/r"}, clear=True), \
                 patch.object(sys, "argv", ["pr_shape.py", "--screens"]), \
                 patch.object(pr_shape, "github", return_value={"body": body}), \
                 patch.object(select_tests, "changed_paths") as changed, \
                 redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(pr_shape.main(), expected)
                changed.assert_not_called()

    def test_screens_mode_accepts_only_current_bot_sticky_images_scr_4(self):
        self._screens_mode_accepts_rendered_screenshot_table()
        self._screens_mode_paginates_comments_and_fails_closed_on_api_error()
        head = "a" * 40
        marker = screens_comment.marker
        image = "| Overview | ![After](https://example.com/screen.png) |"
        cases = (
            ("github-actions[bot]", f"{marker(1, head)}\n{image}", 0),
            ("github-actions[bot]", f"{marker(1, 'b' * 40)}\n{image}", 1),
            ("github-actions[bot]", f"{marker(1, 'c' * 40)}\n{image}", 0),
            ("other-user", f"{marker(1, head)}\n{image}", 1),
            ("github-actions[bot]", f"{marker(1, head)}\nNo images", 1),
            ("github-actions[bot]", f"Head: `{head}`\n{image}", 1),
            ("github-actions[bot]", f"{marker(1, head)}\n<!-- {image} -->", 1),
        )
        for author, comment_body, expected in cases:
            def api(method, path):
                if "/pulls/" in path:
                    return {"body": "", "head": {"sha": head}}
                if "/compare/" in path:
                    linear = path.endswith(f"/compare/{'c' * 40}...{head}")
                    return {"status": "ahead" if linear else "diverged", "files": [{"filename": "tests/ci/x.py"}]}
                return [{"user": {"login": author}, "body": comment_body}]

            with self.subTest(author=author, body=comment_body), \
                 patch.dict(os.environ, {"PR_NUMBER": "42", "GITHUB_REPOSITORY": "o/r"}, clear=True), \
                 patch.object(sys, "argv", ["pr_shape.py", "--screens"]), \
                 patch.object(pr_shape, "github", side_effect=api), \
                 redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(pr_shape.main(), expected)

    def test_screens_from_an_earlier_head_stand_while_later_commits_touch_no_source(self):
        tests_only = [{"filename": "tests/integration/session_chrome_cases.py"}, {"filename": "README.md"}]
        cases = (
            ("ahead", tests_only, True),
            ("ahead", [*tests_only, {"filename": "src/Overview.zig"}], False),
            ("ahead", [{"filename": "src/cli.zig"}], False),
            ("ahead", [{"filename": "tests/ci/moved.py", "previous_filename": "src/Overview.zig"}], False),
            ("ahead", [{"filename": ".claude/skills/verify-rui/scripts/frames.json"}], False),
            ("diverged", tests_only, False),
            ("behind", tests_only, False),
            ("ahead", tests_only * 150, False),
            ("ahead", None, False),
        )
        for status, files, expected in cases:
            with self.subTest(status=status, files=(files or [])[:3]):
                self.assertEqual(pr_shape.screens_unchanged({"status": status, "files": files}), expected)

    def _screens_mode_accepts_rendered_screenshot_table(self):
        head = "a" * 40
        pair = {"name": "overview", "size": "140x40", "before": None,
                "after": {"files": {"png": "overview.png"}}}
        diff = {"changed": [], "new": [pair], "removed": [], "failed": [], "same_count": 0}
        body = screens_comment.render(diff, "o/r", 42, head, "123", "base")

        def api(method, path):
            if "/pulls/" in path:
                return {"body": "", "head": {"sha": head}}
            return [{"user": {"login": "github-actions[bot]"}, "body": body}]

        with patch.dict(os.environ, {"PR_NUMBER": "42", "GITHUB_REPOSITORY": "o/r"}, clear=True), \
             patch.object(sys, "argv", ["pr_shape.py", "--screens"]), \
             patch.object(pr_shape, "github", side_effect=api), \
             redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.assertEqual(pr_shape.main(), 0)

    def _screens_mode_paginates_comments_and_fails_closed_on_api_error(self):
        head = "a" * 40
        comment = {"user": {"login": "github-actions[bot]"}, "body":
                   f"{screens_comment.marker(1, head)}\n![After](https://example.com/a.png)"}
        for fail, expected in ((False, 0), (True, 1)):
            def api(method, path):
                if "/pulls/" in path:
                    return {"body": "", "head": {"sha": head}}
                if path.endswith("&page=1"):
                    return [{}] * 100
                if fail:
                    raise OSError("offline")
                return [comment]

            with self.subTest(fail=fail), \
                 patch.dict(os.environ, {"PR_NUMBER": "42", "GITHUB_REPOSITORY": "o/r"}, clear=True), \
                 patch.object(sys, "argv", ["pr_shape.py", "--screens"]), \
                 patch.object(pr_shape, "github", side_effect=api) as github, \
                 redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(pr_shape.main(), expected)
                self.assertTrue(any("page=2" in call.args[1] for call in github.call_args_list))

    def test_screens_mode_body_evidence_needs_no_comment_lookup(self):
        for body in ("No screen change: unchanged", "![screen](https://github.com/user-attachments/assets/123)"):
            with self.subTest(body=body), \
                 patch.dict(os.environ, {"PR_NUMBER": "42", "GITHUB_REPOSITORY": "o/r"}, clear=True), \
                 patch.object(sys, "argv", ["pr_shape.py", "--screens"]), \
                 patch.object(pr_shape, "github", return_value={"body": body}) as github, \
                 redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                self.assertEqual(pr_shape.main(), 0)
                github.assert_called_once_with("GET", "repos/o/r/pulls/42")

    def test_screens_mode_runs_with_only_ci_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copytree(ROOT / "tests/ci", root / "tests/ci", ignore=shutil.ignore_patterns("__pycache__"))
            env = {**os.environ, "PR_BODY": "No screen change: unchanged", "PR_NUMBER": "", "GITHUB_REPOSITORY": ""}
            result = subprocess.run([sys.executable, "tests/ci/pr_shape.py", "--screens"], cwd=root,
                                    env=env, capture_output=True, text=True, timeout=300)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_plan_emits_screen_classification(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / "output"
            for paths, expected in ((["src/overview_view.zig"], "true"), (["docs/a.md"], "false")):
                with self.subTest(paths=paths), patch.dict(os.environ, {"PR_BODY": GOAL + SKETCH, "GITHUB_OUTPUT": str(output)}, clear=True), \
                     patch.object(sys, "argv", ["pr_shape.py", "base"]), \
                     patch.object(select_tests, "changed_paths", return_value=(paths, "base")):
                    self.assertEqual(pr_shape.main(), 0)
                    self.assertEqual(output.read_text().splitlines()[-1], f"screens_required={expected}")

    def test_deleted_src_file_still_requires_sketch(self):
        with tempfile.TemporaryDirectory() as directory:
            def git(*args):
                return subprocess.check_output(["git", *args], cwd=directory, text=True).strip()

            def commit():
                git("add", "-A")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "fixture")
                return git("rev-parse", "HEAD")

            git("init", "-q")
            source = Path(directory) / "src/deleted.zig"
            source.parent.mkdir()
            source.write_text("// Deleted source.\n")
            (Path(directory) / "src/logic_tests.zig").write_text("const cores = .{\n};\n")
            integration = Path(directory) / "tests/integration"
            integration.mkdir(parents=True)
            (integration / "placeholder.txt").write_text("fixture\n")
            base = commit()
            source.unlink()
            commit()
            for body, expected in (("", 1), (SKETCH, 0)):
                with self.subTest(body=body):
                    result = subprocess.run([sys.executable, "-B", str(ROOT / "tests/ci/pr_shape.py")],
                                            cwd=directory, env={**os.environ, "BASE": base, "PR_BODY": GOAL + body},
                                            capture_output=True, text=True, timeout=300)
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertEqual(result.stdout, "")
                    if expected:
                        self.assertIn("## Summary", result.stderr)
                    else:
                        self.assertEqual(result.stderr, "")


if __name__ == "__main__":
    unittest.main()
