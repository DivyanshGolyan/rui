import contextlib
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from urllib.parse import parse_qs, urlparse

import release

ROOT = Path(__file__).resolve().parents[2]
NPM_WORKFLOW_TOOLS = ("node", "tar", "gzip", "rm", "cp")
TEMPLATE = (ROOT / "release/install.sh").read_text()
PUBLISH = (ROOT / "release/publish.sh").read_text()
POLICY = release.download_policy((ROOT / "src/download_policy.zig").read_text())


def installer_exit_witnesses(retry_codes):
    witnesses = {0, 1, 255, *retry_codes}
    witnesses.update(code + step for code in retry_codes for step in (-1, 1))
    return sorted(code for code in witnesses if 0 <= code <= 255)


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def npm_package(name, version, dependencies, build="public"):
    data = json.dumps(dict(name=name, version=version, optionalDependencies=dependencies, build=build)).encode()
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w:gz") as archive:
        manifest = tarfile.TarInfo("package/package.json")
        manifest.size = len(data)
        archive.addfile(manifest, io.BytesIO(data))
    return output.getvalue()


class PlanTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        root = Path(scratch.name)
        git("init", "-q", "--bare", "-b", "main", str(root / "remote.git"))
        git("clone", "-q", str(root / "remote.git"), str(root / "work"))
        os.chdir(root / "work")
        self.records = []
        self.assets = {}
        self.gh_calls = []
        self.next_asset_id = 1000
        self.addCleanup(patch.stopall)
        patch.dict(os.environ, {"GITHUB_REPOSITORY": "test/rui"}).start()
        patch("release.publication.gh", side_effect=self.gh).start()

    def gh(self, *args, input=None, output=None):
        self.gh_calls.append(args)
        if "--paginate" in args:
            return json.dumps([self.records])
        self.assertEqual(args[0], "api")
        path = next(str(arg) for arg in args[1:] if str(arg).startswith(("repos/", "https://")))
        method = args[args.index("--method") + 1] if "--method" in args else "GET"
        if method == "POST" and path == "repos/test/rui/releases":
            record = json.loads(input)
            record.update(id=len(self.records) + 1, prerelease=False, assets=[])
            record["upload_url"] = f"https://uploads.github.com/repos/test/rui/releases/{record['id']}/assets{{?name,label}}"
            self.records.append(record)
            self.assets[record["tag_name"]] = {}
            return json.dumps(record)
        if "/releases/assets/" in path:
            identity = int(path.rsplit("/", 1)[1])
            record, asset = next((record, asset) for record in self.records
                                 for asset in record["assets"] if asset["id"] == identity)
            if method == "DELETE":
                self.assertTrue(record["draft"])
                record["assets"].remove(asset)
                del self.assets[record["tag_name"]][asset["name"]]
            else:
                Path(output).write_bytes(self.assets[record["tag_name"]][asset["name"]])
            return ""
        if path.startswith("https://uploads.github.com/"):
            url = urlparse(path)
            identity = int(url.path.split("/")[-2])
            record = next(record for record in self.records if record["id"] == identity)
            self.assertTrue(record["draft"])
            name = parse_qs(url.query)["name"][0]
            filename = Path(args[args.index("--input") + 1])
            self.assets[record["tag_name"]][name] = filename.read_bytes()
            self.next_asset_id += 1
            asset = {"id": self.next_asset_id, "name": name, "state": "uploaded"}
            record["assets"].append(asset)
            return json.dumps(asset)
        identity = int(path.rsplit("/", 1)[1])
        record = next(record for record in self.records if record["id"] == identity)
        if method == "PATCH":
            self.tag(record["tag_name"], record["target_commitish"])
            record.update(json.loads(input))
        return json.dumps(record)

    def commit(self, schema, path=None, steps=()):
        Path(path or "src/store").parent.mkdir(parents=True, exist_ok=True)
        Path("src/store").mkdir(parents=True, exist_ok=True)
        if path is None:
            body = "".join(f'    .{{ .sqlite = &.{{"{step}"}}, .mysql = &.{{}} }},\n' for step in steps)
            Path("src/store/migrations.zig").write_text(
                f"pub const baseline: u32 = {schema - len(steps)};\n\npub const steps = [_]Step{{\n{body}}};\n")
        else:
            Path(path).write_text(f"const x = 1;\npub const schema_version: u32 = {schema};\n")
        with open("history", "a") as history:
            history.write(f"{schema}\n")
        git("add", "-A")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", f"schema {schema}")
        return git("rev-parse", "HEAD")

    def main(self, sha):
        git("push", "-q", "-f", "origin", f"{sha}:refs/heads/main")

    def tag(self, tag, sha):
        git("push", "-q", "origin", f"{sha}:refs/tags/{tag}")

    def published(self, tag, sha, *, draft=False, tagged=True):
        if tagged:
            self.tag(tag, sha)
        version = tag[1:]
        names = release.publication.expected_assets(version)
        payload = {name: f"{name} bytes".encode() for name in names - {"SHA256SUMS", "install.sh"}}
        payload["SHA256SUMS"] = "".join(
            f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in sorted(payload.items())).encode()
        payload["install.sh"] = b"#!/bin/sh\nexit 0\n"
        self.assets[tag] = payload
        identity = len(self.records) + 1
        assets = []
        for name in names:
            self.next_asset_id += 1
            assets.append({"id": self.next_asset_id, "name": name, "state": "uploaded"})
        self.records.append({"id": identity, "tag_name": tag, "draft": draft, "prerelease": False,
                             "target_commitish": sha,
                             "upload_url": f"https://uploads.github.com/repos/test/rui/releases/{identity}/assets{{?name,label}}",
                             "assets": assets})

    def plan(self, sha):
        with contextlib.redirect_stderr(io.StringIO()):
            return release.plan(sha)

    def test_versions_count_releases_within_a_schema(self):
        first = self.commit(35)
        second = self.commit(35)
        third = self.commit(36)
        self.main(second)
        self.assertEqual(self.plan(first), "0.35.0")
        with self.assertRaisesRegex(SystemExit, "not on main"):
            self.plan(third)
        self.main(third)
        self.published("v0.35.0", first)
        self.assertEqual(self.plan(second), "0.35.1")
        self.published("v0.35.1", second)
        self.assertEqual(self.plan(third), "0.36.0")
        self.assertIsNone(self.plan(second))
        self.assertIsNone(self.plan(first))
        self.tag("v0.36.x", second)
        self.tag("w0.36.4", second)
        self.assertEqual(self.plan(third), "0.36.0")

    def test_orphan_tag_and_tagless_draft_resume_the_same_version(self):
        first = self.commit(48)
        self.main(first)
        self.tag("v0.48.0", first)
        self.assertEqual(self.plan(first), "0.48.0")
        second = self.commit(48)
        self.main(second)
        self.published("v0.48.1", second, draft=True, tagged=False)
        self.assertEqual(self.plan(second), "0.48.1")
        self.assertEqual(self.plan(second), "0.48.1")

    def test_duplicate_published_release_is_verified_not_republished(self):
        sha = self.commit(48)
        self.main(sha)
        self.published("v0.48.0", sha)
        self.assertIsNone(self.plan(sha))
        self.assertTrue(any("Accept: application/octet-stream" in call for call in self.gh_calls))
        self.assets["v0.48.0"].pop("install.sh")
        self.records[0]["assets"] = [asset for asset in self.records[0]["assets"] if asset["name"] != "install.sh"]
        with self.assertRaises(SystemExit):
            self.plan(sha)

    def test_newer_publication_skips_a_stale_candidate_and_repairs_latest_pointer(self):
        first = self.commit(48)
        second = self.commit(48)
        self.main(second)
        self.published("v0.48.0", first)
        self.published("v0.48.1", second)
        self.assertIsNone(self.plan(first))
        release.repair(first)
        self.assertEqual(git("ls-remote", "origin", "refs/heads/stable").split()[0], second)
        release.repair(first)
        self.assertEqual(git("ls-remote", "origin", "refs/heads/stable").split()[0], second)

    def test_published_release_with_failed_pointer_update_retries_without_asset_mutation(self):
        sha = self.commit(48)
        self.main(sha)
        self.published("v0.48.0", sha, draft=True, tagged=False)
        payload = self.assets.pop("v0.48.0")
        self.records.clear()
        directory = Path("dist")
        directory.mkdir()
        for name, data in payload.items():
            (directory / name).write_bytes(data)
        notes = Path("notes.md")
        notes.write_text("Release notes\n")
        with patch("release.publication.repair_stable", side_effect=SystemExit("pointer update failed")), \
                self.assertRaisesRegex(SystemExit, "pointer update failed"):
            release.main(["publish", "0.48.0", sha, str(directory), str(notes)])
        self.assertFalse(self.records[0]["draft"])
        self.assertEqual(git("ls-remote", "origin", "refs/heads/stable"), "")
        mutations = [call for call in self.gh_calls if "--method" in call]
        with contextlib.redirect_stderr(io.StringIO()):
            release.main(["publish", "0.48.0", sha, str(directory), str(notes)])
        self.assertEqual(git("ls-remote", "origin", "refs/heads/stable").split()[0], sha)
        self.assertEqual(mutations, [call for call in self.gh_calls if "--method" in call])

    def test_npm_retry_requires_the_requested_public_version_and_commit(self):
        first = self.commit(48)
        second = self.commit(48)
        self.main(second)
        self.published("v0.48.0", second)
        for version, sha in [("0.48.1", second), ("0.48.0", first)]:
            with self.subTest(version=version, sha=sha), self.assertRaisesRegex(SystemExit, "identity changed"):
                release.publish(version, sha, Path("missing"), Path("missing"))
        self.assertEqual(git("ls-remote", "origin", "refs/heads/stable"), "")

    def test_npm_retry_publishes_only_verified_public_bytes_dependencies_first(self):
        sha = self.commit(48)
        self.main(sha)
        self.published("v0.48.0", sha)
        files = self.assets["v0.48.0"]
        root = "rui-0.48.0.tgz"
        platforms = {name.replace("rui-", "ruicode-").removesuffix("-0.48.0.tgz"): "0.48.0"
                     for name in files if name != root and name.endswith(".tgz")}
        public = Path("public").resolve()
        public.mkdir()
        for name in [*platforms, "ruicode"]:
            filename = name.replace("ruicode", "rui") + "-0.48.0.tgz"
            files[filename] = npm_package(name, "0.48.0", platforms if filename == root else {})
            (public / filename).write_bytes(files[filename])
        files["SHA256SUMS"] = "".join(
            f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in files.items()
            if name.endswith((".tar.gz", ".tgz"))).encode()
        candidate = Path("dist")
        candidate.mkdir()
        for name, data in files.items():
            (candidate / name).write_bytes(data)
        rebuilt = npm_package("ruicode", "0.48.0", platforms, build="rebuilt")
        (candidate / root).write_bytes(rebuilt)
        (candidate / "SHA256SUMS").write_bytes(files["SHA256SUMS"].replace(
            hashlib.sha256(files[root]).hexdigest().encode(), hashlib.sha256(rebuilt).hexdigest().encode()))
        release.main(["publish", "0.48.0", sha, "dist", "notes", "--npm-output", "output"])
        digests = json.loads(Path("output").read_text().removeprefix("npm_digests="))
        self.assertEqual(digests, {name: hashlib.sha256(data).hexdigest() for name, data in files.items()
                                   if name.endswith(".tgz")})
        run, log = self.npm_workflow(public)
        result = run(digests)
        self.assertEqual(result.returncode, 0, result.stderr)
        order = (log / "order").read_text().splitlines()
        self.assertEqual(order[-1], root)
        self.assertCountEqual(order, set(digests) - {"rui-linux-x64-0.48.0.tgz"})
        for name in order:
            self.assertEqual((log / name).read_bytes(), files[name])
        (log / "order").unlink()
        for case, name, data in [
            ("missing root", root, None), ("extra", "extra.tgz", files[root]), ("changed bytes", root, rebuilt),
            ("wrong version", root, npm_package("ruicode", "0.48.1", platforms)),
            ("wrong platform", "rui-linux-x64-0.48.0.tgz", npm_package("other", "0.48.0", {})),
            ("missing dependencies", root, npm_package("ruicode", "0.48.0", {})),
        ]:
            with self.subTest(case=case):
                hashes = digests.copy()
                if data is None:
                    (public / name).unlink()
                else:
                    (public / name).write_bytes(data)
                    if case != "changed bytes":
                        hashes[name] = hashlib.sha256(data).hexdigest()
                self.assertNotEqual(run(hashes).returncode, 0)
                self.assertFalse((log / "order").exists())
                if name in files:
                    (public / name).write_bytes(files[name])
                else:
                    (public / name).unlink()

    def npm_workflow(self, public):
        tools = Path("tools").resolve()
        tools.mkdir()
        for tool in NPM_WORKFLOW_TOOLS:
            (tools / tool).symlink_to(shutil.which(tool))
        (tools / "gh").write_text('''#!/bin/sh
[ "$1 $2 $3" = "release download v0.48.0" ] || exit 1
for dir do :; done
cp -R "$PUBLIC" "$dir"
''')
        (tools / "npm").write_text('''#!/bin/sh
case "$1" in
    install) exit 0 ;;
    view)
        if [ "$2" = "$PUBLISHED" ]; then echo 0.48.0; exit 0; fi
        echo 'npm error code E404' >&2
        exit 1 ;;
    publish) for file do :; done; cp "$file" "$LOG/"; echo "${file##*/}" >> "$LOG/order" ;;
    *) exit 1 ;;
esac
''')
        for tool in ("gh", "npm"):
            (tools / tool).chmod(0o755)
        log = Path("log").resolve()
        log.mkdir()
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        step = workflow.split("  npm_publish:\n")[1].split("        run: |\n")[1]
        environment = dict(PATH=str(tools), RUNNER_TEMP=str(Path.cwd()), PUBLIC=str(public), LOG=str(log),
                           VERSION="0.48.0", GITHUB_REPOSITORY="test/rui", PUBLISHED="ruicode-linux-x64@0.48.0")

        def run(hashes):
            return subprocess.run(["/bin/bash", "-c", step], cwd=ROOT, env=dict(environment, DIGESTS=json.dumps(hashes)),
                                  capture_output=True, text=True)

        return run, log

    def test_refuses_divergent_release_history_and_outside_main_candidate(self):
        first = self.commit(48)
        second = self.commit(48)
        git("checkout", "-q", "--detach", first)
        divergent = self.commit(49)
        self.main(second)
        with self.assertRaisesRegex(SystemExit, "not on main"):
            self.plan(divergent)
        self.tag("v0.48.0", divergent)
        with self.assertRaisesRegex(SystemExit, "divergent history"):
            self.plan(second)

    def test_refuses_lower_schema_and_pending_release_rewind(self):
        first = self.commit(48)
        second = self.commit(47)
        self.main(second)
        self.published("v0.48.0", first)
        with self.assertRaisesRegex(SystemExit, "lower schema"):
            self.plan(second)
        self.records.clear()
        self.tag("v0.48.1", second)
        with self.assertRaisesRegex(SystemExit, "pending release"):
            self.plan(first)

    def test_release_number_order_must_not_rewind_main_history(self):
        first = self.commit(48)
        second = self.commit(48)
        self.main(second)
        self.tag("v0.48.1", first)
        self.tag("v0.48.0", second)
        with self.assertRaisesRegex(SystemExit, "release history rewinds"):
            self.plan(second)

    def test_draft_and_tag_must_agree_on_immutable_sha(self):
        first = self.commit(48)
        second = self.commit(48)
        self.main(second)
        self.published("v0.48.0", first, draft=True)
        self.records[0]["target_commitish"] = second
        with self.assertRaisesRegex(SystemExit, "does not match its tag SHA"):
            self.plan(second)
        self.records[0]["target_commitish"] = "main"
        with self.assertRaises(SystemExit):
            self.plan(second)

    def test_revalidates_version_before_publisher_mutations(self):
        first = self.commit(48)
        second = self.commit(48)
        self.main(second)
        self.published("v0.48.0", first)
        with self.assertRaisesRegex(SystemExit, "identity changed"):
            release.publish("0.48.0", second, Path("missing"), Path("missing"))
        self.assertFalse(any("--method" in call for call in self.gh_calls))

    def test_refuses_to_ship_a_released_migration_step_with_other_text(self):
        shipped = self.commit(48, steps=["CREATE TABLE a(x)"])
        drifted = self.commit(48, steps=["CREATE TABLE a(y)"])
        self.main(drifted)
        self.published("v0.48.0", shipped)
        with self.assertRaisesRegex(SystemExit, r"changes the migration steps from \[47\] below the format that v0\.48\.0 shipped"):
            self.plan(drifted)
        appended = self.commit(49, steps=["CREATE TABLE a(x)", "ALTER TABLE a RENAME x TO y"])
        self.main(appended)
        self.assertEqual(self.plan(appended), "0.49.0")

    def test_refuses_a_new_migration_step_below_the_released_format(self):
        shipped = self.commit(52)
        backfilled = self.commit(52, steps=["SELECT 1"])
        self.main(backfilled)
        self.published("v0.52.0", shipped)
        with self.assertRaisesRegex(SystemExit, r"migration steps from \[51\].*v0\.52\.0"):
            self.plan(backfilled)

    def test_pending_draft_cannot_mask_drift_from_last_public_schema(self):
        shipped = self.commit(48, steps=["CREATE TABLE a(x)"])
        drifted = self.commit(48, steps=["CREATE TABLE a(y)"])
        self.main(drifted)
        self.published("v0.48.0", shipped)
        self.published("v0.48.1", drifted, draft=True)
        with self.assertRaisesRegex(SystemExit, "that v0.48.0 shipped"):
            self.plan(drifted)

    def test_local_only_tag_does_not_reserve_a_release_version(self):
        sha = self.commit(48)
        self.main(sha)
        git("tag", "v0.48.9", sha)
        self.assertEqual(self.plan(sha), "0.48.0")

    def test_revisions_before_the_store_split_read_the_format_from_src_store_zig(self):
        before = self.commit(35, "src/store.zig")
        after = self.commit(36)
        self.main(after)
        self.assertEqual(self.plan(before), "0.35.0")
        self.assertEqual(self.plan(after), "0.36.0")

    def test_schema_must_be_declared_and_refs_are_not_release_sources(self):
        Path("src/store").mkdir(parents=True)
        Path("src/store/schema.zig").write_text("const schema_version = 35;\n")
        git("add", "-A")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "no schema")
        sha = git("rev-parse", "HEAD")
        self.main(sha)
        with self.assertRaisesRegex(SystemExit, "declares neither migration steps nor a schema_version"):
            self.plan(sha)
        for ref in ("main", "refs/pull/1/head", "--all"):
            with self.subTest(ref=ref), self.assertRaisesRegex(SystemExit, "commit SHA"):
                self.plan(ref)


