# RFC-0001：Oro Proxy 产品愿景、分层架构与核心引擎选型

- **状态**：Draft（待架构评审拍板）
- **日期**：2026-12-20
- **关联仓库**：`allrealai/oro-proxy`

---

## 1. 背景：从 `yamabiko` 吸取的架构教训

早期原型 `allrealai/yamabiko` 验证了 `tsubasa-stealth` 在高丢包弱网下的吞吐与移动端省电表现，但存在以下结构性问题，不适合演进为长期产品：

1. **三套协议栈重复实现**：同一套 `tsubasa` 传输、FEC、BBR、分流与 DNS 逻辑分别用 Swift（Apple）、Rust（Windows）、Kotlin（Android）各写一遍，协议升级与 Bug 修复成本呈 3× 放大。
2. **协议单一**：仅支持 `tsubasa`，无法接入主流代理协议（VLESS/Reality、Hysteria2、Trojan、Shadowsocks、WireGuard 等）。
3. **无完整配置/规则/策略组引擎**：仅支持单节点链接导入与静态中国 IPv4 CIDR 分流，缺乏订阅管理、策略组、Rule-Set、进程分流、FakeIP/Sniffer、Override 与实时观测面板。
4. **特权服务与控制面简陋**：本地 daemon HTTP API 缺乏 ACL/Peer 鉴权，缺少统一的跨平台特权服务治理。

---

## 2. 什么是“代理核心引擎（Proxy Core）”？—— 三层解耦架构

现代跨平台代理客户端（如 FlClash、Clash Verge、Hiddify、Karing）都不会在 UI 里重写网络协议，而是严格划分为**三层**：

```mermaid
flowchart TB
    UI["1. 跨平台 UI 与业务控制层 (UI Layer)<br/>仪表盘 / 订阅管理 / 策略组 / 规则编排 / 连接与日志可观测 / 设置"]
    Helper["2. 平台特权适配层 (Platform & Helper Layer)<br/>Windows Service / macOS LaunchDaemon / Linux systemd (Rust Helper)<br/>iOS NEPacketTunnelProvider (Swift 极薄壳) / Android VpnService (Kotlin 极薄壳)"]
    Core["3. 统一代理核心引擎 (Proxy Core / Data Plane)<br/>协议入站 (Mixed/TUN) → DNS/FakeIP/Sniffer → 规则与策略组引擎 → 多协议出站 (tsubasa + 主流协议)"]

    UI <-->|"本地安全 IPC / Control API"| Helper
    Helper <-->|"托管生命周期 / TUN FD 注入 / 防火墙与路由管理"| Core
    UI <-->|"实时流: 流量 / 连接 / 日志 / 延迟测速"| Core
```

### 各层职责边界

1. **统一代理核心引擎（Proxy Core / Data Plane）**：**全平台只维护一份代码**，负责所有网络数据包的处理：
   - **入站（Inbound）**：本地 Mixed（HTTP/SOCKS5）代理端口、虚拟网卡（TUN）数据包接收。
   - **DNS 与嗅探（DNS + Sniffer）**：FakeIP、DoH/DoT、国内/国外分流 DNS、TLS SNI / HTTP Host 域名嗅探。
   - **路由与策略组（Router & Selector）**：规则引擎（域名、IP、GeoIP、GeoSite、Rule-Set、进程名）、策略组（手动选择 `select`、自动测速 `url-test`、故障转移 `fallback`、负载均衡 `load-balance`）。
   - **出站（Outbound）**：将流量加密封装并转发至远端节点——**既包含 VLESS/Reality、Hysteria2、Trojan、SS、WireGuard 等主流协议，也把 `tsubasa` 作为一等公民 Outbound 插件直接内置其中**。
   - **观测接口（Control & Telemetry API）**：向 UI 暴露 REST/WebSocket/IPC 接口（实时流量、活跃连接、DNS 查询、日志流、节点延迟测试、热切换策略组）。

2. **平台特权适配层（Platform & Helper Layer）**：
   - **桌面端（macOS / Windows / Linux）**：参考 FlClash `services/helper`，用 **Rust** 编写极轻量的系统特权服务（Windows Service / macOS LaunchDaemon / Linux systemd），通过带 Peer/ACL 校验的本地通道接收指令，专门处理需要管理员权限的操作（创建 TUN、修改系统路由/DNS、防火墙放行、异常退出自动恢复网络），UI 主程序本身无需以 root/Administrator 运行。
   - **移动端（iOS / Android）**：各保留一个**极薄的原生壳**（iOS Swift `NEPacketTunnelProvider` / Android Kotlin `VpnService`），只负责向操作系统申请 TUN 文件描述符（FD）并直接交由统一 Core 接管，**不再编写任何协议或路由逻辑**。

3. **跨平台 UI 与业务控制层（UI Layer）**：
   - 一套代码覆盖 macOS / iOS / Windows / Android（+ Linux），只关心用户体验、订阅解析/转换、配置持久化、覆写编辑与可视化监控。

---

## 3. 核心引擎选型对比（针对全平台 + `tsubasa` + iOS）

