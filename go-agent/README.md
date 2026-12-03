# rb-agent (Go)

`wss-client-pty` 的 Go 语言重写版：单二进制、零依赖、跨平台（Linux / macOS / Windows），连上 Workbench 后同时提供：

1. **Remote Bash PTY 终端**：100% 兼容现有 Workbench 浏览器前端与 `rb-exec.js`（二进制流、心跳、断线重连、scrollback 回放）。
2. **内置 SSH Server**：无需在远端安装 `openssh-server` 或 `frpc`，无需 root 权限；支持交互式 PTY shell 与 `exec`。
3. **内置 SFTP Server**：完整支持标准 `sftp` 客户端和 Workbench 文件浏览器（`fs-ssh.js` 自动发现动态端口）。
4. **远程自升级**：支持 Workbench 服务端通过 `POST /api/remote/clients/:id/upgrade` 下发二进制地址原地热升级。

## 构建

```bash
# 当前平台
go build -trimpath -ldflags "-s -w" -o rb-agent .

# 全平台交叉编译（产物可直接放到 /var/www/message-hub-node/data/agent-bins/）
chmod +x build.sh
./build.sh /var/www/message-hub-node/data/agent-bins
```

## 运行

```bash
# 基本用法
./rb-agent --name my-box --url wss://edge02.10w123.com/workbench/wss --token <TOKEN>

# 通过 HTTP 代理连出
./rb-agent --name my-box --proxy http://127.0.0.1:3128 --token <TOKEN>

# 开启内置 SSH/SFTP 强制鉴权（默认允许通过 Workbench 隧道的无密/公钥直连）
./rb-agent --name my-box --ssh-pass 'secret' --ssh-key ~/.ssh/authorized_keys
```

## 通过 Workbench 使用 SSH / SFTP

连上后，调用 `GET /api/remote/clients` 可看到该设备的 `sshPort` 与 `sshWsPath`：

```bash
# 1. 在 Workbench 服务端本机直连（fs-ssh.js 也会自动使用此端口）
ssh -p <sshPort> root@127.0.0.1
sftp -P <sshPort> root@127.0.0.1

# 2. 远程机器通过 WSS 代理端点直连（需 websocat）
ssh -o ProxyCommand="websocat -b wss://edge02.10w123.com/workbench/ssh-ws/<clientId>?token=<VIEWER_TOKEN>" root@dummy
```
