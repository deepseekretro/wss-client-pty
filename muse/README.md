# Muse / Hatch 沙箱一键安装 Remote Bash Agent

本目录提供适用于 Muse / Hatch 沙箱环境的零 `systemd` 一键安装脚本，通过参数化封装 [`embed_node_cli.js`](./embed_node_cli.js) **直接复用** [`../wrappers/embed_node.js`](../wrappers/embed_node.js)（不修改原始文件），所有文件持久化在 `/home/hatch/workspace/rb-agent`，并自动接入 `~/hooks/` 守护自愈。

## 一键安装（curl）

```bash
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/muse/install-for-muse.sh \
  | bash -s -- --name muse-03
```

如在沙箱内需要显式指定代理与参数：

```bash
curl -fsSL --proxy http://hatch-egress-proxy:3128 \
  https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/muse/install-for-muse.sh \
  | bash -s -- \
      --name muse-03 \
      --url wss://edge02.10w123.com/workbench/wss \
      --proxy http://hatch-egress-proxy:3128
```

## 参数说明

| 参数 | 默认值 | 说明 |
|---|---|---|
| `--name <name>` | `$(hostname)` | 注册到 Workbench 的节点名称 |
| `--url <wss_url>` | `wss://edge02.10w123.com/workbench/wss` | Workbench WSS 地址 |
| `--token <token>` | 空（走配对码审批） | 可选鉴权 Token |
| `--proxy <url>` | 自动检测 `http://hatch-egress-proxy:3128` | HTTP 代理地址 |
| `--ssh-pass <pass>` | 空 | 可选内置 SSH/SFTP 密码 |
| `--addon-url <url>` | 按 OS/架构自动拼接 | 自定义 `rb_agent.node` 下载地址 |
| `--health-port <port>` | `0`（关闭） | 可选 HTTP 200 健康检查端口 |
| `--dir <path>` | `/home/hatch/workspace/rb-agent` | 持久化安装目录 |
| `--no-hook` | 关闭 | 跳过安装 `~/hooks/scripts/rb-agent-watch.sh` |
| `--no-start` | 关闭 | 仅安装，不立即启动 |

## 安装产物与运维

- `/home/hatch/workspace/rb-agent/embed_node.js`：原始 `wrappers/embed_node.js` 副本
- `/home/hatch/workspace/rb-agent/embed_node_cli.js`：参数化启动封装
- `/home/hatch/workspace/rb-agent/rb_agent.node`：原生 N-API 插件
- `/home/hatch/workspace/rb-agent/agent.env`：持久化参数配置（`0600`）
- `/home/hatch/workspace/rb-agent/run-agent.sh`：幂等启动脚本（`setsid` 后台运行，不依赖 `systemd`）
- `/home/hatch/hooks/scripts/rb-agent-watch.sh`：沙箱重启/进程退出自动拉起守护

手动重启或查看日志：

```bash
pkill -f "rb-agent/embed_node_cli.js" || true
/home/hatch/workspace/rb-agent/run-agent.sh
tail -f /home/hatch/workspace/rb-agent/rb-agent.log
```

---

## 一键诊断与安装配置 cloudflared（curl）

[`setup-cloudflared.sh`](./setup-cloudflared.sh) 会自动探测当前沙箱环境：
- 沙箱 DNS 是否支持 SRV（决定是否启用 `dns-stub.py` + `resolv.fixed`）
- 直连 `edge:7844` 是否被拦截（决定是否启用 `relay.py`）
- IPv4/IPv6 代理对 7844 的 `CONNECT + TLS 1.3` 透传能力
- 双方式保活状态（方式 1：60s `~/hooks/` watchdog；方式 2：高频 `rb-agent-watch.sh` 联动恢复）

并在安装时按需生成无 `systemd` 的 `run-tunnel.sh` 与自动补齐缺失的保活配置。

### 仅诊断环境（只读，不改机）

```bash
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/muse/setup-cloudflared.sh \
  | bash -s -- --diagnose
```

### 自动诊断 + 安装配置（含双保活）并启动

```bash
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/muse/setup-cloudflared.sh \
  | bash -s -- --public-url https://your-domain.example.com/ --start
```

常用参数：
- `--diagnose`：仅检测并输出推荐模式、可用代理与双保活状态，不修改文件
- `--public-url <url>`：可选公网探活地址（写入 60s watchdog，连续失败 ≥120s 自动重启 tunnel）
- `--start`：安装配置完成后立即执行 `run-tunnel.sh` 启动隧道（需已有 `~/workspace/cloudflared/config/config.yml` 与 `credentials.json`）
- `--no-keepalive`：跳过自动补齐 `~/hooks/` 双保活
- `--cf-dir <path>`：自定义 cloudflared 安装目录（默认 `/home/hatch/workspace/cloudflared`）
