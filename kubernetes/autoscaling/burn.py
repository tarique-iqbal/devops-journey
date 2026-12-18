"""A web server that burns CPU on purpose, the thing to autoscale.

Every request to / spends WORK_MS milliseconds of CPU time computing square roots, then
answers with the pod's name. /healthz answers without work, for the probes. It is mounted
into a stock python image from the ConfigMap lab-cpu-code, so there is no image to build.
"""

import math
import os
import socket
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

WORK_MS = float(os.environ.get("WORK_MS", "20"))
POD = socket.gethostname()


def burn(ms):
    """Use about ms milliseconds of this thread's CPU time."""
    end = time.thread_time() + ms / 1000
    x = 0.0
    while time.thread_time() < end:
        for i in range(1000):
            x += math.sqrt(i)
    return x


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/healthz":
            burn(WORK_MS)
        body = f"{POD} burned {WORK_MS:g} ms of CPU\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass  # thousands of requests a minute; no access log


if __name__ == "__main__":
    print(f"{POD}: listening on :8080, {WORK_MS:g} ms of CPU per request", flush=True)
    ThreadingHTTPServer(("", 8080), Handler).serve_forever()
