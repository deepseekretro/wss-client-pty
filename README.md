# wss-client-pty

将任意 Linux / macOS / Windows 机器或无 root Docker 容器接入 Workbench 的远程终端、SSH、SFTP 与 TCP 隧道网关。

> **v2.0 现已推出 Go 语言重写版（`go-agent` / `rb-agent`）**，单二进制零依赖，与旧版 Python 客户端 100% 共存于同一个 Workbench 面板。旧版 Python 文档保留在本页尾部。

---

## 新版 Go 客户端（v2.0 推荐）

### 核心特性
- **单二进制、零依赖、跨平台**：支持 Linux (`amd64`/`arm64`)、macOS (`arm64`/`amd64`)、Windows (`amd64`)，容器内 **0 个监听端口**（纯出站 WSS 连接）。
- **持久 PTY 会话（`--daemon` + Unix Socket）**：默认由独立常驻 daemon 持有 PTY，网络断连、`rb-agent` 进程重启或远程热升级均不中断运行中的任务，重连后自动回放屏幕历史。
- **内置 SSH + SFTP Server**：无需在远端安装 `openssh-server` 或 `frpc`，无需 root 权限；支持标准 `ssh`、`sftp`、`scp` 以及 Workbench 文件浏览器自动直连。
- **原始二进制多路复用（`bin-mux`）**：同一条 WebSocket 上并发复用 1 条持久 PTY 流 + N 条 SSH/SFTP/TCP 逻辑流，零 base64 膨胀。
- **端口转发 & 任意 TCP 反向映射**：支持 `ssh -L` / `ssh -D`（SOCKS5）以及通过 Workbench API 动态将远端服务端口映射回服务端。
- **容器感知系统指标**：自动识别 `docker` / `lxc` / `vps` 环境，优先读取 cgroup v2/v1 CPU 与内存配额，随心跳实时上报至 Workbench 面板。
- **远程热升级**：支持从 Workbench 右键菜单或 API 下发二进制地址原地替换重启。
- **多进程 & 内嵌 `.so` 双模式**：既可独立运行，也可编译为 `c-shared` 动态库（`librb_agent.so`）由 Python `ctypes` / Bun `bun:ffi` 进程内直接加载。

### 一键安装（Linux / macOS）

```bash
# 基本安装（首次连接走 Workbench 审批配对码，无需传 --token）
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/install-go.sh | bash -s -- \
  --name my-box

# 经本机/内网 HTTP 代理安装并连出（同时自动注入 PTY shell 的 http_proxy/https_proxy 环境）
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/install-go.sh | bash -s -- \
  --name my-box --proxy http://127.0.0.1:3128
```

#### 常用参数（`rb-agent` 与 `install-go.sh` 通用）

| 参数 | 环境变量 | 默认值 | 说明 |
|---|---|---|---|
| `--name` | `REMOTE_BASH_NAME` | `hostname` | 客户端显示名与持久化会话名 |
| `--url` | `REMOTE_BASH_URL` | `wss://edge02.10w123.com/workbench/wss` | Workbench WebSocket 地址 |
| `--proxy` | `REMOTE_BASH_PROXY` / `http_proxy` | 空 | HTTP 代理（CONNECT 隧道），并自动注入持久 PTY 环境 |
| `--token` | `REMOTE_BASH_TOKEN` | 空 | 可选鉴权 Token（不传则走 Workbench 审批配对码） |
| `--ssh-pass` | `REMOTE_BASH_SSH_PASS` | 空 | 可选：为内置 SSH/SFTP 强制要求密码 |
| `--ssh-key` | `REMOTE_BASH_SSH_KEY` | 空 | 可选：为内置 SSH/SFTP 指定 `authorized_keys` 公钥文件 |
| `--no-ssh` | — | `false` | 禁用内置 SSH/SFTP Server |
| `--no-daemon` | — | `false` | 禁用常驻 daemon，改为单进程模式 |
| `--docker` / `--foreground` | `REMOTE_BASH_DEPLOY` | 自动 | `install-go.sh` 专用：强制容器后台看护或前台运行 |

> 无需手工传 `--token`：首次连接会自动触发 Workbench 审批配对码，在面板点「允许」即可上线（已有 token 时才可选传 `--token`）。脚本会自动识别 OS/架构从 `/workbench/wss?bin=<os>-<arch>` 下载单二进制；有 systemd 时自动配置 `KillMode=process`（重启服务不杀 PTY daemon），无 systemd 容器环境自动后台看护。

### 容器 / PaaS 包装启动（Python / Node / Bun）

在要求标准入口文件且主进程不能退出的容器平台，可直接使用 [`wrappers/`](./wrappers/) 目录下的零依赖脚本（设置 `PORT` / `HEALTH_PORT` 时自动开启 HTTP 200 健康检查）：

