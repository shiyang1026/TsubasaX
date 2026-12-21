<div align="center">

# Oro Proxy

基于统一 Go 数据面与各端原生界面的全平台代理客户端与弱网传输底座。

[English](./README.md) · **简体中文**

[核心特性](#核心特性) · [系统架构](#系统架构) · [支持平台](#支持平台) · [客户端生命周期与交互规范](#客户端生命周期与交互规范) · [从源码构建](#从源码构建) · [许可与上游声明](#许可与上游声明)

</div>

> **当前状态**：已完成 M0（架构冻结与工程底座）与 M1（统一数据面、`outbound/tsubasa`、`oro-helper`、`oro-node`、`oro-control`、`oro-ctl` 及 iOS 低内存护栏），当前进入 M2（四端客户端开发）阶段。研发进度见 [GitHub Issues](https://github.com/allrealai/oro-proxy/issues) 与 [Milestones](https://github.com/allrealai/oro-proxy/milestones)。

## 核心特性

- **统一数据面内核**：桌面端与移动端共享同一份基于裁剪版 [`sing-box`](https://github.com/SagerNet/sing-box) 的 Go 代理核心，消除多语言重复实现协议栈的问题。
- **一等公民集成 `tsubasa` 传输层**：以可插拔 Outbound 方式接入 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa)（Streams BBR、自适应 GF(256) FEC + HARQ、多路径端口跳跃、外层混淆与 TCP/TLS 自动回落），面向高丢包劣化线路优化吞吐与延迟。
- **规则、策略组与精细化 DNS**：支持 Rule / Global / Direct 模式；支持 Selector、URLTest、Fallback、LoadBalance 策略组；支持低内存二进制 `.srs` Rule-Set 自动更新、GeoIP/GeoSite 与桌面端 `PROCESS-NAME` 分流；内置 FakeIP、DoH/DoT/DoQ 与 TLS/HTTP/QUIC 协议嗅探。
- **系统代理与特权 TUN 双模**：无缝切换系统代理与 TUN 虚拟网卡。桌面端由独立 Rust 特权后台服务托管（带 ACL 鉴权、防火墙与路由管理及崩溃自愈），移动端采用极薄原生 VPN 壳。
- **服务端与多节点集中控制面**：同仓交付单机节点封装（`oro-node`，支持 systemd/Docker、`nftables` 端口跳跃、ACME/TLS Pin）、多节点控制服务（`oro-control`，内置 Go `embed` Web UI、REST API、`/healthz`、`/metrics` 与 `/sub/<token>` 订阅端点）以及双模运维命令行（`oro-ctl`，支持控制面 API 与无中心 SSH `nodes.yaml` 声明式同步回滚）。
- **实时可观测性**：提供实时速率与累计流量统计、活跃连接审计（命中规则、来源进程、出站链、手动断连）、敏感凭据自动脱敏的结构化日志流以及 `tsubasa` 链路质量遥测。
- **各端原生交互体验**：按平台家族选用原生 UI 组件库并遵循最新操作系统设计规范，无移动端 WebView 开销。

## 系统架构

Oro Proxy 严格执行三层职责隔离：

| 层级 | 技术实现 | 核心职责 |
| :--- | :--- | :--- |
| **Proxy Core** | 裁剪版 `sing-box`（Go）+ 可插拔 `outbound/tsubasa` | 入站（Mixed/TUN）、DNS/FakeIP/Sniffer、规则与策略组引擎、出站协议、受鉴权 Control API（产物：`oro-core`、`liboro.xcframework`、`liboro.aar`） |
| **Platform Helper** | 桌面端：Rust 特权服务（`oro-helper`）<br>移动端：Swift `NEPacketTunnelProvider` / Kotlin `VpnService` | 桌面提权隔离（Windows Service / LaunchDaemon / systemd）、ACL 鉴权、路由与防火墙自愈；移动端仅负责申请 TUN FD 并移交内核 |
| **UI** | Apple：SwiftUI（macOS 与 iOS）<br>Windows / Linux：Rust + [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)<br>Android：Kotlin + Jetpack Compose | 界面展示、节点与订阅管理、延迟测试与实时观测（不含任何线协议或路由逻辑） |
| **Server & Control Plane** | Go（`oro-node`、`oro-control`、`oro-ctl`） | 单机守护与部署、多节点集中 Web/API/订阅分发以及事务性 SSH `peers.toml` 同步与回滚 |

## 支持平台

| 平台 | 最低系统版本 | 目标架构 | 网络接管方式 | 原生 UI 组件库与 OS 设计规范 |
| :--- | :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+ | Apple Silicon (`arm64`)、Intel (`x64`) | 系统代理、基于 `SMAppService` LaunchDaemon Helper 的 `utun` TUN | 原生 SwiftUI（`NavigationSplitView`、`MenuBarExtra`、macOS 26 Liquid Glass） |
| **iOS** | iOS 17+ | `arm64` | `NEPacketTunnelProvider`（稳态 RSS `< 30 MiB`、峰值 `< 40 MiB`、50 MiB 硬限） | 原生 SwiftUI（`TabView`、`.tabBarMinimizeBehavior`、`.tabViewBottomAccessory`、iOS 26 Liquid Glass） |
| **Windows** | Windows 10/11 | `x64` | 系统代理、基于 Windows Service Helper 的 WinTun TUN | Rust [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)（`gpui-component` 120 FPS 虚拟滚动表、Windows 11 Fluent 2） |
| **Android** | Android 8.0+ (API 26+) | `arm64-v8a` | `VpnService`、分应用代理（`addDisallowedApplication`）、Quick Settings Tile | Kotlin Jetpack Compose + Material 3（Edge-to-Edge、Dynamic Color、预测性返回） |
| **Linux** | 主流 systemd 发行版 | `x64`、`arm64` | 系统代理、基于 `systemd` Helper 的 TUN | Rust `gpui-kit` / 无界面 `oro-core` |

## 客户端生命周期与交互规范

四端客户端统一遵循以下全生命周期与原生交互约束：

- **安装分发与首次引导**：
  - **Windows**：Inno Setup 标准安装包（注册 `OroProxyHelper` Windows Service 并提供保留配置/彻底清理两档卸载）及 Portable ZIP（免安装默认以 System Proxy 启动，开启 TUN 时按需触发一次性 UAC 注册服务）。
  - **macOS**：Developer ID 签名与 `notarytool` 公证 DMG，应用内通过 `SMAppService.daemon` 引导系统设置批准，并提供内置“移除 Helper 与彻底卸载”向导。
  - **iOS**：3 步首次引导与 VPN 权限拒绝恢复卡片；64 MiB Argon2id PSK 预派生与 `.srs` 规则集下载校验仅在主 App 进程执行。
  - **Android**：以 GitHub Release 签名 APK 分发（保留 `QUERY_ALL_PACKAGES` 支持完整分应用选择），提供电池无限制保活引导与快捷磁贴未授权回拉主界面流程。
- **信息架构与系统入口**：
  - **桌面端（macOS / Windows）**：5 栏侧边导航（仪表盘、节点与策略组、规则、连接、日志与设置），关闭主窗口默认最小化至托盘/菜单栏保活；托盘/菜单栏提供状态、开关、System Proxy / TUN、规则/全局/直连、主出口切换、刷新订阅与一键修复网络。
  - **iOS**：4 Tab 核心布局（首页、节点、观测、设置），界面明确提示系统沙盒不支持规则级按 App 分流。
  - **Android**：3 Tab 精简布局（首页、节点、设置含分应用代理）与 `OroTileService` 快捷磁贴。
- **资源预算、故障自愈与彻底卸载**：
  - 本地磁盘预算：滚动日志上限 `50 MiB`（`5 x 10 MiB`、保留 7 天），`.srs` 规则集缓存上限 `32 MiB`（保留 `.prev` 回滚），脱敏诊断包上限 `20 MiB`。
  - 崩溃、显式退出或触发“一键修复网络”时，由 `oro-helper` 依据原子持久化的 `network-snapshot.json` 自动回滚系统代理、DNS、路由与虚拟网卡，防止断网锁死。
  - 彻底卸载完整清理后台服务、虚拟网卡、自启项、系统代理遗留、日志缓存及 Keychain / AppData 目录。

## 从源码构建

| 构建目标 | 所需工具链 |
| :--- | :--- |
| **Proxy Core (`oro-core`) 与服务端** | Go 1.27+、`gomobile`（用于构建 iOS `XCFramework` 与 Android `AAR`） |
| **桌面特权服务与 Windows UI** | Rust 1.100+ 工具链（Windows 下使用 MSVC） |
| **macOS / iOS UI** | macOS 宿主机 + Xcode 16+ |
| **Android UI** | JDK 17+、Android SDK 与 NDK |

仓库内其他文档：

- [部署资产说明](./deploy/README.md)
- [Git Commit 规范](./docs/git-commit-specification.md)

## 许可与上游声明

本仓库当前为内部研发私有仓库。核心上游依赖各自的许可证边界均通过明确的架构隔离予以遵守：

- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) — `GPL-3.0`
- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) — `PolyForm-Noncommercial-1.0.0`（严格隔离在可插拔 Outbound 边界内；未取得单独商业授权前仅用于非商业研发验证）
- [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) — `Apache-2.0`
