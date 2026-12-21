<div align="center">

# Oro Proxy

Cross-platform proxy client and loss-resilient network transport built on a unified Go data plane and native platform interfaces.

**English** · [简体中文](./README.zh-CN.md)

[Features](#features) · [Architecture](#architecture) · [Supported Platforms](#supported-platforms) · [Client Lifecycle & UX](#client-lifecycle--ux) · [Build from Source](#build-from-source) · [License](#license)

</div>

> **Status**: M0 (Architecture & Bootstrap) and M1 (Unified Core, `outbound/tsubasa`, `oro-helper`, `oro-node`, `oro-control`, `oro-ctl`, and iOS low-memory guardrails) are complete; active development is in M2 (Cross-Platform Clients). Track progress in [GitHub Issues](https://github.com/allrealai/oro-proxy/issues) and [Milestones](https://github.com/allrealai/oro-proxy/milestones).

## Features

- **Unified Data Plane**: A single Go proxy core based on trimmed [`sing-box`](https://github.com/SagerNet/sing-box) shared across desktop and mobile platforms, eliminating multi-language protocol duplication.
- **First-Class `tsubasa` Transport**: Pluggable outbound integration for [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) (Streams BBR, adaptive GF(256) FEC + HARQ, multi-path port hopping, obfuscation, and TCP/TLS fallback) engineered for high-loss links.
- **Routing, Policy Groups & DNS**: Rule / Global / Direct modes; Selector, URLTest, Fallback, and LoadBalance groups; binary `.srs` Rule-Sets with automatic updates, GeoIP/GeoSite, and desktop `PROCESS-NAME` routing; FakeIP, DoH/DoT/DoQ, and TLS/HTTP/QUIC protocol sniffing.
- **System Proxy & Privileged TUN Mode**: Seamless switching between system proxy and TUN virtual interfaces, backed by an isolated Rust privileged helper on desktop (ACL authentication, firewall/route management, crash recovery) and minimal native VPN shells on mobile.
- **Server & Multi-Node Control Plane**: Single-node deployment wrapper (`oro-node` with systemd/Docker, `nftables` port hopping, ACME/TLS pin) alongside centralized control plane (`oro-control` with embedded Web UI, REST API, `/healthz`, `/metrics`, `/sub/<token>`) and dual-mode CLI (`oro-ctl` over REST API or decentralized SSH `nodes.yaml`).
- **Real-Time Observability**: Live throughput and cumulative traffic, active connection inspection (matched rule, process, outbound chain, manual disconnect), structured logs with credential redaction, and `tsubasa` link telemetry.
- **Native Platform Experience**: Built with native UI toolkits and modern OS design languages per platform family rather than mobile WebViews.

## Architecture

Oro Proxy enforces strict three-layer isolation:

| Layer | Implementation | Responsibility |
| :--- | :--- | :--- |
| **Proxy Core** | Trimmed `sing-box` (Go) + pluggable `outbound/tsubasa` | Inbound (Mixed/TUN), DNS/FakeIP/Sniffer, rule & policy engine, outbound protocols, authenticated Control API (`oro-core`, `liboro.xcframework`, `liboro.aar`) |
| **Platform Helper** | Desktop: Rust service (`oro-helper`)<br>Mobile: Swift `NEPacketTunnelProvider` / Kotlin `VpnService` | Desktop privilege isolation (Windows Service / LaunchDaemon / systemd), ACL checks, route & firewall recovery; thin mobile TUN FD acquisition |
| **UI** | Apple: SwiftUI (macOS & iOS)<br>Windows / Linux: Rust + [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)<br>Android: Kotlin + Jetpack Compose | Presentation, profile/subscription management, latency tests, and real-time observability (zero wire-protocol or routing logic) |
| **Server & Control Plane** | Go (`oro-node`, `oro-control`, `oro-ctl`) | Single-node runtime management, centralized Web/API/subscription distribution, and transactional SSH `peers.toml` sync with rollback |

## Supported Platforms

| Platform | Minimum OS | Architecture | Network Takeover | UI Stack & OS Design Language |
| :--- | :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+ | Apple Silicon (`arm64`), Intel (`x64`) | System Proxy, `utun` TUN via `SMAppService` LaunchDaemon helper | Native SwiftUI (`NavigationSplitView`, `MenuBarExtra`, macOS 26 Liquid Glass) |
| **iOS** | iOS 17+ | `arm64` | `NEPacketTunnelProvider` (steady-state RSS `< 30 MiB`, peak `< 40 MiB`, 50 MiB Jetsam hard limit) | Native SwiftUI (`TabView`, `.tabBarMinimizeBehavior`, `.tabViewBottomAccessory`, iOS 26 Liquid Glass) |
| **Windows** | Windows 10/11 | `x64` | System Proxy, WinTun TUN via Windows Service helper | Rust [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) (`gpui-component` 120 FPS virtual table, Windows 11 Fluent 2) |
| **Android** | Android 8.0+ (API 26+) | `arm64-v8a` | `VpnService`, per-app proxy (`addDisallowedApplication`), Quick Settings Tile | Kotlin Jetpack Compose + Material 3 (Edge-to-Edge, Dynamic Color, Predictive Back) |
| **Linux** | Modern systemd distros | `x64`, `arm64` | System Proxy, TUN via `systemd` helper | Rust `gpui-kit` / headless `oro-core` |

## Client Lifecycle & UX

All clients share consistent lifecycle guarantees and native ergonomics:

- **Install & Onboarding**:
  - **Windows**: Inno Setup installer (registers `OroProxyHelper` Windows Service with dual keep-config / clean-uninstall modes) plus Portable ZIP (starts unprivileged in System Proxy mode; elevates on demand for TUN).
  - **macOS**: Developer ID signed and notarized DMG with in-app `SMAppService.daemon` registration and built-in helper removal & clean uninstall flow.
  - **iOS**: 3-step onboarding with VPN permission recovery; Argon2id PSK pre-derivation and `.srs` rule-set updates run strictly in the main app process.
  - **Android**: GitHub Release signed APK with full per-app selector (`QUERY_ALL_PACKAGES`), battery-unrestricted guidance, and Quick Settings Tile authorization flow.
- **Navigation & System Integration**:
  - **Desktop (macOS / Windows)**: 5-section sidebar (Dashboard, Nodes & Groups, Rules, Connections, Logs & Settings), close-to-tray/menubar by default, and full quick-control menus (toggle, System Proxy / TUN, Rule / Global / Direct, node switch, refresh subscriptions, one-click network repair).
  - **iOS**: 4-tab layout (Home, Nodes, Observability, Settings) with clear notice that iOS sandboxing does not allow rule-level per-app routing.
  - **Android**: 3-tab layout (Home, Nodes, Settings with Per-App Proxy) plus `TileService` Quick Settings toggle.
- **Resource, Recovery & Clean Uninstall**:
  - Disk budgets: rolling logs capped at `50 MiB` (`5 x 10 MiB`, 7-day retention), `.srs` cache capped at `32 MiB` with `.prev` rollback, redacted diagnostic bundles capped at `20 MiB`.
  - Automatic rollback of system proxy, DNS, routes, and virtual interfaces on crash, exit, or via one-click network repair (`oro-helper` `RecoverNetwork`).
  - Clean uninstall removes background services, virtual interfaces, startup entries, system proxy residues, caches, and Keychain/AppData directories cleanly.

## Build from Source

| Target | Required Toolchain |
| :--- | :--- |
| **Proxy Core (`oro-core`) & Server** | Go 1.27+, `gomobile` (for iOS `XCFramework` and Android `AAR`) |
| **Desktop Helper & Windows UI** | Rust 1.100+ (MSVC on Windows) |
| **macOS / iOS UI** | macOS host with Xcode 16+ |
| **Android UI** | JDK 17+, Android SDK & NDK |

Additional repository references:

- [Deployment Assets Guide](./deploy/README.md)
- [Git Commit Specification](./docs/git-commit-specification.md)

## License

This repository is currently private during active development. Key upstream components carry distinct licenses that are respected through explicit architectural boundaries:

- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) — `GPL-3.0`
- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) — `PolyForm-Noncommercial-1.0.0` (isolated behind a pluggable outbound interface; noncommercial evaluation only unless a separate commercial license is obtained)
- [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) — `Apache-2.0`
