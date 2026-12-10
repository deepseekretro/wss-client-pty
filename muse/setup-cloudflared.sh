#!/usr/bin/env bash
# Hatch 沙箱 cloudflared 通用环境诊断 + 无 systemd 自动安装配置脚本
# 自动探测：
#   1. 沙箱 DNS 是否支持 SRV（决定是否启用 dns-stub.py + resolv.fixed）
#   2. 直连 CF edge:7844 是否被拦截（决定是否启用 relay.py）
#   3. egress 代理 IPv4/IPv6 对 7844 的 CONNECT + TLS 1.3 透传能力
# 安装结果完全对齐 muse-01（零自定义 systemd unit，~/workspace/cloudflared/run-tunnel.sh + ~/hooks 守护）
#
# 用法：
#   bash setup-cloudflared.sh --diagnose
#   bash setup-cloudflared.sh --origin http://127.0.0.1:4321 --public-url https://example.com/
#   bash setup-cloudflared.sh --origin http://127.0.0.1:8080 --install-hook

set -euo pipefail

CF_DIR="/home/hatch/workspace/cloudflared"
CFG_DIR="$CF_DIR/config"
BIN_PATH="$CF_DIR/bin/cloudflared"
ORIGIN_URL="http://127.0.0.1:8080"
PUBLIC_URL=""
TUNNEL_TOKEN="${CF_TUNNEL_TOKEN:-}"
DO_LOGIN=0
TUNNEL_NAME=""
HOSTNAME_FQDN=""
DIAGNOSE_ONLY=0
INSTALL_KEEPALIVE=1
START_NOW=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --diagnose)     DIAGNOSE_ONLY=1; shift ;;
    --origin)       ORIGIN_URL="$2"; shift 2 ;;
    --public-url)   PUBLIC_URL="$2"; shift 2 ;;
    --token)        TUNNEL_TOKEN="$2"; shift 2 ;;
    --login)        DO_LOGIN=1; shift ;;
    --tunnel-name)  TUNNEL_NAME="$2"; shift 2 ;;
    --hostname)     HOSTNAME_FQDN="$2"; shift 2 ;;
    --cf-dir)       CF_DIR="$2"; CFG_DIR="$CF_DIR/config"; BIN_PATH="$CF_DIR/bin/cloudflared"; shift 2 ;;
    --install-hook) INSTALL_KEEPALIVE=1; shift ;;
    --no-keepalive) INSTALL_KEEPALIVE=0; shift ;;
    --start)        START_NOW=1; shift ;;
    -h|--help)
      sed -n '2,15p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

log() { printf '[cf-setup] %s\n' "$*"; }

