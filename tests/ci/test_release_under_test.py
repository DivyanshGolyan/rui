import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import unittest

import release_under_test

SCRIPT = Path(__file__).with_name("release_under_test.py")
VERSION, SHA = "0.80.0", "a" * 40


class FetchTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(self.root)], check=True)

    def fixture(self, case, failures, reports, corrupt):
        root = self.root / case
        built, bin_dir = root / "artifact", root / "bin"
        executable = built / "rui-0.80.0-linux-x86_64/bin/rui"
        executable.parent.mkdir(parents=True)
        bin_dir.mkdir()
        executable.write_text(f"#!/bin/sh\necho {shlex.quote(reports)}\n")
        executable.chmod(0o755)
        archive = root / "artifact.tar.gz"
        if corrupt:
            archive.write_bytes(b"not a gzip archive")
        else:
            with tarfile.open(archive, "w:gz") as tar:
                tar.add(built / "rui-0.80.0-linux-x86_64", arcname="rui-0.80.0-linux-x86_64")
        calls = root / "calls"
        gh = bin_dir / "gh"
        gh.write_text(textwrap.dedent(f"""\
            #!/bin/sh
            echo "$*" >> {shlex.quote(str(calls))}
            echo "gh progress on stdout"
            test "$(wc -l < {shlex.quote(str(calls))})" -gt {failures} || exit 1
            while [ "$1" != --dir ]; do shift; done
            cp {shlex.quote(str(archive))} "$2/rui-0.80.0-linux-x86_64.tar.gz"
            """))
        gh.chmod(0o755)
        return root, calls, bin_dir

    def test_whole_domain(self):
        good = f"rui {VERSION} ({SHA})"
        cases = {
            "immediate success": (0, good, False, [], 1, None),
            "retry success": (2, good, False, [10, 30], 3, None),
            "exhausted retries": (3, good, False, [10, 30], 3, "could not download artifact rui-linux-x86_64"),
            "archive does not extract": (0, good, True, [], 1, "could not extract rui-0.80.0-linux-x86_64.tar.gz"),
            "another release": (0, f"rui {VERSION} ({'b' * 40})", False, [], 1,
                                f"reports 'rui 0.80.0 ({'b' * 40})\\n', not release 0.80.0 at {SHA}"),
            "another version": (0, f"rui 0.80.1 ({SHA})", False, [], 1, "not release 0.80.0 at"),
        }
        for case, (failures, reports, corrupt, waits, downloads, failure) in cases.items():
            with self.subTest(case=case):
                root, calls, bin_dir = self.fixture(case, failures, reports, corrupt)
                destination = root / "out"
                slept = []
                search = os.environ["PATH"]
                os.environ["PATH"] = f"{bin_dir}{os.pathsep}{search}"
                try:
                    path = release_under_test.fetch("7", "o/r", "linux-x86_64", VERSION, SHA, destination,
                                                    sleep=slept.append)
                    outcome = None
                except SystemExit as exit:
                    path, outcome = None, str(exit)
                finally:
                    os.environ["PATH"] = search
                self.assertEqual(slept, waits)
                self.assertEqual(calls.read_text().splitlines(),
                                 [f"run download 7 --repo o/r --name rui-linux-x86_64 --dir {destination}"] * downloads)
                if failure is None:
                    self.assertIsNone(outcome)
                    self.assertEqual(path, (destination / "rui-0.80.0-linux-x86_64/bin/rui").resolve())
                else:
                    self.assertIsNone(path)
                    self.assertIn(failure, outcome)

                calls.unlink()
                script = (f"import sys; sys.argv[1:] = {[VERSION, SHA, str(root / 'command')]!r}; "
                          f"sys.path.insert(0, {str(SCRIPT.parent)!r}); import release_under_test as r; "
                          "r.RETRY_DELAYS = (0, 0); r.PLATFORMS = dict.fromkeys(r.PLATFORMS, 'linux-x86_64'); "
                          "sys.exit(r.main())")
                result = subprocess.run([sys.executable, "-B", "-c", script], capture_output=True, text=True,
                                        check=False, env={**os.environ, "PATH": f"{bin_dir}{os.pathsep}{search}",
                                                          "GITHUB_RUN_ID": "7", "GITHUB_REPOSITORY": "o/r"})
                self.assertIn("gh progress on stdout", result.stderr)
                if failure is None:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout,
                                     f"{(root / 'command/rui-0.80.0-linux-x86_64/bin/rui').resolve()}\n")
                    if failures:
                        self.assertIn("::warning::Artifact download failed; retrying in 0s", result.stderr)
                else:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(result.stdout, "")

    def test_from_archive_name_still_requires_the_expected_commit(self):
        for revision in (SHA, 'b' * 40):
            with self.subTest(revision=revision):
                root, _, bin_dir = self.fixture(revision, 0, f"rui {VERSION} ({revision})", False)
                destination = root / "out"
                search = os.environ["PATH"]
                os.environ["PATH"] = f"{bin_dir}{os.pathsep}{search}"
                try:
                    if revision == SHA:
                        path = release_under_test.fetch("7", "o/r", "linux-x86_64", None, SHA, destination)
                        self.assertEqual(path, destination / f"rui-{VERSION}-linux-x86_64/bin/rui")
                    else:
                        with self.assertRaisesRegex(SystemExit, "not release"):
                            release_under_test.fetch("7", "o/r", "linux-x86_64", None, SHA, destination)
                finally:
                    os.environ["PATH"] = search

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("cc") and shutil.which("objcopy"),
                         "requires a native compiler and GNU objcopy")
    def test_linux_release_debug_companion_matches_the_executable(self):
        name = f"rui-{VERSION}-linux-x86_64"
        executable = self.root / name / "bin/rui"
        executable.parent.mkdir(parents=True)
        subprocess.run(["cc", "-g", "-x", "c", "-o", str(executable), "-"],
                       input="int main(void) { return 0; }\n", text=True, check=True)
        symbols = executable.with_name("rui.debug")
        subprocess.run(["objcopy", "--only-keep-debug", str(executable), str(symbols)], check=True)
        subprocess.run(["objcopy", "--strip-all", f"--add-gnu-debuglink={symbols}", str(executable)], check=True)
        original = symbols.read_bytes()
        executable_digest = executable.read_bytes()
        for expected in (original, b"unrelated debug file"):
            with self.subTest(matches=expected == original):
                symbols.write_bytes(expected)
                with tarfile.open(self.root / f"{name}-debug.tar.gz", "w:gz") as archive:
                    archive.add(symbols, arcname=f"{name}/bin/rui.debug")
                symbols.unlink()
                if expected == original:
                    self.assertEqual(release_under_test.linux_debug_file(executable).read_bytes(), expected)
                else:
                    with self.assertRaisesRegex(ValueError, "does not match"):
                        release_under_test.linux_debug_file(executable)
                self.assertEqual(executable.read_bytes(), executable_digest)


if __name__ == "__main__":
    unittest.main()
