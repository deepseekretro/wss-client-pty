#!/usr/bin/env bash
# One-click installer for Muse / Hatch sandboxes (zero systemd, persistent supervisord + ~/hooks watchdog).
# Reuses wrappers/embed_node.js via muse/embed_node_cli.js with CLI parameters, supervised by supervisord.
# Safe to re-run: preserves existing supervisord programs and never kills active unrelated services.
set -euo pipefail

RAW_BASE="${RAW_BASE:-https://raw.githubusercontent.com/deepseekretro/wss-client-pty/main}"
INSTALL_DIR="${RB_DIR:-/home/hatch/workspace/rb-agent}"
SUP_DIR="${SUP_DIR:-/home/hatch/workspace/supervisor}"
KA_DIR="${KA_DIR:-/home/hatch/workspace/keepalive}"
AGENT_HOME="${RB_HOME:-/home/hatch}"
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

mkdir -p "$INSTALL_DIR" "$SUP_DIR/logs" "$SUP_DIR/conf.d" "$KA_DIR"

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
RB_HOME=$(printf "%q" "$AGENT_HOME")
RB_NAME=$(printf "%q" "$NODE_NAME")
RB_URL=$(printf "%q" "$WSS_URL")
RB_TOKEN=$(printf "%q" "$TOKEN")
RB_PROXY=$(printf "%q" "$PROXY")
RB_SSH_PASS=$(printf "%q" "$SSH_PASS")
RB_ADDON_PATH=$(printf "%q" "$ADDON_PATH")
RB_HEALTH_PORT=$(printf "%q" "$HEALTH_PORT")
ENV
chmod 600 "$INSTALL_DIR/agent.env"

# Foreground launcher for supervisord (explicit HOME so ~/.remote-bash credentials always match)
cat > "$INSTALL_DIR/start-foreground.sh" <<'FG'
#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
source "$DIR/agent.env"

export HOME="${RB_HOME:-/home/hatch}"
export NODE_USE_ENV_PROXY=1
# Supervisord may be started from a stripped environment (hook/daemon) that
# lacks the egress CA variables present in an interactive exec shell.
if [[ -f /run/hatch/egress-tls/ca-bundle.pem ]]; then
  export NODE_EXTRA_CA_CERTS="${NODE_EXTRA_CA_CERTS:-/run/hatch/egress-tls/ca-bundle.pem}"
  export SSL_CERT_FILE="${SSL_CERT_FILE:-/run/hatch/egress-tls/ca-bundle.pem}"
fi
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

# Safely configure supervisord.conf without clobbering existing programs
SUP_CONF="$SUP_DIR/supervisord.conf"
if [[ ! -f "$SUP_CONF" ]]; then
  cat > "$SUP_CONF" <<SUPCONF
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

