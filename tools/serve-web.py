"""Serves the built web editor for development: `serve-web.py PORT DIR`,
as `just run-web` and the orb's web service do.

A static file server, plus one header on the page itself: `Link` preloads
for every module app.js imports, however deep, and for kann-was.wasm. The
browser then fetches them all with the page instead of one import level per
round trip, which on a slow link is most of the load time. The built files
stay exactly as `zig build web` writes them.
"""

import re
import sys
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

IMPORT = re.compile(r"""^\s*import\s[^"']*["']\./([^"']+\.js)["']""", re.M)


def preloads(root):
    """Link header values for the static imports of app.js and the Wasm core."""
    seen, todo = [], ["app.js"]
    while todo:
        name = todo.pop()
        if name in seen or not (root / name).is_file():
            continue
        seen.append(name)
        todo += IMPORT.findall((root / name).read_text())
    links = [f"<{n}>; rel=modulepreload" for n in seen]
    # crossorigin matches the request mode of fetch() in bridge.js, so the
    # browser reuses the preload.
    return links + ["<kann-was.wasm>; rel=preload; as=fetch; crossorigin"]


class Handler(SimpleHTTPRequestHandler):
    def end_headers(self):
        if self.path.split("?")[0] in ("/", "/index.html"):
            for link in preloads(Path(self.directory)):
                self.send_header("Link", link)
        super().end_headers()


if __name__ == "__main__":
    port, root = int(sys.argv[1]), sys.argv[2]
    ThreadingHTTPServer(("", port), partial(Handler, directory=root)).serve_forever()
