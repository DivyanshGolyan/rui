import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
import zipfile

import maintenance_artifact
import zig_maker_cache as maker


class MakerArtifactTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.bundle = self.root / 'bundle'
        self.key = 'stock-driver-for-this-compiler-and-cpu'
        self.files = ('b/' + '1' * 32 + '/builtin.zig', 'b/' + '2' * 32 + '/builtin.zig',
                      'h/' + '3' * 32, 'h/' + '4' * 32, 'h/timestamp',
                      'o/' + '5' * 32 + '/maker', 'o/' + '6' * 32 + '/libcompiler_rt.a')
        for index, relative in enumerate(self.files):
            path = self.bundle / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(relative)
            stamp = 1_786_000_000_000_000_000 + index
            os.utime(path, ns=(stamp, stamp))
            if relative.endswith('/maker'):
                path.chmod(0o700)
        maker.record(self.bundle, self.key)

    def archive(self):
        path = self.root / 'maker.zip'
        with zipfile.ZipFile(path, 'w') as zipped:
            for name in (*self.files, maker.RECEIPT):
                zipped.write(self.bundle / name, name)
        return path, 'sha256:' + maker.digest(path)

    def test_artifact_preserves_the_stock_compiler_inputs_and_timestamps(self):
        archive, digest = self.archive()
        destination = self.root / 'restored'
        maker.unpack(archive, digest, destination, self.key)
        cached = self.root / 'global'
        maker.copy_maker(destination, cached)
        for relative in self.files:
            original, restored = self.bundle / relative, cached / relative
            self.assertEqual(original.read_bytes(), restored.read_bytes())
            self.assertEqual(original.stat().st_mtime_ns, restored.stat().st_mtime_ns)
        self.assertTrue(os.access(cached / self.files[-2], os.X_OK))

    def test_every_manifest_travels_with_its_output(self):
        # Zig 0.17.1's stock driver writes compiler_rt's manifest beside its own.
        # Run 47880089381: a restored manifest without libcompiler_rt.a was a
        # cache hit for a missing file in every later Debug test compile.
        (self.bundle / self.files[-1]).unlink()
        with self.assertRaisesRegex(ValueError, 'expected compiler-only inventory'):
            maker.copy_maker(self.bundle, self.root / 'global')
        moved = self.bundle / 'o' / ('5' * 32) / 'libcompiler_rt.a'
        moved.write_text('compiler_rt beside the driver')
        with self.assertRaisesRegex(ValueError, 'manifest without its output'):
            maker.copy_maker(self.bundle, self.root / 'global')
        self.assertFalse((self.root / 'global').exists())

    def test_a_wrong_tool_or_changed_archive_does_not_install_a_helper(self):
        archive, digest = self.archive()
        destination = self.root / 'restored'
        with self.assertRaisesRegex(ValueError, 'pinned tool identity'):
            maker.unpack(archive, digest, destination, 'different-cpu')
        with self.assertRaisesRegex(ValueError, 'archive digest differs'):
            maker.unpack(archive, 'sha256:' + '0' * 64, destination, self.key)
        (self.bundle / self.files[-2]).write_text('changed helper')
        archive, digest = self.archive()
        with self.assertRaisesRegex(ValueError, 'file digest differs'):
            maker.unpack(archive, digest, destination, self.key)
        self.assertFalse(destination.exists())

    def test_stock_artifacts_require_the_successful_stock_publisher(self):
        stamp = '2026-12-04T20:12:20Z'
        step = dict(name=maker.PUBLISH_STEP, conclusion='success', started_at=stamp, completed_at=stamp)
        publisher = dict(name='runner (3)', conclusion='success', steps=[step])
        self.assertTrue(maintenance_artifact.published_by_maintenance(
            [publisher], stamp, maker.PUBLISHER_JOBS, maker.PUBLISH_STEP))
        self.assertFalse(maintenance_artifact.published_by_maintenance(
            [dict(publisher, name='baseline (ubuntu-24.04, x86_64)')], stamp, maker.PUBLISHER_JOBS, maker.PUBLISH_STEP))