# ---------- 1. 环境诊断 ----------
diagnose() {
  python3 - <<'PY'
import json, os, socket, ssl, subprocess, urllib.request

result = {
    "dns_srv_ok": False,
    "proxy_v4": "",
    "proxy_v6": "",
    "proxy_v4_7844_ok": False,
    "proxy_v6_7844_ok": False,
    "direct_7844_tls_ok": False,
    "best_proxy": "",
    "need_dns_stub": True,
    "need_relay": True,
    "sample_edge_ip": "198.41.192.227",
    "keepalive_hook_ok": False,
    "keepalive_fast_link_ok": False,
    "keepalive_vm_log_ok": False,
}

# 0. Check keepalive setup:
#    Method 1: 60s hooks watchdog
#    Method 2: fast rb-agent-watch linkage
#    Method 3: vm-keepalive/keepalive.js (periodic write-log to keep VM awake, like muse-01)
hook_def = "/home/hatch/hooks/definitions/cloudflared-watch.json"
hook_sh = "/home/hatch/hooks/scripts/cloudflared-watch.sh"
if os.path.isfile(hook_def) and os.path.isfile(hook_sh):
    result["keepalive_hook_ok"] = True
elif os.path.isfile("/home/hatch/hooks/definitions/muse-stack-watchdog.json"):
    result["keepalive_hook_ok"] = True

for p in ("/home/hatch/hooks/scripts/rb-agent-watch.sh", "/home/hatch/hooks/scripts/muse-01-watchdog.sh"):
    if os.path.isfile(p):
        try:
            txt = open(p).read()
            if "cloudflared-watch.sh" in txt or "muse-stack-watchdog.sh" in txt:
                result["keepalive_fast_link_ok"] = True
        except Exception:
            pass

if os.path.isfile("/home/hatch/workspace/vm-keepalive/keepalive.js"):
    result["keepalive_vm_log_ok"] = True

# 1. Read hatch-egress-proxy from /etc/hosts
try:
    with open("/etc/hosts") as f:
        for line in f:
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            if len(parts) >= 2 and "hatch-egress-proxy" in parts[1:]:
                ip = parts[0]
                if ":" in ip and not result["proxy_v6"]:
                    result["proxy_v6"] = ip
                elif ":" not in ip and not result["proxy_v4"]:
                    result["proxy_v4"] = ip
except Exception:
    pass

# 2. Test SRV lookup via system DNS
try:
    out = subprocess.check_output(
        ["dig", "+time=2", "+tries=1", "+short", "SRV", "_v2-origintunneld._tcp.argotunnel.com"],
        stderr=subprocess.DEVNULL, timeout=5
    ).decode().strip()
    if "argotunnel.com" in out:
        result["dns_srv_ok"] = True
except Exception:
    pass

# 3. Test direct TLS to CF edge:7844
try:
    s = socket.create_connection((result["sample_edge_ip"], 7844), timeout=4)
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ss = ctx.wrap_socket(s, server_hostname="region1.v2.argotunnel.com")
    if ss.version():
        result["direct_7844_tls_ok"] = True
    ss.close()
except Exception:
    pass

# 4. Test proxy CONNECT + TLS to CF edge:7844 on IPv4 & IPv6
def test_proxy(host):
    if not host:
        return False
    try:
        fam = socket.AF_INET6 if ":" in host else socket.AF_INET
        s = socket.socket(fam, socket.SOCK_STREAM)
        s.settimeout(5)
        s.connect((host, 3128))
        target = f"{result['sample_edge_ip']}:7844"
        s.sendall(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n".encode())
        resp = s.recv(4096)
        if b"200" not in resp.splitlines()[0]:
            s.close()
            return False
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ss = ctx.wrap_socket(s, server_hostname="region1.v2.argotunnel.com")
        ok = bool(ss.version())
        ss.close()
        return ok
    except Exception:
        return False

result["proxy_v4_7844_ok"] = test_proxy(result["proxy_v4"])
result["proxy_v6_7844_ok"] = test_proxy(result["proxy_v6"])

if result["proxy_v4_7844_ok"]:
    result["best_proxy"] = f"http://{result['proxy_v4']}:3128"
elif result["proxy_v6_7844_ok"]:
    result["best_proxy"] = f"http://[{result['proxy_v6']}]:3128"
elif result["proxy_v4"]:
    result["best_proxy"] = f"http://{result['proxy_v4']}:3128"

result["need_dns_stub"] = not result["dns_srv_ok"]
result["need_relay"] = not result["direct_7844_tls_ok"]

print(json.dumps(result))
PY
}

DIAG_JSON="$(diagnose)"
eval "$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
for k, v in d.items():
    if isinstance(v, bool):
        print(f"DIAG_{k.upper()}={1 if v else 0}")
    else:
        print(f"DIAG_{k.upper()}={v!r}")
' "$DIAG_JSON")"

echo "================ Hatch cloudflared 环境诊断 ================"
printf "  DNS SRV 查询       : %s\n" "$([ "$DIAG_DNS_SRV_OK" = 1 ] && echo 'OK (无需 dns-stub)' || echo 'FAIL (需要 dns-stub.py + resolv.fixed)')"
printf "  直连 edge:7844 TLS : %s\n" "$([ "$DIAG_DIRECT_7844_TLS_OK" = 1 ] && echo 'OK (无需 relay)' || echo 'BLOCKED (需要 relay.py)')"
printf "  IPv4 代理 (%s) : %s\n" "${DIAG_PROXY_V4:-none}" "$([ "$DIAG_PROXY_V4_7844_OK" = 1 ] && echo 'OK (7844 透传)' || echo 'FAIL')"
printf "  IPv6 代理 (%s) : %s\n" "${DIAG_PROXY_V6:-none}" "$([ "$DIAG_PROXY_V6_7844_OK" = 1 ] && echo 'OK (7844 透传)' || echo 'FAIL')"
printf "  推荐模式           : %s\n" "$([ "$DIAG_NEED_DNS_STUB" = 0 ] && [ "$DIAG_NEED_RELAY" = 0 ] && echo 'muse-01 精简模式 (hosts.fixed 直连)' || echo 'muse-02 兼容模式 (dns-stub + relay)')"
printf "  选用代理           : %s\n" "${DIAG_BEST_PROXY:-none}"
printf "  保活方式1 (Hook)   : %s\n" "$([ "$DIAG_KEEPALIVE_HOOK_OK" = 1 ] && echo 'OK (已配置)' || echo 'MISSING (安装时将自动补齐)')"
printf "  保活方式2 (快联动) : %s\n" "$([ "$DIAG_KEEPALIVE_FAST_LINK_OK" = 1 ] && echo 'OK (已配置)' || echo 'MISSING (安装时将自动补齐)')"
printf "  VM 保活 (写日志)   : %s\n" "$([ "$DIAG_KEEPALIVE_VM_LOG_OK" = 1 ] && echo 'OK (已配置 vm-keepalive/keepalive.js)' || echo 'MISSING (安装时将自动补齐)')"
echo "============================================================"

if [[ "$DIAGNOSE_ONLY" = "1" ]]; then
  exit 0
fi

# ---------- 2. 安装 cloudflared 二进制（如缺失） ----------
mkdir -p "$CF_DIR/bin" "$CFG_DIR"

# 若传入 --token（Cloudflare Dashboard 复制的 Tunnel Token），自动解码生成 credentials.json + config.yml
if [[ -n "$TUNNEL_TOKEN" ]]; then
  python3 - "$TUNNEL_TOKEN" "$CFG_DIR" "$ORIGIN_URL" <<'PY'
import base64, json, os, sys
token, cfg_dir, origin = sys.argv[1].strip(), sys.argv[2], sys.argv[3]
pad = "=" * ((4 - len(token) % 4) % 4)
raw = json.loads(base64.b64decode(token + pad).decode("utf-8"))
acct = raw.get("a") or raw.get("AccountTag")
tid  = raw.get("t") or raw.get("TunnelID")
sec  = raw.get("s") or raw.get("TunnelSecret")
if not (acct and tid and sec):
    raise SystemExit("ERROR: invalid Cloudflare tunnel token (missing a/t/s)")
cred_path = os.path.join(cfg_dir, "credentials.json")
with open(cred_path, "w") as f:
    json.dump({"AccountTag": acct, "TunnelSecret": sec, "TunnelID": tid}, f)
os.chmod(cred_path, 0o600)
cfg_path = os.path.join(cfg_dir, "config.yml")
with open(cfg_path, "w") as f:
    f.write(f"tunnel: {tid}\ncredentials-file: {cred_path}\ningress:\n  - service: {origin}\n")
os.chmod(cfg_path, 0o644)
print(f"[cf-setup] auto-configured tunnel={tid} -> origin={origin}")
PY
fi
if [[ ! -x "$BIN_PATH" ]]; then
  if command -v cloudflared >/dev/null 2>&1; then
    cp "$(command -v cloudflared)" "$BIN_PATH"
    chmod +x "$BIN_PATH"
    log "copied system cloudflared -> $BIN_PATH"
  else
    log "downloading cloudflared linux-amd64 via ${DIAG_BEST_PROXY:-direct}..."
    PROXY_ARG=()
    [[ -n "$DIAG_BEST_PROXY" ]] && PROXY_ARG=(--proxy "$DIAG_BEST_PROXY")
    curl -fsSL "${PROXY_ARG[@]}" \
      "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64" \
      -o "$BIN_PATH.tmp"
    chmod +x "$BIN_PATH.tmp"
    mv -f "$BIN_PATH.tmp" "$BIN_PATH"
    log "installed $("$BIN_PATH" --version)"
  fi
else
  log "cloudflared binary already exists: $("$BIN_PATH" --version)"
fi

# 若指定 --login（或无 --token 且本地无 credentials.json 时自动进入浏览器授权），
# 执行 cloudflared tunnel login 输出授权链接，授权后自动创建隧道、绑定 DNS、生成 config.yml
if [[ "$DO_LOGIN" = "1" || ( -z "$TUNNEL_TOKEN" && ! -f "$CFG_DIR/credentials.json" && -n "$HOSTNAME_FQDN" ) ]]; then
  TUNNEL_NAME="${TUNNEL_NAME:-${HOSTNAME_FQDN%%.*}}"
  TUNNEL_NAME="${TUNNEL_NAME:-$(hostname)-tunnel}"
  CERT_PATH="$CFG_DIR/cert.pem"
  PROXY_ENV=()
  if [[ -n "$DIAG_BEST_PROXY" ]]; then
    PROXY_ENV=(env HTTPS_PROXY="$DIAG_BEST_PROXY" HTTP_PROXY="$DIAG_BEST_PROXY" https_proxy="$DIAG_BEST_PROXY" http_proxy="$DIAG_BEST_PROXY" NO_PROXY="localhost,127.0.0.1,::1")
  fi

  if [[ ! -f "$CERT_PATH" ]]; then
    for cand in "$HOME/.cloudflared/cert.pem" "/home/hatch/.cloudflared/cert.pem" "/root/.cloudflared/cert.pem"; do
      if [[ -f "$cand" ]]; then
        cp -f "$cand" "$CERT_PATH"
        chmod 600 "$CERT_PATH"
        log "imported existing origin cert from $cand -> $CERT_PATH"
        break
      fi
    done
  fi
  if [[ ! -f "$CERT_PATH" ]]; then
    log "请在浏览器打开下面打印的 Cloudflare 授权链接并完成授权..."
    "${PROXY_ENV[@]}" "$BIN_PATH" tunnel login
    for cand in "$HOME/.cloudflared/cert.pem" "/home/hatch/.cloudflared/cert.pem" "/root/.cloudflared/cert.pem"; do
      if [[ -f "$cand" ]]; then
        cp -f "$cand" "$CERT_PATH"
        break
      fi
    done
    chmod 600 "$CERT_PATH"
  else
    log "reusing existing origin cert: $CERT_PATH"
  fi

  API_PROXY="${DIAG_BEST_PROXY:-}"
  grep -q "hatch-egress-proxy" /etc/hosts 2>/dev/null && API_PROXY="http://hatch-egress-proxy:3128"
  log "creating tunnel '$TUNNEL_NAME' via Cloudflare API (over proxy ${API_PROXY:-direct})..."
  python3 - "$CERT_PATH" "$CFG_DIR" "$TUNNEL_NAME" "$HOSTNAME_FQDN" "$ORIGIN_URL" "$API_PROXY" <<'PY'
import base64, json, os, re, secrets, subprocess, sys, urllib.parse

cert_path, cfg_dir, tname, fqdn, origin, proxy = sys.argv[1:7]
txt = open(cert_path).read()
m = re.search(r"BEGIN ARGO TUNNEL TOKEN-----\s*(.*?)\s*-----END", txt, re.S)
if not m:
    raise SystemExit("ERROR: invalid cert.pem (no ARGO TUNNEL TOKEN block)")
cert = json.loads(base64.b64decode(m.group(1)).decode())
acct, zone, token = cert["accountID"], cert["zoneID"], cert["apiToken"]

def cf_api(method, path, payload=None):
    url = f"https://api.cloudflare.com/client/v4{path}"
    cmd = ["curl", "-sS", "--max-time", "30", "--retry", "2", "-X", method,
           "-H", f"Authorization: Bearer {token}",
           "-H", "Content-Type: application/json"]
    if proxy:
        cmd += ["--proxy", proxy]
    if payload is not None:
        cmd += ["-d", json.dumps(payload)]
    cmd.append(url)
    out = subprocess.check_output(cmd, timeout=70).decode("utf-8", "ignore")
    res = json.loads(out)
    if not res.get("success"):
        raise RuntimeError(f"CF API error {path}: {out}")
    return res

secret_b64 = base64.b64encode(secrets.token_bytes(32)).decode()
tid = None
for suffix in ("", "-" + secrets.token_hex(2), "-" + secrets.token_hex(3)):
    cand_name = f"{tname}{suffix}"
    try:
        res = cf_api("POST", f"/accounts/{acct}/cfd_tunnel", {
            "name": cand_name,
            "tunnel_secret": secret_b64,
            "config_src": "local",
        })
        if res.get("success"):
            tid = res["result"]["id"]
            print(f"[cf-setup] created tunnel name={cand_name} id={tid}")
            break
    except RuntimeError as e:
        if "already have a tunnel with this name" in str(e):
            continue
        raise

if not tid:
    raise SystemExit("ERROR: failed to create tunnel")

cred_path = os.path.join(cfg_dir, "credentials.json")
with open(cred_path, "w") as f:
    json.dump({"AccountTag": acct, "TunnelSecret": secret_b64, "TunnelID": tid}, f)
os.chmod(cred_path, 0o600)

if fqdn:
    target = f"{tid}.cfargotunnel.com"
    q = urllib.parse.urlencode({"name": fqdn})
    existing = cf_api("GET", f"/zones/{zone}/dns_records?{q}").get("result") or []
    rec_body = {"type": "CNAME", "name": fqdn, "content": target, "proxied": True, "ttl": 1}
    if existing:
        rid = existing[0]["id"]
        cf_api("PUT", f"/zones/{zone}/dns_records/{rid}", rec_body)
        print(f"[cf-setup] updated DNS CNAME {fqdn} -> {target}")
    else:
        cf_api("POST", f"/zones/{zone}/dns_records", rec_body)
        print(f"[cf-setup] created DNS CNAME {fqdn} -> {target}")

cfg_path = os.path.join(cfg_dir, "config.yml")
with open(cfg_path, "w") as f:
    if fqdn:
        f.write(f"tunnel: {tid}\ncredentials-file: {cred_path}\ningress:\n  - hostname: {fqdn}\n    service: {origin}\n  - service: http_status:404\n")
    else:
        f.write(f"tunnel: {tid}\ncredentials-file: {cred_path}\ningress:\n  - service: {origin}\n")
os.chmod(cfg_path, 0o644)
print(f"[cf-setup] auto-configured tunnel={tid} -> origin={origin}")
PY
  [[ -n "$HOSTNAME_FQDN" && -z "$PUBLIC_URL" ]] && PUBLIC_URL="https://$HOSTNAME_FQDN/"
fi

# ---------- 3. 按需写入 dns-stub.py ----------
if [[ "$DIAG_NEED_DNS_STUB" = "1" ]]; then
  cat > "$CF_DIR/dns-stub.py" <<'PY'
#!/usr/bin/env python3
"""Minimal TCP+UDP DNS stub on 127.0.0.1:53 answering SRV for argotunnel.com."""
import socket, struct, threading

SRV_RECORDS = [
    (1, 1, 7844, "region1.v2.argotunnel.com"),
    (2, 1, 7844, "region2.v2.argotunnel.com"),
]

def encode_name(name):
    out = b""
    for label in name.strip(".").split("."):
        b = label.encode("ascii")
        out += bytes([len(b)]) + b
    return out + b"\x00"

def parse_qname(data, offset):
    labels = []
    while offset < len(data):
        ln = data[offset]
        offset += 1
        if ln == 0:
            break
        labels.append(data[offset:offset+ln].decode("ascii", "ignore"))
        offset += ln
    return ".".join(labels).lower(), offset

def build_response(req):
    if len(req) < 12:
        return b""
    tid = req[:2]
    qname, off = parse_qname(req, 12)
    if off + 4 > len(req):
        return b""
    qtype, qclass = struct.unpack("!HH", req[off:off+4])
    question = req[12:off+4]
    answers = b""
    ancount = 0
    if qtype == 33 and qname == "_v2-origintunneld._tcp.argotunnel.com":
        for prio, weight, port, target in SRV_RECORDS:
            rdata = struct.pack("!HHH", prio, weight, port) + encode_name(target)
            answers += b"\xc0\x0c" + struct.pack("!HHIH", 33, 1, 60, len(rdata)) + rdata
            ancount += 1
    header = tid + struct.pack("!HHHHH", 0x8180, 1, ancount, 0, 0)
    return header + question + answers

def handle_tcp(conn):
    try:
        conn.settimeout(5)
        hdr = conn.recv(2)
        if len(hdr) < 2:
            return
        ln = struct.unpack("!H", hdr)[0]
        req = b""
        while len(req) < ln:
            chunk = conn.recv(ln - len(req))
            if not chunk:
                break
            req += chunk
        resp = build_response(req)
        if resp:
            conn.sendall(struct.pack("!H", len(resp)) + resp)
    finally:
        conn.close()

def serve_tcp():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 53))
    s.listen(64)
    while True:
        c, _ = s.accept()
        threading.Thread(target=handle_tcp, args=(c,), daemon=True).start()

