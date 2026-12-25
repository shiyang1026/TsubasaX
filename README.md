<div align="center">

<picture>
  <img src="./assets/brand/tsubasax-mark.svg" alt="TsubasaX" width="96" height="96" />
</picture>

# TsubasaX

**Built for unreliable networks. Native speed on every screen.**

**English** · [简体中文](./README.zh-CN.md)

[![CI](https://img.shields.io/github/actions/workflow/status/shiyang1026/TsubasaX/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/shiyang1026/TsubasaX/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-GPL--3.0-2563EB?style=flat-square)](./LICENSE)
[![Platforms](https://img.shields.io/badge/platforms-macOS%20%7C%20iOS%20%7C%20Windows%20%7C%20Linux-18191D?style=flat-square)](#platforms)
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

TsubasaX is an unofficial third-party cross-platform client and server suite for the [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) protocol, powered by a unified [`sing-box`](https://github.com/SagerNet/sing-box) Go core and platform-native UIs.

## Platforms

| Platform | Status | Network Mode | Native UI |
| :--- | :--- | :--- | :--- |
| **macOS** (`14+`, Apple Silicon) | Active | System Proxy & `utun` TUN (`SMAppService`) | SwiftUI |
| **iOS** (`17+`, `arm64`) | Active | `NEPacketTunnelProvider` (`< 30 MiB` steady-state) | SwiftUI |
| **Windows** (`10/11`, `x64`) | In Progress ([`#21`](https://github.com/shiyang1026/TsubasaX/issues/21)) | System Proxy & WinTun TUN (`TsubasaXHelper`) | Rust [`gpui-kit`](https://github.com/longbridge/gpui-kit) |
| **Linux Server** (`amd64` / `arm64`) | Active | `tsubasax-node` / `tsubasax-control` / `tsubasax-ctl` | Web UI & CLI |
| **Android** (`8.0+`, `arm64-v8a`) | Planned ([`#14`](https://github.com/shiyang1026/TsubasaX/issues/14)) | `VpnService` | Jetpack Compose |

## Highlights

- **Platform-Native UI**: Built with SwiftUI on Apple platforms and Rust `gpui-kit` on Windows for crisp typography, low memory overhead, and zero WebView runtime.
- **First-Class `tsubasa` Transport**: Pluggable integration for `AFK-in-RL/tsubasa` (Streams BBR, adaptive FEC + HARQ, port hopping, and TCP/TLS fallback) over a single shared Go core.
- **System Proxy & Privileged TUN**: Switch cleanly between system proxy and TUN takeover, backed by an isolated Rust helper with audit-token/ACL auth and automatic crash network rollback.
- **Rules, Policy Groups & Live Telemetry**: Rule / Global / Direct modes, `.srs` Rule-Sets, latency tests, live throughput charts, active connection auditing, and redacted logs.
- **Complete Server Suite**: Deploy single nodes with `tsubasax-node` or manage multi-node fleets and subscriptions with `tsubasax-control` and `tsubasax-ctl`.

## Quick Start

### End Users

1. Download the build for your platform from [GitHub Releases](https://github.com/shiyang1026/TsubasaX/releases) (or build from source below).
2. On macOS open-source unsigned builds, move `TsubasaX.app` to `/Applications` and clear quarantine once:
   ```bash
   xattr -dr com.apple.quarantine /Applications/TsubasaX.app
   ```
3. Import a `tsubasa://` URI or subscription link, pick **System Proxy** or **TUN**, and connect.

### Developers

```bash
make help        # List all workspace targets (core, desktop, apple, server)
make check       # Run local fmt-check -> lint -> test -> build gate
make dev/control # Start local tsubasax-control Web UI, API, and subscription server
```

For three-layer architecture boundaries, client lifecycle guarantees, and full toolchains, see [Architecture & Lifecycle](./docs/architecture.md), [Server Guide](./server/README.md), and [Deployment Guide](./deploy/README.md).

## License

TsubasaX is licensed under the [GNU General Public License v3.0](./LICENSE). See [NOTICE](./NOTICE) for full third-party attribution and boundaries:

- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) (`PolyForm-Noncommercial-1.0.0`): Isolated behind a pluggable outbound boundary. Default builds bundling `tsubasa` are restricted to noncommercial use unless you hold a separate upstream license; pass `-tags without_tsubasa` for commercial-clean builds.
- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) (`GPL-3.0-or-later`) · [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) (`Apache-2.0`) · [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle) (`MIT`).
