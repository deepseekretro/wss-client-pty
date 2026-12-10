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

## 一键诊断与全自动安装配置 cloudflared（curl）

[`setup-cloudflared.sh`](./setup-cloudflared.sh) 自动探测当前沙箱环境（DNS SRV、直连 `edge:7844`、IPv4/IPv6 代理透传、三项保活状态），并支持**浏览器点击授权链接**全自动建隧道、绑 DNS、写配置、配齐保活并启动。

### 方式 A：浏览器授权链接全自动一条龙（推荐）

执行后会打印 Cloudflare 授权链接，点开浏览器确认授权即可自动创建独立隧道、绑定 DNS、生成配置、配置保活并启动：

```bash
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/muse/setup-cloudflared.sh   | bash -s --       --login       --hostname muse-03.10w123.com       --origin http://127.0.0.1:8080       --start
```

### 方式 B：传入 Tunnel Token 自动解码配置

```bash
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/muse/setup-cloudflared.sh   | bash -s --       --token '<Cloudflare_Tunnel_Token>'       --origin http://127.0.0.1:8080       --public-url https://muse-03.10w123.com/       --start
```

### 仅诊断环境（只读，不改机）

```bash
curl -fsSL https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main/muse/setup-cloudflared.sh   | bash -s -- --diagnose
```

常用参数：
- `--login`：执行 `cloudflared tunnel login` 打印浏览器授权链接，授权后自动创建隧道、绑定 DNS 并生成配置
- `--hostname <fqdn>`：绑定域名（如 `muse-03.10w123.com`），自动执行 `tunnel route dns` 并设为公网探活地址
- `--tunnel-name <name>`：自定义隧道名（默认取 `--hostname` 前缀或主机名）
- `--token <eyJ...>`：直接传入 Cloudflare Tunnel Token 自动解码生成 `credentials.json` 与 `config.yml`
- `--origin <url>`：本地源站地址（默认 `http://127.0.0.1:8080`）
- `--start`：安装配置完成后立即启动隧道
- `--no-keepalive`：跳过自动补齐 `~/hooks/` 与 `vm-keepalive`
