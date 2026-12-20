# Oro Proxy V1/V2 产品需求规格与里程碑规划

- **状态**：Accepted（V1 范围已冻结）
- **日期**：2026-12-21
- **关联架构文档**：[RFC-0001](../architecture/0001-vision-and-architecture-rfc.md)

## 1. 产品定位与范围边界

### V1 In-Scope
- **协议与出站**：一等支持 `AFK-in-RL/tsubasa` 单协议（保留可插拔 Outbound 架构边界），覆盖 Streams BBR、GF(256) FEC + HARQ、多路径端口跳跃、外层混淆与 TCP/TLS 自动回落。
- **客户端核心体验**：对标 FlClash 的流量接管（System Proxy / TUN）、路由模式（Rule / Global / Direct）、策略组、二进制 `.srs` 规则集自动更新、桌面 Rust 特权服务与实时可观测能力。
- **目标平台**：macOS 14+、iOS 17+、Windows x64（P0 高频主力），Android 8.0+（P1 精简可用），兼顾 Linux。
- **服务端完整交付**：同仓交付单机部署（`oro-node` + 预编译 `tsubasa-tun`）以及 CLI 与 Web/API 共存的多节点集中管理与订阅汇聚能力（`oro-control` + `oro-ctl`）。

### V2 / Out-of-Scope（明确后置）
- 多 Profile 切换与 JavaScript / YAML 覆写脚本（Override）。
- VLESS / VMess / Trojan / Hysteria2 等多协议配置 UI 与 Clash YAML 订阅转换器。
- DNS 查询追踪面板、按日/按节点历史流量统计（Usage）、桌面端图形化应用勾选器。
- iOS 桌面小组件、快捷指令（Shortcuts）与游戏模式专用传输档位（RFC 4787 Full-Cone NAT 细粒度调优与 FakeIP 排除预设）。
- Oro 云端账号体系、计费与商业化协议替换/授权落地。

## 2. 功能需求规格

### 2.1 流量模型与网络接管（两个正交维度）
- **流量接管方式（Inbound）**：
  - 桌面端支持 **System Proxy（系统代理）** 与 **TUN（虚拟网卡）** 无缝切换。
  - 移动端（iOS / Android）原生采用系统 VPN/TUN 模式。
- **出站路由模式（Outbound）**：
  - 支持 **Rule（规则）**、**Global（全局）**、**Direct（直连）** 三种模式一键切换。
- **平台特权治理**：
  - 桌面端由独立 Rust 服务 `oro-helper` 托管 TUN、路由、DNS 与防火墙规则，基于 Unix Domain Socket / Named Pipe 实施 Peer/ACL 鉴权，并具备进程崩溃后的网络状态回滚自愈能力。
  - iOS `NEPacketTunnelProvider` 稳态内存目标低于 30 MiB，支持 Wi-Fi 与 5G 无缝切换。

### 2.2 节点池、远端订阅与策略组
- **节点导入（V1）**：支持手动录入、`tsubasa://` 单链接导入，以及远端订阅 URL（每行一条 `tsubasa://` 链接，兼容上游格式）定时拉取与一键刷新；采用统一全局节点池（按手工节点与订阅源分组显示）。
- **策略组（V1）**：
  - 支持 `Selector`、`URLTest`、`Fallback`、`LoadBalance`，支持单节点与整组并发延迟测试及断线自动故障转移。
  - 开箱预设 `默认出口`、`AI 专线`、`国内直连` 三个分组，同时允许用户新增自定义策略组。

### 2.3 规则引擎、`.srs` 自动更新与 DNS
- **规则引擎**：支持 Domain、Domain-Suffix、Domain-Keyword、IP-CIDR、二进制 `.srs` Rule-Set（数据源对接 `SagerNet/sing-geosite`、`SagerNet/sing-geoip`、`MetaCubeX/meta-rules-dat`）与桌面端 `PROCESS-NAME`。
- **规则集自动更新**：
  - 客户端内置基础 `.srs` 基线，防止首次离线启动死锁；
  - 支持用户配置更新周期（手动 / 每日 / 每周，默认每周），校验哈希后原子替换并热重载；
  - 用户自定义规则优先级始终高于社区规则集。
- **按应用/进程分流边界**：
  - macOS / Windows：V1 支持规则中配置 `PROCESS-NAME` 并在连接表展示来源进程（图形化应用选择器放 V2）。
  - Android：V1 支持 `Per-App` 分应用代理白/黑名单与 Quick Settings Tile。
  - iOS：受 `NEPacketTunnelProvider` 系统沙盒限制不支持规则级按 App 分流，仅按域名与 IP 分流。