def serve_udp():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 53))
    while True:
        req, addr = s.recvfrom(4096)
        resp = build_response(req)
        if resp:
            s.sendto(resp, addr)

if __name__ == "__main__":
    threading.Thread(target=serve_udp, daemon=True).start()
    serve_tcp()
PY
  chmod +x "$CF_DIR/dns-stub.py"
  log "wrote $CF_DIR/dns-stub.py"
fi

# ---------- 4. 按需写入 relay.py ----------
if [[ "$DIAG_NEED_RELAY" = "1" ]]; then
  RELAY_PRIMARY="$(python3 -c 'import urllib.parse,sys; u=urllib.parse.urlparse(sys.argv[1]); print(u.hostname or "198.19.0.1")' "${DIAG_BEST_PROXY:-http://198.19.0.1:3128}")"
  cat > "$CF_DIR/relay.py" <<PY
#!/usr/bin/env python3
"""TCP relay: 127.0.0.x:7844 -> hatch egress proxy CONNECT -> CF edge:7844."""
import json, os, socket, threading

CF_DIR = "$CF_DIR"
MAP_FILE = os.path.join(CF_DIR, "edge-map.json")
PROXY_HOSTS = [h for h in dict.fromkeys(["$RELAY_PRIMARY", "${DIAG_PROXY_V6:-}", "${DIAG_PROXY_V4:-198.19.0.1}"]) if h]
PROXY_PORT = 3128

def pipe(src, dst):
    try:
        while True:
            data = src.recv(32768)
            if not data:
                break
            dst.sendall(data)
    except Exception:
        pass
    finally:
        try: dst.shutdown(socket.SHUT_WR)
        except Exception: pass

def connect_via_proxy(edge_ip):
    for host in PROXY_HOSTS:
        up = None
        try:
            fam = socket.AF_INET6 if ":" in host else socket.AF_INET
            up = socket.socket(fam, socket.SOCK_STREAM)
            up.settimeout(3)
            up.connect((host, PROXY_PORT))
            up.sendall(f"CONNECT {edge_ip}:7844 HTTP/1.1\r\nHost: {edge_ip}:7844\r\n\r\n".encode())
            resp = up.recv(4096)
            if resp and b"200" in resp.splitlines()[0]:
                up.settimeout(None)
                return up
        except Exception:
            pass
        if up:
            try: up.close()
            except Exception: pass
    return None

def handle(client, edge_ip):
    up = None
    try:
        up = connect_via_proxy(edge_ip)
        if not up:
            client.close(); return
        t1 = threading.Thread(target=pipe, args=(client, up), daemon=True)
        t2 = threading.Thread(target=pipe, args=(up, client), daemon=True)
        t1.start(); t2.start(); t1.join(); t2.join()
    except Exception:
        pass
    finally:
        for s in (client, up):
            if s:
                try: s.close()
                except Exception: pass

def listen_one(local_ip, edge_ip):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((local_ip, 7844))
    s.listen(64)
    while True:
        c, _ = s.accept()
        threading.Thread(target=handle, args=(c, edge_ip), daemon=True).start()

if __name__ == "__main__":
    with open(MAP_FILE) as f:
        mapping = json.load(f)
    threads = []
    for lip, eip in mapping.items():
        t = threading.Thread(target=listen_one, args=(lip, eip), daemon=True)
        t.start()
        threads.append(t)
    for t in threads:
        t.join()
PY
  chmod +x "$CF_DIR/relay.py"
  log "wrote $CF_DIR/relay.py (proxy=${DIAG_PROXY_V4:-198.19.0.1}:3128)"
fi

# ---------- 5. 写入统一入口 run-tunnel.sh（对齐 muse-01） ----------
cat > "$CF_DIR/run-tunnel.sh" <<EOF
#!/bin/sh
# Auto-generated by setup-cloudflared.sh (aligned with muse-01, no systemd).
set -eu
CF="$CF_DIR"
CFG="\$CF/config"
LOG="\$CFG/cloudflared.log"
PROXY="${DIAG_BEST_PROXY:-http://198.19.0.1:3128}"
NEED_DNS_STUB=$DIAG_NEED_DNS_STUB
NEED_RELAY=$DIAG_NEED_RELAY

if [ ! -f "\$CFG/credentials.json" ]; then
  echo "tunnel: no credentials file (\$CFG/credentials.json), skipping"
  exit 0
fi

# 1. DoH refresh real 198.41.x edge IPs
python3 - "\$CF" "\$PROXY" "\$NEED_RELAY" <<'PY'
import json, os, sys, urllib.request
cf, proxy, need_relay = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({"https": proxy, "http": proxy}))

