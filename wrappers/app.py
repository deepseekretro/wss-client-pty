#!/usr/bin/env python3
"""
Zero-dependency container wrapper for rb-agent (Python PaaS / Docker entrypoint).
- Auto-downloads rb-agent binary for current OS/arch if missing.
- Keeps running in foreground forever (restarts rb-agent on exit).
- All settings are hardcoded in CONFIG below (no env vars, silent).
"""
import http.server
import os
import platform
import signal
import socket
import stat
import subprocess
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
    "sshKey": "",                                       # 可选 authorized_keys 路径（通常留空）
    "binPath": "/tmp/rb-agent",                         # 本地 rb-agent 存放路径
    "binUrl": "",                                       # 留空则自动按 OS/架构拼接免鉴权下载地址
    "healthPort": 0,                                    # 设为如 8080 可开启 HTTP 200 健康检查，0 为关闭
}
# =================================================


def resolve_bin_url():
    if CONFIG["binUrl"]:
        return CONFIG["binUrl"]
    os_name = platform.system().lower()
    m = platform.machine().lower()
    arch = "amd64" if m in ("x86_64", "amd64") else "arm64"
    base = CONFIG["url"].replace("wss://", "https://").replace("ws://", "http://")
    idx = base.find("/workbench/")
    if idx != -1:
        base = base[:idx]
    return f"{base}/workbench/wss?bin={os_name}-{arch}"


def ensure_binary():
    bin_path = CONFIG["binPath"]
    if os.path.isfile(bin_path) and os.access(bin_path, os.X_OK):
        return bin_path
    url = resolve_bin_url()
    tmp = bin_path + ".tmp"
    os.makedirs(os.path.dirname(bin_path) or ".", exist_ok=True)
    if CONFIG["proxy"]:
        opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": CONFIG["proxy"], "https": CONFIG["proxy"]})
        )
        with opener.open(url, timeout=60) as r, open(tmp, "wb") as f:
            f.write(r.read())
    else:
        urllib.request.urlretrieve(url, tmp)
    st = os.stat(tmp)
    os.chmod(tmp, st.st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    os.replace(tmp, bin_path)
    return bin_path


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


def build_args():
    args = [CONFIG["binPath"], "--name", CONFIG["name"] or socket.gethostname(), "--url", CONFIG["url"]]
    if CONFIG["token"]:
        args += ["--token", CONFIG["token"]]
    if CONFIG["proxy"]:
        args += ["--proxy", CONFIG["proxy"]]
    if CONFIG["sshPass"]:
        args += ["--ssh-pass", CONFIG["sshPass"]]
    if CONFIG["sshKey"]:
        args += ["--ssh-key", CONFIG["sshKey"]]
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
            proc = subprocess.Popen(build_args(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            proc.wait()
        except Exception:
            pass
        if not stop:
            time.sleep(3)


if __name__ == "__main__":
    main()
