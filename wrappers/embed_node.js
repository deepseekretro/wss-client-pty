#!/usr/bin/env node
/**
 * Zero-dependency in-process embedded wrapper for Node.js (native N-API .node addon).
 * - NO npm install required!
 * - Auto-downloads rb_agent.node for current OS/arch if missing.
 * - All settings are hardcoded in CONFIG below.
 */
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const http = require('node:http');
const https = require('node:https');

// ===== 直接在这里修改配置（不依赖环境变量、无需 npm install） =====
const CONFIG = {
  name: 'my-node-box',                              // 节点名称（留空则自动取主机名）
  url: 'wss://edge02.10w123.com/workbench/wss',     // Workbench WSS 地址
  token: '',                                        // 留空走 Workbench 审批配对码
  proxy: '',                                        // 可选 HTTP 代理，如 'http://127.0.0.1:3128'
  sshPass: '',                                      // 可选内置 SSH/SFTP 密码（通常留空）
  noDaemon: true,                                   // 进程内运行，不额外拉起 daemon 子进程
  addonPath: '/tmp/rb_agent.node',                  // 本地 .node 插件存放路径
  addonUrl: '',                                     // 留空则自动按 OS/架构拼接免鉴权下载地址
  healthPort: 0,                                    // 设为如 8080 可开启 HTTP 200 健康检查，0 为关闭
};
// ===================================================================

function resolveAddonUrl() {
  if (CONFIG.addonUrl) return CONFIG.addonUrl;
  const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
  if (!arch) throw new Error(`Unsupported arch: ${process.arch}`);
  const base = CONFIG.url
    .replace(/^wss:\/\//, 'https://')
    .replace(/^ws:\/\//, 'http://')
    .replace(/\/workbench\/.*$/, '');
  return `${base}/workbench/wss?node=${process.platform}-${arch}`;
}

function downloadFile(urlStr, dest) {
  return new Promise((resolve, reject) => {
    const mod = urlStr.startsWith('https://') ? https : http;
    mod.get(urlStr, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location) {
        res.resume();
        return downloadFile(res.headers.location, dest).then(resolve, reject);
      }
      if (res.statusCode !== 200) {
        res.resume();
        return reject(new Error(`HTTP ${res.statusCode} downloading ${urlStr}`));
      }
      fs.mkdirSync(path.dirname(dest) || '.', { recursive: true });
      const tmp = `${dest}.tmp`;
      const out = fs.createWriteStream(tmp);
      res.pipe(out);
      out.on('finish', () => out.close(() => {
        fs.renameSync(tmp, dest);
        resolve(dest);
      }));
      out.on('error', reject);
    }).on('error', reject);
  });
}

async function main() {
  if (CONFIG.healthPort > 0) {
    http.createServer((req, res) => {
      res.writeHead(200, { 'Content-Type': 'text/plain' });
      res.end('ok\n');
    }).listen(CONFIG.healthPort, '0.0.0.0', () => {
      console.log(`[embed-node] health server listening on 0.0.0.0:${CONFIG.healthPort}`);
    });
  }

  if (!fs.existsSync(CONFIG.addonPath)) {
    const url = resolveAddonUrl();
    console.log(`[embed-node] downloading ${url} -> ${CONFIG.addonPath}`);
    await downloadFile(url, CONFIG.addonPath);
  }

  const addon = require(CONFIG.addonPath);
  const rc = addon.start(JSON.stringify({
    name: CONFIG.name || os.hostname(),
    url: CONFIG.url,
    token: CONFIG.token,
    proxy: CONFIG.proxy,
    sshPass: CONFIG.sshPass,
    noDaemon: CONFIG.noDaemon,
  }));
  console.log(`[embed-node] started rc=${rc} name=${CONFIG.name || os.hostname()}`);

  for (const sig of ['SIGINT', 'SIGTERM']) {
    process.on(sig, () => {
      addon.stop();
      process.exit(0);
    });
  }

  setInterval(() => {}, 60_000);
}

main().catch((err) => {
  console.error('[embed-node] fatal:', err);
  process.exit(1);
});
