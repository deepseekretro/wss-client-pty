#!/usr/bin/env python3
"""
In-process embedded wrapper for librb_agent.so (Python ctypes, zero extra process).
Auto-downloads librb_agent.so for current OS/arch if missing.
"""
import ctypes
import http.server
import json
import os
import platform
import signal
import socket
import threading
import time
import urllib.request

WS_URL = os.environ.get("REMOTE_BASH_URL", "wss://edge02.10w123.com/workbench/wss").strip()
PROXY = os.environ.get("REMOTE_BASH_PROXY", "").strip()
SO_PATH = os.environ.get("RB_AGENT_SO", "/tmp/librb_agent.so").strip()


def resolve_so_url():
    custom = os.environ.get("REMOTE_BASH_SO_URL", "").strip()
    if custom:
        return custom
    os_name = platform.system().lower()
    m = platform.machine().lower()
    arch = "amd64" if m in ("x86_64", "amd64") else "arm64"
    http_base = WS_URL.replace("wss://", "https://").replace("ws://", "http://")
    idx = http_base.find("/workbench/")
    if idx != -1:
        http_base = http_base[:idx]
    return f"{http_base}/workbench/wss?so={os_name}-{arch}"


def ensure_so():
    if os.path.isfile(SO_PATH):
        return SO_PATH
    url = resolve_so_url()
    print(f"[embed] downloading librb_agent.so from {url} -> {SO_PATH}", flush=True)
    tmp = SO_PATH + ".tmp"
    os.makedirs(os.path.dirname(SO_PATH) or ".", exist_ok=True)
    if PROXY:
        opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": PROXY, "https": PROXY})
        )
        with opener.open(url, timeout=60) as r, open(tmp, "wb") as f:
            f.write(r.read())
    else:
        urllib.request.urlretrieve(url, tmp)
    os.replace(tmp, SO_PATH)
    return SO_PATH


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
    so_path = ensure_so()
    lib = ctypes.CDLL(so_path)
    lib.RBStart.argtypes = [ctypes.c_char_p]
    lib.RBStart.restype = ctypes.c_int
    lib.RBStop.argtypes = []

    cfg = {
        "name": os.environ.get("REMOTE_BASH_NAME", socket.gethostname()),
        "url": WS_URL,
        "token": os.environ.get("REMOTE_BASH_TOKEN", ""),
        "proxy": PROXY,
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