def doh(name):
    req = urllib.request.Request(
        f"https://cloudflare-dns.com/dns-query?name={name}&type=A",
        headers={"Accept": "application/dns-json"},
    )
    with opener.open(req, timeout=8) as r:
        data = json.loads(r.read().decode())
    return [a["data"] for a in data.get("Answer", []) if a.get("type") == 1 and a["data"].startswith("198.41.")]

try:
    r1 = doh("region1.v2.argotunnel.com")[:4]
    r2 = doh("region2.v2.argotunnel.com")[:4]
    if not r1 or not r2:
        raise RuntimeError("empty DoH answer")
    with open("/etc/hosts") as f:
        base = f.read()
    lines = [base.rstrip(), "# cloudflared edge overrides"]
    if need_relay:
        mapping = {}
        idx = 11
        for ip in r1:
            lip = f"127.0.0.{idx}"; idx += 1
            mapping[lip] = ip
            lines.append(f"{lip} region1.v2.argotunnel.com")
        for ip in r2:
            lip = f"127.0.0.{idx}"; idx += 1
            mapping[lip] = ip
            lines.append(f"{lip} region2.v2.argotunnel.com")
        with open(os.path.join(cf, "edge-map.json"), "w") as f:
            json.dump(mapping, f, indent=2)
    else:
        for ip in r1: lines.append(f"{ip} region1.v2.argotunnel.com")
        for ip in r2: lines.append(f"{ip} region2.v2.argotunnel.com")
    with open(os.path.join(cf, "hosts.fixed"), "w") as f:
        f.write("\n".join(lines) + "\n")
    print(f"tunnel: refreshed edges r1={len(r1)} r2={len(r2)} relay={need_relay}")
