#!/usr/bin/env python3
"""hello — 最小多 module 示例 App 的 sidecar（只用标准库）。"""

import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 39001


class Handler(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/healthz":
            self._json(200, {"ok": True})
        elif self.path.startswith("/greet"):
            self._json(200, {
                "message": "hello",
                "tenant": self.headers.get("X-Zweq-Tenant", ""),
                "slug": self.headers.get("X-Zweq-Slug", ""),
                "path": self.path,
            })
        else:
            self._json(404, {"error": "not found"})

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
