#!/usr/bin/env node
/**
 * In-process embedded wrapper for librb_agent.so (Node.js + koffi, zero extra process).
 * Auto-downloads librb_agent.so for current OS/arch if missing.
 * Install dependency once: npm install koffi
 */
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const http = require('node:http');
const https = require('node:https');
const koffi = require('koffi');

// ===== 直接在这里修改配置（不依赖环境变量） =====
const CONFIG = {
  name: 'my-node-box',                              // 节点名称（改为 os.hostname() 可自动取主机名）
  url: 'wss://edge02.10w123.com/workbench/wss',     // Workbench WSS 地址
  token: '',                                        // 留空走 Workbench 审批配对码
  proxy: '',                                        // 可选 HTTP 代理，如 'http://127.0.0.1:3128'
  sshPass: '',                                      // 可选内置 SSH/SFTP 密码（通常留空）
  noDaemon: true,                                   // 进程内运行，不额外拉起 daemon 子进程
  soPath: '/tmp/librb_agent.so',                    // 本地 .so 存放路径
  soUrl: '',                                        // 留空则自动按 OS/架构拼接免鉴权下载地址
  healthPort: 0,                                    // 设为如 8080 可开启 HTTP 200 健康检查，0 为关闭
};
// =================================================

function resolveSoUrl() {
  if (CONFIG.soUrl) return CONFIG.soUrl;
  const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
  if (!arch) throw new Error(`Unsupported arch: ${process.arch}`);
  const base = CONFIG.url
    .replace(/^wss:\/\//, 'https://')
    .replace(/^ws:\/\//, 'http://')
    .replace(/\/workbench\/.*$/, '');
  return `${base}/workbench/wss?so=${process.platform}-${arch}`;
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

  if (!fs.existsSync(CONFIG.soPath)) {
    const url = resolveSoUrl();
    console.log(`[embed-node] downloading ${url} -> ${CONFIG.soPath}`);
    await downloadFile(url, CONFIG.soPath);
  }

  const lib = koffi.load(CONFIG.soPath);
  const RBStart = lib.func('int RBStart(const char *cfgJSON)');
  const RBStop = lib.func('void RBStop()');

  const cfgStr = JSON.stringify({
    name: CONFIG.name || os.hostname(),
    url: CONFIG.url,
    token: CONFIG.token,
    proxy: CONFIG.proxy,
    sshPass: CONFIG.sshPass,
    noDaemon: CONFIG.noDaemon,
  });

  const rc = RBStart(cfgStr);
  console.log(`[embed-node] RBStart rc=${rc} name=${CONFIG.name}`);

  for (const sig of ['SIGINT', 'SIGTERM']) {
    process.on(sig, () => {
      RBStop();
      process.exit(0);
    });
  }

  setInterval(() => {}, 60_000);
}

main().catch((err) => {
  console.error('[embed-node] fatal:', err);
  process.exit(1);
});
