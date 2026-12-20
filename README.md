<div align="center">

# Oro Proxy

Cross-platform proxy client and loss-resilient network transport built on a unified Go data plane and native platform interfaces.

**English** · [简体中文](./README.zh-CN.md)

[Features](#features) · [Architecture](#architecture) · [Supported Platforms](#supported-platforms) · [Build from Source](#build-from-source) · [Documentation](#documentation) · [License](#license)

</div>

> **Status**: Active architecture & scaffolding phase (M0). Binary releases are not yet published; track progress in [GitHub Issues](https://github.com/allrealai/oro-proxy/issues) and [Milestones](https://github.com/allrealai/oro-proxy/milestones).

## Features

- **Unified Data Plane**: A single Go proxy core based on trimmed [`sing-box`](https://github.com/SagerNet/sing-box) shared across desktop and mobile platforms, eliminating multi-language protocol duplication.
- **First-Class `tsubasa` Transport**: Pluggable outbound integration for [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) (Streams BBR, adaptive GF(256) FEC + HARQ, multi-path port hopping, obfuscation, and TCP/TLS fallback) engineered for high-loss links.
- **Routing, Policy Groups & DNS**: Rule / Global / Direct modes; Selector, URLTest, Fallback, and LoadBalance groups; binary `.srs` Rule-Sets, GeoIP/GeoSite, and process-based routing; FakeIP, DoH/DoT/DoQ, and TLS/HTTP/QUIC protocol sniffing.
- **System Proxy & Privileged TUN Mode**: Seamless switching between system proxy and TUN virtual interfaces, backed by an isolated Rust privileged helper on desktop (ACL authentication, firewall/route management, crash recovery) and minimal native VPN shells on mobile.
- **Real-Time Observability**: Live throughput and usage metrics, active connection inspection (matched rule, process, outbound chain, manual disconnect), DNS query tracing, structured logs, and `tsubasa` link telemetry.
- **Native Platform Experience**: Built with native UI toolkits per platform family for minimal overhead and OS-native ergonomics rather than mobile WebViews.

## Architecture

Oro Proxy enforces strict three-layer isolation:

| Layer | Implementation | Responsibility |
| :--- | :--- | :--- |
| **Proxy Core** | Trimmed `sing-box` (Go) + pluggable `outbound/tsubasa` | Inbound (Mixed/TUN), DNS/FakeIP/Sniffer, rule & policy engine, outbound protocols, Control API (`oro-core`, `liboro.xcframework`, `liboro.aar`) |
| **Platform Helper** | Desktop: Rust service (`oro-helper`)<br>Mobile: Swift `NEPacketTunnelProvider` / Kotlin `VpnService` | Desktop privilege isolation (Windows Service / LaunchDaemon / systemd), ACL checks, route & firewall recovery; thin mobile TUN FD acquisition |
| **UI** | Apple: SwiftUI (macOS & iOS)<br>Windows / Linux: Rust + [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)<br>Android: Kotlin + Jetpack Compose | Presentation, profile/subscription management, latency tests, and real-time observability (zero wire-protocol or routing logic) |

## Supported Platforms

| Platform | Minimum OS | Architecture | Network Takeover |
| :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+ | Apple Silicon (`arm64`), Intel (`x64`) | System Proxy, `utun` TUN via LaunchDaemon helper |
| **iOS** | iOS 17+ | `arm64` | `NEPacketTunnelProvider` (target steady-state RSS < 30 MiB) |
| **Windows** | Windows 10/11 | `x64` | System Proxy, WinTun TUN via Windows Service helper |
| **Android** | Android 8.0+ (API 26+) | `arm64-v8a` | `VpnService`, per-app proxy, Quick Settings Tile |
| **Linux** | Modern systemd distros | `x64`, `arm64` | System Proxy, TUN via `systemd` helper |

## Build from Source

Prerequisites vary by target platform (build scripts will be added in Milestone M0):

| Target | Required Toolchain |
| :--- | :--- |
| **Proxy Core (`oro-core`)** | Go 1.24+, `gomobile` (for iOS `XCFramework` and Android `AAR`) |
| **Desktop Helper & Windows UI** | Rust stable toolchain (MSVC on Windows) |
| **macOS / iOS UI** | macOS host with Xcode 16+ |
| **Android UI** | JDK 17+, Android SDK & NDK |

## Documentation

- [RFC-0001: Layered Architecture & Core Stack Selection](./docs/architecture/0001-vision-and-architecture-rfc.md)
- [Product Requirements & Milestone Exit Criteria](./docs/requirements/flclash-benchmark-and-scope.md)

## License

This repository is currently private during active development. Key upstream components carry distinct licenses that are respected through explicit architectural boundaries:

- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) — `GPL-3.0`
- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) — `PolyForm-Noncommercial-1.0.0` (isolated behind a pluggable outbound interface; noncommercial evaluation only unless a separate commercial license is obtained)
- [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) — `Apache-2.0`
