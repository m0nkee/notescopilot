"""Serve only loopback model bytes, with measurable ranges and simulated failures."""
import json
import re
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

archive, requests, port_file = map(Path, sys.argv[1:])
size = archive.stat().st_size
lock = threading.Lock()
interrupted = False


class ModelServer(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        global interrupted
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if (self.path not in ("/archive", "/interrupt", "/wrong-range", "/wrong-bytes", "/ignored-range") or not match
                or any(self.headers.get(key) for key in ("Cookie", "Authorization", "Content-Length"))):
            self.send_error(400)
            return
        start, end = map(int, match.groups())
        if not start <= end < size:
            self.send_error(416)
            return
        count = end - start + 1
        sent = count
        with lock:
            cut = self.path == "/interrupt" and not interrupted and count > 65536
            if cut:
                sent = min(count // 3, 4 * 1024 * 1024)
                interrupted = True
            if self.path in ("/wrong-range", "/ignored-range"):
                sent = 0
            with requests.open("a") as stream:
                stream.write(json.dumps(dict(path=self.path, start=start, end=end, sent=sent, cut=cut)) + "\n")
        self.send_response(200 if self.path == "/ignored-range" else 206)
        self.send_header("Content-Range", f"bytes {start}-{end}/{size + (self.path == '/wrong-range')}")
        self.send_header("Content-Length", str(count if cut else sent))
        self.end_headers()
        with archive.open("rb") as stream:
            stream.seek(start)
            remaining = sent
            while remaining:
                chunk = stream.read(min(remaining, 1024 * 1024))
                if self.path == "/wrong-bytes":
                    chunk = bytes([chunk[0] ^ 255]) + chunk[1:]
                self.wfile.write(chunk)
                remaining -= len(chunk)
        if cut:
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_WR)


with ThreadingHTTPServer(("127.0.0.1", 0), ModelServer) as server:
    port_file.write_text(str(server.server_port))
    server.serve_forever()
