import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import deep_modules_allowance as allowance

TANGLE_BASE = "tangle a,b,c\ntangle d,e\n"


def run_git(root, *args):
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.invalid",
               GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.invalid")
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True,
                          env=env).stdout.strip()


class MeasureTest(unittest.TestCase):
    BASE = "shell-decision a.f 20\nshell-decision b.g 15\n"

    def test_sizes_that_hold_or_shrink_pass(self):
        self.assertEqual(allowance.growth(self.BASE, self.BASE), [])
        self.assertEqual(allowance.growth(self.BASE, "shell-decision a.f 12\nshell-decision b.g 15\n"), [])
        self.assertEqual(allowance.growth(self.BASE, "shell-decision a.f 20\n"), [])

    def test_a_grown_entry_fails_even_when_the_total_shrinks(self):
        failures = allowance.growth(self.BASE, "shell-decision a.f 21\nshell-decision b.g 11\n")
        self.assertEqual(len(failures), 1)
        self.assertIn("a.f", failures[0])
        self.assertIn("20 -> 21", failures[0])

    def test_a_renamed_entry_may_not_grow_the_total(self):
        failures = allowance.growth(self.BASE, "shell-decision a.f 20\nshell-decision c.h 16\n")
        self.assertEqual(failures, ["shell-decision: allowed size grew past trusted main (35 -> 36)"])
        self.assertEqual(allowance.growth(self.BASE, "shell-decision a.f 20\nshell-decision c.h 15\n"), [])

    def test_a_trusted_file_without_sizes_compares_entries_only(self):
        self.assertEqual(allowance.growth("shell-decision a.f\nshell-decision b.g\n", self.BASE), [])
        failures = allowance.growth("shell-decision a.f\n", self.BASE)
        self.assertEqual(len(failures), 1)
        self.assertIn("entries 1 -> 2", failures[0])

    def test_a_rewritten_rule_may_grow_sizes(self):
        grown = "shell-decision a.f 40\nshell-decision b.g 15\n"
        self.assertEqual(allowance.growth(self.BASE, grown, rewritten={"shell-decision"}), [])

    def test_a_count_in_another_form_is_refused_once_sizes_are_recorded(self):
        for count in ("+30", "3_0", "\u00b2", "x", ""):
            with self.subTest(count=count), self.assertRaises(ValueError):
                allowance.growth(self.BASE, f"shell-decision a.f {count}\nshell-decision b.g 15\n")

    def test_sizes_do_not_change_the_entry_key(self):
        self.assertEqual(allowance.entries(self.BASE), {("shell-decision", "a.f"), ("shell-decision", "b.g")})
        self.assertEqual(allowance.entries("tangle a,b 3\n"), {("tangle", "a,b 3")})


