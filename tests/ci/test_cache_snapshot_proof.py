from contextlib import chdir, contextmanager, nullcontext, redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import cache_snapshot as snapshot

import cache_snapshot_proof as proof


def rewrite_atomically(path, data):
    replacement = path.with_suffix(".tmp")
    replacement.write_bytes(data)
    replacement.replace(path)


def scan_failure(directory, *, classification=False):
    scandir = os.scandir

    def denied(*args, **kwargs):
        raise PermissionError(13, "scan denied", str(directory))

    @contextmanager
    def scan(path):
        if not classification and path in (directory, str(directory)):
            denied()
        with scandir(path) as entries:
            if classification and path in (directory.parent, str(directory.parent)):
                unknown = SimpleNamespace(name=directory.name, path=str(directory), is_dir=denied)
                yield (unknown if entry.name == directory.name else entry for entry in entries)
            else:
                yield entries

    return patch.object(os, "scandir", scan)


class Fixture:
    def __init__(self, base):
        self.local = base / "local"
        self.global_cache = base / "global"
        self.candidate = self.local / "o" / ("a" * 32)
        self.mutable = self.local / "o" / ("d" * 32)
        for root in (self.local, self.global_cache):
            (root / "o" / ("b" * 32)).mkdir(parents=True)
            (root / "o" / ("b" * 32) / "object.o").write_bytes(b"preserved large output")
            (root / "h").mkdir()
            (root / "h" / "manifest").write_bytes(b"original manifest")
            (root / "b").mkdir()
            (root / "b" / "builtin.zig").write_bytes(b"original builtin")
        self.candidate.mkdir()
        self.candidate_bytes = b"\x7fELF\x02\x01\x01" + b"\0" * 9 + b"\x02\0\x3e\0eligible CLI bytes"
        (self.candidate / "rui-release-safe-check").write_bytes(self.candidate_bytes)
        self.mutable.mkdir()
        (self.mutable / "dependencies.zig").write_bytes(b"original generated input")
        self.source = base / "cli.zig"
        self.source.write_bytes(b"const x = 1;\n")
        self.checkpoint = proof.Checkpoint([self.local, self.global_cache], base / "checkpoint", reserve_bytes=0)
        self.report = {"removable": [{"path": str(self.candidate), "bytes": 18}]}


