#!/usr/bin/env bash
# ==============================================================================
# Debian 12 / 13 TCP+UDP双线路代理 + 自偷伪装站 + 自动续期证书  一键部署脚本
# ------------------------------------------------------------------------------
# 架构:
#   - TCP 80    : Nginx（ACME HTTP-01 验证 & 强制 301 跳转 HTTPS，未知 IP 返回 444）
#   - TCP 443   : Xray-core（VLESS + XHTTP + REALITY Self-Steal）
#   - UDP 443   : Hysteria 2（HTTP/3 伪装反代，sniGuard: strict，端口跳跃）
#   - UDP 跳跃  : iptables PREROUTING DNAT（默认 20000-50000 -> :443，systemd 持久化）
#   - 本地 8443 : Nginx（TLS 1.3 + HTTP/2 + proxy_protocol + Alt-Svc h3，供 REALITY 回落）
#   - 本地 8080 : Nginx（纯 HTTP 回源，供 Hysteria 2 masquerade 反代）
#   - 管理工具  : /usr/local/bin/vpn-status（查看状态 / 凭证 / 订阅 / 日志）
#
# 用法（支持环境变量传参或交互式提示）:
#   1. sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/Azuregzk/EasyVPN-Setup/refs/heads/main/deploy-dual-vpn.sh)"
#   2. sudo DOMAIN="www.example.com" SUB_NAME="MyVPS" VPS_BW_MBPS=100 CLIENT_UP_MBPS=40 /
#       bash -c "$(curl -fsSL https://raw.githubusercontent.com/Azuregzk/EasyVPN-Setup/refs/heads/main/deploy-dual-vpn.sh)"
# ==============================================================================
set -euo pipefail

# ----------------------------- 1. 基础校验与参数收集 -----------------------------
if [ "$(id -u)" -ne 0 ]; then
  echo "[ERROR] 请使用 root 权限运行本脚本（sudo bash $0）" >&2
  exit 1
fi

if [ -f /etc/os-release ]; then
  # shellcheck source=/dev/null
  source /etc/os-release
  echo "[INFO] 检测到系统: ${PRETTY_NAME:-unknown}"
fi

prompt_var() {
  local var_name="$1"
  local prompt_text="$2"
  local default_val="${3:-}"
  local cur_val="${!var_name:-}"
  local input=""

  if [ -n "$cur_val" ]; then
    return 0
  fi

  if [ "${AUTO_CONFIRM:-0}" = "1" ] && [ -n "$default_val" ]; then
    printf -v "$var_name" '%s' "$default_val"
    return 0
  fi

  if [ -n "$default_val" ]; then
    read -r -p "${prompt_text} [默认: ${default_val}]: " input
    input="${input#"${input%%[![:space:]]*}"}"
    input="${input%"${input##*[![:space:]]}"}"
    printf -v "$var_name" '%s' "${input:-$default_val}"
  else
    while [ -z "$input" ]; do
      read -r -p "${prompt_text}（必填）: " input
      input="${input//[[:space:]]/}"
    done
    printf -v "$var_name" '%s' "$input"
  fi
}

# 1) 域名（必填，支持环境变量预设或交互输入）
prompt_var DOMAIN "请输入已直连解析到本机的子域名（例如 www.example.com）"
DOMAIN="${DOMAIN//[[:space:]]/}"

# 2) 自动提取根域名用于默认邮箱
ROOT_DOMAIN="$(printf '%s\n' "$DOMAIN" | awk -F. '
  NF<=2 { print $0; next }
  $(NF-1) ~ /^(co|com|net|org|gov|edu|ac)$/ && length($NF)==2 { print $(NF-2)"."$(NF-1)"."$NF; next }
  { print $(NF-1)"."$NF }
')"

# 3) 逐项交互输入（已通过环境变量传入的项自动跳过；直接回车采用默认值）
prompt_var SUB_NAME       "请输入 Clash 显示的订阅名称（无需带 .yaml）" "MyVPS"
prompt_var VPS_BW_MBPS    "请输入 VPS 真实带宽上限 (Mbps)"              "100"
prompt_var CLIENT_UP_MBPS "请输入本地宽带常用上行带宽 (Mbps)"           "40"
prompt_var HOP_RANGE      "请输入 Hysteria 2 UDP 跳跃端口范围"          "20000-50000"
prompt_var ACME_EMAIL     "请输入证书申请邮箱"                           "admin@${ROOT_DOMAIN}"

if ! [[ "$VPS_BW_MBPS" =~ ^[0-9]+$ ]] || ! [[ "$CLIENT_UP_MBPS" =~ ^[0-9]+$ ]]; then
  echo "[ERROR] 带宽参数必须为正整数！" >&2
  exit 1
fi
if ! [[ "$HOP_RANGE" =~ ^[0-9]+-[0-9]+$ ]]; then
  echo "[ERROR] HOP_RANGE 格式必须为 起始端口-结束端口（例如 20000-50000）！" >&2
  exit 1
fi
HOP_START="${HOP_RANGE%-*}"
HOP_END="${HOP_RANGE#*-}"

NET_IFACE="${NET_IFACE:-$(ip -4 route show default | awk '/default/ {print $5; exit}')}"
if [ -z "$NET_IFACE" ]; then
  echo "[ERROR] 无法自动检测默认公网网卡，请通过 NET_IFACE=eth0 显式指定" >&2
  exit 1
fi

SERVER_IP="${SERVER_IP:-$(curl -4fsS -m 8 https://api.ipify.org 2>/dev/null || ip -4 -o addr show dev "$NET_IFACE" scope global | awk '{print $4}' | cut -d/ -f1 | head -n1)}"
if [ -z "$SERVER_IP" ]; then
  echo "[ERROR] 无法自动检测公网 IPv4，请通过 SERVER_IP=x.x.x.x 显式指定" >&2
  exit 1
fi

SSH_PORT="${SSH_PORT:-$(ss -tlpn 2>/dev/null | awk '/"sshd"/ {print $4}' | sed 's/.*://' | head -n1)}"
SSH_PORT="${SSH_PORT:-22}"

echo "================================================================"
echo "  即将部署双线路原生代理"
echo "  域名 (DOMAIN)      : ${DOMAIN}"
echo "  公网 IP            : ${SERVER_IP} (网卡: ${NET_IFACE})"
echo "  SSH 端口           : ${SSH_PORT}"
echo "  订阅名称 (无后缀)  : ${SUB_NAME}"
echo "  VPS / 客户端带宽   : ${VPS_BW_MBPS} Mbps / 上行 ${CLIENT_UP_MBPS} Mbps, 下行 ${VPS_BW_MBPS} Mbps"
echo "  Hysteria2 跳跃端口 : UDP ${HOP_RANGE} -> 443"
echo "  ACME 邮箱          : ${ACME_EMAIL}"
echo "================================================================"

if [ "${AUTO_CONFIRM:-0}" != "1" ]; then
  read -r -p "确认以上配置并开始部署？[y/N]: " CONFIRM
  case "${CONFIRM}" in
    [yY]|[yY][eE][sS]) ;;
    *) echo "[INFO] 已取消部署。"; exit 0 ;;
  esac
