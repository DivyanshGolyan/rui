import subprocess
import tempfile
import unittest
from contextlib import chdir
from pathlib import Path

import pr_overlap
from git_command import git
from test_trusted_main import tree_with_missing_blob


class BranchChangesTest(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.enterContext(chdir(directory))
        git("init", "-q", "-b", "work")
        git("config", "user.name", "Test")
        git("config", "user.email", "test@example.invalid")

    def commit(self):
        git("add", "-A")
        git("commit", "-qm", "fixture")
        return git("rev-parse", "HEAD")

    def test_zig_removals_belong_to_their_file_and_scope(self):
        run = "pub fn run() void {}\n"
        member = "const Task = struct {\n    pub fn run() void {}\n};\n"
        build = Path("build.zig")
        build.write_text('const screen_build = @import("screen.zig");\n'
                         'pub fn shared() void {\n    const local = 1;\n}\n'
                         'const Options = struct {\n    pub const Member = u8;\n};\n')
        Path("other.zig").write_text('const screen_build = 1;\n' + run)
        Path("overview.zig").write_text(run + member)
        base = self.commit()
        build.write_text('const screen_module = @import("screen.zig");\n'
                         'pub fn shared(arg: usize) void {}\nconst Options = struct {};\n')
        Path("overview.zig").write_text(member)
        self.commit()
        Path("overview.zig").write_text(run + member)
        self.assertEqual(pr_overlap.branch_changes(base),
                         ({"build.zig", "overview.zig"}, {"screen_build", "Member", "run"}))

    def test_zig_modifiers_do_not_change_which_names_disappear(self):
        Path("other.zig").write_text("pub fn open() void {}\n")
        module = Path("api.zig")
        module.write_text('pub fn save() void {}\n'
                          'pub noinline fn open() void {}\n'
                          'noinline fn rotate() void {}\n'
                          'extern "c" fn launch() void;\n'
                          'const Worker = struct {\n'
                          '    pub noinline fn run() void {}\n'
                          '    pub threadlocal var active = false;\n'
                          '    noinline fn local() void {}\n};\n')
        base = self.commit()
        module.write_text('pub noinline fn save() void {}\nconst Worker = struct {};\n')
        self.commit()
        self.assertEqual(pr_overlap.branch_changes(base),
                         ({"api.zig"}, {"open", "rotate", "launch", "run", "active"}))

    def test_python_removals_compare_committed_modules_from_the_fork(self):
        original = Path("old file.py")
        original.write_text("async def inspect_status(): pass\ndef helper(): pass\n")
        Path("kept.py").write_text("async def kept(): pass\n")
        self.commit()
        git("checkout", "-qb", "main")
        Path("unrelated.py").write_text("class Unrelated: pass\n")
        self.commit()
        git("checkout", "-q", "work")
        original.rename("new file.py")
        Path("kept.py").write_text("def kept(arg): pass\n")
        self.commit()
        self.assertEqual(pr_overlap.branch_changes("main"),
                         ({"old file.py", "new file.py", "kept.py"}, {"inspect_status", "helper"}))

    def test_unreadable_source_stops_overlap_even_if_other_declarations_are_readable(self):
        Path("a.py").write_text("def helper(): pass\n")
        git("add", "a.py")
        Path("b.py").write_text("def absent(): pass\n")
        tree = tree_with_missing_blob(".", "b.py")
        base = git("commit-tree", tree, "-m", "base")
        oid = git("hash-object", "b.py")
        git("update-index", "--cacheinfo", "100755", oid, "b.py")
        tree = git("write-tree", "--missing-ok")
        git("update-ref", "HEAD", git("commit-tree", tree, "-p", base, "-m", "head"))
        with self.assertRaises(subprocess.CalledProcessError) as failure:
            pr_overlap.branch_changes(base)
        self.assertIn(oid, str(failure.exception.stderr))
        git("hash-object", "-w", "b.py")
        self.assertEqual(pr_overlap.branch_changes(base), ({"b.py"}, set()))


class OverlapTest(unittest.TestCase):
    def test_reads_owner_and_name_from_every_origin_url_shape(self):
        for url in ("https://github.com/DivyanshGolyan/rui.git\n",
                    "https://github.com/DivyanshGolyan/rui",
                    "git@github.com:DivyanshGolyan/rui.git",
                    "ssh://git@github.com/DivyanshGolyan/rui.git",
                    "http://local_proxy@127.0.0.1:43215/git/DivyanshGolyan/rui"):
            with self.subTest(url=url):
                self.assertEqual(pr_overlap.repo_from_remote(url), "DivyanshGolyan/rui")
        with self.assertRaises(ValueError):
            pr_overlap.repo_from_remote("rui")

    def test_lists_shared_and_renamed_paths_and_skips_own_pr(self):
        prs = [
            {"number": 1, "head": {"ref": "mine", "repo": {"full_name": "a/r"}}},
            {"number": 2, "head": {"ref": "other", "repo": {"full_name": "a/r"}}},
            {"number": 3, "head": {"ref": "mine", "repo": {"full_name": "fork/r"}}},
        ]

        def api(method, path):
            if "/pulls?" in path:
                return prs
            if "/pulls/2/files?" in path:
                return [{"filename": "new.zig", "previous_filename": "old.zig"}]
            return [{"filename": "shared.zig"}]

        self.assertEqual(pr_overlap.overlaps(api, "a/r", "mine", {"old.zig", "shared.zig"}),
                         [(2, ["old.zig"], []), (3, ["shared.zig"], [])])

    def test_lists_prs_whose_added_lines_use_a_removed_name(self):
        removed = {"screen_build", "Member", "helper"}
        files = {
            "/pulls/4/files?": [{"filename": "build.zig", "patch": "@@ -1 +1 @@\n const a = 1;\n"
                                 "+    const s = screen_build.screenCommand(b);\n-    helper()\n"}],
            "/pulls/5/files?": [{"filename": "src/x.zig", "patch": "+const screen_builder = 1;\n screen_build\n"}],
            "/pulls/6/files?": [{"filename": "big.bin"}],
        }

        def api(method, path):
            if "/pulls?" in path:
                return [{"number": n, "head": {"ref": f"b{n}", "repo": None}} for n in (4, 5, 6)]
            return next(rows for key, rows in files.items() if key in path)

        self.assertEqual(pr_overlap.overlaps(api, "a/r", "mine", set(), removed),
                         [(4, [], ["screen_build"])])

    def test_rejects_github_file_list_limit(self):
        def api(method, path):
            if "/pulls?" in path:
                return [{"number": 7, "head": {"ref": "other", "repo": None}}]
            page = int(path.split("page=")[-1])
            return [{"filename": f"f{page}-{i}"} for i in range(100)] if page <= 30 else []

        with self.assertRaisesRegex(ValueError, "3000"):
            pr_overlap.overlaps(api, "a/r", "mine", {"x"})


if __name__ == "__main__":
    unittest.main()
