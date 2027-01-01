"""A reverse proxy between the controllers and Keycloak that writes down every request that changes something (method, path, body, status).

Test only: the record holds the generated passwords of the run and stays in the pod. Environment: UPSTREAM host:port, RECORD file.
"""
import http.client
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM, RECORD, LOCK = os.environ["UPSTREAM"], os.environ["RECORD"], threading.Lock()
HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade", "proxy-connection"}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle_any(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            body = b""
            while size := int(self.rfile.readline().split(b";")[0], 16):
                body += self.rfile.read(size)
                self.rfile.readline()
            self.rfile.readline()
        else:
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        up = http.client.HTTPConnection(UPSTREAM, timeout=60)
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP | {"content-length"}}
        up.request(self.command, self.path, body=body or None, headers=headers)
        answer = up.getresponse()
        data = answer.read()
        if self.command != "GET" and self.path.startswith("/admin/"):
            try:
                parsed = json.loads(body) if body else None
            except ValueError:
                parsed = {"unparsed": len(body)}
            with LOCK, open(RECORD, "a") as f:
                f.write(json.dumps({"t": int(time.time()), "m": self.command, "p": self.path, "s": answer.status, "b": parsed}) + "\n")
        self.send_response(answer.status)
        for k, v in answer.getheaders():
            if k.lower() not in HOP | {"content-length"}:
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = handle_any

    def log_message(self, *args):
        pass


open(RECORD, "a").close()
ThreadingHTTPServer(("", 8080), Handler).serve_forever()
