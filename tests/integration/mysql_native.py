r"""Run one isolated native MySQL 8.4 for a test or benchmark command.

Every server process is a child of this command, so ending the Slurm job ends them.
  python3 tests/integration/mysql_native.py install ROOT
  srun -N1 -n1 -c4 --mem=5G -t 00:30:00 --cpu-bind=cores \
    python3 tests/integration/mysql_native.py run --root ROOT -- COMMAND
A benchmark that needs real commits puts the data on a normal disk (ext4 or xfs):
  srun -N1 -n1 -c4 --mem=5G -t 00:30:00 --cpu-bind=cores \
    python3 tests/integration/mysql_native.py run --root ROOT --work DIR -- COMMAND
"""

import argparse
import contextlib
import hashlib
import os
import re
import secrets
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path
from typing import NamedTuple
from urllib.parse import quote, urlsplit

import os_semantics
import live_engines

MYSQL_VERSION = "8.4.13"
MYSQL_TOP = f"mysql-{MYSQL_VERSION}-linux-glibc2.28-x86_64-minimal"
MYSQL_URL = f"https://cdn.mysql.com/Downloads/MySQL-8.4/{MYSQL_TOP}.tar.xz"
MYSQL_SHA256 = "5dfbb764f731df40ef9e4f5d69aed32bdac8ba1af20bd96b7d40a942d83d4ed2"
BASEDIR_NAME = f"mysql-{MYSQL_VERSION}"
LIBAIO_SONAME = "/usr/lib/x86_64-linux-gnu/libaio.so.1"
LIBAIO_T64 = "/usr/lib/x86_64-linux-gnu/libaio.so.1t64"
SOCKET_PATH_MAX = 107
PASSWORD = re.compile(r"[A-Za-z0-9_.-]+")
READY_TRIES = 300
STOP_WAIT_S = 120
RAM_SCRATCH = Path("/dev/shm")


class InstallError(RuntimeError):
    pass


class Interrupted(BaseException):
    def __init__(self, signum):
        super().__init__(signum)
        self.signum = signum


class Server(NamedTuple):
    url: str
    socket: str
    client: list
    pid: int
    port: int
    ca: str


def basedir_of(root):
    return Path(root) / BASEDIR_NAME


def libaio_target(existing):
    if LIBAIO_SONAME in existing or LIBAIO_T64 not in existing:
        return None
    return LIBAIO_T64


def pinned(cpus, argv):
    return ["taskset", "-c", cpus, *argv] if cpus else list(argv)


def initialize_argv(basedir, datadir):
    return [f"{basedir}/bin/mysqld", "--no-defaults", f"--basedir={basedir}", f"--datadir={datadir}",
            "--initialize-insecure"]


def mysqld_argv(basedir, datadir, *, sock, port, tmp, log, certs, cpus=None, flags=()):
    argv = [f"{basedir}/bin/mysqld", "--no-defaults", f"--basedir={basedir}", f"--datadir={datadir}",
            f"--socket={sock}", f"--port={port}", "--bind-address=127.0.0.1", "--mysqlx=OFF",
            f"--tmpdir={tmp}", f"--log-error={log}",
            f"--ssl-ca={certs}/server.crt", f"--ssl-cert={certs}/server.crt", f"--ssl-key={certs}/server.key",
            *flags]
    return pinned(cpus, argv)


def client_argv(basedir, defaults_file):
    return [f"{basedir}/bin/mysql", f"--defaults-file={defaults_file}", "--no-login-paths", "-N"]


def client_cnf(path, sock, password=None):
    lines = ["[client]", "user=root", f"socket={sock}"]
    if password is not None:
        lines.append(f"password={password}")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write("\n".join(lines) + "\n")
    return Path(path)


def check_password(password):
    if not PASSWORD.fullmatch(password):
        raise ValueError("password must be letters, digits, '_', '.' or '-'")


def check_socket_path(path):
    if len(os.fsencode(str(path))) > SOCKET_PATH_MAX:
        raise ValueError(f"socket path longer than {SOCKET_PATH_MAX} bytes: {path}")