| 模式 | 文件 | 适用场景 |
|---|---|---|
| **多进程模式** | `wrappers/app.py` / `wrappers/index.js` | 自动下载 `rb-agent` 并前台看护重启，支持独立 `--daemon` 持久 PTY |
| **内嵌 `.so` 模式** | `wrappers/embed_app.py` / `wrappers/embed_node.js` / `wrappers/embed_bun.js` | 通过 Python `ctypes` / Node `koffi` / Bun `bun:ffi` 进程内加载 `librb_agent.so`，零额外子进程 |

> 快速拉取示例：`curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/wrappers/app.py -o app.py`（或 `index.js` / `embed_app.py` / `embed_bun.js`）。

<details>
<summary><b>展开查看：Python 容器入口 <code>wrappers/app.py</code>（零依赖，直接 <code>python3 app.py</code>）</b></summary>

```python
#!/usr/bin/env python3
import http.server, os, platform, signal, socket, stat, subprocess, sys, threading, time, urllib.request

WS_URL = os.environ.get("REMOTE_BASH_URL", "wss://edge02.10w123.com/workbench/wss").strip()
NAME = os.environ.get("REMOTE_BASH_NAME", socket.gethostname()).strip()
TOKEN = os.environ.get("REMOTE_BASH_TOKEN", "").strip()
PROXY = os.environ.get("REMOTE_BASH_PROXY", "").strip()
SSH_PASS = os.environ.get("REMOTE_BASH_SSH_PASS", "").strip()
SSH_KEY = os.environ.get("REMOTE_BASH_SSH_KEY", "").strip()
BIN_PATH = os.environ.get("RB_AGENT_BIN", "/tmp/rb-agent").strip()

def resolve_bin_url():
    custom = os.environ.get("REMOTE_BASH_BIN_URL", "").strip()
    if custom:
        return custom
    os_name = platform.system().lower()
    m = platform.machine().lower()
    arch = "amd64" if m in ("x86_64", "amd64") else "arm64"
    http_base = WS_URL.replace("wss://", "https://").replace("ws://", "http://")
    idx = http_base.find("/workbench/")
    if idx != -1:
        http_base = http_base[:idx]
    return f"{http_base}/workbench/wss?bin={os_name}-{arch}"

def ensure_binary():
    if os.path.isfile(BIN_PATH) and os.access(BIN_PATH, os.X_OK):
        return BIN_PATH
    url = resolve_bin_url()
    tmp = BIN_PATH + ".tmp"
    os.makedirs(os.path.dirname(BIN_PATH) or ".", exist_ok=True)
    if PROXY:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": PROXY, "https": PROXY}))
        with opener.open(url, timeout=60) as r, open(tmp, "wb") as f:
            f.write(r.read())
    else:
        urllib.request.urlretrieve(url, tmp)
    os.chmod(tmp, os.stat(tmp).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    os.replace(tmp, BIN_PATH)
    return BIN_PATH

def start_health_server():
    port_str = os.environ.get("HEALTH_PORT") or os.environ.get("PORT") or ""
    if not port_str.isdigit():
        return
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200); self.end_headers(); self.wfile.write(b"ok\n")
        def log_message(self, *a): pass
    threading.Thread(target=http.server.ThreadingHTTPServer(("0.0.0.0", int(port_str)), H).serve_forever, daemon=True).start()

def main():
    start_health_server()
    stop, proc = False, None
    def on_sig(*_):
        nonlocal stop
        stop = True
        if proc and proc.poll() is None: proc.terminate()
    signal.signal(signal.SIGTERM, on_sig); signal.signal(signal.SIGINT, on_sig)
    while not stop:
        try:
            ensure_binary()
            args = [BIN_PATH, "--name", NAME, "--url", WS_URL]
            if TOKEN: args += ["--token", TOKEN]
            if PROXY: args += ["--proxy", PROXY]
            if SSH_PASS: args += ["--ssh-pass", SSH_PASS]
            if SSH_KEY: args += ["--ssh-key", SSH_KEY]
            proc = subprocess.Popen(args)
            proc.wait()
        except Exception as e:
            print(f"[wrapper] error: {e}", file=sys.stderr, flush=True)
        if not stop: time.sleep(3)

if __name__ == "__main__":
    main()
```

</details>

<details>
<summary><b>展开查看：Node.js / Bun 容器入口 <code>wrappers/index.js</code>（零依赖，直接 <code>node index.js</code> 或 <code>bun index.js</code>）</b></summary>