fi

# ----------------------------- 2. 安装基础依赖与校验时间 -----------------------------
echo "[STEP 1/9] 检查并安装基础依赖..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y --no-install-recommends \
  nginx curl jq openssl socat iptables cron unzip python3 python3-yaml ca-certificates

systemctl enable --now cron >/dev/null 2>&1 || true
if systemctl list-unit-files | grep -q '^chrony\.service'; then
  systemctl enable --now chrony >/dev/null 2>&1 || true
elif systemctl list-unit-files | grep -q '^systemd-timesyncd\.service'; then
  systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
fi

# ----------------------------- 3. 兼容 Nginx 用户与站点冲突 -----------------------------
NGINX_USER="$(awk '/^[[:space:]]*user[[:space:]]+/ {gsub(/;/, "", $2); print $2; exit}' /etc/nginx/nginx.conf 2>/dev/null || true)"
if [ -z "$NGINX_USER" ] || ! id "$NGINX_USER" >/dev/null 2>&1; then
  if id nginx >/dev/null 2>&1; then
    NGINX_USER="nginx"
  else
    NGINX_USER="www-data"
  fi
fi
echo "[INFO] Nginx 运行用户: ${NGINX_USER}"

# 防止 Debian 默认站占用 80 default_server 导致冲突
if [ -e /etc/nginx/sites-enabled/default ]; then
  rm -f /etc/nginx/sites-enabled/default
fi

# 确保 nginx.conf 加载 /etc/nginx/conf.d/*.conf
if ! grep -q 'conf\.d/\*\.conf' /etc/nginx/nginx.conf; then
  echo "[ERROR] /etc/nginx/nginx.conf 中未包含 include /etc/nginx/conf.d/*.conf;，请手动核查" >&2
  exit 1
fi

# ----------------------------- 4. 温和内核网络优化（不覆写更高值） -----------------------------
echo "[STEP 2/9] 检查内核 BBR 与 UDP 缓冲区..."
CUR_CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")"
CUR_RMEM="$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)"
CUR_WMEM="$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)"

SYSCTL_FILE="/etc/sysctl.d/99-dual-vpn-bbr.conf"
if [ "$CUR_CC" != "bbr" ] || [ "$CUR_RMEM" -lt 16777216 ] || [ "$CUR_WMEM" -lt 16777216 ]; then
  {
    echo "# Managed by deploy-dual-vpn.sh"
    if [ "$CUR_CC" != "bbr" ]; then
      echo "net.core.default_qdisc = fq"
      echo "net.ipv4.tcp_congestion_control = bbr"
    fi
    if [ "$CUR_RMEM" -lt 16777216 ]; then
      echo "net.core.rmem_max = 16777216"
    fi
    if [ "$CUR_WMEM" -lt 16777216 ]; then
      echo "net.core.wmem_max = 16777216"
    fi
  } > "$SYSCTL_FILE"
  sysctl --system >/dev/null 2>&1 || sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1 || true
fi
echo "[INFO] 拥塞控制: $(sysctl -n net.ipv4.tcp_congestion_control), rmem_max=$(sysctl -n net.core.rmem_max), wmem_max=$(sysctl -n net.core.wmem_max)"

# ----------------------------- 5. 初始化权限组、目录与静态伪装站 -----------------------------
echo "[STEP 3/9] 初始化 ssl-cert 组、目录与静态伪装站..."
groupadd -f ssl-cert
usermod -aG ssl-cert "$NGINX_USER"

WEB_ROOT="/var/www/${DOMAIN}"
CERT_DIR="/etc/ssl/${DOMAIN}"
ACME_WEBROOT="/var/www/acme-challenge"
SUB_DIR="/etc/nginx/sub"

mkdir -p "$CERT_DIR" "$WEB_ROOT/notes" "$ACME_WEBROOT" "$SUB_DIR"
chown root:ssl-cert "$CERT_DIR" && chmod 750 "$CERT_DIR"
chown root:"$NGINX_USER" "$SUB_DIR" && chmod 750 "$SUB_DIR"
chmod 755 "$ACME_WEBROOT"

if [ ! -f "$WEB_ROOT/index.html" ]; then
  cat > "$WEB_ROOT/style.css" <<'EOF'
