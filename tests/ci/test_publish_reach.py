import io
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

import fixture_reach
import publish_reach
import unit_reach
from select_tests import FIXTURES


class PublicationTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.out = self.root / 'out'
        self.sha = 'a' * 40
        self.fixtures = {'commit': self.sha, 'failed': [], 'fixtures': {target: {} for target in FIXTURES}}
        self.fixtures['fixtures'][next(iter(FIXTURES))] = {'src/x.zig': ['run']}
        self.units = {'commit': self.sha, 'failed': [], 'legs': {leg: {
            'tests': ['one'], 'unrecorded': ['two'], 'inventory': unit_reach.inventory_digest(['one', 'two']),
            'functions': {'src/x.zig': {'run': [0]}}} for leg in unit_reach.LEGS}}

    def publish(self, outcome='success'):
        for name, data in [('fixture', self.fixtures), ('unit', self.units)]:
            (self.root / f'{name}-reach.json').write_text(json.dumps(data))
        publish_reach.publish(self.root, self.out, self.sha, outcome)

    def test_only_the_two_main_recorders_feed_the_publication(self):
        workflow = Path('.github/workflows/fixture-reach.yml').read_text()
        producers, publish = workflow.split('  publish:\n')
        self.assertNotIn('needs:', producers)
        self.assertEqual(producers.count('uses: ./.github/actions/reach'), 2)
        self.assertIn("publish-caches: 'false'", Path('.github/actions/reach/action.yml').read_text())
        self.assertIn('needs: [fixtures, units]', publish)
        self.assertEqual(workflow.count("github.ref == 'refs/heads/main'"), 3)
        for job in ('fixtures', 'units'):
            self.assertIn('artifact-ids: ${{ needs.' + job + '.outputs.artifact }}', publish)
        self.assertEqual(publish.count('digest-mismatch: error'), 2)
        self.assertNotIn('github-token:', publish)
        self.assertIn('name: fixture-reach\n', publish)

    def test_preserves_both_maps_and_unrecorded_tests(self):
        self.publish()
        self.assertEqual(json.loads((self.out / 'fixture-reach.json').read_text()), self.fixtures)
        self.assertEqual(json.loads((self.out / 'unit-reach.json').read_text()), self.units)

    def test_refuses_mixed_commits_incomplete_inventory_and_invalid_indexes(self):
        for field, replacement in [(self.fixtures, {'commit': 'b' * 40}), (self.units, {'commit': 'b' * 40}),
                                   (self.fixtures, {'fixtures': {}}), (self.units, {'legs': {}}),
                                   (self.units['legs']['mysql'], {'unrecorded': []}),
                                   (self.units['legs']['sqlite'], {'functions': {'x': {'run': [1]}}})]:
            with self.subTest(replacement=replacement):
                original = field.copy()
                field.update(replacement)
                with self.assertRaises(ValueError):
                    self.publish()
                self.assertFalse(self.out.exists())
                field.update(original)

    def test_reports_fixture_failures_without_erasing_their_inventory(self):
        self.fixtures['failed'] = [next(iter(FIXTURES))]
        with redirect_stdout(io.StringIO()) as log:
            self.publish()
            self.assertIn('::warning::', log.getvalue())
        self.assertEqual(json.loads((self.out / 'fixture-reach.json').read_text()), self.fixtures)

    def test_failed_recorder_never_publishes_leftover_unit_data(self):
        self.publish('failure')
        self.assertFalse((self.out / 'unit-reach.json').exists())
        self.assertEqual(json.loads((self.out / 'fixture-reach.json').read_text())['unit_failure'], 'failure')
        self.assertIs(fixture_reach.load(self.out / unit_reach.MAP), fixture_reach.UNKNOWN)

    def test_failed_unit_leg_keeps_failure_visible_and_forces_full_fallback(self):
        self.units['failed'] = ['mysql']
        self.publish()
        self.assertFalse((self.out / 'unit-reach.json').exists())
        self.assertEqual(json.loads((self.out / 'fixture-reach.json').read_text())['unit_failure'], ['mysql'])