class GrowthTest(unittest.TestCase):
    def test_bootstrap_without_a_trusted_file_has_nothing_to_compare(self):
        self.assertEqual(allowance.growth(None, "tangle a,b,c,d,e,f\n"), [])

    def test_unchanged_file_passes(self):
        self.assertEqual(allowance.growth(TANGLE_BASE, TANGLE_BASE), [])

    def test_renamed_members_and_files_pass(self):
        renamed = "tangle a,b,x\ntangle d,y\n"
        self.assertEqual(allowance.growth(TANGLE_BASE, renamed), [])
        moved = "module-cycle src/x.zig,src/y.zig\n"
        self.assertEqual(allowance.growth("module-cycle src/a.zig,src/b.zig\n", moved), [])

    def test_fewer_entries_and_members_pass(self):
        self.assertEqual(allowance.growth(TANGLE_BASE, "tangle a,b\n"), [])
        self.assertEqual(allowance.growth(TANGLE_BASE, ""), [])

    def test_extra_entry_fails_and_names_the_lint_and_counts(self):
        failures = allowance.growth("tangle a,b\n", "tangle a,b\ntangle c,d\n")
        self.assertEqual(len(failures), 1)
        self.assertIn("tangle", failures[0])
        self.assertNotIn("entries", failures[0])
        self.assertIn("members 2 -> 4", failures[0])

    def test_splitting_a_circle_into_smaller_ones_passes(self):
        self.assertEqual(allowance.growth("tangle a,b,c,d,e,f\n", "tangle a,b\ntangle c,d\n"), [])
        self.assertEqual(allowance.growth("module-cycle a,b,c,d\n", "module-cycle a,b\nmodule-cycle c,d\n"), [])

    def test_circle_that_gains_a_member_fails_even_with_the_same_entries(self):
        failures = allowance.growth("tangle a,b\n", "tangle a,b,c\n")
        self.assertEqual(len(failures), 1)
        self.assertIn("tangle", failures[0])
        self.assertIn("members 2 -> 3", failures[0])
        self.assertNotIn("entries", failures[0])

    def test_module_cycle_members_are_counted_too(self):
        failures = allowance.growth("module-cycle a,b\n", "module-cycle a,b,c\n")
        self.assertEqual(len(failures), 1)
        self.assertIn("module-cycle", failures[0])
        self.assertIn("members 2 -> 3", failures[0])

    def test_non_circle_lints_count_entries_only(self):
        base = "field-leak T.x\n"
        self.assertEqual(allowance.growth(base, "field-leak T.y\n"), [])
        failures = allowance.growth(base, "field-leak T.x\nfield-leak U.z\n")
        self.assertEqual(len(failures), 1)
        self.assertIn("field-leak", failures[0])
        self.assertIn("entries 1 -> 2", failures[0])

    def test_each_grown_lint_gets_its_own_message(self):
        failures = allowance.growth("tangle a,b\n", "tangle a,b\nfield-leak T.x\ntangle c,d\n")
        self.assertEqual(len(failures), 2)
        self.assertTrue(any(failure.startswith("field-leak") for failure in failures))
        self.assertTrue(any(failure.startswith("tangle") for failure in failures))

    def test_comments_and_blank_lines_do_not_count(self):
        self.assertEqual(allowance.entries("# header\n\ntangle a,b\n  \n"), {("tangle", "a,b")})
        self.assertEqual(allowance.growth("tangle a,b\n", "# c\n\ntangle a,b\n"), [])

    def test_a_repeated_entry_names_its_second_line(self):
        with self.assertRaisesRegex(ValueError, r"deep_modules\.allow:3: `tangle a,b` is already listed"):
            allowance.entries("tangle a,b\n# c\n  tangle a,b  \n")

    def test_invalid_entry_names_its_line(self):
        with self.assertRaisesRegex(ValueError, r"deep_modules\.allow:2: expected"):
            allowance.entries("tangle a,b\ntangle\n")


DIAGNOSTIC = """pub const Lint = enum {
    @"module-cycle",
    tangle,
    @"field-leak",
    @"shallow-module",

    /// The name written in reports and in the allow file.
    pub fn name(lint: Lint) []const u8 {
"""


class NewLintTest(unittest.TestCase):
    def test_lint_names_reads_the_enum_members(self):
        self.assertEqual(allowance.lint_names(DIAGNOSTIC), {"module-cycle", "tangle", "field-leak", "shallow-module"})
        self.assertIsNone(allowance.lint_names("const x = 1;\n"))

    def test_a_lint_the_merge_base_lacks_may_start_with_any_entries(self):
        known = allowance.lint_names(DIAGNOSTIC)
        current = "field-leak T.x\nhand-set-flag T.a\nhand-set-flag T.b\n"
        self.assertEqual(allowance.growth("field-leak T.x\n", current, known), [])

    def test_a_lint_the_merge_base_has_may_not_grow(self):
        known = allowance.lint_names(DIAGNOSTIC)
        failures = allowance.growth("field-leak T.x\n", "field-leak T.x\nfield-leak T.y\nhand-set-flag T.a\n", known)
        self.assertEqual(len(failures), 1)
        self.assertIn("field-leak", failures[0])

    def test_without_known_lints_every_lint_is_held_to_its_count(self):
        self.assertEqual(len(allowance.growth("field-leak T.x\n", "field-leak T.x\nhand-set-flag T.a\n")), 1)

    def test_a_later_merge_base_that_has_the_lint_holds_it_to_its_count(self):
        known = allowance.lint_names(DIAGNOSTIC.replace("tangle,", "tangle,\n    @\"hand-set-flag\","))
        failures = allowance.growth("hand-set-flag T.a\n", "hand-set-flag T.a\nhand-set-flag T.b\n", known)
        self.assertEqual(len(failures), 1)


