<div align="center">

<picture>
  <img src="./assets/brand/tsubasax-mark.svg" alt="TsubasaX" width="104" height="104" />
</picture>

# TsubasaX

**Unofficial third-party cross-platform client for the [`tsubasa`](https://github.com/AFK-in-RL/tsubasa) protocol, built on a unified Go data plane and native platform UIs.**

**English** · [简体中文](./README.zh-CN.md)

[![Platforms](https://img.shields.io/badge/platforms-Windows%20%7C%20macOS%20%7C%20iOS%20%7C%20Android%20%7C%20Linux-18191d?style=flat-square)](https://github.com/shiyang1026/TsubasaX)
[![Core](https://img.shields.io/badge/core-Go%201.27%2B%20%2F%20sing--box-00ADD8?style=flat-square)](./core)
[![Desktop](https://img.shields.io/badge/desktop-Rust%20%2F%20gpui--kit-F59E0B?style=flat-square)](./desktop)
[![Control Plane](https://img.shields.io/badge/server-tsubasax--node%20%2F%20tsubasax--control%20%2F%20tsubasax--ctl-22C55E?style=flat-square)](./server)

[Features](#features) · [Architecture](#architecture) · [Supported Platforms](#supported-platforms) · [Quick Start](#quick-start) · [Client Lifecycle](#client-lifecycle) · [Build from Source](#build-from-source) · [License](#license)

</div>

---

> **Development Status**: M0 (Architecture & Bootstrap) and M1 (Unified Core, `outbound/tsubasa`, `tsubasax-helper`, `tsubasax-node`, `tsubasax-control`, `tsubasax-ctl`, and iOS low-memory guardrails) are complete. Active work is in M2 (Cross-Platform Clients). Track milestones in [GitHub Issues](https://github.com/shiyang1026/TsubasaX/issues) and [Milestones](https://github.com/shiyang1026/TsubasaX/milestones).

## Features

- **Unified Data Plane**: A single Go proxy core based on trimmed [`sing-box`](https://github.com/SagerNet/sing-box) shared across desktop and mobile targets, avoiding multi-language protocol duplication.
- **First-Class `tsubasa` Transport**: Pluggable outbound integration for [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) (Streams BBR, adaptive GF(256) FEC + HARQ, multi-path port hopping, obfuscation, and TCP/TLS fallback) engineered for high-loss links.
- **Routing, Policy Groups & DNS**: Rule / Global / Direct modes; Selector, URLTest, Fallback, and LoadBalance groups; binary `.srs` Rule-Sets with automatic updates, GeoIP/GeoSite, and desktop `PROCESS-NAME` routing; FakeIP, DoH/DoT/DoQ, and TLS/HTTP/QUIC sniffing.
- **System Proxy & Privileged TUN Mode**: Seamless switching between system proxy and TUN virtual interfaces, backed by an isolated Rust privileged helper on desktop (ACL authentication, firewall/route management, atomic crash recovery) and minimal native VPN shells on mobile.
- **Server & Multi-Node Control Plane**: Single-node deployment wrapper (`tsubasax-node` with systemd/Docker, `nftables` port hopping, ACME/TLS pin), centralized control plane (`tsubasax-control` with embedded Web UI, REST API, `/healthz`, `/metrics`, `/sub/<token>`), and dual-mode CLI (`tsubasax-ctl` over REST API or decentralized SSH `nodes.yaml`).
- **Real-Time Observability**: Live throughput charts, active connection inspection (matched rule, process, outbound chain, manual disconnect), redacted structured logs, service connectivity & region-unlock probes, and `tsubasa` link telemetry.
- **Native Platform Experience**: Built with native UI toolkits and modern OS design languages per platform family rather than WebViews, including native Windows install and uninstall wizards.

## Architecture

TsubasaX enforces strict three-layer isolation:

| Layer | Implementation | Responsibility |
| :--- | :--- | :--- |
| **Proxy Core** | Trimmed `sing-box` (Go) + pluggable `outbound/tsubasa` | Inbound (Mixed/TUN), DNS/FakeIP/Sniffer, rule & policy engine, outbound protocols, authenticated Control API (`tsubasax-core`, `libtsubasax.xcframework`, `libtsubasax.aar`) |
| **Platform Helper** | Desktop: Rust service (`tsubasax-helper`)<br>Mobile: Swift `NEPacketTunnelProvider` / Kotlin `VpnService` | Desktop privilege isolation (Windows Service / LaunchDaemon / systemd), ACL checks, route & firewall recovery; thin mobile TUN FD acquisition |
| **UI** | Apple: SwiftUI (macOS & iOS)<br>Windows / Linux: Rust + [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)<br>Android: Kotlin + Jetpack Compose | Presentation, profile/subscription management, latency tests, install/uninstall wizards, and real-time observability (zero wire-protocol or routing logic) |
| **Server & Control Plane** | Go (`tsubasax-node`, `tsubasax-control`, `tsubasax-ctl`) | Single-node runtime management, centralized Web/API/subscription distribution, and transactional SSH `peers.toml` sync with rollback |

## Supported Platforms

| Platform | Minimum OS | Architecture | Network Takeover | UI Stack & OS Design Language |
| :--- | :--- | :--- | :--- | :--- |
| **Windows** | Windows 10/11 | `x64` | System Proxy, WinTun TUN via Windows Service helper | Rust [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) (Windows 11 Fluent 2, native setup/uninstall wizards) |
| **macOS** | macOS 14+ | Apple Silicon (`arm64`), Intel (`x64`) | System Proxy, `utun` TUN via `SMAppService` LaunchDaemon helper | Native SwiftUI (`NavigationSplitView`, `MenuBarExtra`, macOS 26 Liquid Glass) |
| **iOS** | iOS 17+ | `arm64` | `NEPacketTunnelProvider` (steady-state RSS `< 30 MiB`, peak `< 40 MiB`, 50 MiB hard limit) | Native SwiftUI (`TabView`, `.tabBarMinimizeBehavior`, `.tabViewBottomAccessory`, iOS 26 Liquid Glass) |
| **Android** | Android 8.0+ (API 26+) | `arm64-v8a` | `VpnService`, per-app proxy (`addDisallowedApplication`), Quick Settings Tile | Kotlin Jetpack Compose + Material 3 (Edge-to-Edge, Dynamic Color, Predictive Back) |
| **Linux** | Modern systemd distros | `x64`, `arm64` | System Proxy, TUN via `systemd` helper | Rust `gpui-kit` / headless `tsubasax-core` |

## Quick Start

The repository provides an orthogonal `Makefile` for building, verifying, and launching an isolated local development sandbox under `.dev-run/`:

```bash
# Show all orthogonal targets and parameters
make help

# Run full local verification gate (fmt-check -> lint -> test -> build)
make check

# Launch the Windows desktop client in an isolated portable sandbox
make dev/client

# Self-test the native Windows Install / Uninstall Wizard in sandbox mode
make dev/install-wizard
make dev/uninstall-wizard

# Run local tsubasax-control web/API/subscription server
make dev/control
```

## Client Lifecycle

All clients enforce consistent lifecycle guarantees:

- **Install & Uninstall**:
  - **Windows**: Native `gpui-kit` Install & Uninstall Wizards featuring system Light/Dark adaptation, strict path & symlink preflight validation, same-volume transactional stage-and-swap directory replacement with automatic rollback, optional `TsubasaXHelper` service registration, locked-file retry, exportable cleanup reports, and explicit Keep-Config vs Clean-Uninstall modes; distributed alongside Portable ZIP and Inno Setup packaging.
  - **macOS**: Unsigned / ad-hoc arm64 DMG for open-source distribution (remove quarantine via `xattr -dr com.apple.quarantine /Applications/TsubasaX.app` on first launch; Developer ID notarized builds are also supported by the workflow), with in-app `SMAppService.daemon` registration and helper removal.
  - **iOS**: 3-step onboarding with VPN permission recovery; Argon2id PSK pre-derivation and `.srs` rule-set updates run strictly in the main app process.
  - **Android**: GitHub Release signed APK with full per-app selector (`QUERY_ALL_PACKAGES`), battery-unrestricted guidance, and Quick Settings Tile authorization flow.
- **Resource Governance & Recovery**:
  - Local disk budgets: rolling logs capped at `50 MiB` (`5 x 10 MiB`, 7-day retention), `.srs` cache capped at `32 MiB` with `.prev` rollback, redacted diagnostic bundles capped at `20 MiB`.
  - Automatic rollback of system proxy, DNS, routes, and virtual interfaces on crash, exit, or via one-click network repair (`tsubasax-helper` `RecoverNetwork`).

## Build from Source

| Target | Required Toolchain |
| :--- | :--- |
| **Proxy Core (`tsubasax-core`) & Server** | Go 1.27+, `gomobile` (for iOS `XCFramework` and Android `AAR`) |
| **Desktop Helper & Windows UI** | Rust 1.88+ / 1.100+ (MSVC on Windows) |
| **macOS / iOS UI** | macOS host with Xcode 16+ |
| **Android UI** | JDK 17+, Android SDK & NDK |

Additional references:

- [Server & Control Plane Guide](./server/README.md)
- [Deployment Assets Guide](./deploy/README.md)
- [Git Commit Specification](./docs/git-commit-specification.md)

## License

This repository is licensed under the [GNU General Public License v3.0](./LICENSE). See [NOTICE](./NOTICE) for full third-party attribution and license boundaries:

- [`SagerNet/sing-box`](https://github.com/SagerNet/sing-box) — `GPL-3.0-or-later`
- [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) — `PolyForm-Noncommercial-1.0.0` (isolated behind a pluggable outbound boundary; default builds bundling `tsubasa` are restricted to noncommercial use unless you hold a separate commercial license; pass `-tags without_tsubasa` for commercial-clean builds)
- [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) — `Apache-2.0`
- [`sparkle-project/Sparkle`](https://github.com/sparkle-project/Sparkle) — `MIT`