```javascript
#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const http = require('node:http');
const https = require('node:https');
const { spawn } = require('node:child_process');

const WS_URL = (process.env.REMOTE_BASH_URL || 'wss://edge02.10w123.com/workbench/wss').trim();
const NAME = (process.env.REMOTE_BASH_NAME || os.hostname()).trim();
const TOKEN = (process.env.REMOTE_BASH_TOKEN || '').trim();
const PROXY = (process.env.REMOTE_BASH_PROXY || '').trim();
const SSH_PASS = (process.env.REMOTE_BASH_SSH_PASS || '').trim();
const SSH_KEY = (process.env.REMOTE_BASH_SSH_KEY || '').trim();
const BIN_PATH = (process.env.RB_AGENT_BIN || '/tmp/rb-agent').trim();

function resolveBinUrl() {
  if (process.env.REMOTE_BASH_BIN_URL) return process.env.REMOTE_BASH_BIN_URL.trim();
  const osName = process.platform === 'win32' ? 'windows' : process.platform;
  const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
  const base = WS_URL.replace(/^wss:\/\//, 'https://').replace(/^ws:\/\//, 'http://').replace(/\/workbench\/.*$/, '');
  return `${base}/workbench/wss?bin=${osName}-${arch}`;
}

function downloadFile(urlStr, dest) {
  return new Promise((resolve, reject) => {
    (urlStr.startsWith('https://') ? https : http).get(urlStr, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume(); return downloadFile(res.headers.location, dest).then(resolve, reject);
      }
      if (res.statusCode !== 200) { res.resume(); return reject(new Error(`HTTP ${res.statusCode}`)); }
      const tmp = `${dest}.tmp`;
      const out = fs.createWriteStream(tmp);
      res.pipe(out);
      out.on('finish', () => out.close(() => { fs.chmodSync(tmp, 0o755); fs.renameSync(tmp, dest); resolve(dest); }));
      out.on('error', reject);
    }).on('error', reject);
  });
}

async function ensureBinary() {
  if (fs.existsSync(BIN_PATH)) { try { fs.accessSync(BIN_PATH, fs.constants.X_OK); return BIN_PATH; } catch {} }
  fs.mkdirSync(path.dirname(BIN_PATH) || '.', { recursive: true });
  return downloadFile(resolveBinUrl(), BIN_PATH);
}

const port = Number(process.env.HEALTH_PORT || process.env.PORT || 0);
if (port) http.createServer((req, res) => { res.writeHead(200); res.end('ok\n'); }).listen(port, '0.0.0.0');

let stopping = false, child = null;
for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => { stopping = true; if (child) child.kill('SIGTERM'); process.exit(0); });

(async () => {
  while (!stopping) {
    try {
      await ensureBinary();
      const args = ['--name', NAME, '--url', WS_URL];
      if (TOKEN) args.push('--token', TOKEN);
      if (PROXY) args.push('--proxy', PROXY);
      if (SSH_PASS) args.push('--ssh-pass', SSH_PASS);
      if (SSH_KEY) args.push('--ssh-key', SSH_KEY);
      await new Promise((r) => { child = spawn(BIN_PATH, args, { stdio: 'inherit' }); child.on('exit', r); child.on('error', r); });
    } catch (e) { console.error('[wrapper]', e.message || e); }
    if (!stopping) await new Promise((r) => setTimeout(r, 3000));
  }
})();
```

</details>

<details>
<summary><b>展开查看：内嵌 <code>.so</code> 模式（Python <code>wrappers/embed_app.py</code> 与 Bun <code>wrappers/embed_bun.js</code>，自动下载 <code>.so</code>、零额外子进程）</b></summary>

```python
# wrappers/embed_app.py (Python ctypes，自动按架构下载 librb_agent.so)
import ctypes, json, os, platform, signal, socket, time, urllib.request

WS_URL = os.environ.get("REMOTE_BASH_URL", "wss://edge02.10w123.com/workbench/wss").strip()
PROXY = os.environ.get("REMOTE_BASH_PROXY", "").strip()
SO_PATH = os.environ.get("RB_AGENT_SO", "/tmp/librb_agent.so").strip()

if not os.path.isfile(SO_PATH):
    os_name = platform.system().lower()
    arch = "amd64" if platform.machine().lower() in ("x86_64", "amd64") else "arm64"
    base = WS_URL.replace("wss://", "https://").replace("ws://", "http://").split("/workbench/")[0]
    url = os.environ.get("REMOTE_BASH_SO_URL", f"{base}/workbench/wss?so={os_name}-{arch}")
    urllib.request.urlretrieve(url, SO_PATH + ".tmp")
    os.replace(SO_PATH + ".tmp", SO_PATH)

lib = ctypes.CDLL(SO_PATH)
lib.RBStart.argtypes = [ctypes.c_char_p]
lib.RBStart(json.dumps({
    "name": os.environ.get("REMOTE_BASH_NAME", socket.gethostname()),
    "url": WS_URL,
    "token": os.environ.get("REMOTE_BASH_TOKEN", ""),
    "proxy": PROXY,
    "noDaemon": True,
}).encode("utf-8"))
signal.signal(signal.SIGTERM, lambda *_: (lib.RBStop(), exit(0)))
while True: time.sleep(1)
```

