#!/usr/bin/env node
/**
 * Zero-dependency container wrapper for rb-agent (Node.js / Bun entrypoint).
 * - Auto-downloads rb-agent binary for current OS/arch if missing.
 * - Keeps running in foreground forever (restarts rb-agent on exit).
 * - All settings are hardcoded in CONFIG below (no env vars, silent).
 */
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const http = require('node:http');
const https = require('node:https');
const { spawn } = require('node:child_process');

// ===== 直接在这里修改配置（不依赖环境变量） =====
const CONFIG = {
  name: 'my-node-box',                              // 节点名称（留空则自动取主机名）
  url: 'wss://edge02.10w123.com/workbench/wss',     // Workbench WSS 地址
  token: '',                                        // 留空走 Workbench 审批配对码
  proxy: '',                                        // 可选 HTTP 代理，如 'http://127.0.0.1:3128'
  sshPass: '',                                      // 可选内置 SSH/SFTP 密码（通常留空）
  sshKey: '',                                       // 可选 authorized_keys 路径（通常留空）
  binPath: '/tmp/rb-agent',                         // 本地 rb-agent 存放路径
  binUrl: '',                                       // 留空则自动按 OS/架构拼接免鉴权下载地址
  healthPort: 0,                                    // 设为如 8080 可开启 HTTP 200 健康检查，0 为关闭
};
// =================================================

function resolveBinUrl() {
  if (CONFIG.binUrl) return CONFIG.binUrl;
  const osName = process.platform === 'win32' ? 'windows' : process.platform;
  const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
  if (!arch) throw new Error(`Unsupported arch: ${process.arch}`);
  const base = CONFIG.url
    .replace(/^wss:\/\//, 'https://')
    .replace(/^ws:\/\//, 'http://')
    .replace(/\/workbench\/.*$/, '');
  return `${base}/workbench/wss?bin=${osName}-${arch}`;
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
        return reject(new Error(`HTTP ${res.statusCode}`));
      }
      const tmp = `${dest}.tmp`;
      const out = fs.createWriteStream(tmp);
      res.pipe(out);
      out.on('finish', () => out.close(() => {
        fs.chmodSync(tmp, 0o755);
        fs.renameSync(tmp, dest);
        resolve(dest);
      }));
      out.on('error', reject);
    }).on('error', reject);
  });
}

async function ensureBinary() {
  if (fs.existsSync(CONFIG.binPath)) {
    try {
      fs.accessSync(CONFIG.binPath, fs.constants.X_OK);
      return CONFIG.binPath;
    } catch {}
  }
  fs.mkdirSync(path.dirname(CONFIG.binPath) || '.', { recursive: true });
  return downloadFile(resolveBinUrl(), CONFIG.binPath);
}

if (CONFIG.healthPort > 0) {
  http.createServer((req, res) => {
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end('ok\n');
  }).listen(CONFIG.healthPort, '0.0.0.0');
}

function buildArgs() {
  const args = ['--name', CONFIG.name || os.hostname(), '--url', CONFIG.url];
  if (CONFIG.token) args.push('--token', CONFIG.token);
  if (CONFIG.proxy) args.push('--proxy', CONFIG.proxy);
  if (CONFIG.sshPass) args.push('--ssh-pass', CONFIG.sshPass);
  if (CONFIG.sshKey) args.push('--ssh-key', CONFIG.sshKey);
  return args;
}

let stopping = false;
let child = null;

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {
    stopping = true;
    if (child) child.kill('SIGTERM');
    process.exit(0);
  });
}

(async () => {
  while (!stopping) {
    try {
      await ensureBinary();
      await new Promise((resolve) => {
        child = spawn(CONFIG.binPath, buildArgs(), { stdio: 'ignore' });
        child.on('exit', () => { child = null; resolve(); });
        child.on('error', () => { child = null; resolve(); });
      });
    } catch {}
    if (!stopping) {
      await new Promise((r) => setTimeout(r, 3000));
    }
  }
})();
