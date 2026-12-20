import ssl
from typing import NamedTuple

BYTES = "bytes"
TIMEOUT = "timeout"
RETRY = "retry"
CLOSED = "closed"


class Read(NamedTuple):
    kind: str
    data: bytes = b""
    reason: str = ""


def read_once(sock, size=65536):
    try:
        data = sock.recv(size)
    except TimeoutError:
        return Read(TIMEOUT)
    except (ssl.SSLWantReadError, ssl.SSLWantWriteError):
        return Read(RETRY)
    except OSError as error:
        return Read(CLOSED, reason=f"{type(error).__name__}: {error}")
    if not data:
        return Read(CLOSED, reason="peer closed the connection")
    return Read(BYTES, data)
