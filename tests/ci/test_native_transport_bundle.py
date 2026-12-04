from pathlib import Path
import tempfile
import unittest

import native_transport_bundle as transport


class TransportBundleTest(unittest.TestCase):
    def test_bundle_checks_identity_and_every_input_after_relocation(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        source = root / 'build-output'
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
        binding = {'tools': 'same-tools', 'compiler': 'same-zig'}
        bundle = root / 'published'
        transport.pack(source, bundle, binding)
        relocated = bundle.rename(root / 'consumer')
        transport.verify(relocated, binding)
        self.assertFalse((relocated / 'lib' / 'unused.so').exists())
        with self.assertRaisesRegex(ValueError, 'inputs differ'):
            transport.verify(relocated, dict(binding, compiler='another-zig'))
        archive = relocated / 'lib' / 'libssl.a'
        archive.write_bytes(b'altered')
        with self.assertRaisesRegex(ValueError, 'contents differ'):
            transport.verify(relocated, binding)
