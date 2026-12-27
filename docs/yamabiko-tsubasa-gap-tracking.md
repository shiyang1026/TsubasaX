# AFK-in-RL/yamabiko 及 tsubasa (v1.312.25) 与 TsubasaX 全维度对比及进度跟踪报告

## 0. 进度跟踪总表（GitHub Issues 同步）

所有交付项已统一录入 `shiyang1026/TsubasaX` GitHub Issues（里程碑：`M3: FlClash-Grade Product Polish`）。按已确认排期，**P0 与 P1 合并纳入当前一期（#22–#28）**，**P2 纳入后续 Backlog（#29–#30）**。

### 当前一期（P0 + P1）

> 状态说明：`[x]` 表示已完成本地实现、独立 Code Review（P0/P1 清零）与本机支持工具链的全链路验证；工作区修改待用户审核提交并由自建 Linux / macOS CI Runner 完成终验后关闭对应 GitHub Issue。

| 状态 | 优先级 | Issue | 覆盖编号 | 涉及范围 | 主题 | 验证现状 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `[x]` | `p0` | [#22](https://github.com/shiyang1026/TsubasaX/issues/22) | P0-2、P0-3、P0-4 | `core/` | 补齐 Go Core 对 tsubasa v1.312.25 协议能力接线与 AnyTLS Fallback 边界修复（含 HTTP/3 主动降级） | 本机全链路与交叉构建通过；待 Linux Runner `-race` |
| `[x]` | `p0` | [#23](https://github.com/shiyang1026/TsubasaX/issues/23) | P0-5 | `server/` | 补齐 `tsubasax-node` 对 tsubasa v1.312.25 的抗封锁编排与控制面字段对齐 | 本机全链路与交叉构建通过；待 Linux Runner `-race` |
| `[x]` | `p0` | [#24](https://github.com/shiyang1026/TsubasaX/issues/24) | P0-1、P0-6 | `core/`、`desktop/`、`apple/` | 三端 UI 渲染 Tsubasa 深度协议遥测并拉齐跨平台基础能力 | Go 与 Windows 全链路通过；Apple 静态审查通过，待 macOS Runner 编译测试 |
| `[x]` | `p1` | [#25](https://github.com/shiyang1026/TsubasaX/issues/25) | P1-1、P1-3 | `core/`、`desktop/`、`apple/` | 开放 Go Core SSOT 与三端高级协议调优面板及 DNS 规则试算诊断 | Go 与 Windows 全链路通过；Apple 静态审查通过，待 macOS Runner 编译测试 |
| `[x]` | `p1` | [#26](https://github.com/shiyang1026/TsubasaX/issues/26) | P1-2、P1-5 | `core/`、`desktop/`、`apple/` | 对齐 macOS/iOS 离线测速、自定义远程规则集与桌面端自定义策略组编辑 | Go 与 Windows 全链路通过；Apple 静态审查通过，待 macOS Runner 编译测试 |
| `[x]` | `p1` | [#27](https://github.com/shiyang1026/TsubasaX/issues/27) | P1-4、P1-7 | `core/`、`server/`、`desktop/`、`apple/` | 实现跨端配置导入导出、二维码生成分享与订阅流量到期展示 | Go、Server、Windows 全链路通过；Apple 静态审查通过，待 macOS Runner 编译测试 |
| `[x]` | `p1` | [#28](https://github.com/shiyang1026/TsubasaX/issues/28) | P1-6 | `desktop/`、`.github/` | 补齐 Windows 自动更新机制与桌面包管理器（Winget / Homebrew Cask）分发 | Windows、actionlint、shellcheck、winget validate 通过；Homebrew Cask `ruby -c` 待 macOS Runner |

### 后续 Backlog（P2）

| 状态 | 优先级 | Issue | 覆盖编号 | 涉及范围 | 主题 | 验证现状 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `[x]` | `p2` | [#29](https://github.com/shiyang1026/TsubasaX/issues/29) | P2-1、P2-2、P2-3 | `core/`、`pkg/logging/`、`desktop/`、`apple/`、`android/` | 扩展生态与高阶体验：受控局域网设备密钥（`txlan_` 与私网源 IP 保护）、中/英/日三语国际化、iOS AppIntents 与 Widget 共享快照 | 核心与多端本地验证及静态审计通过；待平台 CI Runner 终验 |
| `[x]` | `p2` | [#30](https://github.com/shiyang1026/TsubasaX/issues/30) | P2-4、P2-5、P2-6 | `core/`、`desktop/`、`apple/`、`android/` | 扩展连接与链路可观测性：四端按进程聚合与桌面悬停冻结、Windows FakeTCP WinDivert 驱动引导、2 分钟链路评分卡与受鉴权 `/metrics` 端点 | 核心、真实 `tsubasax-core` 联调及多端本地验证通过；待平台 CI Runner 终验 |

---

## 1. 调研基线与架构定位

本报告基于以下三套代码库的实际源码核查结果编写：

| 仓库 | 核查版本 / 基线 | 核心技术栈与架构形态 |
| :--- | :--- | :--- |
| **AFK-in-RL/tsubasa** | `v1.312.25`（Go 1.27.5，本地 Go 模块缓存一手源码） | 底层抗丢包与抗封锁隧道协议及参考实现（`relay`、`link`、`subscribe`、`metrics`、`tsubasa-tun`、`tsubasa-middle`）。Wire Protocol v2，已移除单 TCP 通道（`streamconn`）。 |
| **AFK-in-RL/yamabiko** | `HEAD`（依赖 `tsubasa v1.312.25`，Go 1.27.5） | 原作者官方客户端。Go 单体核心直接封装 `tsubasa` 隧道、自研 DNS 探测分流、Lanes 多出口与 TUN/SOCKS5；桌面端为 Flutter 薄面板（`gui/`）；iOS 端为极简 SwiftUI + `gomobile` 预览版（`mobile/vpn/`）。 |
| **TsubasaX** | 本地工作区最新状态（含 `tsubasa v1.312.25` 升级、AnyTLS Fallback 与 Go Core SSOT 改动） | 严格三层隔离架构：裁剪版 `sing-box v1.14.10` + 可插拔 `outbound/tsubasa` + `sing-anytls v0.0.11`（`core/`）；Rust 特权服务（`desktop/`）与原生 VPN 壳（`apple/`）；三端原生 UI（Windows `gpui-kit`、macOS SwiftUI、iOS SwiftUI）；独立节点编排与集群控制面（`server/`）。 |

### 核心结论摘要

1. **架构定位与互补性**：`yamabiko` 围绕 `tsubasa` 原生特性打造，在协议参数透出、多路径与中继拓扑可视化、无 FakeIP 的 ECS 智能 DNS 分流、Lanes 多出口热切、HTTP/3 主动降级及家庭局域网受控代理上贴合协议能力最紧密；`TsubasaX` 在多平台原生体验（尤其 macOS 与 iOS 50 MiB Jetsam 治理）、AnyTLS 无驱动回退方案、sing-box 规则集与策略组体系、统一 Go Core SSOT 以及服务端控制面编排上具备明显工程优势。
2. **核心短板集中在四处断层**：
   - **底层协议与上层契约断层**：`core/outbound/tsubasa` 已接线约 40 项参数，但 `core/profile/ssot.go` 仅向上暴露 14 项，三端 UI 与 URI 仅覆盖 10 项；同时上游 `v1.312.25` 新增的 `also=` 多入口、`Rests` 浏览器式空闲休眠、`Autotune`、`MaxRate` 等尚未接线。
   - **遥测采集与 UI 呈现断层**：`core/outbound/tsubasa/telemetry.go` 已完整输出多路径 `paths[]`、中继跳 `hops[]`、带宽估算、丢包窗口、FEC/HARQ 统计，但三端 UI 仅展示了通道标签、总 RTT 与总丢包率。
   - **服务端控制面与节点编排断层**：`tsubasax-control` 的节点模型已支持 `look`/`via`/`faketcp`，但 `tsubasax-node` 生成 `server.toml` 时尚未输出 `transport`、`look-site`、`carry-listen` 等对应配置。
   - **跨平台功能碎片化**：Windows、macOS、iOS 三端在离线测速、服务探测、自定义策略组编辑、订阅编辑与定时更新、局域网共享、URL Scheme、自动更新及节点 URI 分享上存在明显的功能不齐。

---

## 2. 八大维度源码级对标分析

### 2.1 客户端功能与产品形态

| 对比维度 | yamabiko（上游客户端） | TsubasaX（Windows / macOS / iOS） | 差异与现状 |
| :--- | :--- | :--- | :--- |
| **入站模式** | TUN 网卡模式（含完整路由/分流/Lanes）与无特权 SOCKS5/HTTP 代理模式（含 UDP ASSOCIATE，但不走分流规则）；不支持同开。 | Windows/macOS 支持系统代理与 TUN 模式，且 TUN 下自动并存 `mixed-in`（[ssot.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/profile/ssot.go)）；iOS 为纯 TUN。 | TsubasaX 在桌面端同时兼顾系统代理与终端 CLI 代理，体验更顺滑。 |
| **节点与出口切换** | 支持 Make-Before-Break 无感热切（`internal/yamabiko/liveclient.go`）：先并行拉起新会话，握手成功再切新连接，旧连接自然排空最长 10 分钟；首启未选节点时每隔 1s 并发竞速选首个响应节点。 | 依赖 sing-box `selector` 实时切换出站，结合 `urltest`/`fallback`/`loadbalance` 策略组（[probe.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/internal/group/probe.go)）。 | TsubasaX 具备自动测速选优与负载均衡，但手动切节点前不做预握手验证，目标不可达时直接暴露失败。 |
| **多出口分流（Lanes）** | 内置 `[lanes]` 命名出口车道，不同域名/CIDR 规则绑定不同节点且各自维护独立会话；节点宕机时该车道封闭拒绝连接，防止回落到默认节点造成 IP 错位。 | 通过内置 `AI 专线`/`国内直连` 及自定义 `selector` 策略组实现多出口分流；支持将任意规则指向指定策略组。 | TsubasaX 策略组能力更通用，但 Windows 与 macOS 的 UI 尚未开放自定义策略组创建/编辑入口（仅 iOS 开放，见 [NodeManagementSheets.swift](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/apple/Apps/iOS/Views/NodeManagementSheets.swift)）。 |
| **局域网与家庭设备接入** | 1) Linux 支持 `[gateway]` 透明网关模式供电视/主机接入；2) 代理模式支持按设备签发 256-bit 独立密钥（`[socks-keys]`）、一键吊销、扫码分发（`Devices` 页）与 `no-key` 免密白名单，并默认锁定私网防开放代理。 | macOS 支持 `allow_lan` 开关（无鉴权密钥）；Windows 硬编码 `allow_lan: false`（[core_ssot.rs](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/desktop/crates/tsubasax-windows-ui/src/core_ssot.rs)）；三端均无设备密钥管理与透明网关模式。 | TsubasaX 缺少面向家庭多设备的安全局域网共享机制。 |
| **服务解锁与快捷运维** | 无内置流媒体/AI 解锁探测。 | Windows 独有 12 项常用服务连通性与 AI/流媒体解锁探测（[service_probe.rs](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/desktop/crates/tsubasax-windows-ui/src/service_probe.rs)）；三端均提供网络修复与会话摘要。 | Windows 服务探测是差异化优势，但尚未同步到 macOS/iOS。 |

### 2.2 协议能力暴露（对比 `tsubasa v1.312.25`）

| 上游协议能力（`tsubasa v1.312.25`） | yamabiko 暴露情况 | TsubasaX `core/outbound/tsubasa` | TsubasaX `core/profile` SSOT & 三端 UI | TsubasaX `server/` |
| :--- | :--- | :--- | :--- | :--- |
| **基础连接 / PSK / 中继链 `via`** | 全暴露（支持全局与单节点独立密码及 `via=`） | 已接线（[options.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/outbound/tsubasa/options.go)），iOS 低内存强制预派生 32B `psk`/`via_psk` | URI/SSOT/三端 UI 均已暴露 | `tsubasax-control` 已建 `via` 模型；`tsubasax-node` 未暴露 `carry-listen`/`carry-password`（[tsubasa.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/server/internal/node/config/tsubasa.go)） |
| **混淆 `obfs` / `obfs_prefix` (`tls`/`none`)** | 全暴露（含表单与 URI） | 已接线 | iOS UI 暴露 `obfs_prefix` 选择器；Windows/macOS 仅暴露开关，无前缀选择器 | 已暴露 `obfs` 与 `obfs-prefix` |
| **浏览器外观伪装 `look` (`quic`/`tls`) + `sni`** | 全暴露（含表单联动校验与 URI） | 已接线 | SSOT 已暴露；iOS 为下拉 Picker，Windows/macOS 为手动文本输入 | `tsubasax-control` 已建模型；`tsubasax-node` 未暴露 `look` / `look-site` |
| **多入口地址聚合 `also=`** | 全暴露（`subscribe.Node.Also` + `relay.Config.Also`，支持 IPv4+IPv6 或中转入口并发） | **未接线** | **未暴露** | **未暴露** |
| **服务端下发内网段 `ip=`** | 全暴露（`tsubasa-tun -link` 自动生成，客户端自动选址） | 内层固定默认 `10.9.0.2`（可由 `tun_addr` 配但未接 URI `ip=`） | **未暴露** | `node/link/link.go` 未输出 `ip=` |
| **浏览器式空闲休眠 `Rests`** | `streams.tcp=true` 时默认启用（`look=quic` 空闲 ~30s 结束底层流，请求时零感知恢复） | **未接线**（依赖外层 `idle_timeout` 全量销毁会话） | **未暴露** | 服务端协议层原生支持 |
| **混淆前缀自动寻优 `Autotune`** | 全暴露（`autotune = "30m"`） | **未接线** | **未暴露** | 未暴露 |
| **会话端口轮换 `Hop`** | 全暴露（`hop = "15m"`，外观模式下默认开启） | 已接线（低内存模式限下限 `5m`） | SSOT/UI **未暴露** | 无需服务端配置 |
| **TCP Streams / UDP over Stream** | `streams.tcp`、`streams.udp`、`streams.http3` 全暴露 | `streams_tcp`（默认开）、`udp_over_stream`（桌面默认关，iOS 默认开）已接线 | SSOT/UI **未暴露** | 服务端默认开启 `streams = true` |
| **流控窗口与发送缓冲 / 码率上限** | `conn-window`、`max-rate` 全暴露，且按内存限额自动缩容 | `stream_window`、`conn_window`、`stream_send_buffer` 已接线；**`max_rate` 未接线** | SSOT/UI **未暴露** | 服务端已暴露 `max-rate` 与 `conn-window` |
| **丢包窗口校准 / PMTU / MTU / Reorder** | `window`、`policy`、`calibrate`、`pmtu`、`mtu`、`tun-mtu`、`reorder`、`reorder-hold`、`reorder-depth` 全暴露 | 除桌面端 `reorder_depth` 外均已接线 | SSOT/UI **未暴露** | 服务端已暴露 `tun-mtu` |
| **残留/无效字段清理状况** | 保留 `cc.compete`/`tcp-sni`/`tcp-insecure` 兼容吞并并忽略 | `Options.CCCompete`、`Options.Failover` 已声明未接线；`FallbackTimeout` 在编译展开时被丢弃（[profile.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/profile/profile.go)） | 无 | 无 |

### 2.3 传输与抗封锁特性

1. **UDP 阻断/限速场景的应对路径差异**：
   - `tsubasa v1.312.25` 移除旧单 TCP 通道后，上游官方路径是 **FakeTCP**（Linux root / Windows WinDivert）与 **`faketcp-auto`**（同一会话内自动比选 UDP 与 FakeTCP，支持无中断热切换）。
   - `TsubasaX` 选择保留对 `faketcp`/`faketcp-auto` 的底层接线，同时通过编译期展开 `transport=auto/tcp` 构造基于 `sing-anytls` 的 **AnyTLS Fallback**（[profile.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/profile/profile.go) + [fallback.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/internal/group/fallback.go) + [server.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/server/internal/node/fallback/server.go)）。在无 WinDivert 环境的 Windows（避免游戏反作弊拦截驱动）、macOS 与 iOS 上，AnyTLS Fallback 具备明显的实际可用性优势。
2. **AnyTLS Fallback 当前工程缺口**：
   - 首次连接 `<tag>::tsubasa` 失败时，`Fallback` 仅清除健康记录并异步触发重测，**不会在同一次 `DialContext` 中自动重试 `<tag>::anytls`**，导致首包请求直接报错。
   - `fallback_timeout` 在 `stripTsubasaFallbackFields` 中被直接丢弃，无法独立配置超时阈值。
   - `BuildDelayProbeProfile`（[ssot.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/profile/ssot.go)）将 `auto` 节点降级为纯 UDP 探测，UDP 彻底被阻断的环境下离线测速会误判节点不可用。
   - `sing-anytls` 依赖明文密码做 SHA-256 鉴权，无法复用 Argon2id `psk`，导致 iOS 低内存模式必须同时持有 `psk` 与 Keychain 明文密码。
   - 无法与 `via` 中继链组合使用。
3. **浏览器 HTTP/3 (QUIC) 主动降级（`noHTTP3`）**：
   - `yamabiko`（`internal/yamabiko/http3.go`）在 TUN + TCP Streams 模式下默认拦截发往 `UDP/443` 的 QUIC Initial 包并伪造 RFC 9000 Version Negotiation 报文，使浏览器零等待退回 TCP，从而命中 Tsubasa Wire v2 Streams（上游实测网页加载耗时降低约 20%，吞吐显著高于 QUIC-over-UDP-packet）。
   - `TsubasaX` 尚未提供该机制，浏览器访问支持 HTTP/3 的站点时会走 UDP 数据包路径，在丢包链路下易触发内外双层拥塞控制退化。
4. **后量子加密（PQC）与抗探测伪装**：
   - 双方在依赖 `tsubasa v1.312.25` 后均自动具备 X25519 + ML-KEM-768 混合密钥交换与 AES-256-GCM（含 AVX-512/VAES/GFNI 加速）。
   - 在 `look=quic` 场景下，`TsubasaX` 缺少 `Rests` 浏览器式空闲休眠与服务端 `look-site` 编排配置，抗长期流特征分析与主动探测回落的闭环完整度低于 `yamabiko` + `tsubasa-tun`。

### 2.4 路由、分流与 DNS

| 对比维度 | yamabiko | TsubasaX | 差距分析 |
| :--- | :--- | :--- | :--- |
| **路由引擎与模式** | 自研基于 OS 路由表（内置全球 RIR 国家段）+ DNS 拦截 + 应用级路由的单一分流模式，无“全局/直连”快捷切换。 | sing-box 完整路由引擎，支持运行期切换 `Rule` / `Global` / `Direct` 三模式及策略组编排。 | TsubasaX 模式切换与规则表达能力更强。 |
| **规则匹配类型** | `domain`、`suffix`、`keyword`、`list`（支持本地与远程 HTTPS 文本/YAML/Clash/dnsmasq 规则集自动定时刷新）、`cidr`、`apps` 进程名（Windows/Linux）。不支持正则、端口、协议规则。 | `DOMAIN`、`DOMAIN-SUFFIX`、`DOMAIN-KEYWORD`、`DOMAIN-REGEX`、`IP-CIDR`、`PROCESS-NAME`（Windows/macOS）；内置 3 个二进制 `.srs` 规则集（`geosite-cn`/`geoip-cn`/`geosite-ai`）。 | **TsubasaX 欠缺自定义远程规则集添加能力**（无法由用户订阅第三方 `.srs` 或文本规则列表 URL）。 |
| **DNS 分流与解析机制** | 无 FakeIP；对规则未覆盖域名通过隧道发 **ECS (EDNS Client Subnet) 探测**自动识别国内外归属，按站点根域名泛化并加密持久化（DPAPI/root 文件），支持 DoH 长连接保活（3 分钟）与 `serve-stale`。 | 默认 FakeIP（`198.18.0.0/15`，可关）+ `geosite-cn` 分流，支持 DoH/DoT/DoQ/UDP/Local；iOS 完整暴露 5 项 DNS 参数，桌面端部分未暴露。 | TsubasaX 依赖静态 `geosite-cn` 覆盖率，且 Windows/macOS UI 漏暴露了直连 DNS 协议、Bootstrap IP，macOS 甚至未暴露远程 DNS 地址输入框（[MacSettingsView.swift](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/apple/Apps/macOS/Views/MacSettingsView.swift)）。 |
| **规则调试与试算** | 提供 `GET /names/try?name=...` 与 GUI `Names` 页，支持任意域名规则试算、查看每条域名解析归因与一键覆写规则。 | 仅在活跃连接详情中查看命中规则；无独立的 DNS 决策日志与域名规则试算功能。 | TsubasaX 在分流排障效率上明显弱于 `yamabiko`。 |
| **按应用独立 DNS** | `[apps]` 区分 `direct` / `smart`（强制独立海外 DNS）/ `proxy`。 | 仅支持 `PROCESS-NAME` 绑定目标出站，无进程级 DNS 分流。 | 在需要为特定浏览器/客户端隔离海外解析结果的场景下有所欠缺。 |
| **IPv6 处理** | 支持 `block`（默认，向应用回送拒绝促回落 IPv4）/ `direct` / `tunnel`。 | 支持开关 IPv6；iOS 关闭时接管默认路由并首位 `ip_version: 6 -> reject` 防泄漏（[ssot.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/profile/ssot.go)）；但 `outbound/tsubasa` 内层 `packetOriginator` 仅支持 IPv4 DNS 与 A 记录（[originator.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/outbound/tsubasa/originator.go)）。 | 桌面端关闭 IPv6 时未做类似 iOS 的主动拒绝防泄漏；内层包模式 IPv6 解析受限。 |

### 2.5 多路径 / FEC / HARQ / 拥塞控制

| 能力维度 | `tsubasa v1.312.25` + `yamabiko` | TsubasaX 现状 | 差距说明 |
| :--- | :--- | :--- | :--- |
| **多路径（Paths）与多端口探索** | 客户端支持 `paths`（源端口多路）+ `also=`（多目标 IP/端口）并发；`tsubasa-tun` 支持原生端口范围 `:FIRST-LAST`（最多 64 端口），客户端自动探测优选上下行低丢包路径，Wire v2 Streams 跨路径条带化聚合。 | `core/outbound/tsubasa` 已接线 `paths`（桌面默认 `4`，iOS 默认 `1`/上限 `4`）；`tsubasax-node` 已支持原生端口范围 `udp_port..udp_port_end`。但 **UI 与 SSOT 未开放 `paths` 调整，且未接线 `also=`**。 | 单条多地址冗余（例如 IPv4+IPv6 或多中转入口同时聚合）在 TsubasaX 中不可用；用户无法根据网络环境调优路径数。 |
| **FEC 与 HARQ** | `fec.enabled`/`gen`/`min`/`target`/`harq` 全量配置开放；v1.312.25 为流模式小包和 `streams.udp` 增加独立尾包修复（`tail-repair`）。 | `core/outbound/tsubasa` 已接线全部 FEC/HARQ 参数（桌面默认开 FEC+HARQ，iOS 低内存模式强制禁 HARQ 且在双流模式下默认关旧 FEC）。**SSOT/UI 未暴露任何 FEC/HARQ 开关与参数**，也未暴露 `NoTailRepair`。 | 面对高丢包（10%–30%）或高实时 UDP（语音/游戏）场景，用户无法手动调节 `fec_min_redundancy`、`fec_residual_target` 或切换 `udp_over_stream`。 |
| **拥塞控制与限速（CC / BBR / Pacing）** | Wire v2 Streams 内置统一路径估测与速率控制（替代旧 Copa），支持客户端 `max-rate` 与服务端 `-max-rate` 避免打满物理带宽；数据包模式提供实验性 `-cc`。 | TCP Streams 默认开启并继承上游 v1.312.25 速率控制；iOS 额外自研了内存闭环 `uploadPacer`（[pacer.go](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/core/outbound/tsubasa/pacer.go)）防 Jetsam OOM；**未接线客户端 `MaxRate`，UI 未暴露 `cc` 开关**。 | 在上行带宽较小的家庭宽带下，缺少客户端 `max_rate` 限速可能导致上行排队引发全网延迟抖动。 |

### 2.6 配置导入导出与订阅管理

| 能力维度 | yamabiko | TsubasaX（Windows / macOS / iOS） | 差距分析 |
| :--- | :--- | :--- | :--- |
| **单节点 URI / 剪贴板导入** | 支持 `tsubasa://`（含 `also=`、`ip=`、`via=`、`look=`、`sni=`、`obfs=`、`transport=`）及首次引导粘贴自动初始化。 | 三端均支持单/多行 `tsubasa://` 与 Base64 文本导入；macOS/iOS 支持系统 URL Scheme 拉起。**不支持 `also=`、`ip=`；Windows 未注册 URL Scheme**。 | 缺少 URI 字段对齐与 Windows 协议拉起。 |
| **订阅拉取与管理** | 支持增量替换订阅节点同时保留手动节点；记录 `subscription.url`/`updated`；无流量到期解析。 | 三端均支持 ETag 304 与防降级重定向；iOS 支持订阅编辑与 6h/日/周自动更新；Windows 有后台 300s 巡检但**无编辑订阅 UI**；macOS **既无编辑 UI 也无后台定时刷新**。三端与 `tsubasax-control` 均未支持 `Subscription-Userinfo` 流量/到期头。 | 桌面端订阅管理功能滞后于 iOS；缺少主流客户端标配的订阅流量/到期提示。 |
| **节点分享与二维码** | 支持生成局域网设备代理 QR 码（内置 `internal/qr` 零依赖 PNG 生成器）；支持查看原文 TOML。 | 仅 iOS 支持相机扫 QR 码与复制单节点 URI；Windows/macOS 底层已实现 `format_uri` 但 **UI 未暴露分享按钮**；三端均不支持生成 QR 码，桌面端不支持从图片/剪贴板识码。 | 跨设备流转节点配置不够便捷。 |
| **完整配置导入导出（备份迁移）** | 配置文件本身即单个可读 `yamabiko.toml`，GUI 直接支持 `Raw TOML` 全文编辑、复制与备份。 | 三端均**不支持**配置文件导入/导出（仅支持导出不可还原的脱敏诊断包）。 | 用户重装系统或多端同步自定义规则/策略组/订阅时成本高。 |

### 2.7 诊断、监控与可观测性

| 能力维度 | yamabiko | TsubasaX | 差距分析 |
| :--- | :--- | :--- | :--- |
| **协议层内部遥测展示** | 首页看板直接呈现每条多路径的在用/备选/断连状态、逐路 RTT、上下行丢包率、中继链逐跳线图与近 2 分钟评分卡；日志支持周期性 `report` 评分卡输出。 | `core/outbound/tsubasa/telemetry.go` 已完整输出 `paths[]`、`hops[]`、`btlbw_mbps`、`window_lo/hi`、`max_wire`、`fec_*`、`harq_enabled`、`fallback_count`、`open_streams`。**但 Windows/macOS UI 仅显示总通道、总 RTT、总丢包与加密态；iOS 仅多显示 FEC 纠错率。** | 属于典型的“数据已在后端就绪、前端未消费”的高性价比缺口。 |
| **连接监控与即时干预** | `Connections` 页按应用进程聚合、悬停冻结排序防误点、高亮失败连接，且修改某站点规则后自动调用 `/flows/cut` 切断存量连接使新规则立即生效。 | 三端均为平铺连接列表（支持搜索/筛选/排序/单条与全量断开/右键快速建规则），但新建规则后**不自动切断对应域名的存量连接**，且不支持按进程分组聚合视图。 | 规则调整后对长连接（如视频、WebSocket、下载）不会立即生效。 |
| **DNS 观测与规则试算** | 独立 `Names` 页展示近期解析域名、返回 IP、分流结论与命中依据，并支持输入域名即时试算。 | 缺失。 | 排障“某网站为何未走代理/为何走错出口”效率较低。 |
| **节点测速与服务探测** | `GET /nodes` 并发探测全部节点原生 Tsubasa 握手 RTT（含经 `via` 中继探测）。 | 均通过 HTTPS URL-Test 测真连接延迟；Windows 支持无入站离线测速与 12 项 AI/流媒体解锁探测；**macOS 与 iOS 仅支持隧道运行中测速，且无解锁探测**。 | macOS/iOS 在未连接状态下无法预判节点可用性。 |
| **指标导出与诊断包** | 支持本地 Prometheus `/metrics` 端点；无一键脱敏诊断包。 | 三端均提供 <= 20 MiB 自动脱敏诊断包导出（Windows `.zip`，macOS/iOS `.txt`），含滚动日志与脱敏配置；无本地 Prometheus 指标端点。 | TsubasaX 的脱敏诊断包更适合普通用户反馈排障。 |

### 2.8 跨平台体验（Windows / macOS / iOS）

| 平台 | yamabiko 现状 | TsubasaX 现状 | TsubasaX 相对短板 |
| :--- | :--- | :--- | :--- |
| **Windows** | Flutter 桌面面板 + UAC 提权/Windows Service + Wintun + 可选 WinDivert FakeTCP；提供 `winget`/`chocolatey` 包清单；支持中/英/日三语与多色主题。 | 原生 Rust `gpui-kit` + 双模式 `tsubasax-helper`（用户态零提权 / `LocalSystem` SCM 服务）+ 自研事务级安装卸载向导 + 15 组快捷键 + 12–20px 字号缩放 + 离线测速与服务解锁探测。 | 1) 无自动更新机制；2) 未注册 `tsubasa://` URL Scheme；3) 硬编码禁 `allow_lan`；4) 无自定义策略组与订阅编辑 UI；5) 仅简体中文；6) 未接入 Winget 分发；7) 使用 FakeTCP 时缺少 WinDivert 引导/状态检测。 |
| **macOS** | Flutter `Yamabiko.app` 仅在 CI 构建冒烟，未经手工实测，未签名公证，靠 `osascript` 提权，无应用分流。 | 原生 SwiftUI + `SMAppService` LaunchDaemon + Sparkle 2 自动更新 + `MenuBarExtra` 实时网速 + 低电量/休眠智能降频 + 进程分流 + Continuity/AirDrop 排除段。 | 1) 无离线测速与服务解锁探测；2) 无后台定时刷新订阅与订阅编辑 UI；3) 无自定义策略组编辑 UI；4) 设置页缺少远程 DNS 地址输入框与直连 DNS 协议/Bootstrap 配置；5) 无节点分享 URI 按钮；6) 仅简体中文。 |
| **iOS** | 极简预览版（仅手动粘贴/编辑 TOML 文本 + 开关 + 切出口/车道），无订阅/规则/测速 UI，未上架签名。 | 完整原生 SwiftUI App + 50 MiB Jetsam 深度内存治理（`oom-killer` + 预派生 PSK + `uploadPacer` + 内存压力监听 + 休眠回收 + 崩溃熔断）+ 扫码 + 自定义策略组 + 规则集回滚 + On-Demand 按需连接。 | 1) 无 WidgetKit 桌面小组件、iOS 18 ControlWidget 控制中心开关与 AppIntents 快捷指令；2) 无离线测速；3) 无二维码生成分享；4) 无配置导入导出；5) 仅简体中文。 |
| **Linux / FreeBSD** | Linux 为一等公民（支持全部特性含透明网关）；FreeBSD 支持适配器与代理。 | `core/` 与 `server/` 原生支持 Linux，但无 Linux 桌面客户端（符合当前三平台定位）。 | 若未来扩展 Linux 桌面端可复用 Rust `gpui-kit` 与 `tsubasax-helper`。 |