:root {
  color-scheme: light dark;
  --bg: #f6f7f9;
  --surface: #ffffff;
  --border: #e3e6ec;
  --text: #1b2230;
  --muted: #5e687a;
  --accent: #2563eb;
  --accent-soft: #eff6ff;
  --code-bg: #f1f4f9;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #0f131a;
    --surface: #171d27;
    --border: #262f3f;
    --text: #e6ebf2;
    --muted: #98a2b3;
    --accent: #60a5fa;
    --accent-soft: #1b2a44;
    --code-bg: #1e2633;
  }
}
* { box-sizing: border-box; }
body {
  margin: 0;
  font-family: system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
  background: var(--bg);
  color: var(--text);
  line-height: 1.7;
}
.container { max-width: 780px; margin: 0 auto; padding: 2.5rem 1.25rem 4rem; }
header {
  display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap;
  gap: 1rem; padding-bottom: 1.5rem; border-bottom: 1px solid var(--border); margin-bottom: 2.25rem;
}
.brand { display: flex; align-items: center; gap: 0.65rem; text-decoration: none; color: var(--text); font-weight: 700; font-size: 1.15rem; }
nav a { color: var(--muted); text-decoration: none; margin-left: 1.25rem; font-size: 0.95rem; }
nav a:hover { color: var(--accent); }
.hero h1 { margin: 0 0 0.75rem; font-size: 1.9rem; line-height: 1.25; }
.hero p { margin: 0; color: var(--muted); font-size: 1.03rem; }
section { margin-top: 2.4rem; }
section h2 { font-size: 1.15rem; margin: 0 0 1rem; }
.card-list { display: grid; gap: 0.9rem; }
.card {
  display: block; background: var(--surface); border: 1px solid var(--border);
  border-radius: 10px; padding: 1.15rem 1.25rem; text-decoration: none; color: inherit;
}
a.card:hover { border-color: var(--accent); }
.card-title { font-weight: 600; margin-bottom: 0.25rem; }
.card-meta { font-size: 0.85rem; color: var(--muted); margin-bottom: 0.4rem; }
.card-desc { margin: 0; font-size: 0.94rem; color: var(--muted); }
.tags { display: flex; flex-wrap: wrap; gap: 0.5rem; margin-top: 0.75rem; }
.tag { background: var(--accent-soft); color: var(--accent); padding: 0.16rem 0.6rem; border-radius: 999px; font-size: 0.8rem; }
article { background: var(--surface); border: 1px solid var(--border); border-radius: 12px; padding: 1.75rem 1.5rem; }
pre { background: var(--code-bg); border: 1px solid var(--border); border-radius: 8px; padding: 0.95rem 1rem; overflow-x: auto; font-size: 0.86rem; }
.back-link { display: inline-block; margin-bottom: 1.25rem; color: var(--accent); text-decoration: none; font-size: 0.92rem; }
footer {
  margin-top: 3.5rem; padding-top: 1.25rem; border-top: 1px solid var(--border);
  font-size: 0.85rem; color: var(--muted); display: flex; justify-content: space-between; flex-wrap: wrap; gap: 0.5rem;
}
EOF

  cat > "$WEB_ROOT/favicon.svg" <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="#1d4ed8"/>
  <path d="M18 32c0-7.73 6.27-14 14-14 4.1 0 7.79 1.76 10.35 4.57l-4.24 4.24A8 8 0 1 0 40 34h-8v-6h14v4c0 7.73-6.27 14-14 14s-14-6.27-14-14z" fill="#ffffff"/>
</svg>
EOF

  cat > "$WEB_ROOT/robots.txt" <<'EOF'
User-agent: *
Allow: /
EOF

  cat > "$WEB_ROOT/index.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${DOMAIN} — Engineering Notes</title>
  <meta name="description" content="Personal engineering notes on Linux networking, TLS 1.3, and static web operations.">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="container">
    <header>
      <a class="brand" href="/">
        <img src="/favicon.svg" width="26" height="26" alt="Site logo">
        <span>${DOMAIN}</span>
      </a>
      <nav>
        <a href="#notes">Notes</a>
        <a href="#projects">Projects</a>
        <a href="#about">About</a>
      </nav>
    </header>
    <section class="hero">
      <h1>Systems &amp; Networking Notebook</h1>
      <p>Minimal technical notes on Linux kernel tuning, modern transport security, and resilient static hosting.</p>
    </section>
    <section id="notes">
      <h2>Recent Notes</h2>
      <div class="card-list">
        <a class="card" href="/notes/linux-networking.html">
          <div class="card-title">Linux BBR, fq, and UDP Socket Buffers on Modern Kernels</div>
          <div class="card-meta">Kernel Networking &middot; 4 min read</div>
          <p class="card-desc">Notes on sizing socket buffers, fq pacing, and keeping long-haul links smooth.</p>
        </a>
        <a class="card" href="/notes/tls13-notes.html">
          <div class="card-title">TLS 1.3 Handshakes, ALPN, and HTTP/3 Alt-Svc Discovery</div>
          <div class="card-meta">Transport Security &middot; 5 min read</div>
          <p class="card-desc">Using ECDSA certificates, hybrid post-quantum key exchange, and automated ACME renewals.</p>
        </a>
      </div>
    </section>
    <section id="projects">
      <h2>Lab Baseline</h2>
      <div class="card-list">
        <div class="card">
          <div class="card-title">Static Edge Publishing</div>
          <p class="card-desc">Zero-dependency static site hosted behind Nginx with automated ACME certificate renewal.</p>
          <div class="tags"><span class="tag">Debian</span><span class="tag">Nginx</span><span class="tag">ACME</span></div>
        </div>
      </div>
    </section>
    <section id="about">
      <h2>About</h2>
      <p style="color: var(--muted); margin: 0;">A quiet personal technical notebook published statically without trackers or external scripts.</p>
    </section>
    <footer>
      <span>&copy; $(date +%Y) ${DOMAIN}</span>
      <span>Static Engineering Notes</span>
    </footer>
  </div>
</body>
</html>
EOF

  cat > "$WEB_ROOT/notes/linux-networking.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Linux BBR &amp; UDP Buffers — ${DOMAIN}</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="container">
    <header>
      <a class="brand" href="/"><img src="/favicon.svg" width="26" height="26" alt="Site logo"><span>${DOMAIN}</span></a>
      <nav><a href="/#notes">Notes</a><a href="/#projects">Projects</a><a href="/#about">About</a></nav>
    </header>
    <a class="back-link" href="/">&larr; Back to index</a>
    <article>
      <h1>Linux BBR, fq, and UDP Socket Buffers</h1>
      <p>Long-distance links benefit significantly from pairing BBR congestion control with the <code>fq</code> packet scheduler and adequately sized UDP buffers.</p>
      <pre><code>sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control
# net.core.default_qdisc = fq
# net.ipv4.tcp_congestion_control = bbr</code></pre>
      <p>Keeping accurate wall-clock time via <code>chrony</code> or <code>systemd-timesyncd</code> also prevents subtle handshake and certificate issues.</p>
    </article>
    <footer><span>&copy; $(date +%Y) ${DOMAIN}</span><span>Kernel Networking</span></footer>
  </div>
</body>
</html>
EOF

  cat > "$WEB_ROOT/notes/tls13-notes.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>TLS 1.3 &amp; HTTP/3 Alt-Svc — ${DOMAIN}</title>
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="container">
    <header>
      <a class="brand" href="/"><img src="/favicon.svg" width="26" height="26" alt="Site logo"><span>${DOMAIN}</span></a>
      <nav><a href="/#notes">Notes</a><a href="/#projects">Projects</a><a href="/#about">About</a></nav>
    </header>
    <a class="back-link" href="/">&larr; Back to index</a>
    <article>
      <h1>TLS 1.3 Handshakes, ALPN, and HTTP/3 Alt-Svc</h1>
      <p>Modern browsers complete TLS 1.3 handshakes in a single round trip with elliptic-curve certificates and modern key exchange groups.</p>
      <pre><code>ssl_protocols       TLSv1.3;
