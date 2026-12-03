#!/usr/bin/env bun
/**
 * In-process embedded wrapper for librb_agent.so (Bun FFI, zero extra process).
 */
import { dlopen, FFIType, CString } from 'bun:ffi';
import os from 'node:os';

const SO_PATH = process.env.RB_AGENT_SO || './librb_agent.so';
const port = Number(process.env.HEALTH_PORT || process.env.PORT || 0);
if (port) {
  Bun.serve({
    port,
    fetch() {
      return new Response('ok\n');
    },
  });
}

const lib = dlopen(SO_PATH, {
  RBStart: { args: [FFIType.cstring], returns: FFIType.i32 },
  RBStop: { args: [], returns: FFIType.void },
});

const cfg = JSON.stringify({
  name: process.env.REMOTE_BASH_NAME || os.hostname(),
  url: process.env.REMOTE_BASH_URL || 'wss://edge02.10w123.com/workbench/wss',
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
