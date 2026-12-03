from dataclasses import dataclass
import functools
import hashlib
import http.server
import io
from pathlib import Path
import subprocess
import tarfile
import tempfile
import threading

import os_semantics
from host_process import wait_for


ROOT = Path(__file__).resolve().parents[2]


@functools.cache
def fixture_signature(sums):
    """SHA256SUMS.sig for a fixture digest list, signed by the release signer with the public fixture
    seed that loopback release endpoints verify against."""
    with tempfile.TemporaryDirectory(prefix="rui-release-sign-") as directory:
        (Path(directory) / "SHA256SUMS").write_bytes(sums)
        # A private local cache: the checkout may not be writable by the fixture user.
        subprocess.run(["zig", "run", "--cache-dir", str(Path(directory) / "cache"),
                        "--dep", "release_signature", "-Mroot=release/sign.zig",
                        "-Mrelease_signature=src/release_signature.zig", "--", "--fixture", directory],
                       cwd=ROOT, check=True, timeout=300)
        return (Path(directory) / "SHA256SUMS.sig").read_bytes()


class Gate:

    def __init__(self):
        self.entered = threading.Event()
        self.release = threading.Event()

    def hold(self):
        self.entered.set()
        wait_for(self.release.is_set, "fixture release gate", timeout=45)


@dataclass(frozen=True)
class ReleaseArchive:
    version: str
    name: str
    archive: bytes
    digest: str

    @classmethod
    def build(cls, binary, version):
        target = os_semantics.native_release_target()
        assert target is not None, "Upgrade supports darwin-arm64, linux-x86_64 and linux-arm64"
        root = f"rui-{version}-{target}"
        output = io.BytesIO()
        with tarfile.open(fileobj=output, mode="w:gz") as archive:
            archive.add(binary, arcname=f"{root}/bin/rui", recursive=False)
            notices = b"Synthetic Upgrade fixture notices; native executable supplied by caller.\n"
            entry = tarfile.TarInfo(f"{root}/THIRD_PARTY_NOTICES.md")
            entry.mode, entry.size = 0o644, len(notices)
            archive.addfile(entry, io.BytesIO(notices))
        data = output.getvalue()
        return cls(version, root + ".tar.gz", data, hashlib.sha256(data).hexdigest())


class Releases:

    def __init__(self, payload):
        self.version = payload.version
        self.name = payload.name
        self.archive = payload.archive
        self.digest = payload.digest
        self.requests = []
        self.gates = {}
        self.status = {}
        self.errors = []
        self.latest_location = None
        self.sums_name = None
        self.signature = None
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                owner.requests.append(self.path)
                try:
                    if self.path in owner.gates:
                        owner.gates[self.path].hold()
                    status = owner.status.get(self.path, 200)
                    location = None
                    if self.path == "/releases/latest":
                        status = owner.status.get(self.path, 302)
                        location = owner.latest_location if owner.latest_location is not None else owner.origin + "/releases/redirect"
                        body = b""
                    elif self.path == "/releases/redirect":
                        status = owner.status.get(self.path, 302)
                        location = owner.origin + f"/releases/tag/v{owner.version}"
                        body = b""
                    elif self.path == f"/releases/tag/v{owner.version}":
                        body = b"fixture release page; HTML is not release metadata"
                    elif self.path == owner.sums_path:
                        body = owner.sums()
                    elif self.path == owner.signature_path:
                        body = owner.signature if owner.signature is not None else fixture_signature(owner.sums())
                    elif self.path == owner.archive_path:
                        body = owner.archive
                    else:
                        status, body = owner.status.get(self.path, 404), b"unexpected fixture endpoint"
                    self.send_response(status)
                    if location:
                        self.send_header("Location", location)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                except BaseException as error:
                    owner.errors.append(error)

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = False
        self.origin = f"http://127.0.0.1:{self.server.server_port}"
        self.archive_path = f"/releases/download/v{self.version}/{self.name}"
        self.sums_path = f"/releases/download/v{self.version}/SHA256SUMS"
        self.signature_path = self.sums_path + ".sig"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def sums(self):
        return f"{self.digest}  {self.sums_name or self.name}\n".encode()

    def gate_archive(self):
        gate = self.gates[self.archive_path] = Gate()
        return gate

    def close(self):
        for gate in self.gates.values():
            gate.release.set()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        assert not self.thread.is_alive(), "release server did not retire"
        assert not self.errors, self.errors
