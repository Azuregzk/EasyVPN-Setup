# 双线路原生代理（VLESS+XHTTP+REALITY + Hysteria 2）复刻工程规范

> **给 AI 智能体的执行说明（可直接整篇发给任意具备 SSH / 终端权限的 AI Agent）**
>
> 请严格按本文档，在用户提供的全新 **Debian 12 / 13 (`x86_64`)** VPS 上完成**无面板、纯原生 `systemd`** 的 TCP + UDP 双线路代理、伪装站、自动续期证书、零 DNS 泄露 Mihomo 裸连订阅以及 `vpn-status` 工具的完整部署。
>
> **执行前必须先做两件事**：
> 1. 向用户确认：`域名（灰云 A 记录子域名）`、`VPS 带宽上限`、`本地宽带上行参考`、`订阅显示名称`、`是否需要启用 UFW 或 Swap`。
> 2. 执行只读探查：系统版本、内存/Swap/硬盘、公网 IPv4/IPv6、默认网卡名、SSH 端口、`ss -tulnp` 端口占用、现有 Nginx 用户（`nginx` vs `www-data`）、`openssl list -tls-groups`、BBR/缓冲区状态、历史残留 crontab/systemd、公网 DoH DNS 解析状态。
>
> **安全红线**：所有 UUID、X25519 密钥对、Short ID、XHTTP Path、Hysteria 2 密码、订阅 Token **必须在目标服务器上现场随机生成**，严禁复用任何示例或硬编码密钥。

---

## 一、系统架构与端口拓扑

```mermaid
flowchart LR
    Client["用户 / 主动探测器"]
    Client -->|"TCP 80 (HTTP / ACME)"| Nginx80["Nginx :80<br/>未知 Host 返回 444<br/>ACME 验证 & 301->HTTPS"]
    Client -->|"TCP 443 (TLS 1.3)"| Xray["Xray-core :443<br/>VLESS + XHTTP + REALITY"]
    Xray -->|"合法 XHTTP+REALITY 流量"| NetOut["公网出口 (屏蔽私有网段)"]
    Xray -->|"未认证访问 / 探测回落<br/>(PROXY protocol v1)"| Nginx8443["Nginx 127.0.0.1:8443<br/>TLS 1.3 + HTTP/2 + Alt-Svc h3<br/>X25519MLKEM768"]
    Client -->|"UDP 20000-50000"| DNAT["iptables PREROUTING DNAT<br/>(hy2-port-hopping.service)"]
    DNAT -->|"转发至 :443"| Hy2["Hysteria 2 :443<br/>QUIC / sniGuard: strict"]
    Client -->|"UDP 443 (直连 / HTTP/3)"| Hy2
    Hy2 -->|"合法 Hy2 流量"| NetOut
    Hy2 -->|"HTTP/3 伪装反代"| Nginx8080["Nginx 127.0.0.1:8080<br/>纯 HTTP 本地回源"]
    Nginx8443 --> Site["/var/www/<DOMAIN>/<br/>静态伪装站（可随时替换）"]
    Nginx8080 --> Site
    Nginx8443 --> Sub["/etc/nginx/sub/mihomo.yaml<br/>私密订阅（脱离 webroot）"]
    Nginx8080 --> Sub
    Acme["acme.sh (EC-384 / cron)"] -->|"reload-www-cert.sh"| Cert["/etc/ssl/<DOMAIN>/<br/>root:ssl-cert 640"]
    Cert -.-> Nginx8443
    Cert -.-> Hy2
```

### 为什么 Nginx 要分别监听 `127.0.0.1:8443` 和 `127.0.0.1:8080`？
- **`127.0.0.1:8443`（TLS 1.3 + `proxy_protocol`）**：REALITY 工作在 TLS 握手层，强制要求后端为真实 TLS 1.3 + HTTP/2 服务；启用 `proxy_protocol`（配合 Xray `xver: 1`）使 Nginx 日志保留真实访客 IP。
- **`127.0.0.1:8080`（纯 HTTP）**：Hysteria 2 已在公网 UDP 443 终结 QUIC/TLS，`masquerade.type: proxy` 不会发 PROXY protocol 头，且直接 HTTP 本地回源可避免无意义的二次本机 TLS 握手与 IP 证书校验问题。
- 两者均只监听回环地址，**不暴露公网**，且共用同一网站目录与订阅文件。