---

## 3. TsubasaX 现有领先优势（应继续保持）

在规划补齐项前，需明确 TsubasaX 已经显著领先于 `yamabiko` 的核心工程能力，后续演进应在此基础上增强而非倒退：

1. **生产级 Apple 生态体验与 iOS 50 MiB 内存治理**：原生 SwiftUI、macOS `SMAppService` + Sparkle 2、iOS 全链路低内存裁剪（预派生 PSK、`uploadPacer`、休眠释放、崩溃熔断）远超 `yamabiko` 的预览级实现。
2. **AnyTLS 无驱动回退体系**：无需 WinDivert 驱动即可在 Windows（兼容反作弊环境）、macOS、iOS 上提供 UDP 受限时的自动回退通道，且与 `tsubasax-node` / `tsubasax-control` 形成服务端闭环。
3. **三层隔离与 Go Core SSOT**：`tsubasa`（`PolyForm-Noncommercial-1.0.0`）被严格隔离在可插拔 `outbound/tsubasa` 边界内；URI 解析、校验、配置编译已统一收口至 Go Core SSOT，避免了多端逻辑分叉。
4. **完整的集群控制面与运维体系**：`tsubasax-control` + `tsubasax-node` + `tsubasax-ctl` 提供了多节点并发同步、两阶段密钥轮换、RBAC、订阅按标签分发、热重载即刻踢出吊销会话等服务端能力，而上游仅有单机 `tsubasa-tun` + 静态 `-peers` 文件。
5. **现代安全与可观测基础设施**：三端自动脱敏诊断包、`pkg/logging` 敏感字段脱敏、Named Pipe Windows ACL 与 Unix Socket 权限收敛、桌面端用户态零提权启动。