add_header Alt-Svc  'h3=":443"; ma=86400' always;</code></pre>
      <p>Automated ACME HTTP-01 renewals paired with atomic config validation keep maintenance minimal.</p>
    </article>
    <footer><span>&copy; $(date +%Y) ${DOMAIN}</span><span>Transport Security</span></footer>
  </div>
</body>
</html>
EOF

  chown -R root:root "$WEB_ROOT"
  find "$WEB_ROOT" -type d -exec chmod 755 {} +
  find "$WEB_ROOT" -type f -exec chmod 644 {} +
fi

# 生成或复用订阅 Token
META_FILE="/etc/vpn-meta.env"
if [ -f "$META_FILE" ] && grep -q '^SUB_TOKEN=' "$META_FILE"; then
  # shellcheck source=/dev/null
  source "$META_FILE"
else
  SUB_TOKEN="$(openssl rand -hex 16)"
fi
ENCODED_SUB_NAME="$(printf '%s' "$SUB_NAME" | jq -sRr @uri)"

# ----------------------------- 6. Nginx 阶段一 + acme.sh EC-384 证书 -----------------------------
echo "[STEP 4/9] 配置 Nginx 阶段一（TCP 80 & 本地 8080）并签发 EC-384 证书..."
NGINX_SITE_CONF="/etc/nginx/conf.d/${DOMAIN}.conf"
cat > "$NGINX_SITE_CONF" <<EOF
server {
    listen 80 default_server;
    server_name _;
    return 444;
}

server {
    listen 80;
    server_name ${DOMAIN};
    server_tokens off;

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_WEBROOT};
        default_type "text/plain";
    }

    location / {
        return 301 https://${DOMAIN}\$request_uri;
    }
}

server {
    listen 127.0.0.1:8080;
    server_name ${DOMAIN} localhost _;
    server_tokens off;

    root ${WEB_ROOT};
    index index.html;

    location = /s/${SUB_TOKEN} {
        alias ${SUB_DIR}/mihomo.yaml;
        default_type "text/yaml; charset=utf-8";
        add_header Content-Disposition "attachment; filename=\"dual-vpn\"; filename*=UTF-8''${ENCODED_SUB_NAME}" always;
        add_header Profile-Web-Page-Url "https://${DOMAIN}" always;
        add_header Profile-Update-Interval "24" always;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Robots-Tag "noindex, nofollow" always;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

nginx -t
systemctl enable --now nginx
systemctl reload nginx

# 创建统一证书续期重载钩子
cat > /usr/local/sbin/reload-www-cert.sh <<EOF
#!/usr/bin/env bash
set -euo pipefail
chown root:ssl-cert "${CERT_DIR}" "${CERT_DIR}/fullchain.pem" "${CERT_DIR}/privkey.pem"
chmod 750 "${CERT_DIR}"
chmod 640 "${CERT_DIR}/fullchain.pem" "${CERT_DIR}/privkey.pem"
nginx -t
systemctl reload nginx
if systemctl is-active --quiet hysteria-server; then
  systemctl restart hysteria-server
fi
EOF
chmod 750 /usr/local/sbin/reload-www-cert.sh

if [ ! -x /root/.acme.sh/acme.sh ]; then
  curl -fsSL https://get.acme.sh | sh -s email="$ACME_EMAIL"
fi
/root/.acme.sh/acme.sh --set-default-ca --server letsencrypt
/root/.acme.sh/acme.sh --issue -d "$DOMAIN" -w "$ACME_WEBROOT" --keylength ec-384
/root/.acme.sh/acme.sh --install-cert -d "$DOMAIN" --ecc \
  --fullchain-file "${CERT_DIR}/fullchain.pem" \
  --key-file "${CERT_DIR}/privkey.pem" \
  --reloadcmd "/usr/local/sbin/reload-www-cert.sh"

# ----------------------------- 7. Nginx 阶段二（127.0.0.1:8443 TLS 1.3） -----------------------------
echo "[STEP 5/9] 启用 Nginx 本地 HTTPS 回源（127.0.0.1:8443）..."
if openssl list -tls-groups 2>/dev/null | grep -qi 'X25519MLKEM768'; then
  SSL_CURVES="X25519MLKEM768:X25519:prime256v1:secp384r1"
  SUPPORTS_MLKEM="true"
else
  SSL_CURVES="X25519:prime256v1:secp384r1"
  SUPPORTS_MLKEM="false"
fi
echo "[INFO] OpenSSL TLS 曲线配置: ${SSL_CURVES}"

cat >> "$NGINX_SITE_CONF" <<EOF

server {
    listen 127.0.0.1:8443 ssl proxy_protocol;
    http2 on;
    server_name ${DOMAIN};
    server_tokens off;

    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;

    ssl_certificate     ${CERT_DIR}/fullchain.pem;
    ssl_certificate_key ${CERT_DIR}/privkey.pem;
    ssl_protocols       TLSv1.3;
    ssl_ecdh_curve      ${SSL_CURVES};
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1d;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header Alt-Svc 'h3=":443"; ma=86400' always;

    root ${WEB_ROOT};
    index index.html;

    location = /s/${SUB_TOKEN} {
        alias ${SUB_DIR}/mihomo.yaml;
        default_type "text/yaml; charset=utf-8";
        add_header Content-Disposition "attachment; filename=\"dual-vpn\"; filename*=UTF-8''${ENCODED_SUB_NAME}" always;
        add_header Profile-Web-Page-Url "https://${DOMAIN}" always;
        add_header Profile-Update-Interval "24" always;
        add_header Cache-Control "no-store, no-cache, must-revalidate" always;
        add_header X-Robots-Tag "noindex, nofollow" always;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

nginx -t
systemctl reload nginx

# ----------------------------- 8. Xray-core（TCP 443: VLESS+XHTTP+REALITY） -----------------------------
echo "[STEP 6/9] 安装并配置 Xray-core（VLESS + XHTTP + REALITY Self-Steal）..."
if [ ! -x /usr/local/bin/xray ]; then
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install
fi

UUID="$(/usr/local/bin/xray uuid)"
X25519_OUT="$(/usr/local/bin/xray x25519)"
PRIVATE_KEY="$(echo "$X25519_OUT" | awk -F: '/^Private[ ]?[Kk]ey:/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')"
REALITY_PUBLIC_KEY="$(echo "$X25519_OUT" | awk -F: '/^(Password|Public[ ]?[Kk]ey)/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')"
if [ -z "$PRIVATE_KEY" ] || [ -z "$REALITY_PUBLIC_KEY" ]; then
  echo "[ERROR] 解析 Xray x25519 密钥对失败！原始输出如下:" >&2
  echo "$X25519_OUT" >&2
  exit 1
fi
SHORT_ID="$(openssl rand -hex 8)"
XHTTP_PATH="/$(openssl rand -hex 6)"

# 检测是否存在公网 IPv6，否则强制 UseIPv4
if ip -6 addr show scope global 2>/dev/null | grep -q 'inet6'; then
  DOMAIN_STRATEGY="UseIP"
  HY2_DIRECT_MODE="auto"
else
  DOMAIN_STRATEGY="UseIPv4"
  HY2_DIRECT_MODE="4"
fi

mkdir -p /usr/local/etc/xray
cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": {
    "access": "none",
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-xhttp-reality-in",
      "listen": "0.0.0.0",
      "port": 443,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "127.0.0.1:8443",
          "xver": 1,
          "serverNames": [
            "${DOMAIN}"
          ],
          "privateKey": "${PRIVATE_KEY}",
          "shortIds": [
            "${SHORT_ID}"
          ],
          "minClientVer": "0.0.0",
          "maxTimeDiff": 60000
        },
        "xhttpSettings": {
          "path": "${XHTTP_PATH}",
          "mode": "auto"
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": ["http", "tls", "quic"],
        "routeOnly": true
      }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {
        "domainStrategy": "${DOMAIN_STRATEGY}"
      }
    },
    {
      "tag": "block",
      "protocol": "blackhole"
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": ["geoip:private"],
        "outboundTag": "block"
      }
    ]
  }
}
EOF