```javascript
// wrappers/embed_bun.js (Bun FFI，自动按架构下载 librb_agent.so)
import { dlopen, FFIType } from 'bun:ffi';
import fs from 'node:fs';
import os from 'node:os';

const WS_URL = (process.env.REMOTE_BASH_URL || 'wss://edge02.10w123.com/workbench/wss').trim();
const SO_PATH = (process.env.RB_AGENT_SO || '/tmp/librb_agent.so').trim();

if (!fs.existsSync(SO_PATH)) {
  const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
  const base = WS_URL.replace(/^wss:\/\//, 'https://').replace(/^ws:\/\//, 'http://').replace(/\/workbench\/.*$/, '');
  const url = process.env.REMOTE_BASH_SO_URL || `${base}/workbench/wss?so=${process.platform}-${arch}`;
  const resp = await fetch(url);
  fs.writeFileSync(SO_PATH + '.tmp', new Uint8Array(await resp.arrayBuffer()));
  fs.renameSync(SO_PATH + '.tmp', SO_PATH);
}

const lib = dlopen(SO_PATH, {
  RBStart: { args: [FFIType.cstring], returns: FFIType.i32 },
  RBStop: { args: [], returns: FFIType.void },
});
const cfg = JSON.stringify({
  name: process.env.REMOTE_BASH_NAME || os.hostname(),
  url: WS_URL,
  token: process.env.REMOTE_BASH_TOKEN || '',
  proxy: process.env.REMOTE_BASH_PROXY || '',
  noDaemon: true,
});
lib.symbols.RBStart(Buffer.from(cfg + '\0'));
process.on('SIGTERM', () => { lib.symbols.RBStop(); process.exit(0); });
setInterval(() => {}, 60_000);
```

```javascript
// wrappers/embed_node.js (Node.js + koffi，参数直接写死在顶部 CONFIG，npm i koffi)
const fs = require('node:fs'), path = require('node:path'), http = require('node:http'), https = require('node:https');
const koffi = require('koffi');

const CONFIG = {
  name: 'my-node-box',
  url: 'wss://edge02.10w123.com/workbench/wss',
  token: '',
  proxy: '',
  noDaemon: true,
  soPath: '/tmp/librb_agent.so',
  healthPort: 0,
};

function download(u, dest) {
  return new Promise((resolve, reject) => {
    (u.startsWith('https://') ? https : http).get(u, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume(); return download(res.headers.location, dest).then(resolve, reject);
      }
      if (res.statusCode !== 200) { res.resume(); return reject(new Error('HTTP ' + res.statusCode)); }
      fs.mkdirSync(path.dirname(dest) || '.', { recursive: true });
      const out = fs.createWriteStream(dest + '.tmp');
      res.pipe(out);
      out.on('finish', () => out.close(() => { fs.renameSync(dest + '.tmp', dest); resolve(); }));
      out.on('error', reject);
    }).on('error', reject);
  });
}

(async () => {
  if (CONFIG.healthPort > 0) http.createServer((q, s) => { s.writeHead(200); s.end('ok\n'); }).listen(CONFIG.healthPort, '0.0.0.0');
  if (!fs.existsSync(CONFIG.soPath)) {
    const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
    const base = CONFIG.url.replace(/^wss:\/\//, 'https://').replace(/^ws:\/\//, 'http://').replace(/\/workbench\/.*$/, '');
    await download(`${base}/workbench/wss?so=${process.platform}-${arch}`, CONFIG.soPath);
  }
  const lib = koffi.load(CONFIG.soPath);
  const RBStart = lib.func('int RBStart(const char *cfgJSON)');
  const RBStop = lib.func('void RBStop()');
  RBStart(JSON.stringify(CONFIG));
  process.on('SIGTERM', () => { RBStop(); process.exit(0); });
  setInterval(() => {}, 60_000);
})();
```

</details>

### 使用内置 SSH / SFTP / 端口转发

> **远端 Agent 机器上不需要执行任何命令、不需要装 `sshd`/`frpc`、也不监听任何端口**——只要 `rb-agent` 在线，所有连接都从 **Workbench 服务端本机** 或 **你自己的外部电脑** 发起。
>
> 客户端上线后，Workbench 左侧 Remote Bash 卡片会自动显示环境标签（`docker`/`vps`）、`SSH:<sshPort>` 徽章和实时资源指标，**右键卡片**即可一键复制命令或管理映射。

#### 1. 在 Workbench 服务端本机执行（最常用，直接连 `127.0.0.1:<sshPort>`）

```bash
# 直接 SSH 登录到远端 Agent（Workbench 文件浏览器也会自动发现此端口，无需 frpc）
ssh -p <sshPort> root@127.0.0.1

# 直接 SFTP 上传 / 下载远端 Agent 文件
sftp -P <sshPort> root@127.0.0.1

# 在 Workbench 本机开 1080 SOCKS5 代理（出口走远端 Agent 网络）
ssh -N -D 1080 -p <sshPort> root@127.0.0.1

# 把远端 Agent 的 8080 服务映射到 Workbench 本机 8080
ssh -N -L 8080:127.0.0.1:8080 -p <sshPort> root@127.0.0.1
```

