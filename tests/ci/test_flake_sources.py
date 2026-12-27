import json
import contextlib
import io
from collections import Counter
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

import flake_sources as flake
from flake_sources import (ROOT, ZIG_POLL_HELPER, PYTHON_POLL_HELPER, zig_blocks, zig_sleep_ordering,
    sleep_python_tree, python_sleep_ordering, sleep_ordering, sleep_keys, read_sources,
    ReviewBase, moved_ceiling, sleep_allowlist_problems, load_sleep_allowance)


def commit_review_base(root):
    for command in (('init', '-q'), ('add', '.'), ('commit', '-qm', 'base'),
                    ('update-ref', 'refs/remotes/origin/main', 'HEAD')):
        subprocess.run(['git', '-C', str(root), '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
                        *command], check=True, capture_output=True)


class FlakeSourcesTest(unittest.TestCase):
    def assert_rule_table(self, rule, samples):
        for path, text, expected in samples:
            with self.subTest(rule=rule, path=path, text=text):
                self.assertEqual(flake.inventory(text, path).get(rule, 0), expected)

    def test_downloaded_packages_are_not_repository_sources(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sleeping = 'test "x" { std.Thread.sleep(1); }\n'
            for path in ('zig-pkg/dep/src/a.zig', 'screen-emulator/zig-pkg/dep/src/b.zig', 'src/own.zig'):
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(sleeping)
            (root / 'clients/ts/node_modules/pkg').mkdir(parents=True)
            (root / 'clients/ts/node_modules/pkg/hidden.zig').write_text(sleeping)
            scandir = os.scandir
            def readable(path):
                if Path(path).name in ('node_modules', 'zig-pkg'):
                    raise RuntimeError('excluded directory changed during scan')
                return scandir(path)
            try:
                os.scandir = readable
                self.assertEqual(set(flake.read_sources(root)), {'src/own.zig'})
            finally:
                os.scandir = scandir

    def test_a_failed_source_inventory_names_the_unreadable_directory(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        allowance = root / flake.ALLOWANCE
        allowance.parent.mkdir(parents=True)
        allowance.write_text('{}')
        commit_review_base(root)
        directory = root / 'tests/nested'
        directory.mkdir()
        (directory / 'test_new.py').write_text('time.sleep(1)\n')
        self.addCleanup(directory.chmod, directory.stat().st_mode)
        directory.chmod(0o111)
        if os.access(directory, os.R_OK):
            self.skipTest('requires directory read restrictions')
        with contextlib.redirect_stderr(io.StringIO()) as errors:
            self.assertEqual(flake.main([], root), 1)
        self.assertIn(str(directory), errors.getvalue())

    def test_every_rule_shares_the_zig_test_scope(self):
        helper = ('fn helper() void {\n'
                  '    while (std.time.milliTimestamp() < deadline) { _ = readState(); }\n'
                  '    io.sleep(1);\n'
                  '}\n')
        for path, expected in [('src/store/creator_tests.zig', True), ('src/x_test.zig', True), ('src/tests.zig', True),
                               ('src/testing/helper.zig', True), ('tests/x.zig', True), ('src/a/test/x.zig', True),
                               ('src/x_tests/y.zig', True), ('src/store/creator.zig', False)]:
            with self.subTest(path=path):
                self.assertEqual(flake.ZIG_TEST_ONLY.search(path) is not None, expected)
                counts = flake.inventory(helper, path)
                self.assertEqual(counts.get('fixed_sleep', 0) > 0, expected)
                self.assertEqual(sum(counts.values()) > 0, expected)

    def test_fixed_sleep(self):
        self.assert_rule_table('fixed_sleep', [
            ('tests/x.py', 'time.sleep(1)\nasyncio.sleep(1)', 2),
            ('tests/x.py', '# time.sleep(1)\nx = "asyncio.sleep(1)"', 0),
            ('src/x.zig', 'test "x" { std.Thread.sleep(1); io.sleep(1); Io.sleep(1); }', 3),
            ('src/testing/helper.zig', 'fn helper() void { io.sleep(1); }', 1),
            ('src/x.zig', 'fn f() void { io.sleep(1); }\ntest "x" { const s = "io.sleep(1)"; }', 0),
            ('clients/ts/test/x.test.ts', 'await new Promise(r => setTimeout(r, 10));', 1),
            ('clients/ts/test/x.test.ts', 'await setTimeout(10);', 1),
            ('clients/ts/test/x.test.ts', '// setTimeout(r, 1)\nconst s = "setTimeout(r, 1)";', 0),
        ])

    def test_unsignaled_poll(self):
        self.assert_rule_table('unsignaled_poll', [
            ('tests/x.py', 'while time.monotonic() < deadline:\n    state = read_state()\n    if state: break', 1),
            ('tests/x.py', 'while time.monotonic() < deadline:\n    selector.select(timeout=1)', 0),
            ('tests/x.py', '# while time.monotonic() < deadline: read_state()\nx = "read_state()"', 0),
            ('src/x.zig', 'test "x" { while (clock.now() < deadline) { const x = readState(); } }', 1),
            ('src/x.zig', 'test "x" { while (clock.now() < deadline) { socket.wait(timeout); } }', 0),
            ('clients/ts/test/x.test.ts', 'while (Date.now() < deadline) { const x = readState(); }', 1),
            ('clients/ts/test/x.test.ts', 'while (Date.now() < deadline) { await socket.wait(timeout); }', 0),
        ])

    def test_flake_masking(self):
        self.assert_rule_table('flake_masking', [
            ('tests/x.py', '@pytest.mark.flaky(reruns=2)\ndef test_x(): pass', 1),
            ('tests/x.py', '# @retry(3)\nx = "--retries"', 0),
            ('tests/x.py', 'for attempt in range(3):\n    try:\n        read_data()\n    except OSError:\n        continue', 0),
            ('tests/x.py', 'subprocess.run(["test", "--retries", "2"])', 1),
            ('tests/x.py', 'for attempt in range(3):\n    try:\n        run_test()\n        break\n    except AssertionError:\n        continue', 1),
            ('src/x.zig', 'test "x" { for (0..3) |attempt| { retryTest(); } }', 1),
            ('src/x.zig', 'test "x" { state.retry = null; state.retry(); }', 0),
            ('src/x.zig', 'test "x" { for (cases) |case| { retryMouse(); try std.testing.expect(case.ok); } }', 0),
            ('src/x.zig', 'test "x" { const s = "retryTest()"; }', 0),
            ('clients/ts/test/x.test.ts', 'test("x", { retries: 2 }, runTest);', 1),
            ('clients/ts/test/x.test.ts', '// retries: 2\nconst s = "retries: 2";', 0),
        ])

    def test_unfenced_keys(self):
        self.assert_rule_table('unfenced_keys', [
            ('tests/x.py', 'os.write(master, b"\\r")\nos.write(self.master, keys)', 2),
            ('tests/x.py', 'os.write(master, keys + fence_key(fence))', 0),
            ('tests/x.py', 'os.write(writer, b"x")\n# os.write(master, b"x")', 0),
        ])

    def test_screen_wait(self):
        self.assert_rule_table('screen_wait', [
            ('tests/x.py', 'keyed_frame(master, b"x", accept)\nhuman.read_terminal(master, "done")', 2),
            ('tests/x.py', 'settled_frame(master, b"x")\ndef keyed_frame(master): pass', 0),
        ])

    def test_test_double(self):
        self.assert_rule_table('test_double', [
            ('tests/x.py', 'unittest.mock.patch("rui.module.value")', 1),
            ('tests/x.py', 'unittest.mock.patch("some.module.value")', 1),
            ('tests/x.py', 'monkeypatch.setattr(rui, "value", fake)', 1),
            ('tests/x.py', 'clock = InjectedClock()\nprovider = ScriptedProvider()', 0),
            ('src/x.zig', 'test "x" { rui.global = fake; }', 1),
            ('src/x.zig', 'test "x" { const clock = InjectedClock.init(); }', 0),
            ('clients/ts/test/x.test.ts', 'globalThis.rui = fake;', 1),
            ('clients/ts/test/x.test.ts', 'const provider = new ScriptedProvider();', 0),
        ])

    def test_scan_reads_only_test_scope(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, text in {
                'tests/nested/test_x.py': 'time.sleep(1)',
                'src/testing/helper.zig': 'fn helper() void { io.sleep(1); }',
                'src/x.zig': 'fn f() void { io.sleep(1); }',
                'clients/ts/test/x.test.ts': 'await setTimeout(10);',
                'clients/ts/src/x.ts': 'await setTimeout(10);',
            }.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            self.assertEqual(flake.scan(root), {
                ('tests/nested/test_x.py', 'fixed_sleep'): 1,
                ('src/testing/helper.zig', 'fixed_sleep'): 1,
                ('clients/ts/test/x.test.ts', 'fixed_sleep'): 1,
            })

    def test_exact_counts(self):
        key = ('tests/x.py', 'fixed_sleep')
        self.assertEqual(flake.check({key: 2}, {key: 2}), [])
        self.assertTrue(flake.check({key: 3}, {key: 2}))
        self.assertTrue(flake.check({key: 1}, {}))
        self.assertIn('lower the allowance to 1', flake.check({key: 1}, {key: 2})[0])
        self.assertIn('lower the allowance to 0', flake.check({}, {key: 2})[0])

    def test_main_rejects_each_new_sleep_and_exempts_poll_helpers(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files = {
                'src/store/creator_tests.zig': 'fn helper() void {}\ntest "one" {}\ntest "two" {}\n',
                'src/testing/poll.zig': 'fn waitUntil() void { io.sleep(1); }\n',
                'tests/integration/host_process.py': 'def wait_for():\n    time.sleep(1)\n',
                'clients/ts/test/x.test.ts': 'test("x", () => {});\n',
                'tests/ci/flake_sources.json': '{}',
            }
            for name, text in files.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
            def git(*args):
                subprocess.run(['git', '-C', directory, '-c', 'user.name=Test',
                                '-c', 'user.email=test@example.invalid', *args], check=True, capture_output=True)
            git('init', '-q')
            git('add', '.')
            git('commit', '-qm', 'base')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            def run():
                with contextlib.redirect_stdout(io.StringIO()):
                    return flake.main([], root)
            self.assertEqual(run(), 0)
            for name, changed in (
                ('src/store/creator_tests.zig', 'fn helper() void { io.sleep(1); }\ntest "one" {}\ntest "two" {}\n'),
                ('src/store/creator_tests.zig', 'fn helper() void {}\ntest "one" {}\ntest "two" { io.sleep(1); }\n'),
                ('clients/ts/test/x.test.ts', 'await setTimeout(10);\n'),
            ):
                with self.subTest(name=name, changed=changed):
                    (root / name).write_text(changed)
                    self.assertEqual(run(), 1)
                    (root / name).write_text(files[name])
            zig = root / 'src/store/creator_tests.zig'
            zig.write_text('fn helper() void {}\ntest "one" { io.sleep(1); }\ntest "two" {}\n')
            (root / flake.ALLOWANCE).write_text(json.dumps({
                'src/store/creator_tests.zig': {'fixed_sleep': {'one': [1, 'existing sleep']}}
            }))
            git('add', '.')
            git('commit', '-qm', 'allow one')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            self.assertEqual(run(), 0)
            zig.write_text('fn helper() void {}\ntest "one" {}\ntest "two" { io.sleep(1); }\n')
            self.assertEqual(run(), 1)

    def test_trusted_base(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def git(*args):
                subprocess.run(['git', '-C', str(root), '-c', 'user.name=Test',
                                '-c', 'user.email=test@example.invalid', *args], check=True, capture_output=True)
            git('init', '-q')
            (root / 'tests').mkdir()
            (root / 'tests/x.py').write_text('time.sleep(1)\n')
            git('add', '.')
            git('commit', '-qm', 'base')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            missing = f'merge base .* has no {flake.ALLOWANCE} to compare against'
            with self.assertRaisesRegex(ValueError, missing):
                ReviewBase(root).allowance
            with self.assertRaisesRegex(ValueError, missing):
                ReviewBase(root).sleep_ceiling()
            with contextlib.redirect_stderr(io.StringIO()) as errors:
                self.assertEqual(flake.main([], root), 1)
            self.assertRegex(errors.getvalue(), missing)
            (root / 'tests/x.py').write_text('time.sleep(1)\ntime.sleep(1)\n')
            expected = {'tests/x.py': {'fixed_sleep': {'<module>': [1, 'settle']}}}
            target = root / flake.ALLOWANCE
            target.parent.mkdir(parents=True)
            target.write_text(json.dumps(expected))
            git('add', '.')
            git('commit', '-qm', 'seed')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            self.assertEqual(flake.validate(ReviewBase(root).allowance), expected)
            with contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(flake.main(['--seed'], root), 0)
            self.assertEqual(flake.validate(json.loads(output.getvalue())), expected)
            target.write_text(json.dumps({'tests/x.py': {'fixed_sleep': 2}}))
            with self.assertRaises(ValueError):
                flake.validate(json.loads(target.read_text()))
            self.assertEqual(ReviewBase(root).allowance, expected)
            (root / 'tests/x.py').write_text('pass\n')
            target.write_text('{}')
            git('add', '.')
            git('commit', '-qm', 'empty allowance')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            self.assertEqual(ReviewBase(root).allowance, {})
            self.assertEqual(ReviewBase(root).sleep_ceiling(), {})
            target.write_text(json.dumps({'tests/x.py': {'bad_rule': 3}}))
            git('add', '.')
            git('commit', '-qm', 'invalid rule')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            with self.assertRaises(ValueError):
                ReviewBase(root).allowance

    def test_a_rule_the_base_allowance_never_names_starts_from_the_base_tree(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def git(*args):
                subprocess.run(['git', '-C', str(root), '-c', 'user.name=Test',
                                '-c', 'user.email=test@example.invalid', *args], check=True, capture_output=True)
            git('init', '-q')
            (root / 'tests/ci').mkdir(parents=True)
            (root / 'tests/x.py').write_text('os.write(master, b"x")\nos.write(master, b"y")\nmock.patch("a")\n')
            (root / flake.ALLOWANCE).write_text(json.dumps({'tests/x.py': {'test_double': 1}}))
            git('add', '.')
            git('commit', '-qm', 'base')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            self.assertEqual(ReviewBase(root).allowance, {'tests/x.py': {'test_double': 1, 'unfenced_keys': 2}})
            (root / flake.ALLOWANCE).write_text(json.dumps({'tests/x.py': {'test_double': 1, 'unfenced_keys': 1}}))
            git('add', '.')
            git('commit', '-qm', 'named')
            git('update-ref', 'refs/remotes/origin/main', 'HEAD')
            self.assertEqual(ReviewBase(root).allowance, {'tests/x.py': {'test_double': 1, 'unfenced_keys': 1}})


class SleepOrderingTest(unittest.TestCase):

    def test_tree_matches_the_shrink_only_allowlist(self):
        tree = read_sources(ROOT)
        base = ReviewBase()
        offenses = sleep_ordering(tree.items())
        ceiling = moved_ceiling(offenses, base.sleep_ceiling(), tree, base.sources)
        self.assertEqual(sleep_allowlist_problems(offenses, load_sleep_allowance(), ceiling), [])

    def test_read_only_parsers_reuse_content_and_detect_edits(self):
        zig = 'test "cached parsing" { std.time.sleep(1); }'
        self.assertIs(zig_blocks(zig), zig_blocks(zig))
        self.assertEqual(zig_sleep_ordering("src/tests.zig", zig), {("src/tests.zig", "cached parsing"): 1})
        self.assertEqual(zig_sleep_ordering("src/tests.zig", zig.replace("sleep", "wake")), {})
        python = 'def cached_parsing():\n    time.sleep(1)\n'
        self.assertIs(sleep_python_tree(python), sleep_python_tree(python))
        self.assertEqual(python_sleep_ordering("tests/integration/cases.py", python),
                         {("tests/integration/cases.py", "cached_parsing"): 1})
        self.assertEqual(python_sleep_ordering("tests/integration/cases.py", python.replace("sleep", "wake")), {})
        for source, expected in (
            ('def case():\n    time.sleep(1)\n', {("tests/cases.py", "case"): 1}),
            ('def case():\n    time.ｓｌｅｅｐ(1)\n', {("tests/cases.py", "case"): 1}),
            ('def case():\n    time.wake(1)\n', {}),
        ):
            with self.subTest(source=source):
                self.assertEqual(python_sleep_ordering("tests/cases.py", source), expected)

    def assert_sleep_move(self, name, before, after, expected):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / flake.ALLOWANCE).parent.mkdir(parents=True)

            def write(files):
                allowed = {}
                for path, (text, count) in files.items():
                    (root / path).parent.mkdir(exist_ok=True, parents=True)
                    (root / path).write_text(text)
                    if count:
                        allowed[path] = {"fixed_sleep": {name: [count, "fixture"]}}
                (root / flake.ALLOWANCE).write_text(json.dumps(allowed))

            write(before)
            commit_review_base(root)
            for path in before.keys() - after.keys():
                (root / path).unlink()
            write(after)
            with contextlib.redirect_stdout(io.StringIO()) as output:
                self.assertEqual(flake.main([], root), expected, output.getvalue())
            if expected:
                self.assertIn("exceeds the 0 found at the review base", output.getvalue())

    def test_anonymous_sleep_follows_only_a_unique_file_rename(self):
        for pattern, name, text in (
            ("clients/ts/test/{}.test.ts", "<file>", "await setTimeout(10);"),
            ("tests/{}.py", "<module>", "time.sleep(10)"),
            ("src/{}.zig", "<unnamed test>", "test { io.sleep(10); }"),
            ("tests/{}.zig", "<top level>", "comptime { io.sleep(10); }"),
        ):
            a, b, c, d = (pattern.format(letter) for letter in "abcd")
            sleep, quiet, other = (text, 1), ("", 0), (text.replace("10", "20"), 1)
            crlf = (text + "\r\n", 1)
            for case, before, after, expected in (
                ("both remain", {a: sleep, b: quiet}, {a: quiet, b: other}, 1),
                ("source remains", {a: sleep}, {a: quiet, b: sleep}, 1),
                ("destination existed", {a: sleep, b: quiet}, {b: sleep}, 1),
                ("unrelated replacement", {a: sleep}, {b: other}, 1),
                ("two sources", {a: sleep, c: sleep}, {b: sleep}, 1),
                ("two copies", {a: sleep}, {b: sleep, c: sleep}, 1),
                ("rename", {a: sleep}, {b: sleep}, 0),
                ("rename with CRLF", {a: crlf}, {b: crlf}, 0),
                ("changed line endings", {a: (text + "\n", 1)}, {b: crlf}, 1),
                ("measured at base", {a: (text, 0)}, {b: sleep}, 0),
                ("distinct renames", {a: sleep, c: other}, {b: sleep, d: other}, 0),
            ):
                with self.subTest(owner=name, case=case):
                    self.assert_sleep_move(name, before, after, expected)

    def test_a_quiet_duplicate_can_make_a_file_rename_ambiguous(self):
        text = "comptime { io.sleep(10); }"
        source, destination = {"tests/a.zig": (text, 1)}, {"tests/b.zig": (text, 1)}
        production = {"src/helper.zig": (text, 0)}
        self.assert_sleep_move("<top level>", source | production, destination, 1)
        self.assert_sleep_move("<top level>", source, destination | production, 1)
        self.assert_sleep_move("<top level>", source | production, destination | production, 0)

    def test_named_sleep_requires_one_departing_and_one_new_owner(self):
        a, b, c = "tests/a.py", "tests/b.py", "tests/c.py"
        sleep, quiet = ("def scenario(): time.sleep(1)", 1), ("def scenario(): pass", 0)
        duplicate = (sleep[0] + "\n" + quiet[0], 1)
        empty = ("", 0)
        for case, before, after, expected in (
            ("move across existing files", {a: sleep, b: empty}, {a: empty, b: sleep}, 0),
            ("source stayed", {a: sleep}, {a: quiet, b: sleep}, 1),
            ("quiet duplicate at source", {a: duplicate}, {b: sleep}, 1),
            ("quiet duplicate at destination", {a: sleep}, {b: duplicate}, 1),
            ("missing at base", {a: ("", 1)}, {b: sleep}, 1),
            ("destination existed", {a: sleep, b: quiet}, {b: sleep}, 1),
            ("two sources", {a: sleep, c: sleep}, {b: sleep}, 1),
            ("two destinations", {a: sleep}, {b: sleep, c: sleep}, 1),
        ):
            with self.subTest(case=case):
                self.assert_sleep_move("scenario", before, after, expected)

    def test_python_moves_follow_the_declaration_charged_for_the_sleep(self):
        a, b, c, d = (f"tests/{letter}.py" for letter in "abcd")
        empty = ("", 0)
        guarded = "if linux:\n    def scenario(): time.sleep(1)"
        for name, text in (
            ("scenario", guarded),
            ("Case.run", "if linux:\n    class Case:\n        async def run(self): time.sleep(1)"),
            ("outer.run", "def outer():\n    class Local:\n        def run(self): time.sleep(1)"),
        ):
            sleep, quiet = (text, 1), (text.replace("time.sleep(1)", "pass"), 0)
            with self.subTest(owner=name):
                self.assert_sleep_move(name, {a: sleep, b: empty}, {a: empty, b: sleep}, 0)
                self.assert_sleep_move(name, {a: sleep}, {a: quiet, b: sleep}, 1)
                self.assert_sleep_move(name, {a: sleep, b: quiet}, {b: sleep}, 1)

        direct = ("def scenario(): time.sleep(1)", 1)
        self.assert_sleep_move("scenario", {a: (guarded, 1), c: direct}, {b: (guarded, 1), d: direct}, 1)

    def test_move_uniqueness_counts_declarations_separately_from_calls(self):
        for suffix, single, first, second in (
            ("zig", 'test "checks" { io.sleep(1); io.sleep(2); }',
             'const A = struct { test "checks" { io.sleep(1); } };',
             'const B = struct { test "checks" { io.sleep(2); } };'),
            ("py", "def checks():\n    def peer(): time.sleep(1)\n    time.sleep(2)",
             "def checks(): time.sleep(1)", "def checks(): time.sleep(2)"),
        ):
            a, b = f"tests/a.{suffix}", f"tests/b.{suffix}"
            one, two = (single, 2), (first + "\n" + second, 2)
            for case, before, after, expected in (
                ("move", {a: one}, {b: one}, 0),
                ("unchanged", {a: two}, {a: two}, 0),
                ("combine", {a: two}, {b: one}, 1),
                ("split", {a: one}, {b: two}, 1),
            ):
                with self.subTest(language=suffix, case=case):
                    self.assert_sleep_move("checks", before, after, expected)

    def test_a_moved_test_keeps_only_its_own_allowance(self):
        t = 'test "t" { io.sleep(1); io.sleep(2); }'
        u = 'test "u" { io.sleep(1); }'
        quiet = 'test "t" {}'
        base = {"a.zig": t + u, "c.zig": quiet}
        trusted = Counter({("a.zig", "t"): 2, ("a.zig", "u"): 1})

        def ceiling(tree):
            return moved_ceiling(sleep_ordering(tree.items()), trusted, tree, base)

        self.assertEqual(ceiling({"a.zig": u, "b.zig": t})["b.zig", "t"], 2)
        self.assertEqual(ceiling({"a.zig": t + u, "b.zig": 'test "t" { io.sleep(1); }'})["b.zig", "t"], 0)
        self.assertEqual(ceiling({"b.zig": 'test "v" { io.sleep(1); }'})["b.zig", "v"], 0)
        self.assertEqual(ceiling({"a.zig": quiet + u, "b.zig": t})["b.zig", "t"], 0)
        self.assertEqual(ceiling({"a.zig": u, "c.zig": t})["c.zig", "t"], 0)

    def test_sleep_keys_name_every_test_whether_or_not_it_sleeps(self):
        zig = 'test "quiet" {}\ntest "loud" { std.Thread.sleep(1); }\nfn helper() void {}\n'
        python = "def run():\n    pass\n\n\nclass Case:\n    def step(self):\n        pass\n"
        self.assertCountEqual(sleep_keys([("src/a.zig", zig), ("src/x/tests.zig", zig),
                                          ("tests/integration/a.py", python), ("docs/b.zig", zig)]), {
            ("src/a.zig", "quiet"), ("src/a.zig", "loud"),
            ("src/x/tests.zig", "quiet"), ("src/x/tests.zig", "loud"), ("src/x/tests.zig", "helper"),
            ("docs/b.zig", "quiet"), ("docs/b.zig", "loud"),
            ("tests/integration/a.py", "run"), ("tests/integration/a.py", "Case"),
            ("tests/integration/a.py", "Case.step")})

    def test_zig_sleeps_count_in_tests_and_test_only_files(self):
        source = r'''
fn production(io: std.Io) void {
    io.sleep(.fromMilliseconds(5), .awake) catch {};
}
fn peer(io: std.Io) void {
    io.sleep(.fromMilliseconds(5), .awake) catch {};
}
test "a bare sleep counts" {
    // std.testing.io.sleep(.fromMilliseconds(1), .awake) in a comment
    const text = "std.testing.io.sleep(.fromMilliseconds(1), .awake)";
    try std.testing.io.sleep(.fromMilliseconds(150), .awake);
}
test "a sleep inside a loop still counts" {
    while (!done()) try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    const Peer = struct {
        fn run() void {
            _ = std.c.poll(&[_]std.c.pollfd{}, 0, 1);
        }
    };
    try test_poll.waitUntil(std.testing.io, deadline, &flag, test_poll.isSet);
}
'''
        self.assertEqual(zig_sleep_ordering("src/a.zig", source), {
            ("src/a.zig", "a bare sleep counts"): 1,
            ("src/a.zig", "a sleep inside a loop still counts"): 2,
        })
        helper = r'''
pub fn waitUntil(io: std.Io, deadline: std.Io.Clock.Timestamp, context: anytype, comptime condition: anytype) error{Timeout}!void {
    while (!condition(context)) try io.sleep(.fromMilliseconds(1), deadline.clock);
}
pub fn pump(io: std.Io) void {
    io.sleep(.fromMilliseconds(1), .awake) catch {};
}
'''
        self.assertEqual(zig_sleep_ordering(ZIG_POLL_HELPER[0], helper), {(ZIG_POLL_HELPER[0], "pump"): 1})
        self.assertEqual(zig_sleep_ordering("src/http/tests.zig", helper), {
            ("src/http/tests.zig", "waitUntil"): 1, ("src/http/tests.zig", "pump"): 1})

    def test_python_sleeps_count_everywhere_but_the_poll_helper(self):
        source = '''
import time
def wait_for(predicate, description):
    while not predicate():
        time.sleep(0.01)
def scenario():
    def peer():
        time.sleep(0.5)
    while not ready():
        time.sleep(0.01)
    wait_for(ready, "ready")
    child = "import time; time.sleep(30)"
class Handler:
    def do_POST(self):
        time.sleep(2.5)
'''
        self.assertEqual(python_sleep_ordering("tests/integration/x.py", source), {
            ("tests/integration/x.py", "wait_for"): 1,
            ("tests/integration/x.py", "scenario"): 2,
            ("tests/integration/x.py", "Handler.do_POST"): 1,
        })
        self.assertEqual(python_sleep_ordering(PYTHON_POLL_HELPER[0], source), {
            (PYTHON_POLL_HELPER[0], "scenario"): 2,
            (PYTHON_POLL_HELPER[0], "Handler.do_POST"): 1,
        })

    def test_allowlist_rejects_new_offenders_and_keeps_shrinking(self):
        key = ("src/a.zig", "peer sleeps before it replies")
        one, two, allow = Counter({key: 1}), Counter({key: 2}), {key: (1, "seeded")}
        self.assertEqual(sleep_allowlist_problems(one, allow, one), [])
        self.assertIn("2 test sleep(s) outside wait_for/waitUntil, 1 allowed", sleep_allowlist_problems(two, allow, two)[0])
        self.assertIn("1 test sleep(s) outside wait_for/waitUntil, 0 allowed", sleep_allowlist_problems(one, {}, one)[0])
        self.assertIn("remove its allowlist entry", sleep_allowlist_problems(Counter(), allow, one)[0])
        self.assertIn("lower", sleep_allowlist_problems(one, {key: (2, "seeded")}, two)[0])
        self.assertEqual(sleep_allowlist_problems(two, {key: (2, "seeded")}, one),
                         [f"{key}: allowance 2 exceeds the 1 found at the review base; the allowlist only shrinks"])
        self.assertIn("exceeds the 0 found", sleep_allowlist_problems(one, allow, Counter())[0])

    def test_review_base_sources_match_the_tree_at_that_commit(self):
        base = subprocess.run(["git", "-C", str(ROOT), "merge-base", "HEAD", "origin/main"],
                              capture_output=True, text=True, check=True).stdout.strip()
        sources = ReviewBase().sources
        self.assertTrue(sources)
        path = min(sources)
        self.assertEqual(sources[path], subprocess.run(
            ["git", "-C", str(ROOT), "show", f"{base}:{path}"],
            capture_output=True, text=True, check=True).stdout)

    def test_review_base_ceiling_keeps_the_allowance_of_a_sleep_a_rule_change_moved(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "tests/ci").mkdir(parents=True)
            (root / "src").mkdir()
            (root / "src/a.zig").write_text(
                'fn peer(io: std.Io) void {\n    io.sleep(.fromMilliseconds(5), .awake) catch {};\n}\n'
                'test "measured" {\n    try std.testing.io.sleep(.fromMilliseconds(5), .awake);\n}\n')
            (root / flake.ALLOWANCE).write_text(json.dumps({"src/a.zig": {"fixed_sleep": {
                "moved": [1, "peer"], "measured": [1, "settle"]}}}))
            def git(*args):
                subprocess.run(["git", "-C", directory, "-c", "user.name=t", "-c", "user.email=t@example.com",
                                "-c", "commit.gpgsign=false", *args], capture_output=True, check=True)
            git("init", "-q")
            git("add", ".")
            git("commit", "-qm", "base")
            git("update-ref", "refs/remotes/origin/main", "HEAD")
            self.assertEqual(ReviewBase(root).sleep_ceiling(), {("src/a.zig", "moved"): 1, ("src/a.zig", "measured"): 1})

    def test_every_allowlist_entry_has_a_reason(self):
        self.assertEqual([key for key, (count, reason) in load_sleep_allowance().items()
                          if count < 1 or not reason.strip() or "\n" in reason], [])



if __name__ == '__main__':
    unittest.main()
