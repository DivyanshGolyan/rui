import contextlib
import hashlib
import inspect
import io
import os
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/integration"))

import mysql_native  # noqa: E402

FAKE_URL = "https://example.invalid/fake.tar.xz"
WRONG_SHA = "0" * 64


def fake_tarball(path, members):
    with tarfile.open(path, "w:xz") as archive:
        for name, data in members.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class InstallTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR"))
        self.root = Path(self.tmp.name) / "root"
        self.root.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def test_refuses_local_tarball_with_wrong_sha256(self):
        fake_tarball(self.root / "fake.tar.xz", {f"{mysql_native.MYSQL_TOP}/bin/mysqld": b"#!/bin/sh\n"})
        with self.assertRaisesRegex(mysql_native.InstallError, "does not match pinned"):
            mysql_native.install(self.root, url=FAKE_URL, sha256=WRONG_SHA)
        self.assertFalse((self.root / mysql_native.BASEDIR_NAME).exists())

    def test_refuses_downloaded_tarball_and_leaves_no_partial(self):
        served = Path(self.tmp.name) / "served.tar.xz"
        fake_tarball(served, {f"{mysql_native.MYSQL_TOP}/bin/mysqld": b"tampered"})
        with self.assertRaises(mysql_native.InstallError):
            mysql_native.install(self.root, url=served.as_uri(), sha256=WRONG_SHA)
        self.assertEqual([], sorted(p.name for p in self.root.iterdir()))

    def test_unpacks_verified_tarball_and_is_idempotent(self):
        tarball = self.root / "fake.tar.xz"
        sha = fake_tarball(tarball, {f"{mysql_native.MYSQL_TOP}/bin/mysqld": b"#!/bin/sh\n"})
        basedir = mysql_native.install(self.root, url=FAKE_URL, sha256=sha)
        self.assertEqual(self.root / mysql_native.BASEDIR_NAME, basedir)
        self.assertTrue((basedir / "bin" / "mysqld").is_file())
        self.assertEqual(basedir, mysql_native.install(self.root, url=FAKE_URL, sha256=sha))

    def test_cli_reports_refusal_with_exit_status_one(self):
        fake_tarball(self.root / f"{mysql_native.MYSQL_TOP}.tar.xz", {"x": b"tampered"})
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            status = mysql_native.main(["install", str(self.root)])
        self.assertEqual(1, status)
        self.assertIn("does not match pinned", err.getvalue())


class LibaioTest(unittest.TestCase):
    SONAME = mysql_native.LIBAIO_SONAME
    T64 = mysql_native.LIBAIO_T64

    def test_no_shim_when_soname_exists(self):
        self.assertIsNone(mysql_native.libaio_target(frozenset({self.SONAME, self.T64})))
        self.assertIsNone(mysql_native.libaio_target(frozenset({self.SONAME})))

    def test_shim_points_at_t64_when_only_t64_exists(self):
        self.assertEqual(self.T64, mysql_native.libaio_target(frozenset({self.T64})))

    def test_no_shim_when_neither_exists(self):
        self.assertIsNone(mysql_native.libaio_target(frozenset()))


