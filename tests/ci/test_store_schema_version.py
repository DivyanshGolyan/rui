from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest

from release_numbers import (BASELINE, STEPS, STEPS_OWNER, check_clause_lint, check_clause_message, exact_stack_base,
                             format_source,
                             main_base, migration_steps, stack_bases, quoted_check_needles, released_tag, schema_version,
                             touches_mysql_migration)

ROOT = Path(__file__).resolve().parents[2]
BASELINES = ("src/store/migration_baseline.sqlite.sql", "src/store/migration_baseline.mysql.sql",
             "src/store/migration_baseline_rows.sql")
EARLIER_BASELINE = re.compile(r"^pub const migration_baseline: u32 = (\d+);$", re.MULTILINE)
STEP_LINE = re.compile(r"^    \.\{", re.MULTILINE)
TAG = re.compile(r"v0\.(\d+)\.\d+")
STRING = re.compile(r'"(?:[^"\\]|\\.)*"')
LITERALS = r'(?:"(?:,")*,?)?'
LITERAL_STEP = re.compile(r"\{(?:\.sqlite_strict_only=true,)?\.sqlite=&\.\{" + LITERALS + r"\},(?:\.sqlite_plain=&\.\{" + LITERALS + r"\},)?\.mysql=&\.\{" + LITERALS + r"\},?\}")
MAIN_94_FIELD_DDL = """SET @rui_field_ddl=(SELECT CONCAT('ALTER TABLE session_change DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`, ADD CHECK((field=''provider'' OR field=''model'' OR field=''instructions'' OR field=''tools'' OR field=''loaded_tools'' OR field=''permission_mode'' OR field=''output_schema'' OR field=''compaction_trigger'' OR field=''output_reservation'' OR field=''reasoning_effort'' OR field=''label'' OR field=''reasoning_effort_refused'' OR field=''app_tools''))') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='session_change' AND tc.CONSTRAINT_TYPE='CHECK' AND LOCATE('''provider''',cc.CHECK_CLAUSE)>0 AND LOCATE('provider_text',cc.CHECK_CLAUSE)=0)"""
REPAIRED_94_FIELD_DDL = """SET @rui_field_ddl=(SELECT CONCAT('ALTER TABLE session_change DROP CHECK `',REPLACE(tc.CONSTRAINT_NAME,'`','``'),'`, ADD CHECK((field=''provider'' OR field=''model'' OR field=''instructions'' OR field=''tools'' OR field=''loaded_tools'' OR field=''permission_mode'' OR field=''output_schema'' OR field=''compaction_trigger'' OR field=''output_reservation'' OR field=''reasoning_effort'' OR field=''label'' OR field=''reasoning_effort_refused'' OR field=''app_tools''))') FROM information_schema.TABLE_CONSTRAINTS tc JOIN information_schema.CHECK_CONSTRAINTS cc ON cc.CONSTRAINT_SCHEMA=tc.CONSTRAINT_SCHEMA AND cc.CONSTRAINT_NAME=tc.CONSTRAINT_NAME WHERE tc.TABLE_SCHEMA=DATABASE() AND tc.TABLE_NAME='session_change' AND tc.CONSTRAINT_TYPE='CHECK' AND LOCATE('loaded_tools',cc.CHECK_CLAUSE)>0)"""


def baseline_version(source):
    match = BASELINE.search(source) or EARLIER_BASELINE.search(source)
    if match is None:
        raise AssertionError("the Store source declares no migration baseline")
    return int(match[1])


def baseline_changed_without_bump(candidate_version, reference_version, candidate, reference):
    return candidate_version == reference_version and candidate != reference


def non_literal_steps(steps):
    return sorted(start for start, text in steps.items() if not LITERAL_STEP.fullmatch(STRING.sub('"', text)))


def edited_shipped_steps(candidate, shipped, released):
    return sorted(start for start in set(candidate) | set(shipped)
                  if start < released and candidate.get(start) != shipped.get(start))


def locked_main_steps(edited, released):
    return list(edited) if released is None else [start for start in edited if start < released]


