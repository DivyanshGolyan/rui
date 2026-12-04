import unittest
from unittest.mock import patch

from native_witness_inputs import inputs


class WitnessInputsTest(unittest.TestCase):
    repo = "example/rui"
    sha = "a" * 40
    promotion = dict(path=".github/workflows/promote.yml", head_branch="main", head_sha=sha,
                     head_repository={"full_name": repo}, run_attempt=3)

    def test_only_exact_main_promote_can_provide_inputs(self):
        for changes in (dict(head_sha="b" * 40), dict(head_branch="topic"),
                        dict(path=".github/workflows/check.yml"), dict(head_repository={"full_name": "fork/rui"})):
            with (self.subTest(changes=changes),
                  patch("native_witness_inputs.compiled.api", return_value=self.promotion | changes) as api):
                with self.assertRaisesRegex(ValueError, "exact checkout"):
                    inputs("123", self.repo, self.sha)
                self.assertEqual(api.call_count, 1)

    def test_uses_the_latest_unexpired_observer_from_that_run(self):
        release = dict(id=42, name="rui-darwin-arm64", expired=False)
        observer = dict(id=44, name="compiled-macos-2", expired=False)
        artifacts = [release, dict(id=43, name="compiled-macos-1", expired=False), observer,
                     dict(id=45, name="compiled-macos-3", expired=True)]
        with patch("native_witness_inputs.compiled.api", side_effect=[
                self.promotion, dict(total_count=len(artifacts), artifacts=artifacts)]):
            self.assertEqual(inputs("123", self.repo, self.sha), (release, observer, 2))
