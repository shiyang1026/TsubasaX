# RFC-0001：TsubasaX Mesh 自组网架构设计

| 元数据 | 内容 |
| :--- | :--- |
| **编号** | RFC-0001 |
| **状态** | Implemented（RFC #31；M2.1–M2.4 本地实现与独立评审完成，待审核提交与 CI / 真机终验） |
| **关联 Issues** | 总 RFC：#31；M2.1：#32；M2.2：#33；M2.3：#34；M2.4：#35 |
| **范围** | `core/`、`server/`、`apple/`、`desktop/`、`android/` |
| **依赖基线** | `AFK-in-RL/tsubasa v313.33`（Go 模块 `v1.313.33`，初始设计基于 `v313.05` `14fe23b6c9`）、`sagernet/sing-box v1.14.10` |
| **合规边界** | `AFK-in-RL/tsubasa` 采用 `PolyForm-Noncommercial-1.0.0`，所有 Mesh 运行时须隔离于可插拔构建边界内 |

---

## 1. 背景与动机

`AFK-in-RL/tsubasa v313.05` 与 `AFK-in-RL/yamabiko v313.05` 引入了无中心 Mesh 自组网能力：同一所有者的服务器与终端设备通过签名证书组网，借助 `NAME.internal` 互访彼此端口与后方子网、将任意节点作为互联网出口（直连或经第三节点透明中继），并支持向外部人员签发单服务或单出口的 24 小时临时分享链接与即时吊销。

TsubasaX 已完成第一阶段 `v313.05` 底层协议与服务端同步。为在保持 TsubasaX 既有工程优势（三层架构隔离、`sing-box` 规则与策略组引擎、iOS 50 MiB Jetsam 内存治理、四端原生体验及非商业许可严格隔离）的前提下引入 Mesh 自组网，需先确立高内聚、低耦合的跨层架构契约，避免照搬 `yamabiko` 单体设计引发双用户态协议栈、FakeIP 冲突及许可边界泄漏。

---

## 2. 目标与非目标

### 2.1 目标

1. **三层隔离与许可边界零破坏**：`github.com/AFK-in-RL/tsubasa/mesh` 与 `relay.Mesh` 严格收敛于 `core/outbound/tsubasa/`（受 `with_tsubasa` 标签控制）；`core/engine`、`core/internal/registry`、`core/internal/controlapi`、`core/profile` 与四端 UI 仅依赖中立接口与 JSON 契约，在 `!with_tsubasa` 构建下零残留裁剪。
2. **零双栈数据面集成**：在 `sing-box` 路由、TUN 与 DNS 体系内原生承接 Mesh 出站（节点端口、`-behind` 后方子网与 Mesh 出口节点），消费端不额外启动第二套 `netstack.Engine`。
3. **无冲突 `.internal` 私有域解析**：遵循 ICANN 2024 年保留的 `.internal` 私有顶级域规范与 RFC 6761，通过专属 `DNSTransport` 旁路 FakeIP 返回真实确定性内网地址，避免私有域名泄漏至公网 DNS。
4. **多平台资源与安全可控**：满足 iOS `NEPacketTunnelProvider` 50 MiB 硬内存上限（稳态 RSS < 30 MiB、峰值 < 40 MiB）；确保节点私钥不离机、Owner 根密钥不落盘、诊断包自动脱敏排除 Mesh 状态目录。
5. **与现有 `tsubasax-node` 编排平滑协同**：服务端支持可选 `-mesh` / `-out` 参数及 `tsubasax-node mesh` 子命令管理，同时不干扰现有 `tsubasax-control` 的多用户订阅与 `peers.toml` 同步体系。

### 2.2 非目标

1. **不引入平行的第二套分流引擎**：所有规则匹配、FakeIP、策略组与系统代理/TUN 接管仍由 `sing-box` 统一负责，不移植 `yamabiko` 的 `internal/names` ECS 探测或主机路由表注入逻辑。
2. **一期不纳入跨机远程配置修改与日志运维（`relay.Mesh.Keeper`）**：远端修改对端配置与查看对端日志涉及高危权限面与跨平台配置模型差异，延后至二期按需评估。
3. **不改变既有代理模式与单节点 URI 契约**：未加入任何 Mesh 网络时，零额外后台 goroutine、零额外 UDP 监听端口、零运行时内存增量。

---

## 3. 业界规范与一手源码调研依据

本设计基于以下一手源码与官方技术资料，未做假设性推断：

