from pathlib import Path
import re
import subprocess
import tempfile
import tokenize
import unittest


ROOT = Path(__file__).resolve().parents[2]
CHECKER = Path(__file__).resolve().relative_to(ROOT).as_posix()
SPAN = re.compile(r"`([^`]+)`")
DOTTED = re.compile(r"([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)(?:\([^()]*\))?")
CASED = re.compile(r"[a-z0-9][A-Z]|^[A-Z]\w*[a-z]")
ZIG_FILE = re.compile(r"[\w./-]+\.zig")


def code_names(span):
    if ZIG_FILE.fullmatch(span):
        return [span.removeprefix("./")]
    match = DOTTED.fullmatch(span)
    parts = match[1].split(".") if match else []
    return parts if any(CASED.search(part) for part in parts) else []


def skill_errors(skills, names):
    errors = []
    for path, text in sorted(skills.items()):
        for number, line in enumerate(text.splitlines(), 1):
            for span in SPAN.findall(line):
                errors.extend(f"{path}:{number}: {name}"
                              for name in code_names(span) if name not in names)
    return list(dict.fromkeys(errors))


def repository_names(root):
    listed = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=root)
    names = set()
    for path in listed.decode().split("\0"):
        file = root / path
        if path.endswith(".md") or not file.is_file():
            continue
        if path == CHECKER:
            with file.open("rb") as source:
                names.update(token.string for token in tokenize.tokenize(source.readline)
                             if token.type == tokenize.NAME)
            continue
        if path.endswith(".zig"):
            names.update((path, file.name))
        names.update(word.decode() for word in re.findall(rb"[A-Za-z_]\w*", file.read_bytes()))
    return names


class SkillNamesTest(unittest.TestCase):
    def test_repository_skills_name_real_code(self):
        skills = {path.relative_to(ROOT).as_posix(): path.read_text()
                  for path in ROOT.glob(".claude/skills/verify-*/**/*.md")}
        self.assertTrue(skills)
        errors = skill_errors(skills, repository_names(ROOT))
        self.assertEqual(errors, [], "Skills name code that no longer exists:\n" + "\n".join(errors))

    def test_checker_identifiers_count_but_example_strings_do_not(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            checker = root / CHECKER
            checker.parent.mkdir(parents=True)
            checker.write_text('class ExampleCheck:\n    example = "removedCall()"\n')
            subprocess.run(["git", "add", CHECKER], cwd=root, check=True)

            skills = {"skill.md": "See `ExampleCheck` and `removedCall()`."}
            self.assertEqual(skill_errors(skills, repository_names(root)), ["skill.md:1: removedCall"])
            (root / "calls.zig").write_text("pub fn removedCall() void {}\n")
            self.assertEqual(skill_errors(skills, repository_names(root)), [])

    def errors(self, line):
        names = {"Store", "closeHeld", "lost", "src/store/access.zig", "access.zig"}
        return skill_errors({"skill.md": f"# Skill\n{line}\n"}, names)

    def test_live_names_pass(self):
        for span in ("closeHeld", "Store", "Store.closeHeld", "closeHeld()", "Store.lost(.now)",
                     "access.zig", "src/store/access.zig", "./src/store/access.zig"):
            with self.subTest(span=span):
                self.assertEqual(self.errors(f"Uses `{span}`."), [])

    def test_removed_names_are_named_with_their_line(self):
        cases = {
            "openGroup": ["openGroup"],
            "Gone.closeHeld": ["Gone"],
            "Store.openGroup()": ["openGroup"],
            "Gone.openGroup": ["Gone", "openGroup"],
            "OAuth": ["OAuth"],
            "HTTPServer": ["HTTPServer"],
            "gone.zig": ["gone.zig"],
            "./src/gone.zig": ["src/gone.zig"],
            "src/access.zig": ["src/access.zig"],
        }
        for span, missing in cases.items():
            with self.subTest(span=span):
                self.assertEqual(self.errors(f"`Store` uses `{span}`."),
                                 [f"skill.md:2: {name}" for name in missing])

    def test_spans_that_are_not_code_names_are_ignored(self):
        for span in ("zig build openGroup", "src/openGroup/", "scripts/openGroup.py", '"openGroup": true',
                     "--openGroup", "$openGroup", "exit.json", "open_group", "OPEN_GROUP", "gone"):
            with self.subTest(span=span):
                self.assertEqual(self.errors(f"Run `{span}`."), [])


if __name__ == "__main__":
    unittest.main()