---

## 二、分模块精确配置规范

### 模块 1：前置环境与权限组
- 确保安装：`nginx`、`curl`、`jq`、`openssl`、`socat`、`iptables`、`cron`、`unzip`、`python3`、`python3-yaml`、`ca-certificates`。
- 确认 `chrony` 或 `systemd-timesyncd` 运行（`maxTimeDiff` 防重放依赖精确校时）。
- 清理历史面板/脚本残留（旧 `acme.sh.env`、旧续期 cron/systemd timer）。
- 识别 Nginx 运行用户（官方源为 `nginx`，Debian 默认源为 `www-data`），删除 `/etc/nginx/sites-enabled/default` 避免占用 80。
- 建立最小权限共享组：`ssl-cert`，将 Nginx 用户与后续的 `hysteria` 加入该组；证书目录 `/etc/ssl/<DOMAIN>` 设 `750 root:ssl-cert`，`fullchain.pem`/`privkey.pem` 设 `640 root:ssl-cert`。
- 订阅目录 `/etc/nginx/sub` 设 `750 root:<NGINX_USER>`，`mihomo.yaml` 设 `640 root:<NGINX_USER>`（**绝对不要放进 webroot 或写入 `robots.txt`**）。
- 仅在 `net.ipv4.tcp_congestion_control != bbr` 或 `rmem_max/wmem_max < 16777216` 时补写温和 `sysctl`，**不覆写服务器原有更高优化值**；未经用户同意不开启 UFW、不创建 Swap。

### 模块 2：静态伪装站 + Nginx 两阶段配置
- 在 `/var/www/<DOMAIN>/` 放置零外链、无追踪脚本的纯 HTML/CSS/SVG 个人技术笔记站（含 `index.html`、`style.css`、两篇技术笔记、`favicon.svg`、`robots.txt`）。
- **阶段一**（签发证书前）：仅写 `80 default_server`（`return 444;`）、`80 <DOMAIN>`（`/.well-known/acme-challenge/` 指向 `/var/www/acme-challenge`，其余一律 `return 301 https://<DOMAIN>$request_uri;`——严禁明文 HTTP 输出订阅）与 `127.0.0.1:8080`。
- **阶段二**（证书落盘后）：追加 `127.0.0.1:8443 ssl proxy_protocol; http2 on;`：
  - `ssl_protocols TLSv1.3;`
  - 若 `openssl list -tls-groups` 含 `X25519MLKEM768`，设 `ssl_ecdh_curve X25519MLKEM768:X25519:prime256v1:secp384r1;`
  - 响应头：`Strict-Transport-Security` 与 `Alt-Svc 'h3=":443"; ma=86400' always;`
- **私密订阅路由** `location = /s/<SUB_TOKEN>`（同时写在 `8080` 与 `8443` 中）：
  - `alias /etc/nginx/sub/mihomo.yaml;`
  - `default_type "text/yaml; charset=utf-8";`
  - `Content-Disposition: attachment; filename="dual-vpn"; filename*=UTF-8''<URL_ENCODED_NAME_WITHOUT_YAML_SUFFIX>`（使用 `jq -sRr @uri` 生成，**不要带 `.yaml` 后缀**，Clash Verge Rev 卡片更美观）
  - `Profile-Web-Page-Url: https://<DOMAIN>`
  - `Profile-Update-Interval: 24`
  - `Cache-Control: no-store, no-cache, must-revalidate`
  - `X-Robots-Tag: noindex, nofollow`

### 模块 3：`acme.sh` 证书签发与自动续期
- 安装 `acme.sh`，执行 `--set-default-ca --server letsencrypt`。
- 使用 `--keylength ec-384`（HTTP-01 webroot）签发证书，并通过 `--install-cert -d <DOMAIN> --ecc` 绑定统一钩子 `/usr/local/sbin/reload-www-cert.sh`：
  - 重置 `/etc/ssl/<DOMAIN>/{,fullchain.pem,privkey.pem}` 为 `root:ssl-cert`（目录 `750`、文件 `640`）
  - 执行 `nginx -t && systemctl reload nginx`
  - 若 `hysteria-server` 为 `active` 则执行 `systemctl restart hysteria-server`
