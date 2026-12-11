#!/usr/bin/env bash
# One-click installer for Muse / Hatch sandboxes (zero systemd, persistent supervisord + ~/hooks watchdog).
# Reuses wrappers/embed_node.js via muse/embed_node_cli.js with CLI parameters, supervised by supervisord.
set -euo pipefail

RAW_BASE="${RAW_BASE:-https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main}"
INSTALL_DIR="${RB_DIR:-/home/hatch/workspace/rb-agent}"
SUP_DIR="${SUP_DIR:-/home/hatch/workspace/supervisor}"
KA_DIR="${KA_DIR:-/home/hatch/workspace/keepalive}"
NODE_NAME="${RB_NAME:-$(hostname)}"
WSS_URL="${RB_URL:-wss://edge02.10w123.com/workbench/wss}"
TOKEN="${RB_TOKEN:-}"
PROXY="${RB_PROXY:-}"
SSH_PASS="${RB_SSH_PASS:-}"
ADDON_URL="${RB_ADDON_URL:-}"
HEALTH_PORT="${RB_HEALTH_PORT:-0}"
INSTALL_HOOK=1
START_NOW=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)        NODE_NAME="$2"; shift 2 ;;
    --url)         WSS_URL="$2"; shift 2 ;;
    --token)       TOKEN="$2"; shift 2 ;;
    --proxy)       PROXY="$2"; shift 2 ;;
    --ssh-pass)    SSH_PASS="$2"; shift 2 ;;
    --addon-url)   ADDON_URL="$2"; shift 2 ;;
    --health-port) HEALTH_PORT="$2"; shift 2 ;;
    --dir)         INSTALL_DIR="$2"; shift 2 ;;
    --raw-base)    RAW_BASE="$2"; shift 2 ;;
    --no-hook)     INSTALL_HOOK=0; shift ;;
    --no-start)    START_NOW=0; shift ;;
    -h|--help)
      cat <<USAGE