class InstallerTemplateTest(unittest.TestCase):
    def test_installer_policy_follows_the_pinned_source(self):
        source = (ROOT / "src/download_policy.zig").read_text()
        policy = release.download_policy(source)
        self.assertEqual((policy.connect_seconds, policy.download_seconds, policy.retry_codes), (10, 300, (6, 28)))
        mutated = (source.replace("pub const connect_timeout_seconds: u32 = 10;", "pub const connect_timeout_seconds: u32 = 7;")
                   .replace("pub const download_timeout_seconds: u32 = 300;", "pub const download_timeout_seconds: u32 = 80;")
                   .replace("pub const retry_exit_codes = [_]u8{ 6, 28 };", "pub const retry_exit_codes = [_]u8{ 7, 35 };"))
        self.assertNotEqual(source, mutated)
        changed = release.download_policy(mutated)
        self.assertEqual((changed.connect_seconds, changed.download_seconds, changed.retry_codes), (7, 80, (7, 35)))
        digests = {platform: "a" * 64 for platform in release.PLATFORMS}
        text = release.installer(TEMPLATE, "0.35.2", digests, PUBLISH, changed)
        self.assertIn("--connect-timeout 7 --max-time 80", text)
        self.assertIn("7|35)", text)
        for invalid in (source.replace("connect_timeout_seconds", "missing_timeout", 1),
                        source + "\npub const connect_timeout_seconds: u32 = 10;\n",
                        source.replace("connect_timeout_seconds: u32 = 10;", "connect_timeout_seconds: u32 = 0;"),
                        source.replace("connect_timeout_seconds: u32 = 10;", "connect_timeout_seconds: u64 = 10;"),
                        source.replace("connect_timeout_seconds: u32 = 10;", "connect_timeout_seconds: u32 = 301;"),
                        source.replace("download_timeout_seconds: u32 = 300;", "download_timeout_seconds: u32 = 86401;"),
                        source.replace("retry_exit_codes = [_]u8{ 6, 28 };", "retry_exit_codes = [_]u8{};"),
                        source.replace("retry_exit_codes = [_]u8{ 6, 28 };", "retry_exit_codes = [_]u8{ 0, 6 };"),
                        source.replace("retry_exit_codes = [_]u8{ 6, 28 };", "retry_exit_codes = [_]u8{ 6, 6 };"),
                        source.replace("retry_exit_codes = [_]u8{ 6, 28 };", "retry_exit_codes = [_]u8{ 6, 999 };")):
            with self.subTest(invalid=invalid[-80:]), self.assertRaises(SystemExit):
                release.download_policy(invalid)
        spaced = (source.replace("connect_timeout_seconds: u32 = 10;", "connect_timeout_seconds : u32 = 1_0 ;")
                  .replace("retry_exit_codes = [_]u8{ 6, 28 };", "retry_exit_codes = [_]u8 { 6, 2_8, };"))
        self.assertEqual(release.download_policy(spaced), policy)
        for partial in (TEMPLATE.replace("@RETRY_EXIT_CODES@", ""), TEMPLATE.replace("@CONNECT_TIMEOUT_SECONDS@", "")):
            with self.assertRaisesRegex(SystemExit, "incomplete"):
                release.installer(partial, "0.35.2", digests, PUBLISH, policy)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "target"
            (target / "release").mkdir(parents=True)
            (target / "src").mkdir()
            (target / "release/install.sh").write_text(TEMPLATE)
            shutil.copyfile(ROOT / "release/platforms.json", target / "release/platforms.json")
            (target / "release/publish.sh").write_text(PUBLISH)
            (target / "src/download_policy.zig").write_text(mutated)
            sums = root / "SHA256SUMS"
            sums.write_text("".join(f"{digest}  rui-0.35.2-{platform}.tar.gz\n" for platform, digest in digests.items()))
            output = root / "install.sh"
            command = [sys.executable, str(ROOT / "tests/ci/release.py"), "installer", "0.35.2", str(sums), str(output),
                       "--source-root", str(target)]
            subprocess.run(command, check=True, capture_output=True, text=True)
            self.assertEqual(output.read_text(), text)
            (target / "src/download_policy.zig").write_text(mutated + "\npub const connect_timeout_seconds: u32 = 7;\n")
            output.unlink()
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertFalse(output.exists())

            tools = root / "tools"
            tools.mkdir()
            curl = tools / "curl"
            curl.write_text("""#!/bin/sh
if [ -e "$TEST_LOG" ]; then printf '%s\n' "$*" >> "$TEST_LOG"; exit 99; fi
printf '%s\n' "$*" > "$TEST_LOG"
for arg; do
    if [ "$previous" = -o ]; then output=$arg; fi
    previous=$arg
done
printf '%s' "$TEST_ELAPSED"
if [ "$TEST_CODE" = 0 ]; then printf partial > "$output"; fi
exit "$TEST_CODE"
""")
            curl.chmod(0o755)
            home = root / "home"
            home.mkdir()
            log = root / "curl.log"
            for source_text, threshold, codes in ((source, 10, (6, 28)), (mutated, 7, (7, 35))):
                current = release.download_policy(source_text)
                output.write_text(release.installer(TEMPLATE, "0.35.2", digests, PUBLISH, current))
                for elapsed, enough in ((current.download_seconds - threshold - 1, True),
                                        (current.download_seconds - threshold, False)):
                    for code in installer_exit_witnesses(codes):
                        log.unlink(missing_ok=True)
                        env = {**os.environ, "HOME": str(home), "PATH": f"{tools}:/usr/bin:/bin",
                               "TEST_LOG": str(log), "TEST_CODE": str(code), "TEST_ELAPSED": f"{elapsed}.1"}
                        result = subprocess.run(["sh", str(output)], env=env, stdout=subprocess.DEVNULL,
                                                stderr=subprocess.DEVNULL, timeout=10)
                        expected_retry = enough and code in codes
                        self.assertEqual(result.returncode, 99 if expected_retry else code or 1,
                                         (current, elapsed, code))
                        calls = log.read_text().splitlines()
                        self.assertEqual(len(calls), 2 if expected_retry else 1)
                        self.assertIn(f"--connect-timeout {threshold} --max-time {current.download_seconds}", calls[0])
                        if expected_retry:
                            self.assertIn(f"--connect-timeout {threshold} --max-time {threshold}", calls[1])
                            self.assertIn("--ipv4", calls[1])
            self.assertFalse((home / ".local/bin/rui").exists())

    def test_selects_the_archive_for_every_supported_machine(self):
        sys.path.insert(0, str(ROOT / "tests/integration"))
        import os_semantics

        digests = {"darwin-arm64": "a" * 64, "linux-x86_64": "b" * 64, "linux-arm64": "c" * 64}
        cases = (("Darwin", "arm64", "darwin-arm64"), ("Linux", "x86_64", "linux-x86_64"),
                 ("Linux", "aarch64", "linux-arm64"), ("Linux", "arm64", "linux-arm64"),
                 ("Linux", "armv7l", None), ("Darwin", "x86_64", None))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tools = root / "tools"
            tools.mkdir()
            (tools / "uname").write_text('#!/bin/sh\nif [ "$1" = -s ]; then echo "$TEST_SYSTEM"; else echo "$TEST_MACHINE"; fi\n')
            (tools / "curl").write_text('#!/bin/sh\nfor argument; do case $argument in https://*) echo "$argument" > "$TEST_URL" ;; esac; done\nexit 99\n')
            for tool in tools.iterdir():
                tool.chmod(0o755)
            installer = root / "install.sh"
            installer.write_text(release.installer(TEMPLATE, "0.35.2", digests, PUBLISH, POLICY))
            for system, machine, platform in cases:
                self.assertEqual(os_semantics.release_target(system, machine), platform, (system, machine))
                url = root / "url"
                url.unlink(missing_ok=True)
                home = root / "home"
                home.mkdir(exist_ok=True)
                env = {**os.environ, "HOME": str(home), "PATH": f"{tools}:/usr/bin:/bin",
                       "TEST_SYSTEM": system, "TEST_MACHINE": machine, "TEST_URL": str(url)}
                result = subprocess.run(["sh", str(installer)], env=env, capture_output=True, text=True, timeout=10)
                if platform is None:
                    self.assertEqual(result.returncode, 1, (system, machine))
                    self.assertIn("Supported platforms", result.stderr)
                    self.assertFalse(url.exists())
                else:
                    self.assertEqual(result.returncode, 99, (system, machine, result.stderr))
                    self.assertTrue(url.read_text().strip().endswith(f"/rui-0.35.2-{platform}.tar.gz"))

    def test_installer_uses_only_unambiguous_machine_names_for_published_archives(self):
        targets = json.loads((ROOT / "release/platforms.json").read_text())
        digests = {platform: "a" * 64 for platform in targets}
        for invalid in ("Linux/x86_64", "Linux/*", "Linux/arm64)", "Linux/arm64"):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(SystemExit, "release machine"):
                arm = {**targets["linux-arm64"], "uname": ["Linux/arm64", invalid]}
                release.installer(TEMPLATE, "0.35.2", digests, PUBLISH, POLICY, targets={**targets, "linux-arm64": arm})
        for invalid in ({**targets, "extra": {}}, {"linux-arm64": targets["linux-arm64"]}):
            with self.assertRaisesRegex(SystemExit, "release archives"):
                release.installer(TEMPLATE, "0.35.2", digests, PUBLISH, POLICY, targets=invalid)

    def test_fills_every_placeholder_with_checked_digests(self):
        digests = {"darwin-arm64": "a" * 64, "linux-x86_64": "b" * 64, "linux-arm64": "c" * 64}
        text = release.installer(TEMPLATE, "0.35.2", digests, PUBLISH, POLICY)
        self.assertIn("version='0.35.2'", text)
        self.assertIn("digest_darwin_arm64='" + "a" * 64 + "'", text)
        self.assertIn("digest_linux_x86_64='" + "b" * 64 + "'", text)
        self.assertIn("digest_linux_arm64='" + "c" * 64 + "'", text)
        self.assertIn("rui_publish() {", text)
        self.assertNotRegex(text, r"@[A-Z0-9_]+@")
        with self.assertRaisesRegex(SystemExit, "SHA-256"):
            release.installer(TEMPLATE, "0.35.2", dict(digests, **{"linux-x86_64": "x"}), PUBLISH, POLICY)
        with self.assertRaisesRegex(SystemExit, "unfilled"):
            release.installer(TEMPLATE + "@NEW_FIELD@\n", "0.35.2", digests, PUBLISH, POLICY)
        with self.assertRaisesRegex(SystemExit, "placeholders"):
            release.installer(TEMPLATE, "0.35.2", digests, PUBLISH + "@VERSION@\n", POLICY)
        for template in (TEMPLATE.replace("@PUBLISH@\n", ""), TEMPLATE + "@PUBLISH@\n"):
            with self.assertRaisesRegex(SystemExit, "exactly once"):
                release.installer(template, "0.35.2", digests, PUBLISH, POLICY)

    def test_real_generation_uses_target_prehelper_installer_source(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "target"
            (target / "release").mkdir(parents=True)
            template = ("#!/bin/sh\nversion='@VERSION@'\n"
                        "digest_darwin_arm64='@SHA256_DARWIN_ARM64@'\n"
                        "digest_linux_x86_64='@SHA256_LINUX_X86_64@'\n"
                        "digest_linux_arm64='@SHA256_LINUX_ARM64@'\n@PUBLISH@\n"
                        'rui_publish "$HOME/.local" "$release"\n')
            publisher = ('rui_publish() {\n'
                         '    ln -s "$2/bin/rui" "$1/bin/rui.next" && mv -f "$1/bin/rui.next" "$1/bin/rui"\n'
                         '}\n')
            (target / "release/install.sh").write_text(template)
            (target / "release/publish.sh").write_text(publisher)
            sums = root / "SHA256SUMS"
            digests = {platform: character * 64 for platform, character in
                       zip(release.PLATFORMS, ("a", "b", "c"))}
            sums.write_text("".join(f"{digest}  rui-0.40.0-{platform}.tar.gz\n"
                                    for platform, digest in digests.items()))
            output = root / "install.sh"
            result = subprocess.run([sys.executable, str(ROOT / "tests/ci/release.py"), "installer",
                                     "0.40.0", str(sums), str(output), "--source-root", str(target)],
                                    check=True, capture_output=True, text=True, timeout=300)
            self.assertEqual(result.stdout, "")
            self.assertEqual(output.read_text(), release.installer(template, "0.40.0", digests, publisher, None))
            self.assertNotIn("--publish-install", output.read_text())

    def test_publication_pastes_the_promotion_table_without_measuring(self):
        publication = (ROOT / ".github/workflows/release.yml").read_text().split("  publish:", 1)[1]
        for measuring in ("host_memory.py", "pip install", "Measure the released", "memory_fetch", "rui-linux-x86_64"):
            with self.subTest(measuring=measuring):
                self.assertNotIn(measuring, publication)
        self.assertIn("--pattern 'rui-*'", publication)
        self.assertIn("-path '*/rui-host-memory/host-memory.md'", publication)
        self.assertIn('printf \'### Host memory\\n\\nNot measured:', publication)

    def test_publication_binds_installer_source_to_artifact_target(self):
        publication = (ROOT / ".github/workflows/release.yml").read_text().split("  publish:", 1)[1]
        self.assertIn("ref: ${{ inputs.sha }}\n          path: .release-source", publication)
        self.assertIn('dist/install.sh --source-root .release-source', publication)

    def test_template_refuses_to_install(self):
        result = subprocess.run(["sh", str(ROOT / "release/install.sh")], check=False, capture_output=True, text=True,
                                env={**os.environ, "HOME": "/nonexistent"}, timeout=300)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unpublished installer template", result.stderr)

    def test_publish_fragment_parses_as_posix_sh(self):
        for shell in ("sh", "dash"):
            if shell == "sh" or shutil.which(shell):
                with self.subTest(shell=shell):
                    result = subprocess.run([shell, "-n", str(ROOT / "release/publish.sh")],
                                            check=False, capture_output=True, text=True, timeout=300)
                    self.assertEqual(result.returncode, 0, result.stderr)

    def test_publish_fragment_reads_the_database_the_build_names(self):
        self.assertIn('pub const database_suffix = "/rui.sqlite3";', (ROOT / "src/store_path.zig").read_text())
        self.assertIn('pub const database_suffix = store_path.database_suffix;', (ROOT / "src/platform.zig").read_text())
        self.assertIn('"$1/rui.sqlite3"', PUBLISH)

    def test_only_installers_call_the_fragment(self):
        def users(name):
            return set(git("grep", "-l", "-F", name, "--", ":!*.md", ":!tests/ci/test_release.py", cwd=ROOT).splitlines())
        self.assertEqual(users("rui_publish"), {"release/publish.sh", "release/install.sh", "install.sh"})
        self.assertEqual(users("_rui_selected"), {"release/publish.sh", "tests/integration/host_status_integration.py"})


if __name__ == "__main__":
    unittest.main()