- 确认 `crontab -l` 已存在 `acme.sh --cron` 任务。

### 模块 4：Xray-core（TCP 443：`VLESS + XHTTP + REALITY`）
- 官方脚本安装最新稳定版，现场生成 `UUID`、`x25519` 密钥对、16 位 hex `shortId`（禁止空 `shortId`）、12 位随机路径 `XHTTP_PATH`（如 `/a1b2c3d4e5f6`）。
- 关键 JSON 字段：
  - `log`: `access: "none"`, `loglevel: "warning"`
  - `inbounds[0]`: `listen: "0.0.0.0"`, `port: 443`, `protocol: "vless"`, `clients: [{"id": "<UUID>"}]`（**绝不能加 `flow`**）
  - `streamSettings`:
    - `network: "xhttp"`, `xhttpSettings: {"path": "<XHTTP_PATH>", "mode": "auto"}`
    - `security: "reality"`, `realitySettings`:
      - `target: "127.0.0.1:8443"`, `xver: 1`
      - `serverNames: ["<DOMAIN>"]`
      - `privateKey: "<PRIVATE_KEY>"`, `shortIds: ["<SHORT_ID>"]`
      - `minClientVer: "0.0.0"`（**必须显式设置**）
      - `maxTimeDiff: 60000`（毫秒，防延时重放探测）
  - `outbounds`: 纯 IPv4 机器设 `domainStrategy: "UseIPv4"`（兼容提示见避坑清单）；路由屏蔽 `geoip:private`。
- 配置文件属主 `root:xray`、权限 `640`；运行 `xray run -test` 后启用启动 `xray`。

### 模块 5：Hysteria 2（UDP 443 + 持久化端口跳跃）
- 官方脚本安装 `hysteria-server`，执行 `usermod -aG ssl-cert hysteria` 并用 `su -s /bin/sh hysteria` 实测私钥可读。
- 生成 24 位字母数字随机强密码，写入 `/etc/hysteria/config.yaml`（`root:hysteria 640`）：
  - `listen: :443`（**严禁**配置 `masquerade.listenHTTP` / `listenHTTPS`）
  - `tls`: 共用 `/etc/ssl/<DOMAIN>/{fullchain,privkey}.pem`，`sniGuard: strict`
  - `bandwidth`: `up/down` 按用户 VPS 真实带宽设置（如 `100 mbps`），不要虚标
  - `masquerade`: `type: proxy`, `proxy: {url: "http://127.0.0.1:8080", rewriteHost: true}`
  - `outbounds`: `direct`（纯 IPv4 机器设 `mode: 4`）
  - `acl.inline`: 拦截 `127.0.0.0/8`、`::1/128`、`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`169.254.0.0/16`、`fc00::/7`、`fe80::/10`，最后 `direct(all)`
- 幂等持久化 `systemd` 单元 `/etc/systemd/system/hy2-port-hopping.service`：
  - `ExecStart`: `iptables -t nat -C ... || iptables -t nat -A PREROUTING -i <IFACE> -p udp --dport 20000:50000 -j DNAT --to-destination :443`
  - `ExecStop`: `iptables -t nat -D ... || true`

### 模块 6：Mihomo 完整订阅 YAML + `vpn-status` 工具
- **节点配置**：
  - TCP 节点：`network: xhttp`、`udp: true`、`packet-encoding: xudp`、`alpn: [h2]`、`xhttp-opts: {path, host, mode: auto}`、`reality-opts: {public-key, short-id, support-x25519mlkem768: true}`
  - UDP 节点：`type: hysteria2`、`port: 443`、`ports: 20000-50000`、`hop-interval: 30`、`up: "<CLIENT_UP> Mbps"`、`down: "<VPS_BW> Mbps"`、`sni: <DOMAIN>`、`skip-cert-verify: false`、`alpn: [h3]`
- **4 个精简功能组**（单节点美国 VPS 不建多余 AI / 媒体 / 自动测速分组）：
  - `🚀 节点选择`（默认 TCP，次选 UDP、`DIRECT`）
  - `🛑 广告拦截`（`REJECT`、`DIRECT`）
  - `🎯 全球直连`（`DIRECT`、`🚀 节点选择`）
  - `🐟 漏网之鱼`（`🚀 节点选择`、`DIRECT`）
- **10 份核心 `MetaCubeX/meta-rules-dat@meta` 二进制 `.mrs` 规则集**（源：`https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/...`，`interval: 86400`，避免冗余细分集拖慢订阅应用）：
  - `private`、`private_ip`、`ads`、`telegram_ip`、`apple_cn`、`microsoft_cn`、`games_cn`、`proxy`（`geosite/geolocation-!cn.mrs` 全量合集）、`cn_domain`、`cn_ip`
  - **关键顺序**：`<DOMAIN>` / `<SERVER_IP>/32` / `fastly.jsdelivr.net` 直连 → `private` → `ads` → `telegram_ip` → **`apple_cn`/`microsoft_cn`/`games_cn`（必须排在 `proxy` 前）** → `proxy` → `cn_domain`/`cn_ip` → `MATCH,🐟 漏网之鱼`
- **零 DNS 泄露结构**：
  - `sniffer`: 启用（`HTTP`/`TLS`/`QUIC`，`force-dns-mapping: true`，`parse-pure-ip: true`，`override-destination: true`）
  - `dns`: `ipv6: false`、`enhanced-mode: fake-ip`、`fake-ip-filter-mode: blacklist`、`respect-rules: true`、`default-nameserver: [223.5.5.5, 119.29.29.29]`、`proxy-server-nameserver` 与 `direct-nameserver` 用国内 IP-DoH (`https://223.5.5.5/dns-query`, `https://1.12.12.12/dns-query`)、`nameserver` 用**纯海外 IP-DoH** (`https://1.1.1.1/dns-query`, `https://8.8.8.8/dns-query`)、`nameserver-policy` 仅将 `private`/`cn_domain`/`apple_cn`/`microsoft_cn`/`games_cn`/`fastly.jsdelivr.net` 绑定国内 IP-DoH；`fake-ip-filter` 含局域网、`stun`、`ntp`、`<DOMAIN>` 与 `rule-set:private`。