if id xray >/dev/null 2>&1; then
  chown root:xray /usr/local/etc/xray/config.json
  chmod 640 /usr/local/etc/xray/config.json
fi
/usr/local/bin/xray run -test -c /usr/local/etc/xray/config.json
systemctl enable --now xray
systemctl restart xray

# ----------------------------- 9. Hysteria 2 + 持久化 UDP 端口跳跃 -----------------------------
echo "[STEP 7/9] 安装并配置官方 Hysteria 2 与端口跳跃（UDP ${HOP_RANGE} -> 443）..."
if [ ! -x /usr/local/bin/hysteria ]; then
  bash <(curl -fsSL https://get.hy2.sh/)
fi

usermod -aG ssl-cert hysteria
su -s /bin/sh hysteria -c "test -r '${CERT_DIR}/fullchain.pem' && test -r '${CERT_DIR}/privkey.pem'"

HY2_PASS="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24)"
mkdir -p /etc/hysteria
cat > /etc/hysteria/config.yaml <<EOF
listen: :443

tls:
  cert: ${CERT_DIR}/fullchain.pem
  key: ${CERT_DIR}/privkey.pem
  sniGuard: strict

auth:
  type: password
  password: ${HY2_PASS}

bandwidth:
  up: ${VPS_BW_MBPS} mbps
  down: ${VPS_BW_MBPS} mbps

masquerade:
  type: proxy
  proxy:
    url: http://127.0.0.1:8080
    rewriteHost: true

outbounds:
  - name: direct
    type: direct
    direct:
      mode: ${HY2_DIRECT_MODE}

acl:
  inline:
    - reject(127.0.0.0/8)
    - reject(::1/128)
    - reject(10.0.0.0/8)
    - reject(172.16.0.0/12)
    - reject(192.168.0.0/16)
    - reject(169.254.0.0/16)
    - reject(fc00::/7)
    - reject(fe80::/10)
    - direct(all)
EOF
chown root:hysteria /etc/hysteria/config.yaml
chmod 640 /etc/hysteria/config.yaml

IPT_BIN="$(command -v iptables)"
cat > /etc/systemd/system/hy2-port-hopping.service <<EOF
[Unit]
Description=Hysteria 2 UDP Port Hopping DNAT (${HOP_RANGE} -> 443)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c '${IPT_BIN} -t nat -C PREROUTING -i ${NET_IFACE} -p udp --dport ${HOP_START}:${HOP_END} -j DNAT --to-destination :443 2>/dev/null || ${IPT_BIN} -t nat -A PREROUTING -i ${NET_IFACE} -p udp --dport ${HOP_START}:${HOP_END} -j DNAT --to-destination :443'
ExecStop=/bin/sh -c '${IPT_BIN} -t nat -D PREROUTING -i ${NET_IFACE} -p udp --dport ${HOP_START}:${HOP_END} -j DNAT --to-destination :443 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now hysteria-server hy2-port-hopping
systemctl restart hysteria-server hy2-port-hopping

# ----------------------------- 10. 生成 Mihomo 订阅与 vpn-status -----------------------------
echo "[STEP 8/9] 生成 Mihomo 订阅文件、元数据与 vpn-status 工具..."
SUB_URL="https://${DOMAIN}/s/${SUB_TOKEN}"
cat > "$META_FILE" <<EOF
DOMAIN="${DOMAIN}"
SERVER_IP="${SERVER_IP}"
NET_IFACE="${NET_IFACE}"
SSH_PORT="${SSH_PORT}"
REALITY_PUBLIC_KEY="${REALITY_PUBLIC_KEY}"
HY2_HOP_RANGE="${HOP_RANGE}"
SUB_TOKEN="${SUB_TOKEN}"
SUB_URL="${SUB_URL}"
EOF
chown root:root "$META_FILE"
chmod 600 "$META_FILE"

cat > "${SUB_DIR}/mihomo.yaml" <<EOF
# ================================================================
# ${SUB_NAME}（Clash Verge Rev / Mihomo 双线原生订阅）
# ----------------------------------------------------------------
# 站点域名 : ${DOMAIN} (${SERVER_IP})
# TCP 线路 : VLESS + XHTTP + REALITY (Self-Steal)
# UDP 线路 : Hysteria 2 (HTTP/3 伪装 / 端口跳跃 ${HOP_RANGE})
# 带宽参数 : 客户端 上行 ${CLIENT_UP_MBPS} Mbps / 下行 ${VPS_BW_MBPS} Mbps
# 分流规则 : MetaCubeX/meta-rules-dat@meta 精简 10 份核心 .mrs 规则集
# 使用建议 : 日常默认手动使用 TCP 节点；封锁严重或大流量时切换 UDP 节点
# 防泄露提示: 请在客户端开启 TUN + 严格路由、关闭 IPv6/DNS 覆写与浏览器安全 DNS
# ================================================================

mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
ipv6: false
unified-delay: true
tcp-concurrent: true
find-process-mode: strict
geodata-mode: true

sniffer:
  enable: true
  force-dns-mapping: true
  parse-pure-ip: true
  override-destination: true
  sniff:
    HTTP:
      ports: [80, 8080-8880]
      override-destination: true
    TLS:
      ports: [443, 8443]
    QUIC:
      ports: [443, 8443]
  skip-domain:
    - "Mijia Cloud"
    - "+.push.apple.com"

dns:
  enable: true
  listen: 0.0.0.0:1053
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter-mode: blacklist
  respect-rules: true
  default-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  proxy-server-nameserver: &cn_doh
    - https://223.5.5.5/dns-query
    - https://1.12.12.12/dns-query
  direct-nameserver: *cn_doh
  nameserver:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query
  nameserver-policy:
    "rule-set:private": *cn_doh
    "rule-set:cn_domain": *cn_doh
    "rule-set:apple_cn": *cn_doh
    "rule-set:microsoft_cn": *cn_doh
    "rule-set:games_cn": *cn_doh
    "fastly.jsdelivr.net": *cn_doh
  fake-ip-filter:
    - "*.lan"
    - "*.local"
    - "localhost.ptlogin2.qq.com"
    - "+.stun.*.*"
    - "+.stun.*.*.*"
    - "time.*.com"
    - "ntp.*.com"
    - "${DOMAIN}"
    - "rule-set:private"

proxies:
  - name: "TCP · VLESS-XHTTP"
    type: vless
    server: ${DOMAIN}
    port: 443
    uuid: "${UUID}"
    network: xhttp
    udp: true
    packet-encoding: xudp
    tls: true
    servername: ${DOMAIN}
    client-fingerprint: chrome
    alpn:
      - h2
    xhttp-opts:
      path: "${XHTTP_PATH}"
      host: ${DOMAIN}
      mode: auto
    reality-opts:
      public-key: "${REALITY_PUBLIC_KEY}"
      short-id: "${SHORT_ID}"
      support-x25519mlkem768: ${SUPPORTS_MLKEM}

  - name: "UDP · Hysteria2"
    type: hysteria2
    server: ${DOMAIN}
    port: 443
    ports: ${HOP_RANGE}
    hop-interval: 30
    password: "${HY2_PASS}"
    up: "${CLIENT_UP_MBPS} Mbps"
    down: "${VPS_BW_MBPS} Mbps"
    sni: ${DOMAIN}
    skip-cert-verify: false
    alpn:
      - h3

proxy-groups:
  - name: "🚀 节点选择"
    type: select
    proxies:
      - "TCP · VLESS-XHTTP"
      - "UDP · Hysteria2"
      - DIRECT

  - name: "🛑 广告拦截"
    type: select
    proxies:
      - REJECT
      - DIRECT

  - name: "🎯 全球直连"
    type: select
    proxies:
      - DIRECT
      - "🚀 节点选择"

  - name: "🐟 漏网之鱼"
    type: select
    proxies:
      - "🚀 节点选择"
      - DIRECT

rule-providers:
  private:
    type: http
    behavior: domain
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/private.mrs"
    path: ./ruleset/private.mrs
    interval: 86400

  private_ip:
    type: http
    behavior: ipcidr
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geoip/private.mrs"
    path: ./ruleset/private_ip.mrs
    interval: 86400

  ads:
    type: http
    behavior: domain
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/category-ads-all.mrs"
    path: ./ruleset/ads.mrs
    interval: 86400

  telegram_ip:
    type: http
    behavior: ipcidr
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geoip/telegram.mrs"
    path: ./ruleset/telegram_ip.mrs
    interval: 86400

  apple_cn:
    type: http
    behavior: domain
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/apple-cn.mrs"
    path: ./ruleset/apple_cn.mrs
    interval: 86400

  microsoft_cn:
    type: http
    behavior: domain
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/microsoft@cn.mrs"
    path: ./ruleset/microsoft_cn.mrs
    interval: 86400

  games_cn:
    type: http
    behavior: domain
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/category-games@cn.mrs"
    path: ./ruleset/games_cn.mrs
    interval: 86400

  proxy:
    type: http
    behavior: domain
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/geolocation-!cn.mrs"
    path: ./ruleset/proxy.mrs
    interval: 86400

  cn_domain:
    type: http
    behavior: domain
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/cn.mrs"
    path: ./ruleset/cn_domain.mrs
    interval: 86400

  cn_ip:
    type: http
    behavior: ipcidr
    format: mrs
    url: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geoip/cn.mrs"
    path: ./ruleset/cn_ip.mrs
    interval: 86400

rules:
  - DOMAIN,${DOMAIN},🎯 全球直连
  - IP-CIDR,${SERVER_IP}/32,🎯 全球直连,no-resolve
  - DOMAIN,fastly.jsdelivr.net,🎯 全球直连
  - RULE-SET,private,🎯 全球直连
  - RULE-SET,private_ip,🎯 全球直连,no-resolve
  - RULE-SET,ads,🛑 广告拦截
  - RULE-SET,telegram_ip,🚀 节点选择,no-resolve
  - RULE-SET,apple_cn,🎯 全球直连
  - RULE-SET,microsoft_cn,🎯 全球直连
  - RULE-SET,games_cn,🎯 全球直连
  - RULE-SET,proxy,🚀 节点选择
  - RULE-SET,cn_domain,🎯 全球直连
  - RULE-SET,cn_ip,🎯 全球直连
  - MATCH,🐟 漏网之鱼
EOF

chown root:"$NGINX_USER" "${SUB_DIR}/mihomo.yaml"
chmod 640 "${SUB_DIR}/mihomo.yaml"

# YAML 全量交叉校验
python3 - <<PY
import yaml
with open("${SUB_DIR}/mihomo.yaml", "r", encoding="utf-8") as f:
    cfg = yaml.safe_load(f)
proxy_names = {p["name"] for p in cfg["proxies"]}
group_names = {g["name"] for g in cfg["proxy-groups"]}
builtin = {"DIRECT", "REJECT"}
for g in cfg["proxy-groups"]:
    for m in g["proxies"]:
        assert m in proxy_names or m in group_names or m in builtin, f"Unknown member {m}"
providers = set(cfg["rule-providers"].keys())
for k in cfg["dns"].get("nameserver-policy", {}):
    if k.startswith("rule-set:"):
        assert k.split(":", 1)[1] in providers, f"Missing dns policy provider: {k}"
for r in cfg["rules"]:
    parts = r.split(",")
    if parts[0] == "RULE-SET":
        assert parts[1] in providers, f"Missing rule provider: {parts[1]}"
    target = parts[1] if parts[0] == "MATCH" else parts[2]
    assert target in group_names or target in builtin, f"Unknown target: {target}"
print(f"[OK] YAML 交叉校验通过: proxies={len(proxy_names)}, groups={len(group_names)}, providers={len(providers)}, rules={len(cfg['rules'])}")
PY

# 安装一键查询工具 /usr/local/bin/vpn-status
cat > /usr/local/bin/vpn-status <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail

META_FILE="/etc/vpn-meta.env"
XRAY_CFG="/usr/local/etc/xray/config.json"
HY2_CFG="/etc/hysteria/config.yaml"
SUB_FILE="/etc/nginx/sub/mihomo.yaml"

if [ -f "$META_FILE" ]; then
  # shellcheck source=/dev/null
  source "$META_FILE"
fi

DOMAIN="${DOMAIN:-unknown}"
SERVER_IP="${SERVER_IP:-unknown}"
NET_IFACE="${NET_IFACE:-eth0}"
SSH_PORT="${SSH_PORT:-22}"
HY2_HOP_RANGE="${HY2_HOP_RANGE:-20000-50000}"
CERT_FILE="/etc/ssl/${DOMAIN}/fullchain.pem"

show_help() {
  cat <<'EOF'
用法: vpn-status [选项]
  (无参数)   查看服务状态、端口、证书有效期、双线凭证、订阅链接与安全组清单
  --sub      仅输出 Mihomo 裸连订阅链接
  --yaml     输出完整的 Mihomo YAML 订阅文件内容
  --logs     查看 xray、hysteria-server、nginx 最近 20 行日志
  --help     显示本帮助信息
EOF
}

case "${1:-}" in
  --sub)  echo "${SUB_URL:-未找到订阅链接}"; exit 0 ;;
  --yaml) cat "$SUB_FILE"; exit 0 ;;
  --logs)
    for svc in xray hysteria-server nginx; do
      echo "==================== ${svc} 最近 20 行日志 ===================="
      journalctl -u "$svc" -n 20 --no-pager || true
      echo ""
    done
    exit 0
    ;;
  --help|-h) show_help; exit 0 ;;
  "") ;;
  *) echo "未知参数: $1" >&2; show_help >&2; exit 1 ;;
