#!/usr/bin/env bun
/**
 * In-process embedded wrapper for librb_agent.so (Bun FFI, zero extra process).
 * Auto-downloads librb_agent.so for current OS/arch if missing.
 */
import { dlopen, FFIType } from 'bun:ffi';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const WS_URL = (process.env.REMOTE_BASH_URL || 'wss://edge02.10w123.com/workbench/wss').trim();
const SO_PATH = (process.env.RB_AGENT_SO || '/tmp/librb_agent.so').trim();

function resolveSoUrl() {
  if (process.env.REMOTE_BASH_SO_URL) return process.env.REMOTE_BASH_SO_URL.trim();
  const osName = process.platform;
  const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
  const base = WS_URL.replace(/^wss:\/\//, 'https://')
    .replace(/^ws:\/\//, 'http://')
    .replace(/\/workbench\/.*$/, '');
  return `${base}/workbench/wss?so=${osName}-${arch}`;
}

async function ensureSo() {
  if (fs.existsSync(SO_PATH)) return SO_PATH;
  const url = resolveSoUrl();
  console.log(`[embed] downloading librb_agent.so from ${url} -> ${SO_PATH}`);
  const resp = await fetch(url);
  if (!resp.ok) throw new Error(`HTTP ${resp.status} downloading ${url}`);
  const buf = new Uint8Array(await resp.arrayBuffer());
  fs.mkdirSync(path.dirname(SO_PATH) || '.', { recursive: true });
  const tmp = `${SO_PATH}.tmp`;
  fs.writeFileSync(tmp, buf);
  fs.renameSync(tmp, SO_PATH);
  return SO_PATH;
}

const port = Number(process.env.HEALTH_PORT || process.env.PORT || 0);
if (port) {
  Bun.serve({
    port,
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
  name: process.env.REMOTE_BASH_NAME || os.hostname(),
  url: WS_URL,
  token: process.env.REMOTE_BASH_TOKEN || '',
  proxy: process.env.REMOTE_BASH_PROXY || '',
  sshPass: process.env.REMOTE_BASH_SSH_PASS || '',
  noDaemon: true,
});

lib.symbols.RBStart(Buffer.from(cfg + '\0'));

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {
    lib.symbols.RBStop();
    process.exit(0);
  });
}

setInterval(() => {}, 60_000);
