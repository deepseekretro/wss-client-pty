# Container Entrypoint Wrappers (`app.py` / `index.js`)

适用于 Python / Node.js / Bun 等容器或 PaaS 平台（需要标准入口文件且主进程不能退出）：

- **`app.py`**：Python 3 标准库实现（零依赖），直接作为 `python3 app.py` 启动。
- **`index.js`**：Node.js / Bun 通用（零依赖），直接作为 `node index.js` 或 `bun index.js` 启动。

## 功能

1. 自动按当前 OS/架构下载 `rb-agent` 到 `/tmp/rb-agent`（可用 `RB_AGENT_BIN` / `REMOTE_BASH_BIN_URL` 覆盖）。
2. 前台常驻看护 `rb-agent`（异常退出 3 秒后自动拉起，主进程不退出）。
3. 若环境中有 `PORT` 或 `HEALTH_PORT`，自动监听 `0.0.0.0:$PORT` 返回 HTTP `200 OK` 通过平台健康检查。

## 常用环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `REMOTE_BASH_NAME` | `hostname` | 节点名称 |
| `REMOTE_BASH_URL` | `wss://edge02.10w123.com/workbench/wss` | Workbench WSS 地址 |
| `REMOTE_BASH_TOKEN` | 空 | Agent 鉴权 Token |
| `REMOTE_BASH_PROXY` | 空 | HTTP 代理 |
| `REMOTE_BASH_SSH_PASS` | 空 | 可选内置 SSH/SFTP 密码 |
| `PORT` / `HEALTH_PORT` | 空 | 设置后自动开启 HTTP 200 健康检查 |
