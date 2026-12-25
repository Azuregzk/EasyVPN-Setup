# VPS 双线路原生代理与伪装站 — 完整使用与外部配置手册

> 本手册适用于通过 [`deploy-dual-vpn.sh`](./deploy-dual-vpn.sh) 部署的 **Debian 12 / 13 原生双线路代理方案**（零面板、总常驻内存仅约 30 MB）。文档中的所有域名与 IP 均为示例占位符，请替换为你自己的真实信息。

---

## 一、架构速览

| 公网入口 | 接管程序 | 功能说明 |
| :--- | :--- | :--- |
| **TCP `80`** | Nginx | 处理 Let's Encrypt HTTP-01 自动续期验证；正常访问强制 `301` 跳转 HTTPS；未知 IP/域名直接 `444` 断开 |
| **TCP `443`** | Xray-core | `VLESS + XHTTP + REALITY`（Self-Steal + `X25519MLKEM768` + `maxTimeDiff: 60000`）；未认证访问回落本机 Nginx `127.0.0.1:8443` |
| **UDP `443`** | Hysteria 2 | 基准 QUIC / HTTP/3 端口；未认证探测反代本机 Nginx `127.0.0.1:8080`，与 TCP 伪装站内容完全一致 |
| **UDP `20000-50000`** | iptables DNAT | 持久化 `systemd` 服务转发至 UDP `443`，实现客户端端口跳跃、缓解运营商单端口 UDP 限速 |

---

## 二、第一部分：Cloudflare 域名解析设置

1. 登录 Cloudflare，进入你的域名（例如 `example.com`）→ **DNS → 记录**。
2. 点击 **添加记录**：
   - **类型**：`A`
   - **名称**：建议使用贴合个人技术站的普通子域名（如 `www`、`lab`、`docs`，避免 `vpn`、`proxy`、`node` 等明显特征词），保留根域名 `@` 作他用
   - **IPv4 地址**：你的 VPS 公网 IPv4（如 `203.0.113.10`）
   - **代理状态**：**务必关闭橙色云朵，保持灰色「仅 DNS」**
   - **TTL**：`自动`
3. **为什么不能开橙色云朵 CDN？**
   - `REALITY` 和 `Hysteria 2` 必须客户端直连源站 IP；开启橙色云朵会导致两条主线路立刻失效。
   - 保持灰云（仅 DNS）虽然**不会隐藏源站 IP**，但赋予了你合法 SSL 证书、全栈自洽伪装站、HTTPS 裸连订阅以及极快的直连延迟。
   - **终极备用思路**：若未来极端情况源站 IP 被墙，可另开一个子域名（如 `cf.example.com`）点亮橙云，加一条走 CDN 的备用线（最好配合新 IP 使用）。

---

## 三、第二部分：VPS 控制面板安全组设置

### 1. 部署前
- 确保云厂商安全组临时放行 **TCP `80`**、**TCP `443`** 及你的 **SSH 端口**（也可临时全开以便调试）。

### 2. 部署与客户端验证完成后（务必收紧为以下 5 条入站规则）

| 协议 | 端口范围 | 用途 | 备注 |
| :--- | :--- | :--- | :--- |
| **TCP** | `<你的SSH端口>` | SSH 远程管理 | **务必保留，切勿误关**；可按需限定来源 IP |
| **TCP** | `80` | ACME HTTP-01 自动续期 & HTTP → HTTPS 跳转 | 保留以保障每 60 天自动续期畅通 |
| **TCP** | `443` | VLESS + XHTTP + REALITY & HTTPS 伪装站 | TCP 主线路 & HTTPS 裸连订阅入口 |
| **UDP** | `443` | Hysteria 2 & HTTP/3 伪装站 | UDP 主线路基准端口 |
| **UDP** | `20000-50000` | Hysteria 2 端口跳跃（DNAT → UDP 443） | 抗运营商 UDP 单端口限速 |

> 注：本机内部端口 `127.0.0.1:8080` 与 `127.0.0.1:8443` 仅监听回环地址，**不需要**也不应该在安全组开放。

---

## 四、第三部分：运行一键安装脚本与日常维护

### 1. 在全新 Debian 12 / 13 VPS 上运行
将 `deploy-dual-vpn.sh` 上传至服务器后执行（按需替换环境变量）：

```bash
chmod +x deploy-dual-vpn.sh
sudo DOMAIN="www.example.com" \
     SUB_NAME="MyVPS-洛杉矶双线" \
     VPS_BW_MBPS=100 \
     CLIENT_UP_MBPS=40 \
     bash deploy-dual-vpn.sh
```

> - `VPS_BW_MBPS`：填你的 VPS 真实带宽上限（不要虚标过大，避免 Hysteria 2 暴力发包触发限速）。
> - `CLIENT_UP_MBPS`：填你本地宽带实际常用上行带宽（一般 30–50 Mbps 即可）。
> - 脚本末尾会自动完成服务、证书回落、`X25519MLKEM768` 握手、真实 `XHTTP+REALITY` 隧道与续期钩子演练。

### 2. 日常状态查询工具 `vpn-status`
随时 SSH 登录 VPS 后直接运行：

```bash
vpn-status          # 总览服务状态、内存、端口、DNAT、证书剩余天数、双线凭证、订阅与安全组清单
vpn-status --sub    # 仅输出裸连订阅链接
vpn-status --yaml   # 输出完整的 Mihomo YAML 订阅文件内容
vpn-status --logs   # 查看 xray、hysteria-server、nginx 最近 20 行日志
```

### 3. 常用服务维护命令
```bash
systemctl restart xray hysteria-server nginx
systemctl status hy2-port-hopping
crontab -l                               # 确认 acme.sh --cron 存在
/usr/local/sbin/reload-www-cert.sh       # 手动演练证书权限修正与服务重载
```