[include]
files = ${SUP_DIR}/conf.d/*.conf
SUPCONF
fi

python3 - "$SUP_CONF" "$SUP_DIR" "$INSTALL_DIR" "$AGENT_HOME" <<'PY'
import pathlib, re, sys

conf_path = pathlib.Path(sys.argv[1])
sup_dir, install_dir, agent_home = sys.argv[2], sys.argv[3], sys.argv[4]
conf_d = pathlib.Path(sup_dir) / "conf.d"
conf_d.mkdir(parents=True, exist_ok=True)

prog_block = (
    "[program:rb-agent]\n"
    "priority=20\n"
    f"command={install_dir}/start-foreground.sh\n"
    f"directory={install_dir}\n"
    f'environment=HOME="{agent_home}"\n'
    "user=root\n"
    "autostart=true\n"
    "autorestart=true\n"
    "startsecs=3\n"
    "startretries=5\n"
    "stopasgroup=true\n"
    "killasgroup=true\n"
    "stopwaitsecs=10\n"
    f"stdout_logfile={sup_dir}/logs/rb-agent.log\n"
    "stdout_logfile_maxbytes=5MB\n"
    "redirect_stderr=true\n"
)

text = conf_path.read_text(encoding="utf-8")
if re.search(r"(?m)^\[program:rb-agent\]\s*$", text):
    # Replace only [program:rb-agent] section in-place, preserving all other programs
    new_text = re.sub(
        r"(?ms)^\[program:rb-agent\]\s*\n.*?(?=^\[|\Z)",
        prog_block + "\n",
        text,
        count=1,
    )
    conf_path.write_text(new_text, encoding="utf-8")
    rb_conf = conf_d / "rb-agent.conf"
    if rb_conf.exists():
        rb_conf.unlink()
else:
    if "[include]" not in text:
        text = text.rstrip() + f"\n\n[include]\nfiles = {sup_dir}/conf.d/*.conf\n"
        conf_path.write_text(text, encoding="utf-8")
    (conf_d / "rb-agent.conf").write_text(prog_block, encoding="utf-8")
PY

# Keepalive heartbeat script (do not overwrite if already present)
if [[ ! -f "$KA_DIR/heartbeat.js" ]]; then
  cat > "$KA_DIR/heartbeat.js" <<'KAJS'
// 最简单的保活写文件：把当前时间追加一行到 heartbeat.log
const fs = require("node:fs");
const path = require("node:path");

const logFile = path.join(__dirname, "heartbeat.log");
const now = new Date(Date.now() + 8 * 60 * 60 * 1000);
const stamp = now.toISOString().replace("T", " ").slice(0, 19);
const line = `${stamp} +08 保活 (js)\n`;

fs.appendFileSync(logFile, line, "utf-8");
console.log("已写入:", line.trim());
KAJS
fi

# Install the cron-request-watch hook FIRST (blank machines have no hook at all).
# Without it, a cron-request.json written below would never be polled, woken
# or surfaced to chat. Installing the hook needs no chat approval: it only
# writes files under ~/hooks/; chat approval is only needed later, when the
# platform schedule itself is created. The hook definition is written with
# enabled:true because no one is around on a blank machine to dry-run/enable
# it; whether the runtime picks up a hand-written definition file is still
# unverified, so the installer only writes the request after this step and
# the request is verified as consumed in chat afterwards.
if true; then
  # Always create the hook dirs: a blank machine may not have ~/hooks/ at all,
  # and gating on its existence would skip the whole hook install.
  mkdir -p "$HOME/hooks/scripts" "$HOME/hooks/definitions" "$HOME/hooks/state"
  if [[ ! -f "$HOME/hooks/scripts/cron-request-watch.sh" ]]; then
    cat > "$HOME/hooks/scripts/cron-request-watch.sh" <<'CRONREQSH'
#!/usr/bin/env bash
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

REQ="$HOME/hooks/state/cron-request.json"
PENDING="$HOME/hooks/state/cron-request.pending.json"
INVALID="$HOME/hooks/state/cron-request.invalid.json"

# No request file yet: nothing to do.
if [[ ! -f "$REQ" ]]; then
  silent "no cron request"
  exit 0
fi

# A previous request is still awaiting a decision: do not wake again,
# and do not overwrite it. The installer must wait until it is consumed.
if [[ -f "$PENDING" ]]; then
  silent "pending cron request not yet decided"
  exit 0
fi

# Empty file: ignore it.
if [[ ! -s "$REQ" ]]; then
  silent "cron request file empty"
  exit 0
fi

# Dry run must not consume or move anything.
if [[ "${HATCH_HOOK_DRY_RUN:-0}" = "1" ]]; then
  if jq -e . "$REQ" >/dev/null 2>&1; then
    wake "cron-request-dry-run" '{"dry_run":true}'
  else
    wake "cron-request-invalid-dry-run" '{"dry_run":true}'
  fi
  exit 0
fi

# Invalid JSON: move it aside once so it does not wake every poll,
# and wake the worker to report it.
if ! jq -e . "$REQ" >/dev/null 2>&1; then
  mv "$REQ" "$INVALID"
  wake "cron-request-invalid" '{"invalid":true}'
  exit 0
fi

# Valid new request: consume it atomically by moving it to pending.
# The worker reports it to the main agent; the main agent archives
# the pending file only after the user decides.
HASH="$(sha256sum "$REQ" | cut -d' ' -f1)"
mv "$REQ" "$PENDING"
wake "cron-request-new" "{\"hash\":\"$HASH\"}"
CRONREQSH
    chmod +x "$HOME/hooks/scripts/cron-request-watch.sh"
  fi
  if [[ ! -f "$HOME/hooks/definitions/cron-request-watch.json" ]]; then
    NOW_MS="$(date +%s000)"
    cat > "$HOME/hooks/definitions/cron-request-watch.json" <<CRONREQJSON
{
  "version": 1,
  "id": "cron-request-watch",
  "enabled": true,
  "script_path": "~/hooks/scripts/cron-request-watch.sh",
  "prompt": "你被 cron-request-watch hook 唤醒，说明 ~/hooks/state/cron-request.pending.json 里有一份新的定时任务申请（安装脚本写的，不是我写的）。\n\n先原样读出这个 pending 文件，不要编造、不要补全字段。核对 JSON 是否有效、标题、时间/频率、要做的事是否齐全；检查文件里是否含有密码、token、密钥类内容，有则在报告里明确警告，且不要建任务。\n\n把申请内容原样报告给主 agent，由主 agent 在主聊天里向 Riku 展示全文并等他明确点头。只有 Riku 明确同意后，主 agent 才用 cron.add 建任务；不同意、没回话，都不建。\n\n不要自己直接建 cron，也不要自己删 pending 文件。建或不建的决定由主 agent 在聊天里做出，决定后主 agent 负责把 pending 文件归档（同意：cron-request.done-<hash>.json，不同意：cron-request.rejected-<hash>.json），并在当天的记忆文件里记一笔结果。不要在 workspace/goals/*/files/ 或 workspace/your_files/ 下写报告文件。",
  "poll_interval_secs": 60,
  "script_timeout_secs": 120,
  "delivery": {
    "surface": "main"
  },
  "presentation_locale": "zh-CN",
  "created_at_ms": ${NOW_MS},
  "updated_at_ms": ${NOW_MS}
}
CRONREQJSON
  fi
  echo "[muse-install] installed ~/hooks/cron-request-watch (script + definition, 60s poll)"
