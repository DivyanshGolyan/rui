import unittest
from unittest.mock import patch

import github_fields as fields


class GithubFieldsTest(unittest.TestCase):
    def test_generate_only_observable_fields(self):
        leaf = {'type': ['string', 'null'], 'enum': ['success', 'failure', None]}
        schemas = {'run': {'properties': {'conclusion': leaf, 'secret': {'type': 'string'}}}}
        event = {'properties': {
            'action': {'type': 'string', 'enum': ['completed']},
            'check_run': {'allOf': [{'$ref': '#/components/schemas/run'}]},
        }}
        body = {'content': {'application/json': {'schema': event}}}
        document = {'components': {'schemas': schemas},
                    'webhooks': {'check-run-completed': {'post': {'requestBody': body}}}}
        with patch.object(fields, 'OBSERVED', {'check_run': ('completed', 'check_run.conclusion')}):
            generated = fields.generate(document)
            self.assertIn('.path = "check_run.conclusion", .kind = .string, .nullable = true', generated)
            self.assertIn('.values = &.{ "failure", "success" }', generated)
            self.assertNotIn('secret', generated)
            del schemas['run']['properties']['conclusion']
            with self.assertRaisesRegex(ValueError, 'check_run.conclusion'):
                fields.generate(document)

    def test_conflicting_types_reject_generation(self):
        with self.assertRaisesRegex(ValueError, 'job.id'):
            fields.field('job.id', [{'type': 'string'}, {'type': 'integer'}])

    def test_nullable_user_is_traversable(self):
        actor = {'anyOf': [{'type': 'null'}, {'properties': {'login': {'type': 'string'}}}]}
        self.assertEqual(fields.lookup({}, actor, 'login'), [{'type': 'string'}])
