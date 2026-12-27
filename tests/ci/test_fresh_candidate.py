import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile

from fresh_candidate import Stale, download_bundle, fresh_merge, git, prepare, restore, unpack_bundle

REPO = "o/r"


def pull(head, base="main", state="open"):
    return {"state": state, "base": {"ref": base, "repo": {"full_name": REPO}}, "head": {"sha": head}}


def api_for(states, main="m2", *, pr=None, below=()):
    if pr is None:
        pr = pull("h")
    polls = iter(states)
    current = {}

    def api(method, path):
        if path.endswith("/branches/main"):
            return {"commit": {"sha": main}}
        if "/pulls/" in path:
            current["state"] = next(polls)
            if isinstance(current["state"], Exception):
                raise current["state"]
            mergeable, merge, _ = current["state"]
            return {**pr, "mergeable": mergeable, "merge_commit_sha": merge}
        if path.endswith(f"/pulls?state=open&head=o:{pr['base']['ref']}"):
            return below
        if path.endswith(f"/compare/{main}...h"):
            return {"behind_by": 0}
        if "/commits/" in path:
            return {"parents": [{"sha": current["state"][2]}, {"sha": "h"}]}
        raise AssertionError(path)
    return api


class FreshMergeTest(unittest.TestCase):
    def test_merge_on_current_main_is_used_at_once(self):
        self.assertEqual(fresh_merge(api_for([(True, "x", "m2")]), REPO, 1, "h", sleep=lambda _: None), ("x", "m2"))

    def test_current_preview_requires_an_open_pr_on_main_or_a_contained_stack(self):
        error = subprocess.CalledProcessError(1, "gh", stderr="HTTP 502")
        for retry in (False, True):
            states = ([error] if retry else []) + [(True, "x", "m2")]
            for pr, reason in ((pull("h", state="closed"), "closed"), (pull("h", "other"), "neither main nor")):
                with self.subTest(retry=retry, pr=pr), self.assertRaisesRegex(Stale, reason):
                    prepare(api_for(states, pr=pr), REPO, "1", "h", None)
            with self.subTest(retry=retry, base="lower"):
                api = api_for(states, pr=pull("h", "lower"), below=[pull("m2")])
                self.assertEqual(prepare(api, REPO, "1", "h", None), {"ref": "x", "base": "m2"})
            with self.subTest(retry=retry, base="main"):
                self.assertEqual(prepare(api_for(states), REPO, "1", "h", None), {"ref": "x", "base": "m2"})

    def test_stale_merge_waits_for_github_to_rebuild_it(self):
        sleeps = []
        api = api_for([(True, "old", "m1"), (None, None, None), (True, "new", "m2")])
        self.assertEqual(fresh_merge(api, REPO, 1, "h", sleep=sleeps.append), ("new", "m2"))
        self.assertEqual(len(sleeps), 2)

    def test_api_error_is_retried(self):
        error = subprocess.CalledProcessError(1, "gh", stderr="HTTP 502")
        self.assertEqual(fresh_merge(api_for([error, (True, "x", "m2")]), REPO, 1, "h", sleep=lambda _: None), ("x", "m2"))

    def test_persistent_api_error_names_the_cause(self):
        error = subprocess.CalledProcessError(1, "gh", stderr="HTTP 502")
        with self.assertRaisesRegex(Stale, "HTTP 502"):
            fresh_merge(api_for([error] * 12), REPO, 1, "h", sleep=lambda _: None)

    def test_pushed_pr_fails_instead_of_testing_another_head(self):
        with self.assertRaisesRegex(Stale, "moved"):
            fresh_merge(api_for([(True, "x", "m2")], pr=pull("h2")), REPO, 1, "h", sleep=lambda _: None)

    def test_conflict_with_current_main_fails(self):
        with self.assertRaisesRegex(Stale, "conflicts with main"):
            fresh_merge(api_for([(False, None, None)]), REPO, 1, "h", sleep=lambda _: None)

    def test_merge_never_rebuilt_fails_instead_of_testing_old_main(self):
        with self.assertRaisesRegex(Stale, "did not give"):
            fresh_merge(api_for([(True, "old", "m1")] * 12), REPO, 1, "h", sleep=lambda _: None)


class LocalCandidateTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        old_cwd = Path.cwd()
        self.addCleanup(os.chdir, old_cwd)
        upstream = self.root / 'remote'
        upstream.mkdir()
        os.chdir(upstream)
        git('init', '-b', 'main')
        git('config', 'user.name', 'fixture')
        git('config', 'user.email', 'fixture@example.invalid')
        git('config', 'uploadpack.allowFilter', 'true')
        git('config', 'uploadpack.allowReachableSHA1InWant', 'true')
        Path('shared').write_text('first\nsecond\nthird\nfourth\nlast\n')
        git('add', '.')
        git('commit', '-m', 'base')
        self.old_base = git('rev-parse', 'HEAD')
        git('branch', 'contribution')
        Path('shared').write_text('main\nsecond\nthird\nfourth\nlast\n')
        git('commit', '-am', 'main changed its first line')
        self.main = git('rev-parse', 'HEAD')
        git('switch', 'contribution')
        Path('shared').write_text('first\nsecond\nthird\nfourth\nbranch\n')
        git('commit', '-am', 'PR changed the last line')
        self.head = git('rev-parse', 'HEAD')
        git('update-ref', 'refs/pull/1/head', self.head)
        Path('shared').write_text('conflict\nsecond\nthird\nfourth\nlast\n')
        git('commit', '-am', 'PR conflicts with main')
        self.conflict = git('rev-parse', 'HEAD')
        self.upstream = upstream.as_uri()

    def api(self, method, path):
        if path.endswith('/branches/main'):
            return {'commit': {'sha': self.main}}
        if path.endswith('/pulls/1'):
            return {'state': 'open', 'base': {'ref': 'main', 'repo': {'full_name': REPO}},
                    'mergeable': True, 'merge_commit_sha': self.old_base, 'head': {'sha': self.head}}
        if path.endswith('/commits/' + self.old_base):
            return {'parents': []}
        raise AssertionError(path)

    def clone(self, where):
        root = self.root / where
        git('clone', '--branch', 'main', '--depth=1', '--filter=blob:none', self.upstream, str(root))
        os.chdir(root)

    def planned(self):
        bundle = self.root / 'candidate.bundle'
        self.clone('planner')
        return bundle, prepare(self.api, REPO, '1', self.head, bundle)

    def test_shallow_worker_restores_the_exact_clean_merge(self):
        bundle, receipt = self.planned()
        self.clone('worker')
        git('sparse-checkout', 'set', '--no-cone', 'shared')
        restore(bundle, ref=receipt['ref'], tree=receipt['tree'], base=self.main,
                head=self.head, checksum=receipt['bundle'])
        self.assertEqual(git('rev-parse', 'HEAD'), receipt['ref'])
        self.assertEqual(git('rev-parse', 'HEAD^1'), self.main)
        self.assertEqual(git('rev-parse', 'HEAD^2'), self.head)
        self.assertEqual(Path('shared').read_text(), 'main\nsecond\nthird\nfourth\nbranch\n')

    def test_bundle_digest_and_candidate_tree_are_both_required(self):
        bundle, receipt = self.planned()
        self.clone('worker')
        with self.assertRaisesRegex(Stale, 'digest mismatch'):
            restore(bundle, ref=receipt['ref'], tree=receipt['tree'], base=self.main,
                    head=self.head, checksum='0' * 64)
        with self.assertRaisesRegex(Stale, 'tree or ordered parents'):
            restore(bundle, ref=receipt['ref'], tree=self.old_base, base=self.main,
                    head=self.head, checksum=receipt['bundle'])
        self.assertEqual(git('rev-parse', 'HEAD'), self.main)

    def stacked(self, below, behind=0):
        def api(method, path):
            if path.endswith('/pulls/1'):
                return {'state': 'open', 'base': {'ref': 'lower', 'sha': 'l', 'repo': {'full_name': REPO}},
                        'mergeable': True, 'merge_commit_sha': self.old_base, 'head': {'sha': self.head}}
            if '/pulls?state=open&head=o:lower' in path:
                return below
            if '/compare/lh...' in path:
                return {} if behind is None else {'behind_by': behind}
            return self.api(method, path)
        self.clone('planner')
        return prepare(api, REPO, '1', self.head, self.root / 'candidate.bundle')

    def test_a_stacked_pr_is_checked_merged_onto_main(self):
        receipt = self.stacked([pull("lh")])
        self.assertEqual(git('show', '-s', '--format=%P', receipt['ref']), f'{self.main} {self.head}')

    def test_a_stack_must_reach_main_through_open_prs_it_contains(self):
        with self.assertRaisesRegex(Stale, 'neither main nor'):
            self.stacked([])
        os.chdir(self.root)
        shutil.rmtree(self.root / 'planner')
        with self.assertRaisesRegex(Stale, 'behind lower'):
            self.stacked([pull("lh")], behind=1)

    def test_a_stacked_pr_fails_at_once_without_a_local_merge(self):
        with self.assertRaisesRegex(Stale, 'stacked PR onto main locally'):
            self.stacked([pull("lh")], behind=None)

    def test_fetched_head_must_match_the_pr(self):
        self.head = self.conflict
        with self.assertRaisesRegex(Stale, 'fetched PR head moved'):
            self.planned()

    def test_local_conflict_cannot_be_bundled_even_when_preview_claims_clean(self):
        git('update-ref', 'refs/pull/1/head', self.conflict)
        self.head = self.conflict
        with self.assertRaisesRegex(Stale, 'conflicts with main'):
            self.planned()
        self.assertFalse((self.root / 'candidate.bundle').exists())

    def test_retargeting_during_the_local_merge_invalidates_the_candidate(self):
        targets = iter(('main', 'other'))

        def retargeted(method, path):
            if path.endswith('/pulls?state=open&head=o:other'):
                return []
            result = self.api(method, path)
            if path.endswith('/pulls/1'):
                result['base']['ref'] = next(targets)
            return result

        self.clone('planner')
        with self.assertRaisesRegex(Stale, 'neither main nor'):
            prepare(retargeted, REPO, '1', self.head, self.root / 'candidate.bundle')

    def test_main_moving_during_the_local_merge_refuses_the_old_candidate(self):
        calls = 0

        def moved(method, path):
            nonlocal calls
            if path.endswith('/branches/main'):
                calls += 1
                if calls == 2:
                    return {'commit': {'sha': self.old_base}}
            return self.api(method, path)

        self.clone('planner')
        with self.assertRaisesRegex(Stale, 'Main moved'):
            prepare(moved, REPO, '1', self.head, self.root / 'candidate.bundle')


class BundleDownloadTest(unittest.TestCase):
    def test_bundle_from_a_different_run_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            bundle = Path(directory) / 'candidate.bundle'
            endpoint = f'repos/{REPO}/actions/artifacts/30'

            def api(method, path):
                self.assertEqual((method, path), ('GET', endpoint))
                return {'workflow_run': {'id': 10}, 'expired': False}

            with self.assertRaisesRegex(Stale, 'unavailable in this run'):
                download_bundle(api, REPO, '11', '30', bundle)
            self.assertFalse(bundle.exists())

    def test_archive_must_contain_only_the_expected_bundle(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            bundle, archive = root / 'candidate.bundle', root / 'archive.zip'
            with zipfile.ZipFile(archive, 'w') as uploaded:
                uploaded.writestr('candidate.bundle', b'payload')
            unpack_bundle(archive, bundle)
            self.assertEqual(bundle.read_bytes(), b'payload')

            with zipfile.ZipFile(archive, 'a') as uploaded:
                uploaded.writestr('unexpected', b'payload')
            with self.assertRaisesRegex(Stale, 'exactly one bundle'):
                unpack_bundle(archive, bundle)


if __name__ == "__main__":
    unittest.main()
