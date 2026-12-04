#!/usr/bin/env bun
/**
 * Zero-dependency in-process embedded wrapper for Bun (bun:ffi + librb_agent.so).
 * - Auto-downloads librb_agent.so for current OS/arch if missing.
 * - All settings are hardcoded in CONFIG below (no env vars, silent).
 */
import { dlopen, FFIType } from 'bun:ffi';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

// ===== 直接在这里修改配置（不依赖环境变量） =====
const CONFIG = {
  name: 'my-bun-box',                               // 节点名称（留空则自动取主机名）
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
  const base = CONFIG.url
    .replace(/^wss:\/\//, 'https://')
    .replace(/^ws:\/\//, 'http://')
    .replace(/\/workbench\/.*$/, '');
  return `${base}/workbench/wss?so=${process.platform}-${arch}`;
}

async function ensureSo() {
  if (fs.existsSync(CONFIG.soPath)) return CONFIG.soPath;
  const resp = await fetch(resolveSoUrl());
  if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
  const buf = new Uint8Array(await resp.arrayBuffer());
  fs.mkdirSync(path.dirname(CONFIG.soPath) || '.', { recursive: true });
  const tmp = `${CONFIG.soPath}.tmp`;
  fs.writeFileSync(tmp, buf);
  fs.renameSync(tmp, CONFIG.soPath);
  return CONFIG.soPath;
}

if (CONFIG.healthPort > 0) {
  Bun.serve({
    port: CONFIG.healthPort,
    fetch() {
      return new Response('ok\n');
    },
  });
}

const soPath = await ensureSo();
const lib = dlopen(soPath, {
  RBStart: { args: [FFIType.cstring], returns: FFIType.i32 },
  RBStop: { args: [], returns: FFIType.void },
});

const cfg = JSON.stringify({
  name: CONFIG.name || os.hostname(),
  url: CONFIG.url,
  token: CONFIG.token,
  proxy: CONFIG.proxy,
  sshPass: CONFIG.sshPass,
  noDaemon: CONFIG.noDaemon,
});

lib.symbols.RBStart(Buffer.from(cfg + '\0'));

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {
    lib.symbols.RBStop();
    process.exit(0);
  });
}

setInterval(() => {}, 60_000);
