"""Verify the shared runtime handoff's trust and dependency boundaries."""
from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import zipfile

import native_runtime as runtime


def step(number, argv, *, dependencies=(), test_protocol=False):
    return dict(id=number, argv=argv, dependencies=list(dependencies), test_protocol=test_protocol)


class NativeRuntimeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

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
        with (patch.object(runtime, "identity", return_value=origin),
              patch.object(runtime, "export_plans", return_value=(plans, {"fixture"}))):
            bundle = self.root / "bundle"
            runtime.pack(files, bundle)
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
                                runtime.unpack(zipped, extract, extract)
                            self.assertFalse((extract / "fixture").exists())
                        else:
                            runtime.unpack(zipped, extract, extract)
                            self.assertEqual((extract / "fixture").read_bytes(), b"fixture binary")
                            self.assertEqual(json.loads((extract / runtime.PLAN).read_text()), plans)

    def test_failed_prerequisite_skips_only_dependent_fixture(self):
        actor = runtime.FIXTURES + runtime.compiled.RELEASE_EXECUTABLE
        plans = {"processes": [step(0, ["format"]), step(1, ["allocation"]),
                               step(2, ["os"], test_protocol=True), step(3, [actor], dependencies=[0])]}
        path = self.root / runtime.PLAN
        path.write_text(json.dumps(plans))
        outcomes = [SimpleNamespace(returncode=17), SimpleNamespace(returncode=0)]
        with (patch.object(runtime.shutil, "which", return_value="/zig"),
              patch.object(runtime.subprocess, "run", side_effect=outcomes) as process,
              patch.object(runtime.store_shards, "execute", return_value=SimpleNamespace(status=0)) as os_tests,
              patch.object(runtime.store_shards, "report"), redirect_stdout(io.StringIO()),
              redirect_stderr(io.StringIO()) as diagnostics):
            self.assertEqual(runtime.run(path, "processes"), 17)
            self.assertEqual([call.args[0] for call in process.call_args_list], [["format"], ["allocation"]])
            self.assertEqual(os_tests.call_args.args[0], "os")
            self.assertIn("error: process exited with code 17\nfailed command: format\n", diagnostics.getvalue())
            self.assertIn("Build Summary: 2/4 steps succeeded (1 failed)", diagnostics.getvalue())
