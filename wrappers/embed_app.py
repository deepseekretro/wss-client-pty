#!/usr/bin/env python3
"""
In-process embedded wrapper for librb_agent.so (Python ctypes, zero extra process).
"""
import ctypes
import http.server
import json
import os
import signal
import socket
import threading
import time

SO_PATH = os.environ.get("RB_AGENT_SO", "./librb_agent.so")


def start_health_server():
    port_str = os.environ.get("HEALTH_PORT") or os.environ.get("PORT") or ""
    if not port_str.isdigit():
        return
    port = int(port_str)

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok\n")

        def log_message(self, format, *args):
            pass

    srv = http.server.ThreadingHTTPServer(("0.0.0.0", port), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()


def main():
    start_health_server()
    lib = ctypes.CDLL(SO_PATH)
    lib.RBStart.argtypes = [ctypes.c_char_p]
    lib.RBStart.restype = ctypes.c_int
    lib.RBStop.argtypes = []

    cfg = {
        "name": os.environ.get("REMOTE_BASH_NAME", socket.gethostname()),
        "url": os.environ.get("REMOTE_BASH_URL", "wss://edge02.10w123.com/workbench/wss"),
        "token": os.environ.get("REMOTE_BASH_TOKEN", ""),
        "proxy": os.environ.get("REMOTE_BASH_PROXY", ""),
        "sshPass": os.environ.get("REMOTE_BASH_SSH_PASS", ""),
        "noDaemon": True,
    }
    lib.RBStart(json.dumps(cfg).encode("utf-8"))

    stop = False

    def handle_sig(signum, frame):
        nonlocal stop
        stop = True
        lib.RBStop()

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    while not stop:
        time.sleep(1)


if __name__ == "__main__":
    main()
