import io
import json
import os
from pathlib import Path
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import run


class CaptureTest(unittest.TestCase):
    def test_optional_counters_are_independent(self):
        def read(path):
            if path.name in ("memory.swap.current", "cpu.max"):
                raise FileNotFoundError(str(path))
            if path.name == "memory.events":
                raise PermissionError(str(path))
            return "observed:" + str(path)

        with patch.object(Path, "read_text", read):
            result = run.system_snapshot()
        for name in ("memory.swap.current", "cpu.max", "memory.events"):
            self.assertEqual(result[name]["status"], "unavailable")
        self.assertEqual(result["memory.current"], "observed:/sys/fs/cgroup/memory.current")
        self.assertEqual(result["meminfo"], "observed:/proc/meminfo")

    def test_no_optional_counters_does_not_disable_host_measurement(self):
        with patch.object(Path, "read_text", side_effect=FileNotFoundError("no counters")):
            result = run.system_snapshot()
            with self.assertRaises(FileNotFoundError):
                run.sample(123)
        self.assertEqual(len(result), 11)
        self.assertTrue(all(value["status"] == "unavailable" for name, value in result.items() if name != "cgroup_scope"))

    def capture(self, out, *options, **fixtures):
        argv = ["run.py", __file__, "--output", str(out), "--capacity", "1", "--rounds", "2", *options]
        linux = SimpleNamespace(uname=os.uname, confstr=lambda name: "glibc test", environ=os.environ)
        with patch.multiple(run.sys, platform="linux", argv=argv), patch.multiple(run, os=linux, **fixtures):
            run.main()

    def test_initial_capture_failure_is_serialized(self):
        with tempfile.TemporaryDirectory() as temporary:
            out = Path(temporary) / "capture"
            with patch.multiple(Path, read_bytes=Mock(side_effect=OSError("binary capture failed")),
                                read_text=Mock(side_effect=PermissionError("telemetry denied"))), \
                 self.assertRaisesRegex(OSError, "binary capture failed"):
                self.capture(out)
            self.assertTrue((out / "result.json").exists(), "capture failure lost result.json")
            result = json.loads((out / "result.json").read_text())
            self.assertEqual(result["status"], "failed")
            self.assertEqual(result["error"], "binary capture failed")
            self.assertEqual(result["after"]["memory.current"]["status"], "unavailable")

    def output(self):
        return Path(self.enterContext(tempfile.TemporaryDirectory())) / "capture"

    def collect(self, out, *failures):
        ready = threading.Event()
        open_file = Path.open
        samples_path = out.resolve() / "samples.jsonl"
        threads = SimpleNamespace(Thread=threading.Thread, Event=threading.Event)

        class Log(io.TextIOWrapper):
            def write(self, data):
                ready.set()
                if "write" in failures:
                    raise OSError("write failed")
                return super().write(data)

            def flush(self):
                if "close" in failures:
                    raise OSError("flush failed")
                super().flush()

        def open_path(path, *args, **keywords):
            if path == samples_path:
                if "open" in failures:
                    ready.set()
                    raise OSError("open failed")
                return Log(open_file(path, "wb"))
            if path.is_relative_to("/proc"):
                return io.StringIO("test") if path.name == "cgroup" else io.BytesIO(b"GLIBC_TUNABLES=\0")
            return open_file(path, *args, **keywords)

        class SamplerThread(threading.Thread):
            def start(self):
                if "start" in failures:
                    raise RuntimeError("start failed")
                super().start()

            def join(self, timeout=None):
                super().join(timeout)
                if "join" in failures:
                    raise RuntimeError("join failed")

            def is_alive(self):
                return "timeout" in failures or super().is_alive()

        def waves(*args, observe, binary, host_env):
            threads.Thread = SamplerThread
            observe(123, 0)
            self.assertTrue(ready.wait(5), "sampler never attempted a row")
            observe(123, 1)
            if "workload" in failures:
                raise ValueError("wave failed")
            observe(123, 2)

        def sample(pid):
            return {"memory_bytes": dict.fromkeys(("Rss", "Pss", "Pss_Anon", "Pss_File", "Swap"), 123)}

        endpoint = Mock(streams=[], connections=[], offered_bytes=0)
        fixture = SimpleNamespace(__file__=__file__, Endpoint=Mock(return_value=endpoint), round_trip=waves,
                                  dispatch=SimpleNamespace(__file__=__file__))
        with patch.object(Path, "open", open_path):
            self.capture(out, fixture=fixture, sample=sample, threading=threads, ssl=Mock(),
                         subprocess=Mock(), system_snapshot=dict)

    def test_only_the_host_gets_allocator_settings_even_when_startup_fails(self):
        out = self.output()
        tunables = "glibc.malloc.arena_max=2"
        original_binary = run.fixture.dispatch.RUI
        probe = out.resolve().with_name("probe.so")
        probe.touch()
        expected = {"GLIBC_TUNABLES": tunables, "LD_PRELOAD": str(probe), "RUI_MALLOC_AUDIT_DIR": str(out.resolve())}
        inherited = {key: os.environ.get(key) for key in expected}

        def start(args, *, env=None, **kwargs):
            self.assertEqual(args[0], str(Path(__file__).resolve()))
            self.assertEqual({key: os.environ.get(key) for key in expected}, inherited)
            self.assertEqual({key: (env or os.environ).get(key) for key in expected}, expected)
            raise OSError("Host failed to start")

        with patch.object(run.fixture.dispatch, "start_ready_process", start), \
             self.assertRaisesRegex(OSError, "Host failed to start"):
            self.capture(out, "--tunables", tunables, "--probe", str(probe),
                         ssl=Mock(), subprocess=Mock(), system_snapshot=dict)
        self.assertEqual(run.fixture.dispatch.RUI, original_binary)
        self.assertEqual({key: os.environ.get(key) for key in expected}, inherited)
        self.assertEqual(json.loads((out / "result.json").read_text())["error"], "Host failed to start")

    def test_sampler_start_failure_preserves_initial_drain(self):
        out = self.output()
        with self.assertRaisesRegex(RuntimeError, "start failed"):
            self.collect(out, "start")
        result = json.loads((out / "result.json").read_text())
        self.assertEqual(result["status"], "failed")
        self.assertEqual(result["error"], "start failed")
        self.assertEqual(result["sampling_errors"], [])
        self.assertEqual([row["wave"] for row in result["drains"]], [0])
        self.assertEqual(result["sample_count"], 0)

    def test_log_failures_invalidate_the_run_and_keep_observations(self):
        for failure, reason in (("open", "open failed"), ("write", "write failed"), ("close", "flush failed")):
            with self.subTest(failure=failure):
                out = self.output()
                with self.assertRaises(AssertionError):
                    self.collect(out, failure)
                result = json.loads((out / "result.json").read_text())
                self.assertEqual(result["status"], "failed")
                self.assertEqual(result["sampling_errors"], [reason])
                if failure == "open":
                    self.assertEqual(result["sample_count"], 0)
                else:
                    self.assertGreater(result["sample_count"], 0)
                    self.assertEqual(result["sampled_peak_bytes"]["Rss"], 123)

    def test_write_and_flush_errors_both_survive(self):
        out = self.output()
        with self.assertRaises(AssertionError):
            self.collect(out, "write", "close")
        result = json.loads((out / "result.json").read_text())
        self.assertEqual(result["sampling_errors"], ["write failed", "flush failed"])

    def test_workload_failure_retains_both_causes_and_completed_waves(self):
        for failure, reason in (("close", "flush failed"), ("join", "join failed"), ("timeout", "sampler did not stop")):
            with self.subTest(failure=failure):
                out = self.output()
                with self.assertRaisesRegex(ValueError, "wave failed"):
                    self.collect(out, "workload", failure)
                result = json.loads((out / "result.json").read_text())
                self.assertEqual(result["status"], "failed")
                self.assertEqual(result["error"], "wave failed")
                self.assertEqual(result["sampling_errors"], [reason])
                self.assertEqual([row["wave"] for row in result["drains"]], [0, 1])
                self.assertGreater(result["sample_count"], 0)

    def test_clean_close_persists_every_observation(self):
        out = self.output()
        self.collect(out)
        result = json.loads((out / "result.json").read_text())
        rows = (out / "samples.jsonl").read_text().splitlines()
        self.assertEqual(result["status"], "behavior_passed")
        self.assertEqual(result["sampling_errors"], [])
        self.assertGreater(len(rows), 0)
        self.assertEqual(result["sample_count"], len(rows))
        self.assertTrue(all(json.loads(row)["memory_bytes"]["Rss"] == 123 for row in rows))


if __name__ == "__main__":
    unittest.main()
