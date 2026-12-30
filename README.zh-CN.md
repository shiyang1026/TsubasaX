<div align="center">

<picture>
  <img src="./assets/brand/tsubasax-mark.svg" alt="TsubasaX" width="92" height="92" />
</picture>

# TsubasaX

**为弱网链路而生，全平台原生客户端、私有设备组网与服务端套件一体化方案。**

[English](./README.md) · **简体中文**

[![Release](https://img.shields.io/github/v/release/shiyang1026/TsubasaX?style=flat-square&label=Release)](https://github.com/shiyang1026/TsubasaX/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/shiyang1026/TsubasaX/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/shiyang1026/TsubasaX/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-GPL--3.0-2563EB?style=flat-square)](./LICENSE)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20iOS%20%7C%20Windows%20%7C%20Android%20%7C%20Linux-18191D?style=flat-square)](#支持平台)
[![Core](https://img.shields.io/badge/core-Go%20%2F%20sing--box-00ADD8?style=flat-square)](./core)

[支持平台](#支持平台) · [核心特性](#核心特性) · [快速开始](#快速开始) · [架构与规范](./docs/architecture.md) · [服务端指南](./server/README.zh-CN.md) · [许可声明](#许可声明)

</div>

<p align="center">
  <img src="./assets/screenshots/hero-showcase.png" alt="TsubasaX macOS 与 iOS 真机界面" width="920" />
</p>

TsubasaX 是 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) 协议的第三方跨平台客户端与服务端套件（非官方），以统一 [`sing-box`](https://github.com/SagerNet/sing-box) Go 数据面为核心，结合各平台零 WebView 原生界面、权限隔离后台服务与内置私有设备组网。

## 支持平台

| 平台 | 运行要求 | 接管方式与系统集成 | 原生界面 |
| :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+，Apple Silicon | 系统代理、`utun` TUN 与无驱动 FakeTCP（实验性），经 `/Library/LaunchDaemons` 托管 | SwiftUI |
| **iOS** | iOS 17+，`arm64` | `NEPacketTunnelProvider`（稳态 `< 30 MiB`）、主屏幕/锁屏小组件与控制中心控件 | SwiftUI |
| **Windows** | Windows 10/11，`x64` | 系统代理与 WinTun TUN，经 `TsubasaXHelper` Windows 服务托管 | Rust [`gpui-kit`](https://github.com/longbridge/gpui-kit) |
| **Android** | Android 8.0+，`arm64-v8a` / `armeabi-v7a` / `x86_64` | 独立 `:vpn` `VpnService`、16 KB 页对齐、分应用代理与快捷磁贴 | Jetpack Compose（Material 3） |
| **Linux 服务端** | `amd64` / `arm64` | `tsubasax-node`、`tsubasax-control`、`tsubasax-ctl` 与容器化部署 | Web 后台与 CLI |

## 核心特性

- **全平台原生零 WebView 体验**：macOS 与 iOS 采用 SwiftUI（含 iOS 17/18 主屏幕交互小组件、锁屏组件与控制中心独立开关），Windows 采用 Rust `gpui-kit`，Android 采用 Jetpack Compose，内置简中 / 英文 / 日文三语界面。
- **一等公民 `tsubasa` 内核（`v1.313.71`）**：可插拔集成 Wire v2 Streams、多路径与中继跳数、自适应 FEC/HARQ、2–3x 批量收发、无 SNI Akamai 轮换、后量子加密、HTTP/3 降级、AnyTLS 回落与低内存实时背压反馈。
- **内置私有设备组网（`*.internal`）**：与代理通道并行工作，提供零配置 `*.internal` 域名解析、局域网服务自动发现、24 小时临时二维码分享、远端设备出口切换与失联自动回滚，以及服务端零信任多跳级联（`peers.toml` `to =`）。
- **标准延迟探测与链路韧性**：单连接复用 Unified Delay（剥离建连与 TLS 握手的纯 1-RTT 探测）、Make-Before-Break 网络切换、链路评分卡、DNS/规则试算、桌面端 IPv6 防泄漏及 `txlan_` 局域网设备密钥鉴权。
- **严格权限与内存治理**：桌面端由独立 Rust 特权服务托管并支持异常崩溃自动恢复系统网络；Android 采用独立 `:vpn` 进程；iOS 针对 `50 MiB` Jetsam 预算提供低水位遥测与脱敏崩溃诊断。
- **完整服务端与控制面**：同仓提供单机运维 `tsubasax-node`、多节点控制面与订阅服务 `tsubasax-control` 及命令行工具 `tsubasax-ctl`。

## 快速开始

### 客户端安装

前往 [GitHub Releases](https://github.com/shiyang1026/TsubasaX/releases) 下载对应平台包（可配合 `SHA256SUMS` 校验）：

- **macOS**：安装 `TsubasaX-*-macos-arm64.dmg` 至 `/Applications`，无签名版本首次使用前执行一次：
  ```bash
  xattr -dr com.apple.quarantine /Applications/TsubasaX.app
  ```
- **iOS**：通过 TestFlight 安装，或使用个人 Apple 开发者团队基于 `apple/project.yml` 本地签名构建。
- **Windows**：运行 `*-windows-amd64-setup.exe`（自动注册系统服务）或解压 `*-windows-amd64-portable.zip`。
- **Android**：安装 `TsubasaX-*-android-arm64-v8a.apk`（兼容 Obtainium 自动追踪更新）。

导入 `tsubasa://` 链接、二维码或订阅地址，或在 **设备** 页面新建私有组网后即可连接。

### 服务端与源码构建

```bash
make help        # 查看全仓构建目标（core / desktop / apple / android / server）
make check       # 执行本地全链路门禁（Format -> Lint -> Test -> Build）
make dev/control # 本地启动 tsubasax-control Web 后台、API 与订阅服务
```

服务端容器部署、systemd 托管、TLS 与 Mesh 多跳级联配置见 [服务端指南](./server/README.zh-CN.md)、[部署说明](./deploy/README.md) 与 [架构与生命周期文档](./docs/architecture.md)。

## 许可声明

本仓库主体采用 [GPL-3.0](./LICENSE) 开源，第三方依赖归属与许可边界见 [NOTICE](./NOTICE)：

- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa)（`PolyForm-Noncommercial-1.0.0`）：隔离在可插拔 Outbound 边界内。默认构建仅限非商业用途；商业洁净构建请传入 `-tsubasa=false`（或在发布工作流启用 `without_tsubasa=true`）。
- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box)（`GPL-3.0-or-later`） · [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)（`Apache-2.0`） · [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle)（`MIT`）。
