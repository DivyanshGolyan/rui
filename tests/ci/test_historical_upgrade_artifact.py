from datetime import UTC, datetime, timedelta
from hashlib import sha256
from io import BytesIO
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

import historical_upgrade_artifact as historical


CLI = Path(historical.__file__).resolve()


SCRIPTED_GITHUB = """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import shutil
import sys

fixture = Path(os.environ['HISTORICAL_TEST_GITHUB'])
if Path(sys.argv[0]).name == 'gh':
    assert len(sys.argv) == 3 and sys.argv[1] == 'api'
    response = json.loads((fixture / 'responses.json').read_text())[sys.argv[2]]
    print(json.dumps(response))
else:
    assert sys.argv[-1].startswith('https://github.example/repos/div/rui/actions/artifacts/')
    assert sys.stdin.read() == 'Authorization: Bearer fixture-token\\n'
    artifact = sys.argv[-1].split('/')[-2]
    with (fixture / 'downloads').open('a') as log:
        print(artifact, file=log)
    bundle = fixture / f'{artifact}.zip'
    if not bundle.exists():
        sys.exit(22)
    with bundle.open('rb') as source:
        shutil.copyfileobj(source, sys.stdout.buffer)
"""


class HistoricalUpgradeArtifactTest(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        self.directory = root / 'restored'
        self.directory.mkdir()
        self.fixture = root / 'github'
        self.fixture.mkdir()
        self.bin = root / 'bin'
        self.bin.mkdir()
        for command in ('gh', 'curl'):
            path = self.bin / command
            path.write_text(SCRIPTED_GITHUB)
            path.chmod(0o700)
        self.now = datetime.now(UTC)
        target = historical.PLATFORMS.get((platform.system(), platform.machine()))
        if target is None:
            self.skipTest('historical fixture targets Linux x86-64 and macOS ARM64')
        self.name = f'rui-historical-install-v1-{target}-{historical.COMPILER}-{historical.SOURCE}'
        self.repository = 'div/rui'
        self.repo_id = 10
        self.head = 'a' * 40
        self.payload = b'Real artifact payload belongs to the trusted build'
        self.run = dict(path=historical.PUBLISHER, event='push', head_branch='main', head_sha=self.head,
                        repository={'id': self.repo_id}, head_repository={'id': self.repo_id})

    def zip(self, inventory):
        output = BytesIO()
        with zipfile.ZipFile(output, 'w') as archive:
            for name in inventory:
                archive.writestr(name, self.payload)
        return output.getvalue()

    def record(self, data, *, artifact_id=1, days=30, **overrides):
        return dict({'id': artifact_id, 'name': self.name, 'digest': 'sha256:' + sha256(data).hexdigest(),
                     'expired': False, 'expires_at': (self.now + timedelta(days=days)).isoformat(),
                     'size_in_bytes': len(data),
                     'workflow_run': dict(id=11, head_repository_id=self.repo_id, repository_id=self.repo_id,
                                          head_branch='main', head_sha=self.head)}, **overrides)

    def restore(self, records, downloads, *, run=None, renewal=False):
        requests = {f'repos/{self.repository}/actions/artifacts?name={self.name}&per_page=10': {'artifacts': records},
                    f'repos/{self.repository}/actions/runs/11': self.run if run is None else run}
        (self.fixture / 'responses.json').write_text(json.dumps(requests))
        for bundle in self.fixture.glob('*.zip'):
            bundle.unlink()
        for artifact_id, data in downloads.items():
            if data is not None:
                (self.fixture / f'{artifact_id}.zip').write_bytes(data)
        log = self.fixture / 'downloads'
        log.unlink(missing_ok=True)
        receipt = self.fixture / 'output'
        receipt.unlink(missing_ok=True)
        result = subprocess.run([sys.executable, '-B', CLI, self.directory, '--min-days', '7' if renewal else '0'],
                                check=True, text=True, capture_output=True,
                                env=dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ['PATH'],
                                         GITHUB_REPOSITORY=self.repository, GITHUB_REPOSITORY_ID=str(self.repo_id),
                                         GITHUB_API_URL='https://github.example', GITHUB_OUTPUT=str(receipt),
                                         HISTORICAL_TEST_GITHUB=str(self.fixture), GH_TOKEN='fixture-token'), timeout=10)
        outputs = dict(line.split('=', 1) for line in receipt.read_text().splitlines())
        self.assertEqual(outputs['name'], self.name)
        self.assertEqual(outputs['source'], historical.SOURCE)
        self.assertEqual(outputs['compiler'], historical.COMPILER)
        self.assertNotIn('fixture-token', result.stdout + result.stderr)
        self.attempts = [int(value) for value in log.read_text().splitlines()] if log.exists() else []
        return Path(outputs['rui']) if outputs['rui'] else None

    def test_fresh_archive_is_restored_for_qualification_and_maintenance(self):
        data = self.zip(['rui'])
        for renewal in (False, True):
            with self.subTest(renewal=renewal):
                binary = self.restore([self.record(data)], {1: data}, renewal=renewal)
                self.assertEqual(binary, self.directory / 'rui')
                self.assertEqual(binary.read_bytes(), self.payload)
                self.assertEqual(binary.stat().st_mode & 0o777, 0o700)
                self.assertEqual(self.attempts, [1])

    def test_unexpired_archive_near_expiry_can_qualify_and_triggers_renewal(self):
        data = self.zip(['rui'])
        record = self.record(data, days=3)
        self.assertIsNone(self.restore([record], {}, renewal=True))
        self.assertEqual(self.attempts, [])
        self.assertIsNotNone(self.restore([record], {1: data}))

    def test_wrong_run_cannot_substitute_for_the_trusted_publisher(self):
        data = self.zip(['rui'])
        for field, value in [('path', '.github/workflows/check.yml'), ('event', 'pull_request'),
                             ('head_branch', 'feature'), ('head_sha', 'b' * 40),
                             ('head_repository', {'id': 20}), ('repository', {'id': 20})]:
            with self.subTest(field=field):
                self.assertIsNone(self.restore([self.record(data)], {}, run=dict(self.run, **{field: value})))
                self.assertEqual(self.attempts, [])
                self.assertEqual(list(self.directory.iterdir()), [])

    def test_missing_or_wrong_artifact_identity_falls_back_to_pinned_source(self):
        data = self.zip(['rui'])
        records = [self.record(data, expired=True), self.record(data, days=-1),
                   self.record(data, name='a-different-platform-or-source'),
                   self.record(data, digest=''), self.record(data, size_in_bytes=0),
                   self.record(data, workflow_run=None)]
        for record in records:
            with self.subTest(record=record):
                self.assertIsNone(self.restore([record], {}))
                self.assertEqual(self.attempts, [])
        self.assertIsNone(self.restore([], {}))

    def test_unusable_archive_does_not_leave_executable_and_older_archive_can_work(self):
        good = self.zip(['rui'])
        unsafe = self.zip(['rui', '../unexpected'])
        wrong = self.zip(['not-rui'])
        for record, data in [(self.record(unsafe), unsafe), (self.record(wrong), wrong),
                             (self.record(good), unsafe),
                             (self.record(good), None)]:
            with self.subTest(record=record, data=type(data)):
                self.assertIsNone(self.restore([record], {1: data}))
                self.assertEqual(self.attempts, [1])
                self.assertEqual(list(self.directory.iterdir()), [])
        binary = self.restore([self.record(good), self.record(good, artifact_id=2)], {1: wrong, 2: good})
        self.assertEqual(self.attempts, [1, 2])
        self.assertEqual(binary.read_bytes(), self.payload)
