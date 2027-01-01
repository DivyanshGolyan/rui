import unittest

import codex_instructions as codex


class ArchivedInstructionsTest(unittest.TestCase):
    def test_archived_copies_are_codex_templates_plus_the_listed_edits(self):
        for name in codex.TEMPLATES:
            with self.subTest(template=name):
                self.assertEqual(codex.archived(name), codex.built(name),
                                 "run: python3 tests/ci/codex_instructions.py write")

    def test_vendored_templates_have_the_pinned_codex_digests(self):
        self.assertEqual(set(codex.PINNED_SHA256), set(codex.TEMPLATES))
        for name in codex.TEMPLATES:
            with self.subTest(template=name):
                self.assertEqual(codex.sha256(codex.vendored(name)), codex.PINNED_SHA256[name],
                                 "codex/ must hold Codex's bytes; run: python3 tests/ci/codex_instructions.py verify")

    def test_every_edit_changes_a_listed_template(self):
        for templates, old, new in codex.parse_edits(codex.EDITS.read_text(encoding="utf-8")):
            self.assertNotEqual(old, new)

    def test_an_edit_must_match_exactly_one_whole_line_run(self):
        upstream = "one\ntwo\none\nthree\n"
        cases = (("@ luna\n-one\n+uno\n", "matches 2 places"),
                 ("@ luna\n-tw\n+dos\n", "matches 0 places"),
                 ("@ luna\n+dos\n", "without '-' lines"),
                 ("@ moon\n-two\n", "bad template list"),
                 ("@ luna\n+dos\n-two\n", "expected '-' lines"),
                 ("stray\n@ luna\n-two\n", "text before"))
        for edits, message in cases:
            with self.subTest(edits=edits), self.assertRaisesRegex(codex.EditError, message):
                codex.apply("luna", upstream, codex.parse_edits("# note\n" + edits))
        self.assertEqual(codex.apply("luna", upstream, codex.parse_edits("# note\n@ luna sol\n-two\n-one\n+2\n")),
                         "one\n2\nthree\n")
        self.assertEqual(codex.apply("terra-astra", upstream, codex.parse_edits("\n@ luna\n-two\n")), upstream)

    def test_an_edit_matches_a_final_line_without_a_newline(self):
        cases = (("@ luna\n-three\n+3\n", "one\nthree", "one\n3"),
                 ("@ luna\n-\n-three\n", "one\n\nthree", "one"),
                 ("@ luna\n-one\n+1\n", "one\nthree", "1\nthree"))
        for edits, upstream, built in cases:
            with self.subTest(edits=edits, upstream=upstream):
                self.assertEqual(codex.apply("luna", upstream, codex.parse_edits("\n" + edits)), built)


if __name__ == "__main__":
    unittest.main()