def mysql_url(password, port, ca):
    check_password(password)
    return f"mysql://root:{password}@127.0.0.1:{port}/?ssl-ca={quote(str(ca), safe='/')}"


def password_sql(password):
    check_password(password)
    return (f"ALTER USER 'root'@'localhost' IDENTIFIED BY '{password}'; "
            f"CREATE USER 'root'@'%' IDENTIFIED BY '{password}'; "
            "GRANT ALL ON *.* TO 'root'@'%' WITH GRANT OPTION; FLUSH PRIVILEGES;\n")


def child_env(basedir, environ):
    env = dict(environ)
    privlib = Path(basedir) / "privlib"
    if privlib.is_dir():
        env["LD_LIBRARY_PATH"] = os.pathsep.join(filter(None, [str(privlib), env.get("LD_LIBRARY_PATH")]))
    return env


def install(root, *, url=MYSQL_URL, sha256=MYSQL_SHA256):
    root = Path(root)
    root.mkdir(parents=True, exist_ok=True)
    tarball = root / Path(urlsplit(url).path).name
    if not tarball.exists():
        part = tarball.with_name(tarball.name + ".part")
        try:
            _fetch(url, part)
            _check(part, sha256)
            os.replace(part, tarball)
        finally:
            part.unlink(missing_ok=True)
    _check(tarball, sha256)
    basedir = basedir_of(root)
    if not (basedir / "bin" / "mysqld").exists():
        _extract(tarball, root, basedir)
    _libaio(basedir)
    return basedir


def _fetch(url, dest):
    with urllib.request.urlopen(url, timeout=60) as response, dest.open("wb") as out:
        shutil.copyfileobj(response, out)


def _check(path, sha256):
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    if digest.hexdigest() != sha256:
        raise InstallError(f"{path}: sha256 {digest.hexdigest()} does not match pinned {sha256}; refusing it")


def _extract(tarball, root, basedir):
    staging = root / f".{BASEDIR_NAME}.staging"
    shutil.rmtree(staging, ignore_errors=True)
    staging.mkdir()
    with tarfile.open(tarball, "r:xz") as archive:
        if hasattr(tarfile, "data_filter"):
            archive.extractall(staging, filter="data")
        else:
            archive.extractall(staging)
    shutil.rmtree(basedir, ignore_errors=True)
    os.replace(staging / MYSQL_TOP, basedir)
    shutil.rmtree(staging, ignore_errors=True)


def _libaio(basedir):
    target = libaio_target(frozenset(p for p in (LIBAIO_SONAME, LIBAIO_T64) if os.path.exists(p)))
    if target is None:
        return
    privlib = Path(basedir) / "privlib"
    privlib.mkdir(exist_ok=True)
    link = privlib / "libaio.so.1"
    link.unlink(missing_ok=True)
    link.symlink_to(target)


def check_work(work, mountinfo):
    if mountinfo is not None and os_semantics.filesystem_type(mountinfo, Path(work).resolve()) == "btrfs":
        raise RuntimeError(f"work folder {work} is on Btrfs; omit --work to use RAM, "
                           "or pass a folder on ext4 or xfs")


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _certs(certs):
    subprocess.run(["openssl", "req", "-new", "-x509", "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1",
                    "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", str(certs / "server.key"),
                    "-out", str(certs / "server.crt")], check=True, capture_output=True)


def _tail(path):
    path = Path(path)
    return path.read_text(errors="replace")[-2000:] if path.exists() else ""


def _pause(proc, seconds):
    with contextlib.suppress(subprocess.TimeoutExpired):
        proc.wait(timeout=seconds)


def _wait_ready(proc, client, env, log):
    for _ in range(READY_TRIES):
        if proc.poll() is not None:
            raise RuntimeError(f"mysqld exited: {_tail(log)}")
        if subprocess.run([*client, "-e", "SELECT 1"], env=env, capture_output=True).returncode == 0:
            return
        _pause(proc, 1)
    raise RuntimeError(f"mysqld not ready after {READY_TRIES}s: {_tail(log)}")


