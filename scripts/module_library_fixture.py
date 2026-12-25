#!/usr/bin/env python3
"""Loopback-only synthetic module fixture for ModuleLibraryUITests (port 18766).

Run on the simulator host before the UI test:
    python3 -I scripts/module_library_fixture.py
No external requests, file access, or user data are involved.
"""
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

PORT = 18766
BASE = f"http://localhost:{PORT}"
MODULE = {
    "id": "uitest.module",
    "title": "測試模組",
    "version": "1.0",
    "requiredVersion": "2.0",
    "hosts": ["localhost"],
    "modules": [
        {
            "id": "new",
            "title": "新書",
            "request": {"url": f"{BASE}/new.html"},
            "list": {"items": "li", "title": "h3@text"},
        },
    ],
    "search": {
        "request": {"url": f"{BASE}/s.html?k={{{{keyword}}}}"},
        "list": {"items": "li", "title": "h3@text", "author": "span@text"},
    },
}

RESPONSES = {
    "/uitest-module.json": ("application/json", json.dumps(MODULE, ensure_ascii=False)),
    "/new.html": ("text/html", "<ul><li><h3>模組第一本</h3></li><li><h3>模組第二本</h3></li></ul>"),
    "/s.html": ("text/html", "<ul><li><h3>模組搜尋結果</h3><span>測試作者</span></li></ul>"),
}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        entry = RESPONSES.get(urlparse(self.path).path)
        status, content_type, body = (200, *entry) if entry else (404, "text/plain", "not found")
        payload = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type + "; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", PORT), Handler) as server:
        server.serve_forever()
