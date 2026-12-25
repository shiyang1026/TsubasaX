<div align="center">

<picture>
  <img src="./assets/brand/tsubasax-mark.svg" alt="TsubasaX" width="104" height="104" />
</picture>

# TsubasaX

**[`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) 协议的第三方跨平台客户端实现（非官方），基于统一 Go 数据面与各端原生界面构建。**

[English](./README.md) · **简体中文**

[![Platforms](https://img.shields.io/badge/platforms-Windows%20%7C%20macOS%20%7C%20iOS%20%7C%20Android%20%7C%20Linux-18191d?style=flat-square)](https://github.com/shiyang1026/TsubasaX)
[![Core](https://img.shields.io/badge/core-Go%201.27%2B%20%2F%20sing--box-00ADD8?style=flat-square)](./core)
[![Desktop](https://img.shields.io/badge/desktop-Rust%20%2F%20gpui--kit-F59E0B?style=flat-square)](./desktop)
[![Control Plane](https://img.shields.io/badge/server-tsubasax--node%20%2F%20tsubasax--control%20%2F%20tsubasax--ctl-22C55E?style=flat-square)](./server)

[核心特性](#核心特性) · [系统架构](#系统架构) · [支持平台](#支持平台) · [快速启动与本地自测](#快速启动与本地自测) · [客户端生命周期](#客户端生命周期) · [从源码构建](#从源码构建) · [许可与上游声明](#许可与上游声明)

</div>

---

> **研发状态**：已完成 M0（架构冻结与工程底座）与 M1（统一数据面、`outbound/tsubasa`、`tsubasax-helper`、`tsubasax-node`、`tsubasax-control`、`tsubasax-ctl` 及 iOS 低内存护栏），当前处于 M2（四端客户端开发）阶段。进度追踪见 [GitHub Issues](https://github.com/shiyang1026/TsubasaX/issues) 与 [Milestones](https://github.com/shiyang1026/TsubasaX/milestones)。

## 核心特性

- **统一数据面内核**：桌面端与移动端共享同一份基于裁剪版 [`sing-box`](https://github.com/SagerNet/sing-box) 的 Go 代理核心，消除多语言重复实现协议栈的维护成本。
- **一等公民集成 `tsubasa` 传输层**：以可插拔 Outbound 边界接入 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa)（Streams BBR、自适应 GF(256) FEC + HARQ、多路径端口跳跃、外层混淆与 TCP/TLS 自动回落），面向高丢包劣化线路优化吞吐与延迟。
- **规则、策略组与精细化 DNS**：支持 Rule / Global / Direct 模式；支持 Selector、URLTest、Fallback、LoadBalance 策略组；支持低内存二进制 `.srs` Rule-Set 自动更新、GeoIP/GeoSite 与桌面端 `PROCESS-NAME` 分流；内置 FakeIP、DoH/DoT/DoQ 与 TLS/HTTP/QUIC 协议嗅探。
- **系统代理与特权 TUN 双模**：无缝切换系统代理与 TUN 虚拟网卡。桌面端由独立 Rust 特权后台服务托管（带 ACL 鉴权、防火墙与路由管理及原子崩溃自愈），移动端采用极薄原生 VPN 壳。
- **服务端与多节点集中控制面**：同仓交付单机节点封装（`tsubasax-node`，支持 systemd/Docker、`nftables` 端口跳跃、ACME/TLS Pin）、多节点控制服务（`tsubasax-control`，内置 Go `embed` Web UI、REST API、`/healthz`、`/metrics` 与 `/sub/<token>` 订阅端点）以及双模运维命令行（`tsubasax-ctl`，支持控制面 API 与无中心 SSH `nodes.yaml` 声明式同步回滚）。
- **实时可观测性**：提供实时速率趋势图、活跃连接审计（命中规则、来源进程、出站链、手动断连）、敏感凭据自动脱敏的结构化日志流、常用服务连通性与地区解锁探测以及 `tsubasa` 链路质量遥测。
- **各端原生交互体验**：按平台家族选用原生 UI 组件库并遵循最新操作系统设计规范，无移动端 WebView 开销，并提供原生 Windows 安装与卸载向导。

## 系统架构

TsubasaX 严格执行三层职责隔离：

| 层级 | 技术实现 | 核心职责 |
| :--- | :--- | :--- |
| **Proxy Core** | 裁剪版 `sing-box`（Go）+ 可插拔 `outbound/tsubasa` | 入站（Mixed/TUN）、DNS/FakeIP/Sniffer、规则与策略组引擎、出站协议、受鉴权 Control API（产物：`tsubasax-core`、`libtsubasax.xcframework`、`libtsubasax.aar`） |
| **Platform Helper** | 桌面端：Rust 特权服务（`tsubasax-helper`）<br>移动端：Swift `NEPacketTunnelProvider` / Kotlin `VpnService` | 桌面提权隔离（Windows Service / LaunchDaemon / systemd）、ACL 鉴权、路由与防火墙自愈；移动端仅负责申请 TUN FD 并移交内核 |
| **UI** | Apple：SwiftUI（macOS 与 iOS）<br>Windows / Linux：Rust + [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)<br>Android：Kotlin + Jetpack Compose | 界面展示、节点与订阅管理、延迟测速、原生安装/卸载向导与实时观测（不含任何线协议或路由逻辑） |
| **Server & Control Plane** | Go（`tsubasax-node`、`tsubasax-control`、`tsubasax-ctl`） | 单机守护与部署、多节点集中 Web/API/订阅分发以及事务性 SSH `peers.toml` 同步与回滚 |

## 支持平台

| 平台 | 最低系统版本 | 目标架构 | 网络接管方式 | 原生 UI 组件库与 OS 设计规范 |
| :--- | :--- | :--- | :--- | :--- |
| **Windows** | Windows 10/11 | `x64` | 系统代理、基于 Windows Service Helper 的 WinTun TUN | Rust [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)（Windows 11 Fluent 2，内置原生安装/卸载向导） |
| **macOS** | macOS 14+ | Apple Silicon (`arm64`)、Intel (`x64`) | 系统代理、基于 `SMAppService` LaunchDaemon Helper 的 `utun` TUN | 原生 SwiftUI（`NavigationSplitView`、`MenuBarExtra`、macOS 26 Liquid Glass） |
| **iOS** | iOS 17+ | `arm64` | `NEPacketTunnelProvider`（稳态 RSS `< 30 MiB`、峰值 `< 40 MiB`、50 MiB 硬限） | 原生 SwiftUI（`TabView`、`.tabBarMinimizeBehavior`、`.tabViewBottomAccessory`、iOS 26 Liquid Glass） |
| **Android** | Android 8.0+ (API 26+) | `arm64-v8a` | `VpnService`、分应用代理（`addDisallowedApplication`）、Quick Settings Tile | Kotlin Jetpack Compose + Material 3（Edge-to-Edge、Dynamic Color、预测性返回） |
| **Linux** | 主流 systemd 发行版 | `x64`、`arm64` | 系统代理、基于 `systemd` Helper 的 TUN | Rust `gpui-kit` / 无界面 `tsubasax-core` |

## 快速启动与本地自测

仓库根目录提供正交化 `Makefile`，可在隔离沙箱 `.dev-run/` 中完成本地构建、校验与开发版运行：

```bash
# 查看全部正交命令与可覆盖参数
make help

# 执行本地全链路门禁（fmt-check -> lint -> test -> build）
make check

# 在隔离沙箱中启动 Windows 便携开发版客户端
make dev/client

# 在沙箱目录中自测原生 Windows 安装向导与卸载向导
make dev/install-wizard
make dev/uninstall-wizard

# 启动本地 tsubasax-control Web / API / 订阅控制面
make dev/control
```

## 客户端生命周期

四端客户端统一遵循以下工程保障：

- **安装、升级与卸载**：
  - **Windows**：内置原生 `gpui-kit` 安装向导与卸载向导，支持跟随系统明暗色外观、严格安装路径与重解析点预检、同卷旁路暂存与原子切换升级（失败自动回滚）、按需 UAC 注册 `TsubasaXHelper` 服务、文件占用重试、错误与清理报告保存以及“保留配置 / 彻底清除零残留”两档卸载；同时保留 Portable ZIP 与 Inno Setup 分发脚本。
  - **macOS**：面向开源分发默认提供无签名 / ad-hoc 签名的 Apple Silicon DMG（首次安装移入 `/Applications` 后执行 `xattr -dr com.apple.quarantine /Applications/TsubasaX.app` 即可运行；工作流同时支持 Developer ID 签名公证），应用内通过 `SMAppService.daemon` 按需注册并支持在设置中一键移除后台特权服务。
  - **iOS**：3 步首次引导与 VPN 权限恢复卡片；64 MiB Argon2id PSK 预派生与 `.srs` 规则集下载校验严格限定在主 App 进程执行。
  - **Android**：以 GitHub Release 签名 APK 分发（保留 `QUERY_ALL_PACKAGES` 支持完整分应用选择），提供电池无限制保活引导与快捷磁贴未授权回拉主界面流程。
- **资源治理与异常自愈**：
  - 本地磁盘预算：滚动日志上限 `50 MiB`（`5 x 10 MiB`、保留 7 天），`.srs` 规则集缓存上限 `32 MiB`（保留 `.prev` 回滚），脱敏诊断包上限 `20 MiB`。
  - 崩溃、显式退出或触发“一键修复网络”时，由 `tsubasax-helper` 依据原子持久化的 `network-snapshot.json` 自动回滚系统代理、DNS、路由与虚拟网卡。

## 从源码构建

| 构建目标 | 所需工具链 |
| :--- | :--- |
| **Proxy Core (`tsubasax-core`) 与服务端** | Go 1.27+、`gomobile`（用于构建 iOS `XCFramework` 与 Android `AAR`） |
| **桌面特权服务与 Windows UI** | Rust 1.88+ / 1.100+ 工具链（Windows 下使用 MSVC） |
| **macOS / iOS UI** | macOS 宿主机 + Xcode 16+ |
| **Android UI** | JDK 17+、Android SDK 与 NDK |

仓库内其他文档：

- [服务端与控制面使用指南](./server/README.zh-CN.md)
- [部署资产说明](./deploy/README.md)
- [Git Commit 规范](./docs/git-commit-specification.md)

## 许可与上游声明

本仓库采用 [GNU General Public License v3.0](./LICENSE) 开源，第三方依赖归属与许可边界详见 [NOTICE](./NOTICE)：

- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) — `GPL-3.0-or-later`
- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) — `PolyForm-Noncommercial-1.0.0`（严格隔离在可插拔 Outbound 边界内；包含 `tsubasa` 的默认构建仅限非商业用途，未取得上游商业授权前禁止用于商业发布；可通过 `-tags without_tsubasa` 构建洁净版本）
- [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) — `Apache-2.0`
- [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle) — `MIT`