#### 2. 在任意外部电脑（如本地笔记本）执行（经公网 WSS 代理）

```bash
# 需本机安装 websocat，直接穿透公网 WSS 连到远端 Agent
ssh -o ProxyCommand="websocat -b wss://edge02.10w123.com/workbench/ssh-ws/<clientId>?token=<VIEWER_TOKEN>" root@dummy
```

#### 3. 通过 Workbench HTTP API 动态添加任意 TCP 反向映射（在 Workbench 服务端或浏览器右键菜单操作）

```bash
# 把远端 Agent 的 127.0.0.1:8080 映射到 Workbench 本机端口（localPort 可省略自动分配）
curl -X POST http://127.0.0.1:8060/api/remote/clients/<clientId>/forwards \
  -H 'Content-Type: application/json' \
  -d '{"target":"127.0.0.1:8080","localPort":25001}'
```

### 从源码构建

```bash
cd go-agent
./build.sh ./dist               # 交叉编译 Linux / macOS / Windows 单二进制
./build-so.sh ./librb_agent.so  # 编译 c-shared 动态库（供 Python/Bun 内嵌加载）
```

---

## 旧版 Python 客户端（v1.x 归档）

把**任意一台机器(Windows / macOS / Linux)的 tty 终端**挂到 message-hub workbench 的远程终端面板，浏览器里就能列出并控制它——类似远程 shell / 反向终端。

```
┌──────────────┐   wss(15s心跳)   ┌──────────────────┐   unix socket   ┌────────────┐
│  浏览器前端    │ ───────────────▶ │  server (node)    │ ───────────────▶ │ 本机 daemon │──▶ shell(tty)
│  remote bash  │ ◀─────────────── │  /workbench/wss   │ ◀─────────────── │  常驻持有   │
└──────────────┘                  └──────────────────┘                  └────────────┘
      客户端脚本 = 连 wss 的前端 + 连本地 daemon 的桥（本仓库）
```

- **daemon 架构**：常驻 daemon 进程持有 shell(tty)。客户端(agent)只是桥——**agent 退出 / 崩溃 / 重启，shell 会话仍在继续**，下次启动自动接回同一个会话，正在跑的命令不会中断。
- **15 秒心跳**默认，保持长连接不被代理 / NAT 掐断（`--heartbeat` 可调）。
- **HTTP 代理**支持（`--proxy http://127.0.0.1:3128`，走 CONNECT 隧道），且会注入持久 shell 环境：daemon 拉起的 shell 及其子进程（git/curl/pip/npm）自动走该代理，`NO_PROXY=localhost,127.0.0.1,::1` 避免本机流量被劫持。（daemon 代码升级请重跑安装脚本，`systemctl restart` 只重启 client，daemon 里的旧代码不会换）
- **断线重连**：指数退避 + 抖动（2s → 30s，`RECONNECT_MAX`），连上后自动重置；断线期间 tty 输出暂存在内存（上限 1MB）后补发。
- **daemon 崩了会自愈**：agent 发现本地 daemon 消失会自动重新拉起（无需人工介入，`systemctl restart` 都不用）。
- **大输出不丢数据**：daemon 给每个 client 维护独立发送队列 + select 写就绪 + 反压（积压时暂停读 pty，由 pty 让 shell 自然阻塞），实测 `seq 1 300000`（≈2.3MB）**零丢块**、吞吐约 1–2MB/s。
- **可选 token 鉴权**（服务端 `REMOTE_BASH_TOKEN`，客户端 `--token`；浏览器侧用 `REMOTE_BASH_VIEWER_TOKEN`）。
- **同名去重**：同一台机器同名重连会替换旧连接（并让旧进程退出），不会再出现"幽灵卡片"。
- 零依赖：标准库 `socket + ssl` 手写 WebSocket 帧，任何机器有 python3 就能跑；装了 `websocket-client` 则走库。

## 快速开始（远端机器）

**正式安装/升级一律走下面的安装脚本**（`install.sh`，Linux；Windows 见下一节的 ps1/msys2 脚本）:
- 脚本在 `/usr/local/bin/`、开机自启、重跑即原地升级（沿用旧配置、重启 daemon）
- 直接下载 `remote-bash-agent.py` 手动跑只适合**临时试用**：没有自启，而且升级只换 client 的话
  daemon 仍是旧代码（`_write_master` 这类关键修复在 daemon 里），面板显示的版本号只反映 client

```bash
# 方式一：下载脚本直接跑（临时试用，不自启）
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/remote-bash-agent.py -o remote-bash-agent.py
python3 remote-bash-agent.py --name win10 --url wss://edge02.10w123.com/workbench/wss

# 方式二：经本机 HTTP 代理连出
python3 remote-bash-agent.py --name mac-air --proxy http://127.0.0.1:3128
```

