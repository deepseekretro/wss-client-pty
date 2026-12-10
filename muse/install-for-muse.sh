#!/usr/bin/env bash
# One-click installer for Muse / Hatch sandboxes (zero systemd, ~/hooks watchdog).
# Reuses wrappers/embed_node.js via muse/embed_node_cli.js with CLI parameters.
set -euo pipefail

RAW_BASE="${RAW_BASE:-https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main}"
INSTALL_DIR="${RB_DIR:-/home/hatch/workspace/rb-agent}"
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

mkdir -p "$INSTALL_DIR"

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

# Idempotent launcher (aligned with muse-01: no systemd, setsid background)
cat > "$INSTALL_DIR/run-agent.sh" <<'RUN'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
source "$DIR/agent.env"

if pgrep -f "$DIR/embed_node_cli\.js" >/dev/null 2>&1; then
  echo "rb-agent: already running"
  exit 0
fi

export NODE_USE_ENV_PROXY=1
if [[ -n "${RB_PROXY:-}" ]]; then
  export HTTPS_PROXY="$RB_PROXY" HTTP_PROXY="$RB_PROXY" https_proxy="$RB_PROXY" http_proxy="$RB_PROXY"
  export NO_PROXY="localhost,127.0.0.1,::1" no_proxy="localhost,127.0.0.1,::1"
fi

LOG="$DIR/rb-agent.log"
nohup setsid /usr/bin/node "$DIR/embed_node_cli.js" \
  --embed-src "$DIR/embed_node.js" \
  --name "$RB_NAME" \
  --url "$RB_URL" \
  --token "$RB_TOKEN" \
  --proxy "$RB_PROXY" \
  --ssh-pass "$RB_SSH_PASS" \
  --addon-path "$RB_ADDON_PATH" \
  --health-port "$RB_HEALTH_PORT" \
  >>"$LOG" 2>&1 < /dev/null &

sleep 2
if pgrep -f "$DIR/embed_node_cli\.js" >/dev/null 2>&1; then
  echo "rb-agent: started (name=$RB_NAME), log=$LOG"
else
  echo "rb-agent: ERROR failed to start"
  tail -n 20 "$LOG" 2>/dev/null || true
  exit 1
fi
RUN
chmod +x "$INSTALL_DIR/run-agent.sh"

# Install ~/hooks/ watchdog if /home/hatch/hooks exists
if [[ "$INSTALL_HOOK" = "1" && -d /home/hatch/hooks ]]; then
  mkdir -p /home/hatch/hooks/definitions /home/hatch/hooks/scripts
  cat > /home/hatch/hooks/scripts/rb-agent-watch.sh <<HOOKSH
#!/usr/bin/env bash
set -euo pipefail
source "\$HATCH_HOOK_RUNTIME"

if pgrep -f "$INSTALL_DIR/embed_node_cli\.js" >/dev/null 2>&1; then
  silent "rb-agent running"
  exit 0
fi

if [[ "\${HATCH_HOOK_DRY_RUN:-0}" == "1" ]]; then
  wake "rb-agent-down-dry-run" '{"restarted":false,"dry_run":true}'
  exit 0
fi

"$INSTALL_DIR/run-agent.sh" >/dev/null 2>&1 || true
sleep 2
if pgrep -f "$INSTALL_DIR/embed_node_cli\.js" >/dev/null 2>&1; then
  silent "rb-agent restarted"
else
  wake "rb-agent down" '{"restarted":false}'
fi
HOOKSH
  chmod +x /home/hatch/hooks/scripts/rb-agent-watch.sh

  if [[ ! -f /home/hatch/hooks/definitions/rb-agent-watch.json ]]; then
    cat > /home/hatch/hooks/definitions/rb-agent-watch.json <<'HOOKJSON'
{
  "version": 1,
  "id": "rb-agent-watch",
  "enabled": true,
  "script_path": "~/hooks/scripts/rb-agent-watch.sh",
  "prompt": "rb-agent 在 muse 沙箱中未运行且自动拉起失败，请检查 /home/hatch/workspace/rb-agent/rb-agent.log。",
  "poll_interval_secs": 15,
  "script_timeout_secs": 120,
  "presentation_locale": "zh-CN"
}
HOOKJSON
  fi
  echo "[muse-install] installed ~/hooks/scripts/rb-agent-watch.sh"
fi

if [[ "$START_NOW" = "1" ]]; then
  "$INSTALL_DIR/run-agent.sh"
fi
