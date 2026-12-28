# iOS 平台开发流程与工程化规范

本规范用于指导 `tsubasax` iOS 客户端的全链路研发，涵盖 UI/UX 体验重塑、设计系统演进、工具链与测试金字塔、SwiftUI 与 Swift 6 工程实现、性能与能耗治理、iOS 平台特有机制（`NetworkExtension`、生命周期、隐私清单、iPadOS 适配与合规）以及多形态与真机验收。

文档结构遵循 [Diátaxis](https://diataxis.fr/)（How-To 流程 + Reference 基线与工具链 + Definition of Done 验收清单），配合根 [AGENTS.md](../../AGENTS.md) 渐进式披露索引（参考 [AGENTS.md 规范](https://agents.md/)），作为后续 Android、macOS、Windows 平台流程文档的统一结构模板。全局通用规则（Git 约束、三层架构总则、独立 Subagent Code Review 与开源许可隔离原则）以根 [AGENTS.md](../../AGENTS.md) 为单一事实源，本文档仅定义 iOS 专属映射与可执行细则。

---

## 1. 平台基线、模块边界与工具链蓝图

### 1.1 运行与模块基线

- **语言与框架**：Swift 6.0（编译期数据竞争安全）、SwiftUI、`Observation`（`@Observable`）、`NetworkExtension`（`NEPacketTunnelProvider`）、`OSLog`。
- **部署目标**：最低 iOS 17.0，通用支持 iPhone 与 iPad（`TARGETED_DEVICE_FAMILY: "1,2"`，默认本地化 `zh-Hans`，见 [apple/project.yml](../../apple/project.yml) 与 [apple/Package.swift](../../apple/Package.swift)）。
- **模块映射到三层架构**：
  - **Proxy Core**：`core/dist/libtsubasax.xcframework`（由 `make core/build-ios` 生成），承载线协议、路由分流与流量统计。
  - **Platform Helper**：`apple/Apps/PacketTunnelExtension/` + SwiftPM 模块 `TsubasaXCoreBridge`，负责系统 TUN 隧道、内存压力回收、休眠唤醒与 App Group IPC，严禁承载 UI 逻辑。
  - **UI 与共享层**：`apple/Apps/iOS/` + SwiftPM 模块 `TsubasaXDesignSystem`、`TsubasaXShared`（模型、IPC 协议、原子存储、Keychain、路由规划、滚动日志与诊断），严禁实现线协议或路由判定逻辑。

### 1.2 iOS 工程化工具链与单一事实源

工具版本号统一以 [.github/workflows/ci.yml](../../.github/workflows/ci.yml)（PR/Push 日常门禁 `core-mobile-ios` Job）与 [.github/workflows/build-ios.yml](../../.github/workflows/build-ios.yml) 为单一事实源；开发者本机 `XcodeGen`、`SwiftFormat`、`SwiftLint` 与 `gomobile` 须与 CI 声明版本保持一致（后续引入工具版本管理器时可辅以 `Mintfile` / `Brewfile` 锁定），防止本地与 CI 行为漂移。

| 类别 | 选用工具 | 仓库入口 | 工程职责与注意事项 |
|---|---|---|---|
| **工程生成** | XcodeGen | [apple/project.yml](../../apple/project.yml) / `make apple/gen` | 声明式生成 `apple/TsubasaX.xcodeproj`，工程文件作为构建产物不入库，消除合并冲突 |
| **模块化与依赖** | SwiftPM (`6.0`) | [apple/Package.swift](../../apple/Package.swift) | 拆分纯逻辑与设计系统为独立本地包，支持脱离 Xcode GUI 运行宿主侧单元测试 |
| **Go-Swift 桥接** | `gomobile` | `make core/build-ios` | 输出含真机与模拟器架构的 `core/dist/libtsubasax.xcframework`，商业分发路径支持 `without_tsubasa` 裁剪 |
| **代码格式化** | SwiftFormat | [apple/.swiftformat](../../apple/.swiftformat) / `make apple/fmt` | 独占全部纯排版规则（4 空格缩进、120 列折行、去除冗余 `self`） |
| **静态分析** | SwiftLint (`--strict`) | [apple/.swiftlint.yml](../../apple/.swiftlint.yml) / `make apple/lint` | 关闭与 SwiftFormat 重叠的排版规则，拦截 `force_cast`/`force_try`/`force_unwrapping`（均 `error`），约束行宽 `120/160`、函数体 `80/120` 行、文件 `500/800` 行、圈复杂度 `15/25` |
| **单元测试与 UI/性能测试** | XCTest / Swift Testing | `make apple/test`（`TsubasaXSharedTests`） | 现有 `TsubasaXSharedTests` 基于 `XCTest`；新增纯 Swift 单元测试优先采用 [Swift Testing](https://developer.apple.com/documentation/testing)，UI 自动化（`XCUITest`）与性能基线（`XCTMetric`）继续使用 `XCTest`。注意 `make apple/test` 运行于 macOS 宿主，不覆盖 `Apps/iOS` 与 `PacketTunnelExtension` |
| **动态诊断与剖析** | Instruments (`xctrace`)、TSan、Main Thread Checker、Accessibility Inspector | Xcode Scheme Diagnostics / Instruments 模板 | 量化定位 >500 微秒 SwiftUI `body`、>250 ms 主线程 Hang、脏内存增长、FFI/`@unchecked Sendable` 数据竞争与无障碍缺陷 |
| **弱网与环境模拟** | Network Link Conditioner、`xcrun simctl` | Xcode Additional Tools / 命令行 | 模拟 3G、高丢包与断网场景验证超时重连；命令行切换模拟器浅/深色并批量截图 |
| **日志、崩溃与生产遥测** | `OSLog`、`TsubasaXRollingLogStore`、dSYM 归档、MetricKit | [TsubasaXLogging.swift](../../apple/Sources/TsubasaXShared/Logging/TsubasaXLogging.swift) | 遵循 [Apple OSLog](https://developer.apple.com/documentation/os/logging) 隐私注解与脱敏落盘；Release 归档保留 dSYM 支持崩溃符号化；线上版本可按需接入 [MetricKit](https://developer.apple.com/documentation/metrickit) |
| **真机调试与分发** | `xcrun devicectl`、`gh` + `ideviceinstaller`、GitHub Actions | `make apple/run` / [build-ios.yml](../../.github/workflows/build-ios.yml) | 调试期用 `devicectl` 直装拉起；真机高频迭代用 CI `ad-hoc` Release `.ipa`；发布走 `app-store` 上传 TestFlight |

---

## 2. Skill 组合与职责边界

采用职责正交的精简 Skill 组合，避免叠加同类 Skill 引发规则冲突（跨项目通用编排入口为全局 Skill `ios-development-workflow`）：

| 阶段 | 主力 Skill / 插件 | 承担职责 |
|---|---|---|
| 竞品与交互模式调研 | Mobbin | 检索真实线上高口碑 iOS 工具、网络与监控应用的页面架构、反馈与引导模式 |
| UX 收敛与去模板化 | `impeccable` | 信息层级收敛（`shape` / `distill`）、文案人类化（`clarify`）、原生审计与抛光（`critique` / `audit` / `polish`，调用内置 `ios.md` 与 `audit.native.md`） |
| Apple HIG 细则审查 | `apple-design-skill` | 对照 Apple HIG 原文审查导航、Sheet、触感反馈、深色层级、iPadOS 布局、Widget、Liquid Glass 与审核边界 |
| SwiftUI 实现与性能 | `swiftui-expert-skill` | 视图失效边界、`@Observable` 订阅、`ForEach` 稳定身份、`#available` 适配与 `xctrace` 性能分析 |
| Swift 6 并发与新特性 | `swift-concurrency-expert`、`swiftui-liquid-glass` | Swift 6.0 actor 隔离与 `Sendable` 修复；iOS 26 液态玻璃原生修饰符顺序、容器分组与 iOS 17/18 降级 |
| 微交互数值参考 | `kubai-design-tips` | 仅借鉴微交互原则（变化数字防晃动、加载/空态/错误态防闪烁、中文排版截断），代码层遵循原生 SwiftUI |

---

## 3. 全链路五阶段交付流程

### 阶段 1：产品需求、全生命周期对齐与竞品调研

- **输入**：GitHub Issue 需求、现有代码现状与交互痛点。
- **执行动作**：
  1. 编码前与用户对齐产品功能范围及全生命周期行为：安装与首次引导（Onboarding）、VPN 权限申请与拒绝恢复路径、前后台切换与网络切换（Wi-Fi / 蜂窝）、扩展异常退出与崩溃熔断提示、配置变更待生效提示、版本升级配置迁移及数据彻底清理。
  2. 使用 **Mobbin** 检索一线 iOS 工具/网络应用，确定首页焦点、核心操作路径与次级诊断收纳策略。
  3. 涉及上游协议、Apple 框架行为或系统限制时，核查 Apple 官方文档、本仓库源码或真机实测。
- **门禁**：产品交互重构、架构改动或新增第三方依赖须先经用户确认。

### 阶段 2：信息架构重塑与设计系统演进

- **输入**：确认后的需求、生命周期约束与标杆参考。
- **执行动作**：
  1. 使用 `impeccable`（`shape` / `distill` / `clarify`）收敛信息架构：避免在主屏堆叠多条并列警告条或“系统设置页”表单，按严重度收口为单一状态位，将内部工程术语改写为直白中文表达。
  2. 结合 `apple-design-skill` 演进 `TsubasaXDesignSystem`（[TsubasaXTheme.swift](../../apple/Sources/TsubasaXDesignSystem/Theme/TsubasaXTheme.swift)），基于已有 TsubasaX Gold 品牌色统一表面层级、圆角比例、Dynamic Type 字阶、等宽数字、SF Symbols 语义、浅/深色对比度与 iPadOS 宽屏规则。
- **产出**：页面结构与状态收口方案、`TsubasaXDesignSystem` Token 与组件规范。

### 阶段 3：SwiftUI 工程架构与 Swift 6 原生实现

- **输入**：确认后的交互方案与设计系统规范。
- **执行动作**：
  1. **逻辑下沉与可测性**：由于 `make apple/test` 仅覆盖 SwiftPM 包，状态转换、配置编解码、路由规划、文案格式化与 Schema 迁移等纯逻辑须优先沉淀在 `TsubasaXShared`，保持 `Apps/iOS` 视图层极薄。
  2. **SwiftUI 视图边界（`swiftui-expert-skill`）**：将每个 `View` 视为独立失效边界，仅传递视图实际读取的数据（参考 [WWDC21 10022](https://developer.apple.com/videos/play/wwdc2021/10022/)、[WWDC23 10160](https://developer.apple.com/videos/play/wwdc2023/10160/)）；实时速率图、连接计数与日志流下沉至最小子视图；动态 `ForEach` 必须使用稳定 `Identifiable` 标识，避免数组下标 `id`、`AnyView` 及高频 `.id(UUID())`；`body` 保持纯计算与轻量，禁止在 `body` 内做解码、正则、格式化器反复初始化或同步 I/O。
  3. **Swift 6 并发安全（`swift-concurrency-expert`）**：遵循 [Swift.org Migrating to Swift 6](https://www.swift.org/migration/documentation/migrationguide/)，显式划分 `@MainActor` 与后台执行域，跨隔离边界数据满足 `Sendable`；主线程禁止同步磁盘 I/O、诊断打包或阻塞 IPC。
  4. **跨版本渐进增强（`swiftui-liquid-glass`）**：以 iOS 17.0 为完整可用基线；iOS 26+ 液态玻璃等特性通过 `#available` 守卫、`GlassEffectContainer` 分组与旧系统语义材质降级落地，不覆写系统导航栏滚动边缘效果。
- **产出**：通过静态检查的 Swift 代码、配套契约/迁移单元测试及更新后的隐私清单（如有新 API 依赖）。

### 阶段 4：性能、内存、能耗与平台特有机制治理

- **输入**：功能完备的 iOS 应用与 `PacketTunnelExtension`。
- **执行动作**：
  1. **启动与渲染量化剖析**：使用 Instruments（App Launch / SwiftUI / Time Profiler / Hangs）对照 Apple 官方指标逐项排查：冷启动首帧 **< 400 ms**、SwiftUI `body` 评估 **< 500 微秒**、主线程无 **> 250 ms** Hang、动画满足 **16.67 ms**（60Hz）/ **8.33 ms**（120Hz）帧预算。
  2. **动态并发检查**：在 Xcode Diagnostics 启用 **Thread Sanitizer（TSan）** 与 **Main Thread Checker**，重点核查 `libtsubasax.xcframework` FFI、`NSLock` 与 `@unchecked Sendable` 边界（参考 [Apple 早期诊断指南](https://developer.apple.com/documentation/xcode/diagnosing-memory-thread-and-crash-issues-early)）。
  3. **扩展内存与休眠治理**：用 Instruments Allocations / Leaks 监测 `.appex` 脏内存增长，验证启动回收、内存压力分级回调、崩溃循环熔断、`sleep()` RRC Idle 节能与 `wake()` 网络路径恢复。
  4. **弱网与持久化兼容测试**：使用 **Network Link Conditioner**（3G / Very Bad Network / 100% Loss）验证超时、降级与重连；验证旧版配置 Schema 平滑升级及冷启动防状态闪现。
- **产出**：性能指标、并发安全、扩展内存与弱网恢复达标的运行态构建。

### 阶段 5：本地门禁、多形态验收、真机实测与独立评审

- **输入**：通过阶段 4 治理的完整变更。
- **执行动作**：
  1. 本地按顺序执行全链路门禁（`core/dist/libtsubasax.xcframework` 缺失或 `core/` 有变更时先构建核心框架）：`Format -> Lint -> 单元测试 -> XcodeGen + iOS 构建`。
  2. 在模拟器完成浅色/深色、大号 Dynamic Type、Reduce Motion、iPhone 与 iPad（含分屏窗口尺寸）截图，配合 **Xcode Accessibility Inspector** 审计 VoiceOver 焦点与色彩无障碍；调用 `impeccable`（`critique` / `audit` / `polish`）与 `apple-design-skill` 逐屏复核，参考 `kubai-design-tips` 消除数字抖动、切换闪烁与空态瑕疵。核心组件稳定后可按需引入固定设备/字号/配色下的 Snapshot Testing 或关键路径 `XCUITest` 防视觉退化。
  3. 通过 USB 真机执行 Release 签名验证（`build-ios.yml` `ad-hoc` + `ideviceinstaller`，或调试期 `make apple/run`），实测触感、手势、内存曲线、温升、锁屏休眠唤醒与蜂窝/Wi-Fi 切换，核验 Release 产物包含 dSYM 以支持崩溃符号化。
  4. 按根 [AGENTS.md](../../AGENTS.md) 要求启动独立 Subagent 执行 Code Review，修复全部 P0/P1 缺陷后复跑全量测试与 CI（含 `ci.yml`）。
  5. 发布收口前核对 [App Store Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)、[TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers)、两份 `PrivacyInfo.xcprivacy` 以及商业分发许可选项（`without_tsubasa`），触发 `build-ios.yml` `app-store` 模式上传 TestFlight。

---

## 4. iOS UI/UX、无障碍、本地化与 iPadOS 准则

依据 [Apple Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/) 与 [Apple 无障碍测试指南](https://developer.apple.com/documentation/accessibility/performing-accessibility-testing-for-your-app)：

- **克制的信息层级**：主屏围绕“当前连接状态 + 一键操作 + 核心出口”建立单一焦点；多条并发异常按优先级收口为单一状态位，禁止并列堆叠多条 Banner 或将主屏做成“系统设置页”表单。
- **原生导航与手势**：使用 `NavigationStack`、`TabView`、系统 Sheet（`presentationDetents` + 拖拽指示器）与系统确认弹窗；完整保留左边缘右滑返回手势；所有可点控区域满足最低 `44×44 pt`。
- **排版与实时数字稳定**：采用系统语义字阶（Dynamic Type，最小 `11 pt`），最大无障碍字号下无截断；速率、延迟、流量、时长等高频变化数值必须使用 `.monospacedDigit()` 防布局晃动。
- **色彩、材质与无色彩区分**：除品牌色（TsubasaX Gold）与语义状态色外统一使用系统语义色；连接状态与延迟分级严禁仅靠颜色区分，必须配合形状图标或文本标签（Differentiate Without Color）；兼容浅/深色、Reduce Transparency 与 Increase Contrast；半透明层使用系统材质或 iOS 26 原生 Liquid Glass。
- **VoiceOver 与无障碍审计**：复合卡片与状态行通过 `accessibilityElement(children: .combine)`、`accessibilityLabel` 与 `accessibilityValue` 组织自然朗读顺序，装饰图标标记 `.accessibilityHidden(true)`，并使用 Accessibility Inspector 校验。
- **动效与触觉反馈**：动效服务于空间层级与状态因果，遵守 `accessibilityReduceMotion` 降级为淡入淡出；连接建立、节点切换、异常阻断等关键动作配合 `.sensoryFeedback`。
- **本地化管理**：默认语言 `zh-Hans`，用户可见文案统一收敛管理（后续多语言演进采用 [String Catalogs (`.xcstrings`)](https://developer.apple.com/documentation/xcode/localizing-and-varying-text-with-a-string-catalog)），检验长文案膨胀截断并避免向普通用户透出内部错误码或协议字段。
- **iPadOS 宽屏与多窗口适配**：因 Target 通用支持 iPad，界面须响应 `horizontalSizeClass` 与 Split View / Slide Over 窗口动态尺寸变化，宽屏合理使用 `NavigationSplitView` 或内容最大宽度约束，避免将单列手机列表全屏拉伸。

---

## 5. 工程、性能与平台特有红线（含本仓库实测基线）

### 5.1 Apple 核心性能量化目标

- **冷启动首帧**：**< 400 ms**（参考 [Reducing your app's launch time](https://developer.apple.com/documentation/xcode/reducing-your-app-s-launch-time)）。
- **主线程响应**：无 **> 250 ms** 的主线程 Hang（参考 [Understanding hangs in your app](https://developer.apple.com/documentation/xcode/understanding-hangs-in-your-app)）。
- **SwiftUI 渲染与帧预算**：单个视图 `body` 评估控制在 **< 500 微秒**（参考 [Understanding and improving SwiftUI performance](https://developer.apple.com/documentation/xcode/understanding-and-improving-swiftui-performance)）；动画满足 **16.67 ms**（60Hz）与 **8.33 ms**（ProMotion 120Hz，参考 [Tech Talk 10855](https://developer.apple.com/videos/play/tech-talks/10855/)）。

### 5.2 `NEPacketTunnelProvider` 内存与稳定性红线

Apple 的 [NEPacketTunnelProvider](https://developer.apple.com/documentation/networkextension/nepackettunnelprovider) 运行于严格受限的 Jetsam 沙盒（越界触发 `EXC_RESOURCE` / `RESOURCE_TYPE_MEMORY` 强杀），官方未将具体字节数写为永久契约，实际限额随硬件与系统版本浮动；iOS 15 起社区真机实测与 Apple Developer Forums（DTS）确认其运行水位约为 `50 MiB`（更早系统约 `15 MiB`）。本仓库在 [TsubasaXConstants.swift](../../apple/Sources/TsubasaXShared/Constants/TsubasaXConstants.swift) 与 [PacketTunnelProvider.swift](../../apple/Apps/PacketTunnelExtension/PacketTunnelProvider.swift) 中按此设定工程红线：

- **内存水位**：硬限预算 `50 MiB`（安全余量 `8 MiB`，对应 `42 MiB` `oom-killer` 熔断，[core/profile/ssot.go](../../core/profile/ssot.go) `DefaultOOMSafetyMarginMB = 8` 与 [TsubasaXConstants.swift](../../apple/Sources/TsubasaXShared/Constants/TsubasaXConstants.swift) `extensionMemorySafetyMarginMiB = 8` 保持一致）、告警水位 `32 MiB`、临界回收水位 `36 MiB`；默认 TUN 协议栈在非 `includeAllNetworks` 场景下使用内核 `system` 栈（TCP 留在 XNU 内核且不实例化 gVisor，仅 `includeAllNetworks = true` 时回退 `gvisor`）；Go 运行时低内存配置为 `GOMEMLIMIT = 32 MiB`、`GOGC = 50`、`GOMAXPROCS = 2`（[core/libtsubasax/setup.go](../../core/libtsubasax/setup.go)），iOS 构建通过前置 `PATH` 的 `go` 包装脚本向 `go build` 显式注入 `-overlay` 启用 ARM64 硬件 AES/PMULL/SHA 指令（[core/cmd/build-libtsubasax/main.go](../../core/cmd/build-libtsubasax/main.go)）；`uploadPacer` 水位为 `34 / 38 / 41 MiB`（`8 MiB` 标称预算，`0.50x / 0.15x` 限速与 `5s / 3s` 回收冷却），系统 `dispatch_source` 压力信号在实测 `phys_footprint` 低于对应水位时跳过重型回收且临界冷却 `5s`。启动并释放 `.srs` 解码瞬态页后、探活启动前主动执行 `ReclaimOSMemory(0)`，目标稳态回落至 `30 MiB`（含 Mesh 与多节点场景 `< 32 MiB`、峰值 `< 40 MiB`）以下。
- **数据面与存储治理**：移动端构建标签（[core/cmd/build-libtsubasax/main.go](../../core/cmd/build-libtsubasax/main.go) `mobileBuildTags`）移除未使用的 `with_wireguard`；低内存模式收敛单连接窗口（`ConnWindow = 3 MiB`、`StreamWindow = 1.5 MiB`，显式上限 `4 MiB / 2 MiB`，`paths = 1`、`also = 0`、禁用 `hop`）与 Mesh 窗口（`ConnWindow = 1 MiB`、`StreamWindow = 512 KiB`、`StreamSendBuffer = 32 KiB`，iOS 默认 `enable_dht = false`），接入 `uploadPacer` 与进程级单并发全局探活；隧道启动前由 [ExtensionCacheMaintenance.swift](../../apple/Sources/TsubasaXShared/Storage/ExtensionCacheMaintenance.swift) 检测 `cache.db`（含 `-wal`/`-shm`/`.lock`）超过 `8 MiB`（`maxExtensionCacheDBBytes`）时自动重置，并在 `tunnel_started` 与 `memory_pressure_reclaim` 日志记录 `cache_db` 与 `rulesets/` 体积；主 App 经 [NodePSKDerivationPlanner.swift](../../apple/Sources/TsubasaXShared/Profile/NodePSKDerivationPlanner.swift) 统一预派生 `password` 与 `viaPassword` 的 `64 MiB` Argon2id PSK。
- **压力监听与熔断**：常驻 `DispatchSourceMemoryPressure` 分级回收（扩展侧同步释放 Mesh 远端 HTTP 连接池与空闲 Mesh 出口，Core 侧 `ReadMemoryStats` 经无 STW 的 `runtime/metrics` 采样）；每次隧道启动经 `stateCoordinator.evaluateAndMarkExtensionStart()` 检测短时间连续异常退出，触发熔断时终止自动重试并向主 App 暴露明确恢复引导。

### 5.3 并发、队列隔离与能耗红线

- **扩展双队列隔离**：`controlQueue`（串行）专责 `startTunnel`、`stopTunnel`、`sleep`、`wake`；`ipcQueue`（并发）专责 `handleAppMessage`，防止慢 URL 测速或查询阻塞隧道关闭与内存回收；扩展内共享状态统一受 `stateLock` 保护。
- **休眠节能与路径切换**：`sleep(completionHandler:)` 必须停掉内存采样定时器、关闭空闲会话、归还 OS 内存并刷盘尾部日志，让蜂窝基带进入 RRC Idle；`wake()` 恢复采样、刷新底层路径并按需 `resetNetwork()`；Wi-Fi/蜂窝切换由 `NetworkPathTransitionPlanner` 与 `PlatformInterfaceAdapter` 协同平滑过渡。
- **前后台轮询节流**：主 App `AppState`（`@MainActor @Observable`）监听场景前后台状态（`isForeground`），退入后台立即停掉高频遥测与日志轮询；退入后台保存配置时使用 `UIBackgroundTaskIdentifier` 保护落盘；远端下载通过 `BoundedHTTPDownloader` 限制体积与超时。

### 5.4 状态一致性、Schema 兼容、安全与隐私合规红线

- **冷启动防状态闪现**：应用启动时必须等待 `NETunnelProviderManager.loadAllFromPreferences()` 返回真实系统状态后再标记已连接，禁止仅凭 App Group 残留快照闪现活跃态。
- **原子持久化与 Schema 向后兼容**：配置与共享快照经 `AtomicFileStore` 原子写入，主配置维护 `lastGood` 回退副本；演进 `AppConfig`、规则集元数据或 Keychain 结构时须保持向后兼容解码，缺失字段提供安全缺省值，并在 `TsubasaXSharedTests` 固化历史样本回归测试。
- **凭据、日志脱敏与磁盘配额**：敏感凭据存 `TsubasaXKeychainStore`；日志经 `OSLog`（[TsubasaXLogging.swift](../../apple/Sources/TsubasaXShared/Logging/TsubasaXLogging.swift)）与 `TsubasaXRollingLogStore` 输出，严禁明文记录凭据、Token 或未脱敏 URI；磁盘配额为滚动日志总上限 `50 MiB`（`10 MiB × 5` 段、保留 `7` 天）、规则集缓存 `32 MiB`、诊断包 `20 MiB`。
- **隐私清单（`PrivacyInfo.xcprivacy`）**：主应用（[iOS PrivacyInfo.xcprivacy](../../apple/Apps/iOS/Resources/PrivacyInfo.xcprivacy)）与扩展（[Extension PrivacyInfo.xcprivacy](../../apple/Apps/PacketTunnelExtension/Resources/PrivacyInfo.xcprivacy)）各自独立维护。凡新增或变更涉及 Required Reason API（`UserDefaults`、`FileTimestamp`、`SystemBootTime`、`DiskSpace`、`ActiveKeyboards`）的代码或第三方框架，必须同步核查并声明对应原因码（第三方 SDK 须携带自身独立清单），避免触发 **ITMS-91053**（参考 [Describing use of required reason API](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)）。
- **崩溃符号化与发布合规**：Release / Ad-Hoc / App Store 构建须保留 `DWARF with dSYM File` 归档以支持崩溃符号化（参考 [Acquiring crash reports and diagnostic logs](https://developer.apple.com/documentation/xcode/acquiring-crash-reports-and-diagnostic-logs)）；PacketTunnel 用途符合 [TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers) 与 [App Store Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)；商业分发路径核查 `without_tsubasa` 开关（许可规则见根 [AGENTS.md](../../AGENTS.md)）。

---

## 6. 本地构建、模拟器与真机验收清单（Definition of Done）

### 6.1 本地快速失败命令顺序

当工作区尚无 `core/dist/libtsubasax.xcframework`（首次拉取或执行过 `clean`）或修改了 `core/` Go 数据面时，先构建核心框架：

```bash
make core/build-ios
```

随后在 macOS 主机按顺序执行 Apple 端本地门禁（定义见 [Makefile](../../Makefile)）：

```bash
make apple/fmt-check   # 自动格式化使用 make apple/fmt
make apple/lint        # swiftlint lint --strict
make apple/test        # swift test --package-path apple（宿主侧 TsubasaXSharedTests）
make apple/build       # xcodegen + xcodebuild（编译 iOS Simulator 主应用与 PacketTunnelExtension）
```

### 6.2 模拟器多形态与无障碍验收

```bash
xcrun simctl list devices booted
xcrun simctl ui <UDID> appearance light
xcrun simctl io <UDID> screenshot /tmp/tsubasax-light.png
xcrun simctl ui <UDID> appearance dark
xcrun simctl io <UDID> screenshot /tmp/tsubasax-dark.png
```

在 iPhone 与 iPad 模拟器上均需核查浅色/深色模式、大号 Dynamic Type、Reduce Motion、Split View 窗口缩放以及 Accessibility Inspector 审计。

### 6.3 真机高频迭代与发布路径

- **本地 USB 调试安装**：
  ```bash
  xcrun devicectl list devices
  make apple/build IOS_DEST='generic/platform=iOS'
  make apple/run DEVICE=<DEVICE_ID>
  ```
- **Release 签名真机高频验证**：触发 [build-ios.yml](../../.github/workflows/build-ios.yml) `ad-hoc` 模式产出 Release 签名 `.ipa`，经 `gh run download` 下载并使用 `ideviceinstaller` 直装到 USB 真机，配合 Network Link Conditioner 实测冷启动耗时、扩展内存、电池温升、锁屏休眠唤醒、Wi-Fi/蜂窝切换与真实触感。
- **TestFlight 收口发布**：功能、UI 质感与性能均收口后，触发 `build-ios.yml` 的 `app-store` 模式（或推送 `ios-v*` Tag）上传 TestFlight。

### 6.4 交付前核查表

- [ ] 通过 `make apple/fmt-check`、`make apple/lint`、`make apple/test` 与 `make apple/build`（且日常变更同步通过 `ci.yml` `core-mobile-ios` 检查）
- [ ] 新增或修改的解析、状态机、路由规划、配置 Schema 迁移与故障恢复路径已补充面向公开契约的单元测试
- [ ] 模拟器完成浅/深色、大号 Dynamic Type、Reduce Motion、VoiceOver / Accessibility Inspector 及 iPhone / iPad 布局核查，无截断、错位、数字跳动或仅凭颜色区分状态
- [ ] Instruments 验证冷启动 < 400 ms、无 > 250 ms 主线程 Hang、核心高频视图无 > 500 微秒长 `body` 评估；并发敏感改动已通过 TSan / Main Thread Checker 验证
- [ ] 真机及弱网（Network Link Conditioner）实测一键连接、节点切换、锁屏休眠唤醒、Wi-Fi/蜂窝切换与 VPN 权限拒绝恢复路径正常
- [ ] `PacketTunnelExtension` 稳态内存低于 `30 MiB`，压力回收与熔断机制正常且未触发 Jetsam 强杀
- [ ] 两份 `PrivacyInfo.xcprivacy` 声明与当前 Required Reason API 使用一致，日志与诊断包无明文敏感凭据且磁盘配额受控
- [ ] Release 归档保留 dSYM，商业发布路径已核查 `without_tsubasa`，独立 Subagent Code Review 已消除全部 P0/P1 缺陷

---

## 7. 核心源码与一手参考资料

### 7.1 本仓库核心入口

- **工程与 CI**：[apple/project.yml](../../apple/project.yml)、[apple/Package.swift](../../apple/Package.swift)、[Makefile](../../Makefile)、[.github/workflows/ci.yml](../../.github/workflows/ci.yml)、[.github/workflows/build-ios.yml](../../.github/workflows/build-ios.yml)
- **静态检查与隐私清单**：[apple/.swiftformat](../../apple/.swiftformat)、[apple/.swiftlint.yml](../../apple/.swiftlint.yml)、[iOS PrivacyInfo.xcprivacy](../../apple/Apps/iOS/Resources/PrivacyInfo.xcprivacy)、[Extension PrivacyInfo.xcprivacy](../../apple/Apps/PacketTunnelExtension/Resources/PrivacyInfo.xcprivacy)
- **设计系统**：[TsubasaXTheme.swift](../../apple/Sources/TsubasaXDesignSystem/Theme/TsubasaXTheme.swift)、[TsubasaXSurfaceCard.swift](../../apple/Sources/TsubasaXDesignSystem/Components/TsubasaXSurfaceCard.swift)、[StatusBadges.swift](../../apple/Sources/TsubasaXDesignSystem/Components/StatusBadges.swift)、[TrafficRateChartCard.swift](../../apple/Sources/TsubasaXDesignSystem/Components/TrafficRateChartCard.swift)、[LinkQualityCard.swift](../../apple/Sources/TsubasaXDesignSystem/Components/LinkQualityCard.swift)
- **应用状态与视图**：[AppState.swift](../../apple/Apps/iOS/App/AppState.swift)、[TunnelTelemetryStore.swift](../../apple/Apps/iOS/App/TunnelTelemetryStore.swift)、[RootNavigationView.swift](../../apple/Apps/iOS/Views/RootNavigationView.swift)、[HomeView.swift](../../apple/Apps/iOS/Views/HomeView.swift)
- **扩展、IPC、常量与日志**：[PacketTunnelProvider.swift](../../apple/Apps/PacketTunnelExtension/PacketTunnelProvider.swift)、[AppMessageProtocol.swift](../../apple/Sources/TsubasaXShared/IPC/AppMessageProtocol.swift)、[TsubasaXConstants.swift](../../apple/Sources/TsubasaXShared/Constants/TsubasaXConstants.swift)、[ExtensionCacheMaintenance.swift](../../apple/Sources/TsubasaXShared/Storage/ExtensionCacheMaintenance.swift)、[NodePSKDerivationPlanner.swift](../../apple/Sources/TsubasaXShared/Profile/NodePSKDerivationPlanner.swift)、[TsubasaXLogging.swift](../../apple/Sources/TsubasaXShared/Logging/TsubasaXLogging.swift)

### 7.2 一手官方文档与权威工程参考

- **设计与无障碍/本地化**：[Apple Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/)、[Performing accessibility testing for your app](https://developer.apple.com/documentation/accessibility/performing-accessibility-testing-for-your-app)、[Localizing and varying text with a String Catalog](https://developer.apple.com/documentation/xcode/localizing-and-varying-text-with-a-string-catalog)
- **SwiftUI 与性能剖析**：[Understanding and improving SwiftUI performance](https://developer.apple.com/documentation/xcode/understanding-and-improving-swiftui-performance)、[WWDC21: Demystify SwiftUI (10022)](https://developer.apple.com/videos/play/wwdc2021/10022/)、[WWDC23: Demystify SwiftUI performance (10160)](https://developer.apple.com/videos/play/wwdc2023/10160/)、[WWDC25: Optimize SwiftUI performance with Instruments (306)](https://developer.apple.com/videos/play/wwdc2025/306/)、[Tech Talk 10855: Explore UI animation hitches](https://developer.apple.com/videos/play/tech-talks/10855/)
- **启动、卡顿、内存与诊断**：[Reducing your app's launch time](https://developer.apple.com/documentation/xcode/reducing-your-app-s-launch-time)、[Understanding hangs in your app](https://developer.apple.com/documentation/xcode/understanding-hangs-in-your-app)、[Improving your app's performance](https://developer.apple.com/documentation/xcode/improving-your-app-s-performance)、[Reducing your app's memory use](https://developer.apple.com/documentation/xcode/reducing-your-app-s-memory-use)、[Diagnosing memory, thread, and crash issues early](https://developer.apple.com/documentation/xcode/diagnosing-memory-thread-and-crash-issues-early)、[Acquiring crash reports and diagnostic logs](https://developer.apple.com/documentation/xcode/acquiring-crash-reports-and-diagnostic-logs)、[MetricKit](https://developer.apple.com/documentation/metrickit)、[Logging (OSLog)](https://developer.apple.com/documentation/os/logging)
- **Swift 6、测试与 NetworkExtension**：[Migrating to Swift 6 — Swift.org](https://www.swift.org/migration/documentation/migrationguide/)、[Swift Testing](https://developer.apple.com/documentation/testing)、[NEPacketTunnelProvider](https://developer.apple.com/documentation/networkextension/nepackettunnelprovider)、[TN3120: Expected use cases for packet tunnel providers](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers)
- **隐私与审核**：[Privacy manifest files](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files)、[Describing use of required reason API](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)、[App Store Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)
- **社区工程参考与文档标准**：[SwiftLee](https://www.avanderlee.com/)、[Fatbobman（肘子的 Swift 记事本）](https://fatbobman.com/)、[Diátaxis](https://diataxis.fr/)、[AGENTS.md Specification](https://agents.md/)
