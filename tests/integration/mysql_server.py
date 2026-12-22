#!/usr/bin/env python3
"""The one pinned MySQL 8.4 image Rui's tests run, and how they start it.

mysql_wire_integration.py imports this file. check.yml runs it as a script
for the unit binary's live dialect check:

  mysql_server.py start NAME SOCKET_DIR STATUS_FILE
      `docker run --detach` (the pull included), with root's password from
      RUI_TEST_MYSQL_ROOT_PASSWORD; writes the TLS endpoint or failure status to STATUS_FILE.
  mysql_server.py wait NAME STATUS_FILE
      fails when `start` failed, else blocks until the server is ready.

The unit server keeps the image's durability settings. Its optimizer
statistics and table cache partition count are set by UNIT_SERVER_COMMAND.
Its Unix socket is SOCKET_DIR/mysqld.sock, a directory shared with the host.

It also holds the one pinned ProxySQL image, which `start_proxy` runs in
front of a server through that same directory (store_rounds_cases.py).
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from contextlib import contextmanager

import host_process
import live_engines

UNIT_SERVER = ("--tmpfs", "/var/lib/mysql")
# MySQL 8.4: connection churn spreads the same tables over sixteen table cache instances and evicts
# handles even in one shard.
UNIT_SERVER_COMMAND = ("--innodb-stats-persistent=OFF", "--table-open-cache-instances=4")
IMAGE = "mysql:8.4.13@sha256:a0225d1ea6631c8bc2385dc4c2faba17bbf1834ecf369e1659a9a382bd8d5dd7"
READY_SECONDS = 180
PROXY_IMAGE = "proxysql/proxysql:3.0.11@sha256:a504b3624312497f493a37426329af8efa044373906b8f9733c111b510285844"
PROXY_CONFIG = """datadir="/var/lib/proxysql"
mysql_variables=
{{
    interfaces={interface}
    server_version="8.4.13"
    multiplexing=true
    default_authentication_plugin="caching_sha2_password"
    monitor_enabled=false
}}
mysql_servers=
(
    {{ address={server}, port=0, hostgroup=0 }}
)
mysql_users=
(
    {{ username="root", password={password}, default_hostgroup=0, active=1 }}
)
"""
PROXY_MOUNT = "/var/run/mysqld"


def docker(*args, **kwargs):
    return subprocess.run(["docker", *args], check=True, text=True, **kwargs)


def socket_path(socket_dir):
    return os.path.join(socket_dir, "mysqld.sock")


def start(name, socket_dir, root_password, *arguments, command=()):
    os.chmod(socket_dir, 0o777)
    docker("run", "--detach", "--name", name, "--env", f"MYSQL_ROOT_PASSWORD={root_password}",
           "--volume", f"{socket_dir}:/var/run/mysqld", *arguments, IMAGE, *command, capture_output=True)


@contextmanager
def fixture_socket(name):
    with tempfile.TemporaryDirectory(prefix="rui-mysql-") as root:
        socket_dir = os.path.join(root, "socket")
        os.mkdir(socket_dir)
        try:
            yield socket_dir
        finally:
            subprocess.run(["docker", "rm", "--force", "--volumes", name], check=False, capture_output=True)


def start_tls(name, socket_dir, root_password, *arguments, command=()):
    certs = os.path.join(os.path.dirname(socket_dir), "certs")
    os.mkdir(certs)
    subprocess.run(["openssl", "req", "-new", "-x509", "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1",
                    "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", os.path.join(certs, "server.key"),
                    "-out", os.path.join(certs, "server.crt")], check=True, capture_output=True)
    os.chmod(certs, 0o755)
    os.chmod(os.path.join(certs, "server.key"), 0o644)
    start(name, socket_dir, root_password, *arguments, "--publish", "127.0.0.1::3306",
          "--volume", f"{certs}:/certs:ro",
          command=("--ssl-ca=/certs/server.crt", "--ssl-cert=/certs/server.crt", "--ssl-key=/certs/server.key", *command))
    wait_ready(name)
    port = docker("port", name, "3306/tcp", capture_output=True).stdout.split()[0].rsplit(":", 1)[1]
    return port, os.path.join(certs, "server.crt")


def proxy_socket_path(socket, name):
    return os.path.join(os.path.dirname(socket), f"{name}.sock")


def config_string(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def proxy_config(socket, name, root_password):
    return PROXY_CONFIG.format(
        interface=config_string(f"{PROXY_MOUNT}/{os.path.basename(proxy_socket_path(socket, name))}"),
        server=config_string(f"{PROXY_MOUNT}/{os.path.basename(socket)}"),
        password=config_string(root_password))


def start_proxy(name, socket, root_password, config_path):
    path = proxy_socket_path(socket, name)
    with open(config_path, "w", encoding="utf-8") as config:
        config.write(proxy_config(socket, name, root_password))
    docker("run", "--detach", "--name", name, "--network", "none", "--volume", f"{os.path.dirname(socket)}:{PROXY_MOUNT}",
           "--volume", f"{config_path}:/etc/proxysql.cnf:ro", PROXY_IMAGE, capture_output=True)

    def observe():
        running = docker("inspect", "--format", "{{.State.Running}}", name, capture_output=True).stdout.strip()
        if running != "true":
            raise SystemExit("ProxySQL exited before it was ready:\n" + docker("logs", name, capture_output=True).stderr)
        return os.path.exists(path)

    host_process.wait_for(observe, f"ProxySQL listening on {path}", timeout=READY_SECONDS, interval=0.2)


def wait_ready(name):
    def observe():
        running = docker("inspect", "--format", "{{.State.Running}}", name, capture_output=True).stdout.strip()
        if running != "true":
            raise SystemExit("MySQL exited before it was ready:\n" + docker("logs", name, capture_output=True).stderr)
        return docker("logs", name, capture_output=True).stderr

    host_process.wait_for(observe, "MySQL ready on port 3306", timeout=READY_SECONDS, interval=1,
                          ready=lambda logs: any("mysqld: ready for connections" in line and "port: 3306 " in line
                                                 for line in logs.splitlines()))


def main(argv, root_password, github_env=None):
    if argv[:1] == ["start"] and len(argv) == 4:
        name, socket_dir, status_file = argv[1:]
        status = "1"
        try:
            port, ca = start_tls(name, socket_dir, root_password, *UNIT_SERVER, "--env", "MYSQL_ROOT_HOST=%",
                                 command=UNIT_SERVER_COMMAND)
            status = json.dumps({live_engines.MYSQL_PORT: port, live_engines.MYSQL_CA: ca})
            return 0
        except subprocess.CalledProcessError as error:
            print(error.stderr, file=sys.stderr)
            status = str(abs(error.returncode))
            return error.returncode
        finally:
            pending = Path(status_file + ".tmp")
            pending.write_text(status)
            pending.replace(status_file)
    if argv[:1] == ["wait"] and len(argv) == 3:
        name, status_file = argv[1:]
        status = host_process.wait_for(lambda: Path(status_file).read_text() if os.path.exists(status_file) else "",
                                       f"{status_file} from mysql_server.py start", timeout=READY_SECONDS,
                                       interval=1)
        if status.isdecimal():
            raise SystemExit(f"mysql_server.py start exited {status}")
        tls = json.loads(status)
        if github_env:
            with open(github_env, "a", encoding="utf-8") as out:
                for key in (live_engines.MYSQL_PORT, live_engines.MYSQL_CA):
                    print(f"{key}={tls[key]}", file=out)
        return 0
    raise SystemExit(__doc__)


if __name__ == "__main__":
    password = os.environ.get(live_engines.MYSQL_ROOT_PASSWORD, "")
    github_env = os.environ.get("GITHUB_ENV")
    host_process.enter()
    sys.exit(main(sys.argv[1:], password, github_env))
