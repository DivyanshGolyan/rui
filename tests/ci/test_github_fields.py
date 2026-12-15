import unittest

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
        observed = {'check_run': ('completed', 'check_run.conclusion')}
        generated = fields.generate(document, observed)
        self.assertIn('.path = "check_run.conclusion", .kind = .string, .nullable = true', generated)
        self.assertIn('.values = &.{ "failure", "success" }', generated)
        self.assertNotIn('secret', generated)
        del schemas['run']['properties']['conclusion']
        with self.assertRaisesRegex(ValueError, 'check_run.conclusion'):
            fields.generate(document, observed)

    def test_every_selected_action_must_expose_each_observed_path(self):
        observed = {'check_run': ('created completed', 'check_run.id')}
        actions = ('created', 'completed')
        for present in (actions, ('created',), ('completed',), ()):
            with self.subTest(present=present):
                hooks = {}
                for action in actions:
                    properties = {'action': {'type': 'string', 'enum': [action]}}
                    if action in present:
                        properties['check_run'] = {'properties': {'id': {'type': 'integer'}}}
                    body = {'content': {'application/json': {'schema': {'properties': properties}}}}
                    hooks[f'check-run-{action}'] = {'post': {'requestBody': body}}
                document = {'components': {'schemas': {}}, 'webhooks': hooks}
                if present == actions:
                    self.assertIn('.path = "check_run.id", .kind = .integer', fields.generate(document, observed))
                else:
                    with self.assertRaisesRegex(ValueError, 'check_run.id'):
                        fields.generate(document, observed)

    def test_conflicting_types_reject_generation(self):
        with self.assertRaisesRegex(ValueError, 'job.id'):
            fields.field('job.id', [{'type': 'string'}, {'type': 'integer'}])

    def test_nullable_user_is_traversable(self):
        actor = {'anyOf': [{'type': 'null'}, {'properties': {'login': {'type': 'string'}}}]}
        self.assertEqual(fields.lookup({}, actor, 'login'), ([{'type': 'string'}], False))

    def test_presence_requires_every_parent_but_allows_null_at_the_leaf(self):
        leaf = {'type': ['string', 'null']}
        user = {'required': ['login'], 'properties': {'login': leaf}}
        root = {'required': ['user'], 'properties': {'user': user}}
        self.assertEqual(fields.lookup({}, root, 'user.login'), ([leaf], True))
        user['type'] = ['object', 'null']
        self.assertEqual(fields.lookup({}, root, 'user.login'), ([leaf], False))
        root['required'] = []
        user['type'] = 'object'
        self.assertEqual(fields.lookup({}, root, 'user.login'), ([leaf], False))