esac

echo "================================================================"
echo "  双线路代理与伪装站状态总览  (${DOMAIN})"
echo "================================================================"
echo ""
echo "[1] 核心服务状态"
printf "  %-20s %-10s %-10s %-12s %s\n" "服务名" "运行状态" "开机自启" "内存占用" "启动时间"
for svc in nginx xray hysteria-server hy2-port-hopping; do
  active="$(systemctl is-active "$svc" 2>/dev/null || echo unknown)"
  enabled="$(systemctl is-enabled "$svc" 2>/dev/null || echo unknown)"
  mem_bytes="$(systemctl show "$svc" -p MemoryCurrent --value 2>/dev/null || echo "")"
  if [[ "$mem_bytes" =~ ^[0-9]+$ ]] && [ "$mem_bytes" -gt 0 ]; then
    mem_mb="$(awk -v b="$mem_bytes" 'BEGIN {printf "%.1f MB", b/1048576}')"
  else
    mem_mb="-"
  fi
  since="$(systemctl show "$svc" -p ActiveEnterTimestamp --value 2>/dev/null | sed 's/^[A-Za-z]* //; s/ [A-Z]*$//' || echo "-")"
  printf "  %-20s %-10s %-10s %-12s %s\n" "$svc" "$active" "$enabled" "$mem_mb" "${since:--}"
