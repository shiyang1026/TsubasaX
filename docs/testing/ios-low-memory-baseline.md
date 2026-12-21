# iOS NetworkExtension 低内存压测基线方案

- **适用范围**：`core/`、`liboro.xcframework` 及 Issue #13（iOS 客户端与 `PacketTunnelExtension`）
- **关联 Issue**：`allrealai/oro-proxy#16`（核心护栏）、`allrealai/oro-proxy#13`（iOS 客户端实现）
- **版本日期**：2026-12-21

## 1. 目标与量化验收门禁

iOS 系统对 `NEPacketTunnelProvider` 扩展进程施加 50 MiB 的 `ActiveHard` Jetsam 内存上限。本基线用于在真机与本地回归中量化验证 `liboro` 在加载 `.srs` 规则集、100+ Mbps 高吞吐、弱网重传与切网场景下的内存稳定性。

| 指标 | 采样口径 | 验收门禁 | 说明 |
| :--- | :--- | :--- | :--- |
| 稳态内存 | XNU `task_vm_info.phys_footprint`（Instruments `VM Tracker` / `liboro.ReadMemoryStats().ProcessFootprint`） | `< 30 MiB` | 加载完整 `geosite-cn`、`geoip-cn`、`geosite-ai` `.srs` 规则集并建立 `tsubasa` 会话后的 5 分钟空载与常规浏览稳态 |
| 100+ Mbps 持续吞吐峰值 | `phys_footprint` 1 秒采样最大值 | `< 40 MiB` | 单流及 8 流并发持续下行/上行 `>= 100 Mbps` 运行 5 分钟 |
| 内存压力自救回收 | 触发 `HandleMemoryPressure(MemoryPressureWarning)` 后 2 秒内 | `phys_footprint` 下降或维持安全余量 `>= 10 MiB` | `Warning` 级保持活跃业务连接不断开；`Critical` 级强制重置网络避免 Jetsam 强杀 |
| 弱网与切网稳定性 | 5% 丢包 + 20ms 抖动持续 5 分钟；Wi-Fi / 5G 连续切换 20 次 | 0 次 Jetsam OOM 崩溃，0 协程泄漏 | 切网后 30 秒内 `NumGoroutine` 与 `phys_footprint` 回落至基线 +2 MiB 以内 |
| 预派生 PSK 隔离 | 扩展进程传入未派生 `password` / `via_password` | 100% 在配置解析阶段显式报错 | 确保 64 MiB Argon2id KDF 仅在主 App 进程通过 `liboro.DeriveTsubasaPSK` 执行 |

## 2. iOS `phys_footprint` 内存构成与核心护栏配置

