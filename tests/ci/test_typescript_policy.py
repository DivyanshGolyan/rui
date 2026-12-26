from contextlib import chdir
import hashlib
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

import formal_evidence
import git_command
import policy_evidence
import typescript_policy as owner


class TypescriptPolicyTest(unittest.TestCase):
    def test_pr_proof_is_only_for_the_verified_source_without_a_native_binary(self):
        environment = dict(GITHUB_EVENT_NAME="pull_request", RUI_VERIFIED_TYPESCRIPT_SOURCE="verified-merge")
        self.assertTrue(owner.verified_pr_checkout(environment, "verified-merge"))
        self.assertFalse(owner.verified_pr_checkout(environment, "different-merge"))
        self.assertFalse(owner.verified_pr_checkout(dict(environment, RUI_BINARY="./rui"), "verified-merge"))
        self.assertFalse(owner.verified_pr_checkout(dict(environment, GITHUB_EVENT_NAME="schedule"), "verified-merge"))

    def test_proof_cannot_cover_changed_working_tree_inputs(self):
        with TemporaryDirectory() as directory, chdir(directory):
            git_command.git("init", "-q")
            example = Path("README.md")
            inventory = Path("release/platforms.json")
            inventory.parent.mkdir()
            inventory.write_text("{}")
            example.write_text("original example")
            git_command.git("add", str(example), str(inventory))
            git_command.git("-c", "user.name=Policy", "-c", "user.email=policy@example.invalid", "commit", "-qm", "example")
            self.assertTrue(owner.clean_inputs())
            inventory.write_text('{"linux-arm64": {}}')
            self.assertFalse(owner.clean_inputs())
            inventory.write_text("{}")
            example.write_text("different example")
            self.assertFalse(owner.clean_inputs())
            git_command.git("add", str(example))
            self.assertFalse(owner.clean_inputs())
            example.write_text("original example")
            self.assertFalse(owner.clean_inputs())

    def test_verified_source_skips_npm_only_for_readable_unchanged_inputs(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            git_command.git("init", "-q", cwd=root)
            git_command.git("config", "status.showUntrackedFiles", "no", cwd=root)
            (root / ".gitignore").write_text("node_modules/\n")
            git_command.git("add", ".gitignore", cwd=root)
            git_command.git("-c", "user.name=Policy", "-c", "user.email=policy@example.invalid", "commit", "-qm", "base", cwd=root)
            client = root / "clients" / "ts"
            src = client / "src"
            src.mkdir(parents=True)
            npm = root / "npm"
            npm.write_text("#!/bin/sh\nexit 23\n")
            npm.chmod(0o755)
            environment = dict(PATH=f"{root}:{os.defpath}", GITHUB_EVENT_NAME="pull_request",
                               RUI_VERIFIED_TYPESCRIPT_SOURCE=git_command.git("rev-parse", "HEAD", cwd=root))

            def check(expected):
                result = subprocess.run([sys.executable, "-B", owner.__file__], cwd=root, env=environment,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                return result

            check(0)
            for added, expected in ((client / "node_modules/pkg/index.js", 0),
                                    (src / "added.ts", 23), (client / "test/added.test.ts", 23)):
                added.parent.mkdir(parents=True, exist_ok=True)
                added.touch()
                with self.subTest(path=added):
                    check(expected)
                added.unlink()
            with self.subTest(failure="unreadable untracked source"):
                mode = src.stat().st_mode
                hidden = src / "hidden.ts"
                hidden.touch()
                try:
                    src.chmod(0o111)
                    if os.access(src, os.R_OK):
                        self.skipTest("requires directory read restrictions")
                    result = check(23)
                    self.assertIn(src.relative_to(root).as_posix(), result.stdout + result.stderr)
                finally:
                    src.chmod(mode)
                    hidden.unlink()
            index = root / ".git/index"
            saved = index.read_bytes()
            index.write_bytes(b"invalid index")
            with self.subTest(failure="status"):
                check(23)
            index.write_bytes(saved)
            git_command.git("symbolic-ref", "HEAD", "refs/heads/unborn", cwd=root)
            with self.subTest(failure="HEAD"):
                check(23)

    def test_live_native_client_tests_and_other_publishers_take_the_fresh_path(self):
        main = dict(RUI_CI_VERIFIED_TYPESCRIPT="true", GITHUB_REF="refs/heads/main", GITHUB_EVENT_NAME="schedule",
                    GITHUB_RUN_ATTEMPT="1", RUI_BINARY="./rui")
        self.assertEqual((False, None), owner.previous(main))
        self.assertEqual((False, None), owner.previous(main, verify_pr=True))
        self.assertEqual((False, None), owner.previous(dict(main, RUI_BINARY="", GITHUB_REF="refs/heads/topic")))

    def test_fresh_policy_propagates_each_npm_failure_and_stops_at_that_command(self):
        commands = (owner.INSTALL, *owner.CHECKS)
        for failure in (None, *commands):
            with self.subTest(failure=failure), TemporaryDirectory() as directory:
                root = Path(directory)
                client = root / "clients" / "ts"
                client.mkdir(parents=True)
                executable = root / "npm"
                executable.write_text(
                    '#!/bin/sh\n'
                    'test "$PWD" = "$CLIENT" || exit 4\n'
                    'printf "%s\\n" "$*" >> "$CALLS"\n'
                    'if [ "$*" = "$FAILING" ]; then exit 3; fi\n'
                )
                executable.chmod(0o755)
                calls = root / "calls"
                environment = dict(PATH=f"{root}:{os.defpath}", CLIENT=str(client), CALLS=str(calls),
                                   FAILING=" ".join(failure[1:] if failure else ()))
                result = subprocess.run([sys.executable, "-B", owner.__file__], cwd=root,
                                        env=environment, capture_output=True, text=True, timeout=10)
                self.assertEqual(3 if failure else 0, result.returncode, result.stdout + result.stderr)
                expected = commands[:commands.index(failure) + 1] if failure else commands
                self.assertEqual([" ".join(command[1:]) for command in expected], calls.read_text().splitlines())

    def test_another_policy_checks_archive_cannot_supply_a_typescript_verdict(self):
        claim = {"inputs": "same bytes", "source": "source", "run": 10, "passed": True}
        with TemporaryDirectory() as directory:
            path = Path(directory) / "result.zip"
            with zipfile.ZipFile(path, "w") as artifact:
                artifact.writestr(formal_evidence.RESULT, policy_evidence.encode(claim))
            digest = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()
            self.assertTrue(policy_evidence.verified_archive(path, digest, claim, formal_evidence.RESULT))
            self.assertFalse(policy_evidence.verified_archive(path, digest, claim, owner.RESULT))
