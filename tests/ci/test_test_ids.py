"""An identifier may tag several tests of one promise, but each identifier-prefixed test name is unique, so filtering by the full name selects one test."""
import re
import unittest
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TEST = re.compile(r'^\s*test\s*[\( ]\s*"(([A-Z][A-Z0-9]*-\d+) [^"\n]*)"', re.MULTILINE)


def named_tests():
    owners = defaultdict(list)
    for root, suffix in ((ROOT / 'src', '*.zig'), (ROOT / 'build', '*.zig'), (ROOT / 'clients/ts/test', '*.ts')):
        for path in root.rglob(suffix):
            for name, _ in TEST.findall(path.read_text()):
                owners[name].append(path.relative_to(ROOT))
    return owners


class TestIdsTest(unittest.TestCase):
    def test_identifier_prefixed_full_names_are_unique(self):
        duplicates = {name: paths for name, paths in named_tests().items() if len(paths) > 1}
        self.assertEqual(duplicates, {})

    def test_identifier_prefixed_names_have_a_pattern(self):
        self.assertTrue(TEST.search('test "SUI-4 focus stays" {}'))
        self.assertIsNone(TEST.search('test "focus stays" {}'))


if __name__ == '__main__':
    unittest.main()
