<div align="center">

<picture>
  <img src="./assets/brand/tsubasax-mark.svg" alt="TsubasaX" width="92" height="92" />
</picture>

# TsubasaX

**Built for unreliable networks. Native clients, private mesh, and server suite in one repository.**

**English** · [简体中文](./README.zh-CN.md)

[![Release](https://img.shields.io/github/v/release/shiyang1026/TsubasaX?style=flat-square&label=Release)](https://github.com/shiyang1026/TsubasaX/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/shiyang1026/TsubasaX/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/shiyang1026/TsubasaX/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-GPL--3.0-2563EB?style=flat-square)](./LICENSE)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20iOS%20%7C%20Windows%20%7C%20Android%20%7C%20Linux-18191D?style=flat-square)](#platforms)
[![Core](https://img.shields.io/badge/core-Go%20%2F%20sing--box-00ADD8?style=flat-square)](./core)

[Platforms](#platforms) · [Highlights](#highlights) · [Quick Start](#quick-start) · [Architecture](./docs/architecture.md) · [Server](./server/README.md) · [License](#license)

</div>

<p align="center">
  <img src="./assets/screenshots/hero-showcase.png" alt="TsubasaX macOS and iOS Overview" width="920" />
</p>

TsubasaX is an unofficial third-party cross-platform client and server suite for [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa). It pairs a shared [`sing-box`](https://github.com/SagerNet/sing-box) Go data plane with zero-WebView native UIs, isolated desktop/mobile privilege helpers, and integrated private mesh networking.

## Platforms

| Platform | Requirements | Network Takeover & System Integration | Native UI |
| :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+, Apple Silicon | System Proxy, `utun` TUN & driverless FakeTCP (experimental) via `/Library/LaunchDaemons` | SwiftUI |
| **iOS** | iOS 17+, `arm64` | `NEPacketTunnelProvider` (`< 30 MiB` steady-state), Home/Lock Widgets & Control Center | SwiftUI |
| **Windows** | Windows 10/11, `x64` | System Proxy & WinTun TUN via `TsubasaXHelper` Windows Service | Rust [`gpui-kit`](https://github.com/longbridge/gpui-kit) |
| **Android** | Android 8.0+, `arm64-v8a` / `armeabi-v7a` / `x86_64` | Isolated `:vpn` `VpnService`, 16 KB page alignment, Per-App Proxy & QS Tile | Jetpack Compose (Material 3) |
| **Linux Server** | `amd64` / `arm64` | `tsubasax-node`, `tsubasax-control`, `tsubasax-ctl` & container deployment | Web UI & CLI |

## Highlights

- **Zero-WebView Native Experience**: Platform-native UIs across macOS, iOS, Windows, and Android with interactive iOS 17/18 Home Screen Widgets, Lock Screen accessories, Control Center toggles, and built-in English / Simplified Chinese / Japanese localization.
- **First-Class `tsubasa` Core (`v1.313.71`)**: Pluggable integration supporting Wire v2 Streams, multi-path & relay hops, adaptive FEC/HARQ, 2–3x packet batching, SNI-less Akamai rotation, post-quantum cryptography, HTTP/3 downgrade, AnyTLS fallback, and real-time memory backpressure.
- **Built-in Private Mesh (`*.internal`)**: Connect personal devices and servers over encrypted peer-to-peer tunnels with `*.internal` resolution, automatic LAN service discovery, 24-hour temporary QR sharing, remote exit-node switching with auto-rollback, and zero-trust multi-hop server cascade (`peers.toml` `to =`).
- **Accurate Telemetry & Resilience**: Single-connection Unified Delay (pure 1-RTT probe stripping TCP/TLS handshake), Make-Before-Break network path transitions, link quality scoring, DNS/rule diagnostics, desktop IPv6 anti-leak protection, and `txlan_` LAN device-key authentication.
- **Strict Privilege & Memory Isolation**: Desktop Rust helpers with automatic network rollback on crash; Android isolated `:vpn` process; iOS `50 MiB` Jetsam governance with low-watermark diagnostics and redacted crash logs.
- **Complete Server & Control Plane**: Single-node deployment (`tsubasax-node`), multi-node Web control plane and subscription server (`tsubasax-control`), and operations CLI (`tsubasax-ctl`).

## Quick Start

### Clients

Download prebuilt packages from [GitHub Releases](https://github.com/shiyang1026/TsubasaX/releases) (verify with `SHA256SUMS`):

- **macOS**: Install `TsubasaX-*-macos-arm64.dmg` to `/Applications`. For unsigned builds, clear quarantine once:
  ```bash
  xattr -dr com.apple.quarantine /Applications/TsubasaX.app
  ```
- **iOS**: Install via TestFlight or build/sign `apple/project.yml` with your own Apple Developer team for local device deployment.
- **Windows**: Run `*-windows-amd64-setup.exe` (installer with service setup) or extract `*-windows-amd64-portable.zip`.
- **Android**: Install `TsubasaX-*-android-arm64-v8a.apk` (Obtainium-compatible).

Import a `tsubasa://` link, QR code, or subscription URL, or create a private Mesh network in **Machines**, then connect.

### Server & Source Build

```bash
make help        # List all workspace targets (core, desktop, apple, android, server)
make check       # Run local Format -> Lint -> Test -> Build verification gate
make dev/control # Start local tsubasax-control Web UI, API, and subscription server
```

For production server setup (Docker Compose, systemd, TLS, and Mesh relay cascades), see [Server Guide](./server/README.md), [Deployment Guide](./deploy/README.md), and [Architecture & Lifecycle](./docs/architecture.md).

## License

Licensed under [GPL-3.0](./LICENSE). See [NOTICE](./NOTICE) for third-party attributions and boundaries:

- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) (`PolyForm-Noncommercial-1.0.0`): Isolated behind a pluggable outbound boundary. Default builds are restricted to noncommercial use; pass `-tsubasa=false` (or `without_tsubasa=true` in release workflows) for commercial-clean builds.
- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) (`GPL-3.0-or-later`) · [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) (`Apache-2.0`) · [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle) (`MIT`).
