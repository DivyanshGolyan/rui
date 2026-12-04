"""Verify the shared runtime handoff's trust and dependency boundaries."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

import native_runtime as runtime


def step(number, argv, *, dependencies=(), test_protocol=False):
    return dict(id=number, argv=argv, dependencies=list(dependencies), test_protocol=test_protocol)


class NativeRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_pack_starts_on_a_producer_without_site_packages(self):
        result = subprocess.run([sys.executable, "-B", "-S", runtime.__file__, "pack",
                                 str(self.root), str(self.root / "bundle")], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("Native runtime pack:", result.stderr)
        self.assertIn("ci-runtime-cpu.json", result.stderr)

    def test_unpack_checks_fixture_bytes_before_install(self):
        files = self.root / "files"
        files.mkdir()
        (files / "fixture").write_bytes(b"fixture binary")
        origin = dict(source="candidate", run_id=123)
        actor = runtime.FIXTURES + runtime.compiled.RELEASE_EXECUTABLE
        format_step = step(0, ["format"])
        process_step = step(1, [runtime.FIXTURES + "fixture", actor], dependencies=[0])
        plans = {"callers": [format_step, process_step],
                 "processes": [format_step, step(2, ["allocation"]), step(3, ["os"], test_protocol=True), process_step]}
        bundle = self.root / "bundle"
        runtime.pack_bundle(files, bundle, plans, origin)
        for corrupted in (False, True):
            with self.subTest(corrupted=corrupted):
                zipped_path = self.root / f"payload-{corrupted}.zip"
                extract = self.root / f"verify-{corrupted}"
                extract.mkdir()
                with zipfile.ZipFile(zipped_path, "w") as zipped:
                    zipped.write(bundle / runtime.PLAN, runtime.PLAN)
                    payload = (bundle / runtime.ARCHIVE).read_bytes()
                    zipped.writestr(runtime.ARCHIVE, payload[1:] if corrupted else payload)
                with zipfile.ZipFile(zipped_path) as zipped:
                    if corrupted:
                        with self.assertRaisesRegex(ValueError, "archive hash differs"):
                            runtime.unpack(zipped, extract, extract, origin)
                        self.assertFalse((extract / "fixture").exists())
                    else:
                        runtime.unpack(zipped, extract, extract, origin)
                        self.assertEqual((extract / "fixture").read_bytes(), b"fixture binary")
                        self.assertEqual(json.loads((extract / runtime.PLAN).read_text()), plans)

    def test_failed_prerequisite_skips_its_dependent_fixture(self):
        actor = runtime.FIXTURES + runtime.compiled.RELEASE_EXECUTABLE
        plans = {"callers": [step(0, [sys.executable, "-c", "raise SystemExit(17)"]),
                             step(1, [sys.executable, "-c", "print('unreachable fixture')", actor], dependencies=[0])]}
        path = self.root / runtime.PLAN
        path.write_text(json.dumps(plans))
        (self.root / "zig").symlink_to(sys.executable)
        result = subprocess.run([sys.executable, "-B", str(Path(runtime.__file__).resolve()), "run", str(path), "callers"],
                                env=dict(os.environ, PATH=f"{self.root}{os.pathsep}{os.environ['PATH']}"),
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 17, result.stderr)
        self.assertNotIn("unreachable fixture", result.stdout)
        self.assertIn("Native runtime skipped a command whose prerequisite failed", result.stdout)
        self.assertIn("error: process exited with code 17", result.stderr)
        self.assertIn("Build Summary: 0/2 steps succeeded (1 failed)", result.stderr)