---

## 五、第四部分：Clash Verge Rev / Mihomo 客户端设置

### 1. 导入裸连订阅
- 复制 `vpn-status --sub` 输出的 `https://www.example.com/s/<随机Token>` 链接。
- 在 Clash Verge Rev → **订阅** → 粘贴链接并导入（**无需先开 VPN，强制 HTTPS 裸连直拉**）。
- 导入后卡片自动显示为不含 `.yaml` 后缀的中文名称（如 `MyVPS-洛杉矶双线`），右键卡片可点击 **主页** 直达伪装站，每 24 小时自动检查更新。

### 2. 订阅内置的 4 个精简分组与日常用法
- **`🚀 节点选择`**（默认 **`TCP · VLESS-XHTTP`**）：日常浏览、AI、GitHub、流媒体统一走此组；遇 TCP 封锁严重或大流量下载时，手动切换为 **`UDP · Hysteria2`**。
- **`🛑 广告拦截`**（默认 `REJECT`）：如误伤某个网页可临时切为 `DIRECT`。
- **`🎯 全球直连`**（默认 `DIRECT`）：局域网、国内域名/IP、国区 Apple/Microsoft/游戏 CDN 及 VPS 自身全部直连。
- **`🐟 漏网之鱼`**（默认跟随 `🚀 节点选择`）：兜底未收录海外域名。

> 提示：首页卡片的 **「规则入口」** 下拉框只是快速查看/修改这 4 个分组各自出口的切换器，不会影响其他组的分流逻辑。

### 3. 防 DNS 泄露客户端必做清单（关键）
订阅文件已内置 **`fake-ip` + `respect-rules: true` + 纯海外 IP-DoH (`1.1.1.1` / `8.8.8.8`) + 国内规则集定向解析 + `sniffer` 嗅探**，只需在 Clash Verge Rev 客户端完成以下开关核对：

1. **开启「服务模式」与「虚拟网卡（TUN）模式」**（关闭「系统代理」即可）。
2. **进入 TUN 设置**：
   - `自动设置全局路由`：**开**
   - `严格路由（Strict Route）`：**开**（封死 Windows 智能多宿主并发 DNS 泄露）
   - `自动选择流量出口接口`：**开**
   - `DNS 劫持`：`any:53`
   - `DNS 模式`：`Auto`
   - `TUN 模式堆栈`：`GVisor`（稳）或 `Mixed`（吞吐更快）
3. **Clash 基础设置**：
   - **`DNS 覆写`**：**必须关闭**（避免覆盖订阅里的零泄露 DNS 配置）
   - **`IPv6`**：**关闭**（VPS 为纯 IPv4 时避免本地双栈 IPv6 侧漏）
4. **关闭浏览器内置「安全 DNS（DoH）」**：
   - Edge：`edge://settings/privacy` → 关闭“使用安全 DNS”
   - Chrome：`chrome://settings/security` → 关闭“使用安全 DNS”
5. **验收测试**：访问 `https://browserleaks.com/dns` 或 `https://ipleak.net`，结果中**只应出现 Cloudflare / Google 等海外 DNS，不得出现国内运营商/阿里/腾讯 IP**。

---

## 六、第五部分：后续部署自己的网站

本架构已将订阅文件独立存放在 `/etc/nginx/sub/mihomo.yaml`，与网页目录完全解耦：

1. **静态网站（最推荐：Astro / Hugo / Hexo / VitePress / 纯 HTML）**
   - 直接清空并替换 `/var/www/<DOMAIN>/` 目录内容即可，**无需改动 Nginx**，TCP 与 UDP 伪装同步更新。
2. **轻量动态网站（Go / Node / Python）**
   - 后端仅监听回环地址（如 `127.0.0.1:3000`），修改 `/etc/nginx/conf.d/<DOMAIN>.conf` 中 `8080` 与 `8443` 的 `location /` 为 `proxy_pass http://127.0.0.1:3000;`，随后执行 `nginx -t && systemctl reload nginx`。
3. **绝不能动的 4 处配置**
   - `listen 127.0.0.1:8443 ssl proxy_protocol;` 与 `http2 on;`
   - `ssl_protocols TLSv1.3;` 与 `ssl_ecdh_curve X25519MLKEM768:...;`
   - `location = /s/<SUB_TOKEN>` 订阅块
   - 80 端口中的 `/.well-known/acme-challenge/`
4. **小内存 VPS 红线（~1GB RAM，无 Swap）**
   - 不要在同一台 VPS 上装 MySQL / PostgreSQL / Java / 重型 WordPress / Docker 全家桶，以防 OOM 杀掉代理服务。公开高流量站点推荐直接用 **Cloudflare Pages** 绑定根域名 `example.com`，与节点子域名彻底隔离。

---

## 七、第六部分：本地 SSH 维护与安全习惯

1. 本机 `~/.ssh/config` 推荐示例（域名迁至子域名后记得更新 `HostName`）：
   ```sshconfig
   Host MyVPS
       HostName www.example.com
       Port <你的SSH端口>
       User root
       IdentityFile ~/.ssh/MyVPS
   ```
2. 如遇 `REMOTE HOST IDENTIFICATION HAS CHANGED` 提示（通常是同一 IP 重装系统导致），确认是自己重装后执行 `ssh-keygen -R "[<IP或域名>]:<端口>"` 清理旧记录再重连。
3. **切勿开着「这台 VPS 自己的代理」SSH 登它自己**（重启代理服务会立即断连）；如手头有其他无关的备用代理节点，运维 SSH 时顺手通过第三方节点中转会更流畅稳定。