except Exception as e:
    print(f"tunnel: WARN DoH refresh failed ({e}), keeping existing hosts.fixed")
PY

if [ "\$NEED_DNS_STUB" = "1" ]; then
  printf 'nameserver 127.0.0.1\noptions use-vc\noptions timeout:2 attempts:2\n' > "\$CF/resolv.fixed"
  chmod 644 "\$CF/resolv.fixed"
  if ! pgrep -f "\$CF/dns-stub.py" >/dev/null 2>&1; then
    setsid /usr/bin/python3 "\$CF/dns-stub.py" >>"\$CF/dns-stub.log" 2>&1 < /dev/null &
    sleep 1
  fi
fi

if [ "\$NEED_RELAY" = "1" ]; then
  if ! pgrep -f "\$CF/relay.py" >/dev/null 2>&1; then
    setsid /usr/bin/python3 "\$CF/relay.py" >>"\$CF/relay.log" 2>&1 < /dev/null &
    sleep 1
  fi
fi

if pgrep -x cloudflared >/dev/null 2>&1; then
  echo "tunnel: cloudflared already running"
  exit 0
fi

export HTTPS_PROXY="\$PROXY" HTTP_PROXY="\$PROXY" https_proxy="\$PROXY" http_proxy="\$PROXY"
export NO_PROXY="localhost,127.0.0.1,::1" no_proxy="localhost,127.0.0.1,::1"
export GODEBUG="tlsmlkem=0"
unset ALL_PROXY all_proxy

