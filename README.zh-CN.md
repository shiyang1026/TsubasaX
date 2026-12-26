<div align="center">

<picture>
  <img src="./assets/brand/tsubasax-mark.svg" alt="TsubasaX" width="96" height="96" />
</picture>

# TsubasaX

**为弱网链路而生，全平台原生体验。**

[English](./README.md) · **简体中文**

[![Release](https://img.shields.io/github/v/release/shiyang1026/TsubasaX?style=flat-square&label=Release)](https://github.com/shiyang1026/TsubasaX/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/shiyang1026/TsubasaX/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/shiyang1026/TsubasaX/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-GPL--3.0-2563EB?style=flat-square)](./LICENSE)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20iOS%20%7C%20Windows%20%7C%20Android%20%7C%20Linux-18191D?style=flat-square)](#支持平台)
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

TsubasaX 是 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) 协议的第三方跨平台客户端与服务端套件（非官方），基于统一 [`sing-box`](https://github.com/SagerNet/sing-box) Go 数据面与各平台原生 UI 构建。

## 支持平台

| 平台 | 运行要求 | 接管方式 | 原生 UI |
| :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+，Apple Silicon | 系统代理与 `utun` TUN（`SMAppService`） | SwiftUI |
| **iOS** | iOS 17+，`arm64` | `NEPacketTunnelProvider`（稳态 `< 30 MiB`） | SwiftUI |
| **Windows** | Windows 10/11，`x64` | 系统代理与 WinTun TUN（`TsubasaXHelper`） | Rust [`gpui-kit`](https://github.com/longbridge/gpui-kit) |
| **Android** | Android 8.0+，`arm64-v8a` / `armeabi-v7a` / `x86_64` | 独立 `:vpn` `VpnService`、分应用代理与磁贴 | Jetpack Compose（Material 3） |
| **Linux 服务端** | `amd64` / `arm64` | `tsubasax-node`、`tsubasax-control`、`tsubasax-ctl` | Web 后台与 CLI |

## 核心特性

- **零 WebView 原生界面**：Apple 端 SwiftUI、Windows 端 Rust `gpui-kit`、Android 端 Jetpack Compose。
- **一等公民 `tsubasa` 内核**：可插拔集成 Wire v2 Streams、多路径与中继链、自适应 FEC/HARQ、HTTP/3 降级与 AnyTLS 回落。
- **严格权限与进程隔离**：桌面端由独立 Rust 特权服务托管并支持崩溃自动回滚；Android 端采用独立 `:vpn` 进程与 16 KB 页对齐。
- **分流与深度可观测**：规则/全局/直连模式、`.srs` 规则集、逐路协议遥测、DNS 与规则试算、扫码分享与脱敏日志。
- **完整服务端与控制面**：同仓提供单机部署 `tsubasax-node`、多节点控制面 `tsubasax-control` 与运维 CLI `tsubasax-ctl`。

## 快速开始

### 下载安装

前往 [GitHub Releases](https://github.com/shiyang1026/TsubasaX/releases) 下载对应平台包（可配合 `SHA256SUMS` 校验）：

- **Android**：下载 `TsubasaX-*-android-arm64-v8a.apk`（主流 64 位设备，兼容 Obtainium 自动追踪更新）。
- **Windows**：下载 `*-windows-amd64-setup.exe` 或 `*-windows-amd64-portable.zip`。
- **macOS**：下载 `TsubasaX-*-macos-arm64.dmg`，拖入 `/Applications` 后对无签名版执行一次：
  ```bash
  xattr -dr com.apple.quarantine /Applications/TsubasaX.app
  ```

导入 `tsubasa://` 链接、二维码或订阅地址即可连接。

### 源码构建

```bash
make help        # 查看全仓构建目标（core / desktop / apple / android / server）
make check       # 执行本地全链路门禁（fmt-check -> lint -> test -> build）
make dev/control # 本地启动 tsubasax-control Web 后台、API 与订阅服务
```

架构边界、客户端全生命周期与各平台规范见 [架构与生命周期文档](./docs/architecture.md)、[服务端指南](./server/README.zh-CN.md) 与 [部署说明](./deploy/README.md)。

## 许可声明

本仓库主体采用 [GPL-3.0](./LICENSE) 开源，第三方依赖归属与许可边界见 [NOTICE](./NOTICE)：

- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa)（`PolyForm-Noncommercial-1.0.0`）：隔离在可插拔 Outbound 边界内。默认构建仅限非商业用途；商业洁净构建请传入 `-tsubasa=false`（或在发布工作流启用 `without_tsubasa=true`）。
- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box)（`GPL-3.0-or-later`） · [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)（`Apache-2.0`） · [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle)（`MIT`）。
