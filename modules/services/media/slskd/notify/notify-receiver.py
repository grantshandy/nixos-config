"""Receive upload webhooks forwarded from the slskd microVM."""

import os
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

# Linux limits each environment entry to 128 KiB; leave room for the key.
MAX_BODY = 64 * 1024


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/":
            self.send_error(404)
            return

        length = self.headers.get("Content-Length")
        if self.headers.get("Transfer-Encoding") or length is None:
            self.send_error(
                400, "Content-Length required; chunked bodies unsupported"
            )
            return
        try:
            size = int(length)
        except ValueError:
            self.send_error(400, "Invalid Content-Length")
            return
        if size < 0 or size > MAX_BODY:
            self.send_error(413, "Upload event too large")
            return

        body = self.rfile.read(size)
        if len(body) != size:
            self.send_error(400, "Incomplete body")
            return
        try:
            result = subprocess.run(
                [sys.argv[1]],
                env={**os.environ, "SLSKD_SCRIPT_DATA": body.decode("utf-8")},
                timeout=30,
                check=False,
            )
        except (UnicodeDecodeError, ValueError):
            self.send_error(400, "Invalid upload event")
            return
        except subprocess.TimeoutExpired:
            self.send_error(504, "Upload hook timed out")
            return
        if result.returncode:
            self.send_error(500, "Upload hook failed")
            return
        self.send_response(204)
        self.end_headers()


class Receiver(HTTPServer):
    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(10)
        return connection, address


Receiver(("127.0.0.1", 5032), Handler).serve_forever()