然后浏览器打开 workbench → 顶部 **remote bash** → 左侧出现这台机器 → 点击即可控制其 tty。


## Windows 一键链路（PowerShell -> MSYS2 -> python3 -> remote-bash）

真 Windows 机器上，管理员 PowerShell 里一行装好 MSYS2，再在 MSYS2 里装 python3 提供 remote-bash（tty 就是 MSYS2 bash）：

```powershell
irm https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/windows-msys2-remote-bash.ps1 | iex
# 带参数：(irm https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/windows-msys2-remote-bash.ps1) -Name win-pc -Token <设备token>
```

脚本会：静默装官方 MSYS2 到 `C:\msys64`（已装跳过）→ MSYS2 bash 里 `pacman -S python3`（含 pty）→ 下载本仓库的 `remote-bash-agent.py` → 注册计划任务 `RemoteBashAgent`（登录自启）并立即启动。不给 `-Token` 时首次运行会打印配对链接，需在面板批准。agent 数据在 MSYS2 家目录 `~/.remote-bash/`。

**可重复执行（= 原地升级）**：没显式给的参数会沿用上次写入的 `remote-bash-run.sh` 里的旧值（名称/地址/token/代理），agent 每次运行都重新下载，启动前会停旧 client 并重启 daemon（`-KeepDaemon` 可保留 tty 会话，但 daemon 代码不升级）。Windows 不用 Linux 的 `install.sh`，入口就是这个 ps1 / 下面的 msys2 脚本，升级方式相同：重跑一遍即可（从 remote-bash 自己的终端重装时请先 detached 运行，当前 tty 会被重启）。

如需 frp SSH 隧道，另见 `frpc-msys2-setup.sh`（MSYS2 openssh 版）。

已装好 MSYS2 的话，不用 PowerShell 那条，直接在 **MSYS2 bash** 里跑这一份（只装 python3 + remote-bash）：

```bash
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/msys2-remote-bash-setup.sh | bash -s -- --name win-pc
```

## 一键安装（systemd 机器 / docker 容器都能用）

脚本会自己判断环境：**有运行中的 systemd 就装 systemd 服务，没有（容器/精简镜像）就自动切到容器模式**，
也可以用 `--docker` / `--foreground` 显式指定。

```bash
# 普通主机：装成 systemd 服务，开机自启，崩溃/被杀 5 秒后自动拉起（client 重启会接回原 shell 会话）
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/install.sh | bash -s -- \
  --name win10 --url wss://edge02.10w123.com/workbench/wss --proxy http://127.0.0.1:3128

# docker / 容器里常驻（无 systemd）：后台看护进程 + remote-bash-agent-ctl 管理
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/install.sh | bash -s -- --name web01 --docker

# 容器主进程（前台跑，日志直接进 docker logs，重启交给容器的 restart 策略）
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/install.sh | bash -s -- --name web01 --foreground

# 也可以全用环境变量
REMOTE_BASH_NAME=win10 REMOTE_BASH_PROXY=http://127.0.0.1:3128 \
  curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/install.sh | bash
```

### 有 systemd 的机器

```bash
systemctl status  remote-bash-agent     # 状态
journalctl -u remote-bash-agent -f      # 日志
systemctl restart remote-bash-agent     # 重启（只重启客户端，daemon/tty 里的任务不受影响）
# 升级 agent 代码：重跑 install.sh（停旧进程 + 重启 daemon + 沿用旧配置），不要只重启 client
```

### docker / 容器（没有 systemd）

`--docker` 会装一个看护脚本（客户端退出 5 秒后重启）和管理命令，不会去碰 systemd：

```bash
remote-bash-agent-ctl status    # 运行状态 + 最近日志
remote-bash-agent-ctl logs      # tail -f /var/log/remote-bash-agent.log
remote-bash-agent-ctl restart   # 只重启客户端，daemon/tty 不受影响
remote-bash-agent-ctl stop      # 停客户端（daemon 保留，start 后接回同一会话）
```

`--foreground` 则直接在前台 `exec` 客户端，适合写进 Dockerfile 的 `CMD`：

```dockerfile
FROM python:3-slim
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates \
 && curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/install.sh \
    | bash -s -- --name web01 --foreground
```

或者更省事，直接用一次性的容器跑安装 + 前台运行：

```bash
docker run -d --name rb-agent --restart=unless-stopped \
  -e REMOTE_BASH_TOKEN=你的token \
  -v rb-agent-state:/root/.remote-bash \
  python:3-slim \
  bash -c "apt-get update && apt-get install -y curl ca-certificates && \
           curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/install.sh | \
           bash -s -- --name web01 --foreground"
```

容器里要注意两点：

- `/etc/remote-bash-agent.env` 和 `~/.remote-bash/<名称>.token` 都在容器可写层里，**容器重建就丢**。
  想保留登录态就挂卷（`-v rb-agent-state:/root/.remote-bash`），或者直接用 `-e REMOTE_BASH_TOKEN=xxx` 传 token。
