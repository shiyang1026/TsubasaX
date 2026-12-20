# RFC-0001：Oro Proxy 分层架构与全栈技术选型

- **状态**：Accepted
- **日期**：2026-12-21
- **关联 Issue**：`allrealai/oro-proxy#1`

## 1. Context & Scope

### Problem Statement
早期原型 `allrealai/yamabiko` 在 Swift、Rust、Kotlin 中分别重写了三套 `tsubasa` 协议栈与静态分流表，造成上游协议升级时三端同步返工；同时缺少规则引擎、策略组、FakeIP 与协议嗅探、鉴权特权控制面、可观测面板以及服务端集中运维能力。`oro-proxy` 从底层重构为统一数据面、三层隔离的全平台代理与弱网传输工程。

### Goals
- 全平台共享单一 Go 数据面核心（`oro-core`），消除多语言重复实现协议栈。
- 一期以可插拔 Outbound 方式一等支持 `AFK-in-RL/tsubasa` 协议（Streams BBR、GF(256) FEC + HARQ、多路径端口跳跃、TCP/TLS 回落），并将该协议严格隔离在插件边界内。
- 覆盖 macOS、iOS、Windows x64（高频主力）与 Android（按需支持），兼顾 Linux，交付对标 FlClash 的路由、DNS、策略组、双模流量接管与实时可观测体验。
- 服务端在 V1 阶段完整交付单机节点部署（`oro-node`）以及 CLI 与 Web/API 共存的多节点集中管理与订阅汇聚能力（`oro-control` + `oro-ctl`）。
- 严格满足 iOS `NEPacketTunnelProvider` 50 MiB 内存上限与桌面端特权最小化安全边界。

### Non-Goals（一期明确排除）
- 不在一期暴露 VLESS、VMess、Trojan、Hysteria2 等多协议配置或 Clash YAML 机场订阅转换（保留内核扩展能力，二期按需开启）。
- 不在一期实现多 Profile 切换、JS 覆写脚本、DNS 查询追踪面板、历史流量统计（Usage）及 iOS 桌面小组件/快捷指令。
- 不在一期耦合 Oro 商业账号与计费体系。
- 不在 UI 层或移动端原生壳中编写任何线协议或路由逻辑。

## 2. Proposed Design

### 2.1 三层隔离架构

```mermaid
flowchart TB
    UI["UI Layer（各端原生界面）<br/>Apple: SwiftUI (macOS/iOS) | Windows/Linux: Rust longbridge/gpui-kit | Android: Kotlin Jetpack Compose"]
    Helper["Platform Helper Layer（平台特权适配）<br/>Desktop: Rust oro-helper (Windows Service / LaunchDaemon / systemd)<br/>Mobile: Swift NEPacketTunnelProvider / Kotlin VpnService"]
    Core["Proxy Core（统一 Go 数据面：裁剪版 sing-box）<br/>Inbound (Mixed / TUN) -> DNS / FakeIP / Sniffer -> Router / Group -> Pluggable Outbound (tsubasa)"]
    Server["Server & Control Plane（Go 同仓交付）<br/>oro-node (单机守护/部署) + oro-control (中心服务/Web/订阅端点) + oro-ctl (CLI)"]

    UI <-->|"Unix Socket / Named Pipe (Peer/ACL 鉴权)"| Helper
    Helper <-->|"生命周期托管 / TUN FD 注入 / 路由与防火墙自愈"| Core
    UI <-->|"受鉴权 Control API & Telemetry 流"| Core
    Core <-->|"tsubasa (UDP Streams BBR + FEC / TCP-TLS)"| Server
```

### 2.2 各模块技术选型（已定稿）

