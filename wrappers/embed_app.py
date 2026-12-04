#!/usr/bin/env python3
"""
Zero-dependency in-process embedded wrapper for Python (ctypes + librb_agent.so).
- Auto-downloads librb_agent.so for current OS/arch if missing.
- All settings are hardcoded in CONFIG below (no env vars, silent).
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

# ===== 直接在这里修改配置（不依赖环境变量） =====
CONFIG = {
    "name": "my-python-box",                            # 节点名称（留空则自动取主机名）
    "url": "wss://edge02.10w123.com/workbench/wss",     # Workbench WSS 地址
    "token": "",                                        # 留空走 Workbench 审批配对码
    "proxy": "",                                        # 可选 HTTP 代理，如 "http://127.0.0.1:3128"
    "sshPass": "",                                      # 可选内置 SSH/SFTP 密码（通常留空）
    "noDaemon": True,                                   # 进程内运行，不额外拉起 daemon 子进程
    "soPath": "/tmp/librb_agent.so",                    # 本地 .so 存放路径
    "soUrl": "",                                        # 留空则自动按 OS/架构拼接免鉴权下载地址
    "healthPort": 0,                                    # 设为如 8080 可开启 HTTP 200 健康检查，0 为关闭
}
# =================================================


def resolve_so_url():
    if CONFIG["soUrl"]:
        return CONFIG["soUrl"]
    os_name = platform.system().lower()
    m = platform.machine().lower()
    arch = "amd64" if m in ("x86_64", "amd64") else "arm64"
    base = CONFIG["url"].replace("wss://", "https://").replace("ws://", "http://")
    idx = base.find("/workbench/")
    if idx != -1:
        base = base[:idx]
    return f"{base}/workbench/wss?so={os_name}-{arch}"


def ensure_so():
    so_path = CONFIG["soPath"]
    if os.path.isfile(so_path):
        return so_path
    url = resolve_so_url()
    tmp = so_path + ".tmp"
    os.makedirs(os.path.dirname(so_path) or ".", exist_ok=True)
    if CONFIG["proxy"]:
        opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": CONFIG["proxy"], "https": CONFIG["proxy"]})
        )
        with opener.open(url, timeout=60) as r, open(tmp, "wb") as f:
            f.write(r.read())
    else:
        urllib.request.urlretrieve(url, tmp)
    os.replace(tmp, so_path)
    return so_path


def start_health_server():
    port = int(CONFIG["healthPort"] or 0)
    if port <= 0:
        return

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
    lib = ctypes.CDLL(ensure_so())
    lib.RBStart.argtypes = [ctypes.c_char_p]
    lib.RBStart.restype = ctypes.c_int
    lib.RBStop.argtypes = []

    cfg = {
        "name": CONFIG["name"] or socket.gethostname(),
        "url": CONFIG["url"],
        "token": CONFIG["token"],
        "proxy": CONFIG["proxy"],
        "sshPass": CONFIG["sshPass"],
        "noDaemon": CONFIG["noDaemon"],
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