1. **进程内存记账口径**：
   - `phys_footprint` 由 XNU `task_info(TASK_VM_INFO)` 统计（[memory_darwin.go](https://github.com/sagernet/sing/blob/main/common/memory/memory_darwin.go)），计入 Go Heap 匿名脏页、Goroutine 栈、Go runtime 元数据、Cgo/Swift 对象及压缩内存。
   - Go 1.27 Darwin runtime（`runtime/mem_darwin.go`）在 `sysUnusedOS` 中调用 `madvise(..., MADV_FREE_REUSABLE)`，同步扣减 `task_info.phys_footprint`；需在系统内存警告或连接批量回收后通过 `liboro.FreeOSMemory()` / `HandleMemoryPressure` 立即触发，避免等待后台 scavenger 异步回收。
2. **默认低内存护栏参数**（`with_low_memory` 或 `C.IsIos` 构建自动生效）：
   - Go Runtime：`GOMAXPROCS = 2`、`GOMEMLIMIT = 32 MiB`（对应 50 MiB 硬限预留 18 MiB 非 Go 堆与突发余量）、`GOGC = 30`。
   - `outbound/tsubasa`：`StreamWindow = 512 KiB`（上限 `1 MiB`）、`ConnWindow = 2 MiB`（上限 `3 MiB`，将上游 `recvCap = 2*ConnWindow + 4 MiB` 收敛至 `8 MiB`）、`StreamSendBuffer = 256 KiB`（上限 `512 KiB`）、`Paths = 1`（规避 `multiWire` `16 MiB` 读队列）、`HARQ = false`（规避 `8 MiB` + `4096` 代保留）、`FECMaxGen = 8`（上限 `16`）、`ReorderDepth = 64`、`IdleTimeout = 30s`（上限 `60s`）；`packetOriginator` 按需惰性初始化，Streams BBR 路径零 gVisor 冗余栈分配。
   - 策略组探测与规则集：低内存探测并发度上限为 `2`，单节点探测完毕即回收未选中节点空闲会话；`.srs` 规则集下载、SHA-256 校验与 `ValidateSRS` 在主 App 进程完成并原子写入 App Group 共享目录，扩展进程仅执行本地只读加载。
   - `profile.Build(PlatformIOS)`：默认 `TUN.Stack = "gvisor"`、`TUN.MTU = 4064`、`dns.cache_capacity = 1024`、`cache_file.store_fakeip = true`，并自动启用 `sing-box` `oom-killer` 服务（`memory_limit = 50MB`, `safety_margin = 8MB`）。

## 3. 测试环境与网络拓扑

### 3.1 真机与服务端环境（Issue #13 执行）

- **测试设备**：至少覆盖 1 台低内存机型（4 GB RAM，如 iPhone 13 / SE 3）与 1 台主力机型（6–8 GB RAM，如 iPhone 15 Pro / 16 Pro），系统版本 iOS 17+。
- **构建产物**：使用 `go run ./cmd/build-liboro -target ios` 生成 Release 模式 `liboro.xcframework`（包含 `with_low_memory` 标签，剥离调试符号 `-s -w`）。
- **测试服务端**：局域网千兆或公网高带宽 Linux 主机运行 `tsubasa` 服务端（开启 `Streams = true`），同网段部署 `iperf3`（TCP/UDP）与 HTTP 大文件下载源（2 GiB 随机文件），通过 Linux `tc netem` 注入可控丢包与抖动。

### 3.2 拓扑结构

```text
iOS Device (PacketTunnelExtension: liboro + utun MTU 4064)
    |
    | Wi-Fi 6 / 5G (可选 tc netem 丢包/抖动注入)
    v
Linux Test Node (tsubasa server + iperf3 / nginx 2GiB payload)
```

## 4. 压测场景矩阵

| 场景编号 | 场景名称 | 配置变量 | 持续时间 / 负载 | 重点观测项 |
| :--- | :--- | :--- | :--- | :--- |
| S-01 | 冷启动与规则集稳态 | `gvisor` 栈 + 全量 `geosite-cn`/`geoip-cn`/`geosite-ai` `.srs` + `store_fakeip=true` | 5 分钟空载 + 200 次混合域名 DNS/HTTPS 访问 | 启动峰值、稳态 `phys_footprint`、`.srs` 加载后回落时间 |
| S-02 | 100+ Mbps 单流与多流吞吐 | `gvisor` 栈，对比 `32MiB/GC=30` 与 `40MiB/GC=50` | `iperf3 -P 1` 与 `-P 8` 双向各 5 分钟，目标吞吐 `>= 100 Mbps` | 吞吐速率、峰值 `phys_footprint`、`gc_cpu_pct`、CPU 占用 |
| S-03 | TUN 栈对照评估 | `gvisor` vs `system`（仅在 `includeAllNetworks=false` 下对照 `system`；`mixed` 内存开销最高不纳入 iOS 默认） | 同 S-02 负载 + 1000 次短连接并发冲击 | `phys_footprint` 峰值差、吞吐差、短连接回收后 NAT 表残留 |
| S-04 | 弱网丢包与重传压测 | 服务端 `tc netem loss 5% delay 40ms 10ms` | 持续大文件下载 + UDP 语音/QUIC 模拟 5 分钟 | Stripe 修复率、`phys_footprint` 是否随重传持续爬升 |
| S-05 | 多节点并发探测风暴 | 配置 20 个预派生 PSK `tsubasa` 节点，触发全量 URLTest | 连续触发 5 轮手动测速 + 自动定时测速 | 峰值并发连接数、测速前后内存增幅与 10 秒内回落值 |
| S-06 | 内存压力自救与切网恢复 | 通过 App Group 控制指令或 Xcode Simulate Memory Warning 注入 `Warning`/`Critical`；Wi-Fi 与 5G 切换 20 次 | 传输中触发压力信号与切网 | `Warning` 级零断连回收幅度；`Critical` 级防 Jetsam 生效；切网后协程数回落 |

## 5. 指标采集方法与工具链

1. **Xcode Instruments（真机权威口径）**：
   - Attach 到 `PacketTunnelExtension` 进程，启用 `Allocations` + `VM Tracker` + `Time Profiler`。
   - 开启 `VM Tracker` 1 秒自动快照，导出 `Dirty Size`、`Swapped Size` 与 `Footprint` 时间序列。
   - 检查设备上 `Settings -> Privacy & Security -> Analytics & Improvements -> Analytics Data` 是否出现 `JetsamEvent-*.ips` 崩溃日志。
2. **进程内遥测采样（`liboro` 导出接口）**：
   - 在 Swift `PacketTunnelProvider` 中以 1 秒周期调用 `LiboroReadMemoryStats()`，通过 `os.Logger` 输出结构化指标：`process_footprint`、`available_memory`、`heap_alloc`、`heap_inuse`、`heap_live = heap_sys - heap_released`、`num_goroutine`、`gomaxprocs`。
   - 在 Swift 侧通过 `DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])` 分别回调 `service.handleMemoryPressure(LiboroMemoryPressureWarning)` 与 `service.handleMemoryPressure(LiboroMemoryPressureCritical)`，记录回调前后 `process_footprint` 差值。
3. **本地 Go 自动化基准命令**（无需真机即可在开发机与 CI 执行回归）：

```bash
cd core
go test -run=^$ -bench="BenchmarkTsubasaStreamsThroughputLowMem" -benchtime=5s \
  -tags "with_gvisor,with_quic,with_wireguard,with_clash_api,with_tsubasa,with_low_memory,http2legacy,badlinkname,tfogo_checklinkname0" \
  -ldflags "-checklinkname=0" ./outbound/tsubasa

go test -run=^$ -bench="BenchmarkMemoryPressureRecovery" -benchtime=3s \
  -tags "with_gvisor,with_quic,with_wireguard,with_clash_api,with_tsubasa,with_low_memory,http2legacy,badlinkname,tfogo_checklinkname0" \
  -ldflags "-checklinkname=0" ./liboro
```

## 6. 本地环回基准实测基线（参考数据）

测试环境：Windows x64（Intel Core i5-14600K），Go 1.27.5，`-tags with_low_memory,with_tsubasa`，本地 UDP 环回 `tsubasa` Streams BBR 全双工持续流（256 KiB/chunk，同时包含客户端与服务端两套状态在同进程内的总堆开销）。

| 配置档位 | 吞吐（Mbps） | `peak_heap_inuse` | `peak_heap_live` (`HeapSys - HeapReleased`) | GC CPU 占比 | GC 次数（3s） |
| :--- | :---: | :---: | :---: | :---: | :---: |
| `lowmem_32MiB_gc30_p2`（iOS 默认） | `650.5` | `6.23 MiB` | `7.29 MiB` | `15.39%` | `2430` |
| `lowmem_40MiB_gc50_p2`（对照） | `772.2` | `8.06 MiB` | `8.36 MiB` | `12.67%` | `1524` |
| `default_unbounded`（桌面对照，8/32/8 MiB 窗口） | `687.4` | `9.77 MiB` | `12.97 MiB` | `3.83%` | `746` |

- `BenchmarkMemoryPressureRecovery`：单次 `MemoryPressureWarning` 回收平均耗时 `3.82 ms`，向操作系统归还堆内存 `14.28 MiB`。
- 实测结论：`lowmem_32MiB_gc30_p2` 在 `650+ Mbps` 持续全双工负载下，将进程总活跃堆峰值较桌面默认压低 `43.8%`（`12.97 MiB -> 7.29 MiB`），且 GC CPU 占比维持在 `15.4%` 以内，为 iOS 真机叠加 `.srs` 规则集、TUN gVisor 栈与二进制基线留出充足的 40 MiB 峰值余量。

## 7. 回归异常排查清单

- **启动即 OOM**：核查配置 JSON 中是否混入明文 `password`/`via_password`，或扩展进程内是否误调用了 `ruleset.Manager.UpdateAll`（规则集更新必须置于主 App 进程）。
- **高吞吐下 `phys_footprint` 持续攀升不回落**：核查 `liboro.Setup` 是否在 `NewService` 前调用；检查 `ReadMemoryStats()` 中 `HeapIdle - HeapReleased` 是否偏高（确认内存压力源是否触发 `FreeOSMemory`）；核查 `OutboundTelemetry` 中 `len(Paths)` 是否为 `1`、`HARQEnabled` 是否为 `false`。
- **测速后内存突增**：检查自定义策略组是否绕过 `core/internal/group` 并发上限，以及非活跃 `tsubasa` 节点在测速后 `Quiesced` 是否及时变为 `true`。
- **切网后连接与内存泄漏**：确认 Swift 侧网络路径回调已触发 `UpdateDefaultInterface`，并在长时间后台切换时配合调用 `CloseIdleConnections()` 与 `FreeOSMemory()`。
