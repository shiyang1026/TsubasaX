<div align="center">

# Oro Proxy

基于统一 Go 数据面与各端原生界面的全平台代理客户端与弱网传输底座。

[English](./README.md) · **简体中文**

[核心特性](#核心特性) · [系统架构](#系统架构) · [支持平台](#支持平台) · [从源码构建](#从源码构建) · [相关文档](#相关文档) · [许可与上游声明](#许可与上游声明)

</div>

> **当前状态**：处于架构冻结与工程脚手架搭建阶段（M0），尚未发布预编译版本。研发进度与任务拆解见 [GitHub Issues](https://github.com/allrealai/oro-proxy/issues) 与 [Milestones](https://github.com/allrealai/oro-proxy/milestones)。

## 核心特性

- **统一数据面内核**：桌面端与移动端共享同一份基于裁剪版 [`sing-box`](https://github.com/SagerNet/sing-box) 的 Go 代理核心，彻底消除多语言重复实现协议栈的问题。
- **一等公民集成 `tsubasa` 传输层**：以可插拔 Outbound 方式接入 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa)（Streams BBR、自适应 GF(256) FEC + HARQ、多路径端口跳跃、外层混淆与 TCP/TLS 自动回落），面向高丢包劣化线路优化吞吐与延迟。
- **规则、策略组与精细化 DNS**：支持 Rule / Global / Direct 模式；支持 Selector、URLTest、Fallback、LoadBalance 策略组；支持低内存二进制 `.srs` Rule-Set、GeoIP/GeoSite 与按进程分流；内置 FakeIP、DoH/DoT/DoQ 与 TLS/HTTP/QUIC 协议嗅探。
- **系统代理与特权 TUN 双模**：无缝切换系统代理与 TUN 虚拟网卡。桌面端由独立 Rust 特权后台服务托管（带 ACL 鉴权、防火墙与路由管理及崩溃自愈），移动端采用极薄原生 VPN 壳。
- **实时可观测性**：提供实时速率与流量统计、活跃连接审计（命中规则、来源进程、出站链、手动断连）、DNS 查询追踪、结构化日志流以及 `tsubasa` 链路质量遥测。
- **各端原生交互体验**：按平台家族选用原生 UI 技术栈，零移动端 WebView 负担，兼顾渲染性能与系统原生质感。

## 系统架构

Oro Proxy 严格执行三层职责隔离：

| 层级 | 技术实现 | 核心职责 |
| :--- | :--- | :--- |
| **Proxy Core** | 裁剪版 `sing-box`（Go）+ 可插拔 `outbound/tsubasa` | 入站（Mixed/TUN）、DNS/FakeIP/Sniffer、规则与策略组引擎、出站协议、Control API（产物：`oro-core`、`liboro.xcframework`、`liboro.aar`） |
| **Platform Helper** | 桌面端：Rust 特权服务（`oro-helper`）<br>移动端：Swift `NEPacketTunnelProvider` / Kotlin `VpnService` | 桌面提权隔离（Windows Service / LaunchDaemon / systemd）、ACL 鉴权、路由与防火墙自愈；移动端仅负责申请 TUN FD 并移交内核 |
| **UI** | Apple：SwiftUI（macOS 与 iOS）<br>Windows / Linux：Rust + [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)<br>Android：Kotlin + Jetpack Compose | 界面展示、节点与订阅管理、延迟测试与实时观测（不含任何线协议或路由逻辑） |

## 支持平台

| 平台 | 最低系统版本 | 目标架构 | 网络接管方式 |
| :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+ | Apple Silicon (`arm64`)、Intel (`x64`) | 系统代理、基于 LaunchDaemon Helper 的 `utun` TUN |
| **iOS** | iOS 17+ | `arm64` | `NEPacketTunnelProvider`（稳态内存目标 < 30 MiB） |
| **Windows** | Windows 10/11 | `x64` | 系统代理、基于 Windows Service Helper 的 WinTun TUN |
| **Android** | Android 8.0+ (API 26+) | `arm64-v8a` | `VpnService`、分应用代理、Quick Settings Tile |
| **Linux** | 主流 systemd 发行版 | `x64`、`arm64` | 系统代理、基于 `systemd` Helper 的 TUN |

## 从源码构建

不同目标平台所需工具链如下（统一构建脚本将在 M0 阶段落地）：

| 构建目标 | 所需工具链 |
| :--- | :--- |
| **Proxy Core (`oro-core`)** | Go 1.24+、`gomobile`（用于构建 iOS `XCFramework` 与 Android `AAR`） |
| **桌面特权服务与 Windows UI** | Rust stable 工具链（Windows 下使用 MSVC） |
| **macOS / iOS UI** | macOS 宿主机 + Xcode 16+ |
| **Android UI** | JDK 17+、Android SDK 与 NDK |

## 相关文档

- [RFC-0001：分层架构与核心技术选型](./docs/architecture/0001-vision-and-architecture-rfc.md)
- [产品需求范围与里程碑退出标准](./docs/requirements/flclash-benchmark-and-scope.md)

## 许可与上游声明

本仓库当前为内部研发私有仓库。核心上游依赖各自的许可证边界均通过明确的架构隔离予以遵守：

- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) — `GPL-3.0`
- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) — `PolyForm-Noncommercial-1.0.0`（严格隔离在可插拔 Outbound 边界内；未取得单独商业授权前仅用于非商业研发验证）
- [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) — `Apache-2.0`