class CheckpointTests(unittest.TestCase):
    def test_non_executable_outputs_are_copied_without_copying_cli_bytes(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            checkpoint = fixture.checkpoint
            copies = [p for p in checkpoint.destination.rglob("*") if p.is_file()]
            self.assertEqual(sorted(p.name for p in copies),
                             ["builtin.zig", "builtin.zig", "dependencies.zig", "inventory.json", "manifest", "manifest", "object.o", "object.o"])
            checkpoint.validate()

    def test_shared_library_file_links_are_guarded_or_copied_without_following(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            fixture = Fixture(base)
            for index, root in enumerate((fixture.local, fixture.global_cache)):
                for elf in (False, True):
                    directory = root / "o" / (("e" if elf else "f") * 32)
                    directory.mkdir()
                    target = directory / "libghostty-vt.so.1.0.0"
                    target.write_bytes(fixture.candidate_bytes if elf else b"library fixture")
                    (directory / "libghostty-vt.so.1").symlink_to(target.name)
                    (directory / "libghostty-vt.so").symlink_to("libghostty-vt.so.1")
            checkpoint = proof.Checkpoint([fixture.local, fixture.global_cache], base / "links", reserve_bytes=0)
            for index, root in enumerate((fixture.local, fixture.global_cache)):
                for name in ("e" * 32, "f" * 32):
                    directory = root / "o" / name
                    saved = checkpoint.destination / str(index) / "mutable" / name
                    self.assertEqual(saved.exists(), index == 1 or name == "f" * 32)
                    if saved.exists():
                        self.assertTrue((saved / "libghostty-vt.so").is_symlink())
                        self.assertEqual(os.readlink(saved / "libghostty-vt.so"), "libghostty-vt.so.1")
                        (directory / "libghostty-vt.so").unlink()
                        (directory / "libghostty-vt.so.1.0.0").write_bytes(b"changed library")
            checkpoint.restore()
            for root in (fixture.local, fixture.global_cache):
                for name in ("e" * 32, "f" * 32):
                    self.assertEqual(os.readlink(root / "o" / name / "libghostty-vt.so"), "libghostty-vt.so.1")
                    expected = fixture.candidate_bytes if name == "e" * 32 else b"library fixture"
                    self.assertEqual((root / "o" / name / "libghostty-vt.so.1.0.0").read_bytes(), expected)
            checkpoint.validate()
            link = fixture.local / "o" / ("e" * 32) / "libghostty-vt.so"
            link.unlink()
            link.symlink_to("libghostty-vt.so.1.0.0")
            with self.assertRaisesRegex(proof.ProofError, "fairness unproved"):
                checkpoint.validate()

    def test_unknown_link_targets_still_fail_before_checkpoint(self):
        for kind in ("absolute", "absolute-inside", "outside", "broken", "loop", "directory"):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as scratch:
                base = Path(scratch)
                fixture = Fixture(base)
                directory = fixture.mutable
                outside = base / "outside"
                outside.write_bytes(b"untouched")
                link = directory / "alias"
                target = {"absolute": str(outside), "absolute-inside": str(directory / "dependencies.zig"),
                          "outside": "../../../outside", "broken": "missing",
                          "loop": "alias", "directory": "."}[kind]
                link.symlink_to(target)
                with self.assertRaises(proof.ProofError):
                    proof.Checkpoint([fixture.local, fixture.global_cache], base / "bad", reserve_bytes=0)
                self.assertEqual(outside.read_bytes(), b"untouched")
                self.assertEqual(os.readlink(link), target)

    def test_quarantine_and_repeated_arms_restore_same_bytes_and_output_inodes(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            checkpoint = fixture.checkpoint
            before = proof.metadata(fixture.local / "o")
            candidate_info = (fixture.candidate / "rui-release-safe-check").stat()
            for attempt in range(2):
                checkpoint.quarantine_candidates(fixture.report)
                self.assertFalse(fixture.candidate.exists())
                fixture.candidate.mkdir()
                (fixture.candidate / "replacement").write_bytes(b"candidate result")
                for root in checkpoint.roots:
                    new = root / "o" / (str(attempt + 1) * 32)
                    new.mkdir()
                    (new / "new.o").write_bytes(b"new compilation")
                    (root / "h" / "manifest").write_bytes(b"warm from prior arm")
                    (root / "b" / "builtin.zig").write_bytes(b"rewritten builtin")
                    (root / "new-namespace").mkdir()
                generated = fixture.mutable / "dependencies.zig"
                rewrite_atomically(generated, b"rewritten generated input")
                checkpoint.validate()
                checkpoint.restore()
                self.assertEqual((fixture.candidate / "rui-release-safe-check").read_bytes(), fixture.candidate_bytes)
                self.assertEqual((fixture.candidate / "rui-release-safe-check").stat().st_ino, candidate_info.st_ino)
                for root in checkpoint.roots:
                    self.assertEqual({p.name for p in (root / "o").iterdir()}, checkpoint.initial[checkpoint.roots.index(root)])
                    self.assertEqual((root / "h" / "manifest").read_bytes(), b"original manifest")
                    self.assertEqual((root / "b" / "builtin.zig").read_bytes(), b"original builtin")
                    self.assertFalse((root / "new-namespace").exists())
                self.assertEqual(generated.read_bytes(), b"original generated input")
                after = proof.metadata(fixture.local / "o")
                for name, info in before.items():
                    if name.split("/")[0] not in checkpoint.mutable[0]:
                        self.assertEqual(after[name], info)

    def test_unknown_existing_output_write_fails_even_when_size_and_mtime_match(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            path = fixture.candidate / "rui-release-safe-check"
            original = path.stat()
            replacement = path.with_suffix(".tmp")
            replacement.write_bytes(path.read_bytes())
            os.utime(replacement, ns=(original.st_atime_ns, original.st_mtime_ns))
            replacement.replace(path)
            with self.assertRaisesRegex(proof.ProofError, "fairness unproved"):
                fixture.checkpoint.validate()
            with self.assertRaisesRegex(proof.ProofError, "fairness unproved"):
                fixture.checkpoint.restore()
            self.assertEqual((fixture.local / "h" / "manifest").read_bytes(), b"original manifest")

    def test_generated_headers_and_global_outputs_restore_atomic_and_inplace_writes(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            for root in (fixture.local, fixture.global_cache):
                path = root / "o" / ("b" * 32) / "object.o"
                path.write_bytes(b"in-place generated header write")
                extra = path.parent / "new-header.h"
                extra.write_bytes(b"atomic generated header")
            fixture.checkpoint.validate()
            fixture.checkpoint.restore()
            for root in (fixture.local, fixture.global_cache):
                path = root / "o" / ("b" * 32) / "object.o"
                self.assertEqual(path.read_bytes(), b"preserved large output")
                self.assertFalse((path.parent / "new-header.h").exists())

    def test_copy_budget_is_checked_before_any_cache_mutation(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            fixture = Fixture(base)
            before = proof.metadata(fixture.local / "o")
            with self.assertRaisesRegex(proof.ProofError, "copy budget exceeded"):
                proof.Checkpoint([fixture.local, fixture.global_cache], base / "too-large",
                                 budget_bytes=1, reserve_bytes=0)
            self.assertEqual(proof.metadata(fixture.local / "o"), before)
            self.assertFalse((base / "too-large").exists())

    def test_disk_reserve_failure_reports_runner_capacity_without_mutation(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            fixture = Fixture(base)
            before = proof.metadata(fixture.local / "o")
            reserve = shutil.disk_usage(base).total + 1
            with self.assertRaisesRegex(proof.ProofError, rf"copy \+ {reserve} reserve > [0-9]+ available"):
                proof.Checkpoint([fixture.local, fixture.global_cache], base / "no-room", reserve_bytes=reserve)
            self.assertEqual(proof.metadata(fixture.local / "o"), before)
            self.assertFalse((base / "no-room").exists())

    def test_substituted_output_namespace_never_deletes_foreign_files(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            original = fixture.local / "o"
            detached = fixture.local / "detached-o"
            original.rename(detached)
            foreign = Path(scratch) / "foreign"
            foreign.mkdir()
            (foreign / "keep").write_bytes(b"foreign data")
            original.symlink_to(foreign, target_is_directory=True)
            with self.assertRaisesRegex(proof.ProofError, "cache namespace changed"):
                fixture.checkpoint.restore()
            self.assertEqual((foreign / "keep").read_bytes(), b"foreign data")
            self.assertEqual((detached / ("a" * 32) / "rui-release-safe-check").read_bytes(), fixture.candidate_bytes)
            self.assertEqual((fixture.local / "h" / "manifest").read_bytes(), b"original manifest")
            original.unlink()
            detached.rename(original)
            fixture.checkpoint.restore()

    def test_directory_with_unknown_entry_type_still_guards_nested_writes(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            fixture = Fixture(base)
            nested = fixture.candidate / "nested"
            nested.mkdir()
            child = nested / "input"
            child.write_bytes(b"original")
            with scan_failure(nested, classification=True):
                checkpoint = proof.Checkpoint([fixture.local, fixture.global_cache], base / "complete", reserve_bytes=0)
                child.write_bytes(b"changed during build")
                with self.assertRaisesRegex(proof.ProofError, "fairness unproved"):
                    checkpoint.validate()

    def test_unreadable_frozen_subtree_prevents_checkpoint_and_validation(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            fixture = Fixture(base)
            nested = fixture.candidate / "nested"
            nested.mkdir()
            (nested / "input").write_bytes(b"unbacked")
            roots = [fixture.local, fixture.global_cache]
            checkpoint = proof.Checkpoint(roots, base / "complete", reserve_bytes=0)
            independent = fixture.global_cache / "b" / "builtin.zig"
            independent.write_bytes(b"changed")
            with scan_failure(nested):
                with self.subTest(phase="setup"), self.assertRaisesRegex(proof.ProofError, "scan denied"):
                    proof.Checkpoint(roots, base / "incomplete", reserve_bytes=0)
                for check in (checkpoint.validate, checkpoint.restore):
                    with self.subTest(phase=check.__name__):
                        with self.assertRaisesRegex(proof.ProofError, "scan denied") as error:
                            check()
                        self.assertIn(str(nested), str(error.exception))
            self.assertEqual(independent.read_bytes(), b"original builtin")

    def test_incomplete_backup_listing_preserves_live_entries_and_restores_other_root(self):
        for fault in ("before", "partial", "h", "b", "extra", "missing"):
            with self.subTest(fault=fault), tempfile.TemporaryDirectory() as scratch:
                fixture = Fixture(Path(scratch))
                checkpoint = fixture.checkpoint
                saved = checkpoint.destination / "0" / "non-o"
                manifest = fixture.local / "h" / "manifest"
                builtin = fixture.local / "b" / "builtin.zig"
                independent = fixture.global_cache / "b" / "builtin.zig"
                manifest.write_bytes(b"live manifest")
                builtin.write_bytes(b"live builtin")
                independent.write_bytes(b"changed")
                iterdir = Path.iterdir

                def entries(path):
                    if path == saved:
                        if fault == "partial":
                            yield saved / "b"
                        raise PermissionError("backup listing failed")
                    yield from iterdir(path)

                if fault in ("h", "b"):
                    failure, message = scan_failure(saved / fault), "scan denied"
                elif fault in ("before", "partial"):
                    failure, message = patch.object(Path, "iterdir", entries), "backup listing failed"
                else:
                    if fault == "extra":
                        (saved / "o").mkdir()
                    else:
                        (saved / "h").rename(Path(scratch) / "detached")
                    failure, message = nullcontext(), "backup entries changed"
                with failure, self.assertRaisesRegex(proof.ProofError, message):
                    checkpoint.restore()
                self.assertTrue(fixture.candidate.exists())
                self.assertEqual(independent.read_bytes(), b"original builtin")
                self.assertEqual(builtin.read_bytes(), b"live builtin")
                self.assertEqual(manifest.read_bytes(), b"live manifest")
                if fault == "extra":
                    (saved / "o").rmdir()
                elif fault == "missing":
                    (Path(scratch) / "detached").rename(saved / "h")
                checkpoint.restore()
                self.assertEqual(builtin.read_bytes(), b"original builtin")
                self.assertEqual(manifest.read_bytes(), b"original manifest")

    def test_new_file_inside_old_output_is_an_unknown_write(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            (fixture.candidate / "unknown").write_bytes(b"write")
            with self.assertRaisesRegex(proof.ProofError, "existing output changed"):
                fixture.checkpoint.validate()

    def test_quarantine_validates_entire_report_before_first_move(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            for path in (fixture.global_cache / "o" / ("b" * 32),
                         fixture.mutable, fixture.candidate / ".." / ".."):
                with self.subTest(path=path):
                    report = {"removable": fixture.report["removable"] + [{"path": str(path), "bytes": 1}]}
                    with self.assertRaises(proof.ProofError):
                        fixture.checkpoint.quarantine_candidates(report)
                    self.assertTrue(fixture.candidate.exists())
            with self.assertRaises(proof.ProofError):
                fixture.checkpoint.quarantine_candidates({"skipped": "unknown cache", "removable": []})

    def test_cleanup_attempts_h_and_other_roots_after_independent_failures(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            checkpoint = fixture.checkpoint
            checkpoint.quarantine_candidates(fixture.report)
            failed_new = fixture.local / "o" / "failed-new"
            other_new = fixture.local / "o" / "other-new"
            failed_new.mkdir()
            other_new.mkdir()
            for root in checkpoint.roots:
                (root / "h" / "manifest").write_bytes(b"changed h")
                (root / "o" / ("b" * 32) / "object.o").write_bytes(b"changed object")
            original_remove = proof.remove
            failed_saved = checkpoint.destination / "0" / "mutable" / fixture.mutable.name

            def remove(path):
                if path == failed_new:
                    raise OSError("injected new-dir removal failure")
                return original_remove(path)

            generated = fixture.mutable / "dependencies.zig"
            generated.write_bytes(b"live input")
            detached = failed_saved.rename(failed_saved.with_name("detached"))
            with patch.object(proof, "remove", side_effect=remove):
                with self.assertRaises(proof.ProofError) as error:
                    checkpoint.restore()
            self.assertIn("new-dir removal failure", str(error.exception))
            self.assertIn(f"special checkpoint file: {failed_saved}", str(error.exception))
            self.assertEqual(generated.read_bytes(), b"live input")
            detached.rename(failed_saved)
            self.assertTrue(fixture.candidate.exists())
            self.assertFalse(other_new.exists())
            for root in checkpoint.roots:
                self.assertEqual((root / "h" / "manifest").read_bytes(), b"original manifest")
                self.assertEqual((root / "o" / ("b" * 32) / "object.o").read_bytes(), b"preserved large output")
            checkpoint.restore()
            self.assertEqual(generated.read_bytes(), b"original generated input")

    def test_unsafe_local_root_still_allows_global_cleanup(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            root = fixture.local
            moved = root.with_name("detached-local")
            root.rename(moved)
            foreign = Path(scratch) / "foreign"
            foreign.mkdir()
            (foreign / "keep").write_bytes(b"foreign")
            root.symlink_to(foreign, target_is_directory=True)
            (fixture.global_cache / "h" / "manifest").write_bytes(b"changed")
            try:
                with self.assertRaisesRegex(proof.ProofError, "cache namespace changed"):
                    fixture.checkpoint.restore()
                self.assertEqual((foreign / "keep").read_bytes(), b"foreign")
                self.assertEqual((fixture.global_cache / "h" / "manifest").read_bytes(), b"original manifest")
            finally:
                root.unlink()
                moved.rename(root)
            fixture.checkpoint.restore()

    def test_failure_restores_source_and_quarantined_outputs(self):
        with tempfile.TemporaryDirectory() as scratch:
            fixture = Fixture(Path(scratch))
            original = fixture.source.read_bytes()
            info = fixture.source.stat()
            source = proof.Source(fixture.source)
            with self.assertRaisesRegex(RuntimeError, "arm failed"):
                with source.preserved():
                    try:
                        source.apply(True)
                        first = fixture.source.stat().st_mtime_ns
                        edited = fixture.source.read_bytes()
                        fixture.checkpoint.quarantine_candidates(fixture.report)
                        fixture.checkpoint.restore()
                        self.assertEqual(fixture.source.read_bytes(), edited)
                        self.assertEqual(fixture.source.stat().st_mtime_ns, first)
                        raise RuntimeError("arm failed")
                    finally:
                        fixture.checkpoint.restore()
            self.assertEqual(fixture.source.read_bytes(), original)
            self.assertEqual(fixture.source.stat().st_mtime_ns, info.st_mtime_ns)
            self.assertTrue(fixture.candidate.exists())
            self.assertFalse(list(fixture.checkpoint.quarantine.iterdir()))


WARM = """Build Summary: 6/6 steps succeeded
ci-build success
+- install rui-release-safe-check success
|  +- compile exe rui-release-safe-check ReleaseSafe native cached 10ms MaxRSS:4M
|     +- run /opt/zig/zig cached
+- install library success
   +- zig build-lib library Debug native cached
      +- compile exe rui-release-safe-check ReleaseSafe native (reused)
"""


class ParserTests(unittest.TestCase):
    def test_ascii_unicode_ansi_reused_nodes_and_timing_do_not_change_parity(self):
        other = WARM.replace("+-", "├─").replace("|", "│").replace("10ms", "8s")
        other = other.replace("cached", "\x1b[32mcached\x1b[0m")
        control = proof.parse_output(WARM)
        self.assertEqual(control["problems"], [])
        self.assertEqual(len(control["nodes"]), 3)
        self.assertTrue(proof.compare(control, proof.parse_output(other))["parity"])

    def test_control_misses_require_specific_node_parity(self):
        miss = WARM.replace("ReleaseSafe native cached", "ReleaseSafe native success")
        self.assertTrue(proof.compare(proof.parse_output(miss), proof.parse_output(miss))["parity"])
        result = proof.compare(proof.parse_output(miss), proof.parse_output(WARM))
        self.assertFalse(result["parity"])
        self.assertIn("rui-release-safe-check", result["differences"][0]["node"])
        other = WARM.replace("Debug native cached", "Debug native success")
        self.assertFalse(proof.compare(proof.parse_output(miss), proof.parse_output(other))["parity"])

    def test_legacy_compile_statuses_remain_evidence_but_nested_run_misses_do_not(self):
        for kind in ("build-exe", "build-lib", "build-obj", "test"):
            with self.subTest(kind=kind):
                warm = WARM.replace("zig build-lib library", "zig " + kind + " library")
                rebuilt = warm.replace("Debug native cached", "Debug native success")
                control, candidate = proof.parse_output(warm), proof.parse_output(rebuilt)
                self.assertEqual(candidate["problems"], [])
                self.assertEqual(proof.compare(control, candidate), dict(parity=False, differences=[dict(
                    field="nodes", node="zig " + kind + " library Debug native",
                    control={"cached": 1}, candidate={"success": 1})]))
        for executable in ("zig", "/opt/zig/zig"):
            for status in ("success", "cached"):
                with self.subTest(executable=executable, status=status):
                    text = WARM.replace("run /opt/zig/zig cached", "run " + executable + " " + status)
                    parsed = proof.parse_output(text)
                    self.assertEqual(bool(parsed["problems"]), status == "success")
                    self.assertEqual(proof.compare(parsed, parsed)["parity"], status == "cached")

    def test_nested_cc_and_linker_traces_are_counted_without_wall_time(self):
        cc = '/opt/zig/zig clang -c "source with spaces.c" -o /cache/o/' + "a" * 32 + '/file.o\n'
        link = 'ld.lld --shared /cache/o/' + "b" * 32 + '/file.o -o output.so\n'
        first = proof.parse_output(cc + link + WARM)
        second = proof.parse_output(link + cc.replace("a" * 32, "c" * 32) + WARM)
        self.assertEqual(first["problems"], [])
        self.assertTrue(proof.compare(first, second)["parity"])
        result = proof.compare(first, proof.parse_output(cc + cc + link + WARM))
        self.assertFalse(result["parity"])
        self.assertEqual(result["differences"][0]["field"], "traces")

    def test_missing_failed_or_unparsed_evidence_never_passes(self):
        for bad in ("", "Build Summary: 1/1 steps succeeded\nci-build success\n",
                    WARM.replace("6/6", "5/6"),
                    WARM.replace("ReleaseSafe native cached 10ms MaxRSS:4M", "ReleaseSafe native unknown"),
                    WARM.replace("run /opt/zig/zig cached", "run /opt/zig/zig success"),
                    '/opt/zig/zig clang "unterminated\n' + WARM):
            with self.subTest(bad=bad):
                parsed = proof.parse_output(bad)
                self.assertFalse(proof.compare(parsed, parsed)["parity"])

    def test_build_recipe_is_owned_by_compile_command(self):
        import build_artifact
        for profile in ("llvm", "pr"):
            actual = proof.command(["check-full", "test-logic"], "rest", profile, Path("/proof/prefix"), 1)
            owner = build_artifact.compile_command(["check-full", "test-logic"], "rest", jobs=1, pr_mode=profile == "pr")
            self.assertEqual(actual[:len(owner)], owner)
            self.assertEqual(actual[len(owner):], ["--prefix", "/proof/prefix", "--summary", "all", "--verbose-cc", "--verbose-link"])


class RunOwnerTests(unittest.TestCase):
    def run_fixture(self, base, *, fail_unlink=False, archives=False, candidate_miss=False, fail_restore=False):
        fixture = Fixture(base)
        workspace = base / "workspace"
        (workspace / "src").mkdir(parents=True)
        fixture.source.rename(workspace / "src" / "cli.zig")
        fixture.source = workspace / "src" / "cli.zig"
        original_source = fixture.source.read_bytes()
        original_mtime = fixture.source.stat().st_mtime_ns
        executable = fixture.candidate / "rui-release-safe-check"
        executable.write_bytes(snapshot.ELF.pack(
            b"\x7fELF\x02\x01\x01" + b"\0" * 9, 2, 62, 1, 0x400078,
            64, 0, 0, 64, 56, 1, 0, 0, 0) + b"\0" * 56)
        executable.chmod(0o755)
        owners = [fixture.local / "h" / (letter * 32) for letter in ("e", "f")]
        for owner in owners:
            owner.write_bytes(b"old CLI manifest " + owner.name.encode())
        report = {"removable": [{"path": str(fixture.candidate), "bytes": executable.stat().st_size,
                                "manifests": [{"path": str(owner), "sha256": hashlib.sha256(owner.read_bytes()).hexdigest()}
                                              for owner in owners]}]}
        runner_temp = base / "runner"
        runner_temp.mkdir()
        restat = runner_temp / "zig-cache-restat"
        if fail_restore:
            subprocess.run(["cc", Path(__file__).with_name("zig_cache_restat.c"), "-o", restat], check=True)
            empty = fixture.local / "empty"
            empty.touch()
            empty_digest = bytes.fromhex("cf1584fc7d0d7b3e683e3a99d749552a")
            record = snapshot.HEADER.pack(17, 23, 31, empty_digest, 4 << 2) + b"empty\0\0"
            (fixture.global_cache / "h" / "manifest").write_bytes(record)
        else:
            restat.touch()
        baseline_h = {root: {p.name: p.read_bytes() for p in (root / "h").iterdir()}
                      for root in (fixture.local, fixture.global_cache)}
        args = SimpleNamespace(local=fixture.local, global_cache=fixture.global_cache,
                               zig_lib=base / "zig-lib", targets=["check-full", "test-logic"], part="rest",
                               jobs=1, profiles=["llvm", "pr"], checkpoint_budget_gb=1, disk_reserve_gb=0,
                               protect_prefix=[base / "llvm" / "bin"], measure_archives=archives)
        events, builds, source_pairs, measurements = [], [], {}, []
        original_invalidate = snapshot.invalidate_manifest_owners
        original_quarantine = proof.Checkpoint.quarantine_candidates
        original_unlink = Path.unlink
        original_stage = proof.stage

        def audit(local, global_cache, *, prefixes):
            self.assertEqual(prefixes, args.protect_prefix)
            self.assertEqual((local, global_cache), (fixture.local, fixture.global_cache))
            return report

        def invalidate(report, local):
            self.assertEqual({p.name: p.read_bytes() for p in (local / "h").iterdir()}, baseline_h[local])
            events.append("invalidate")
            return original_invalidate(report, local)

        def quarantine(checkpoint, report):
            self.assertEqual(events[-1], "invalidate")
            self.assertTrue(all(not owner.exists() for owner in owners))
            events.append("quarantine")
            return original_quarantine(checkpoint, report)

        def unlink(path, *args, **kwargs):
            fail_now = fail_unlink is True or (fail_unlink == "edit" and fixture.source.read_bytes().endswith(proof.Source.COMMENT))
            if fail_now and path == owners[1]:
                self.assertFalse(owners[0].exists())
                raise OSError("injected failure after one owner unlink")
            return original_unlink(path, *args, **kwargs)

        def stage(argv, destination, **kwargs):
            if fail_restore and destination.name == "final-restat":
                with redirect_stdout(io.StringIO()):
                    return original_stage(argv, destination, **kwargs)
            destination.mkdir(parents=True, exist_ok=False)
            candidate = destination.parent.name == "candidate"
            if destination.name == "restat" or destination.name == "final-restat":
                for root, expected in baseline_h.items():
                    if candidate and root == fixture.local:
                        expected = {name: value for name, value in expected.items() if name not in {p.name for p in owners}}
                    self.assertEqual({p.name: p.read_bytes() for p in (root / "h").iterdir()}, expected)
                return "restat diagnostic"
            self.assertEqual(destination.name, "build")
            if candidate:
                self.assertEqual(events[-1], "quarantine")
            events.append("build-candidate" if candidate else "build-control")
            builds.append(argv)
            key = tuple(destination.parts[-4:-2])
            value = (fixture.source.read_bytes(), fixture.source.stat().st_mtime_ns)
            self.assertEqual(source_pairs.setdefault(key, value), value)
            for root in baseline_h:
                (root / "h" / "manifest").write_bytes(b"prior arm warmed h")
                new = root / "o" / f"new-{len(builds)}"
                new.mkdir()
                (new / "compiled").write_bytes(b"prior arm output")
            if fail_restore and candidate and key == (args.profiles[-1], "edit"):
                saved = runner_temp / "rui-cache-profile/proof/checkpoint/0/non-o"
                saved.rename(base / "detached")
                (fixture.local / "h" / "manifest").write_bytes(record)
            text = WARM.replace("ReleaseSafe native cached", "ReleaseSafe native success") if "-Dpr-ci=true" in argv else WARM
            return text.replace("Debug native cached", "Debug native success") if candidate and candidate_miss else text

        def measure(roots, destination, **kwargs):
            measurements.append((tuple(roots), destination.name))
            if destination.name == "before":
                self.assertTrue(fixture.candidate.exists())
                self.assertTrue(all(owner.exists() for owner in owners))
            else:
                self.assertFalse(fixture.candidate.exists())
                self.assertTrue(all(not owner.exists() for owner in owners))
            return dict(compressed_bytes=100 if destination.name == "before" else 50, elapsed_seconds=1)

        console = io.StringIO()
        with chdir(workspace), patch.dict(os.environ, RUNNER_TEMP=str(runner_temp)), \
                patch.object(snapshot, "audit", side_effect=audit), \
                patch.object(snapshot, "invalidate_manifest_owners", side_effect=invalidate), \
                patch.object(proof.Checkpoint, "quarantine_candidates", new=quarantine), \
                patch.object(Path, "unlink", new=unlink), patch.object(proof, "stage", side_effect=stage), \
                patch.object(proof, "measure_archive", side_effect=measure), redirect_stdout(console):
            status = proof.run(args)
        summary = json.loads((runner_temp / "rui-cache-profile" / "proof" / "summary.json").read_text())
        logged = json.loads(console.getvalue())
        self.assertEqual(logged["errors"], summary["errors"])
        self.assertEqual(logged["parity"], summary["parity"])
        self.assertEqual(logged["pairs"], [{key: pair[key] for key in ("profile", "scenario", "parity", "differences")
                                           if key in pair} for pair in summary["pairs"]])
        self.assertEqual(fixture.source.read_bytes(), original_source)
        self.assertEqual(fixture.source.stat().st_mtime_ns, original_mtime)
        self.assertTrue(fixture.candidate.exists())
        if fail_restore:
            baseline_h[fixture.local] = {"manifest": record}
            info = empty.stat()
            updated = snapshot.HEADER.pack(0, info.st_ino, info.st_mtime_ns, empty_digest, 4 << 2)
            baseline_h[fixture.global_cache]["manifest"] = updated + b"empty\0\0"
        for root, expected in baseline_h.items():
            self.assertEqual({p.name: p.read_bytes() for p in (root / "h").iterdir()}, expected)
            self.assertFalse(any(p.name.startswith("new-") for p in (root / "o").iterdir()))
        return status, summary, events, builds, measurements

    @unittest.skipUnless(shutil.which("cc"), "restat helper needs a C compiler")
    def test_final_restat_only_updates_manifests_in_restored_roots(self):
        with tempfile.TemporaryDirectory() as scratch:
            status, summary, _, _, _ = self.run_fixture(Path(scratch), fail_restore=True)
            self.assertEqual(status, 1)
            self.assertFalse(summary["parity"])
            self.assertIn("checkpoint cleanup", "".join(summary["errors"]))

    def test_all_pairs_start_at_main_checkpoint_and_invalidate_before_quarantine(self):
        with tempfile.TemporaryDirectory() as scratch:
            status, summary, events, builds, _ = self.run_fixture(Path(scratch))
            self.assertEqual(status, 0, summary["errors"])
            self.assertTrue(summary["parity"])
            self.assertEqual(len(builds), 8)
            self.assertEqual([(p["profile"], p["scenario"]) for p in summary["pairs"]],
                             [("llvm", "unchanged"), ("llvm", "edit"), ("pr", "unchanged"), ("pr", "edit")])
            self.assertEqual(events, ["build-control", "invalidate", "quarantine", "build-candidate"] * 4)

    def test_partial_owner_invalidation_failure_prevents_candidate_build_and_restores(self):
        with tempfile.TemporaryDirectory() as scratch:
            status, summary, events, builds, _ = self.run_fixture(Path(scratch), fail_unlink=True)
            self.assertEqual(status, 1)
            self.assertFalse(summary["parity"])
            self.assertEqual(len(builds), 1)
            self.assertEqual(events, ["build-control", "invalidate"])
            self.assertIn("failure after one owner unlink", "".join(summary["errors"]))

    def test_partial_owner_failure_during_edit_restores_original_source(self):
        with tempfile.TemporaryDirectory() as scratch:
            status, summary, events, builds, _ = self.run_fixture(Path(scratch), fail_unlink="edit")
            self.assertEqual(status, 1)
            self.assertFalse(summary["parity"])
            self.assertEqual(len(builds), 3)
            self.assertEqual(events[-2:], ["build-control", "invalidate"])
            self.assertEqual(summary["pairs"][-1]["scenario"], "edit")
            self.assertEqual(set(summary["pairs"][-1]["arms"]), {"control"})

    def test_parity_difference_is_in_job_output_and_never_accepted(self):
        with tempfile.TemporaryDirectory() as scratch:
            status, summary, _, _, _ = self.run_fixture(Path(scratch), candidate_miss=True)
            self.assertEqual(status, 1)
            self.assertFalse(summary["parity"])
            self.assertTrue(summary["pairs"][0]["differences"])
            self.assertEqual(summary["pairs"][0]["differences"][0]["field"], "nodes")

    def test_archive_pair_is_separate_and_restores_main_checkpoint_before_builds(self):
        with tempfile.TemporaryDirectory() as scratch:
            status, summary, events, builds, measurements = self.run_fixture(Path(scratch), archives=True)
            self.assertEqual(status, 0, summary["errors"])
            self.assertEqual(len(builds), 8)
            self.assertEqual([item[1] for item in measurements], ["before", "candidate"])
            self.assertEqual(measurements[0][0], measurements[1][0])
            self.assertEqual(len(measurements[0][0]), 4)
            self.assertEqual(summary["archives"]["before"]["compressed_bytes"], 100)
            self.assertEqual(summary["archives"]["candidate"]["compressed_bytes"], 50)
            self.assertEqual(events[:2], ["invalidate", "quarantine"])

    def test_archive_command_matches_publication_settings(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = Path(scratch)
            roots = [base / name for name in (".zig-cache", "global", "zig-pkg", "screen/zig-pkg")]
            listing = base / "files.txt"
            self.assertEqual(proof.archive_command(roots, listing),
                             ["tar", "--posix", "-c", "-f", "-", "--exclude", "cache.tzst", "-P", "--use-compress-program", "zstdmt", "--files-from", str(listing)])
            self.assertEqual(listing.read_text().splitlines(), list(map(str, roots)))


if __name__ == "__main__":
    unittest.main()
