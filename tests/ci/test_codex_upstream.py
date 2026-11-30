"""Fetches Codex's models.json, so policy runs it only when the vendored copy or its pin changes."""

import unittest

import codex_instructions as codex


class CodexUpstreamTest(unittest.TestCase):
    def test_vendored_templates_are_byte_identical_to_codex_at_the_pinned_commit(self):
        upstream = codex.upstream_templates(codex.CODEX_COMMIT)
        for name in codex.TEMPLATES:
            with self.subTest(template=name):
                self.assertEqual(codex.vendored(name), upstream[name])


if __name__ == "__main__":
    unittest.main()
