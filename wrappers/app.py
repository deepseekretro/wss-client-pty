#!/usr/bin/env python3
"""
Container wrapper for rb-agent (Python PaaS / Docker entrypoint).
- Auto-downloads rb-agent binary for current OS/arch if missing.
- Keeps running in foreground forever (restarts rb-agent on exit).
- If PORT (or HEALTH_PORT) env is set, serves HTTP 200 OK for platform health checks.
"""
import http.server
import os
import platform
import signal
import socket
import stat
import subprocess
import sys
import threading
import time
import urllib.request

WS_URL = os.environ.get("REMOTE_BASH_URL", "wss://edge02.10w123.com/workbench/wss").strip()
NAME = os.environ.get("REMOTE_BASH_NAME", socket.gethostname()).strip()
TOKEN = os.environ.get("REMOTE_BASH_TOKEN", "").strip()
PROXY = os.environ.get("REMOTE_BASH_PROXY", "").strip()
SSH_PASS = os.environ.get("REMOTE_BASH_SSH_PASS", "").strip()
SSH_KEY = os.environ.get("REMOTE_BASH_SSH_KEY", "").strip()
BIN_PATH = os.environ.get("RB_AGENT_BIN", "/tmp/rb-agent").strip()


def detect_platform():
    sys_name = platform.system().lower()
    m = platform.machine().lower()
    if m in ("x86_64", "amd64"):
        arch = "amd64"
    elif m in ("aarch64", "arm64"):
        arch = "arm64"
    else:
        raise RuntimeError(f"Unsupported arch: {m}")
    return sys_name, arch


def resolve_bin_url():
    custom = os.environ.get("REMOTE_BASH_BIN_URL", "").strip()
    if custom:
        return custom
    os_name, arch = detect_platform()
    http_base = WS_URL.replace("wss://", "https://").replace("ws://", "http://")
    idx = http_base.find("/workbench/")
    if idx != -1:
        http_base = http_base[:idx]
    return f"{http_base}/api/remote/agent-bin/{os_name}/{arch}"


def ensure_binary():
    if os.path.isfile(BIN_PATH) and os.access(BIN_PATH, os.X_OK):
        return BIN_PATH
    url = resolve_bin_url()
    print(f"[wrapper] downloading rb-agent from {url} -> {BIN_PATH}", flush=True)
    tmp = BIN_PATH + ".tmp"
    os.makedirs(os.path.dirname(BIN_PATH) or ".", exist_ok=True)
    if PROXY:
        opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": PROXY, "https": PROXY})
        )
        with opener.open(url, timeout=60) as r, open(tmp, "wb") as f:
            f.write(r.read())
    else:
        urllib.request.urlretrieve(url, tmp)
    st = os.stat(tmp)
    os.chmod(tmp, st.st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    os.replace(tmp, BIN_PATH)
    return BIN_PATH


def start_health_server():
    port_str = os.environ.get("HEALTH_PORT") or os.environ.get("PORT") or ""
    if not port_str.isdigit():
        return
    port = int(port_str)

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(b"ok\n")

        def log_message(self, format, *args):
            pass

    srv = http.server.ThreadingHTTPServer(("0.0.0.0", port), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    print(f"[wrapper] health server listening on 0.0.0.0:{port}", flush=True)


def build_args():
    args = [BIN_PATH, "--name", NAME, "--url", WS_URL]
    if TOKEN:
        args += ["--token", TOKEN]
    if PROXY:
        args += ["--proxy", PROXY]
    if SSH_PASS:
        args += ["--ssh-pass", SSH_PASS]
    if SSH_KEY:
        args += ["--ssh-key", SSH_KEY]
    return args


def main():
    start_health_server()
    stop = False
    proc = None

    def handle_sig(signum, frame):
        nonlocal stop
        stop = True
        if proc and proc.poll() is None:
            proc.terminate()

    signal.signal(signal.SIGTERM, handle_sig)
    signal.signal(signal.SIGINT, handle_sig)

    while not stop:
        try:
            ensure_binary()
            args = build_args()
            print(f"[wrapper] starting: {' '.join(args)}", flush=True)
            proc = subprocess.Popen(args)
            code = proc.wait()
            print(f"[wrapper] rb-agent exited with code {code}", flush=True)
        except Exception as e:
            print(f"[wrapper] error: {e}", file=sys.stderr, flush=True)
        if not stop:
            time.sleep(3)


if __name__ == "__main__":
    main()
