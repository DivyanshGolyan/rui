import argparse
import io
import json
import subprocess
import tempfile
from pathlib import Path
import unittest
from contextlib import chdir, redirect_stdout, redirect_stderr
from datetime import datetime, timezone
from unittest.mock import call, patch

import open_pr
import pr_shape
from git_command import git
from review_evidence import Verdict, review_outcomes
from test_pr_shape import GOAL


class OpenPrTest(unittest.TestCase):
    def pushed_checkout(self, branch="fix-x"):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(chdir(directory))
        git("init", "-q", "-b", branch)
        git("config", "user.name", "Test")
        git("config", "user.email", "test@example.invalid")
        git("commit", "--allow-empty", "-qm", "base")
        git("update-ref", f"refs/remotes/origin/{branch}", "HEAD")
        return git("rev-parse", "HEAD")

    def test_pr_writes_require_a_readable_clean_checkout(self):
        head = self.pushed_checkout()
        git("update-ref", "refs/remotes/origin/parent", "HEAD")
        git("config", "status.showUntrackedFiles", "no")
        body = Path(self.enterContext(tempfile.TemporaryDirectory())) / "body.md"
        body.write_text(GOAL)
        draft = {"number": 9, "draft": True, "body": GOAL, "head": {"sha": head}, "base": {"ref": "parent", "sha": head}}
        run = subprocess.run
        warning = "warning: could not open directory 'private/': Permission denied"

        def check(command, refusal=None, failed=None, *, change=None):
            verdicts = []

            def api(method, path, fields=()):
                if change and method == ("POST" if command == "review" else "GET"):
                    change()
                if method == "POST":
                    self.assertEqual(path, "repos/example/rui/issues/9/comments")
                    verdicts.append(dict(fields)["body"])
                    return
                self.assertEqual(method, "GET")
                return [draft] if "head=example:fix-x" in path else []

            def fault(args, **kwargs):
                if args[:2] == ["git", "status"] and failed == "warning":
                    return subprocess.CompletedProcess(args, 0, "", warning)
                if args[:2] == ["git", failed]:
                    return subprocess.CompletedProcess(args, 128, "", "checkout unavailable")
                return run(args, **kwargs)

            argv = ["open_pr.py", *command.split()]
            if command.startswith("open"):
                argv.extend(["--title", "Test", "--body-file", str(body), "--base", "parent"])
            if command == "review":
                argv.extend(["--reviewer", "Example", "--head", head, "--base", head])
            stdout, stderr = io.StringIO(), io.StringIO()
            with self.subTest(command=command, refusal=refusal, failed=failed, changed=change is not None), \
                 patch("sys.argv", argv), patch.object(subprocess, "run", fault), \
                 patch.object(open_pr, "origin_repo", return_value="example/rui"), \
                 patch.object(open_pr, "github", api), \
                 patch.object(open_pr, "gh", return_value='{"number": 9, "html_url": "url"}') as gh, \
                 redirect_stdout(stdout), redirect_stderr(stderr):
                code = open_pr.main()
                message = stderr.getvalue() if code else stdout.getvalue()
                self.assertEqual(len(verdicts), int(command == "review"))
                if verdicts:
                    self.assertIn(head, verdicts[0])
                    self.assertIn("Posted the review verdict", message)
                if refusal is None:
                    self.assertEqual(code, 0, message)
                    gh.assert_called_once()
                else:
                    gh.assert_not_called()
                    self.assertEqual(code, int(command != "review" or failed is not None), message)
                    self.assertIn(refusal, message)
                    self.assertNotIn("Cannot reach GitHub", message)

        for command in ("open", "ready", "review"):
            check(command)
            check(command, "checkout unavailable", "status")
            check(command, warning, "warning")
        for command in ("open", "ready"):
            for failed in ("branch", "rev-parse"):
                check(command, "checkout unavailable", failed)
        git("branch", "other")
        for command in ("open", "open --ready", "ready"):
            check(command, "changed", change=lambda: git("switch", "-q", "other"))
            git("switch", "-q", "fix-x")
        for command in ("open", "open --ready", "ready", "review"):
            check(command, "local changes", change=lambda: Path("unrelated").touch())
            check(command, "local changes")
            Path("unrelated").unlink()
        check("open", "no upstream", change=lambda: git("update-ref", "-d", "refs/remotes/origin/fix-x"))
        check("open", "no upstream")
        git("tag", "origin/fix-x")
        check("open", "no upstream")
        check("ready")
        git("tag", "-d", "origin/fix-x")
        git("symbolic-ref", "refs/remotes/origin/fix-x", "refs/heads/missing")
        check("open", "refs/remotes/origin/fix-x")

    def test_opens_ready_over_rest_when_requested(self):
        args = open_pr.create_args("o/r", "Title", "Description", "main", "fix-x", draft=False)
        self.assertEqual(args[:4], ["api", "-X", "POST", "repos/o/r/pulls"])
        self.assertIn("draft=false", args)
        self.assertIn("head=fix-x", args)
        self.assertIn("body=Description", args)

    def test_opens_draft_over_rest(self):
        args = open_pr.create_args("o/r", "Title", "Description", "main", "fix-x", draft=True)
        self.assertEqual(args[:4], ["api", "-X", "POST", "repos/o/r/pulls"])
        self.assertEqual(args[args.index("-F") + 1], "draft=true")
        self.assertNotIn("draft=false", args)
        self.assertIn("head=fix-x", args)
        self.assertIn("body=Description", args)

    def test_open_only_requests_codex_when_selected(self):
        self.pushed_checkout()
        url = "https://github.com/example/rui/pull/9"
        for draft in (False, True):
            for codex, comment_error in ((False, None), (True, None),
                                         (True, subprocess.CalledProcessError(1, ["gh", "api"], stderr="denied"))):
                with self.subTest(draft=draft, codex=codex, comment_error=comment_error):
                    stdout, stderr = io.StringIO(), io.StringIO()
                    created = '{"number": 9, "html_url": "%s"}' % url
                    argv = ["open_pr.py", "open", "--title", "Title", "--body-file", "body.md"]
                    if codex:
                        argv.append("--codex")
                    if not draft:
                        argv.append("--ready")
                    with patch("sys.argv", argv), \
                         patch.object(open_pr, "origin_repo", return_value="example/rui"), \
                         patch.object(open_pr, "gh", return_value=created) as gh, \
                         patch.object(open_pr, "github", side_effect=[comment_error or None]) as github, \
                         patch.object(open_pr.Path, "read_text", return_value=GOAL + "Description"), \
                         patch.object(open_pr, "branch_changes", return_value=([], {})), \
                         patch.object(open_pr, "overlaps", return_value=[]), \
                         patch.object(open_pr, "report"), redirect_stdout(stdout), redirect_stderr(stderr):
                        result = open_pr.main()
                    self.assertEqual(gh.call_args_list, [
                        call(*open_pr.create_args("example/rui", "Title", GOAL + "Description",
                                                 "main", "fix-x", draft=draft))])
                    self.assertIn("draft=true" if draft else "draft=false", gh.call_args.args)
                    self.assertEqual(github.call_args_list, ([
                        call("POST", "repos/example/rui/issues/9/comments", [("body", "@codex review")])]
                        if codex else []))
                    self.assertIn(url, stdout.getvalue())
                    if comment_error:
                        self.assertEqual(result, 1)
                        self.assertIn("denied", stderr.getvalue())
                        self.assertNotIn("Requested Codex review", stdout.getvalue())
                    else:
                        self.assertEqual(result, 0)
                        self.assertEqual("Requested Codex review" in stdout.getvalue(), codex)
                        self.assertEqual("python3 tests/ci/astra_review.py 9" in stdout.getvalue(), not codex)
                        self.assertEqual("open_pr.py ready" in stdout.getvalue(), codex and draft)

    def test_a_second_fix_for_an_active_red_is_refused_until_the_first_goes_quiet(self):
        now = datetime(2026, 12, 18, 12, 0, tzinfo=timezone.utc)
        red = {4284, 4468}

        def pull(number, title, body="", minutes_idle=5, branch="other", head_repo="o/r"):
            stamp = now.replace(hour=11, minute=60 - minutes_idle)
            return {"number": number, "title": title, "body": body,
                    "head": {"ref": branch, "repo": {"full_name": head_repo}},
                    "updated_at": stamp.isoformat().replace("+00:00", "Z")}

        cases = (
            ("Fix main: X is public again", "", [pull(1, "Fix main: X moves onto Ring")], 1),
            ("fix main build", "", [pull(1, "Fix Main: other words")], 1),
            ("Fix main: X", "", [pull(1, "Fix main: Y", minutes_idle=31)], None),
            ("Fix main: X", "", [pull(1, "Fix main: Y", branch="fix-x")], None),
            ("Fix main: X", "", [pull(1, "Fix main: Y", branch="fix-x", head_repo="fork/r")], 1),
            ("Store: cold walk", "Fixes https://github.com/O/R/issues/4284 by x", [pull(2, "Other", body="Fixes #4284 z")], 2),
            ("Store: cold walk", "Fixes #4284 by x", [pull(2, "Other", body="closes o/r#4284 z")], 2),
            ("Store: cold walk", "Fixes #4284 by x", [pull(2, "Other", body="Fixes other/r#4284 z")], None),
            ("Store: cold walk", "Fixes https://github.com/other/r/issues/4284 x", [pull(2, "Other", body="Fixes #4284 z")], None),
            ("Fix main: X", "", [pull(1, "Store: unrelated", body="Fixes #4284 by y")], None),
            ("Store: cold walk", "Fixes #4284 by bounding reads", [pull(2, "Other", body="Goal: #1\nfixes #4284")], 2),
            ("Store: cold walk", "Fixes #4284 by bounding reads", [pull(2, "Other", body="Fixes #4468 z")], None),
            ("Store: cold walk", "Fixes #9 not a red", [pull(2, "Other", body="Fixes #9 too")], None),
            ("Store: cold walk", "<!-- Fixes #4284 -->", [pull(2, "Other", body="Fixes #4284 z")], None),
            ("Fix main: X", "Fixes #4468 by z", [pull(3, "A", body="Fixes #4468 a"), pull(4, "Fix main: B")], 3),
        )
        for title, body, pulls, refused_by in cases:
            with self.subTest(title=title, body=body, pulls=[pr["number"] for pr in pulls]):
                refusal = open_pr.red_claim_refusal(open_pr.red_targets(title, body, red, "o/r"), pulls, red, "o/r",
                                                    "fix-x", now)
                if refused_by is None:
                    self.assertIsNone(refusal)
                else:
                    self.assertIn(f"PR #{refused_by} already fixes this red", refusal)
                    self.assertIn("--separate-red", refusal)

    def test_red_claim_reads_github_only_for_a_pr_that_names_a_red(self):
        now = datetime(2026, 12, 18, 12, 0, tzinfo=timezone.utc)
        issues = [{"number": 4284}, {"number": 5, "pull_request": {}}]
        pulls = [{"number": 7, "title": "Other", "body": "Fixes #4284 a", "head": {"ref": "o", "repo": None},
                  "updated_at": "2026-12-18T11:55:00Z"}]
        for title, body, reads, refused in (
            ("Store: plain", "Goal: #1 x", [], False),
            ("Store: plain", "Fixes #5 x", ["issues"], False),
            ("Store: plain", "Fixes #4284 x", ["issues", "pulls"], True),
        ):
            with self.subTest(title=title, body=body):
                seen = []

                def api(method, path):
                    seen.append("issues" if "/issues?labels=main-red&state=open&" in path else "pulls")
                    return issues if seen[-1] == "issues" else pulls

                refusal = open_pr.red_claim(api, "o/r", "fix-x", title, body, now)
                self.assertEqual(seen, reads)
                self.assertEqual(refusal is not None, refused)

    def test_open_validates_body_before_github_with_the_selected_base(self):
        self.pushed_checkout()
        cases = (
            ({"src/cli.zig"}, "Description", False),
            ({"src/cli.zig"}, "## Summary\n```text\ninput -> owner\n```", True),
            ({"docs/guide.md"}, "Description", True),
        )
        for paths, body, accepted in cases:
            body = GOAL + body
            with self.subTest(paths=paths, body=body), tempfile.TemporaryDirectory() as directory:
                body_file = Path(directory) / "body.md"
                body_file.write_text(body, encoding="utf-8")
                stderr = io.StringIO()
                removed = {"old_name"}

                def change_body_after_validation(*args):
                    body_file.write_text("Replaced after validation", encoding="utf-8")
                    return []

                with patch("sys.argv", ["open_pr.py", "open", "--title", "Title",
                                        "--body-file", str(body_file), "--base", "parent"]), \
                     patch.object(open_pr, "origin_repo", return_value="example/rui"), \
                     patch.object(open_pr, "branch_changes", return_value=(paths, removed)) as changes, \
                     patch.object(open_pr, "screens_required", return_value=False), \
                     patch.object(open_pr, "overlaps", side_effect=change_body_after_validation) as overlaps, \
                     patch.object(open_pr, "gh", return_value='{"number": 9, "html_url": "url"}') as gh, \
                     patch.object(open_pr, "github") as github, \
                     redirect_stdout(io.StringIO()), redirect_stderr(stderr):
                    result = open_pr.main()
                changes.assert_called_once_with("origin/parent")
                self.assertEqual(result, 0 if accepted else 1)
                if accepted:
                    overlaps.assert_called_once_with(github, "example/rui", "fix-x", paths, removed)
                    gh.assert_called_once_with(*open_pr.create_args(
                        "example/rui", "Title", body, "parent", "fix-x", draft=True))
                    self.assertEqual(body_file.read_text(encoding="utf-8"), "Replaced after validation")
                    github.assert_not_called()
                else:
                    self.assertIn("nonempty fenced sketch", stderr.getvalue())
                    overlaps.assert_not_called()
                    gh.assert_not_called()
                    github.assert_not_called()

    def test_a_ui_pr_opens_only_when_its_body_names_the_screens_ci_captures(self):
        self.pushed_checkout()
        with tempfile.TemporaryDirectory() as directory:
            body = Path(directory, "body.md")
            for named in (False, True):
                body.write_text(GOAL + "## Summary\n```text\ninput -> owner\n```\n" + ("Screens: overview\n" if named else ""),
                                encoding="utf-8")
                stdout, stderr = io.StringIO(), io.StringIO()
                with patch("sys.argv", ["open_pr.py", "open", "--title", "Title", "--body-file", str(body)]), \
                     patch.object(open_pr, "origin_repo", return_value="example/rui"), \
                     patch.object(open_pr, "branch_changes", return_value=({"src/overview_view.zig"}, {})), \
                     patch.object(open_pr, "screens_required", return_value=True), \
                     patch.object(open_pr, "overlaps", return_value=[]), patch.object(open_pr, "report"), \
                     patch.object(open_pr, "gh", return_value='{"number": 9, "html_url": "url"}') as gh, \
                     patch.object(open_pr, "github"), redirect_stdout(stdout), redirect_stderr(stderr):
                    self.assertEqual(open_pr.main(), 0 if named else 1)
                self.assertEqual(gh.call_count, 1 if named else 0)
                if not named:
                    self.assertIn("Screens: state-a, state-b", stderr.getvalue())

    def test_open_reports_unreadable_body_without_github(self):
        self.pushed_checkout()
        for error in (FileNotFoundError("missing body"), PermissionError("unreadable body"),
                      UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid body")):
            with self.subTest(error=error):
                stderr = io.StringIO()
                with patch("sys.argv", ["open_pr.py", "open", "--title", "Title", "--body-file", "body.md"]), \
                     patch.object(open_pr, "origin_repo", return_value="example/rui"), \
                     patch.object(open_pr.Path, "read_text", side_effect=error), \
                     patch.object(open_pr, "branch_changes") as changes, \
                     patch.object(open_pr, "gh") as gh, patch.object(open_pr, "github") as github, \
                     redirect_stderr(stderr):
                    self.assertEqual(open_pr.main(), 1)
                self.assertIn("Cannot read PR body", stderr.getvalue())
                self.assertNotIn("Cannot reach GitHub", stderr.getvalue())
                changes.assert_not_called()
                gh.assert_not_called()
                github.assert_not_called()

    def test_both_ready_paths_require_final_parent_heads_on_main(self):
        head, base = self.pushed_checkout("fix/x"), "b" * 40
        for command in ("ready", "review"):
            for target, status, blocked in (("main", "ahead", False), ("main", "diverged", True),
                                            ("parent", "ahead", False), ("parent", "diverged", False),
                                            ("main", "unreadable", True)):
                draft = {"number": 9, "draft": True, "head": {"sha": head}, "base": {"ref": target, "sha": base},
                         "body": "No issue: a test body"}
                argv = ["open_pr.py", command]
                if command == "review":
                    argv.extend(["--reviewer", "Example", "--head", head, "--base", base])

                def api(method, path, fields=()):
                    self.assertTrue(path.startswith("repos/example/rui/"), path)
                    if method == "POST":
                        return
                    if "pulls?state=open" in path:
                        self.assertEqual(path, "repos/example/rui/pulls?state=open&head=example:fix/x")
                        return [draft]
                    if "/comments?" in path or "/reviews?" in path:
                        return []
                    if "/files?" in path:
                        return [{"filename": "docs/a.md"}]
                    self.assertEqual(target, "main")
                    if path.endswith("/pulls/9"):
                        return dict(draft, commits=1)
                    if f"/compare/main...{head}?" in path:
                        return {"commits": [] if status == "unreadable" else [{"sha": head}]}
                    if "/commits/" in path:
                        return [{"number": n, "merged_at": "today", "head": {"sha": str(n)}} for n in (7, 8)]
                    self.assertIn("/compare/", path)
                    return {"status": status}

                output = io.StringIO()
                with self.subTest(command=command, target=target, status=status), \
                     patch("sys.argv", argv), \
                     patch.object(open_pr, "origin_repo", return_value="example/rui"), \
                     patch.object(open_pr, "branch_changes", return_value=(["docs/a.md"], [])), \
                     patch.object(open_pr, "github", api), patch.object(open_pr, "gh") as gh, \
                     redirect_stdout(output), redirect_stderr(output):
                    code = open_pr.main()
                    if not blocked:
                        self.assertEqual(code, 0)
                        gh.assert_called_once_with("pr", "ready", "9", "--repo", "example/rui")
                        if command == "review":
                            self.assertIn("current head" if target == "main" else "parent", output.getvalue())
                        continue
                    gh.assert_not_called()
                    if status == "unreadable":
                        self.assertEqual(code, 1)
                        self.assertIn("incomplete commit list", output.getvalue())
                        self.assertNotIn("missing the final head", output.getvalue())
                    else:
                        self.assertEqual(code, int(command == "ready"))
                        for text in ("missing the final head of #7, #8", "Merge", "push", "fresh review", "open_pr.py ready"):
                            self.assertIn(text, output.getvalue())

    def test_review_requires_the_reported_head_and_base_or_a_correction(self):
        head, base = "c" * 40, "b" * 40
        pr = {"number": 9, "head": {"sha": head}, "base": {"ref": "parent", "sha": base}}
        for fields in ({}, {"fixed": True}, {"head": head}, {"base": base}, {"head": head, "base": "main"},
                       {"head": "d" * 40, "base": base}, {"head": head, "base": base, "findings": "/nonexistent"},
                       {"head": head, "fixed": True, "base": base}, {"head": "d" * 40, "fixed": True},
                       {"head": head, "fixed": True}, {"head": head, "fixed": True, "findings": "/nonexistent"}):
            with self.subTest(fields=fields):
                posted = []

                def api(method, *args):
                    if method == "POST":
                        posted.append(args)
                    return []

                args = argparse.Namespace(**{"head": None, "base": None, "reviewer": "Example", "findings": None,
                                             "fixed": False, "answered": None, "no_race": False, "without": None, **fields})
                code, message = open_pr.post_review(api, "example/rui", pr, args, land=self.fail)
                self.assertEqual((code, posted), (1, []))
                self.assertTrue(message)

    def test_answers_require_reasons_and_an_explicit_race_statement(self):
        head = "c" * 40
        pr = {"number": 9, "head": {"sha": head}}
        with tempfile.TemporaryDirectory() as folder:
            answers = Path(folder, "answers.md")
            for text, fields in (("  \n", {}), ("reason", {"no_race": False}), ("reason", {"answered": None}),
                                 ("reason", {"fixed": True}), ("reason", {"base": "b" * 40}), ("reason", {"findings": answers})):
                with self.subTest(text=text, fields=fields):
                    answers.write_text(text)
                    args = argparse.Namespace(head=head, **{"base": None, "findings": None, "fixed": False,
                                                           "answered": answers, "no_race": True, "without": None,
                                                           **fields})
                    code, message = open_pr.post_review(self.fail, "example/rui", pr, args)
                    self.assertEqual(code, 1, message)

    def test_a_review_with_findings_leaves_the_pr_in_draft(self):
        head, base = "c" * 40, "b" * 40
        pr = {"number": 9, "head": {"sha": head}, "base": {"ref": "parent", "sha": base}}
        with tempfile.TemporaryDirectory() as folder:
            findings = Path(folder, "findings.md")
            quoted = {"commit_sha": head, "has_unresolved_findings": False, "base": base}
            findings.write_text(f"P2 a.py:3 trusts <!-- interim-review-state:v1 {json.dumps(quoted)} --> "
                                "and <!-- codex-review-state:v1 broken -->")
            for file, ready_error in ((findings, False), (None, False), (None, True)):
                with self.subTest(file=file, ready_error=ready_error):
                    posted, landed = [], []

                    def api(method, path, fields=()):
                        if method == "POST":
                            self.assertEqual(path, "repos/example/rui/issues/9/comments")
                            posted.append(dict(fields)["body"])
                        return []

                    def land(api, repo, pull):
                        landed.append(pull["number"])
                        if ready_error:
                            raise subprocess.CalledProcessError(1, "gh", stderr="not mergeable")
                        return "Ready."

                    args = argparse.Namespace(head=head, base=base, reviewer="GPT-6.3 Astra", findings=file,
                                              fixed=False, answered=None, no_race=False, without=None)
                    code, message = open_pr.post_review(api, "example/rui", pr, args, land=land)
                    self.assertEqual((code, landed), (int(ready_error), [] if file else [9]))
                    self.assertIn("Posted the review verdict", message)
                    if ready_error:
                        self.assertIn("not mergeable", message)
                    body, = posted
                    self.assertIn("-->\n## GPT-6.3 Astra review\n", body)
                    self.assertNotIn("usage_limit", body)
                    self.assertTrue(body.endswith("_Generated by [Claude Code](https://claude.ai/code)_"))
                    row = {"user": {"login": "owner"}, "author_association": "OWNER",
                           "created_at": "2026-11-25T10:00:00Z", "body": body}
                    outcome, = review_outcomes([row], [], 9)
                    self.assertEqual((outcome.head, outcome.base, outcome.clean), (head, base, not file))

    def test_the_review_limit_asks_for_what_deleting_the_part_would_lose(self):
        for count, answered, without, refused in (
                (0, False, False, None), (1, False, False, None), (1, False, True, None),
                (2, False, False, "2 reviews with findings"), (3, False, False, "3 reviews with findings"),
                (2, False, True, None), (2, True, False, None), (0, True, True, "--answered"),
                (2, True, True, "--answered")):
            with self.subTest(count=count, answered=answered, without=without):
                reason = open_pr.limit_refusal(count, answered, without)
                if refused is None:
                    self.assertIsNone(reason)
                else:
                    self.assertIn(refused, reason)

    def findings_review(self, head, base, at):
        verdict = Verdict(head, findings=True, base=base)
        return {"user": {"login": "owner"}, "author_association": "OWNER", "html_url": f"https://x/{at}",
                "created_at": f"2026-12-23T1{at}:00:00Z",
                "body": open_pr.review_comment(verdict, "Example", "P2 `src/a.zig:3` is wrong")}

    def test_limit_advice_names_the_files_in_the_reviews_that_triggered_it(self):
        head, base = "c" * 40, "d" * 40
        pr = {"number": 9, "head": {"sha": head}, "base": {"ref": "main", "sha": base}}
        args = argparse.Namespace(head=head, base=base, reviewer="Example", findings=None, fixed=False,
                                  answered=None, no_race=False, without=None)
        reviews = [self.findings_review("a" * 40, base, 0), self.findings_review("b" * 40, base, 1)]
        versions = iter([reviews, []])

        def api(method, path, fields=()):
            self.assertEqual(method, "GET")
            return next(versions) if "/issues/9/comments?" in path else []

        code, message = open_pr.post_review(api, "example/rui", pr, args, land=self.fail)
        self.assertEqual(code, 1)
        self.assertIn("2 reviews with findings", message)
        self.assertIn("src/a.zig", message)

    def test_the_second_review_with_findings_warns_and_the_next_post_needs_without(self):
        first, second, base = "a" * 40, "c" * 40, "b" * 40
        pr = {"number": 9, "head": {"sha": second}, "base": {"ref": "parent", "sha": base}}

        comments = [self.findings_review(first, base, 0), self.findings_review(first, base, 1)]

        def api(method, path, fields=()):
            if method == "POST":
                body = dict(fields)["body"]
                comments.append(dict(self.findings_review(second, base, len(comments)), body=body))
                return None
            return comments if "/issues/9/comments?" in path else []

        with tempfile.TemporaryDirectory() as folder:
            findings, without = Path(folder, "findings.md"), Path(folder, "without.md")
            findings.write_text("P2 `src/a.zig:9` is still wrong")

            def post(**fields):
                args = argparse.Namespace(**{"head": second, "base": base, "reviewer": "Example", "findings": findings,
                                             "fixed": False, "answered": None, "no_race": False, "without": None,
                                             **fields})
                return open_pr.post_review(api, "example/rui", pr, args, land=lambda api, repo, pull: "Ready.")

            code, message = post()
            self.assertEqual(code, 0)
            for text in ("Posted the review verdict", "This PR has 2 reviews with findings", "src/a.zig"):
                self.assertIn(text, message)
            for fields in ({"findings": None}, {"findings": None, "base": None, "fixed": True}):
                code, message = post(**fields)
                self.assertEqual((code, len(comments)), (1, 3))
                self.assertIn("`--without FILE`", message)
                self.assertIn("src/a.zig", message)
            without.write_text(" \n")
            self.assertEqual((post(without=without)[0], len(comments)), (1, 3))
            without.write_text("Nobody could resume a chat.")
            self.assertEqual(post(without=without)[0], 0)
            self.assertIn("### Without this part\nNobody could resume a chat.\n\n---\n", comments[-1]["body"])

    def test_landing_readies_a_draft_without_authorizing_future_pushes(self):
        self.pushed_checkout()
        ready = [("pr", "ready", "9", "--repo", "o/r")]
        for draft, base, calls in ((False, "main", []), (True, "parent", ready)):
            with self.subTest(draft=draft, base=base):
                ran = []
                pr = {"number": 9, "draft": draft, "base": {"ref": base}, "body": GOAL}
                message = open_pr.land_clean(lambda method, path: [], "o/r", pr, run=lambda *args: ran.append(args))
                self.assertEqual(ran, calls)
                self.assertIn("parent" if base != "main" else "current head", message)

    def test_moving_a_file_out_of_src_still_requires_a_sketch_after_review(self):
        self.pushed_checkout()
        draft = {"number": 9, "draft": True, "base": {"ref": "parent"}, "body": GOAL}
        files = [{"filename": "tests/helper.zig", "previous_filename": "src/helper.zig"}]
        message = open_pr.land_clean(lambda method, path: files, "o/r", draft, run=self.fail)
        self.assertIn("would fail admission", message)
        self.assertIn("nonempty fenced sketch", message)

    def test_ready_takes_the_proxys_rest_route_only_when_it_refuses_graphql(self):
        self.pushed_checkout()
        draft = {"number": 9, "base": {"ref": "parent"}}

        def refusing(stderr):
            ran = []
            def run(*args):
                ran.append(args)
                if args[0] == "pr":
                    raise subprocess.CalledProcessError(1, "gh", stderr=stderr)
                return ""
            return ran, run
        ran, run = refusing("gh: GitHub GraphQL is not available from Claude Code sessions (HTTP 403)")
        open_pr.ready_draft("o/r", draft, run)
        self.assertEqual([args for args in ran if args[0] == "api"],
                         [("api", "-X", "POST", "repos/o/r/pulls/9/ccr/ready_for_review")])
        ran, run = refusing("Pull request is in clean status")
        with self.assertRaises(subprocess.CalledProcessError):
            open_pr.ready_draft("o/r", draft, run)
        self.assertEqual(len(ran), 1)

    def test_ready_rechecks_the_checkout_before_the_rest_retry(self):
        self.pushed_checkout()

        def run(*args):
            self.assertEqual(args[0], "pr", "do not retry readiness after a local edit")
            Path("edit").touch()
            raise subprocess.CalledProcessError(1, "gh", stderr="GraphQL is not available")

        message = open_pr.ready_draft("o/r", {"number": 9, "base": {"ref": "parent"}}, run)
        self.assertIn("local changes", message)

    def test_ready_judges_the_body_against_the_prs_own_base(self):
        self.pushed_checkout()
        Path("src").mkdir()
        Path("src/helper.zig").write_text("pub fn helper() void {}\n")
        git("add", "src/helper.zig")
        git("commit", "-qm", "add helper")
        git("update-ref", "refs/remotes/origin/parent", "HEAD")
        Path("tests").mkdir()
        git("mv", "src/helper.zig", "tests/helper.zig")
        git("commit", "-qm", "move helper")
        git("update-ref", "refs/remotes/origin/main", "HEAD")
        pr = {"number": 9, "base": {"ref": "parent"}, "body": "no goal here"}
        self.assertIn("PR #9 would fail admission on its body", open_pr.body_refusal(pr, "example/rui"))
        pr["body"] = GOAL
        self.assertIn("nonempty fenced sketch", open_pr.body_refusal(pr, "example/rui"))
        pr["base"]["ref"] = "main"
        self.assertIsNone(open_pr.body_refusal(pr, "example/rui"))

    def test_a_ui_pr_turns_ready_only_when_it_names_its_screens(self):
        body = "No issue: fix main's red tests after the watch tool arrived\n\n## Summary\n\n```\nx\n```\n"
        ui, no_ui = (lambda paths, base=None: True), (lambda paths, base=None: False)
        judge = lambda text, needs: pr_shape.ready_refusal(["src/chat_info.zig"], text, needs=needs)
        self.assertIn("Screens: state-a", judge(body, ui))
        self.assertIsNone(judge(body, no_ui))
        for line in ("Screens: chat-info\n", "No screen change: one assertion\n"):
            self.assertIsNone(judge(body + line, ui))

    def test_open_refuses_a_branch_that_has_moved_past_the_pushed_commit(self):
        self.pushed_checkout()
        git("commit", "--allow-empty", "-qm", "next")
        self.assertIn("Push the branch first", open_pr.open_refusal("fix-x", git("rev-parse", "HEAD")))

    def test_ready_only_after_the_last_planned_push(self):
        head = "c" * 40
        draft = {"number": 9, "draft": True, "head": {"sha": head}}
        self.assertIsNone(open_pr.ready_refusal(draft, head))
        self.assertIn("no open PR", open_pr.ready_refusal(None, head))
        self.assertIn("already ready", open_pr.ready_refusal(dict(draft, draft=False), head))
        self.assertIn("push the last planned commit", open_pr.ready_refusal(draft, "d" * 40))


if __name__ == "__main__":
    unittest.main()
