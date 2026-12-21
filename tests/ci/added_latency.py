import contextlib
import socket
import subprocess
import tempfile
from urllib.parse import urlsplit, urlunsplit

READY_TRIES = 300
STOP_WAIT_S = 30


def proxy_argv(delayproxy, listen_port, target_host, target_port, oneway_us, cpus=None):
    argv = [str(delayproxy), f"127.0.0.1:{listen_port}", f"{target_host}:{target_port}", str(oneway_us)]
    return ["taskset", "-c", cpus, *argv] if cpus else argv


def proxied_url(url, proxy_port):
    parts = urlsplit(url)
    if parts.scheme != "mysql" or parts.port is None:
        raise ValueError(f"expected a mysql:// url with a port: {url}")
    userinfo, at, hostport = parts.netloc.rpartition("@")
    host = hostport.rpartition(":")[0]
    return urlunsplit((parts.scheme, f"{userinfo}{at}{host}:{proxy_port}", parts.path, parts.query,
                       parts.fragment))


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _wait_listening(proc, port, log):
    for _ in range(READY_TRIES):
        if proc.poll() is not None:
            raise RuntimeError(f"delayproxy exited before listening: {_tail(log)}")
        try:
            socket.create_connection(("127.0.0.1", port), timeout=1).close()
            return
        except OSError:
            _pause(proc, 0.05)
    raise RuntimeError(f"delayproxy not listening on {port}: {_tail(log)}")


def _pause(proc, seconds):
    with contextlib.suppress(subprocess.TimeoutExpired):
        proc.wait(timeout=seconds)


def _tail(log):
    log.seek(0)
    return log.read().decode(errors="replace")[-2000:]


def _stop(proc):
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(STOP_WAIT_S)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


@contextlib.contextmanager
def delayed(target_host, target_port, oneway_us, *, delayproxy, cpus=None):
    if oneway_us < 0:
        raise ValueError("oneway_us must not be negative")
    port = free_port()
    with tempfile.TemporaryFile() as log:
        proc = subprocess.Popen(proxy_argv(delayproxy, port, target_host, target_port, oneway_us, cpus),
                                stdout=subprocess.DEVNULL, stderr=log)
        try:
            _wait_listening(proc, port, log)
            yield port
        finally:
            _stop(proc)