---

## 4. 欠缺功能清单与优先级矩阵

按 **实用价值（高/中/低）** 与 **实现成本（低/中/高）** 划分四个梯队：

### P0：高实用价值 + 低/中实现成本（建议近期优先落地）

| 编号 | 欠缺功能 | 实用价值 | 实现成本 | 涉及模块 | 具体收益与依据 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **P0-1** | **前端消费已有 Tsubasa 深度遥测数据**（多路径 `paths[]`、中继跳 `hops[]`、带宽估算 `btlbw_mbps`、FEC/HARQ 恢复率、AnyTLS 回退态与真实回退计数） | 高 | 低 | `desktop/`、`apple/`、`core/outbound/tsubasa/telemetry.go` | 后端数据已采集就绪，仅需在概览拓扑卡片/详情抽屉渲染，并补齐 AnyTLS 真实回退计数与指标，可大幅提升弱网排查与协议价值感知。 |
| **P0-2** | **补齐 `tsubasa v1.312.25` 高价值底层特性接线：`Rests`、`also=`、`MaxRate` 与清理残留无效字段** | 高 | 低–中 | `core/outbound/tsubasa/`、`core/profile/ssot.go`、`server/internal/control/` | `Rests` 让 `look=quic` 具备浏览器式空闲断流特征；`also=` 解锁 IPv4+IPv6/多入口并发聚合并提升抗丢包能力；`MaxRate` 避免小上行宽带打满缓冲膨胀；同步清理未接线的 `CCCompete`/`Failover`。 |
| **P0-3** | **修复 AnyTLS Fallback 关键边界缺陷**（首次拨号失败同次自动重试备链、`fallback_timeout` 实际生效、离线探测 `auto` 节点不降级纯 UDP） | 高 | 低–中 | `core/internal/group/fallback.go`、`core/profile/profile.go`、`core/profile/ssot.go` | 消除 UDP 被阻断网络下首请求必失败及离线测速误判不可用的真实痛点。 |
| **P0-4** | **浏览器 HTTP/3 (QUIC) 主动降级策略（可选开关，默认针对 Tsubasa Streams 启用）** | 高 | 低–中 | `core/profile/profile.go` 或 TUN 入站层、三端设置 UI | 参考 `yamabiko` `noHTTP3` 思路，使浏览器零等待退回 TCP 走 Tsubasa Wire v2 Streams，避免 QUIC-over-UDP-packet 性能退化。需注意与 sing-box TUN 栈的衔接方式（直接阻断 UDP/443 会触发 300ms 延迟，发送 QUIC Version Negotiation 可实现零等待降级）。 |
| **P0-5** | **补齐 `tsubasax-node` 与 `tsubasax-control` 的 v1.312.25 编排断层**（节点端支持 `look`/`look-site`、`transport=auto/faketcp`、`carry-listen`/`carry-password` 与 `-link` 参数对齐） | 高 | 中 | `server/internal/node/`、`server/internal/control/syncer/` | 当前控制面模型已支持 `look`/`via`/`faketcp`，但节点部署脚本与 `server.toml` 生成器未输出这些字段，导致高级抗封锁模式无法通过 `tsubasax-node` 一键落地。 |
| **P0-6** | **三端跨平台基础能力拉齐**（桌面端补齐节点分享 URI 按钮、订阅编辑 UI、macOS 后台定时刷新、macOS 远程 DNS 地址输入、桌面端 `obfs_prefix`/`look` 下拉选择器、Windows URL Scheme 与 `allow_lan` 开关、新建规则后自动断开匹配存量连接） | 高 | 低–中 | `desktop/`、`apple/` | 消除三端明显体验碎片，几乎全部属于已有核心能力的 UI 接线。 |