- **`/usr/local/bin/vpn-status`**：支持无参总览、`--sub`、`--yaml`、`--logs`、`--help`，从实时配置文件和 `/etc/vpn-meta.env` 动态读取，不硬编码凭证。

---

## 三、2026 实战避坑红线清单（最关键，逐条必查）

1. **`acme.sh` 拒签 `ec-256`**：新版提示 `--keylength ec-256 is no longer recommended`，必须使用 **`--keylength ec-384`**。
2. **`xray x25519` 公钥字段改名**：Xray v25.10+ / v26.x 输出为 `Password (PublicKey): <值>`（而非旧版 `Public key:`），解析脚本必须兼容 `/^(Password|Public[ ]?[Kk]ey)/`。
3. **Xray v26.7.11+ 默认拦截 Mihomo**：Mihomo 握手硬编码客户端版本 `1.8.2`，Xray 留空 `minClientVer` 会默认要求 `>= 26.3.27` 导致超时；服务端必须显式配置 **`"minClientVer": "0.0.0"`**。
4. **Xray v26.9.8+ 强制 `X25519MLKEM768`（最隐蔽的超时元凶）**：
   - Xray 服务端若收不到 `X25519MLKEM768` key share 会静默回落伪装站，客户端表现为 `Timeout`；
   - **三处必须同时对齐**：① Mihomo 订阅写 `support-x25519mlkem768: true`；② VPS 的 Nginx 配合 OpenSSL 3.5+，若显式写了 `ssl_ecdh_curve`，必须包含 `X25519MLKEM768`（如 `X25519MLKEM768:X25519:prime256v1:secp384r1`）；③ 实测用 `openssl s_client -groups X25519MLKEM768` 验证协商成功。