1. **Proxy Core（`core/`）**
   - 底座：裁剪版 `SagerNet/sing-box`（Go），复用五端 TUN 与 gVisor netstack、Mixed 入站、FakeIP 与 DoH/DoT/DoQ DNS、TLS/HTTP/QUIC 嗅探、二进制 `.srs` 规则集（含 iOS `SRSM` mmap 零拷贝加载）、进程分流、策略组与 Control API。
   - 协议插件：在独立包 `outbound/tsubasa` 中原生调用 Go 版 `tsubasa`，TCP 连接直走 Streams BBR，UDP 流量走多路径 GF(256) FEC，并通过扩展端点 `/oro/tsubasa/telemetry` 暴露 RTT、丢包率、FEC 修复率与通道模式。
   - 产物形态：桌面端独立可执行文件 `oro-core`，iOS 导出 `liboro.xcframework`，Android 导出 `liboro.aar`。
2. **Platform Helper（`desktop/`、`apple/`、`android/`）**
   - 桌面端：`oro-helper`（Rust）运行于系统特权服务（Windows Service / macOS LaunchDaemon / Linux systemd），负责 TUN 创建、系统代理/路由/DNS/防火墙托管及异常退出后的宿主机网络状态回滚。
   - 移动端：极薄 Swift `NEPacketTunnelProvider` 与 Kotlin `VpnService` 壳，仅负责申请 TUN FD、响应网络切换与系统休眠，并将数据包移交 `libbox`。
3. **UI Layer（`apple/`、`desktop/`、`android/`）**
   - Apple 双端（macOS 14+ / iOS 17+）：原生 SwiftUI，两苹果端共享核心状态层与视图组件，直接继承系统级 Liquid Glass、MenuBarExtra 与 Swift Charts。
   - Windows x64（兼顾 Linux）：Rust + [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)（v1.0+，Apache-2.0），与 `oro-helper` 处于同一 Cargo Workspace，共享强类型 IPC 协议与数据模型。
   - Android（API 26+）：原生 Kotlin + Jetpack Compose（Material 3），直连 `liboro.aar`、`VpnService` 与 Quick Settings Tile。
4. **Server & Control Plane（`server/`、`deploy/`）**
   - 单机节点层（`oro-node` + 预编译 `tsubasa-tun`）：提供 `systemd` 一键安装脚本与 `Docker Compose`（`network_mode: host` + `CAP_NET_ADMIN` + `/dev/net/tun`），自动配置 `nftables` 端口跳跃、防火墙、TLS 证书与健康验收。
   - 集中控制层（`oro-control` + `oro-ctl`）：共享同一套 Go 控制面核心逻辑。`oro-control serve` 以单容器/单二进制提供 Go `embed` 内置 Web 界面、REST API、多节点健康聚合与带 Token 鉴权的远端订阅端点（`/sub/<token>`）；`oro-ctl` 同时支持连接 `oro-control` API 与基于本地 `nodes.yaml` 经 SSH 的无中心声明式运维。

### 2.3 本地 IPC 与通信安全契约

| 通信边界 | 传输机制 | 鉴权与隔离 |
| :--- | :--- | :--- |
| 桌面 UI 与 `oro-helper` | macOS / Linux：Unix Domain Socket；Windows：Named Pipe | Unix 端校验 `SO_PEERCRED` / `LOCAL_PEERCRED`（UID 与签名）；Windows 端配置严格 Named Pipe DACL 仅限当前用户与 SYSTEM |
| 桌面 UI 与 `oro-core` | 兼容 Clash Control API + `/oro/tsubasa/telemetry` | 绑定受保护本地 Socket/Pipe 或每次启动随机生成的 Bearer Token，禁止无鉴权本地明文端口 |
| iOS 主应用与 `PacketTunnelExtension` | App Group 内 Unix Domain Socket（`libbox` `CommandServer`） | 依赖 iOS App Group 沙盒隔离，增量拉取连接表、流量、日志与遥测 |
| Android 主应用与 `VpnService` | Android Binder / 同进程本地 IPC | 同应用 UID 沙盒隔离 |

### 2.4 日志库选型与初始化边界

