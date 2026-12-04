import unittest

from native_witness_inputs import select_artifacts, verify_promotion


class WitnessInputsTest(unittest.TestCase):
    repo = "example/rui"
    sha = "a" * 40
    promotion = dict(path=".github/workflows/promote.yml", head_branch="main", head_sha=sha,
                     head_repository={"full_name": repo}, run_attempt=3)

    def test_only_exact_main_promote_can_provide_inputs(self):
        self.assertIsNone(verify_promotion(self.promotion, self.repo, self.sha))
        for changes in (dict(head_sha="b" * 40), dict(head_branch="topic"),
                        dict(path=".github/workflows/check.yml"), dict(head_repository={"full_name": "fork/rui"})):
            with self.subTest(changes=changes):
                with self.assertRaisesRegex(ValueError, "exact checkout"):
                    verify_promotion(self.promotion | changes, self.repo, self.sha)

    def test_uses_the_latest_unexpired_observer_from_that_run(self):
        release = dict(id=42, name="rui-darwin-arm64", expired=False)
        observer = dict(id=44, name="compiled-macos-2", expired=False)
        artifacts = [release, dict(id=43, name="compiled-macos-1", expired=False), observer,
                     dict(id=45, name="compiled-macos-3", expired=True)]
        listed = dict(total_count=len(artifacts), artifacts=artifacts)
        self.assertEqual(select_artifacts(listed, 3), (release, observer, 2))
        with self.assertRaisesRegex(ValueError, "later attempt"):
            select_artifacts(listed, 1)

    def test_process_replay_accepts_the_release_without_a_screen_artifact(self):
        release = dict(id=42, name="rui-darwin-arm64", expired=False)
        listed = dict(total_count=1, artifacts=[release])
        self.assertEqual(select_artifacts(listed, 3, observer_required=False), (release, None, None))
        with self.assertRaisesRegex(ValueError, "No unexpired Mac fixture"):
            select_artifacts(listed, 3)
