<div align="center">

<picture>
  <img src="./assets/brand/tsubasax-mark.svg" alt="TsubasaX" width="96" height="96" />
</picture>

# TsubasaX

**Built for unreliable networks. Native speed on every screen.**

**English** · [简体中文](./README.zh-CN.md)

[![Release](https://img.shields.io/github/v/release/shiyang1026/TsubasaX?style=flat-square&label=Release)](https://github.com/shiyang1026/TsubasaX/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/shiyang1026/TsubasaX/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/shiyang1026/TsubasaX/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-GPL--3.0-2563EB?style=flat-square)](./LICENSE)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20iOS%20%7C%20Windows%20%7C%20Android%20%7C%20Linux-18191D?style=flat-square)](#platforms)
[![Core](https://img.shields.io/badge/core-Go%20%2F%20sing--box-00ADD8?style=flat-square)](./core)

[Platforms](#platforms) · [Highlights](#highlights) · [Quick Start](#quick-start) · [Architecture](./docs/architecture.md) · [Server](./server/README.md) · [License](#license)

</div>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="./assets/screenshots/macos-overview-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="./assets/screenshots/macos-overview-light.png" />
    <img src="./assets/screenshots/macos-overview-light.png" alt="TsubasaX macOS Overview" width="840" />
  </picture>
</p>

TsubasaX is an unofficial third-party cross-platform client and server suite for [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa), built on a shared [`sing-box`](https://github.com/SagerNet/sing-box) Go core and platform-native UIs.

## Platforms

| Platform | Requirements | Network Mode | Native UI |
| :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+, Apple Silicon | System Proxy & `utun` TUN (`SMAppService`) | SwiftUI |
| **iOS** | iOS 17+, `arm64` | `NEPacketTunnelProvider` (`< 30 MiB` steady-state) | SwiftUI |
| **Windows** | Windows 10/11, `x64` | System Proxy & WinTun TUN (`TsubasaXHelper`) | Rust [`gpui-kit`](https://github.com/longbridge/gpui-kit) |
| **Android** | Android 8.0+, `arm64-v8a` / `armeabi-v7a` / `x86_64` | Isolated `:vpn` `VpnService`, Per-App Proxy & Tile | Jetpack Compose (Material 3) |
| **Linux Server** | `amd64` / `arm64` | `tsubasax-node`, `tsubasax-control`, `tsubasax-ctl` | Web UI & CLI |

## Highlights

- **Zero-WebView Native UI**: SwiftUI on Apple, Rust `gpui-kit` on Windows, and Jetpack Compose on Android.
- **First-Class `tsubasa` Core**: Pluggable integration for Wire v2 Streams, multi-path/relay hops, adaptive FEC/HARQ, HTTP/3 downgrade, and AnyTLS fallback.
- **Strict Privilege Isolation**: Desktop Rust helpers with automatic crash rollback; Android isolated `:vpn` process with 16 KB page alignment.
- **Routing & Live Observability**: Rule / Global / Direct modes, `.srs` Rule-Sets, per-path telemetry, DNS/rule diagnostics, QR import/share, and redacted logs.
- **Full Server Suite**: Single-node deployment (`tsubasax-node`), fleet control plane (`tsubasax-control`), and CLI (`tsubasax-ctl`).

## Quick Start

### Download

Get prebuilt packages from [GitHub Releases](https://github.com/shiyang1026/TsubasaX/releases) (verify with `SHA256SUMS`):

- **Android**: `TsubasaX-*-android-arm64-v8a.apk` (most 64-bit devices; Obtainium-compatible).
- **Windows**: `*-windows-amd64-setup.exe` or `*-windows-amd64-portable.zip`.
- **macOS**: `TsubasaX-*-macos-arm64.dmg` — copy to `/Applications`, then clear quarantine once for unsigned builds:
  ```bash
  xattr -dr com.apple.quarantine /Applications/TsubasaX.app
  ```

Import a `tsubasa://` link, QR code, or subscription URL and connect.

### Build from Source

```bash
make help        # List all workspace targets (core, desktop, apple, android, server)
make check       # Run local fmt-check -> lint -> test -> build gate
make dev/control # Start local tsubasax-control Web UI, API, and subscription server
```

See [Architecture & Lifecycle](./docs/architecture.md), [Server Guide](./server/README.md), and [Deployment Guide](./deploy/README.md) for engineering details.

## License

Licensed under [GPL-3.0](./LICENSE). See [NOTICE](./NOTICE) for third-party attributions:

- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) (`PolyForm-Noncommercial-1.0.0`): Isolated behind a pluggable outbound boundary. Default builds are restricted to noncommercial use; pass `-tsubasa=false` (or `without_tsubasa=true` in release workflows) for commercial-clean builds.
- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) (`GPL-3.0-or-later`) · [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) (`Apache-2.0`) · [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle) (`MIT`).
