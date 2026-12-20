# 对标 FlClash 的产品需求矩阵与里程碑规划

本文档对照 [`concord-net/FlClash`](https://github.com/concord-net/FlClash) 的真实模块与工程能力，结合 `oro-proxy` 的定位（通用全平台代理 + 一等支持 `tsubasa` + 后续接入 Oro 生态），拆解需求优先级与交付里程碑。

---

## 一、需求总览矩阵

### 1. 协议与出站能力
- **P0**：主流代理协议全支持（VLESS + Reality、VMess、Trojan、Shadowsocks、Hysteria2、TUIC、WireGuard、SOCKS5、HTTP）。
- **P0**：**一等公民支持 `tsubasa` 协议**（支持 `tsubasa://` 链接解析、Streams BBR、GF(256) FEC、多路径端口跳跃、QUIC/DTLS/TLS 混淆、TCP/TLS 自动回落、Idle Quiesce 移动端省电）。
- **P1**：链式代理（Dialer Proxy / 前置代理）、自定义节点可视化创建与编辑。
- **P2**：与 Oro 生态（Agent ↔ VPS）协同的专用加速策略与端点自动发现。

### 2. 订阅、Profile 与覆写系统
- **P0**：远端订阅 URL 导入（兼容 Clash YAML、sing-box JSON、Base64 节点列表、`tsubasa://` 单链）、本地文件导入、Deep Link（`oroproxy://` / `clash://` / `tsubasa://`）导入。
- **P0**：定时自动更新订阅、解析并展示 `Subscription-Userinfo`（已用流量、总流量、到期时间）。
- **P1**：Profile 源码编辑与预览、**覆写系统（Override）**——支持在不改上游订阅的前提下追加自定义规则、自定义节点（例如把自己的 `tsubasa` VPS 节点无缝混编进机场订阅策略组！）、自定义代理组与覆写脚本。
- **P1**：WebDAV 与本地加密压缩包备份/恢复（跨设备同步 Profile 与规则）。

### 3. 路由、策略组与 DNS
- **P0**：三种出站模式一键切换：**规则（Rule） / 全局（Global） / 直连（Direct）**。
- **P0**：完整策略组支持：`Selector`（手动选择）、`URLTest`（自动选最快）、`Fallback`（故障转移）、`LoadBalance`（负载均衡），支持单节点与整组并发延迟测试。
- **P0**：规则引擎支持 `DOMAIN` / `DOMAIN-SUFFIX` / `DOMAIN-KEYWORD` / `IP-CIDR` / `GEOIP` / `GEOSITE` / `RULE-SET`（二进制 `.srs` 极省内存，适配 iOS）/ `PROCESS-NAME`。
- **P0**：精细化 DNS 引擎：FakeIP、DoH/DoT/DoQ、国内外分流 DNS、防泄漏、Sniffer 协议嗅探（TLS SNI / HTTP / QUIC）、完整 IPv6 支持与开关。
- **P1**：按应用分流（Android Per-App 白/黑名单，桌面端进程分流 UI）、On-Demand 按需连接（如指定 Wi-Fi SSID 自动直连/断开）。

### 4. 网络接管与平台特权服务
- **P0**：**System Proxy（系统代理）+ TUN 虚拟网卡双模无缝切换**。
- **P0**：桌面端统一 **Rust 特权 Helper Service**（Windows Service / macOS LaunchDaemon / Linux systemd），具备：
  - Peer/ACL 本地通信鉴权，杜绝无授权本地 HTTP 控制面风险；
  - 托管 TUN 启停、系统路由/DNS 修改与防火墙放行；
  - 崩溃或强杀后的网络状态自愈（不遗留脏系统代理/脏路由）。
- **P0**：iOS `NEPacketTunnelProvider`（严格控制内存 < 35–40 MiB，留足 50 MiB 安全余量，支持 Wi-Fi ↔ 5G 切换）。
- **P1**：Android `VpnService` + Quick Settings Tile + 局域网/私有网段自动绕过。

### 5. 可观测性与诊断（Ops 级体验）
- **P0**：仪表盘（Dashboard）：开关状态、当前出站节点、实时上下行速率、累计/今日流量统计、一键测速。
- **P0**：实时 **Connections（活跃连接）** 列表：显示目标域名/IP、来源进程、命中规则、出站链、流量与耗时，支持搜索过滤与手动断开。
- **P0**：实时 **Logs（日志流）** 面板：按级别过滤、关键词搜索、一键导出诊断包。
- **P1**：**Requests & DNS 查询追踪面板**、`tsubasa` 专属传输质量卡片（RTT / 丢包率 / FEC 修复率 / 多路径状态 / UDP+BBR vs TCP 回落指示）、内存与核心健康监控、可编排 Dashboard 卡片。

### 6. 桌面与移动端原生体验
- **P0**：桌面系统托盘/菜单栏（快速切换模式、开关代理/TUN、切换节点）、开机自启、静默启动。
- **P0**：全平台自动化 CI/CD 构建、签名与发布（GitHub Actions + Release）。
- **P1**：全局快捷键（桌面）、中英双语（i18n）、浅色/深色/动态主题、应用内自动更新。

---

## 二、分阶段里程碑建议

| Milestone | 阶段名称 | 核心交付目标 |
| :--- | :--- | :--- |
| **M0** | **架构冻结与底座搭建** | 完成核心引擎/UI 技术栈拍板、Monorepo 工程脚手架、CI 流水线、`oro-core` 编译出全平台产物（桌面二进制 + `XCFramework` + `AAR`） |
| **M1** | **核心联通与 `tsubasa` 一等集成** | `oro-core` 内置 `tsubasa` Outbound 并跑通与 `tsubasa-tun` 服务端的自动化互操作测试；实现 Clash YAML / `tsubasa://` 订阅转换、规则引擎、FakeIP DNS 与基础 CLI 验证 |
| **M2** | **全平台 MVP 客户端可用** | macOS / Windows x64（含 Rust 特权 Helper + System Proxy/TUN）、iOS（`NEPacketTunnelProvider` 内存达标）、Android（`VpnService`）全部跑通日常使用：仪表盘、订阅、策略组、测速、连接表与日志 |
| **M3** | **对标 FlClash 的产品级打磨** | 覆写系统（含把 `tsubasa` 节点混编进通用订阅）、DNS/请求追踪面板、`tsubasa` 质量评分卡、WebDAV 同步、分应用/按需规则、全局热键、签名分发与自动更新 |
| **M4** | **Oro 生态集成（远期）** | 接入 Oro 账号体系、云端订阅下发、AI/Agent ↔ VPS 专属路由与风控自检 |