### P1：高实用价值 + 中实现成本（建议纳入下一里程碑）

| 编号 | 欠缺功能 | 实用价值 | 实现成本 | 涉及模块 | 具体收益与依据 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **P1-1** | **Go Core SSOT 与 UI 开放进阶协议调优面板**（单节点或全局可配 `paths`、`hop`、`fec`/`fec_min_redundancy`/`fec_residual_target`、`harq`、`udp_over_stream`、`max_rate`、`conn_window`、`mtu`） | 高 | 中 | `core/profile/ssot.go`、`desktop/`、`apple/` | 保持默认零配置开箱即用，同时在“高级协议参数”折叠区中为弱网/高丢包/游戏语音用户开放调优入口，避免核心能力被写死。 |
| **P1-2** | **macOS / iOS 补齐离线延迟测速，并按需同步桌面端服务解锁探测** | 高 | 中 | `apple/Sources/TsubasaXDesktopCore/`、`apple/Apps/macOS/`、`apple/Apps/iOS/` | `BuildDelayProbeProfile` 已在 Go Core SSOT 就绪（含 `libtsubasax` 导出），macOS 与 iOS 仅需接入前端调用即可实现未连接状态测速。 |
| **P1-3** | **DNS 决策日志与域名规则试算诊断工具** | 高 | 中 | `core/internal/controlapi/`、`core/engine/`、`desktop/`、`apple/` | 补齐排障最大盲区：用户输入任意域名即可看到“预期命中的规则与出口”，并可查阅近期 DNS 分流决策一键覆写。 |
| **P1-4** | **完整配置导入导出（跨端备份迁移）与二维码生成分享** | 高 | 中 | `core/`（SSOT 导入导出规范）、`desktop/`、`apple/` | 支持将节点、订阅、自定义规则、策略组与设置导出为受控格式（含脱敏/含密选项）跨机迁移，并支持三端生成 `tsubasa://` 二维码方便桌面扫码导入手机。 |
| **P1-5** | **自定义远程规则集支持（用户可添加 `.srs` 或文本规则列表 URL）与桌面端自定义策略组编辑 UI** | 中–高 | 中 | `core/ruleset/`、`core/profile/ssot.go`、`desktop/`、`apple/Apps/macOS/` | 解除仅内置 3 个规则集的限制；将 iOS 已有的 `CustomGroupEditorSheet` 能力对齐到 Windows 与 macOS。 |
| **P1-6** | **Windows 自动更新机制与 Winget / Homebrew Cask 分发** | 高 | 中 | `desktop/`、`.github/workflows/`、`deploy/` | 对齐 macOS 的 Sparkle 2 体验，降低 Windows 用户升级成本。 |
| **P1-7** | **订阅流量与到期元数据支持（`Subscription-Userinfo`）** | 中–高 | 低–中 | `server/internal/control/api/`、`desktop/`、`apple/` | 控制面与第三方订阅常见标配，客户端可直观显示剩余流量与到期时间。 |

