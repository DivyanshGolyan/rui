import contextlib
import tempfile
import unittest
from pathlib import Path

import store_linux as linux


class StoreLinuxTest(unittest.TestCase):
    def test_dispatch_accepts_one_kind_of_work_and_only_repository_commits(self):
        with tempfile.TemporaryDirectory() as root, contextlib.chdir(root):
            linux.git('init', '-q', '-b', 'main')
            commit = ('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit',
                      '--no-gpg-sign', '--allow-empty', '-qm')
            linux.git(*commit, 'base')
            base = linux.git('rev-parse', 'HEAD')
            linux.git(*commit, 'head')
            head = linux.git('rev-parse', 'HEAD')
            with self.assertRaisesRegex(ValueError, 'repository branch'):
                linux.revisions(head, base, '')
            linux.git('update-ref', 'refs/remotes/origin/topic', head)
            self.assertEqual(linux.revisions(head, base, ''), {'base': base, 'head': head})
            self.assertEqual(linux.revisions(head, '', 'admission'), {'head': head})
            for args in ((head, base, 'test'), (head, '', ' '), ('main', base, ''), (head, '--help', ''), (base, head, '')):
                with self.subTest(args=args), self.assertRaises(ValueError):
                    linux.revisions(*args)

    def test_a_successful_build_is_not_evidence_of_live_conformance(self):
        with tempfile.TemporaryDirectory() as root:
            record = Path(root) / 'mysql.txt'
            for text in ('prepares=3', 'prepares=3 conformance=0'):
                record.write_text(text)
                with self.assertRaisesRegex(ValueError, 'no MySQL conformance'):
                    linux.check_record(record)
            record.write_text('prepares=3 conformance=1')
            linux.check_record(record)

    def test_comparison_requires_complete_work_and_nonzero_counters(self):
        sqlite = {'engine': 'sqlite', 'profile': 'bench', 'agents': 1000, 'turns': 2, 'calls': 8000, 'loop_cpu_s': 1}
        mysql = sqlite | {'engine': 'mysql', 'server': {'cpu_ms': 10, 'statements': 20}, 'commits': 1}
        linux.validate(sqlite, 'sqlite')
        linux.validate(mysql, 'mysql')
        for change in ({'calls': 7999}, {'engine': 'sqlite'}, {'profile': 'real'}, {'agents': 500, 'turns': 4},
                       {'loop_cpu_s': 0}, {'commits': 0}, {'server': {'cpu_ms': 0, 'statements': 20}},
                       {'server': {'cpu_ms': 10, 'statements': 0}}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                linux.validate(mysql | change, 'mysql')
        with self.assertRaisesRegex(ValueError, 'lost statement digests'):
            linux.validate(mysql, 'mysql', lost=1)