class ArgvTest(unittest.TestCase):
    BASE = Path("/opt/mysql-8.4.13")
    DATA = Path("/work/data")
    CERTS = Path("/work/certs")

    def mysqld(self, **kwargs):
        return mysql_native.mysqld_argv(self.BASE, self.DATA, sock=Path("/work/s.sock"), port=3307,
                                        tmp=Path("/work"), log=Path("/work/error.log"), certs=self.CERTS,
                                        **kwargs)

    def test_mysqld_without_cpus_is_not_pinned(self):
        argv = self.mysqld()
        self.assertEqual(f"{self.BASE}/bin/mysqld", argv[0])
        self.assertNotIn("taskset", argv)
        self.assertIn("--bind-address=127.0.0.1", argv)
        self.assertIn("--mysqlx=OFF", argv)
        self.assertIn("--port=3307", argv)
        self.assertIn(f"--ssl-key={self.CERTS}/server.key", argv)

    def test_mysqld_with_cpus_is_pinned_with_taskset(self):
        argv = self.mysqld(cpus="0-3")
        self.assertEqual(["taskset", "-c", "0-3", f"{self.BASE}/bin/mysqld"], argv[:4])

    def test_flags_follow_the_builtin_options(self):
        flags = ("--require-secure-transport=ON", "--sync-binlog=1")
        self.assertEqual(list(flags), self.mysqld(flags=flags)[-2:])
        self.assertEqual(self.mysqld(), self.mysqld(flags=()))

    def test_initialize_is_insecure_and_unpinned(self):
        argv = mysql_native.initialize_argv(self.BASE, self.DATA)
        self.assertEqual(["--initialize-insecure"], argv[-1:])
        self.assertNotIn("taskset", argv)

    def test_client_argv_reads_only_the_private_option_file(self):
        argv = mysql_native.client_argv(self.BASE, Path("/work/client.cnf"))
        self.assertEqual([f"{self.BASE}/bin/mysql", "--defaults-file=/work/client.cnf", "--no-login-paths", "-N"], argv)
        self.assertFalse(any(arg.startswith("-p") or "abc123" in arg for arg in argv))

    def test_client_cnf_is_private_and_holds_credentials(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            path = mysql_native.client_cnf(Path(tmp) / "client.cnf", "/work/s.sock", "abc123")
            self.assertEqual(0o600, path.stat().st_mode & 0o777)
            self.assertEqual("[client]\nuser=root\nsocket=/work/s.sock\npassword=abc123\n", path.read_text())
            with self.assertRaises(FileExistsError):
                mysql_native.client_cnf(path, "/work/s.sock", "abc123")

    def test_admin_cnf_has_no_password(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            path = mysql_native.client_cnf(Path(tmp) / "admin.cnf", "/work/s.sock")
            self.assertNotIn("password", path.read_text())

    def test_password_sql_only_takes_safe_passwords(self):
        sql = mysql_native.password_sql("abc123")
        self.assertIn("IDENTIFIED BY 'abc123'", sql)
        for bad in ("", "a'b", "a b", "a;DROP"):
            with self.subTest(password=bad), self.assertRaises(ValueError):
                mysql_native.password_sql(bad)


class UrlTest(unittest.TestCase):
    CA = "/work/mysql-x/certs/server.crt"

    def test_url_points_at_the_server_port(self):
        self.assertEqual(f"mysql://root:abc123@127.0.0.1:3307/?ssl-ca={self.CA}",
                         mysql_native.mysql_url("abc123", 3307, self.CA))

    def test_ca_path_is_quoted(self):
        url = mysql_native.mysql_url("abc123", 3307, "/work/my dir/server.crt")
        self.assertIn("ssl-ca=/work/my%20dir/server.crt", url)

    def test_url_rejects_unsafe_password(self):
        with self.assertRaises(ValueError):
            mysql_native.mysql_url("a/b", 3307, self.CA)


def mount_line(point, fstype):
    return f"36 35 0:30 / {point} rw,noatime shared:1 - {fstype} /dev/nvme0n1 rw\n"


class WorkFolderTest(unittest.TestCase):
    def test_refuses_btrfs_and_names_the_folder(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            root = Path(tmp).resolve()
            (root / "btrfs").mkdir()
            (root / "link").symlink_to(root / "btrfs")
            mounts = mount_line("/", "ext4") + mount_line(root / "btrfs", "btrfs")
            for name, mountinfo, refused in (
                ("btrfs", mounts, True),
                ("link/work", mounts, True),
                ("btrfs/new/work", mounts, True),
                ("work", mounts, False),
                ("btrfs", None, False),
            ):
                work = root / name
                with self.subTest(work=name, mountinfo=mountinfo is not None):
                    if refused:
                        with self.assertRaisesRegex(RuntimeError, f"{work} is on Btrfs; omit --work"):
                            mysql_native.check_work(work, mountinfo)
                    else:
                        mysql_native.check_work(work, mountinfo)

    def test_run_without_work_uses_ram(self):
        args = mysql_native.argument_parser().parse_args(["run", "--root", "root", "--", "true"])
        self.assertEqual(str(mysql_native.RAM_SCRATCH), args.work)


class HelperTest(unittest.TestCase):
    def test_server_takes_no_latency_or_benchmark_options_by_default(self):
        params = inspect.signature(mysql_native.server).parameters
        self.assertEqual(["basedir", "work", "password", "cpus", "flags"], list(params))
        self.assertEqual((), params["flags"].default)

    def test_socket_path_limit(self):
        mysql_native.check_socket_path("/work/mysql-abc/mysqld.sock")
        with self.assertRaises(ValueError):
            mysql_native.check_socket_path("/" + "x" * mysql_native.SOCKET_PATH_MAX + "/s.sock")

    def test_child_env_prepends_privlib_only_when_shim_exists(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmp:
            basedir = Path(tmp)
            environ = {"LD_LIBRARY_PATH": "/keep"}
            self.assertEqual("/keep", mysql_native.child_env(basedir, environ).get("LD_LIBRARY_PATH"))
            (basedir / "privlib").mkdir()
            self.assertEqual(f"{basedir}/privlib:/keep", mysql_native.child_env(basedir, environ)["LD_LIBRARY_PATH"])
            self.assertEqual({"LD_LIBRARY_PATH": "/keep"}, environ)


if __name__ == "__main__":
    unittest.main()
