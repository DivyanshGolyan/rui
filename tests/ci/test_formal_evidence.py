"""The Promote policy worker's evidence carrier and its fresh-run boundary."""

from contextlib import chdir, redirect_stdout
import hashlib
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
import zipfile

import formal_evidence as owner
import git_command
import policy_evidence as carrier
from test_formal_models import check


class FormalEvidenceTest(unittest.TestCase):
    def setUp(self):
        self.directory = Path(self.enterContext(TemporaryDirectory()))
        self.archive = self.directory / "archive.zip"
        self.inputs = {"inputs": "formal source tree", "image": ["ubuntu24", "image1", "X64"],
                       "java": ["runtime"], "tlc": "pinned", "cases": {"models": ["ownership"]}}
        self.receipt = {"inputs": self.inputs, "source": "source", "run": 10, "passed": True}

    def write(self, receipt, *, extra=False):
        with zipfile.ZipFile(self.archive, "w") as bundle:
            bundle.writestr(owner.RESULT, carrier.encode(receipt))
            if extra:
                bundle.writestr("unrelated.json", "{}")
        return "sha256:" + hashlib.sha256(self.archive.read_bytes()).hexdigest()

    def archive_matches(self, digest, expected):
        return carrier.verified_archive(self.archive, digest, expected, owner.RESULT)

    def test_verdict_requires_the_exact_archive_and_complete_matching_claim(self):
        digest = self.write(self.receipt)
        self.assertTrue(self.archive_matches(digest, self.receipt))
        for field, value in (("inputs", "changed model"), ("image", ["ubuntu24", "image2", "X64"]),
                             ("java", ["changed runtime"]), ("tlc", "different jar"), ("cases", {})):
            with self.subTest(field=field):
                changed = dict(self.receipt, inputs=dict(self.inputs, **{field: value}))
                self.assertFalse(self.archive_matches(digest, changed))
        for field, value in (("passed", False), ("source", "other"), ("run", 11)):
            with self.subTest(field=field):
                self.assertFalse(self.archive_matches(digest, dict(self.receipt, **{field: value})))

    def test_unavailable_invalid_or_augmented_archives_are_misses(self):
        self.assertFalse(self.archive_matches("sha256:" + "0" * 64, self.receipt))
        digest = self.write(self.receipt, extra=True)
        self.assertFalse(self.archive_matches(digest, self.receipt))
        self.archive.write_bytes(b"not a valid archive")
        self.assertFalse(self.archive_matches(digest, self.receipt))
        verified_garbage = "sha256:" + hashlib.sha256(self.archive.read_bytes()).hexdigest()
        self.assertFalse(self.archive_matches(verified_garbage, self.receipt))

    def test_only_the_completed_earlier_main_promotion_can_supply_evidence(self):
        git_command.git("init", "-q", cwd=self.directory)
        for message in ("producer", "consumer"):
            git_command.git("-c", "user.name=Policy", "-c", "user.email=policy@example.invalid", "commit",
                            "--quiet", "--allow-empty", "-m", message, cwd=self.directory)
        source = git_command.git("rev-parse", "HEAD", cwd=self.directory)
        earlier = git_command.git("rev-parse", "HEAD^", cwd=self.directory)
        run = dict(head_branch="main", head_sha=earlier, repository={"id": 7}, head_repository={"id": 7},
                   path=carrier.WORKFLOW, event="schedule", status="completed", run_attempt=1)
        producer = dict(id=10, head_branch="main", head_sha=earlier, repository_id=7, head_repository_id=7)
        with chdir(self.directory):
            self.assertTrue(carrier.trusted_run(run, producer, 7, source, 11))
            self.assertFalse(carrier.trusted_run(run, producer, 7, source, 10))
            self.assertFalse(carrier.trusted_run(run, producer, 7, earlier, 11))
            self.assertFalse(carrier.trusted_run(run, producer, 8, source, 11))
            for field, value in (("status", "in_progress"), ("run_attempt", 2), ("head_branch", "feature"),
                                 ("path", ".github/workflows/check.yml"), ("event", "pull_request"),
                                 ("head_repository", {"id": 8})):
                with self.subTest(field=field):
                    self.assertFalse(carrier.trusted_run(dict(run, **{field: value}), producer, 7, source, 11))

    def test_publish_step_must_pass_on_the_policy_worker_that_created_the_archive(self):
        created = "2026-12-04T23:00:02Z"
        step = dict(name=owner.PUBLISH_STEP, conclusion="success", started_at="2026-12-04T23:00:01Z",
                    completed_at="2026-12-04T23:00:03Z")
        job = dict(name=carrier.POLICY_JOB, conclusion="success", steps=[step])
        self.assertTrue(carrier.published_by_policy([job], created, owner.PUBLISH_STEP))
        self.assertFalse(carrier.published_by_policy([job], "2026-12-04T23:00:04Z", owner.PUBLISH_STEP))
        self.assertFalse(carrier.published_by_policy([dict(job, name="policy")], created, owner.PUBLISH_STEP))
        self.assertFalse(carrier.published_by_policy([dict(job, conclusion="failure")], created, owner.PUBLISH_STEP))
        self.assertFalse(carrier.published_by_policy([dict(job, steps=[dict(step, conclusion="skipped")])], created, owner.PUBLISH_STEP))

    def test_untrusted_or_unavailable_current_checkout_selects_fresh_execution(self):
        context = dict(RUI_CI_VERIFIED_FORMAL="true", GITHUB_REF="refs/heads/main", GITHUB_RUN_ATTEMPT="1",
                       GITHUB_EVENT_NAME="schedule", GITHUB_SHA="not-the-checkout")
        for field, value in (("RUI_CI_VERIFIED_FORMAL", "false"), ("GITHUB_REF", "refs/heads/feature"),
                             ("GITHUB_RUN_ATTEMPT", "2"), ("GITHUB_EVENT_NAME", "pull_request")):
            with self.subTest(field=field):
                self.assertEqual((False, None), owner.previous(check, dict(context, **{field: value})))
        with redirect_stdout(StringIO()) as log:
            self.assertEqual((False, None), owner.previous(check, context))
        self.assertIn("run all cases", log.getvalue())

    def test_fresh_negative_result_publishes_nothing_and_failed_publication_is_diagnosed(self):
        claim = "verified-formal", self.receipt
        receipt = self.directory / owner.RESULT
        output = self.directory / "output"
        context = dict(RUNNER_TEMP=str(self.directory), GITHUB_OUTPUT=str(output))
        failure = ["OnlyLatestOwnerWrites breaks"]
        carrier.publish(claim, failure, context, entry=owner.RESULT, output_key="formal-artifact")
        self.assertEqual(failure, ["OnlyLatestOwnerWrites breaks"])
        self.assertFalse(receipt.exists())
        self.assertFalse(output.exists())
        with redirect_stdout(StringIO()) as log:
            carrier.publish(claim, [], dict(context, RUNNER_TEMP=str(self.directory / "absent")),
                            entry=owner.RESULT, output_key="formal-artifact")
        self.assertIn("publication unavailable", log.getvalue())
        self.assertFalse(output.exists())
        carrier.publish(claim, [], context, entry=owner.RESULT, output_key="formal-artifact")
        self.assertEqual(receipt.read_text(), carrier.encode(self.receipt))
        self.assertEqual(output.read_text(), "formal-artifact=verified-formal\n")
