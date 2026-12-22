import re
import unittest
from pathlib import Path

HARNESS_BENCH = Path(__file__).resolve().parents[1]
NAME, MODULE = 'test' 's', 'mixed_' 'workload'
OUTSIDE = re.compile(rf'(?<![\w-]){NAME}/|[\'"]{NAME}[\'"]|{MODULE}')


class IndependenceTest(unittest.TestCase):
    def test_no_file_under_harness_bench_imports_or_names_the_project_tests(self):
        files = [path for path in HARNESS_BENCH.rglob('*') if path.is_file() and '__pycache__' not in path.parts]
        self.assertIn(Path(__file__).resolve(), files)
        found = [f'{path.relative_to(HARNESS_BENCH)}: {match[0]}' for path in files
                 for match in OUTSIDE.finditer(path.read_text(encoding='utf-8', errors='replace'))]
        self.assertEqual(found, [])

    def test_the_pattern_finds_each_way_of_reaching_them(self):
        for text in (f'{NAME}/ci/x.py', f'Join("..", "{NAME}", "ci")', f'import {MODULE}'):
            with self.subTest(text=text):
                self.assertTrue(OUTSIDE.search(text))
        self.assertFalse(OUTSIDE.search('re-run the affected tests'))
