from contextlib import chdir
import hashlib
from pathlib import Path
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
            example.write_text("original example")
            git_command.git("add", str(example))
            git_command.git("-c", "user.name=Policy", "-c", "user.email=policy@example.invalid", "commit", "-qm", "example")
            self.assertTrue(owner.clean_inputs())
            example.write_text("different example")
            self.assertFalse(owner.clean_inputs())

    def test_live_native_client_tests_and_other_publishers_take_the_fresh_path(self):
        main = dict(RUI_CI_VERIFIED_TYPESCRIPT="true", GITHUB_REF="refs/heads/main", GITHUB_EVENT_NAME="schedule",
                    GITHUB_RUN_ATTEMPT="1", RUI_BINARY="./rui")
        self.assertEqual((False, None), owner.previous(main))
        self.assertEqual((False, None), owner.previous(main, verify_pr=True))
        self.assertEqual((False, None), owner.previous(dict(main, RUI_BINARY="", GITHUB_REF="refs/heads/topic")))

    def test_another_policy_checks_archive_cannot_supply_a_typescript_verdict(self):
        claim = {"inputs": "same bytes", "source": "source", "run": 10, "passed": True}
        with TemporaryDirectory() as directory:
            path = Path(directory) / "result.zip"
            with zipfile.ZipFile(path, "w") as artifact:
                artifact.writestr(formal_evidence.RESULT, policy_evidence.encode(claim))
            digest = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()
            self.assertTrue(policy_evidence.verified_archive(path, digest, claim, formal_evidence.RESULT))
            self.assertFalse(policy_evidence.verified_archive(path, digest, claim, owner.RESULT))