由于上游 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) 本身就是 **纯 Go** 实现，且 Go 是当前代理核心生态的事实标准，采用 Go 作为核心引擎底座可以直接以 **Go 原生依赖/适配层** 零重写地接入 `tsubasa`，同时获得全平台编译能力（桌面原生二进制 + 移动端 `gomobile` 导出 `XCFramework` / `AAR`）。

### 方案对比：`sing-box` vs `mihomo (Clash Meta)`

| 维度 | 方案 A：**基于 `sing-box` 定制 `oro-core`（推荐）** | 方案 B：基于 `mihomo` 定制 `oro-core` |
| :--- | :--- | :--- |
| **iOS 支持（高频刚需）** | ✅ **原生一等支持**。官方维护 `libbox`（`gomobile` + `NEPacketTunnelProvider` + 50 MiB 内存限制优化 + 二进制 `.srs` 规则集），SFI / Hiddify / Karing 均已验证 | ❌ **官方无原生 iOS NE 支持**（这也是 FlClash 没有 iOS 版的根本原因）；强行移植易触发 iOS 50 MiB Jetsam OOM 崩溃 |
| **接入 `tsubasa` 协议** | ✅ **极干净**。`sing-box` 的 Outbound 注册架构高度模块化，且与 `tsubasa` 同为 Go，可直接封装 `type: "tsubasa"` Outbound（支持 Streams BBR + UDP 多路径 FEC + 端口跳跃 + TLS 回落） | ⚠️ 可接入，但需维护更复杂的 fork 补丁，且 iOS 内存开销偏高 |
| **主流协议与路由能力** | ✅ 完整支持 VLESS/Reality、Hysteria2、TUIC、Trojan、SS、WireGuard、AnyTLS、FakeIP、Sniffer、Process-Name、Rule-Set | ✅ 同样完备 |
| **Clash YAML 订阅兼容** | ⚠️ 原生配置为 JSON，需在客户端/核心内置一层 **Clash YAML → Oro/sing-box 订阅转换器**（成熟常规方案） | ✅ 原生直接解析 Clash YAML 订阅 |
| **Control API / 可观测性** | ✅ 内置兼容 Clash API（连接、流量、日志、延迟测试、策略组切换）+ 可扩展自定义 RPC（如暴露 `tsubasa` FEC/多路径质量评分卡） | ✅ 原生 Clash API |

**架构师推荐**：**方案 A（基于 `sing-box` 底座构建 `oro-core` + 内置 `tsubasa` Outbound + Clash 订阅兼容解析层）**。这是唯一能用**同一套核心代码**稳定覆盖 **macOS + iOS + Windows x64 + Android** 四大高频平台并零重写集成 `tsubasa` 的工程最优解。

---

## 4. 跨平台 UI 框架选型对比

| 维度 | 方案 1：**Flutter（推荐）** | 方案 2：Tauri 2 (React/TS + Rust) |
| :--- | :--- | :--- |
| **五端覆盖能力** | ✅ macOS / iOS / Windows / Android / Linux 一套代码全覆盖 | ✅ 五端支持，但移动端依赖系统 WebView |
| **交互与视觉质感** | ✅ 120fps 自绘，FlClash / Hiddify / Karing 已验证桌面 + 移动端可做到接近原生 Apple/Material 质感 | ⚠️ 桌面端极佳，iOS/Android 移动端列表滚动、Sheet 手势与系统融洽度弱于 Flutter |
| **与 Core / Helper 集成** | ✅ 桌面走 IPC/HTTP + Rust Helper，移动端通过 MethodChannel/FFI 调原生壳 + `libbox` | ✅ 桌面可直接复用 Rust 侧逻辑；移动端同样需写 Swift/Kotlin 插件桥接 VPN Extension |
| **团队协作与生态** | 若团队偏向代理客户端标杆体验（对标 FlClash），Flutter 是当前最成熟方案 | 若团队主力是 React/TypeScript（与 `allrealai/oro` 栈一致），桌面研发速度最快 |

---

## 5. 合规与风险提示（必须提前记录）

> **重要合规提醒**：上游 [`AFK-in-RL/tsubasa`](https://github.com/AFK-in-RL/tsubasa) 仓库采用 **`PolyForm-Noncommercial-1.0.0`** 许可证（源码可见但**非开源许可证**），明确规定**任何商业用途、公司内部使用或基于其构建的付费服务均需向原作者另行获取商业授权**。
>
> **建议应对策略**：
> 1. 研发与内部验证阶段，先通过插件化 Outbound 接口规范接入 `tsubasa`，保持核心与 `tsubasa` 模块的清晰解耦边界；
> 2. 面向外部商业化发布（尤其是接入 Oro 商业体系）前，要么向 `tsubasa` 原作者采购商业授权，要么在同一 Outbound 插件边界下替换为自研/开源合规的高抗丢包传输协议。

---

## 6. 待拍板决策（对应 GitHub Issue #1）

1. 核心引擎是否确认采用 **`sing-box` 底座 + `tsubasa` 原生 Go Outbound + Clash 订阅兼容转换层**？
2. 跨平台 UI 框架选择 **Flutter** 还是 **Tauri 2 (React/TS)**？
3. `tsubasa` 商业授权策略（现阶段自用/验证，后续商业化前购买授权或替换）。
