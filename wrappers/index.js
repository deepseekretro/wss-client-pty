#!/usr/bin/env node
/**
 * Container wrapper for rb-agent (Node.js / Bun entrypoint).
 * - Auto-downloads rb-agent binary for current OS/arch if missing.
 * - Keeps running in foreground forever (restarts rb-agent on exit).
 * - If PORT (or HEALTH_PORT) env is set, serves HTTP 200 OK for platform health checks.
 */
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

function detectPlatform() {
  const plat = process.platform === 'win32' ? 'windows' : process.platform;
  const archMap = { x64: 'amd64', arm64: 'arm64' };
  const arch = archMap[process.arch];
  if (!arch) throw new Error(`Unsupported arch: ${process.arch}`);
  return { osName: plat, arch };
}

function resolveBinUrl() {
  if (process.env.REMOTE_BASH_BIN_URL) return process.env.REMOTE_BASH_BIN_URL.trim();
  const { osName, arch } = detectPlatform();
  const base = WS_URL.replace(/^wss:\/\//, 'https://')
    .replace(/^ws:\/\//, 'http://')
    .replace(/\/workbench\/.*$/, '');
  return `${base}/api/remote/agent-bin/${osName}/${arch}`;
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
      const tmp = `${dest}.tmp`;
      const out = fs.createWriteStream(tmp);
      res.pipe(out);
      out.on('finish', () => {
        out.close(() => {
          fs.chmodSync(tmp, 0o755);
          fs.renameSync(tmp, dest);
          resolve(dest);
        });
      });
      out.on('error', reject);
    }).on('error', reject);
  });
}

async function ensureBinary() {
  if (fs.existsSync(BIN_PATH)) {
    try {
      fs.accessSync(BIN_PATH, fs.constants.X_OK);
      return BIN_PATH;
    } catch {
      /* re-download */
    }
  }
  const url = resolveBinUrl();
  fs.mkdirSync(path.dirname(BIN_PATH) || '.', { recursive: true });
  console.log(`[wrapper] downloading rb-agent from ${url} -> ${BIN_PATH}`);
  return downloadFile(url, BIN_PATH);
}

function startHealthServer() {
  const port = Number(process.env.HEALTH_PORT || process.env.PORT || 0);
  if (!port) return;
  http.createServer((req, res) => {
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end('ok\n');
  }).listen(port, '0.0.0.0', () => {
    console.log(`[wrapper] health server listening on 0.0.0.0:${port}`);
  });
}

function buildArgs() {
  const args = ['--name', NAME, '--url', WS_URL];
  if (TOKEN) args.push('--token', TOKEN);
  if (PROXY) args.push('--proxy', PROXY);
  if (SSH_PASS) args.push('--ssh-pass', SSH_PASS);
  if (SSH_KEY) args.push('--ssh-key', SSH_KEY);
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

async function main() {
  startHealthServer();
  while (!stopping) {
    try {
      await ensureBinary();
      const args = buildArgs();
      console.log(`[wrapper] starting: ${BIN_PATH} ${args.join(' ')}`);
      await new Promise((resolve) => {
        child = spawn(BIN_PATH, args, { stdio: 'inherit' });
        child.on('exit', (code) => {
          console.log(`[wrapper] rb-agent exited with code ${code}`);
          child = null;
          resolve();
        });
        child.on('error', (err) => {
          console.error('[wrapper] spawn error:', err.message);
          child = null;
          resolve();
        });
      });
    } catch (err) {
      console.error('[wrapper] error:', err.message || err);
    }
    if (!stopping) {
      await new Promise((r) => setTimeout(r, 3000));
    }
  }
}

main();