- **DNS 与嗅探**：内置 FakeIP、DoH/DoT/DoQ、国内外分流 DNS、防泄漏、TLS SNI / HTTP / QUIC 协议嗅探与 IPv6 开关。

### 2.4 可观测性与日志
- **V1 观测面板**：
  - 仪表盘：开关状态、入站/出站模式切换、当前出口、实时上下行速率与累计流量、`tsubasa` 链路质量（RTT、丢包率、FEC 修复率、UDP+BBR / TCP 回落指示）。
  - 活跃连接表（Connections）：目标地址、来源进程（桌面）、命中规则、出站链、流量，支持搜索过滤与手动断连。
  - 实时日志面板（Logs）：按级别过滤、关键词搜索与脱敏诊断包导出。
- **结构化日志规范**：全端关键业务节点、状态流转与异常路径留存结构化日志（时间、模块/调用点、事件、上下文），服务端与守护进程支持容器 JSON 与终端 TTY 着色双模输出。

### 2.5 四端交互范围
- **macOS / Windows x64（V1 完整版）**：菜单栏/系统托盘快捷操作、开机自启、静默启动、System Proxy 与 TUN 切换、完整规则/策略组/连接表/日志管理。
- **iOS（V1 核心版）**：连接开关、模式与节点切换、分流、实时速率、连接表与日志查看（小组件与快捷指令放 V2）。
- **Android（V1 精简版）**：连接开关、节点切换、分应用代理、Quick Settings Tile 与基础日志查看。

### 2.6 服务端 V1 完整交付（`server/` + `deploy/`）
- **单机节点层（`oro-node` + 预编译 `tsubasa-tun`）**：
  - 通过 GitHub Actions 预编译 `linux-amd64` / `linux-arm64` 产物，VPS 端零编译部署；
  - 提供 `systemd` 一键安装脚本与 `Docker Compose` 两种部署方式；
  - 自动配置持久化 `nftables` UDP 端口跳跃、防火墙放行、TLS 证书（自签或 Let's Encrypt 自动续签）、低内存调优与健康验收；
  - 内置管理命令（`install` / `upgrade` / `status` / `doctor` / `peers` / `link` / `uninstall`）并输出可直接导入客户端的 `tsubasa://` 链接。
- **多节点集中管理与订阅汇聚层（`oro-control` + `oro-ctl`）**：
  - CLI 与 Web/API 共享同一套 Go 控制面核心；
  - `oro-control serve` 单容器/单二进制运行，提供 Go `embed` 内置 Web 界面、REST API、多节点健康聚合（拉取各节点 `/healthz` 与 `/metrics`）及带 Token 鉴权的远端订阅端点（`/sub/<token>`）；
  - `oro-ctl` 同时支持连接 `oro-control` API 与基于本地 `nodes.yaml` 经 SSH 执行无中心声明式批量部署与密钥轮换。

## 3. 里程碑与退出标准（Exit Criteria）

| Milestone | 阶段目标 | 退出标准 |
| :--- | :--- | :--- |
| **M0：架构冻结与底座搭建** | 锁定全栈选型、脚手架与高效 CI/CD | RFC-0001 与 PRD 定稿；Monorepo 目录、日志初始化模块与复用组织自建 Runner 的 CI 流水线就绪；`oro-core` 可编译出桌面二进制、`XCFramework` 与 `AAR` |
| **M1：核心联通与服务端交付** | 跑通数据面互操作与服务端 V1 完整能力 | `outbound/tsubasa` 通过与 `tsubasa-tun` 端到端互操作及故障注入测试；规则集 `.srs` 自动更新、FakeIP DNS 与鉴权 Control API 验收通过；`oro-node`、`oro-control`、`oro-ctl` 完成单机与多节点订阅闭环验证 |
| **M2：四端客户端 V1 可用** | 交付全平台日常主力版本 | macOS / Windows x64（含 `oro-helper` 双模与自愈）、iOS（真机稳态 RSS < 30 MiB）、Android（含 Per-App 与 QS Tile）全部通过核心功能验收、单元测试与独立 Subagent Code Review |
| **M3：产品级增强（V2）** | 扩展高阶配置与观测能力 | 多 Profile 与覆写脚本、DNS/历史流量面板、图形化进程选择器、iOS 小组件、游戏模式专用档位与 WebDAV 同步 |
| **M4：商业合规与 Oro 生态** | 支撑商业发布与生态协同 | 完成 `tsubasa` 商业授权采购或协议替换；接入 Oro 账号与 Agent 加速路由 |