fi

# Request Muse runtime schedule approval via chat (file-based, async).
# Writes ~/hooks/state/cron-request.json once; the cron-request-watch hook
# installed above (60s poll) surfaces it for approval. Does not wait,
# does not create cron.
# Skipped if a request is already pending, or a keepalive cron already exists.
if [[ ! -f "$HOME/hooks/state/cron-request.json" && ! -f "$HOME/hooks/state/cron-request.pending.json" ]]; then
  if ! ls "$HOME"/workspace/goals/goal/crons/minutely/sandbox-keepalive*.md "$HOME"/workspace/cron.d/minutely/*keepalive*.md >/dev/null 2>&1; then
    mkdir -p "$HOME/hooks/state"
    _PROMPT_TMP="$(mktemp)"
    cat > "$_PROMPT_TMP" <<'CRON_PROMPT'
请帮我实现一个定时写文件保活，JS 版，要求：
1. 写一个 Node.js 脚本 heartbeat.js（零依赖，只用 Node 标准库），每次运行把当前北京时间追加一行到同目录下的 heartbeat.log，格式为 YYYY-MM-DD HH:MM:SS +08 保活，追加写入、不要覆盖原文件，写完在控制台打印已写入的行。
2. 仅使用 Muse 的定时任务（runtime schedule）配置每 1 分钟自动执行一次（无需配置系统 cron），执行命令为：/usr/bin/node /home/hatch/workspace/keepalive/heartbeat.js。
3. JS 代码如下（直接用这份）：

// 最简单的保活写文件：把当前时间追加一行到 heartbeat.log，只保留最近 2 天
const fs = require("node:fs");
const path = require("node:path");

const logFile = path.join(__dirname, "heartbeat.log");
const stampFile = path.join(__dirname, ".last_beat");
const nowMs = Date.now();

// 定时任务和 watchdog 都可能触发本脚本，55 秒内只写一次，避免重复行
try {
  const last = Number(fs.readFileSync(stampFile, "utf-8").trim() || "0");
  if (nowMs - last < 55000) process.exit(0);
} catch {}
fs.writeFileSync(stampFile, String(nowMs));

const now = new Date(nowMs + 8 * 60 * 60 * 1000);
const stamp = now.toISOString().replace("T", " ").slice(0, 19);
const line = `${stamp} +08 保活\n`;

fs.appendFileSync(logFile, line, "utf-8");

// 只保留最近 2 天（48 小时）的日志，删除更早的行
const cutoffMs = nowMs - 2 * 24 * 60 * 60 * 1000;
const lines = fs.readFileSync(logFile, "utf-8").split("\n").filter(Boolean);
const kept = lines.filter((entry) => {
  const entryMs = Date.parse(`${entry.slice(0, 19).replace(" ", "T")}+08:00`);
  return Number.isNaN(entryMs) || entryMs >= cutoffMs;
});
if (kept.length !== lines.length) {
  fs.writeFileSync(logFile, `${kept.join("\n")}\n`, "utf-8");
}

console.log("已写入:", line.trim());

4. 手动测试：node /home/hatch/workspace/keepalive/heartbeat.js，然后 tail -5 ~/workspace/keepalive/heartbeat.log，应看到新追加的一行。
CRON_PROMPT
    if command -v jq >/dev/null 2>&1; then
      jq -n --arg title "沙盒保活：JS 版定时写文件" --arg schedule "每 1 分钟" --arg task "$(cat "$_PROMPT_TMP")" '{title: $title, schedule: $schedule, task: $task}' > "$HOME/hooks/state/cron-request.json"
    fi
    rm -f "$_PROMPT_TMP"
  fi
fi

# Idempotent launcher via supervisord (cleans up legacy unmanaged embed_node_cli.js, never kills unrelated programs)
cat > "$INSTALL_DIR/run-agent.sh" <<RUN
#!/usr/bin/env bash
set -euo pipefail
SUP="${SUP_DIR}"
SUPD="\$SUP/bin/supervisord"
SUPC="\$SUP/bin/supervisorctl"
SUP_CONF="\$SUP/supervisord.conf"

# Kill any legacy unmanaged embed_node_cli.js (not owned by supervisord)
SUP_RB_PID=""
if pgrep -f "supervisord -c \$SUP_CONF" >/dev/null 2>&1; then
  SUP_RB_PID="\$("\$SUPC" -c "\$SUP_CONF" pid rb-agent 2>/dev/null || true)"
fi
for p in \$(pgrep -f "embed_node_cli\.js" 2>/dev/null || true); do
  if [[ -n "\$SUP_RB_PID" && "\$p" == "\$SUP_RB_PID" ]]; then
    continue
  fi
  kill "\$p" 2>/dev/null || true
done

if ! pgrep -f "supervisord -c \$SUP_CONF" >/dev/null 2>&1; then
  rm -f "\$SUP/supervisor.sock" "\$SUP/supervisord.pid"
  "\$SUPD" -c "\$SUP_CONF"
  sleep 2
else
  "\$SUPC" -c "\$SUP_CONF" reread >/dev/null 2>&1 || true
  "\$SUPC" -c "\$SUP_CONF" update >/dev/null 2>&1 || true
fi
"\$SUPC" -c "\$SUP_CONF" start rb-agent >/dev/null 2>&1 || true
sleep 2
"\$SUPC" -c "\$SUP_CONF" status rb-agent
RUN
chmod +x "$INSTALL_DIR/run-agent.sh"

# Install ~/hooks/ watchdog (blank machines may not have ~/hooks/ yet, so
# create the dirs first instead of gating on their existence).
if [[ "$INSTALL_HOOK" = "1" ]]; then
  mkdir -p /home/hatch/hooks/definitions /home/hatch/hooks/scripts
  write_watch_script() {
    local target="$1"
    cat > "$target" <<HOOKSH
#!/usr/bin/env bash
set -euo pipefail
source "\$HATCH_HOOK_RUNTIME"

SUP="${SUP_DIR}"
SUPD="\$SUP/bin/supervisord"
SUPC="\$SUP/bin/supervisorctl"
SUP_CONF="\$SUP/supervisord.conf"
KA_DIR="${KA_DIR}"

healthy() {
  pgrep -f "supervisord -c \$SUP_CONF" >/dev/null 2>&1 || return 1
  local st
  st="\$("\$SUPC" -c "\$SUP_CONF" status 2>/dev/null || true)"
  [ -n "\$st" ] || return 1
  ! echo "\$st" | grep -qv "RUNNING" || return 1
  # Require a socket fd on rb-agent after a 60s startup grace period
  local pid etime
  pid="\$("\$SUPC" -c "\$SUP_CONF" pid rb-agent 2>/dev/null || true)"
  [ -n "\$pid" ] && [ "\$pid" != "0" ] || return 1
  etime="\$(ps -o etimes= -p "\$pid" 2>/dev/null | tr -d ' ')"
  if [ -n "\$etime" ] && [ "\$etime" -lt 60 ]; then
    return 0
  fi
  ls -l "/proc/\$pid/fd" 2>/dev/null | grep -q socket
}

if healthy; then
  # Keepalive schedule is now requested via ~/hooks/state/cron-request.json
  # during install; no wake here, to avoid a duplicate request.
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
"\$SUPC" -c "\$SUP_CONF" restart rb-agent >/dev/null 2>&1 || "\$SUPC" -c "\$SUP_CONF" start all >/dev/null 2>&1 || true
sleep 3

if healthy; then
  silent "all supervisord programs recovered"
else
  wake "supervisord-recovery-failed" '{"restarted":false}'
fi
HOOKSH
    chmod +x "$target"
  }

  write_watch_script /home/hatch/hooks/scripts/rb-agent-watch.sh

  # Check if Hatch runtime already has an active rb-agent/supervisord hook in poll-schedule
  ACTIVE_SCRIPT="$(python3 - <<'PY'
import json, pathlib
ps = pathlib.Path("/home/hatch/hooks/runtime/poll-schedule")
defs = pathlib.Path("/home/hatch/hooks/definitions")
if ps.exists():
    for f in sorted(ps.glob("*.json")):
        df = defs / f.name
        if not df.exists():
            continue
        try:
            d = json.loads(df.read_text(encoding="utf-8"))
        except Exception:
            continue
        if d.get("enabled") and any(k in d.get("id", "") for k in ("rb-agent", "supervisord")):
            sp = d.get("script_path", "")
            if sp.startswith("~/"):
                sp = "/home/hatch/" + sp[2:]
            print(sp)
            break
PY
)"

  if [[ -n "$ACTIVE_SCRIPT" ]]; then
    if [[ "$ACTIVE_SCRIPT" != "/home/hatch/hooks/scripts/rb-agent-watch.sh" ]]; then
      write_watch_script "$ACTIVE_SCRIPT"
    fi
    echo "[muse-install] updated active hook script: $ACTIVE_SCRIPT"
  else
    if [[ ! -f /home/hatch/hooks/definitions/rb-agent-watch.json ]]; then
      NOW_MS="$(date +%s000)"
      cat > /home/hatch/hooks/definitions/rb-agent-watch.json <<HOOKJSON
{
  "version": 1,
  "id": "rb-agent-watch",
  "enabled": true,
  "script_path": "~/hooks/scripts/rb-agent-watch.sh",
  "prompt": "说明 rb-agent 在 muse 沙箱中未运行且自动拉起失败，请检查 supervisord 状态和 /home/hatch/workspace/supervisor/logs/。（保活定时任务不再经此 hook 触发，安装时已通过 ~/hooks/state/cron-request.json 走聊天审批。）",
  "poll_interval_secs": 15,
  "script_timeout_secs": 120,
  "delivery": {
    "surface": "main"
  },
  "presentation_locale": "zh-CN",
  "created_at_ms": ${NOW_MS},
  "updated_at_ms": ${NOW_MS}
}
HOOKJSON
    fi
    echo "[muse-install] installed ~/hooks/definitions/rb-agent-watch.json (with delivery + timestamps)"
  fi
fi

if [[ "$START_NOW" = "1" ]]; then
  "$INSTALL_DIR/run-agent.sh"
fi
