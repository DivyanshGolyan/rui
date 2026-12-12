#!/usr/bin/env python3
import os
import secrets
import shutil
import subprocess
import sys
import tempfile

import host_process
import mysql_server
from mysql_server import docker


def main():
    test = os.path.abspath(sys.argv[1])
    password, root_password = secrets.token_hex(16), secrets.token_hex(16)
    name = f"rui-mysql-wire-{os.getpid()}"
    socket_dir = tempfile.mkdtemp(prefix="rui-mysql-")
    try:
        port, ca = mysql_server.start_tls(name, socket_dir, root_password, "--env", "MYSQL_DATABASE=rui",
                                          "--env", "MYSQL_USER=rui", "--env", f"MYSQL_PASSWORD={password}")
        env = dict(os.environ, RUI_MYSQL_SOCKET=mysql_server.socket_path(socket_dir), RUI_MYSQL_PORT=port,
                   RUI_MYSQL_PASSWORD=password, RUI_MYSQL_ROOT_PASSWORD=root_password,
                   RUI_MYSQL_CA_FILE=ca)
        result = subprocess.run([test], env=env)
        if result.returncode != 0:
            print(docker("logs", name, capture_output=True).stderr[-4000:], file=sys.stderr)
        return result.returncode
    finally:
        subprocess.run(["docker", "rm", "--force", "--volumes", name], capture_output=True)
        shutil.rmtree(socket_dir, ignore_errors=True)


if __name__ == "__main__":
    host_process.enter()
    sys.exit(main())
