# Oro Proxy (`oro-proxy`)

全平台、产品级的下一代通用代理客户端与网络加速底座，面向 **macOS / iOS / Windows x64 / Android**（兼顾 Linux）。

## 项目愿景

`oro-proxy` 旨在取代早期原型 [`allrealai/yamabiko`](https://github.com/allrealai/yamabiko)，解决多端重复实现协议栈、单协议孤岛、缺乏订阅/规则引擎与可观测性等架构短板，同时满足两大核心目标：

1. **全功能通用代理客户端**：对标 [FlClash](https://github.com/concord-net/FlClash) 等成熟产品的体验与工程完备度，提供订阅管理、多协议出站、策略组、规则引擎、TUN/系统代理双模、实时连接/DNS/日志可观测性与多端配置同步。
2. **一等公民兼容 `tsubasa` 抗丢包协议**：原生集成 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) 弱网加速协议（BBR Streams + GF(256) FEC + 多路径端口跳跃 + TCP/TLS 回落），既满足日常跨境代理，也为后续 Oro Agent ↔ VPS 的高丢包/长距离低延迟加速预留能力底座。

## 目标平台

| 平台 | 优先级 | 关键系统能力 |
| :--- | :--- | :--- |
| **macOS** (Apple Silicon / Intel) | P0（高频主力） | MenuBar 托盘、System Proxy、特权 Helper + `utun` TUN 模式、规则/进程分流 |
| **iOS** (17+) | P0（高频主力） | `NEPacketTunnelProvider`（严格遵守 50 MiB 内存红线）、Wi-Fi ↔ 5G 无缝切换、按需连接 |
| **Windows x64** (10/11) | P0（高频主力） | 系统托盘、System Proxy、Windows Service 特权 Helper + WinTun TUN 模式、端口冲突自愈 |
| **Android** (8.0+) | P1（按需支持） | `VpnService`、分应用代理（Per-App Proxy）、Quick Settings Tile |
| **Linux** (x64 / arm64) | P2（自然延伸） | `systemd` 特权 Helper + TUN + 托盘 |

## 文档索引

- [RFC-0001：产品愿景、分层架构与核心引擎选型](docs/architecture/0001-vision-and-architecture-rfc.md)
- [对标 FlClash 的需求矩阵与里程碑规划](docs/requirements/flclash-benchmark-and-scope.md)

## 项目管理约定

本项目的所有需求规划、架构 RFC、任务拆解与缺陷追踪均在 **GitHub Issues** 与 **Milestones** 中进行：

- **RFC / 架构决策**：使用 `RFC` 模板（标签 `rfc`），结论沉淀至 `docs/architecture/`。
- **Epic / Feature**：使用 `Feature` 模板，按 `area/*`、`platform/*`、`priority/*` 分类并关联 Milestone。
- **Bug**：使用 `Bug` 模板，附平台版本、复现路径与核心日志。
