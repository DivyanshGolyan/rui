from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import time, mimetypes, re


class H(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path = self.path.split("?")[0].lstrip("/") or "index.html"
        f = Path(path)
        if ".." in f.parts or f.is_absolute() or not f.is_file():
            return self.send_error(404)
        size = f.stat().st_size
        r = re.fullmatch("bytes=(\\d+)-(\\d*)", self.headers.get("Range", ""))
        a, b = (int(r[1]), min(size - 1, int(r[2] or size - 1))) if r else (0, size - 1)
        self.send_response(206 if r else 200)
        self.send_header(
            "Content-Type",
            {"mjs": "text/javascript", "wasm": "application/wasm"}.get(
                f.suffix[1:],
                mimetypes.guess_type(path)[0] or "application/octet-stream",
            ),
        )
        self.send_header(
            "Cache-Control",
            "no-store" if path.endswith("html") else "public, max-age=3600",
        )
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(b - a + 1))
        if r:
            self.send_header("Content-Range", f"bytes {a}-{b}/{size}")
        self.end_headers()
        with f.open("rb") as fd:
            fd.seek(a)
            self.wfile.write(fd.read(b - a + 1))
        print(f"{time.time()} {path} {b - a + 1}")


ThreadingHTTPServer(("127.0.0.1", 18496), H).serve_forever()
