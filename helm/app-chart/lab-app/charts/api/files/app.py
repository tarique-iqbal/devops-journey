"""The lab's API: a small JSON service in front of Valkey, using only the Python standard library.

A copy of kubernetes/microservices/app.py, shipped in the api subchart: it is mounted into a stock
python image from the ConfigMap <release>-api-code, so there is no image to build. Settings come
from the environment (the ConfigMap <release>-api-config and the Secret <release>-valkey-auth).

  GET  /api/health   liveness: the process answers (never touches Valkey)
  GET  /api/ready    readiness: Valkey answers PING
  GET  /api/info     the greeting, this pod's name and a visit counter kept in Valkey
  GET  /api/notes    the 20 newest notes
  POST /api/notes    add the request body (plain text) as a note
"""

import json
import os
import socket
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VALKEY_HOST = os.environ["VALKEY_HOST"]
VALKEY_PORT = int(os.environ.get("VALKEY_PORT", "6379"))
VALKEY_PASSWORD = os.environ.get("VALKEY_PASSWORD", "")
GREETING = os.environ.get("GREETING", "hello")
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", "8080"))
POD = socket.gethostname()


def read_reply(f):
    """Read one reply in the Redis protocol (RESP2), which Valkey speaks."""
    line = f.readline().rstrip(b"\r\n")
    kind, rest = line[:1], line[1:]
    if kind == b"+":
        return rest.decode()
    if kind == b"-":
        raise RuntimeError(rest.decode())
    if kind == b":":
        return int(rest)
    if kind == b"$":
        n = int(rest)
        return None if n < 0 else f.read(n + 2)[:-2].decode()
    if kind == b"*":
        n = int(rest)
        return None if n < 0 else [read_reply(f) for _ in range(n)]
    raise RuntimeError("no reply from Valkey")


def valkey(*command):
    """Run one Valkey command on a new connection (after AUTH) and return its reply."""
    commands = [("AUTH", VALKEY_PASSWORD)] if VALKEY_PASSWORD else []
    commands.append(command)
    with socket.create_connection((VALKEY_HOST, VALKEY_PORT), timeout=2) as s:
        f = s.makefile("rb")
        reply = None
        for c in commands:
            out = b"*%d\r\n" % len(c)
            for arg in c:
                arg = str(arg).encode()
                out += b"$%d\r\n%s\r\n" % (len(arg), arg)
            s.sendall(out)
            reply = read_reply(f)
        return reply


class Handler(BaseHTTPRequestHandler):
    def send_json(self, status, body):
        data = (json.dumps(body) + "\n").encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        try:
            if self.path == "/api/health":
                self.send_json(200, {"status": "ok", "pod": POD})
            elif self.path == "/api/ready":
                self.send_json(200, {"valkey": valkey("PING"), "pod": POD})
            elif self.path == "/api/info":
                self.send_json(200, {
                    "greeting": GREETING,
                    "pod": POD,
                    "valkey": f"{VALKEY_HOST}:{VALKEY_PORT}",
                    "visits": valkey("INCR", "visits"),
                })
            elif self.path == "/api/notes":
                self.send_json(200, {"notes": valkey("LRANGE", "notes", 0, 19), "pod": POD})
            else:
                self.send_json(404, {"error": f"no such path: {self.path}"})
        except (OSError, RuntimeError) as e:
            self.send_json(503, {"error": f"valkey: {e}", "pod": POD})

    def do_POST(self):
        if self.path != "/api/notes":
            self.send_json(404, {"error": f"no such path: {self.path}"})
            return
        length = int(self.headers.get("Content-Length") or 0)
        note = self.rfile.read(min(length, 500)).decode(errors="replace").strip()
        if not note:
            self.send_json(400, {"error": "send the note as the request body"})
            return
        try:
            valkey("LPUSH", "notes", note)
            valkey("LTRIM", "notes", 0, 99)
            self.send_json(201, {"added": note, "pod": POD})
        except (OSError, RuntimeError) as e:
            self.send_json(503, {"error": f"valkey: {e}", "pod": POD})

    def log_message(self, fmt, *args):
        # One line per request on stdout, so 'kubectl logs' shows it; probes are left out.
        if not self.path.startswith(("/api/health", "/api/ready")):
            print(f"{self.address_string()} {fmt % args}", flush=True)


if __name__ == "__main__":
    print(f"{POD}: listening on :{LISTEN_PORT}, Valkey at {VALKEY_HOST}:{VALKEY_PORT}", flush=True)
    ThreadingHTTPServer(("", LISTEN_PORT), Handler).serve_forever()
