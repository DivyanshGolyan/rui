from pathlib import Path
import subprocess
import tempfile
import unittest

import trusted_main
from test_trusted_main import tree_with_missing_blob
from sentence_lines import ROOT, documents, findings, reflow, rendered

HAZARDS = (
    "A | B\n--- | ---\nOne. Two | Three. Four",
    "Intro. Name | Value\n--- | ---\nx | y",
    "Done. ***", "Done. ___", "Steps follow. - not a list", "See this. # not a heading",
    "Items. 1. not a list", "Quote. > not a quote", "Line. ===",
    "```\n~~~\nA. B\n```", "````\n```\nA. B\n```\n````", "    ```\n\nPara. Two\n\n```\nIn. Fence\n```",
    "<pre>\nA. B\n</pre>", "<details>\nA. B\n</details>", "\tCode. More here", "-     code. Foo",
    "[x](<a. B>) end", '[x](u "T. U") end', "[a]: /u 'T. U'\n\n[a]", 'An <b title="A. B">x</b> y',
    "A <!-- c. D --> e", "Run `a. B` now.", "``x ` y. Z`` b. C", "Hard break. Kept  \nNext",
    "- First. Second.\n  1. Third. Fourth.", "> Quoted. Second.", "Use e.g. Zig here.",
)


def main_documents(root):
    main = subprocess.run(["git", "-C", str(root), "rev-parse", "--verify", "--quiet", "refs/remotes/origin/main"],
                          capture_output=True, text=True)
    if main.returncode == 1:
        raise unittest.SkipTest("no origin/main in this checkout to compare documents against")
    main.check_returncode()
    base = main.stdout.strip()
    for path in documents(root):
        name = path.relative_to(root).as_posix()
        source = trusted_main.text(root, base, name)
        if source is not None:
            yield name, source.replace("\r\n", "\n").replace("\r", "\n")


class SentenceLinesTest(unittest.TestCase):
    def test_findings_report_explicit_files_without_rewriting(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "example.md"
            source = "One sentence. Another sentence.\n"
            path.write_text(source)
            self.assertEqual(list(findings([path])), [f"{path}:1"])
            self.assertEqual(path.read_text(), source)
            path.write_text(reflow(source))
            self.assertEqual(path.read_text(), "One sentence.\nAnother sentence.\n")
            self.assertEqual(list(findings([path])), [])

    def test_default_documents_select_inventory_not_layout(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name in ("README.md", "AGENTS.md", "docs/guide.md", "research/notes.md", "THIRD_PARTY_NOTICES.md"):
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("One sentence. Another sentence.\n")
            self.assertEqual(documents(root), [root / "AGENTS.md", root / "README.md", root / "docs/guide.md"])

    def test_rewrite_never_changes_what_renders(self):
        for source in HAZARDS:
            with self.subTest(source=source):
                self.assertEqual(rendered(reflow(source)), rendered(source))
                self.assertEqual(reflow(reflow(source)), reflow(source))

    def test_main_documents_distinguish_missing_ref_new_document_and_unreadable_blob(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            trusted_main.git(root, "init", "-q")
            (root / "new.md").write_text("New document.")
            (root / "old.md").write_bytes(b"First. Second.\r\n")
            tree = tree_with_missing_blob(root, "old.md")
            trusted_main.git(root, "tag", "refs/remotes/origin/main", tree)
            with self.subTest(case="missing main"), self.assertRaises(unittest.SkipTest):
                list(main_documents(root))
            trusted_main.git(root, "update-ref", "refs/remotes/origin/main", tree)
            with self.subTest(case="unreadable document"), self.assertRaises(subprocess.CalledProcessError):
                list(main_documents(root))
            trusted_main.git(root, "hash-object", "-w", "old.md")
            self.assertEqual(list(main_documents(root)), [("old.md", "First. Second.\n")])

    def test_rewritten_documents_render_as_on_main(self):
        for name, source in main_documents(ROOT):
            with self.subTest(document=name):
                self.assertEqual(rendered(reflow(source)), rendered(source))

    def test_splits_a_paragraph_at_each_sentence(self):
        self.assertEqual(reflow("One thing. Two things! `Three` things? [Four](x) things."),
                         "One thing.\nTwo things!\n`Three` things?\n[Four](x) things.")

    def test_keeps_code_spans_and_lowercase_continuations_whole(self):
        for line in ("Run `a. B` now.", "``x ` y. Z`` b.", "It ends here. then lower case"):
            self.assertEqual(reflow(line), line)

    def test_continuations_sit_under_their_text(self):
        self.assertEqual(reflow("- First. Second.\n  1. Third. Fourth.\n\n> Quoted. Second."),
                         "- First.\n  Second.\n  1. Third.\n     Fourth.\n\n> Quoted.\n> Second.")


if __name__ == "__main__":
    unittest.main()
