# VPS TCP-UDP双线路代理与自偷伪装站 - 脚本使用指南

![License](https://img.shields.io/github/license/Azuregzk/EasyVPN-Setup?style=flat-square)
![Stars](https://img.shields.io/github/stars/Azuregzk/EasyVPN-Setup?style=flat-square)
![Last Commit](https://img.shields.io/github/last-commit/Azuregzk/EasyVPN-Setup?style=flat-square)
![OS](https://img.shields.io/badge/Debian-12%20%7C%2013-A81D33?style=flat-square&logo=debian&logoColor=white)
![TCP](https://img.shields.io/badge/TCP-VLESS%20%2B%20XHTTP%20%2B%20REALITY-2563EB?style=flat-square)
![UDP](https://img.shields.io/badge/UDP-Hysteria%202-10B981?style=flat-square)
![Client](https://img.shields.io/badge/Client-Mihomo%20%2F%20Clash-F59E0B?style=flat-square)
![Client](https://img.shields.io/badge/Server-Xray+Hysteria2-F59E0B?style=flat-square)

> 通过 [`deploy-dual-vpn.sh`](./deploy-dual-vpn.sh) 部署的 **Debian 12 / 13 原生双线路代理方案**（零面板、总常驻内存仅约 30 MB）。文档中的所有域名与 IP 均为示例占位符，使用时请替换为实际信息。

---

## 架构速览

| 公网入口 | 接管程序 | 功能说明 |
| :--- | :--- | :--- |
| **TCP `80`** | Nginx | 处理 Let's Encrypt HTTP-01 自动续期验证；正常访问强制 `301` 跳转 HTTPS；未知 IP/域名直接 `444` 断开 |
| **TCP `443`** | Xray-core | `VLESS + XHTTP + REALITY`（Self-Steal + 60秒窗口防重放）；未认证访问反代到本机 Nginx `127.0.0.1:8443` |
| **UDP `443`** | Hysteria 2 | 基准 QUIC / HTTP/3 端口；未认证访问透传到本机 Nginx `127.0.0.1:8080`，与 TCP 伪装站内容完全一致 |
| **UDP `20000-50000`** | iptables DNAT | 持久化 `systemd` 服务转发至 UDP `443`，实现客户端端口跳跃、缓解运营商单端口 UDP 限速 |

---

<br>

## 搭建步骤

### 第一步：域名解析设置

- **添加记录**：
   - **类型**：`A`
   - **名称**：建议使用贴合个人技术站的普通子域名（如 `www`、`lab`、`docs`，避免 `vpn`、`proxy`、`node` 等明显特征词），保留根域名 `@` 作他用
   - **IPv4 地址**：你的 VPS 公网 IPv4（如 `203.0.113.10`）
   - **代理状态**：**务必关闭橙色云朵，保持灰色「仅 DNS」**
   - **TTL**：`自动`
- **注：若使用Cloudflare需关闭CDN功能（橙色云朵）**
   - `REALITY` 和 `Hysteria 2` 必须客户端直连源站 IP；开启橙色云朵会导致两条主线路失效。

   - **备用（脚本未实现）**：若极端情况源站 IP 被墙，可另开一个子域名（如 `cf.example.com`），加一条走 CDN 回源的备用线（最好同时更换服务器 IP）。

---

<br>

### 第二步：VPS 安全组设置

**确保云厂商安全组放行以下 5 条入站规则。**

| 协议 | 端口范围 | 用途 | 备注 |
| :--- | :--- | :--- | :--- |
| **TCP** | `<SSH端口>` | SSH 远程管理 | 可按需限定来源 IP |
| **TCP** | `80` | ACME HTTP-01 自动续期 & HTTP → HTTPS 跳转 | 保留以保障每 60 天自动续期畅通 |
| **TCP** | `443` | VLESS + XHTTP + REALITY & HTTPS 伪装站 | TCP 主线路 & HTTPS 裸连订阅入口 |
| **UDP** | `443` | Hysteria 2 & HTTP/3 伪装站 | UDP 主线路基准端口 |
| **UDP** | `20000-50000` | Hysteria 2 端口跳跃（DNAT → UDP 443） | 抗运营商 UDP 单端口限速 |

> 注：本机内部端口 `127.0.0.1:8080` 与 `127.0.0.1:8443` 仅监听回环地址，**不需要**也不应该在安全组开放。

---

<br>

### 第三步：运行一键安装脚本

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/Azuregzk/EasyVPN-Setup/refs/heads/main/deploy-dual-vpn.sh)"
```

> **执行说明：**
> - `DOMAIN`：**必填**，已准备好解析记录的子域名。
> - `SUB_NAME`：导入 Clash 后显示的订阅名称（默认 `MyVPS`）。
> - `VPS_BW_MBPS`：填你的 VPS 真实带宽上限（默认 `100`，不要虚标过大，避免 Hysteria 2 暴力发包触发限速）。
> - `CLIENT_UP_MBPS`：填你本地宽带实际常用上行带宽（默认 `40`，一般 `30–50` 即可）。
> - 其他可选参数：
>   - `HOP_RANGE`（默认 `20000-50000`）
>   - `ACME_EMAIL`（默认 `admin@<根域名>`）
>   - 公网 IP、网卡与 SSH 端口均会自动检测

<br>

自定义参数版（按需修改变量）
```bash
sudo DOMAIN="www.example.com" SUB_NAME="MyVPS" VPS_BW_MBPS=100 CLIENT_UP_MBPS=40 bash -c "$(curl -fsSL https://raw.githubusercontent.com/Azuregzk/EasyVPN-Setup/refs/heads/main/deploy-dual-vpn.sh)"
```

---

<br>

### 第四步：Clash Verge Rev / Mihomo 客户端设置

#### 1. 导入订阅
- 复制 `vpn-status --sub` 输出的 `https://www.example.com/s/<随机Token>` 订阅链接。
- 在 Clash → **订阅** → 粘贴链接并导入（**无需通过代理订阅**）。
- 订阅会下载分流规则，速度可能会较慢。
- 导入后卡片自动显示中文名称（如 `MyVPS`），右键卡片可点击 **主页** 直达伪装站，每 24 小时自动检查更新。

#### 2. 订阅内置的 4 个分组与日常用法
- **`🚀 节点选择`**（默认 **`TCP · VLESS-XHTTP`**）：日常浏览统一走此组；遇 TCP 封锁严重或大流量下载时，手动切换为 **`UDP · Hysteria2`**。
- **`🛑 广告拦截`**（默认 `REJECT`）：如误伤某个网页可临时切为 `DIRECT`。
- **`🎯 全球直连`**（默认 `DIRECT`）：局域网、国内域名/IP、国区 Apple/Microsoft/游戏 CDN 及 VPS 自身全部直连。
- **`🐟 漏网之鱼`**（默认跟随 `🚀 节点选择`）：兜底未收录海外域名。

#### 3. 防 DNS 泄露（关键）
订阅文件已内置 **`fake-ip` + `respect-rules: true` + 纯海外 IP-DoH (`1.1.1.1` / `8.8.8.8`) + 国内规则集定向解析 + `sniffer` 嗅探**，只需在 Clash Verge Rev 客户端完成以下开关核对：

1. **开启「服务模式」与「虚拟网卡（TUN）模式」（关闭「系统代理」）**。
2. **进入 TUN 设置**：
   - `自动设置全局路由`：**开**
   - `严格路由（Strict Route）`：**开**（Windows 智能多宿主并发会导致 DNS 泄露）
   - `自动选择流量出口接口`：**开**
   - `DNS 劫持`：`any:53`
   - `DNS 模式`：`Auto`
   - `TUN 模式堆栈`：`GVisor`（兼容性更高）或 `Mixed`（吞吐更快）
3. **Clash 基础设置**：
   - **`DNS 覆写`**：**必须关闭**（防止覆盖订阅里的 DNS 配置）
   - **`IPv6`**：**关闭**（当 VPS 只有 IPv4 没有IPv6 时会泄露）
4. **关闭浏览器内置「安全 DNS（DoH）」**：
   - Edge：`edge://settings/privacy` → 关闭“使用安全 DNS”
   - Chrome：`chrome://settings/security` → 关闭“使用安全 DNS”
5. **验收测试**：访问 `https://browserleaks.com/dns` 或 `https://ipleak.net`，结果中**只应出现 Cloudflare / Google 等海外 DNS，不得出现国内运营商/阿里/腾讯 IP**。

---

<br>

## 日常状态查询工具 `vpn-status`
随脚本安装的查询工具。

```bash
vpn-status          # 总览服务状态、内存、端口、DNAT、证书剩余天数、双线凭证、订阅与安全组清单
vpn-status --sub    # 仅输出Clash订阅链接
vpn-status --yaml   # 输出完整的 Mihomo YAML 订阅文件内容
vpn-status --logs   # 查看 xray、hysteria-server、nginx 最近 20 行日志
```

## 常用服务维护命令
```bash
systemctl restart xray hysteria-server nginx     # 重启
systemctl status hy2-port-hopping                # 查询
crontab -l                                       # 确认 acme.sh --cron 存在
/usr/local/sbin/reload-www-cert.sh               # 证书权限修正与服务重载
```

---
<br>

## 后续
### 部署自己的网站
脚本已将订阅文件独立存放在 `/etc/nginx/sub/mihomo.yaml`，与网页目录解耦：

1. **静态网站**
   - 直接清空并替换 `/var/www/<DOMAIN>/` 目录内容即可，**无需改动 Nginx**，TCP 与 UDP 伪装同步更新。
2. **轻量动态网站**
   - 后端仅监听回环地址（如 `127.0.0.1:3000`），修改 `/etc/nginx/conf.d/<DOMAIN>.conf` 中 `8080` 与 `8443` 的 `location /` 为 `proxy_pass http://127.0.0.1:3000;`，随后执行 `nginx -t && systemctl reload nginx`。
3. **不能改动的配置**
   - `listen 127.0.0.1:8443 ssl proxy_protocol;` 与 `http2 on;`
   - `ssl_protocols TLSv1.3;` 与 `ssl_ecdh_curve X25519MLKEM768:...;`
   - `location = /s/<SUB_TOKEN>` 订阅块
   - 80 端口中的 `/.well-known/acme-challenge/`
4. **注意VPS性能**
   - 搭建VPN的服务器一般性能都不高，不建议部署 MySQL / PostgreSQL / Java / 重型 WordPress / Docker 等。