ROOT_KNOWN = DIAGNOSTIC.replace("tangle,", "tangle,\n    @\"shell-decision\",\n    @\"shell-root\",")
ROOT_UNKNOWN = DIAGNOSTIC.replace("tangle,", "tangle,\n    @\"shell-decision\",")


class ShellRootTest(unittest.TestCase):
    BASE = "shell-decision a.f 20\nshell-decision b.g 15\nshell-root r.s 70 wires the host\n"

    def test_a_root_is_keyed_without_its_count_or_reason(self):
        self.assertEqual(allowance.measured("shell-root r.s 70 wires the host; rules live in t\n"),
                         {("shell-root", "r.s"): 70})
        self.assertEqual(allowance.growth(self.BASE, self.BASE.replace("wires the host", "starts the host"),
                                          allowance.lint_names(ROOT_KNOWN)), [])

    def test_a_root_without_a_count_or_a_reason_is_refused(self):
        for line in ("shell-root r.s 70", "shell-root r.s 70 ", "shell-root r.s why", "shell-root r.s +7 why",
                     "shell-root r.s \u00b2 why", "shell-root 70 why"):
            with self.subTest(line=line), self.assertRaises(ValueError):
                allowance.measured(line + "\n")

    def test_a_kind_the_merge_base_lacks_may_start_at_any_count(self):
        known = allowance.lint_names(ROOT_UNKNOWN)
        self.assertNotIn("shell-root", known)
        moved = "shell-decision b.g 15\nshell-root a.f 20 wires it\nshell-root r.s 70 wires the host\n"
        self.assertEqual(allowance.growth("shell-decision a.f 20\nshell-decision b.g 15\n", moved, known), [])

    def test_the_root_set_may_not_grow_once_the_merge_base_has_the_kind(self):
        known = allowance.lint_names(ROOT_KNOWN)
        moved = "shell-decision b.g 15\nshell-root a.f 20 wires it\nshell-root r.s 70 wires the host\n"
        failures = allowance.growth(self.BASE, moved, known)
        self.assertEqual(len(failures), 2)
        self.assertTrue(any(f.startswith("shell-root: the allowance grew") and "entries 1 -> 2" in f for f in failures))
        self.assertIn("shell-root: allowed size grew past trusted main (70 -> 90)", failures)

    def test_a_root_count_only_falls(self):
        known = allowance.lint_names(ROOT_KNOWN)
        self.assertEqual(allowance.growth(self.BASE, self.BASE.replace("r.s 70", "r.s 64"), known), [])
        failures = allowance.growth(self.BASE, self.BASE.replace("r.s 70", "r.s 71"), known)
        self.assertEqual(len(failures), 2)
        self.assertIn("shell-root r.s: grew past trusted main (70 -> 71)", failures[0])

    def test_a_finding_is_listed_once_whatever_its_kind_or_count(self):
        for text in ("shell-root a.f 70 wires\nshell-decision a.f 90\n",
                     "shell-decision a.f 90\nshell-root a.f 70 wires\n",
                     "shell-decision a.f 70\nshell-decision a.f 90\n",
                     "shell-root a.f 70 wires\nshell-root a.f 60 starts\n"):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, r":2: `shell-decision a\.f` is already listed"):
                allowance.measured(text)
        self.assertEqual(allowance.measured("shell-root a.f 70 wires\nshell-decision a.g 90\n"),
                         {("shell-root", "a.f"): 70, ("shell-decision", "a.g"): 90})

    def test_a_debt_line_may_not_grow_a_root_under_its_key(self):
        trusted = "shell-root a.f 70 wires\nshell-decision b.g 90\nshell-decision c.h 15\n"
        current = "shell-root a.f 70 wires\nshell-decision a.f 90\nshell-decision c.h 15\n"
        with self.assertRaisesRegex(ValueError, r":2: `shell-decision a\.f` is already listed"):
            allowance.growth(trusted, current, allowance.lint_names(ROOT_KNOWN))

    def test_a_rewritten_shell_decision_rule_rewrites_the_roots_too(self):
        owned = allowance.RULE_FILES["ShellDecision.zig"]
        self.assertIn("shell-root", owned)
        grown = self.BASE.replace("r.s 70", "r.s 90")
        self.assertEqual(allowance.growth(self.BASE, grown, allowance.lint_names(ROOT_KNOWN), set(owned)), [])


