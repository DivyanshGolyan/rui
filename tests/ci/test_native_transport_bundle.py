from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import maintenance_artifact
import native_transport_bundle as transport


class TransportBundleTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = self.root / 'build-output'
        for name in transport.LIBRARIES:
            path = source / 'lib' / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(name)
        for package, headers in transport.HEADERS.items():
            directory = source / 'include' / package
            directory.mkdir(parents=True)
            for header in headers:
                (directory / header).write_text(header)
        (source / 'lib' / 'unused.so').write_text('outside the link inputs')
        self.binding = {'tools': 'same-tools', 'compiler': 'same-zig'}
        self.bundle = self.root / 'published'
        transport.pack(source, self.bundle, self.binding)

    def test_transport_identity_requires_one_url_and_hash_per_package_in_either_order(self):
        (self.root / 'src').mkdir()
        for name in ('compiler', 'tools', 'src/build_transport.sh', 'src/build_transport_common.sh'):
            (self.root / name).write_text(name)
        self.enterContext(patch.object(transport, 'ROOT', self.root))
        self.enterContext(patch.object(transport.platform, 'system', return_value='Linux'))
        self.enterContext(patch.object(transport.platform, 'machine', return_value='x86_64'))

        def identity(fields):
            (self.root / 'build.zig.zon').write_text('.{ .dependencies = .{ .openssl = .{ .url = "u", .hash = "ssl" }, '
                                                     '.nghttp2 = .{ ' + fields + ' } } }')
            return transport.identity(self.root / 'compiler', self.root / 'tools')['packages']

        self.assertEqual(identity('.hash="h2", .url="v"'), {'nghttp2': 'h2', 'openssl': 'ssl'})
        for fields in ('.hash="h2"', '.url="v"', '.url="v", .hash="h2", .hash="other"'):
            with self.subTest(fields=fields), self.assertRaises(ValueError):
                identity(fields)

    def test_bundle_checks_identity_and_every_input_after_relocation(self):
        relocated = self.bundle.rename(self.root / 'consumer')
        transport.verify(relocated, self.binding)
        self.assertFalse((relocated / 'lib' / 'unused.so').exists())
        with self.assertRaisesRegex(ValueError, 'inputs differ'):
            transport.verify(relocated, dict(self.binding, compiler='another-zig'))
        archive = relocated / 'lib' / 'libssl.a'
        archive.write_bytes(b'altered')
        with self.assertRaisesRegex(ValueError, 'contents differ'):
            transport.verify(relocated, self.binding)

    def archive(self, extra=None):
        archive = self.root / (transport.bundle_names(self.binding)['artifact-name'] + '.zip')
        with zipfile.ZipFile(archive, 'w') as zipped:
            for path in self.bundle.rglob('*'):
                if path.is_file():
                    zipped.write(path, path.relative_to(self.bundle).as_posix())
            if extra:
                zipped.writestr(extra, b'outside the verified transport bundle')
        return archive, 'sha256:' + transport.digest(archive)

    def test_a_durable_artifact_materializes_the_same_verified_transport(self):
        archive, digest = self.archive()
        keys = transport.bundle_names(self.binding)
        self.assertEqual(archive.stem, 'ci-' + keys['key'])
        workflow = (transport.ROOT / '.github/workflows/cache-maintenance.yml').read_text()
        self.assertIn('name: ${{ steps.transport.outputs.artifact-name }}', workflow)
        restored = self.root / 'restored'
        transport.unpack(archive, digest, restored, self.binding)
        transport.verify(restored, self.binding)
        self.assertEqual(transport.inventory(self.bundle, transport.files(self.bundle)),
                         transport.inventory(restored, transport.files(restored)))

    def test_an_unusable_archive_never_leaves_a_candidate_transport_path(self):
        restored = self.root / 'restored'
        archive, digest = self.archive()
        with self.assertRaisesRegex(ValueError, 'archive digest differs'):
            transport.unpack(archive, 'sha256:' + '0' * 64, restored, self.binding)
        with self.assertRaisesRegex(ValueError, 'inputs differ'):
            transport.unpack(archive, digest, restored, dict(self.binding, compiler='another-zig'))
        archive, digest = self.archive('../outside')
        with self.assertRaisesRegex(ValueError, 'Unexpected path'):
            transport.unpack(archive, digest, restored, self.binding)
        self.assertFalse(restored.exists())
        self.assertFalse((self.root / 'outside').exists())

    def test_artifact_must_come_from_the_successful_baseline_publication(self):
        step = dict(name=transport.PUBLISH_STEP, conclusion='success', started_at='2026-12-04T20:12:20Z',
                    completed_at='2026-12-04T20:12:23Z')
        job = dict(name='baseline (ubuntu-24.04, x86_64)', conclusion='success', steps=[step])
        created = '2026-12-04T20:12:21Z'
        owners = (job['name'],)
        self.assertTrue(maintenance_artifact.published_by_maintenance([job], created, owners, transport.PUBLISH_STEP))
        self.assertFalse(maintenance_artifact.published_by_maintenance(
            [job], '2026-12-04T20:12:19Z', owners, transport.PUBLISH_STEP))
        self.assertFalse(maintenance_artifact.published_by_maintenance(
            [dict(job, conclusion='failure')], created, owners, transport.PUBLISH_STEP))
        self.assertFalse(maintenance_artifact.published_by_maintenance(
            [dict(job, name='compiled (ubuntu-24.04)')], created, owners, transport.PUBLISH_STEP))