- 没有 token 时首次运行会打印设备注册链接。`--docker` 模式会在前台先打印链接再转后台；
  `--foreground` 模式下链接打在容器日志里，`docker logs -f rb-agent | grep rb_pair` 看。

## 附赠：一键装 Xray（VLESS + XHTTP + REALITY）

不用域名、不用证书，装完直接打印 `vless://` 连接地址：

```bash
curl -fsSL https://cdn.jsdelivr.net/gh/deepseekretro/wss-client-pty@main/install-xray-xhttp.sh | bash -s -- --port 8443
```

> 注意别写成 `bash -c "$(curl ...)" --port 8443`：bash 会把第一个参数当成 `$0` 吃掉，
> 脚本收到的是孤零零的 `8443`，会直接打印用法退出。（新版脚本已兼容这种写法，但推荐上面这种。）

- 自动生成 UUID / x25519 密钥 / shortId，配置写在 `/usr/local/etc/xray/config.json`
- 有 systemd 就装成服务 `xray`；容器里（无 systemd）用 `xray-xhttp-ctl start|status|logs|restart|stop`
- 最后打印连接地址和二维码（有 `qrencode` 时）
- 容器里记得把端口发布出去：`docker run -p 8443:8443 ...`

## 完整参数

| 参数 | 环境变量 | 默认 | 说明 |
|---|---|---|---|
| `--name` | `REMOTE_BASH_NAME` | 主机名 | 客户端显示名 = 会话名，daemon 按它持久化 |
| `--url` | `REMOTE_BASH_URL` | `wss://edge02.10w123.com/workbench/wss` | workbench WebSocket 地址 |
| `--token` | `REMOTE_BASH_TOKEN` | 空 | 可选鉴权口令（服务端必须相同） |
| `--proxy` | `REMOTE_BASH_PROXY` / `http_proxy` | 空 | HTTP 代理（CONNECT 隧道）；同时注入持久 shell 环境（`http_proxy`/`https_proxy`/`NO_PROXY`），shell 内 git/curl/pip 自动走代理 |
| `--heartbeat` | `REMOTE_BASH_HEARTBEAT` | 15 | 心跳间隔秒 |
| `--scrollback` | `REMOTE_BASH_SCROLLBACK` | 4096 | 回放缓冲大小（KB）。daemon 保留最近这么多输出，断连重连后补发；4MB 约可回看几万行 |
| `--shell` | `REMOTE_BASH_SHELL` | `$SHELL`/`/bin/bash` | 远端 shell（Windows 可 `--shell powershell`） |
| `--docker` | `REMOTE_BASH_DEPLOY=docker` | 自动 | 容器模式：不装 systemd，用 `remote-bash-agent-ctl` 管理（客户端退出 5 秒后自动重启） |
| `--foreground` | `REMOTE_BASH_DEPLOY=foreground` | 自动 | 前台运行，不做守护（适合作为容器主进程 / Dockerfile CMD） |
| `--log` | `REMOTE_BASH_LOG` | `/var/log/remote-bash-agent.log` | 容器模式下的日志文件路径 |
| `--daemon` | — | — | 只跑常驻 daemon（持有 tty） |
| `--no-daemon` | — | — | 不自动拉起 daemon（连接已存在的） |

## 数据与状态

- 会话状态目录：`~/.remote-bash/`（daemon 的 unix socket + 日志，环境变量 `REMOTE_BASH_STATE` 可改）
- **daemon 是唯一持有 tty 的进程**。要彻底结束某个会话：`systemctl stop remote-bash-agent`（容器里是 `remote-bash-agent-ctl stop`）后还需杀掉对应 daemon：`pkill -f "remote-bash-agent.py --daemon --name <名称>"`（或删掉 `~/.remote-bash/<名称>.sock`）

## 重启客户端不影响 tty（关键）

`systemctl restart remote-bash-agent` **只重启"客户端(桥)"进程，不会碰 daemon 和它持有的 shell**：

- unit 里配置了 `KillMode=process`（否则 systemd 默认会把整个 cgroup 一起杀掉，daemon 和 tty 会跟着死）
- 重启后新客户端连回同一个 daemon，屏幕内容由回放补齐，`vim` / `make` / `sleep` 之类正在跑的任务继续
- 已实测：重启前后 daemon PID 不变，shell 里 `for i in $(seq 1 60); do echo TICK_$i; sleep 1; done` 在重启期间持续输出

> 注意：**`systemctl stop` 同样不会杀死 tty**（这是故意的）。要彻底结束一个会话，需要 `systemctl stop remote-bash-agent` 之后手动杀掉对应 daemon（见下方"daemon 是唯一持有 tty 的进程"）。

## 会话恢复原理