def schema_bump_error(candidate, base):
    if candidate < base:
        return f"schema_version {candidate} goes back below its base's {base}"
    if candidate > base + 1:
        return f"schema_version {candidate} skips past {base + 1}, one past its base's {base}"
    return None


def stacked_schema_error(parent, head, main, candidate):
    parent_version, head_version, main_version, candidate_version = map(schema_version, (parent, head, main, candidate))
    if head_version < parent_version:
        return schema_bump_error(head_version, parent_version)
    if error := schema_bump_error(candidate_version, max(parent_version, main_version)):
        return error
    if candidate_version != max(main_version, head_version):
        return f"merged format {candidate_version} does not match main {main_version} and PR head {head_version}"
    merged = migration_steps(candidate)
    first_unshared = min(parent_version, main_version)
    for name, source in (("main", main), ("stack parent", parent), ("PR head", head)):
        for start, step in migration_steps(source).items():
            if start >= first_unshared and merged.get(start) != step:
                return f"merged migration from {start} differs from {name}"
    return None


class StoreSchemaVersionTest(unittest.TestCase):
    def test_baseline_snapshot_rule(self):
        self.assertTrue(baseline_changed_without_bump(51, 51, b"changed", b"original"))
        self.assertFalse(baseline_changed_without_bump(52, 51, b"changed", b"original"))
        self.assertFalse(baseline_changed_without_bump(51, 51, b"original", b"original"))

    def test_baseline_snapshots_stay_unchanged(self):
        base = main_base(ROOT)
        if base is None:
            self.skipTest("no origin/main in this checkout to take the merge base from")
        candidate_version = baseline_version(format_source(ROOT))
        tag = released_tag(ROOT)
        references = [("main merge base", base)]
        if tag is not None:
            references.append((f"release {tag}", tag))
        for label, ref in references:
            reference_version = baseline_version(format_source(ROOT, ref))
            if candidate_version != reference_version:
                continue
            for path in BASELINES:
                with self.subTest(reference=label, path=path):
                    reference = subprocess.run(["git", "-C", str(ROOT), "show", f"{ref}:{path}"],
                                               check=True, capture_output=True).stdout
                    changed = baseline_changed_without_bump(candidate_version, reference_version,
                                                            (ROOT / path).read_bytes(), reference)
                    self.assertFalse(changed, f"{path} differs from {label} with unchanged migration_baseline: "
                                     "append a migration step instead")
        if tag is None:
            self.skipTest("no v0.S.N release tags in this checkout; the policy job checks out with fetch-depth 0")

    def test_reads_the_owner(self):
        source = (ROOT / STEPS_OWNER).read_text()
        steps = migration_steps(source)
        self.assertEqual(schema_version(source), baseline_version(source) + len(steps), "one format per step")
        self.assertEqual(len(STEP_LINE.findall(source)), len(steps),
                         "install.sh and tests/integration/host_process.py count steps by their `    .{` lines")

    def test_shipped_steps_rule(self):
        released_source = textwrap.dedent("""\
            pub const baseline: u32 = 51;
            pub const steps = [_]Step{
                .{ .sqlite = &.{"CREATE TABLE a(x INTEGER) STRICT"}, .mysql = &.{"CREATE TABLE a(x BIGINT)"} },
                .{ .sqlite = &.{ "CREATE INDEX a_x ON a(x)", "SELECT '}'" }, .mysql = &.{} }, // ends 53
            };
            """)
        released = migration_steps(released_source)
        self.assertEqual(sorted(released), [51, 52])
        self.assertEqual(schema_version(released_source), 53)
        reformatted = released_source.replace(".{ .sqlite = &.{ \"CREATE INDEX", ".{\n    .sqlite = &.{\n        \"CREATE INDEX")
        self.assertEqual(migration_steps(reformatted), released, "a reformat is no edit")
        candidate = migration_steps(released_source
                                    .replace("a(x INTEGER)", "a(x INTEGER, y INTEGER)")
                                    .replace("SELECT '}'", "SELECT 1")
                                    .replace("};\n", '    .{ .sqlite = &.{"DROP INDEX a_x"}, .mysql = &.{} },\n};\n'))
        self.assertEqual(edited_shipped_steps(candidate, released, 53), [51, 52])
        self.assertEqual(edited_shipped_steps(candidate, released, 52), [51], "the step from 52 is unreleased at 52")
        self.assertEqual(edited_shipped_steps({51: released[51]}, released, 53), [52], "a dropped shipped step")
        self.assertEqual(edited_shipped_steps(released, {}, 52), [51], "a step added below the release")
        inserted = migration_steps(released_source.replace("    .{ .sqlite = &.{ \"CREATE INDEX",
                                                           '    .{ .sqlite = &.{"X"}, .mysql = &.{} },\n    .{ .sqlite = &.{ "CREATE INDEX'))
        self.assertEqual(edited_shipped_steps(inserted, released, 53), [52], "a step inserted before the end shifts later ones")
        self.assertEqual(migration_steps("pub const baseline: u32 = 50;\n"), {})

    def test_reads_steps_from_before_they_moved(self):
        earlier = textwrap.dedent("""\
            pub const schema_version: u32 = 53;
            pub const migrations = [_]Migration{
                .{ .from = 51, .sqlite = &.{"A"}, .mysql = &.{"B"} },
                .{ .from = 52, .sqlite = &.{"C"}, .mysql = &.{} },
            };
            """)
        moved = textwrap.dedent("""\
            pub const baseline: u32 = 51;
            pub const steps = [_]Step{
                .{ .sqlite = &.{"A"}, .mysql = &.{"B"} },
                .{ .sqlite = &.{"C"}, .mysql = &.{} },
            };
            """)
        self.assertEqual(migration_steps(earlier), migration_steps(moved))
        self.assertEqual(schema_version(earlier), schema_version(moved))
        self.assertEqual(baseline_version("pub const migration_baseline: u32 = 51;\n"), 51)

    def test_only_released_main_steps_are_locked(self):
        main = {90: "released", 91: "released", 93: "unreleased step on main"}
        candidate = {90: "released", 91: "edited", 93: "repaired"}
        edited = edited_shipped_steps(candidate, main, 94)
        self.assertEqual(edited, [91, 93])
        self.assertEqual(locked_main_steps(edited, 93), [91], "v0.93 shipped the step from 91, not the one from 93")
        self.assertEqual(locked_main_steps(edited, 94), [91, 93], "v0.94 shipped both")
        self.assertEqual(locked_main_steps(edited, None), [91, 93], "no tag: every main step stays locked")

    def test_steps_are_literals_only(self):
        steps = migration_steps(textwrap.dedent("""\
            pub const baseline: u32 = 51;
            pub const steps = [_]Step{
                .{ .sqlite = &.{ "A", "B \\"q\\" ++", }, .mysql = &.{} },
                .{ .sqlite = &.{"CREATE TABLE t(x INTEGER CHECK(" ++ migrationExpression(.sqlite, "t", "x>0") ++ "))"}, .mysql = &.{} },
                .{ .sqlite = &.{"A"}, .mysql = &.{ "B" ++ "C" } },
                .{ .sqlite = rebuild, .mysql = &.{} },
                .{ .sqlite_strict_only = true, .sqlite = &.{"A"}, .mysql = &.{} },
                .{ .sqlite_strict_only = true, .sqlite = rebuild, .mysql = &.{} },
            };
            """))
        self.assertEqual(non_literal_steps(steps), [52, 53, 54, 56])

    def test_reads_the_steps_owner(self):
        source = (ROOT / STEPS_OWNER).read_text()
        self.assertIsNotNone(STEPS.search(source), "migrations.zig declares `steps` as this test reads it")
        self.assertEqual(non_literal_steps(migration_steps(source)), [],
                         "each statement of a migration step is one string literal: write out the text that runs")

    def test_a_format_pr_appends_after_main_even_before_release(self):
        self.assertIsNone(schema_bump_error(54, 54))
        self.assertIsNone(schema_bump_error(55, 54))
        self.assertIsNotNone(schema_bump_error(53, 54))
        self.assertIsNotNone(schema_bump_error(56, 54))
        self.assertEqual(edited_shipped_steps({53: "changed", 54: "new"}, {53: "original"}, 54), [53])
        self.assertEqual(edited_shipped_steps({53: "original", 54: "new"}, {53: "original"}, 54), [])

    def test_stacked_format_counts_only_appends_beyond_identical_inherited_steps(self):
        def history(steps):
            return "pub const baseline: u32 = 156;\npub const steps = [_]Step{\n" + "".join(
                '    .{ .sqlite = &.{"' + step + '"}, .mysql = &.{} },\n' for step in steps) + "};\n"

        for parent, head, main, merged in (
            ("", "", "AB", "AB"), ("", "A", "AB", "AB"), ("", "AB", "AB", "AB"),
            ("", "ABC", "AB", "ABC"), ("AB", "ABC", "A", "ABC"),
        ):
            with self.subTest(parent=parent, head=head, main=main, merged=merged):
                self.assertIsNone(stacked_schema_error(*map(history, (parent, head, main, merged))))
        for parent, head, main, merged in (
            ("", "X", "AB", "AB"), ("", "X", "AB", "XB"), ("", "", "AB", "AX"),
            ("AB", "AX", "A", "AX"), ("AB", "AB", "A", "AX"),
            ("A", "", "AB", "AB"), ("", "", "AB", "A"), ("", "ABC", "AB", "AB"),
            ("", "ABCD", "AB", "ABCD"), ("A", "ABC", "", "ABC"), ("", "", "AB", "ABC"),
        ):
            with self.subTest(parent=parent, head=head, main=main, merged=merged):
                self.assertIsNotNone(stacked_schema_error(*map(history, (parent, head, main, merged))))

    def test_main_base_skips_only_an_absent_remote_ref(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            self.assertIsNone(main_base(root))
            broken = root / "broken"
            broken.mkdir()
            (broken / ".git").write_text("gitdir: missing-repository\n")
            probe = subprocess.run(["git", "rev-parse", "--git-dir"], cwd=broken, capture_output=True, text=True)
            self.assertEqual(probe.returncode, 128)
            self.assertTrue(probe.stderr.strip())
            with self.assertRaises(subprocess.CalledProcessError) as failure:
                main_base(broken)
            self.assertEqual(failure.exception.returncode, probe.returncode)
            self.assertEqual(failure.exception.stderr, probe.stderr)
            self.assertIn(probe.stderr.strip(), str(failure.exception))

    def test_a_stacked_pr_counts_from_the_branch_it_names_and_otherwise_from_main(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def run(*args):
                return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True,
                                      text=True).stdout.strip()

            def commit(name):
                (root / name).write_text(name)
                run("add", name)
                run("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", name)
                return run("rev-parse", "HEAD")

            run("init", "-q", "-b", "main")
            main = commit("main")
            run("update-ref", "refs/remotes/origin/main", main)
            parent = commit("parent")
            run("update-ref", "refs/remotes/origin/parent", parent)
            run("update-ref", "refs/remotes/origin/copy", parent)
            commit("child")
            run("tag", "origin/main", parent)
            saved = os.environ.get("GITHUB_BASE_REF")
            try:
                for base_ref, expected in (("parent", [parent]), ("main", [main]), ("", [main])):
                    with self.subTest(base_ref=base_ref):
                        os.environ["GITHUB_BASE_REF"] = base_ref
                        self.assertEqual(stack_bases(root), expected, "a commit another branch holds is not a base")
            finally:
                os.environ["GITHUB_BASE_REF"] = saved or ""

    def test_exact_schema_base_reaches_the_candidate_pr_parent_in_a_shallow_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            source, checkout = (Path(directory) / name for name in ('source', 'checkout'))

            def git(root, *args):
                return subprocess.check_output(['git', '-C', str(root), *args], text=True).strip()

            source.mkdir()
            git(source, 'init', '-q', '-b', 'main')
            git(source, 'config', 'user.name', 'CI')
            git(source, 'config', 'user.email', 'ci@example.com')
            git(source, 'config', 'commit.gpgsign', 'false')
            git(source, 'config', 'uploadpack.allowFilter', 'true')
            git(source, 'commit', '-qm', 'main', '--allow-empty')
            main = git(source, 'rev-parse', 'HEAD')
            git(source, 'switch', '-qc', 'stack/parent')
            git(source, 'commit', '-qm', 'event base', '--allow-empty')
            base = git(source, 'rev-parse', 'HEAD')
            git(source, 'switch', '-qc', 'child')
            for message in ('first child commit', 'PR head'):
                git(source, 'commit', '-qm', message, '--allow-empty')
            git(source, 'switch', '-q', 'stack/parent')
            git(source, 'commit', '-qm', 'advanced base branch', '--allow-empty')
            advanced = git(source, 'rev-parse', 'HEAD')
            git(source, 'switch', '-q', 'main')
            git(source, 'merge', '-q', '--no-ff', '-m', 'candidate', 'child')
            git(Path(directory), 'clone', '-q', '--depth=2', '--filter=blob:none', source.as_uri(), str(checkout))
            git(checkout, 'update-ref', 'refs/remotes/origin/main', 'HEAD^1')
            with self.assertRaisesRegex(AssertionError, 'is not reachable'):
                stack_bases(checkout, event_base=base)
            git(checkout, 'fetch', '-q', '--depth=1', 'origin', base)
            with self.assertRaisesRegex(AssertionError, 'is not reachable'):
                stack_bases(checkout, event_base=base)

            git(checkout, 'tag', 'origin/stack/parent', main)
            env = dict(os.environ, RUI_STACK_BASE_SHA=base, GITHUB_BASE_REF='stack/parent')
            command = [sys.executable, '-B', str(ROOT / 'tests/ci/release_numbers.py')]
            subprocess.run(command, cwd=checkout, env=env, check=True)
            self.assertEqual(stack_bases(checkout, event_base=base), [base])
            self.assertEqual(main_base(checkout), main)

            git(checkout, 'fetch', '-q', '--depth=1', 'origin', advanced)
            with self.assertRaisesRegex(AssertionError, 'is not reachable'):
                exact_stack_base(checkout, advanced, recover_history=True)
            with self.assertRaisesRegex(AssertionError, 'exact commit SHA'):
                exact_stack_base(checkout, 'HEAD', recover_history=True)
            git(source, 'update-ref', 'refs/remotes/origin/main', main)
            child = git(source, 'rev-parse', 'child')
            for parents in ((child,), (child, main), (main, child, advanced)):
                with self.subTest(parents=parents):
                    args = [arg for parent in parents for arg in ('-p', parent)]
                    merge = git(source, 'commit-tree', 'HEAD^{tree}', *args, '-m', 'invalid ancestry')
                    git(source, 'update-ref', 'HEAD', merge)
                    with self.assertRaisesRegex(AssertionError, 'pinned main and PR parents'):
                        exact_stack_base(source, base)

    def test_schema_version_appends_without_rewriting_main_or_releases(self):
        event_base = os.environ.get("RUI_STACK_BASE_SHA", "")
        base_commit = main_base(ROOT)
        if base_commit is None and not event_base:
            self.skipTest("no origin/main in this checkout to take the merge base from")
        self.assertIsNotNone(base_commit, "stacked schema checks require a verified main parent")
        source = format_source(ROOT)
        base_source = format_source(ROOT, base_commit)
        base = schema_version(base_source)
        stacked_on = stack_bases(ROOT, event_base=event_base)
        self.assertEqual(len(stacked_on), 1, f"expected one schema base, found {stacked_on}")
        parent = format_source(ROOT, stacked_on[0])
        if event_base:
            error = stacked_schema_error(parent, format_source(ROOT, "HEAD^2"), base_source, source)
        else:
            error = schema_bump_error(schema_version(source), schema_version(parent))
        self.assertIsNone(error, f"{error} (base {', '.join(c[:12] for c in stacked_on)}); each format PR appends "
                          f"one step at the end of {STEPS_OWNER}, past the PR it stacks on")
        tag = released_tag(ROOT)
        released = int(TAG.fullmatch(tag)[1]) if tag is not None and TAG.fullmatch(tag) else None
        steps = locked_main_steps(edited_shipped_steps(migration_steps(source), migration_steps(base_source), base), released)
        self.assertEqual(steps, [], f"main's migration steps from {steps} shipped in a release and are immutable: "
                         f"append a new step at the end of {STEPS_OWNER} (an unreleased step may be repaired in place)")
        if released is None:
            self.skipTest("no v0.S.N release tags in this checkout; the policy job checks out with fetch-depth 0")
        steps = edited_shipped_steps(migration_steps(source), migration_steps(format_source(ROOT, tag)), released)
        self.assertEqual(steps, [], f"migration steps from {steps} shipped by {tag} must keep their released text: "
                         f"restore them, and append the change as a new step at the end of {STEPS_OWNER}")


class MySqlMigrationOwnerTest(unittest.TestCase):
    STEPS = textwrap.dedent("""\
        pub const baseline: u32 = 91;
        pub const steps = [_]Step{
            .{ .sqlite = &.{"A"}, .mysql = &.{"B"} },
            .{ .sqlite = &.{"C"}, .mysql = &.{"D"} },
        };
        """)

    def test_the_rule_over_the_domain_of_changes(self):
        base = self.STEPS
        cases = (
            ('a step text changed', [STEPS_OWNER], base.replace('.mysql = &.{"D"}', '.mysql = &.{"E"}'), True),
            ('a step added', [STEPS_OWNER], base.replace('};', '    .{ .sqlite = &.{}, .mysql = &.{} },\n};'), True),
            ('a step removed', [STEPS_OWNER], base.replace('    .{ .sqlite = &.{"C"}, .mysql = &.{"D"} },\n', ''), True),
            ('migrations.zig whitespace only', [STEPS_OWNER],
             base.replace('.sqlite = &.{"C"}', '.sqlite = &.{ "C" }'), False),
            ('migrations.zig comment only', [STEPS_OWNER], base.replace('u32 = 91;', 'u32 = 91;\n// a note'), False),
            ('migrations.zig comment inside the step table', [STEPS_OWNER],
             base.replace('    .{ .sqlite = &.{"C"}', '    // a note\n    .{ .sqlite = &.{"C"}'), False),
            ('migrations.zig unchanged text', [STEPS_OWNER], base, False),
            ('migrations.zig code outside the step table', [STEPS_OWNER],
             base.replace('pub const steps', 'pub const other: u32 = 1;\npub const steps'), True),
            ('migrations.zig MySQL helper appended', [STEPS_OWNER], base + 'pub fn mysqlKeyPart() void {}\n', True),
            ('migrations.zig multiline string changed', [STEPS_OWNER], base + '\\\\SELECT 1\n', True),
        )
        for name, paths, after, expected in cases:
            with self.subTest(case=name):
                self.assertEqual(touches_mysql_migration(paths, {STEPS_OWNER: (base, after)}), expected)
        catalog = 'src/store/catalog.zig'
        column = 'pub const tables = [_]Table{\n    .{ .name = "a", .columns = &.{.{ .name = "x", .type = .int }} },\n};\n'
        retyped = column.replace('.type = .int', '.type = .flag')
        with self.subTest(case='catalog.zig column retyped'):
            self.assertTrue(touches_mysql_migration([catalog], {catalog: (column, retyped)}))
        with self.subTest(case='catalog.zig comment only'):
            self.assertFalse(touches_mysql_migration([catalog], {catalog: (column, column + '// a note\n')}))
        with self.subTest(case='catalog.zig new'):
            self.assertTrue(touches_mysql_migration([catalog], {catalog: (None, column)}))
        for path in ('src/store/migration_baseline.mysql.sql', 'src/store/migration_baseline.sqlite.sql',
                     'src/store/migration_baseline_rows.sql', 'src/store/migration_expected_content.mysql.sql',
                     'src/store/migration_expected_rows.sql', 'src/store/migration_window_rows.sql',
                     'src/store/migration_future_input.sql'):
            with self.subTest(path=path):
                self.assertTrue(touches_mysql_migration([path], {}))
        for paths in (['README.md'], ['src/store/store_helpers.zig'], []):
            with self.subTest(paths=paths):
                self.assertFalse(touches_mysql_migration(paths, {}))
        for path in ('src/store/mysql_dialect_check.zig', 'src/store/testing.zig'):
            with self.subTest(path=path):
                self.assertTrue(touches_mysql_migration([path], {}))
                self.assertTrue(touches_mysql_migration([path, STEPS_OWNER], {STEPS_OWNER: (self.STEPS, self.STEPS)}))

    def test_a_multiline_string_line_is_code_not_a_comment(self):
        before = self.STEPS + '\\\\// a\n'
        self.assertTrue(touches_mysql_migration([STEPS_OWNER], {STEPS_OWNER: (before, self.STEPS + '\\\\// b\n')}))
        self.assertFalse(touches_mysql_migration([STEPS_OWNER], {STEPS_OWNER: (before, before)}))
        same_line = self.STEPS + 'const q = \\\\SELECT a  b // x\n'
        for after in (same_line.replace('// x', '// y'), same_line.replace('a  b', 'a b')):
            self.assertTrue(touches_mysql_migration([STEPS_OWNER], {STEPS_OWNER: (same_line, after)}), after)

    def test_a_string_literal_change_counts_even_when_it_looks_like_a_comment_or_layout(self):
        before = self.STEPS + 'const q = "a // b  c";\n'
        for after in (before.replace('// b', '// d'), before.replace('b  c', 'b c')):
            self.assertTrue(touches_mysql_migration([STEPS_OWNER], {STEPS_OWNER: (before, after)}), after)

    def test_a_step_table_that_cannot_be_read_counts_as_changed(self):
        self.assertTrue(touches_mysql_migration([STEPS_OWNER], {STEPS_OWNER: (self.STEPS, 'pub const steps = [_]Step{ .{ .sqlite = &.{"9')}))
        self.assertTrue(touches_mysql_migration([STEPS_OWNER], {}), 'a migrations.zig change without its text')
        self.assertFalse(touches_mysql_migration([STEPS_OWNER], {STEPS_OWNER: (None, None)}))


class CheckClauseLintTest(unittest.TestCase):
    def test_a_quoted_needle_is_rejected_and_a_bare_token_accepted(self):
        cases = [
            ("main's format 94 step", MAIN_94_FIELD_DDL, ["'provider'"]),
            ("repaired format 94 step", REPAIRED_94_FIELD_DDL, []),
            ("INSTR with a quoted needle", "SELECT 1 WHERE INSTR(cc.CHECK_CLAUSE,'''provider''')>0", ["'provider'"]),
            ("LIKE with a quoted needle", "SELECT 1 WHERE cc.CHECK_CLAUSE LIKE '%''provider''%'", ["%'provider'%"]),
            ("reversed LIKE with a quoted needle", "SELECT 1 WHERE '%''provider''%' LIKE cc.CHECK_CLAUSE", ["%'provider'%"]),
            ("reversed equality with a quoted needle", "SELECT 1 WHERE '''x''' = cc.CHECK_CLAUSE", ["'x'"]),
            ("POSITION with a quoted needle", "SELECT 1 WHERE POSITION('''x''' IN cc.CHECK_CLAUSE)>0", ["'x'"]),
            ("a bare token in LOCATE", "SELECT 1 WHERE LOCATE('loaded_tools',cc.CHECK_CLAUSE)>0", []),
            ("a bare token in LIKE", "SELECT 1 WHERE cc.CHECK_CLAUSE LIKE '%read_only%'", []),
            ("CHECK_CLAUSE only mentioned, not searched",
             "SELECT cc.CHECK_CLAUSE, 'a''b' FROM information_schema.CHECK_CONSTRAINTS cc "
             "WHERE LOWER(REPLACE(cc.CHECK_CLAUSE,'`',''))='x'", []),
            ("a quoted literal beside an unrelated search",
             "SELECT 1 WHERE LOCATE('''x''',t.name)>0 AND cc.CHECK_CLAUSE IS NOT NULL", []),
            ("LOWER wrapped, then LIKE with a quoted needle",
             "SELECT 1 WHERE LOWER(cc.CHECK_CLAUSE) LIKE '%''x''%'", ["%'x'%"]),
            ("REPLACE wrapped, then LIKE with a quoted needle",
             "SELECT 1 WHERE REPLACE(cc.CHECK_CLAUSE,'a','b') LIKE '%''x''%'", ["%'x'%"]),
            ("REPLACE with quoted arguments and a bare needle",
             "SELECT 1 WHERE REPLACE(cc.CHECK_CLAUSE,'''a''','b') LIKE '%loaded_tools%'", []),
            ("LOCATE over LOWER with a quoted needle", "SELECT 1 WHERE LOCATE('''x''',LOWER(cc.CHECK_CLAUSE))>0", ["'x'"]),
            ("LOCATE with CHECK_CLAUSE as the needle", "SELECT 1 WHERE LOCATE(cc.CHECK_CLAUSE,'''x''')>0", []),
            ("NOT LIKE with a quoted needle", "SELECT 1 WHERE cc.CHECK_CLAUSE NOT LIKE '%''x''%'", ["%'x'%"]),
            ("NOT REGEXP with a quoted needle", "SELECT 1 WHERE cc.CHECK_CLAUSE NOT REGEXP '''x'''", ["'x'"]),
            ("reversed NOT LIKE with a quoted needle", "SELECT 1 WHERE '''x''' NOT LIKE cc.CHECK_CLAUSE", ["'x'"]),
            ("a backtick needle", "SELECT 1 WHERE LOCATE('`provider_text`',cc.CHECK_CLAUSE)>0", []),
            ("a backtick needle over LOWER", "SELECT 1 WHERE LOCATE('`provider_text`',LOWER(cc.CHECK_CLAUSE))>0", []),
            ("a double-quoted needle", "SELECT 1 WHERE LOCATE('\"x\"',cc.CHECK_CLAUSE)>0", ['"x"']),
            ("a quoted needle inside a wrapper that is not a search",
             "SELECT 1 WHERE CONCAT(cc.CHECK_CLAUSE,'''x''')", []),
        ]
        for label, sql, expected in cases:
            with self.subTest(case=label):
                self.assertEqual(quoted_check_needles(sql), expected)

    def test_the_message_says_why_and_names_the_fix(self):
        message = check_clause_message(93, "'provider'")
        self.assertIn("charset introducer", message)
        self.assertIn("1064", message)
        self.assertIn("LOCATE('loaded_tools',cc.CHECK_CLAUSE)", message)

    def test_the_lint_reports_only_the_quoted_search_and_its_format(self):
        steps = {92: '{.sqlite=&.{"SELECT 1"},.mysql=&.{"SELECT LOCATE(\'provider\',cc.CHECK_CLAUSE)"},}',
                 93: '{.sqlite=&.{"SELECT 1"},.mysql=&.{"' + MAIN_94_FIELD_DDL + '"},}'}
        failures = check_clause_lint(steps)
        self.assertEqual(failures, {93: ["'provider'"]})

    def test_every_current_step_passes_the_lint(self):
        failures = check_clause_lint(migration_steps(format_source(ROOT)))
        self.assertEqual(failures, {}, "; ".join(check_clause_message(start, needle)
                                               for start, needles in failures.items() for needle in needles))


if __name__ == "__main__":
    unittest.main()