### P2：中等实用价值或特定场景需求（按产品路线择机排期）

| 编号 | 欠缺功能 | 实用价值 | 实现成本 | 涉及模块 | 具体收益与依据 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **P2-1** | **iOS 桌面小组件（WidgetKit）、iOS 18 控制中心开关（ControlWidget）与快捷指令（AppIntents）** | 中–高 | 中 | `apple/project.yml`、`apple/Apps/iOS/` | 提升 iOS 日常一键开关、切模式与自动化场景体验（需注意 Extension 内存边界隔离）。 |
| **P2-2** | **受控局域网共享（按设备签发代理密钥、一键吊销与扫码导入）** | 中 | 中 | `core/profile/`、`desktop/`、`apple/Apps/macOS/` | 当桌面端开启 `allow_lan` 时提供鉴权防护，避免局域网无认证开放代理风险。 |
| **P2-3** | **多语言国际化（中 / 英 / 日）** | 中 | 中 | `desktop/crates/tsubasax-windows-ui/src/i18n.rs`、`apple/` | 桌面与移动端补齐 String Catalog / i18n 资源，支撑国际化与开源社区使用。 |
| **P2-4** | **按进程聚合的连接视图与悬停排序冻结** | 中 | 低–中 | `desktop/`、`apple/Apps/macOS/` | 借鉴 `yamabiko` `FlowsView` 的按应用聚合与鼠标悬停冻结重排，改善高并发连接下的阅读与操作手感。 |
| **P2-5** | **桌面端 FakeTCP + WinDivert 状态引导与 `Autotune` 混淆前缀寻优** | 中 | 中 | `core/outbound/tsubasa/`、`desktop/` | 面向确实需要 FakeTCP 而非 AnyTLS 的进阶 Windows/Linux 用户提供清晰驱动检测与提示。 |
| **P2-6** | **本地可选 Prometheus `/metrics` 指标端点与周期性链路评分卡** | 低–中 | 低 | `core/internal/controlapi/`、`core/outbound/tsubasa/` | 面向极客与长期弱网基准测试场景。 |