Usage: bash install-for-muse.sh [options]
  --name <name>           Agent node name (default: hostname)
  --url <wss_url>         Workbench WSS URL (default: wss://edge02.10w123.com/workbench/wss)
  --token <token>         Optional auth token (empty = pairing code)
  --proxy <http_proxy>    HTTP proxy (auto-detects http://hatch-egress-proxy:3128 if present)
  --ssh-pass <pass>       Optional built-in SSH/SFTP password
  --addon-url <url>       Optional custom rb_agent.node URL
  --health-port <port>    Optional HTTP 200 health port (default: 0)
  --dir <path>            Persistent install dir (default: /home/hatch/workspace/rb-agent)
  --no-hook               Skip installing ~/hooks/ rb-agent-watch watchdog
  --no-start              Install only, do not start immediately
USAGE
      exit 0
      ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

# Auto-detect Hatch sandbox egress proxy if not explicitly passed
if [[ -z "$PROXY" ]]; then
  if grep -q "hatch-egress-proxy" /etc/hosts 2>/dev/null; then
    PROXY="http://hatch-egress-proxy:3128"
  elif [[ -n "${HTTPS_PROXY:-}" ]]; then
    PROXY="$HTTPS_PROXY"
  fi
fi

CURL_PROXY=()
[[ -n "$PROXY" ]] && CURL_PROXY=(--proxy "$PROXY")

mkdir -p "$INSTALL_DIR" "$SUP_DIR/logs" "$KA_DIR"

echo "[muse-install] downloading wrappers/embed_node.js and muse/embed_node_cli.js -> $INSTALL_DIR"
curl -fsSL "${CURL_PROXY[@]}" "$RAW_BASE/wrappers/embed_node.js" -o "$INSTALL_DIR/embed_node.js"
curl -fsSL "${CURL_PROXY[@]}" "$RAW_BASE/muse/embed_node_cli.js" -o "$INSTALL_DIR/embed_node_cli.js"
chmod +x "$INSTALL_DIR/embed_node_cli.js"

# Pre-download rb_agent.node via curl (supports proxy reliably)
ADDON_PATH="$INSTALL_DIR/rb_agent.node"
if [[ ! -f "$ADDON_PATH" ]]; then
  ARCH="$(uname -m)"
  case "$ARCH" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;;
  esac
  if [[ -z "$ADDON_URL" ]]; then
    BASE_HTTP="$(echo "$WSS_URL" | sed -E "s|^wss://|https://|; s|^ws://|http://|; s|/workbench/.*$||")"
    ADDON_URL="${BASE_HTTP}/workbench/wss?node=linux-${ARCH}"
  fi
  echo "[muse-install] downloading rb_agent.node from $ADDON_URL"
  curl -fsSL "${CURL_PROXY[@]}" "$ADDON_URL" -o "$ADDON_PATH.tmp"
  mv -f "$ADDON_PATH.tmp" "$ADDON_PATH"
fi

# Install persistent supervisor venv in /home/hatch/workspace/supervisor
if [[ ! -x "$SUP_DIR/bin/supervisord" ]]; then
  echo "[muse-install] installing persistent supervisor venv -> $SUP_DIR"
  python3 -m venv "$SUP_DIR"
  if [[ -n "$PROXY" ]]; then
    HTTPS_PROXY="$PROXY" HTTP_PROXY="$PROXY" "$SUP_DIR/bin/pip" install -q supervisor
  else
    "$SUP_DIR/bin/pip" install -q supervisor
  fi
fi

# Save config env file
cat > "$INSTALL_DIR/agent.env" <<ENV
RB_NAME=$(printf "%q" "$NODE_NAME")
RB_URL=$(printf "%q" "$WSS_URL")
RB_TOKEN=$(printf "%q" "$TOKEN")
RB_PROXY=$(printf "%q" "$PROXY")
RB_SSH_PASS=$(printf "%q" "$SSH_PASS")
RB_ADDON_PATH=$(printf "%q" "$ADDON_PATH")
RB_HEALTH_PORT=$(printf "%q" "$HEALTH_PORT")
ENV
chmod 600 "$INSTALL_DIR/agent.env"

# Foreground launcher for supervisord
cat > "$INSTALL_DIR/start-foreground.sh" <<'FG'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
source "$DIR/agent.env"

export NODE_USE_ENV_PROXY=1
if [[ -n "${RB_PROXY:-}" ]]; then
  export HTTPS_PROXY="$RB_PROXY" HTTP_PROXY="$RB_PROXY" https_proxy="$RB_PROXY" http_proxy="$RB_PROXY"
  export NO_PROXY="localhost,127.0.0.1,::1" no_proxy="localhost,127.0.0.1,::1"
fi

exec /usr/bin/node "$DIR/embed_node_cli.js" \
  --embed-src "$DIR/embed_node.js" \
  --name "$RB_NAME" \
  --url "$RB_URL" \
  --token "$RB_TOKEN" \
  --proxy "$RB_PROXY" \
  --ssh-pass "$RB_SSH_PASS" \
  --addon-path "$RB_ADDON_PATH" \
  --health-port "$RB_HEALTH_PORT"
FG
chmod +x "$INSTALL_DIR/start-foreground.sh"

# Generate supervisord.conf (managing rb-agent)
cat > "$SUP_DIR/supervisord.conf" <<SUPCONF
[unix_http_server]
file=${SUP_DIR}/supervisor.sock
chmod=0700

[supervisord]
logfile=${SUP_DIR}/logs/supervisord.log
logfile_maxbytes=5MB
logfile_backups=3
loglevel=info
pidfile=${SUP_DIR}/supervisord.pid
nodaemon=false
user=root

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix://${SUP_DIR}/supervisor.sock

[program:rb-agent]
priority=20
command=${INSTALL_DIR}/start-foreground.sh
directory=${INSTALL_DIR}
user=root
autostart=true
autorestart=true
startsecs=3
startretries=5
stopasgroup=true
killasgroup=true
stopwaitsecs=10
stdout_logfile=${SUP_DIR}/logs/rb-agent.log
stdout_logfile_maxbytes=5MB
redirect_stderr=true
SUPCONF

# Keepalive heartbeat script (appends 1 line/min to keepalive/heartbeat.log)
cat > "$KA_DIR/heartbeat.js" <<'KAJS'
const fs = require("node:fs");
const path = require("node:path");
const logFile = path.join(__dirname, "heartbeat.log");
const stampFile = path.join(__dirname, ".last_beat");
const nowMs = Date.now();
try {
  const last = Number(fs.readFileSync(stampFile, "utf-8").trim() || "0");
  if (nowMs - last < 55000) process.exit(0);
} catch {}
fs.writeFileSync(stampFile, String(nowMs));
const now = new Date(nowMs + 8 * 60 * 60 * 1000);
const stamp = now.toISOString().replace("T", " ").slice(0, 19);
fs.appendFileSync(logFile, `${stamp} +08 保活\n`, "utf-8");
KAJS

# Idempotent launcher via supervisord
cat > "$INSTALL_DIR/run-agent.sh" <<RUN
#!/usr/bin/env bash
set -euo pipefail
SUP="${SUP_DIR}"
SUPD="\$SUP/bin/supervisord"
SUPC="\$SUP/bin/supervisorctl"
SUP_CONF="\$SUP/supervisord.conf"

if ! pgrep -f "supervisord -c \$SUP_CONF" >/dev/null 2>&1; then
  rm -f "\$SUP/supervisor.sock" "\$SUP/supervisord.pid"
  "\$SUPD" -c "\$SUP_CONF"
  sleep 2
else
  "\$SUPC" -c "\$SUP_CONF" reread >/dev/null 2>&1 || true
  "\$SUPC" -c "\$SUP_CONF" update >/dev/null 2>&1 || true
fi
"\$SUPC" -c "\$SUP_CONF" start all >/dev/null 2>&1 || true
sleep 2
"\$SUPC" -c "\$SUP_CONF" status
RUN
chmod +x "$INSTALL_DIR/run-agent.sh"

# Install ~/hooks/ watchdog if /home/hatch/hooks exists
if [[ "$INSTALL_HOOK" = "1" && -d /home/hatch/hooks ]]; then
  mkdir -p /home/hatch/hooks/definitions /home/hatch/hooks/scripts
  cat > /home/hatch/hooks/scripts/rb-agent-watch.sh <<HOOKSH
#!/usr/bin/env bash
set -euo pipefail
source "\$HATCH_HOOK_RUNTIME"

SUP="${SUP_DIR}"
SUPD="\$SUP/bin/supervisord"
SUPC="\$SUP/bin/supervisorctl"
SUP_CONF="\$SUP/supervisord.conf"

if [[ "\${HATCH_HOOK_DRY_RUN:-0}" != "1" && -f "${KA_DIR}/heartbeat.js" ]]; then
  /usr/bin/node "${KA_DIR}/heartbeat.js" >/dev/null 2>&1 || true
fi

healthy() {
  pgrep -f "supervisord -c \$SUP_CONF" >/dev/null 2>&1 || return 1
  local st
  st="\$("\$SUPC" -c "\$SUP_CONF" status 2>/dev/null || true)"
  [ -n "\$st" ] || return 1
  ! echo "\$st" | grep -qv "RUNNING"
}

if healthy; then
  silent "all supervisord programs running"
  exit 0
fi

if [[ "\${HATCH_HOOK_DRY_RUN:-0}" == "1" ]]; then
  wake "supervisord-down-dry-run" '{"restarted":false,"dry_run":true}'
  exit 0
fi

if ! pgrep -f "supervisord -c \$SUP_CONF" >/dev/null 2>&1; then
  rm -f "\$SUP/supervisor.sock" "\$SUP/supervisord.pid"
  "\$SUPD" -c "\$SUP_CONF" >/dev/null 2>&1 || true
  sleep 2
fi
"\$SUPC" -c "\$SUP_CONF" start all >/dev/null 2>&1 || true
sleep 3

if healthy; then
  silent "all supervisord programs recovered"
else
  wake "supervisord-recovery-failed" '{"restarted":false}'
fi
HOOKSH
  chmod +x /home/hatch/hooks/scripts/rb-agent-watch.sh

  if [[ ! -f /home/hatch/hooks/definitions/rb-agent-watch.json && ! -f /home/hatch/hooks/definitions/rb-agent-watchdog.json ]]; then
    cat > /home/hatch/hooks/definitions/rb-agent-watch.json <<'HOOKJSON'
{
  "version": 1,
  "id": "rb-agent-watch",
  "enabled": true,
  "script_path": "~/hooks/scripts/rb-agent-watch.sh",
  "prompt": "rb-agent 在 muse 沙箱中未运行且自动拉起失败，请检查 /home/hatch/workspace/supervisor/logs/。",
  "poll_interval_secs": 15,
  "script_timeout_secs": 120,
  "presentation_locale": "zh-CN"
}
HOOKJSON
  fi
  echo "[muse-install] installed supervisord-backed ~/hooks/scripts/rb-agent-watch.sh"
fi

if [[ "$START_NOW" = "1" ]]; then
  "$INSTALL_DIR/run-agent.sh"
fi