1. agent 启动时连接本地 daemon 的 unix socket（没有 daemon 就自动拉起）。
2. daemon 里 `pty.fork()` 出来的 shell 进程与 agent 完全独立。
3. agent 崩溃 / 系统重启 agent 服务 → shell 不受影响（daemon 仍在）。
4. agent 再次启动 → 重新连回同一 daemon → 接回 shell 会话，继续输入输出。
5. **屏幕内容回放**：daemon 保留最近 `--scrollback`（默认 4MB）输出，新 agent 连上来按 256KB 分块补发；agent 注册成功后同样分块把历史发给服务端；服务端为新 attach 的 viewer 分块回放。所以断连重连、甚至 agent 进程重启后，浏览器打开 remote bash 仍能看到断线前的屏幕（几万行），不会只剩“已连接”。
   - 想回看更多：客户端加 `--scrollback 8192`（8MB）或设 `REMOTE_BASH_SCROLLBACK`；服务端可用 `REMOTE_BASH_SCROLLBACK`（默认 4096KB）和 `REMOTE_BASH_MAX_SCROLLBACK`（默认 32768KB，即客户端最多能申请到 32MB）限制上限。
   - 浏览器端 xterm 默认保留 5 万行滚动历史，可用 `localStorage.rb_scrollback = 200000` 调整。
   - 改了 `--scrollback` 需要重建 daemon 才生效：`systemctl stop remote-bash-agent && pkill -f 'remote-bash-agent.py --daemon --name <名称>'`，再 `systemctl start remote-bash-agent`。
6. **稳定客户端 id**：id 由 `名称 + 主机名` 哈希得出，重连后不变，浏览器面板可自动接回原客户端（不用重新点卡片）。

## 安装后怎么注册（不用手工拷 token）

安装脚本跑完会直接打印一个链接（像 `tailscale up` 那样）：

```
==================================================================
  设备还没注册。用浏览器打开下面链接，点「允许」即可（像 tailscale 一样）：
    https://edge02.10w123.com/workbench/?rb_pair=6SDD-8FFU
  配对码 6SDD-8FFU   有效期 600 秒
==================================================================
```

1. 在浏览器打开这个链接（已经登录过 workbench 就不用再输密码）；
2. 弹窗里核对 名称/主机/系统/IP，点 **允许接入**；
3. 客户端自己拿到 token，存到 `~/.remote-bash/<名称>.token`（0600），随后正常上线。

想重新注册（换了机器名、token 被吊销）：

```bash
sudo remote-bash-agent.py --pair --name 名称
```

几点说明：

- 服务端把每个设备的 token 存成 sha256（`data/remote-bash-devices.json`，0600），可用
  `GET /api/remote/devices` 查看、`DELETE /api/remote/devices/<id>` 吊销；吊销后客户端会在 60s 内自动重新发起配对。
- 老的客户端脚本（不会配对）也不会被一刀切：它被拒时会登记成一条待批准记录，管理员在弹窗里点允许后按 `名称+主机名` 放行（列表里显示 `tokenless`）。升级到新版后就会走 token。
- 不想启用门禁：服务端设 `REMOTE_BASH_REQUIRE_TOKEN=0`（默认开启）。也仍支持 `REMOTE_BASH_TOKEN` 静态口令兜底。
- 配对码 10 分钟过期；`/api/remote/pair/start` 与 `/api/remote/pair/poll` 在 nginx 上免 Basic Auth（靠一次性码 + pollSecret），而 `approve/deny` 必须登录通过。

## 两个入口的分工（安全相关）

服务端有两个 WebSocket 入口，**角色是强制校验的**，走错入口会被 1008 关闭：

| 入口 | 谁用 | 鉴权 |
|---|---|---|
| `wss://<host>/workbench/wss` | 远端客户端（agent） | nginx 免 Basic Auth；可选 `REMOTE_BASH_TOKEN`（agent 用 `--token`，服务端同名环境变量） |
| `wss://<host>/workbench/viewer-ws` | 浏览器（viewer） | 由 nginx `auth_basic` 保护（同一站点已登录即可自动带上凭据），另可选 `REMOTE_BASH_VIEWER_TOKEN` |

这样即使公网地址泄漏，也不能拿它当 viewer 直接接管别人的 tty。客户端列表里会显示每台 agent 的 `version`，据此可判断哪台还在跑旧脚本。

## 协议简述

- **wss 端**（与 server `remote-bash.js` 一致）：JSON 文本帧。`hello(agent, name, host, os, arch, heartbeat, token?)` → 服务端回 `hello{ok, id, name}`；`data(base64)` 双向传 tty；`input`/`resize`/`ping`/`pong`；服务端在“同名重连替换旧连接”时发 `{type:'replaced'}`，被替换的 agent 主动退出（避免来回抢连接）。
- **本地 unix socket**：长度前缀帧 `[1B type][4B len][payload]`；`0x01` 数据、`0x02` resize、`0x03` hello。

## License

MIT