### 暂不建议引入的功能（架构不匹配或 ROI 过低）

| 上游功能 | 不建议照搬的原因 |
| :--- | :--- |
| **无 FakeIP 的 ECS 探测动态 DNS 归类（`internal/names`）** | TsubasaX 已经依托 sing-box 构建了 FakeIP + `.srs` 规则集 + 分流 DNS 的成熟体系；重做一套 ECS 探测与操作系统逐条主机路由注入会与 sing-box TUN 路由架构严重冲突，维护复杂度极高。更契合 TsubasaX 的方向是补齐“自定义远程规则集 + DNS 规则试算诊断”。 |
| **Linux 家庭透明网关模式（`[gateway]`）** | 与 TsubasaX 当前聚焦 Windows / macOS / iOS 个人终端的产品边界不符，若未来有软路由需求应作为独立形态评估。 |
| **原始 TOML 全文配置编辑器** | TsubasaX 面向三层隔离与 Go Core SSOT（JSON 结构化模型 + 强校验），暴露裸配置文件编辑器会破坏凭据隔离（如 iOS Keychain 与预派生 PSK 约束）并增加错误配置支持成本；通过结构化高级面板 + 配置导入导出即可满足进阶需求。 |

---

## 5. 执行顺序与新会话衔接建议

1. **一期前半段（P0：#22 → #23 → #24）**：先完成 #22（Go Core 协议能力接线、AnyTLS Fallback 边界修复与 HTTP/3 主动降级）与 #23（`tsubasax-node` 服务端编排对齐），随后落地 #24（三端渲染已有深度遥测并拉齐跨平台基础能力）。
2. **一期后半段（P1：#25 → #26 → #27 → #28）**：按契约依赖顺序依次推进 #25（高级协议调优面板与 DNS 规则试算）、#26（macOS/iOS 离线测速、自定义远程规则集、桌面端自定义策略组）、#27（跨端配置导入导出、二维码分享与 `Subscription-Userinfo`）、#28（Windows 自动更新与 Winget / Homebrew Cask 分发）。
3. **后续 Backlog（P2：#29、#30）**：一期验收收口后按需从 GitHub Issues 排期推进。
4. **进度同步规范**：新会话每完成一项 Issue 或子任务，同步勾选本文档第 0 节对应状态并更新工作区持久化副本 [yamabiko-tsubasa-gap-tracking.md](file:///c:/Users/shiyang/Desktop/WorkSpace/Sia/TsubasaX/docs/yamabiko-tsubasa-gap-tracking.md)。

---

## 6. `tsubasa v313.05` Stage 1 协议同步与后续演进

### 6.1 基线升级

- 上游依赖 `AFK-in-RL/tsubasa` 已从 `v1.312.25` 升级至 `v313.05`（commit `14fe23b6c9`，`core/go.mod` 精确版本 `v1.313.6-0.20261227080004-14fe23b6c97e`，同步覆盖 `deploy/docker/Dockerfile`），包含流式内联 FEC、浏览器握手模拟以及 Linux 非特权 UDP 接收缓冲与单核读路径修复。

### 6.2 Stage 1 已完成对齐项（P0 / P1）

| 范围 | 对齐内容 | 状态 |
| :--- | :--- | :--- |
| **Go Core (`core/`)** | 接入 `hello`（`""` / `"browser"`）URI 解析、校验、序列化及共享 `relay.Hellos` 接线；将 `obfs_prefix` 默认值调整为 `""`（UDP 无前缀、FakeTCP 自动附加 TLS 头），`obfs=tls` 解析为 `obfs=true, obfs_prefix=""`；核查空闲休眠与 iOS 低内存策略、订阅与 URI 错误脱敏及 `look`/`sni` 占位目标。 | 已完成实现，待终验 |
| **服务端与部署 (`server/`、`deploy/`)** | `DefaultObfsPrefix` 调整为 `""`，`RenderServerTOML` 显式输出 `firewall = false` 且仅在显式配置时输出 `obfs-prefix`；`look` 节点分享链接输出 `hello=browser`；`tsubasax-node doctor` 新增 FakeTCP 监听端口外部占用检测与 Linux `/proc/sys/net/core/rmem_max` 缓冲建议；同步 Docker 构建版本与主机调优说明。 | 已完成实现，待终验 |
| **Apple 客户端 (`apple/`)** | 同步 `hello` 字段、`obfsPrefix` 自动默认语义与 `obfs=tls` 解析契约；macOS/iOS 节点编辑器支持自动/`none`/`tls` 混淆前缀选择与 UDP 手动指定 `tls` 提示，高级协议面板补充传统 FEC/HARQ 仅适用于 `<= v312` 服务端说明；完成占位目标与导入错误脱敏审计。 | 已完成实现，待终验 |
| **Windows / Android 客户端 (`desktop/`、`android/`)** | 同步 `hello` 字段、`obfs_prefix` 自动默认及 URI 编解码契约；节点编辑器提供自动/`none`/`tls` 混淆前缀选择与 UDP 手动指定 `tls` 警告、握手模拟 `hello` 选择以及传统 FEC/HARQ 参数的 `<= v312` 版本适用说明；加固 `fetch_subscription` 与 URI/订阅导入错误脱敏并完成占位目标审计。 | 已完成实现，待终验 |

### 6.3 第二阶段 Mesh 自组网（M2.1–M2.4）交付状态

已围绕 [RFC-0001（#31）](rfcs/0001-mesh-self-networking.md) 按四个垂直里程碑推进 `tsubasa v313` 无中心 Mesh 自组网能力落地：

| 里程碑 | Issue | 涉及范围 | 交付内容与现状 |
| :--- | :--- | :--- | :--- |
| **M2.1** | [#32](https://github.com/shiyang1026/TsubasaX/issues/32) | `core/`、`pkg/logging/` | 完成 `tsubasa-mesh` Endpoint（桌面端含 `FlowOutbound` 入站回注 Provider 模式、移动端强制 Consumer 模式）、`.internal` 私有 `mesh-dns`、`tsubasa-mesh-exit` 出站、9 个 `/tsubasax/mesh/*` 控制端点、中立 `InvokeControlRoute` 进程内通道、纯 Mesh 启动及凭据脱敏；已完成评审签收。 |
| **M2.2** | [#33](https://github.com/shiyang1026/TsubasaX/issues/33) | `server/`、`deploy/` | 完成 `MeshDir`/`MeshOut` 配置与 `server.toml` 渲染、systemd `ReadWritePaths` 精确写路径隔离、`tsubasax-node mesh` 薄封装子命令与 `doctor` 检查；已完成评审签收。 |
| **M2.3** | [#34](https://github.com/shiyang1026/TsubasaX/issues/34) | `apple/Apps/macOS/`、`desktop/` | Windows（`gpui-kit`）与 macOS（SwiftUI）补齐 `AppMeshInput` SSOT、`/tsubasax/mesh/*` 全部控制调用、纯 Mesh 启动与首页「仅组网（直连上网）」状态表达、凭据脱敏与诊断包排除 `mesh/`、以及单层「设备」视图（出站出口与本机服务共享分区隔离、无服务器穿透开关、一次性 Owner 密钥提示、24 小时临时分享二维码与吊销）；Windows 核心与 Go SSOT 联调已通过，UI 待 Windows Runner 终验。 |
| **M2.4** | [#35](https://github.com/shiyang1026/TsubasaX/issues/35) | `apple/Apps/iOS/`、`android/` | Android（Material 3 Compose）与 iOS（SwiftUI）同步 `AppMeshInput`（强制 Consumer 模式 `expose_local_ports = false`）、经 `InvokeControlRoute` 对接 `/tsubasax/mesh/*`、纯 Mesh 启动与「仅组网（直连上网）」表达、凭据脱敏与诊断包隔离，以及单层「设备」列表、二级详情、扫码加入与 24 小时临时分享二维码；待对应平台 CI Runner 与真机终验。 |

### 6.4 细颗粒度缺口补齐与全量演进交付汇总（#29、#30、#37–#40）

| Issue | 主题 | 范围 | 状态与验证汇总 |
| :--- | :--- | :--- | :--- |
| [#37](https://github.com/shiyang1026/TsubasaX/issues/37) | 协议与 Mesh 细颗粒度缺口补齐（G-1 四端 Mesh 出口中转 `via_node` 选路、G-2 Desktop Provider 本机服务发现 `Things`、G-3 `relay.Hellos` 落盘持久化、G-4 `ip=` / `no_tail_repair` / `autotune` 全栈对齐与关键业务节点结构化脱敏日志） | `core/`、`server/`、`apple/`、`desktop/`、`android/` | 已完成实现、独立评审签收与本地全链路验证 |
| [#38](https://github.com/shiyang1026/TsubasaX/issues/38) | Linux 服务端网络防护与观测特性（G-5 防陌生包 UDP Flood 限速与单端口空口兜底、G-6 OpenNAT 与 `doctor` 特性检查、G-7 `/v1/flows` 与 `/v1/map` 观测命令及结构化脱敏日志） | `server/`、`deploy/` | 已完成实现、独立评审签收与本地全链路验证 |
| [#40](https://github.com/shiyang1026/TsubasaX/issues/40) | 节点切换 Make-Before-Break 无感热切（`POST /tsubasax/selector/switch` 预检、失败保留原连接与强制切换确认、404 兼容回退）与首启多节点竞速选优 | `core/`、`apple/`、`desktop/`、`android/` | 已完成实现、独立评审签收与本地全链路验证 |
| [#30](https://github.com/shiyang1026/TsubasaX/issues/30) | 可观测性与体验增强（受鉴权 Prometheus `/metrics` 端点、周期性 2 分钟链路评分卡 Scorecard、四端连接按进程/应用分组聚合与桌面端悬停冻结重排、Windows FakeTCP WinDivert 驱动检测与引导） | `core/`、`apple/`、`desktop/`、`android/` | 已完成实现、独立评审签收与本地全链路验证 |
| [#39](https://github.com/shiyang1026/TsubasaX/issues/39) | Mesh 二期：跨机远程运维（默认关闭 `allow_remote_manage` 纵深防御、`relay.Mesh.Keeper` 安全只读/切换子集、60 秒失联自动回滚事务、`/tsubasax/mesh/remote/{name}/*` 控制代理、服务端 `ProtectSystem=strict` 边界检查与四端「远程查看」界面） | `core/`、`server/`、`deploy/`、`apple/`、`desktop/`、`android/` | 已完成实现与本地联调验证，待评审收口 |
| [#29](https://github.com/shiyang1026/TsubasaX/issues/29) | 高阶生态与体验：受控局域网设备密钥（`[socks-keys]`、`txlan_` 256-bit 密钥与脱敏、私有网段源 IP 保护、二维码分发与吊销）、四端中/英/日三语国际化以及 iOS AppIntents 快捷指令与 Widget 共享快照 | `core/`、`pkg/logging/`、`apple/`、`desktop/`、`android/` | 已完成实现与本地联调验证，待评审收口 |

> 平台 CI Runner 复验边界说明（macOS 主机受限项）：
> - Linux 内核 `nft -c -f` 与 `nf_tables`/`nft_socket` 实机特性加载交由 Linux Runner 复验；
> - Apple `make apple/test`（`XCTest.framework`）与 iOS target 构建交由安装完整 Xcode 的 macOS Runner 复验；
> - Windows `#[cfg(target_os = "windows")]` 专属 UI 模块（`desktop/crates/tsubasax-windows-ui/src/ui/` 与 `src/platform_win.rs`）交由 Windows Runner 编译验收；
> - Android Gradle（`spotlessCheck`、`detekt`、`testDebugUnitTest` 及 APK 构建）交由配置 JDK 21 与 Android SDK 的 Android Runner 验收。

### 6.5 全仓性能、复杂度与对齐深度加固记录

在全量交付后，项目开展了源码级时空复杂度审计（含 iOS 50 MiB Jetsam 边界与标准库/成熟依赖复用评估）及上游特性对齐巡查，并针对全部 P0/P1 与高价值 P2 项完成收敛修复：

| 范围 | 核心加固项 | 复杂度 / 行为改进 |
| :--- | :--- | :--- |
| **`core/` & `pkg/logging/`** | Desktop Provider 监听端口索引缓存 + `singleflight`；共享有界 `datagramPacketConn`（低内存流上限与超时收紧）；`runtime/metrics` 无 STW 替换 `ReadMemStats`；`RedactURI` 单遍零分配 ASCII 扫描；`MeshEndpoint` `.internal` 快路径、`netipx.IPSet` $O(\log P)$ 查找与 `sync.Pool` 缓冲；`Selector.RaceStartup` 立即应用胜者并清理非胜出者；上游 `tsubasa` 同步 PR #60；远端 `/status` 补充 `mode`/`selected_default` 与 `lan_no_key_cidrs` fail-fast 校验 | 消除每连接 `lsof` 风暴与无界 UDP 流增长；热路径零分配且消除 STW 停顿 |
| **`server/` & `deploy/`** | `appendFakeTCPPortDoctorCheck` 合并为单次 `ss` 范围查询；`redactKeyFlagValues` 无命中零分配早退；Docker 镜像同步上游 PR #60 版本 | 端口段检查由 $O(P)$ 次子进程收敛为 $O(1)$ |
| **`apple/`** | 消除 `Dictionary(uniqueKeysWithValues:)` 重复 ID 崩溃隐患；macOS `MacConnectionsStore` 单次缓存分组与 $O(1)$ 子连接查表；UTF-8 零分配脱敏、`getifaddrs` 缓存与字符串切片替代 `NSURL`；macOS/iOS 三语本地化全场景接入与远端服务端 `/v1/{users,flows}` 回退 | 消除主线程每秒 $(2+E) \cdot O(N \log N)$ 重算，三语实时生效 |
| **`desktop/`** | `connections_group.rs` 接收 `&[&ActiveConnection]` 并全面改用 `HashMap` + 借用 `Cow` 键；`ui/connections.rs` 仅在按应用模式聚合、以 `HashMap` $O(1)$ 渲染展开子行且消除每行 `ActiveConnection` 深拷贝；`tsubasax-logging` 零分配 `Cow` 脱敏与 `&'static str` 字段收集；`profile_gen.rs` 对齐 `lan_no_key_cidrs` fail-fast；远端查看支持 `/v1/{users,flows}` 服务端回退与版本/默认出口展示；核心页面接入中/英/日三语 | 连接页消除 $O(N^2)$ 线性查找与每帧深拷贝；脱敏热路径无命中零分配 |
| **`android/`** | `MeshCredentialRedactor` 改用零分配 `indexOf(..., ignoreCase = true)`；`ConnectionsTab` 展开子连接打平至 `LazyColumn` 独立 `items(...)` 并消除排序/搜索中的 `lowercase()` 分配；核心页面高频中文迁入三语 `strings.xml`；远端查看兼容 `/v1/{users,flows}` 服务端回退 | 消除千级连接展开卡顿与 $O(N \log N)$ 字符串分配，三语核心界面全面生效 |
