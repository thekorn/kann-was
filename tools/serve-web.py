"""Serves the built web editor for development: `serve-web.py PORT DIR`,
as `just run-web` and the orb's web service do.

A static file server tuned for a slow link, where round trips, not bytes
per second, set the load time:

- The page carries `Link` preloads for every module app.js imports, however
  deep, and for kann-was.wasm, so the browser fetches them all with the
  page instead of one import level per round trip.
- Connections stay open (HTTP/1.1), so requests after the page skip the
  TCP handshake.
- Scripts, styles and the Wasm core are gzipped for browsers that accept
  it: the core shrinks from about 266 KB to 118 KB, which TCP slow start
  delivers in fewer round trips.

The built files stay exactly as `zig build web` writes them.
"""

import gzip
import re
import sys
from email.utils import parsedate_to_datetime
from functools import partial
from http import HTTPStatus
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
from pathlib import Path

IMPORT = re.compile(r"""^\s*import\s[^"']*["']\./([^"']+\.js)["']""", re.M)
# Not HTML: the page fits in one round trip as it is, and the orb's portal
# rewrites it to add its review widget.
COMPRESSIBLE = (".js", ".css", ".svg", ".wasm", ".json")


def preloads(root):
    """Link header values for the Wasm core and the static imports of app.js."""
    seen, todo = [], ["app.js"]
    while todo:
        name = todo.pop()
        if name in seen or not (root / name).is_file():
            continue
        seen.append(name)
        todo += IMPORT.findall((root / name).read_text())
    # crossorigin matches the request mode of fetch() in bridge.js, so the
    # browser reuses the preload. The core goes first: it is the largest
    # file, and the browser sends the first request on the page's
    # connection, which is already open.
    wasm = ["<kann-was.wasm>; rel=preload; as=fetch; crossorigin"]
    return wasm + [f"<{n}>; rel=modulepreload" for n in seen]


class Handler(SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    # Compressed files by path, with the size and time they were made from.
    gzipped = {}

    def end_headers(self):
        if self.path.split("?")[0] in ("/", "/index.html"):
            for link in preloads(Path(self.directory)):
                self.send_header("Link", link)
        super().end_headers()

    def send_head(self):
        path = Path(self.translate_path(self.path))
        if path.is_dir():
            if not self.path.split("?")[0].endswith("/"):
                return super().send_head()  # redirects to the slash
            path = path / "index.html"
        if "gzip" not in self.headers.get("Accept-Encoding", "") or path.suffix not in COMPRESSIBLE or not path.is_file():
            return super().send_head()
        stat = path.stat()
        since = self.headers.get("If-Modified-Since")
        try:
            unchanged = since is not None and int(stat.st_mtime) <= parsedate_to_datetime(since).timestamp()
        except (TypeError, ValueError):
            unchanged = False
        if unchanged:
            self.send_response(HTTPStatus.NOT_MODIFIED)
            self.send_header("Vary", "Accept-Encoding")
            self.end_headers()
            return None
        key = (stat.st_size, stat.st_mtime_ns)
        cached = self.gzipped.get(path)
        if cached is None or cached[0] != key:
            cached = (key, gzip.compress(path.read_bytes(), compresslevel=9, mtime=0))
            self.gzipped[path] = cached
        body = cached[1]
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", self.guess_type(str(path)))
        self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Vary", "Accept-Encoding")
        self.send_header("Last-Modified", self.date_time_string(int(stat.st_mtime)))
        self.end_headers()
        return BytesIO(body)


if __name__ == "__main__":
    port, root = int(sys.argv[1]), sys.argv[2]
    ThreadingHTTPServer(("", port), partial(Handler, directory=root)).serve_forever()
