#!/usr/bin/env node
/**
 * Parameterized launcher for Muse / Hatch sandboxes.
 * Reuses ../wrappers/embed_node.js (or ./embed_node.js) without modifying the original file.
 *
 * Usage:
 *   node embed_node_cli.js --name muse-03 \
 *     --url wss://edge02.10w123.com/workbench/wss \
 *     --proxy http://hatch-egress-proxy:3128 \
 *     --addon-path /home/hatch/workspace/rb-agent/rb_agent.node
 */
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

function parseArgs(argv) {
  const opts = {};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (!arg.startsWith("--")) continue;
    const eq = arg.indexOf("=");
    if (eq !== -1) {
      opts[arg.slice(2, eq)] = arg.slice(eq + 1);
    } else if (i + 1 < argv.length && !argv[i + 1].startsWith("--")) {
      opts[arg.slice(2)] = argv[++i];
    } else {
      opts[arg.slice(2)] = "true";
    }
  }
  return opts;
}

const args = parseArgs(process.argv.slice(2));
if (args.help) {
  console.log([
    "Usage: node embed_node_cli.js [options]",
    "  --name <name>           Node name (env: RB_NAME)",
    "  --url <wss_url>         Workbench WSS URL (env: RB_URL)",
    "  --token <token>         Auth token, empty for pairing code (env: RB_TOKEN)",
    "  --proxy <http_proxy>    HTTP proxy URL (env: RB_PROXY / HTTPS_PROXY)",
    "  --ssh-pass <pass>       Optional built-in SSH/SFTP password (env: RB_SSH_PASS)",
    "  --no-daemon <bool>      Run in-process (default: true)",
    "  --addon-path <path>     Local rb_agent.node path (env: RB_ADDON_PATH)",
    "  --addon-url <url>       Custom rb_agent.node download URL (env: RB_ADDON_URL)",
    "  --health-port <port>    Optional HTTP 200 health port (default: 0)",
    "  --embed-src <path>      Path to original embed_node.js",
  ].join("\n"));
  process.exit(0);
}

const candidates = [
  args["embed-src"],
  path.join(__dirname, "embed_node.js"),
  path.resolve(__dirname, "..", "wrappers", "embed_node.js"),
].filter(Boolean);

const embedPath = candidates.find((p) => fs.existsSync(p));
if (!embedPath) {
  console.error("ERROR: cannot locate embed_node.js in:", candidates.join(", "));
  process.exit(1);
}

const config = {
  name: args.name ?? process.env.RB_NAME ?? "",
  url: args.url ?? process.env.RB_URL ?? "wss://edge02.10w123.com/workbench/wss",
  token: args.token ?? process.env.RB_TOKEN ?? "",
  proxy: args.proxy ?? process.env.RB_PROXY ?? process.env.HTTPS_PROXY ?? process.env.https_proxy ?? "",
  sshPass: args["ssh-pass"] ?? process.env.RB_SSH_PASS ?? "",
  noDaemon: (args["no-daemon"] ?? process.env.RB_NO_DAEMON ?? "true") !== "false",
  addonPath: args["addon-path"] ?? process.env.RB_ADDON_PATH ?? path.join(__dirname, "rb_agent.node"),
  addonUrl: args["addon-url"] ?? process.env.RB_ADDON_URL ?? "",
  healthPort: Number(args["health-port"] ?? process.env.RB_HEALTH_PORT ?? 0) || 0,
};

let src = fs.readFileSync(embedPath, "utf8");
src = src.replace(/^#!.*\n/, "");
const configRe = /const CONFIG = \{[\s\S]*?\n\};/;
if (!configRe.test(src)) {
  console.error("ERROR: unexpected embed_node.js format (CONFIG block not found)");
  process.exit(1);
}
src = src.replace(configRe, `const CONFIG = ${JSON.stringify(config, null, 2)};`);

const wrapper = `(function(exports, require, module, __filename, __dirname) {\n${src}\n})`;
const compiled = vm.runInThisContext(wrapper, { filename: embedPath });
compiled(exports, require, module, embedPath, path.dirname(embedPath));