| 来源 | 核心结论与架构启发 | 出处 |
| :--- | :--- | :--- |
| **`sing-box v1.14.10` Tailscale Endpoint** | `sing-box` 将 Mesh 类双向网络抽象为 `adapter.Endpoint`（实现 `Outbound` + `OutboundWithPreferredRoutes` + `InterfaceUpdateListener`）与独立 `adapter.DNSTransport`（挂在 `dns.rules` 中 `fakeip` 之前）；通过 `PreferredDomain` / `PreferredAddress` 实现拓扑变化时的动态路由接管；同时提供 `adapter.FlowOutbound`（`tun.Port` / `tun.Return`）原生双向包回注通道，可将 Endpoint 反向注入的入站 IP 包直接写入同一张 `sing-box` TUN 网卡并接收本机回包，无需第二张虚拟网卡。 | Go 模块缓存 `github.com/sagernet/sing-box@v1.14.10/protocol/tailscale/{endpoint.go,port.go,dns_transport.go}`、`adapter/{endpoint.go,outbound.go}`、`route/route.go:484` |
| **`tsubasa v313.05` `relay.Mesh` 与 `mesh`** | 1）节点内网地址基于节点签名公钥 SHA-256 确定性映射到 `10.0.0.0/8`（避开 `10.9.x.x`）。2）客户端可通过 `relay.NewMesh(...).RunAlone(ctx)` 无服务端拉起节点。3）当 `Adapter.Addr` 未设置时，`opensAdapter()` 直接返回空操作，不启动内部 `netstack.Engine`；此时出站访问远端节点与后方子网可直接调用 `Mesh.Dial(ctx, to, network, what)`，经 Mesh 出口访问公网可直接调用 `Mesh.Exit(to, by, app)` 返回的 `*relay.NodeExit`（原生实现 `OpenStream`、`OpenUDP`、`Stats`、`Paths`、`Score`）。4）仅当远端节点入站访问本机自身监听端口（`host == ""`）时，`relay/asked.go:91-101` 依赖 `x.engine.DialFrom` 将连接经 TUN 注入本机。 | Go 模块缓存 `github.com/AFK-in-RL/tsubasa@v1.313.6-0.20261227080004-14fe23b6c97e/{mesh/inside.go,relay/mesh.go,relay/adapter.go,relay/asked.go,relay/nodeexit.go,relay/find.go}` |
| **Tailscale iOS 50 MiB 内存治理工程实践** | iOS `NEPacketTunnelProvider` 受 Jetsam 50 MiB 硬限约束；需严格控制 Go 运行时常驻对象、避免双套用户态协议栈叠加、限制背景辅助任务与周期性池化分配，并通过 `GOMEMLIMIT` 与低内存策略收缩常驻缓冲。 | Tailscale 官方工程博客 *Hey linker, can you spare a meg?* 及 TsubasaX 现有低内存治理实现（[core/outbound/tsubasa/options.go](file:///Users/sia/Workspace/Sia/TsubasaX/core/outbound/tsubasa/options.go)） |
| **ICANN `.internal`、RFC 6761 与 RFC 6598** | ICANN 于 2024 年 7 月依据 SSAC SAC113 正式保留 `.internal` 顶级域专用于私有内部网络（对应 RFC 6761 特殊用途域名），避免与公网 DNS 命名冲突；跨 CGNAT（RFC 6598 `100.64.0.0/10`）场景下结合直连打洞、中继转发与可选 DHT 寻址保障连通性。 | ICANN Board Resolution (2024-07-29) / SAC113；IETF RFC 6761、RFC 6598 |
| **TsubasaX 本地插件架构** | `core/internal/registry/registry.go` 已统一组装 `InboundRegistry`、`OutboundRegistry`、`EndpointRegistry`、`DNSTransportRegistry` 与 `controlapi.RouteProvider`，仅需在 `OutboundPlugin` 上增加两个中立注册回调即可无侵入挂载 Mesh 端点与私有 DNS 解析器。 | [core/internal/registry/registry.go](file:///Users/sia/Workspace/Sia/TsubasaX/core/internal/registry/registry.go) |

---

## 4. 总体架构与模块边界

### 4.1 架构分层图

```mermaid
flowchart LR
    subgraph UI["四端 UI（macOS / iOS / Windows / Android）"]
        MUI["Machines 视图与分享/策略组配置"]
    end

    subgraph CoreNeutral["Proxy Core 中立层（Apache-2.0 / GPL-3.0 兼容边界，零 tsubasa 导入）"]
        REG["core/internal/registry<br/>OutboundPlugin 扩展钩子"]
        CAPI["core/internal/controlapi<br/>Bearer Auth + /tsubasax/mesh/* 路由分发"]
        SB["sing-box v1.14.10<br/>TUN / Mixed / Router / DNS / Policy Groups"]
        SSOT["core/profile/ssot.go<br/>中立 Mesh 配置编译"]
    end

    subgraph Plugin["可插拔非商业边界（core/outbound/tsubasa, build tag: with_tsubasa）"]
        EP["tsubasa-mesh Endpoint<br/>OutboundWithPreferredRoutes"]
        DNST["tsubasa-mesh DNS Transport<br/>.internal 本地确定性解析"]
        EXIT["tsubasa-mesh-exit Outbound<br/>封装 relay.NodeExit"]
        MCTL["Mesh Control Handler<br/>create / join / invite / share / revoke / status"]
        RT["Mesh Runtime Manager<br/>主网 + 访客 Shares + relay.Mesh.RunAlone"]
    end

    MUI -->|"HTTP/JSON + Bearer Token"| CAPI
    MUI -->|"SSOT Config JSON"| SSOT
    SSOT --> SB
    REG --> SB
    CAPI --> MCTL
    SB -->|"*.internal (旁路 FakeIP)"| DNST
    SB -->|"10.x.x.x / -behind 子网"| EP
    SB -->|"策略组 / 规则出站"| EXIT
    EP --> RT
    DNST --> RT
    EXIT --> RT
    MCTL --> RT
```

### 4.2 严格边界约束

| 模块 | 允许依赖 | 禁止依赖 |
| :--- | :--- | :--- |
| `core/internal/registry`、`core/engine`、`core/internal/controlapi`、`core/profile` | `sing-box` 标准 `adapter.*` / `option.*` 与中立 Go 标准库 | 禁止导入 `github.com/AFK-in-RL/tsubasa/*` |
| `core/outbound/tsubasa/`（含子文件 `mesh_*.go`） | `tsubasa/mesh`、`tsubasa/relay`、`sing-box/adapter`、`sing-box/dns` | 禁止反向依赖四端 UI 或 `server/` |
| `apple/`、`desktop/`、`android/` | Go Core SSOT JSON 与 `/tsubasax/mesh/*` HTTP API | 禁止实现 Mesh 证书解析、拓扑计算或路由逻辑 |
| `server/` | `tsubasa-tun` 配置文件、CLI 子命令及 Unix 控制套接字契约 | 禁止直接链接 `tsubasa` Go 包（维持 `tsubasax-node` 开源二进制隔离） |

---

## 5. 详细设计

### 5.1 中立插件扩展接口（`core/internal/registry`）

在 [core/internal/registry/registry.go](file:///Users/sia/Workspace/Sia/TsubasaX/core/internal/registry/registry.go) 中对 `OutboundPlugin` 做向后兼容的最小扩展：

```go
type ControlDeps struct {
	Outbounds adapter.OutboundManager
	Endpoints adapter.EndpointManager
}

type OutboundPlugin struct {
	Name                 string
	Register             func(r *outbound.Registry)
	RegisterEndpoint     func(r *endpoint.Registry)
	RegisterDNSTransport func(r *dns.TransportRegistry)
	ControlRoutes        func(outbounds adapter.OutboundManager) map[string]http.Handler
	ControlRoutesWith    func(deps ControlDeps) map[string]http.Handler
	TelemetryPath        string
	OnMemoryPressure     func(level MemoryPressureLevel)
}
```

- `EndpointRegistry(plugins ...OutboundPlugin)` 与 `DNSTransportRegistry(localOverride, plugins ...OutboundPlugin)` 仅遍历已注册插件调用对应回调；在 `!with_tsubasa` 构建中，`tsubasa` 插件不注册，核心能力列表与编译产物均不包含 Mesh 代码。
- `Capabilities` 结构体已具备 `Endpoints []string` 与 `DNSTransports []string` 字段，天然支持客户端通过能力查询判断当前 Core 是否包含 `tsubasa-mesh`。

### 5.2 数据面三大组件（位于 `core/outbound/tsubasa/`）

#### 5.2.1 `tsubasa-mesh` Endpoint（类型名：`tsubasa-mesh`）

实现 `adapter.Endpoint`、`adapter.OutboundWithPreferredRoutes`、`adapter.InterfaceUpdateListener`：

- **配置模型（中立 JSON，由 `core/profile/ssot.go` 编排）**：
  - `state_dir`：Mesh 状态根目录（内部含主网络目录 `primary/` 与访客临时分享目录 `shares/<id>/`）。
  - `transport`：节点间传输偏好（默认 `"udp"`；桌面端可选 `"auto"` 启用 FakeTCP 自动优选）。
  - `enable_dht`：是否启用 BitTorrent DHT 惰性兜底寻址（`relay.Finder`）；桌面端与 Android 未显式指定时默认 `true`（对齐上游 `yamabiko` `mesh.find = true`），iOS 在 `v313.33` 周期 50 MiB Jetsam 治理后调整为未显式指定时默认 `false`（用户显式设为 `true` 时保留开启，见 `core/profile/ssot.go`、`core/outbound/tsubasa/mesh_endpoint.go` 与 `apple/Sources/TsubasaXShared/Constants/TsubasaXConstants.swift`）。
  - `expose_local_ports`：是否允许远端节点入站访问本机监听端口（桌面端默认 `false` 显式开启；移动端强制 `false`）。
  - `paths`、`conn_window`、`stream_send_buffer`：低内存模式下 `MeshEndpoint` 采用独立收缩窗口（`ConnWindow = 1 MiB`、`StreamWindow = 512 KiB`、`StreamSendBuffer = 32 KiB`、`Paths = 1`、`Measure = false`、`Hop = -1`），`MeshExitOutbound` 接入 `uploadPacer`、`16 KiB` `copyMTU` 与 `adapter.IdleConnectionKeeper`。
- **运行时生命周期**：
  - 启动时打开主网（若已初始化）与全部已接受的访客分享目录，对每个有效网络执行 `relay.NewMesh(...).RunAlone(ctx)`，跨网络通过 `x.Taken` 避免内网地址冲突。
  - 若 `state_dir` 下尚未创建或加入任何网络，Endpoint 仍保持就绪态（零后台 UDP 监听与 goroutine），待用户通过 `/tsubasax/mesh/create` 或 `/tsubasax/mesh/join` 触发后即时热启动，无需重启整个 `sing-box` 实例。
  - 实现 `InterfaceUpdateListener`：网卡切换时通知 Mesh 运行时刷新门户地址探测，复用底层 `v313+` 网络切换恢复能力。
- **出站拨号（零双栈）**：
  - `DialContext(ctx, network, destination)`：
    1. 若 `destination` 为 `.internal` 域名，从本地拓扑表解析对应 `(meshInstance, nodeID)` 并确定 `what = ":<port>"`。
    2. 若 `destination` 为 IP，调用各活跃网络拓扑的归属查询（`holder(addr)`）：命中节点自身内网 IP（`10.x.x.x`）则 `what = ":<port>"`，命中 `-behind` 后方子网则 `what = "<ip>:<port>"`。
    3. 调用 `mesh.Dial(ctx, nodeID, network, what)` 返回加密流连接。
  - `ListenPacket(ctx, destination)`：对目标为 Mesh 节点/子网的 UDP 流量通过 `mesh.Dial(ctx, nodeID, "udp", what)` 建立 `PacketConn` 适配（包装为 `N.PacketConn`），支持 DNS、媒体流与游戏 UDP 转发。
- **动态路由（`OutboundWithPreferredRoutes`）**：
  - `PreferredDomain(metadata, domain)`：判断 `domain` 是否以 `.internal` 结尾且命中主网或访客分享中的已知节点名。
  - `PreferredAddress(metadata, addr)`：判断 `addr` 是否属于当前任意活跃 Mesh 网络的节点内网 IP 或已授权 `-behind` 子网。
  - 结合 `sing-box` 路由表，将命中流量直接导流至 `tsubasa-mesh` Endpoint，不经由公网代理节点，也不受全局/规则模式误拦截。

#### 5.2.2 `tsubasa-mesh` DNS Transport（类型名：`tsubasa-mesh`）

实现 `adapter.DNSTransport`：

- 在 `Start(StartStateInitialize)` 阶段通过 `EndpointManager.Get(options.Endpoint)` 绑定对应 `tsubasa-mesh` Endpoint（参照 `sing-box/protocol/tailscale/dns_transport.go`）。
- `core/profile/ssot.go` 在启用 Mesh 时，自动在 `dns.rules` 最顶部（高于 `geosite-cn` 与 `fakeip` 规则）插入：
  ```json
  { "domain_suffix": [".internal"], "server": "mesh-dns" }
  ```
- 查询处理逻辑：
  - `A` 查询命中已知节点名（含分享节点映射名）：返回对应 `10.x.x.x` 地址（TTL 30s，零网络 IO）。
  - `AAAA` 查询命中已知节点名：返回空 `NOERROR`（上游 Mesh 内网寻址为 IPv4），促使应用立即使用 IPv4 而不等待超时。
  - 未命中的 `.internal` 查询：返回 `NXDOMAIN`，严禁回落至公网 DoH/DoT 解析器，防止私有主机名外泄。
- 同时保证系统代理（`mixed` 入站）模式下，应用将 `nas.internal:8096` 交给 SOCKS5/HTTP 代理时由 Core 内部直接经 `mesh-dns` 与 `tsubasa-mesh` 路由，无需 TUN 权限亦可访问远端 Mesh 服务。

#### 5.2.3 `tsubasa-mesh-exit` Outbound（类型名：`tsubasa-mesh-exit`）

实现 `adapter.Outbound` + 遥测接口：

- 配置参数：`endpoint`（指向 `tsubasa-mesh` Endpoint tag）、`exit_node`（目标出口节点名或 ID，如 `tokyo`）、`via_node`（可选透明中继节点名或 ID，对应上游 `BY>NAME.internal`）。
- 运行时从 Endpoint 获取对应 `*relay.Mesh`，调用 `mesh.Exit(toID, byID, nil)` 获取 `*relay.NodeExit`，将 TCP/UDP 请求映射至 `OpenStream` / `OpenUDP`，并复用现有 `TelemetryHandler` 输出 `Stats()` 与 `Paths()`。
- 可直接作为普通出站加入 `sing-box` 的 `selector`、`urltest`、`fallback` 或 `AI 专线` 等策略组，实现“常规代理节点”与“自有 Mesh 出口节点”统一测速与分流编排。

### 5.3 本机入站服务暴露策略（一期同步落地，分平台隔离）

上游 `relay/asked.go:91-101` 在处理远端访问本机监听端口时依赖 `x.engine.DialFrom` 经 `Adapter` 注入 TUN。为在一期完整支持桌面端对外暴露本机端口与后方子网，同时严守移动端内存边界，采用基于 `sing-box` 原生 `adapter.FlowOutbound`（`tun.Port` / `tun.Return`）的双向回注桥接：

| 运行模式 | 适用平台 | `Adapter` / `FlowOutbound` 状态 | 支持能力 |
| :--- | :--- | :--- | :--- |
| **Consumer 模式** | iOS、Android（强制）；桌面端未开启暴露时默认 | `Adapter` 留空、`PreMatchFlow` 返回 `Continue`（零 `netstack.Engine`） | 访问远端节点端口与 `-behind` 子网、使用任意 Mesh 节点作为出口、接受他人 24h 临时分享 |
| **Desktop Provider 模式（一期内置）** | Windows、macOS、Linux（桌面端开启 `expose_local_ports` 时） | Endpoint 实现 `adapter.FlowOutbound`：`AttachReturn` 绑定 `sing-box` TUN 的 `tun.Return`，将 `Adapter.Write` 映射至 `returnPath.ReturnPackets`、`Adapter.Addr` 绑定至 TUN IPv4 地址；`WritePackets` 将本机回包交由 `relay.Mesh.FromHere` 喂回 `x.engine.Inject` | 无需第二张 TUN 网卡，复用同一张 `sing-box` TUN 完整支持远端节点访问本机非 loopback 监听端口（SSH/RDP/SMB/Web）、宿主机防火墙可见远端节点真实 `10.x.x.x` 内网源 IP、并支持后方局域网子网转发与 ICMP |

### 5.4 控制面 API 契约（`/tsubasax/mesh/*`）

全部路由挂载于现有 `controlapi`（复用 Bearer Token 与本地 Unix Socket / Named Pipe ACL 鉴权），仅返回中立 JSON，不暴露上游内部类型：

| 方法与路径 | 用途 | 关键安全与行为约束 |
| :--- | :--- | :--- |
| `GET /tsubasax/mesh/status` | 获取本机 Mesh 状态、节点拓扑、逐跳延迟/丢包/中继 `by`、邀请列表、访客分享列表及可用 Mesh 出口列表 | 权限与状态字段脱敏，不含私钥 |
| `POST /tsubasax/mesh/create` | 初始化新 Mesh 网络（入参：本机名称） | 响应一次性返回 `owner_key`（`tsubasa-owner:...`），Core 永不落盘存储 |
| `POST /tsubasax/mesh/join` | 加入自有网络或接受他人 24h 临时分享（入参：`line`、可选本机名称） | 自动识别 `tsubasa-join:` 邀请码与分享码；错误日志严禁回显 `line` 原文 |
| `POST /tsubasax/mesh/invite` | 为新设备签发 24h 一次性邀请码（入参：角色 `own`/`server`、可选 `-at`、可选 `owner_key`） | 需要本机具备 `admit` 权限或提供 `owner_key` |
| `POST /tsubasax/mesh/share` | 签发单服务或单出口 24h 临时分享码（入参：目标列表，如 `nas:8096`、`tokyo:*`） | 最小权限签发，仅暴露指定端口/出口 |
| `POST /tsubasax/mesh/change` | 修改指定节点名称、权限集合或 `-behind` 子网 | 遵循上游证书序与单调收敛规则 |
| `POST /tsubasax/mesh/revoke` | 吊销指定设备、未消费邀请或外部临时分享 | 即时切断该访客/设备的全部活跃连接 |
| `POST /tsubasax/mesh/leave` | 本机退出自有网络或移除某个访客分享 | 停止对应 `relay.Mesh` 并清理本地目录 |
| `GET /tsubasax/mesh/nodes/{name}/things` | 查询指定远端节点对外可见的服务清单 | 复用 `relay.Mesh.ThingsOf` |

### 5.5 服务端协同设计（`server/`）

1. **`NodeConfig` 扩展（[server/internal/node/config/state.go](file:///Users/sia/Workspace/Sia/TsubasaX/server/internal/node/config/state.go)）**：
   - 新增 `MeshDir string`（默认空，启用时推荐 `/var/lib/tsubasax-node/mesh`）与 `MeshOut string`（对应 `tsubasa-tun -out`，如 `tokyo` 或 `hk>tokyo`）。
   - `RenderServerTOML` 在 `MeshDir != ""` 时输出 `mesh = "..."` 及可选 `out = "..."`。
   - **systemd 沙箱适配**：[server/internal/node/system/systemd.go](file:///Users/sia/Workspace/Sia/TsubasaX/server/internal/node/system/systemd.go) 在启用 `MeshDir` 时，向 `tsubasax-node.service` 添加 `StateDirectory=tsubasax-node`（或 `ReadWritePaths=<MeshDir>`），使 `tsubasa-tun` 在保持 `ProtectSystem=strict` 的前提下具备仅限于 Mesh 状态目录的读写权限，用于持久化拓扑地图与证书。
2. **CLI 运维子命令（`tsubasax-node mesh`）**：
   - 提供 `tsubasax-node mesh new|join|invite|share|show|change|out` 薄封装，直接调用已安装的 `tsubasa-tun mesh` 子命令与配置状态目录，不将 `tsubasa` Go 包编译进 `tsubasax-node`，维持开源二进制与非商业二进制的彻底隔离。
3. **与 `tsubasax-control` 的职责边界**：
   - `tsubasax-control` 继续负责面向外部订阅用户的多节点 `peers.toml` 同步、流量统计与订阅分发。
   - 节点加入管理员私有 Mesh 后，既可对外继续服务 `peers.toml` 订阅用户（并可通过 `out` 将节点出口经另一台 Mesh 机器链式转发），又可在管理员的私有组网中作为互访节点与自用出口，两者互不冲突。

### 5.6 安全与移动端资源治理

1. **凭据与日志脱敏**：
   - `pkg/logging` 及四端诊断包导出器新增脱敏规则：自动遮蔽 `tsubasa-owner:`、`tsubasa-join:` 字符串；诊断包严格排除 `mesh/` 状态目录，避免泄露节点私钥与拓扑成员信息。
2. **iOS 50 MiB Jetsam 预算分配与保护**：
   - Consumer 模式不启动 `netstack.Engine`；iOS 平台默认关闭 `enable_dht`（`false`，桌面与 Android 保持 `true`，显式开启仍保留生效），避免无公网节点时激活 DHT 路由表造成内存与耗电上升。
   - 低内存模式下 `MeshEndpoint` 采用独立收缩窗口（`ConnWindow = 1 MiB`、`StreamWindow = 512 KiB`、`StreamSendBuffer = 32 KiB`、`Paths = 1`、`Measure = false`、`Hop = -1`），`MeshExitOutbound` 接入 `uploadPacer`、`16 KiB` `copyMTU` 与 `adapter.IdleConnectionKeeper`。
   - 复用 `OnMemoryPressure` 钩子：收到 `MemoryPressureWarning` / `Critical` 时清理过期 guest shares、调用 `e.remote.closeAll()` 释放远端 HTTP 连接池、回收已注册空闲 `MeshExitOutbound` 并触发 GC 回收；配合 Core 与 Apple 统一 `safety_margin = 8 MiB`、warning/critical `32/36 MiB`、`GOMEMLIMIT = 22 MiB` / `GOGC = 30`。
   - 验收门禁：需在真机下对已加入 Mesh 的 PacketTunnel 执行压力测试，验证 `phys_footprint` 稳态 `< 32 MiB`、峰值 `< 40 MiB`。

### 5.7 四端 UI/UX 信息架构与设计规范（M2.3 / M2.4 验收红线）

结合 Tailscale 四端原生客户端的信息架构范式与本仓库 [docs/platforms/](file:///Users/sia/Workspace/Sia/TsubasaX/docs/platforms) 各平台规范，所有 Mesh 相关界面必须满足以下约束：

1. **反 AI Slop 硬性约束**：
   - 严禁圆角容器内套圆角子容器（嵌套卡片）；内容分组以留白、标准分组列表或细分割线区分。
   - 严禁密集小号字与药丸标签堆砌：列表单行最多呈现两层信息（主行：状态圆点 + 机器名 `.internal` + 单一延迟/直连或中继文本；副行：内网 IP 或简短角色），禁止在一行内堆叠 3 个以上胶囊/徽章。
   - 严禁无功能价值的装饰渐变、多余描边与营销式文案墙。
2. **自然语言与渐进式披露**：
   - 使用直觉化的日常词汇（“我的设备”“创建网络”“加入或接收分享”“临时分享”“直连 / 经 <节点> 中转”“本机服务共享”），不在主界面暴露 `DHT`、`CRDT`、`FlowOutbound`、`admit`/`open` 原始位标识等底层术语。
   - 参考 Tailscale 的分组演进：严格区分“选择出口（出站消费）”与“对外共享本机服务/子网（入站提供）”，避免用户混淆流量方向。
   - 权限调整、子网宣告、远端服务端口清单、24 小时临时分享与吊销全部收敛至二级详情页 / 桌面端右侧可折叠 `Inspector` / 标准底部弹窗（Sheet）。
3. **跨平台原生形态**：
   - **macOS**：沿用主窗口 `NavigationSplitView` + 原生列表与右侧 `Inspector`（参照连接页），菜单栏 `MenuBarExtra` 仅提供轻量 Mesh 状态与快捷切换出口。
   - **Windows**：严格对齐 macOS 信息架构与 `gpui-kit` Fluent 2 规范，单层平面容器 + 右侧详情抽屉，支持完整键盘导航与 `12–20px` 字号缩放不换行挤压。
   - **iOS**：原生 `List(.insetGrouped)` + Push 详情页 + 系统原生 Sheet（含相机扫码加入与原生二维码分享）。
   - **Android**：Material 3 单层 `ListItem` + `HorizontalDivider` + 二级详情与 `ModalBottomSheet`，不嵌套 `ElevatedCard`。
4. **首次引导与纯 Mesh 状态表达**：
   - 未加入任何网络时仅呈现两个明确操作（“创建网络” / “粘贴或扫码加入”），不堆砌大段教程文字。
   - 当用户仅加入 Mesh 而未配置公网代理节点时，首页主状态明确标识“仅组网（直连上网）”，开关与路由状态一目了然。

---

## 6. 备选方案对比

| 方案 | 架构描述 | 优势 | 劣势与结论 |
| :--- | :--- | :--- | :--- |
| **方案 A（推荐）：`sing-box` Endpoint + DNS Transport + Exit Outbound 插件化集成** | 在 `core/outbound/tsubasa/` 内以 `sing-box` 原生 `Endpoint` + `DNSTransport` + `Outbound` 封装 `relay.Mesh`，经中立钩子注入 `registry` | 与 `sing-box` 路由/FakeIP/策略组天然融合；消费端零双栈；严格保持 `PolyForm-Noncommercial-1.0.0` 隔离；系统代理与 TUN 模式均可访问 `.internal` 服务 | 桌面端对外暴露本机端口（Provider 模式）需额外处理 `Adapter` 注入或独立端口代理。**综合最优，推荐采用。** |
| **方案 B：在 `sing-box` TUN 之下拦截 IP 包（照搬 `yamabiko` `RouteOutbound`）** | 在 TUN 读写层直接套一层 `relay.Mesh.FromHere`，由 `relay.Mesh` 内部 `netstack.Engine` 截获全部 Mesh 流量 | 直接复用上游全部 `adapter.go` 路径（含 ICMP ping） | 破坏三层隔离，使 `sing-box` TUN 强耦合 `tsubasa`；移动端双跑两套 `netstack` 内存超标风险极高；系统代理（无 TUN）模式下完全不可用。**不推荐。** |
| **方案 C：独立常驻进程运行 `tsubasa-tun` Mesh（Sidecar 模式）** | 桌面端额外拉起一个独立 `tsubasa-tun` 进程管理 Mesh 虚拟网卡，与 `tsubasax-core` 并行运行 | 进程级隔离 | 移动端（iOS/Android）OS 限制单 VPN 接口，完全不可行；桌面端双 TUN 网卡路由与 DNS 冲突严重，运维复杂度翻倍。**不推荐。** |

---

## 7. 风险与故障模式

| 风险项 | 触发场景与影响 | 缓解与回滚策略 |
| :--- | :--- | :--- |
| **内网网段冲突（`10.0.0.0/8`）** | 上游 `mesh/inside.go` 将节点映射到 `10.x.x.x`（避开 `10.9.x.x`），企业内网或公司 VPN 若同样使用 `10.0.0.0/8` 可能产生个别单 IP 重叠 | 依赖 `PreferredAddress` 按已加入节点的精确 `/32` 地址（而非整段 `/8`）接管路由，仅覆盖实际存在的少量节点 IP，不劫持企业网其余 `10.0.0.0/8` 流量。 |
| **FakeIP 与 `.internal` 冲突** | 若用户自定义 DNS 规则将所有域名强制送入 FakeIP，`.internal` 会拿到 `198.18.x.x` 而无法命中节点映射 | `core/profile/ssot.go` 强制将 `.internal -> mesh-dns` 置于 `dns.rules` 首位（高于用户规则与 `fakeip`），并在 `CheckConfig` 中校验规则顺序。 |
| **iOS Extension 内存超限** | 节点数增多、并发流过多或无公网节点时激活 DHT 导致 PacketTunnel 触及 50 MiB Jetsam | iOS 强制 Consumer 模式（零 `netstack`）+ 独立低内存 Mesh 窗口与 `uploadPacer` / `IdleConnectionKeeper` + iOS 默认关闭 `enable_dht`；上线前执行真机 `phys_footprint` 压测。 |
| **systemd 沙箱写盘拒绝** | `tsubasax-node.service` 默认 `ProtectSystem=strict`，启用 `-mesh` 后无法写 `map` 文件 | 仅在启用 `MeshDir` 时生成精确作用域的 `ReadWritePaths=<MeshDir>`，并在 `tsubasax-node doctor` 中增加目录可写与 `0700` 权限检查。 |
| **无外网出口的纯 Mesh 场景** | 用户仅希望通过 Mesh 访问家中 NAS 而不配置公网代理节点 | 允许 Profile 在未配置传统代理节点但启用了 Mesh 时正常启动 `sing-box`（路由默认直连，仅 `.internal` 与 Mesh 地址走 `tsubasa-mesh`）。 |

---

## 8. 分阶段实施路线（里程碑拆分）

建议按以下 4 个垂直里程碑依次落地与验收：

| 阶段 | 交付范围 | 核心验收门禁 |
| :--- | :--- | :--- |
| **M2.1：Core 插件底座与 Mesh 运行时（#32）** | `core/internal/registry` 中立钩子扩展；`core/outbound/tsubasa` 实现 `tsubasa-mesh` Endpoint（含桌面端 `FlowOutbound` Provider 双向回注）、`tsubasa-mesh` DNS Transport、`tsubasa-mesh-exit` Outbound、`/tsubasax/mesh/*` 控制 API；`core/profile/ssot.go` 编译集成；日志脱敏规则 | `!with_tsubasa` 隔离构建通过；端到端 Go 集成测试覆盖 `create -> invite -> join -> .internal 解析与 TCP/UDP 互访 -> Desktop Provider 入站回注 -> Mesh Exit 出站 -> share/revoke`；`with_low_memory` 内存基准测试通过 |
| **M2.2：服务端 Mesh 编排（#33）** | `server/` 新增 `MeshDir` / `MeshOut` 配置、`server.toml` 渲染、`systemd` 精确写路径授权、`tsubasax-node mesh` 子命令与 `doctor` 检查 | `server/` 全量 `-race` 单测、Linux 交叉构建及 `tsubasa-tun`（初验 `v313.05`，现已同步 `v313.33`）联调通过 |
| **M2.3：桌面端 UI（#34，macOS & Windows）** | macOS SwiftUI 与 Windows `gpui-kit` 新增 `Machines` 页面（建网、邀请/加入、节点延迟与中继拓扑、服务清单、24h 临时分享二维码与吊销、一键添加 Mesh 出口至策略组、桌面端 Provider 端口暴露开关） | 双端 `fmt`/`lint`/单元测试通过，联调真实 `tsubasax-core` |
| **M2.4：移动端 UI（#35，Android & iOS）** | Android Jetpack Compose 与 iOS SwiftUI 新增 `Machines` 页面（扫码加入、节点与分享列表、Mesh 出口切换，强制 Consumer 模式） | Android Gradle 全量检查通过；iOS 真机 PacketTunnel 稳态 RSS < 30 MiB / 峰值 < 40 MiB 验收通过 |

---

## 9. 产品与架构决策状态

1. **桌面端本机端口对外暴露（Desktop Provider 模式）**：**已确认（一期做到底）**。M2.1–M2.4 同步实现基于 `sing-box` `adapter.FlowOutbound` 的桌面端 Provider 模式，移动端保持 Consumer 模式以严守 50 MiB Jetsam 边界。
2. **纯 Mesh 无代理节点启动模式**：**已确认（允许）**。客户端在未配置传统公网代理节点但已启用 Mesh 时可直接启动，只接管 `.internal` 与 Mesh 子网流量，其余流量直连，首页需明确标识“仅组网（直连上网）”。
3. **DHT 寻址默认策略**：**已修订（分平台默认值，支持显式开关）**。初始设计为全端默认开启；在 `v313.33` 周期 iOS 50 MiB Jetsam 专项治理中，修订为桌面与 Android 未显式指定时默认 `true`、iOS 未显式指定时默认 `false`（用户显式开启仍保留生效，iOS 设置页补充内存与耗电提示）。
4. **GitHub Issues 管理与推进**：**已确认**。暂不提交第一阶段工作区改动，已创建总 RFC #31 与 M2.1–M2.4 子 Issue（#32–#35）并启动 M2.1 实现。
