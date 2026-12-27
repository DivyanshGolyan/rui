from contextlib import chdir, contextmanager
import hashlib
import json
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

    @contextmanager
    def evidence_checkout(self, after_test="true"):
        with TemporaryDirectory() as directory, chdir(directory):
            root = Path(directory)
            git_command.git("init", "-q", "-b", "main")
            (root / "clients" / "ts").mkdir(parents=True)
            for text in ("first", "second"):
                (root / "README.md").write_text(text)
                git_command.git("add", "README.md")
                git_command.git("-c", "user.name=Policy", "-c", "user.email=policy@example.invalid", "commit", "-qm", text)
            source = git_command.git("rev-parse", "HEAD")
            (root / "calls").touch()
            npm = root / "npm"
            npm.write_text('#!/bin/sh\nset -e\nif [ "$1" = --version ]; then echo 1; exit 0; fi\n'
                           'echo "$*" >> "$RUNNER_TEMP/calls"\n'
                           f'if [ "$1" = test ]; then {after_test}; fi\n')
            npm.chmod(0o755)
            for tool in ("node", "openssl"):
                (root / tool).symlink_to(npm)
            gh = root / "gh"
            gh.write_text("#!/bin/sh\necho '{\"artifacts\": []}'\n")
            gh.chmod(0o755)
            env = dict(PATH=f"{root}:{os.defpath}", GITHUB_OUTPUT=str(root / "output"), RUNNER_TEMP=directory,
                       ImageOS="test", ImageVersion="1", RUNNER_ARCH="test", GITHUB_RUN_ID="42", GITHUB_RUN_ATTEMPT="1",
                       GITHUB_SHA=source, GITHUB_REF="refs/heads/main", GITHUB_EVENT_NAME="schedule", RUI_CI_VERIFIED_TYPESCRIPT="true",
                       GITHUB_REPOSITORY="example/rui", GITHUB_REPOSITORY_ID="7", GH_TOKEN="", GIT_ALLOW_PROTOCOL="file")
            yield root, env

    def run_policy(self, env, *args):
        result = subprocess.run([sys.executable, "-B", owner.__file__, *args], env=env, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def earlier_promotion(self, root, env, during_download):
        self.run_policy(env)
        output = root / "output"
        name = output.read_text().strip().split("=", 1)[1]
        archive = root / "result.zip"
        receipt = root / owner.RESULT
        with zipfile.ZipFile(archive, "w") as bundle:
            bundle.write(receipt, owner.RESULT)
        receipt.unlink()
        output.unlink()
        (root / "calls").write_text("")
        producer = dict(id=42, head_branch="main", head_sha=env["GITHUB_SHA"], repository_id=7, head_repository_id=7)
        run = dict(producer, repository={"id": 7}, head_repository={"id": 7}, path=policy_evidence.WORKFLOW,
                   event="schedule", run_attempt=1, status="completed")
        artifact = dict(id=5, name=name, workflow_run=producer, expired=False, created_at="2", size_in_bytes=archive.stat().st_size,
                        digest="sha256:" + hashlib.sha256(archive.read_bytes()).hexdigest())
        step = dict(name=owner.PUBLISH_STEP, conclusion="success", started_at="1", completed_at="3")
        job = dict(name=policy_evidence.POLICY_JOB, conclusion="success", steps=[step])
        (root / "gh").write_text('#!/bin/sh\ncase "$2" in\n'
                                 f"*/artifacts*) echo '{json.dumps(dict(artifacts=[artifact]))}' ;;\n"
                                 f"*/jobs*) echo '{json.dumps(dict(jobs=[job]))}' ;;\n"
                                 f"*/runs/42) echo '{json.dumps(run)}' ;;\n"
                                 "*) exit 1 ;;\nesac\n")
        curl = root / "curl"
        curl.write_text(f"#!/bin/sh\nset -e\n{during_download}\ncat result.zip\n")
        curl.chmod(0o755)
        git_command.git("-c", "user.name=Policy", "-c", "user.email=policy@example.invalid", "commit", "--allow-empty", "-qm", "candidate")
        env.update(GITHUB_RUN_ID="43", GITHUB_SHA=git_command.git("rev-parse", "HEAD"))

    def test_pr_handoff_names_the_verified_commit_even_if_the_checkout_moves_during_lookup(self):
        with self.evidence_checkout() as (root, env):
            self.earlier_promotion(root, env, "git switch -q --detach HEAD~2")
            env["GITHUB_EVENT_NAME"] = "pull_request"
            self.run_policy(env, "--verify-pr")
            handoff = (root / "output").read_text().strip()
            self.assertNotEqual(git_command.git("rev-parse", "HEAD"), env["GITHUB_SHA"])
            self.assertEqual(handoff, "reused-source=" + env["GITHUB_SHA"])
            env["RUI_VERIFIED_TYPESCRIPT_SOURCE"] = handoff.split("=", 1)[1]
            self.run_policy(env)
            self.assertIn("test", (root / "calls").read_text().splitlines())

    def test_main_reuses_earlier_evidence_only_if_inputs_stay_clean_during_lookup(self):
        for change, fresh in (("true", False), ("echo edited > README.md", True)):
            with self.subTest(change=change), self.evidence_checkout() as (root, env):
                self.earlier_promotion(root, env, change)
                self.assertIn("verified by Promote run 42", self.run_policy(env))
                self.assertEqual("test" in (root / "calls").read_text().splitlines(), fresh)
                self.assertFalse((root / "output").exists())

    def test_publish_requires_the_same_readable_policy_inputs_after_npm(self):
        for change, publish in (("touch ../../unrelated", True), ("touch added.ts", False),
                                ("git switch -q --detach HEAD^", False), ("echo invalid > ../../.git/index", False)):
            with self.subTest(change=change), self.evidence_checkout(change) as (root, env):
                self.run_policy(env)
                self.assertIn("test", (root / "calls").read_text().splitlines())
                output, result = root / "output", root / owner.RESULT
                if publish:
                    self.assertIn("typescript-artifact=", output.read_text())
                    self.assertEqual(json.loads(result.read_text())["source"], env["GITHUB_SHA"])
                else:
                    self.assertFalse(output.exists())
                    self.assertFalse(result.exists())

    def test_live_native_client_tests_and_other_publishers_take_the_fresh_path(self):
        main = dict(RUI_CI_VERIFIED_TYPESCRIPT="true", GITHUB_REF="refs/heads/main", GITHUB_EVENT_NAME="schedule",
                    GITHUB_RUN_ATTEMPT="1", RUI_BINARY="./rui")
        self.assertEqual((None, None), owner.previous(main))
        self.assertEqual((None, None), owner.previous(main, verify_pr=True))
        self.assertEqual((None, None), owner.previous(dict(main, RUI_BINARY="", GITHUB_REF="refs/heads/topic")))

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