done

echo ""
echo "[2] 关键端口监听与 UDP 跳跃规则"
ss -tulnp | awk 'NR==1 || /:(80|443|8080|8443|'"${SSH_PORT}"')[[:space:]]/' | sed 's/^/  /'
if iptables -t nat -C PREROUTING -i "$NET_IFACE" -p udp --dport "${HY2_HOP_RANGE//-/:}" -j DNAT --to-destination :443 2>/dev/null; then
  echo "  [正常] iptables DNAT: UDP ${HY2_HOP_RANGE} -> :443 (${NET_IFACE})"
else
  echo "  [异常] 未检测到 UDP ${HY2_HOP_RANGE} -> :443 DNAT 规则"
fi

echo ""
echo "[3] SSL 证书与自动续期"
if [ -f "$CERT_FILE" ]; then
  issuer="$(openssl x509 -in "$CERT_FILE" -noout -issuer 2>/dev/null | sed 's/^issuer=//')"
  end_date="$(openssl x509 -in "$CERT_FILE" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
  end_epoch="$(date -d "$end_date" +%s 2>/dev/null || echo 0)"
  days_left="$(( (end_epoch - $(date +%s)) / 86400 ))"
  echo "  颁发机构 : ${issuer}"
  echo "  到期时间 : ${end_date} (剩余 ${days_left} 天)"
fi
echo "  续期任务 : $(crontab -l 2>/dev/null | grep 'acme.sh --cron' || echo '未检测到')"