if [ "\$NEED_DNS_STUB" = "1" ]; then
  setsid unshare -m sh -c "
    mount --bind '\$CF/hosts.fixed' /etc/hosts &&
    mount --bind '\$CF/resolv.fixed' /etc/resolv.conf &&
    exec env -u ALL_PROXY -u all_proxy '\$CF/bin/cloudflared' tunnel --protocol http2 --no-prechecks --edge-ip-version 4 --config '\$CFG/config.yml' run
  " >>"\$LOG" 2>&1 < /dev/null &
else
  setsid unshare -m sh -c "
    mount --bind '\$CF/hosts.fixed' /etc/hosts &&
    exec env -u ALL_PROXY -u all_proxy '\$CF/bin/cloudflared' tunnel --protocol http2 --no-prechecks --config '\$CFG/config.yml' run
  " >>"\$LOG" 2>&1 < /dev/null &
fi

sleep 3
if pgrep -x cloudflared >/dev/null 2>&1; then
  echo "tunnel: cloudflared started, see \$LOG"
else
  echo "tunnel: ERROR failed to start"
  tail -n 20 "\$LOG" 2>/dev/null || true
  exit 1
fi
EOF
chmod +x "$CF_DIR/run-tunnel.sh"
log "wrote $CF_DIR/run-tunnel.sh"

# ---------- 6. 保活检查与自动补齐（参考 muse-01：Hook 巡检 + 快联动 + vm-keepalive 写日志保活 VM） ----------
if [[ "$INSTALL_KEEPALIVE" = "1" ]]; then
  # VM 写日志保活（参考 muse-01 ~/workspace/vm-keepalive/keepalive.js）
  VM_KA_DIR="/home/hatch/workspace/vm-keepalive"
  if [[ "$DIAG_KEEPALIVE_VM_LOG_OK" = "0" ]]; then
    mkdir -p "$VM_KA_DIR"
    cat > "$VM_KA_DIR/keepalive.js" <<'VMKA'
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const RETENTION_MS = 48 * 60 * 60 * 1000;
const MAX_ENTRIES = 2880;
const now = new Date();
const heartbeatPath = path.join(__dirname, "heartbeat.json");
const logPath = path.join(__dirname, "keepalive.log.jsonl");

const state = {
  ok: true,
  at: now.toISOString(),
  hostname: os.hostname(),
  pid: process.pid,
  uptime_seconds: Math.floor(os.uptime()),
};

function writeAtomic(filePath, content) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  const tmp = filePath + ".tmp-" + process.pid;
  fs.writeFileSync(tmp, content, "utf8");
  fs.renameSync(tmp, filePath);
}

let entries = [];
try {
  entries = fs.readFileSync(logPath, "utf8").split("\n").filter(Boolean)
    .map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean);
} catch (e) {
  if (e.code !== "ENOENT") throw e;
}

const cutoff = now.getTime() - RETENTION_MS;
entries = entries
  .filter((i) => Number.isFinite(Date.parse(i.at)) && Date.parse(i.at) >= cutoff)
  .concat({ at: state.at, event: "keepalive_write_and_execute", ok: true, uptime_seconds: state.uptime_seconds })
  .slice(-MAX_ENTRIES);

writeAtomic(heartbeatPath, JSON.stringify(state, null, 2) + "\n");
writeAtomic(logPath, entries.map((i) => JSON.stringify(i)).join("\n") + "\n");
VMKA
    /usr/bin/node "$VM_KA_DIR/keepalive.js" >/dev/null 2>&1 || true
    log "installed VM write-log keepalive: $VM_KA_DIR/keepalive.js"
  else
    log "VM write-log keepalive already configured"
  fi

  # 轻量级壳应用（监听本地 origin 端口，默认 127.0.0.1:8080，展示 VM 保活日志与隧道状态）
  SHELL_PORT="$(python3 -c 'import urllib.parse,sys; u=urllib.parse.urlparse(sys.argv[1]); print(u.port or (443 if u.scheme=="https" else 80))' "$ORIGIN_URL" 2>/dev/null || echo 8080)"
  if [[ ! -f "$VM_KA_DIR/shell-server.js" ]]; then
    cat > "$VM_KA_DIR/shell-server.js" <<'SHELLJS'
#!/usr/bin/env node
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const { execSync } = require("node:child_process");

const PORT = Number(process.env.SHELL_PORT || 8080);
const HOST = process.env.SHELL_HOST || "127.0.0.1";
const DIR = __dirname;