5. **Xray v26.12+ 客户端测试 JSON 格式变更**：`settings.vnext` 已被移除，编写临时客户端测试配置时必须把 `address`、`port`、`id`、`encryption` **扁平放在 `settings` 下**。
6. **`XHTTP` 与 `XTLS-Vision` 互斥**：`clients` 里严禁写 `flow`，Mihomo 侧建议配 `packet-encoding: xudp` 并把 `alpn` 收敛为 `[h2]`。
7. **`proxy_protocol` 不可与 Hy2 反代共用端口**：Nginx `8443` 开了 `proxy_protocol`，必须另开 `127.0.0.1:8080` 给 Hysteria 2 `masquerade.type: proxy`；且 Hysteria 2 绝对不能写 `listenHTTP` / `listenHTTPS` 抢占 TCP 80/443。
8. **Nginx 订阅 `Content-Disposition` 细节**：若给订阅名加了 `.yaml`，Clash Verge Rev 卡片会直接把 `.yaml` 渲染出来不好看，应去掉 `.yaml` 后缀并用 RFC 5987 `filename*=UTF-8''...`。
9. **防 DNS 泄露与避免死循环**：开启 `respect-rules: true` 时**必须**配 `proxy-server-nameserver`；国内直连解析必须只通过 `nameserver-policy` 限定在国内规则集，主 `nameserver` 必须为纯海外 IP-DoH，避免 `cn_ip` 判定时把海外域名发往国内 DNS。
10. **AliDNS `223.5.5.5/dns-query` 测试误判提示**：该端点要求 RFC 8484 二进制 `application/dns-message`（Mihomo 原生支持），若用 `curl -H 'accept: application/dns-json'` 测试会返回 `400`，切勿误判为不可用。

---

## 四、交付前强制端到端验收清单

AI 完成部署后必须逐项执行并看到预期结果，才能宣布完成：

1. `nginx -t` 与 `/usr/local/bin/xray run -test -c /usr/local/etc/xray/config.json` 均通过。
2. `systemctl is-active` 与 `is-enabled` 检查 `nginx`、`xray`、`hysteria-server`、`hy2-port-hopping` 全部为 `active` / `enabled`。
3. `ss -tulnp` 确认 TCP `80`/`443`/`8080`/`8443`/SSH 及 UDP `443` 监听准确，且 `iptables -t nat -S PREROUTING` 仅含 1 条 UDP 跳跃 DNAT 规则。
4. `http://<DOMAIN>` 及 `http://<DOMAIN>/s/<TOKEN>` 返回 `301` 跳 HTTPS；`http://<IP>` 返回空响应（`444`）；`https://<DOMAIN>/s/invalid` 返回 `404`。
5. `curl -sI --tlsv1.3 --http2 https://<DOMAIN>` 返回 `HTTP/2 200`、Let's Encrypt 有效证书、`Alt-Svc: h3=":443"; ma=86400`；`openssl s_client -groups X25519MLKEM768` 输出 `Negotiated TLS1.3 group: X25519MLKEM768` 与 `Verify return code: 0 (ok)`。
6. 启动临时 Xray 客户端（扁平 `settings`）穿透 `VLESS+XHTTP+REALITY`：`http://www.gstatic.com/generate_204` 返回 `204`，`https://api.ipify.org` 返回目标 VPS 公网 IP（测完立即销毁临时进程与文件）。
7. `python3` 解析 `/etc/nginx/sub/mihomo.yaml` 并交叉校验 `proxies=2, groups=4, providers=10, rules=14` 及 `nameserver-policy` 引用全部合法。
8. 从用户本地无代理环境（`curl --noproxy '*'`）实测拉取订阅返回 `200 OK`，确认含无 `.yaml` 后缀的 UTF-8 `Content-Disposition`、`Profile-Web-Page-Url`、`Profile-Update-Interval: 24`。
9. 演练执行 `/usr/local/sbin/reload-www-cert.sh` 退出码为 `0` 且服务均保持 `active`，测试 `vpn-status` 各子命令无报错。

---

## 五、最终交付给用户的内容

1. 裸连订阅链接（`https://<DOMAIN>/s/<TOKEN>`）
2. 安全组最终需保留的 5 条入站规则表（TCP SSH / TCP 80 / TCP 443 / UDP 443 / UDP 跳跃范围）
3. `vpn-status` 用法速查
4. 客户端防 DNS 泄露 3 步提醒（Clash Verge Rev 开启服务模式 TUN + 严格路由、关闭 `IPv6` 与 `DNS 覆写`、关闭浏览器内置安全 DNS，并访问 `browserleaks.com/dns` 验收）
