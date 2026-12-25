<div align="center">

<picture>
  <img src="./assets/brand/tsubasax-mark.svg" alt="TsubasaX" width="96" height="96" />
</picture>

# TsubasaX

**为弱网链路而生，全平台原生体验。**

[English](./README.md) · **简体中文**

[![CI](https://img.shields.io/github/actions/workflow/status/shiyang1026/TsubasaX/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/shiyang1026/TsubasaX/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-GPL--3.0-2563EB?style=flat-square)](./LICENSE)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20iOS%20%7C%20Windows%20%7C%20Linux-18191D?style=flat-square)](#支持平台)
[![Core](https://img.shields.io/badge/core-Go%20%2F%20sing--box-00ADD8?style=flat-square)](./core)

[支持平台](#支持平台) · [核心特性](#核心特性) · [快速开始](#快速开始) · [架构与规范](./docs/architecture.md) · [服务端指南](./server/README.zh-CN.md) · [许可声明](#许可声明)

</div>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./assets/screenshots/macos-overview-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="./assets/screenshots/macos-overview-light.png" />
    <img src="./assets/screenshots/macos-overview-light.png" alt="TsubasaX macOS 概览界面" width="840" />
  </picture>
</p>

TsubasaX 是 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) 协议的第三方跨平台客户端与服务端套件（非官方），基于统一的 [`sing-box`](https://github.com/SagerNet/sing-box) Go 数据面与各平台原生 UI 构建。

## 支持平台

| 平台 | 状态 | 接管方式 | 原生 UI |
| :--- | :--- | :--- | :--- |
| **macOS**（`14+`，Apple Silicon） | 已可用 | 系统代理与 `utun` TUN（`SMAppService`） | SwiftUI |
| **iOS**（`17+`，`arm64`） | 已可用 | `NEPacketTunnelProvider`（稳态内存 `< 30 MiB`） | SwiftUI |
| **Windows**（`10/11`，`x64`） | 开发中（[`#21`](https://github.com/shiyang1026/TsubasaX/issues/21)） | 系统代理与 WinTun TUN（`TsubasaXHelper`） | Rust [`gpui-kit`](https://github.com/longbridge/gpui-kit) |
| **Linux 服务端**（`amd64` / `arm64`） | 已可用 | `tsubasax-node` / `tsubasax-control` / `tsubasax-ctl` | Web 后台与 CLI |
| **Android**（`8.0+`，`arm64-v8a`） | 规划中（[`#14`](https://github.com/shiyang1026/TsubasaX/issues/14)） | `VpnService` | Jetpack Compose |

## 核心特性

- **全端原生界面**：Apple 端采用 SwiftUI，Windows 端采用 Rust `gpui-kit`，无 Electron/WebView 运行时开销。
- **一等公民支持 `tsubasa`**：基于统一 Go 内核可插拔集成 `AFK-in-RL/tsubasa`（Streams BBR、自适应 FEC + HARQ、端口跳跃与 TCP/TLS 回落）。
- **系统代理与特权 TUN 双模**：支持无缝切换，桌面端由独立 Rust 特权服务配合内核 `audit_token_t`/ACL 鉴权托管，异常退出自动回滚代理、DNS 与路由。
- **规则分流与实时观测**：支持规则/全局/直连模式、`.srs` 规则集、策略组测速、实时速率曲线、活跃连接审计与脱敏日志。
- **完整服务端与控制面**：同仓提供单机部署 `tsubasax-node`、多节点控制面 `tsubasax-control` 及双模运维 CLI `tsubasax-ctl`。

## 快速开始

### 终端用户

1. 前往 [GitHub Releases](https://github.com/shiyang1026/TsubasaX/releases) 下载对应平台安装包（或按下方命令从源码构建）。
2. macOS 开源无签名版本首次拖入 `/Applications` 后，在终端执行一次隔离属性清除即可运行：
   ```bash
   xattr -dr com.apple.quarantine /Applications/TsubasaX.app
   ```
3. 导入 `tsubasa://` 节点或订阅链接，选择**系统代理**或 **TUN 接管** 启动连接。

### 开发者构建

```bash
make help        # 查看全仓正交目标（core / desktop / apple / server）
make check       # 执行本地全链路门禁（fmt-check -> lint -> test -> build）
make dev/control # 本地启动 tsubasax-control Web 后台、REST API 与订阅端点
```

三层隔离架构、客户端全生命周期与资源预算、以及完整工具链说明见 [架构与生命周期文档](./docs/architecture.md)、[服务端指南](./server/README.zh-CN.md) 与 [部署说明](./deploy/README.md)。

## 许可声明

本仓库主体采用 [GNU General Public License v3.0](./LICENSE) 开源，第三方依赖归属与许可边界详见 [NOTICE](./NOTICE)：

- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa)（`PolyForm-Noncommercial-1.0.0`）：隔离在可插拔 Outbound 边界内。默认包含 `tsubasa` 的构建仅限非商业用途；如需商业洁净构建，请使用 `-tags without_tsubasa`。
- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box)（`GPL-3.0-or-later`） · [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)（`Apache-2.0`） · [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle)（`MIT`）。
