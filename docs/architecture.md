# TsubasaX Architecture & Client Lifecycle

This document records the cross-platform architecture, layer boundaries, platform capability matrix, and client lifecycle guarantees for TsubasaX.

## Three-Layer Isolation

TsubasaX enforces strict separation between data-plane logic, OS privilege management, and platform UIs:

| Layer | Implementation | Responsibility |
| :--- | :--- | :--- |
| **Proxy Core** | Trimmed [`sing-box`](https://github.com/SagerNet/sing-box) (Go) + pluggable `outbound/tsubasa` | Inbound (`mixed` / `tun`), DNS / FakeIP / Sniffer, rule & policy group engine, outbound protocols, authenticated Control API (`tsubasax-core`, `libtsubasax.xcframework`, `libtsubasax.aar`) |
| **Platform Helper** | Desktop: Rust service (`tsubasax-helper`)<br>Mobile: Swift `NEPacketTunnelProvider` / Kotlin `VpnService` | Desktop privilege isolation (Windows Service / macOS `/Library/LaunchDaemons` with `root:wheel`-locked `/Library/PrivilegedHelperTools` / Linux `systemd`), peer ACL/audit-token authentication, route & firewall recovery; minimal mobile TUN FD acquisition |
| **UI** | Apple: SwiftUI (macOS & iOS)<br>Windows / Linux: Rust + [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit)<br>Android: Kotlin + Jetpack Compose | Presentation, profile/subscription management, latency probes, native install/uninstall wizards, and real-time observability (zero wire-protocol or routing logic) |
| **Server & Control Plane** | Go (`tsubasax-node`, `tsubasax-control`, `tsubasax-ctl`) | Single-node runtime wrapper (`systemd` / Docker, `nftables` port hopping, ACME/TLS pin), centralized Web/API/subscription server, and transactional SSH `peers.toml` sync with rollback |

## Platform Matrix

| Platform | Minimum OS | Target Arch | Network Takeover | UI Stack & OS Design Language |
| :--- | :--- | :--- | :--- | :--- |
| **macOS** | macOS 14+ | Apple Silicon (`arm64`), Intel (`x64`) | System Proxy, `utun` TUN via `/Library/LaunchDaemons` system service (`tsubasax-helper`) | Native SwiftUI (`MenuBarExtra`, floating sidebar shell, macOS Liquid Glass) |
| **iOS** | iOS 17+ | `arm64` | `NEPacketTunnelProvider` (steady-state RSS `< 30 MiB`, peak `< 40 MiB`, `50 MiB` Jetsam hard limit) | Native SwiftUI (`TabView`, iOS Liquid Glass) |
| **Windows** | Windows 10/11 | `x64` | System Proxy, WinTun TUN via Windows Service (`TsubasaXHelper`) | Rust [`longbridge/gpui-kit`](https://github.com/longbridge/gpui-kit) (Windows 11 Fluent 2, native install/uninstall wizards, auto-update & Winget manifests) |
| **Android** | Android 8.0+ (API 26+) | `arm64-v8a` (`armeabi-v7a`, `x86_64` in AAR) | Isolated `:vpn` `VpnService` (`specialUse`), per-app proxy (mutually exclusive allow/disallow lists), Quick Settings Tile | Kotlin Jetpack Compose + Material 3 (4-tab `NavigationBar` / `NavigationRail`, Dynamic Color + brand theme; in progress, tracked in `#14`) |
| **Linux** | Modern `systemd` distros | `x64`, `arm64` | System Proxy, TUN via `systemd` helper | Rust `gpui-kit` / headless `tsubasax-core` |

## Client Lifecycle & Resource Governance

### Install, Upgrade & Uninstall

- **macOS**: Open-source releases ship an unsigned / ad-hoc Apple Silicon DMG (remove quarantine on first launch via `xattr -dr com.apple.quarantine /Applications/TsubasaX.app`; CI workflows also support Developer ID signing, notarization, and Sparkle 2 appcast feeds). System Proxy runs via unprivileged user-mode `tsubasax-helper`; privileged TUN installs a standard `/Library/LaunchDaemons` service with `root:wheel`-locked binaries under `/Library/PrivilegedHelperTools` via one-time administrator authorization, enforcing kernel `audit_token_t` peer verification (`SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity` + `SecCodeCopyPath`, TeamIdentifier requirements for signed builds or `/Applications/` bundle-directory pinning via `--macos-allowed-bundle-dir` for unsigned builds) and clean in-app removal (`SMAppService.mainApp` is retained solely for login items).
- **iOS**: 3-step onboarding with VPN permission recovery; `64 MiB` Argon2id PSK pre-derivation and `.srs` rule-set downloads run strictly in the main app process so the `PacketTunnelExtension` stays within memory guardrails.
- **Windows**: Native `gpui-kit` Install & Uninstall Wizards with system Light/Dark adaptation, strict path & reparse-point preflight checks, same-volume transactional stage-and-swap replacement with automatic rollback, optional `TsubasaXHelper` service registration, locked-file retry, exportable cleanup reports, and Keep-Config vs Clean-Uninstall modes; distributed alongside Portable ZIP and Inno Setup packaging.
- **Android**: Signed APK distribution with per-app proxy selection (`QUERY_ALL_PACKAGES`), battery-unrestricted guidance, and Quick Settings Tile authorization flow.

### Resource Budgets & Crash Recovery

- **Local disk budgets**: Rolling logs capped at `50 MiB` (`5 x 10 MiB`, 7-day retention), `.srs` rule-set cache capped at `32 MiB` with `.prev` rollback, redacted diagnostic bundles capped at `20 MiB`.
- **Network self-healing**: On crash, explicit exit, or one-click network repair, `tsubasax-helper` reads its atomically persisted `network-snapshot.json` and rolls back system proxy settings, DNS servers, routes, and virtual interfaces.

## Build Toolchains

| Target | Required Toolchain |
| :--- | :--- |
| **Proxy Core (`tsubasax-core`) & Server** | Go 1.27+, `gomobile` (for iOS `XCFramework` and Android `AAR`) |
| **Desktop Helper & Windows UI** | Rust 1.88+ / 1.100+ (MSVC on Windows) |
| **macOS / iOS UI** | macOS host with Xcode 16+ |
| **Android UI** | JDK 17+, Android SDK & NDK |

## Additional Documentation

- [Server & Control Plane Guide](../server/README.md) ([简体中文](../server/README.zh-CN.md))
- [Deployment Assets Guide](../deploy/README.md)
- [macOS Development Workflow](./platforms/macos-development-workflow.md)
- [iOS Development Workflow](./platforms/ios-development-workflow.md)
- [Android Development Workflow](./platforms/android-development-workflow.md)
- [Git Commit Specification](./git-commit-specification.md)