def _stop(p):
    if p is None or p.poll() is not None:
        return
    p.terminate()
    try:
        p.wait(STOP_WAIT_S)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()


@contextlib.contextmanager
def server(basedir, work, *, password, cpus=None, flags=()):
    basedir = Path(basedir)
    if not (basedir / "bin" / "mysqld").exists():
        raise RuntimeError(f"{basedir}/bin/mysqld is missing; run install first")
    check_password(password)
    check_work(work, os_semantics.mount_table())
    work = Path(work)
    work.mkdir(parents=True, exist_ok=True)
    tmp = Path(tempfile.mkdtemp(prefix="mysql-", dir=work))
    proc = None
    try:
        sock = tmp / "mysqld.sock"
        check_socket_path(sock)
        certs = tmp / "certs"
        certs.mkdir()
        _certs(certs)
        env = child_env(basedir, os.environ)
        datadir = tmp / "data"
        subprocess.run(initialize_argv(basedir, datadir), env=env, check=True, capture_output=True)
        port = free_port()
        admin = client_argv(basedir, client_cnf(tmp / "admin.cnf", sock))
        with (tmp / "mysqld.out").open("wb") as out:
            proc = subprocess.Popen(
                mysqld_argv(basedir, datadir, sock=sock, port=port, tmp=tmp, log=tmp / "error.log",
                            certs=certs, cpus=cpus, flags=flags),
                env=env, stdout=out, stderr=subprocess.STDOUT)
        _wait_ready(proc, admin, env, tmp / "error.log")
        subprocess.run(admin, input=password_sql(password), text=True, env=env, check=True, capture_output=True)
        client = client_argv(basedir, client_cnf(tmp / "client.cnf", sock, password))
        yield Server(url=mysql_url(password, port, certs / "server.crt"), socket=str(sock), client=client,
                     pid=proc.pid, port=port, ca=str(certs / "server.crt"))
    finally:
        _stop(proc)
        shutil.rmtree(tmp, ignore_errors=True)


def _interrupt(signum, _frame):
    raise Interrupted(signum)


def _run(parser, args):
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("run needs COMMAND after --")
    signal.signal(signal.SIGTERM, _interrupt)
    signal.signal(signal.SIGINT, _interrupt)
    password = secrets.token_hex(16)
    with server(basedir_of(args.root), args.work, password=password, cpus=args.cpus,
                flags=args.flag) as s:
        env = dict(os.environ, RUI_MYSQL_URL=s.url, RUI_MYSQL_SOCKET=s.socket,
                   RUI_MYSQL_CLIENT=shlex.join(s.client))
        env.update({live_engines.MYSQL_SOCKET: s.socket, live_engines.MYSQL_ROOT_PASSWORD: password,
                    live_engines.MYSQL_PORT: str(s.port), live_engines.MYSQL_CA: s.ca})
        child = subprocess.Popen(command, env=env)
        try:
            code = child.wait()
        except Interrupted:
            _stop(child)
            raise
    return code if code >= 0 else 128 - code


def argument_parser():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("install", help="download, verify and unpack MySQL").add_argument("root")
    run = actions.add_parser("run", help="run COMMAND against a fresh isolated server")
    run.add_argument("--root", required=True)
    run.add_argument("--work", default=str(RAM_SCRATCH),
                     help="folder that holds the database (default: %(default)s, RAM). Tests use the default, "
                          "whose data counts towards the job's memory; a benchmark that needs real commits "
                          "passes a folder on a normal disk")
    run.add_argument("--cpus")
    run.add_argument("--flag", action="append", default=[], help="extra mysqld option, as --flag=--name=value")
    run.add_argument("command", nargs=argparse.REMAINDER)
    return parser


def main(argv=None):
    parser = argument_parser()
    args = parser.parse_args(argv)
    try:
        if args.action == "install":
            print(install(args.root))
            return 0
        return _run(parser, args)
    except Interrupted as stop:
        return 128 + stop.signum
    except (InstallError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        print(f"mysql_native: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    import host_process

    os.environ.update(host_process.enter())
    raise SystemExit(main())
