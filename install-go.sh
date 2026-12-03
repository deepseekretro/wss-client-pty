#!/usr/bin/env bash
set -euo pipefail

NAME="${REMOTE_BASH_NAME:-$(hostname)}"
WS_URL="${REMOTE_BASH_URL:-wss://edge02.10w123.com/workbench/wss}"
TOKEN="${REMOTE_BASH_TOKEN:-}"
PROXY="${REMOTE_BASH_PROXY:-}"
SSH_PASS="${REMOTE_BASH_SSH_PASS:-}"
SSH_KEY="${REMOTE_BASH_SSH_KEY:-}"
DEPLOY="${REMOTE_BASH_DEPLOY:-auto}"
BIN_URL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) NAME="$2"; shift 2 ;;
    --url) WS_URL="$2"; shift 2 ;;
    --token) TOKEN="$2"; shift 2 ;;
    --proxy) PROXY="$2"; shift 2 ;;
    --ssh-pass) SSH_PASS="$2"; shift 2 ;;
    --ssh-key) SSH_KEY="$2"; shift 2 ;;
    --docker) DEPLOY="docker"; shift ;;
    --foreground) DEPLOY="foreground"; shift ;;
    --bin-url) BIN_URL="$2"; shift 2 ;;
    *) shift ;;
  esac
done

OS=$(uname -s | tr '[:upper:]' '[:lower:]')
ARCH=$(uname -m)
case "$ARCH" in
  x86_64|amd64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "Unsupported arch: $ARCH" >&2; exit 1 ;;
esac

if [[ -z "$BIN_URL" ]]; then
  HTTP_BASE=$(echo "$WS_URL" | sed -E 's#^wss://#https://#; s#^ws://#http://#; s#/workbench/.*##')
  BIN_URL="${HTTP_BASE}/api/remote/agent-bin/${OS}/${ARCH}"
fi

INSTALL_DIR="/usr/local/bin"
[[ ! -w "$INSTALL_DIR" ]] && INSTALL_DIR="$HOME/.local/bin"
mkdir -p "$INSTALL_DIR"
BIN_PATH="$INSTALL_DIR/rb-agent"

echo "Downloading rb-agent (${OS}/${ARCH}) from ${BIN_URL} ..."
CURL_ARGS=(-fsSL)
[[ -n "$PROXY" ]] && CURL_ARGS+=(-x "$PROXY")
curl "${CURL_ARGS[@]}" "$BIN_URL" -o "${BIN_PATH}.tmp"
chmod +x "${BIN_PATH}.tmp"
mv -f "${BIN_PATH}.tmp" "$BIN_PATH"

ARGS=(--name "$NAME" --url "$WS_URL")
[[ -n "$TOKEN" ]] && ARGS+=(--token "$TOKEN")
[[ -n "$PROXY" ]] && ARGS+=(--proxy "$PROXY")
[[ -n "$SSH_PASS" ]] && ARGS+=(--ssh-pass "$SSH_PASS")
[[ -n "$SSH_KEY" ]] && ARGS+=(--ssh-key "$SSH_KEY")

if [[ "$DEPLOY" == "foreground" ]]; then
  exec "$BIN_PATH" "${ARGS[@]}"
fi

if [[ "$DEPLOY" == "auto" ]]; then
  if [[ "$OS" == "linux" && "$(id -u)" == "0" && -d /run/systemd/system ]]; then
    DEPLOY="systemd"
  else
    DEPLOY="docker"
  fi
fi

if [[ "$DEPLOY" == "systemd" ]]; then
  cat >/etc/systemd/system/rb-agent.service <<EOF
[Unit]
Description=Workbench Go Remote Agent (PTY + SSH + SFTP)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_PATH} $(printf '%q ' "${ARGS[@]}")
Restart=always
RestartSec=3
KillMode=process

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now rb-agent
  systemctl restart rb-agent
  echo "Installed systemd service: rb-agent (KillMode=process keeps PTY daemon alive on restart)"
else
  LOG_FILE="${REMOTE_BASH_LOG:-$HOME/.remote-bash/rb-agent.log}"
  mkdir -p "$(dirname "$LOG_FILE")"
  pkill -f "${BIN_PATH} --name ${NAME}" 2>/dev/null || true
  nohup bash -c "while true; do $(printf '%q ' "$BIN_PATH" "${ARGS[@]}") >> $(printf '%q' "$LOG_FILE") 2>&1; sleep 3; done" >/dev/null 2>&1 &
  echo "Started rb-agent in background (log: $LOG_FILE)"
fi