业务代码直接调用各技术栈原生日志 API（保留准确调用点行号、Rust 编译期宏与 Apple `OSLog` 隐私编译检查）；每个子工程仅提供一个薄初始化模块，负责环境自动检测（容器 JSON 输出与本地 TTY 着色排版输出）、环形缓冲/轮转落盘、公共字段常量定义及敏感凭据脱敏：

- Go（`core/`、`server/`）：标准库 `log/slog` + `lmittmann/tint`
- Rust（`desktop/`）：`tracing` + `tracing-subscriber` + `tracing-appender`
- Swift（`apple/`）：系统原生 `OSLog`（`os.Logger`）
- Kotlin（`android/`）：`Timber`

### 2.5 Monorepo 目录布局

```text
oro-proxy/
├── core/                 # Go：裁剪版 sing-box + outbound/tsubasa + libbox 导出
├── server/               # Go：oro-node、oro-control、oro-ctl 及共享控制面核心
├── desktop/              # Rust Workspace：oro-helper、windows-ui (gpui-kit)、ipc 契约、oro-logging
├── apple/                # SwiftUI：macOS App、iOS App、PacketTunnelExtension、Shared
├── android/              # Kotlin：Jetpack Compose App、VpnService
├── deploy/               # systemd 模板、Docker Compose、单机一键安装脚本
├── docs/                 # architecture/ (RFC/ADR)、requirements/ (PRD)、git-commit-specification.md
└── .github/workflows/    # 路径过滤、变更选择与复用现有自建 Runner 的 CI/CD
```

## 3. Alternatives Considered

### 3.1 Proxy Core
- **`mihomo`（排除）**：缺乏官方原生 iOS `NEPacketTunnelProvider` 适配与低内存体系，难以支撑高频 iOS 场景。
- **纯自研轻量 Go Core（排除）**：需从零重写五端 TUN、用户态协议栈、FakeIP、Sniffer、二进制规则集、进程匹配与观测 API，开发周期与缺陷风险显著高于复用裁剪版 `sing-box`。

### 3.2 UI 技术栈
- **Tauri 2（排除）**：移动端依赖系统 WebView，交互与渲染体验不符合产品标准。
- **Flutter（排除）**：虽能单栈覆盖四端，但对 iOS 26/27 原生 Liquid Glass 只能借助 Shader 模拟，难以达到系统级原生合成效果。
- **全平台 GPUI / Expo（排除）**：GPUI 移动端依赖社区实验适配（`gpui-mobile`）；Expo 对 macOS/Windows 原生桌面缺乏官方一等支持。

## 4. Cross-Cutting Concerns

- **iOS 内存约束**：`PacketTunnelExtension` 稳态 RSS 目标控制在 30 MiB 以内（严守 50 MiB Jetsam 红线），启用 `.srs` 规则集按需 mmap 加载与 `GOMEMLIMIT`。
- **许可证合规**：
  - `AFK-in-RL/tsubasa` 为 `PolyForm-Noncommercial-1.0.0`，禁止未经作者单独授权用于商业或公司内部商业产品；所有接入代码严格限定在 `core/outbound/tsubasa` 插件边界内，便于商业化前采购授权或无缝替换。
  - `SagerNet/sing-box` 为 `GPL-3.0`；桌面端 `oro-core` 以独立进程经 IPC 与上层解耦，移动端通过 `XCFramework`/`AAR` 链接，对外商业分发前需履行 GPL 对应义务或提前规划合规方案。
  - `longbridge/gpui-kit` 为 `Apache-2.0`。
- **CI/CD 与基础设施隔离**：复用 `allrealai` 组织现有 Linux、macOS、Windows 自建 Runner（通过仓库级 Actions Variables 引用标签，不改动或注销宿主机已有 Runner 配置），构建缓存路径采用 `oro-proxy-*` 独立前缀与其他项目隔离，启用路径过滤、`cancel-in-progress` 与 `sccache`。
- **项目管理治理**：所有任务在 `allrealai/oro-proxy` GitHub Issues 中按 13 个正交标签（`type/*`、`scope/*`、`p0/p1/p2`）与 Milestone（M0–M4）管理。