function readJson(p) {
  try { return JSON.parse(fs.readFileSync(p, "utf8")); } catch { return null; }
}
function readLogs(limit = 50) {
  try {
    return fs.readFileSync(path.join(DIR, "keepalive.log.jsonl"), "utf8")
      .split("\n").filter(Boolean).slice(-limit).reverse()
      .map((l) => { try { return JSON.parse(l); } catch { return { raw: l }; } });
  } catch { return []; }
}
function isProcUp(name) {
  try { execSync(`pgrep -x ${name}`, { stdio: "ignore" }); return true; } catch { return false; }
}

const HTML = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Muse Keepalive Status</title>
<style>
  body{font-family:system-ui,-apple-system,sans-serif;background:#f6f8fa;color:#1f2328;margin:0;padding:24px}
  .wrap{max-width:860px;margin:0 auto}
  .card{background:#fff;border:1px solid #d0d7de;border-radius:10px;padding:18px 20px;margin-bottom:16px;box-shadow:0 1px 2px rgba(0,0,0,.04)}
  h1{margin:0 0 10px;font-size:20px;display:flex;align-items:center;gap:8px}
  .dot{width:10px;height:10px;border-radius:50%;background:#1a7f37;display:inline-block}
  .grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:12px;margin-top:12px}
  .kv{background:#f6f8fa;border-radius:8px;padding:10px 12px}
  .k{font-size:12px;color:#57606a}.v{font-size:15px;font-weight:600;margin-top:4px;word-break:break-all}
  table{width:100%;border-collapse:collapse;font-size:13px}
  th,td{text-align:left;padding:8px 10px;border-bottom:1px solid #eaeef2}
  th{color:#57606a;font-weight:600}
  .ok{color:#1a7f37;font-weight:600}
</style></head><body><div class="wrap">
  <div class="card">
    <h1><span class="dot"></span>Muse VM Keepalive &amp; Tunnel Shell</h1>
    <div class="grid" id="meta">Loading...</div>
  </div>
  <div class="card">
    <h1 style="font-size:16px">最近保活日志（每 10s 自动刷新）</h1>
    <table><thead><tr><th>时间 (UTC)</th><th>事件</th><th>Uptime (s)</th><th>状态</th></tr></thead>
    <tbody id="rows"><tr><td colspan="4">Loading...</td></tr></tbody></table>
  </div>
</div>
<script>
async function refresh(){
  const r = await fetch('/api/status'); const d = await r.json();
  document.getElementById('meta').innerHTML = [
    ['Hostname', d.hostname],
    ['Uptime', d.uptime_seconds + ' s'],
    ['cloudflared', d.cloudflared_running ? 'RUNNING' : 'DOWN'],
    ['Last Heartbeat', d.heartbeat ? d.heartbeat.at : 'N/A']
  ].map(([k,v])=>'<div class="kv"><div class="k">'+k+'</div><div class="v">'+v+'</div></div>').join('');
  document.getElementById('rows').innerHTML = (d.logs.length ? d.logs : [{at:'-',event:'no logs yet',uptime_seconds:'-',ok:true}])
    .map(x=>'<tr><td>'+x.at+'</td><td>'+(x.event||'-')+'</td><td>'+(x.uptime_seconds??'-')+'</td><td class="ok">'+(x.ok?'OK':'ERR')+'</td></tr>').join('');
}
refresh(); setInterval(refresh, 10000);
</script></body></html>`;

http.createServer((req, res) => {
  if (req.url === "/health") {
    res.writeHead(200, { "Content-Type": "text/plain" });
    return res.end("ok\n");
  }
  if (req.url === "/api/status") {
    const body = JSON.stringify({
      ok: true,
      at: new Date().toISOString(),
      hostname: os.hostname(),
      uptime_seconds: Math.floor(os.uptime()),
      cloudflared_running: isProcUp("cloudflared"),
      heartbeat: readJson(path.join(DIR, "heartbeat.json")),
      logs: readLogs(50),
    });
    res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
    return res.end(body);
  }
  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
  res.end(HTML);
}).listen(PORT, HOST, () => {
  console.log(`keepalive-shell listening on http://${HOST}:${PORT}`);
});
SHELLJS
    chmod +x "$VM_KA_DIR/shell-server.js"

    cat > "$VM_KA_DIR/run-shell.sh" <<RUNSH
#!/bin/sh
set -eu
DIR="$VM_KA_DIR"
PORT="$SHELL_PORT"
if pgrep -f "\$DIR/shell-server.js" >/dev/null 2>&1; then
  exit 0
fi
# 若目标端口已有其他业务监听则不抢占
if (exec 3<>"/dev/tcp/127.0.0.1/\$PORT") 2>/dev/null; then
  exit 0
fi
export SHELL_PORT="\$PORT" SHELL_HOST="127.0.0.1"
setsid /usr/bin/node "\$DIR/shell-server.js" >>"\$DIR/shell-server.log" 2>&1 < /dev/null &
RUNSH
    chmod +x "$VM_KA_DIR/run-shell.sh"
    log "installed keepalive shell app: $VM_KA_DIR/shell-server.js (127.0.0.1:$SHELL_PORT)"
  fi
  "$VM_KA_DIR/run-shell.sh" || true
fi

if [[ "$INSTALL_KEEPALIVE" = "1" && -d /home/hatch/hooks ]]; then
  mkdir -p /home/hatch/hooks/definitions /home/hatch/hooks/scripts /home/hatch/hooks/state

  # 方式 1：60s Hook Watchdog（每次执行写 VM 保活日志 + 带 flock + 可选公网探活）
  if [[ "$DIAG_KEEPALIVE_HOOK_OK" = "0" ]]; then
    cat > /home/hatch/hooks/scripts/cloudflared-watch.sh <<HOOKSH
#!/usr/bin/env bash
set -euo pipefail
source "\$HATCH_HOOK_RUNTIME"

# 每次巡检执行一次 VM 写日志保活（参考 muse-01）并确保壳应用存活
if [[ "\${HATCH_HOOK_DRY_RUN:-0}" != "1" && -f /home/hatch/workspace/vm-keepalive/keepalive.js ]]; then
  /usr/bin/node /home/hatch/workspace/vm-keepalive/keepalive.js >/dev/null 2>&1 || true
fi
if [[ "\${HATCH_HOOK_DRY_RUN:-0}" != "1" && -x /home/hatch/workspace/vm-keepalive/run-shell.sh ]]; then
  /home/hatch/workspace/vm-keepalive/run-shell.sh >/dev/null 2>&1 || true
fi

LOCK=/home/hatch/hooks/state/cloudflared-watch.lock
mkdir -p /home/hatch/hooks/state
CF="$CF_DIR"
NEED_DNS_STUB=$DIAG_NEED_DNS_STUB
NEED_RELAY=$DIAG_NEED_RELAY
PUBLIC_URL="$PUBLIC_URL"
PUBLIC_STATE=/home/hatch/hooks/state/cloudflared-public-fail

tunnel_ok() {
  pgrep -x cloudflared >/dev/null 2>&1 || return 1
  if [ "\$NEED_DNS_STUB" = "1" ]; then pgrep -f "\$CF/dns-stub.py" >/dev/null 2>&1 || return 1; fi
  if [ "\$NEED_RELAY" = "1" ]; then pgrep -f "\$CF/relay.py" >/dev/null 2>&1 || return 1; fi
  return 0
}

public_dead() {
  [ -n "\$PUBLIC_URL" ] || return 1
  [[ "\${HATCH_HOOK_DRY_RUN:-0}" != "1" ]] || return 1
  local code first now
  code="\$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --proxy '${DIAG_BEST_PROXY:-http://198.19.0.1:3128}' "\$PUBLIC_URL" 2>/dev/null || echo 000)"
  if [ "\$code" = "200" ]; then rm -f "\$PUBLIC_STATE"; return 1; fi
  if [ -f "\$PUBLIC_STATE" ]; then
    first="\$(cat "\$PUBLIC_STATE" 2>/dev/null || echo 0)"
    now="\$(date +%s)"
    [ \$(( now - first )) -ge 120 ] && return 0
    return 1
  fi
  date +%s > "\$PUBLIC_STATE"
  return 1
}

if tunnel_ok && ! public_dead; then
  silent "cloudflared healthy"
  exit 0
fi

[[ "\${HATCH_HOOK_DRY_RUN:-0}" != "1" ]] || { wake "cloudflared-down-dry-run" '{"dry_run":true}'; exit 0; }

exec 9>"\$LOCK"
flock -n 9 || { silent "recovery in progress"; exit 0; }

pkill -x cloudflared 2>/dev/null || true
sleep 1
"\$CF/run-tunnel.sh" >> /home/hatch/hooks/state/cloudflared-watch-last.log 2>&1 9>&- || true
rm -f "\$PUBLIC_STATE"
sleep 10
if tunnel_ok; then
  silent "cloudflared recovered"
else
  wake "cloudflared-restart-failed" '{"restarted":false}'
fi
HOOKSH
    chmod +x /home/hatch/hooks/scripts/cloudflared-watch.sh

    cat > /home/hatch/hooks/definitions/cloudflared-watch.json <<'HOOKJSON'
{
  "version": 1,
  "id": "cloudflared-watch",
  "enabled": true,
  "script_path": "~/hooks/scripts/cloudflared-watch.sh",
  "prompt": "cloudflared 隧道未运行且自动拉起失败，请检查 ~/workspace/cloudflared/config/cloudflared.log 并执行 ~/workspace/cloudflared/run-tunnel.sh。",
  "poll_interval_secs": 60,
  "script_timeout_secs": 300,
  "presentation_locale": "zh-CN"
}
HOOKJSON
    log "installed keepalive Method 1: ~/hooks/scripts/cloudflared-watch.sh (60s)"
  else
    log "keepalive Method 1 already configured"
  fi

  # 方式 2：若存在高频 rb-agent-watch.sh 且未联动，自动注入 60s 节流联动恢复；同时补齐 vm-keepalive 心跳脚本
  if [[ "$DIAG_KEEPALIVE_FAST_LINK_OK" = "0" && -f /home/hatch/hooks/scripts/rb-agent-watch.sh ]]; then
    cat >> /home/hatch/hooks/scripts/rb-agent-watch.sh <<'LINK'

# Auto-injected by setup-cloudflared.sh: fast recovery linkage (60s throttle)
if [[ "${HATCH_HOOK_DRY_RUN:-0}" != "1" ]] && ! pgrep -x cloudflared >/dev/null 2>&1; then
  _cf_mark="$HOME/hooks/state/cf-fast-trigger"
  _now="$(date +%s)"
  _last="$(stat -c %Y "$_cf_mark" 2>/dev/null || echo 0)"
  if (( _now - _last >= 60 )); then
    mkdir -p "$HOME/hooks/state"
    printf '%s\n' "$_now" > "$_cf_mark"
    nohup setsid bash "$HOME/hooks/scripts/cloudflared-watch.sh" >/dev/null 2>&1 < /dev/null &
  fi
fi
LINK
    log "installed keepalive Method 2: linked rb-agent-watch.sh -> cloudflared-watch.sh"
  elif [[ "$DIAG_KEEPALIVE_FAST_LINK_OK" = "1" ]]; then
    log "keepalive Method 2 already configured"
  fi
fi

# ---------- 7. 可选：启动 ----------
if [[ "$START_NOW" = "1" ]]; then
  "$CF_DIR/run-tunnel.sh"
fi