echo ""
echo "[4] TCP 线路: VLESS + XHTTP + REALITY"
echo "  服务器     : ${DOMAIN} (${SERVER_IP}):443 / TCP"
echo "  UUID       : $(jq -r '.inbounds[0].settings.clients[0].id' "$XRAY_CFG")"
echo "  XHTTP Path : $(jq -r '.inbounds[0].streamSettings.xhttpSettings.path' "$XRAY_CFG") (mode: $(jq -r '.inbounds[0].streamSettings.xhttpSettings.mode' "$XRAY_CFG"))"
echo "  Public Key : ${REALITY_PUBLIC_KEY:-请查看 /etc/vpn-meta.env}"
echo "  Short ID   : $(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0]' "$XRAY_CFG")"
echo "  参数加固   : maxTimeDiff=$(jq -r '.inbounds[0].streamSettings.realitySettings.maxTimeDiff' "$XRAY_CFG")ms, minClientVer=$(jq -r '.inbounds[0].streamSettings.realitySettings.minClientVer' "$XRAY_CFG")"

echo ""
echo "[5] UDP 线路: Hysteria 2"
echo "  服务器     : ${DOMAIN} (${SERVER_IP}):443 / UDP (跳跃: ${HY2_HOP_RANGE})"
echo "  认证密码   : $(awk '/^[[:space:]]*password:/ {print $2; exit}' "$HY2_CFG")"
echo "  服务端带宽 : 上行 $(awk '/^[[:space:]]*up:/ {$1=""; sub(/^ /, ""); print; exit}' "$HY2_CFG") / 下行 $(awk '/^[[:space:]]*down:/ {$1=""; sub(/^ /, ""); print; exit}' "$HY2_CFG")"

echo ""
echo "[6] Mihomo 裸连订阅链接（无需开 VPN，强制 HTTPS）"
echo "  ${SUB_URL:-未配置}"
echo "  规则与防泄露: MetaCubeX/meta-rules-dat (.mrs, 10 规则集) + fake-ip / respect-rules / 海外 IP-DoH"

echo ""
echo "[7] 云安全组需保留的 5 条入站规则"
echo "  - TCP ${SSH_PORT}       : SSH 远程管理（务必保留）"
echo "  - TCP 80          : ACME HTTP-01 自动续期 & HTTP->HTTPS 跳转"
echo "  - TCP 443         : VLESS + XHTTP + REALITY & HTTPS 伪装站"
echo "  - UDP 443         : Hysteria 2 & HTTP/3 伪装站"
echo "  - UDP ${HY2_HOP_RANGE} : Hysteria 2 端口跳跃（DNAT -> UDP 443）"
SCRIPT
chmod 755 /usr/local/bin/vpn-status

# ----------------------------- 11. 端到端自检 -----------------------------
echo "[STEP 9/9] 执行端到端自检..."
sleep 1
for s in nginx xray hysteria-server hy2-port-hopping; do
  echo "  service ${s}: active=$(systemctl is-active "$s") enabled=$(systemctl is-enabled "$s")"
done

HTTP_CODE_301="$(curl -s -o /dev/null -w '%{http_code}' --resolve "${DOMAIN}:80:${SERVER_IP}" "http://${DOMAIN}/" || true)"
HTTPS_CODE_200="$(curl -s -o /dev/null -w '%{http_code}' --tlsv1.3 --http2 --resolve "${DOMAIN}:443:${SERVER_IP}" "https://${DOMAIN}/" || true)"
SUB_CODE_200="$(curl -s -o /dev/null -w '%{http_code}' --tlsv1.3 --http2 --resolve "${DOMAIN}:443:${SERVER_IP}" "${SUB_URL}" || true)"
echo "  HTTP 301 检查: ${HTTP_CODE_301} | HTTPS 伪装站回落: ${HTTPS_CODE_200} | 订阅接口: ${SUB_CODE_200}"

if [ "$SUPPORTS_MLKEM" = "true" ]; then
  echo Q | openssl s_client -connect "${SERVER_IP}:443" -servername "$DOMAIN" -groups X25519MLKEM768 -tls1_3 2>&1 \
    | grep -iE 'Negotiated TLS1.3 group|Verify return code' || true
fi

# 使用 Xray v26+ 扁平 outbounds 格式实测真实 XHTTP+REALITY 隧道
TEST_CFG="$(mktemp /tmp/xray-test-XXXXXX.json)"
TEST_LOG="$(mktemp /tmp/xray-test-XXXXXX.log)"
TEST_PORT="10897"
cat > "$TEST_CFG" <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    { "listen": "127.0.0.1", "port": ${TEST_PORT}, "protocol": "socks", "settings": { "auth": "noauth", "udp": true } }
  ],
  "outbounds": [
    {
      "protocol": "vless",
      "settings": { "address": "${SERVER_IP}", "port": 443, "id": "${UUID}", "encryption": "none" },
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "fingerprint": "chrome",
          "serverName": "${DOMAIN}",
          "publicKey": "${REALITY_PUBLIC_KEY}",
          "shortId": "${SHORT_ID}"
        },
        "xhttpSettings": { "path": "${XHTTP_PATH}", "host": "${DOMAIN}", "mode": "auto" }
      }
    }
  ]
}
EOF
/usr/local/bin/xray run -c "$TEST_CFG" >"$TEST_LOG" 2>&1 &
TEST_PID=$!
sleep 1
TUNNEL_204="$(curl -x "socks5h://127.0.0.1:${TEST_PORT}" -sS -m 10 -o /dev/null -w '%{http_code}' http://www.gstatic.com/generate_204 2>/dev/null || echo 000)"
kill "$TEST_PID" 2>/dev/null || true
wait "$TEST_PID" 2>/dev/null || true
rm -f "$TEST_CFG" "$TEST_LOG"
echo "  真实 XHTTP+REALITY 隧道 generate_204 检查: HTTP ${TUNNEL_204}"

# 演练证书续期重载钩子
/usr/local/sbin/reload-www-cert.sh

echo ""
echo "================================================================"
echo "  部署完成！请使用以下命令随时查看详情:"
echo "    vpn-status           # 总览全部状态与配置"
echo "    vpn-status --sub     # 仅输出订阅链接"
echo "    vpn-status --yaml    # 输出完整 YAML"
echo "    vpn-status --logs    # 查看最近日志"
echo "----------------------------------------------------------------"
echo "  裸连订阅链接（无需开 VPN，强制 HTTPS）:"
echo "    ${SUB_URL}"
echo "----------------------------------------------------------------"
echo "  验证客户端连通后，请在云安全组仅保留以下 5 条入站规则:"
echo "    TCP ${SSH_PORT} | TCP 80 | TCP 443 | UDP 443 | UDP ${HOP_RANGE}"
echo "================================================================"