class RewrittenRuleTest(unittest.TestCase):
    def test_every_lint_has_one_rule_file_that_exists(self):
        owners = [lint for owned in allowance.RULE_FILES.values() for lint in owned]
        self.assertEqual(sorted(owners), sorted(set(owners)))
        lints = allowance.lint_names((allowance.ROOT / allowance.DIAGNOSTIC).read_text())
        self.assertEqual(set(owners), lints)
        for name in allowance.RULE_FILES:
            self.assertTrue((allowance.ROOT / allowance.RULES / name).is_file(), name)

    def test_code_ignores_comment_lines_and_spacing(self):
        self.assertEqual(allowance.code("// a\nconst x =  1;\n\n"), allowance.code("const x = 1;\n// b\n"))
        self.assertNotEqual(allowance.code("const x = 1;\n"), allowance.code("const x = 2;\n"))

    def test_a_lint_whose_rule_changed_may_grow_and_others_may_not(self):
        known = allowance.lint_names(DIAGNOSTIC)
        current = "field-leak T.x\nfield-leak T.y\ntangle a,b,c\n"
        failures = allowance.growth("field-leak T.x\ntangle a,b\n", current, known, {"field-leak"})
        self.assertEqual(len(failures), 1)
        self.assertTrue(failures[0].startswith("tangle"))


class CheckTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        run_git(self.root, "init", "-q")
        (self.root / "tests/ci").mkdir(parents=True)

    def commit(self, text=None):
        path = self.root / allowance.ALLOWANCE
        if text is None:
            path.unlink(missing_ok=True)
            run_git(self.root, "add", "-A")
        else:
            path.write_text(text)
            run_git(self.root, "add", allowance.ALLOWANCE)
        run_git(self.root, "commit", "-q", "--allow-empty", "-m", "change")

    def base(self):
        run_git(self.root, "update-ref", "refs/remotes/origin/main", "HEAD")
        return run_git(self.root, "rev-parse", "HEAD")

    def test_check_compares_with_the_merge_base_with_origin_main(self):
        self.commit(TANGLE_BASE)
        self.base()
        self.commit("tangle a,b,x\ntangle d,e\n")
        base, trusted, failures = allowance.check(self.root, base=None)
        self.assertEqual(trusted, TANGLE_BASE.strip())
        self.assertEqual(failures, [])
        self.commit("tangle a,b,x\ntangle d,e\ntangle p,q\n")
        self.assertEqual(len(allowance.check(self.root)[2]), 1)

    def test_check_reads_the_lints_of_the_merge_base(self):
        diagnostic = self.root / allowance.DIAGNOSTIC
        diagnostic.parent.mkdir(parents=True, exist_ok=True)
        diagnostic.write_text(DIAGNOSTIC)
        run_git(self.root, "add", allowance.DIAGNOSTIC)
        self.commit("field-leak T.x\n")
        self.base()
        self.commit("field-leak T.x\nhand-set-flag T.a\nhand-set-flag T.b\n")
        self.assertEqual(allowance.check(self.root)[2], [])
        self.commit("field-leak T.x\nfield-leak T.y\nhand-set-flag T.a\n")
        self.assertEqual(len(allowance.check(self.root)[2]), 1)

    def test_check_lets_roots_start_once_and_then_holds_the_root_set(self):
        diagnostic = self.root / allowance.DIAGNOSTIC
        diagnostic.parent.mkdir(parents=True, exist_ok=True)
        diagnostic.write_text(ROOT_UNKNOWN)
        run_git(self.root, "add", allowance.DIAGNOSTIC)
        self.commit("shell-decision a.f 20\nshell-decision b.g 15\n")
        self.base()
        diagnostic.write_text(ROOT_KNOWN)
        run_git(self.root, "add", allowance.DIAGNOSTIC)
        self.commit("shell-decision b.g 15\nshell-root a.f 20 wires it\n")
        self.assertEqual(allowance.check(self.root)[2], [])
        self.base()
        self.commit("shell-root a.f 20 wires it\nshell-root b.g 15 also wires\n")
        failures = allowance.check(self.root)[2]
        self.assertTrue(failures)
        self.assertTrue(all(failure.startswith("shell-root") for failure in failures))

    def test_check_lets_a_change_to_a_lint_rule_grow_that_lint_only(self):
        rules = self.root / allowance.RULES
        rules.mkdir(parents=True, exist_ok=True)
        (rules / "FieldLeak.zig").write_text("const rule = 1;\n")
        (rules / "Allow.zig").write_text('const d = .{ .lint = .tangle };\n')
        run_git(self.root, "add", "-A")
        self.commit("field-leak T.x\ntangle a,b\n")
        self.base()
        grown = "field-leak T.x\nfield-leak T.y\ntangle a,b\n"
        (rules / "Allow.zig").write_text('const d = .{ .lint = .tangle };\nconst e = 2;\n')
        (rules / "FieldLeak.zig").write_text("// stricter now\nconst rule = 1;\n")
        run_git(self.root, "add", "-A")
        self.commit(grown)
        self.assertEqual(len(allowance.check(self.root)[2]), 1)
        (rules / "FieldLeak.zig").write_text("const rule = 2;\n")
        run_git(self.root, "add", "-A")
        self.commit(grown)
        self.assertEqual(allowance.check(self.root)[2], [])
        self.commit("field-leak T.x\nfield-leak T.y\ntangle a,b,c\n")
        self.assertEqual(len(allowance.check(self.root)[2]), 1)

    def test_check_lets_a_change_to_the_shared_reference_reader_grow_every_lint(self):
        rules = self.root / allowance.RULES
        rules.mkdir(parents=True, exist_ok=True)
        grown = "field-leak T.x\nfield-leak T.y\ntangle a,b,c\n"
        for name in allowance.SHARED_RULE_FILES:
            with self.subTest(name):
                (rules / name).write_text("const reads = 1;\n")
                run_git(self.root, "add", "-A")
                self.commit("field-leak T.x\ntangle a,b\n")
                self.base()
                self.commit(grown)
                self.assertEqual(len(allowance.check(self.root)[2]), 2)
                (rules / name).write_text("const reads = 2;\n")
                run_git(self.root, "add", "-A")
                self.commit(grown)
                self.assertEqual(allowance.check(self.root)[2], [])

    def test_check_refuses_a_rule_change_that_also_changes_the_measured_code(self):
        rules = self.root / allowance.RULES
        rules.mkdir(parents=True, exist_ok=True)
        (rules / "ShellDecision.zig").write_text("const rule = 1;\n")
        source = self.root / allowance.SOURCES / "a.zig"
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_text("fn f() void {}\n")
        run_git(self.root, "add", "-A")
        self.commit("shell-decision a.f 20\n")
        self.base()
        source.write_text("fn f() void { g(); }\n")
        run_git(self.root, "add", "-A")
        self.commit("shell-decision a.f 20\n")
        self.assertEqual(allowance.check(self.root)[2], [])
        source.write_text("fn f() void {}\n")
        (rules / "ShellDecision.zig").write_text("const rule = 2;\n")
        run_git(self.root, "add", "-A")
        self.commit("shell-decision a.f 25\n")
        self.assertEqual(allowance.check(self.root)[2], [])
        source.write_text("fn f() void { g(); }\n")
        run_git(self.root, "add", "-A")
        self.commit("shell-decision a.f 20\n")
        failures = allowance.check(self.root)[2]
        self.assertEqual(len(failures), 1)
        self.assertIn("shell-decision", failures[0])
        self.assertIn("src/a.zig", failures[0])
        (rules / "ShellDecision.zig").write_text("// clearer now\nconst rule = 1;\n")
        run_git(self.root, "add", "-A")
        self.commit("shell-decision a.f 20\n")
        self.assertEqual(allowance.check(self.root)[2], [])

    def test_a_mixed_change_names_at_most_three_files(self):
        failure = allowance.mixed({"tangle"}, ["src/a.zig", "src/b.zig", "src/c.zig", "src/d.zig", "src/e.zig"])[0]
        self.assertIn("src/c.zig and 2 more", failure)
        self.assertEqual(allowance.mixed(set(), ["src/a.zig"]), [])
        self.assertEqual(allowance.mixed({"tangle"}, []), [])

    def test_check_bootstraps_when_the_file_is_absent_at_the_merge_base(self):
        self.commit(None)
        self.base()
        self.commit("tangle a,b,c,d,e,f\n")
        base, trusted, failures = allowance.check(self.root)
        self.assertIsNone(trusted)
        self.assertEqual(failures, [])


if __name__ == "__main__":
    unittest.main()
