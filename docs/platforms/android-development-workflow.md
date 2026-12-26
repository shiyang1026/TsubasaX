# Android 平台开发流程与工程化规范

本规范用于指导 `tsubasax` Android 原生客户端的全链路研发，涵盖三层架构边界、独立 `:vpn` 进程编排、Kotlin 与 Jetpack Compose（Material 3）工程实现、Android 14–16 平台机制（`VpnService`、16 KB ELF 页对齐、Edge-to-Edge、预测性返回、`TileService`）、分应用代理、内存与能耗治理，以及本地真机调试与签名 APK 分发流程。

文档结构与 [ios-development-workflow.md](ios-development-workflow.md)、[macos-development-workflow.md](macos-development-workflow.md)、[windows-development-workflow.md](windows-development-workflow.md) 保持一致，遵循 [Diátaxis](https://diataxis.fr/) 框架（How-To 流程、Reference 基线与工具链、Definition of Done 验收清单）；全局通用纪律以根 [AGENTS.md](../../AGENTS.md) 为单一事实源，跨端架构总览见 [docs/architecture.md](../architecture.md)。需求与功能范围以 GitHub Issue [#14](https://github.com/shiyang1026/TsubasaX/issues/14) 及三端统一基线 `#22`–`#28` 为准。

---

## 1. 平台基线、模块边界与工具链

### 1.1 运行与架构基线

- **目标平台**：Android 8.0+（`minSdk = 26`、`compileSdk = 36`、`targetSdk = 36`）。APK 主目标架构为 `arm64-v8a`，`libtsubasax.aar` 同步构建 `arm64-v8a`、`armeabi-v7a`、`x86_64` 以覆盖真机、兼容设备与模拟器。
- **三层隔离映射**：
  - **Proxy Core**：`core/dist/libtsubasax.aar`（通过 `gomobile bind` 构建，启用 `with_low_memory` 与 16 KB ELF 页对齐），承载线协议（`sing-box` + 可插拔 `outbound/tsubasa`）、路由分流、DNS / FakeIP / Sniffer、规则集管理、离线测速、备份校验与协议遥测（SSOT 入口见 [core/libtsubasax/service.go](../../core/libtsubasax/service.go)、[core/libtsubasax/control.go](../../core/libtsubasax/control.go)、[core/libtsubasax/ssot.go](../../core/libtsubasax/ssot.go)、[core/libtsubasax/ruleset.go](../../core/libtsubasax/ruleset.go)）。
  - **Platform Helper**：`android/vpn-service/`，运行于独立 `:vpn` 进程，包含 `TsubasaVpnService`、`DefaultNetworkMonitor`、`PlatformInterfaceBridge`、`TsubasaTileService` 与通知节流器，仅负责 TUN 文件描述符建立、`VpnService.protect(fd)`、默认网络切换监听、分应用过滤与前台服务生命周期，严禁实现线协议或路由判定逻辑。
  - **UI 与数据层**：`android/core-model/`、`android/core-data/`、`android/app/`，运行于主进程，承载 Jetpack Compose（Material 3）界面、ViewModel、安全持久化存储、滚动日志与诊断打包、规则集缓存治理、订阅拉取及二维码扫描与生成，严禁实现线协议或路由判定逻辑。

### 1.2 双进程模型与数据流边界

Android 客户端采用“主进程（UI + 配置存储）+ 独立 `:vpn` 进程（`TsubasaVpnService` + `libtsubasax.aar`）”双进程隔离模型：

- **故障与内存隔离**：主进程退入后台或被系统回收时，`:vpn` 进程保持稳定常驻，隧道连接不中断，且常驻内存仅包含极薄 `VpnService` 壳与 Go Core 数据面，便于将整体 PSS 稳定控制在 `<= 100 MiB`。
- **单向配置写入**：UI 主进程独占配置文件写权限与 Argon2id PSK 预派生；启动或重载隧道时，UI 将 Go Core SSOT 编译生成的不可变运行期配置快照经安全内部路径或轻量 AIDL 传递给 `:vpn` 进程。`:vpn` 进程以只读方式加载配置并经 AIDL 回调上报连接状态、流量速率与协议遥测，消除多进程并发写入同一 DataStore 文件的竞态风险。

### 1.3 Gradle 模块划分

```text
android/
├── gradle/libs.versions.toml   # 统一版本目录
├── config/detekt/detekt.yml    # Detekt 静态分析规则
├── core-model/                 # 纯 Kotlin JVM 模块（零 Android SDK 依赖，支持秒级宿主单测）
├── core-data/                  # Android 库模块：DataStore + Tink 加密存储、lastGood 回退、滚动日志与诊断包、规则集缓存、OkHttp 订阅拉取
├── vpn-service/                # Android 库模块：独立 :vpn 进程 TsubasaVpnService、PlatformInterfaceBridge、DefaultNetworkMonitor、TsubasaTileService、AIDL 契约
└── app/                        # 主应用模块：Jetpack Compose UI、Material 3 主题、ViewModel、分应用选择器、CameraX + ZXing 扫码与生码、引导与保活页面
```

### 1.4 工具链与单一事实源

工具与依赖版本统一以 `android/gradle/libs.versions.toml`、[.editorconfig](../../.editorconfig) 与 [.github/workflows/ci.yml](../../.github/workflows/ci.yml)（`core-mobile-android` 与 `android-check` Job）为单一事实源：

| 类别 | 选用工具 / 库 | 仓库入口 / 说明 | 工程职责 |
| :--- | :--- | :--- | :--- |
| **Android SDK & Gradle** | `compileSdk = 36`、`targetSdk = 36`、`minSdk = 26`；Gradle `8.13` + AGP `8.11.1`（或 `8.12.x`）+ Kotlin `2.1.21`（或 `2.2.x`） | `android/gradle/libs.versions.toml` | 兼容 OpenJDK 21、Detekt `1.23.8` 与 Compose Compiler 插件 |
| **Go-Android 桥接** | Android NDK `r28` + `github.com/sagernet/gomobile@v0.1.13` | [core/cmd/build-libtsubasax/main.go](../../core/cmd/build-libtsubasax/main.go) | 构建满足 16 KB ELF 对齐的 `core/dist/libtsubasax.aar` |
| **UI 框架** | Jetpack Compose + Material 3（适配 `compileSdk = 36` 的稳定 Compose BOM，含 Material 3 `1.4.x`） | `android/app/` | 声明式 UI、Dynamic Color、`NavigationBar` / `NavigationRail`、预测性返回 |
| **序列化与异步** | `kotlinx-serialization-json`、`kotlinx-coroutines` | `android/core-model/` | 与 [core/profile/ssot.go](../../core/profile/ssot.go) / [backup.go](../../core/profile/backup.go) 严格对齐的 JSON 编解码与结构化并发 |
| **安全持久化** | Jetpack `DataStore` + Google `Tink`（`StreamingAead` + Android Keystore 主密钥） | `android/core-data/` | 替代已废弃的 `EncryptedSharedPreferences`，异步非阻塞加密存储节点凭据、PSK 与订阅认证，维护 `lastGood` 原子回退副本 |
| **网络与订阅** | `OkHttp 4` | `android/core-data/` | 订阅拉取、ETag / `If-None-Match` 304 复用、`Subscription-Userinfo` 解析、禁止 HTTPS 到 HTTP 降级重定向与响应体体积上限 |
| **扫码与二维码** | `CameraX` + `ZXing Core` | `android/app/` | 相机实时扫码、相册解码与单节点二维码生成，离线运行且零 Google Play Services 依赖 |
| **结构化日志** | `Timber` + `TsubasaXLogging` 脱敏引擎 | `android/core-data/` | 自动脱敏敏感 URI 与敏感键、内存环形缓冲与本地滚动日志文件 |
| **格式化与静态检查** | `Spotless`（内嵌 `ktlint`）+ `Detekt 1.23.8` + Android Lint | [.editorconfig](../../.editorconfig) / `android/config/detekt/detekt.yml` | 遵循 120 列行宽与 `@Composable` 命名规则，执行 `./gradlew spotlessCheck detekt test` 快速失败门禁 |

---

## 2. 全链路五阶段交付流程

### 阶段 1：产品需求、全生命周期对齐与平台调研

- **输入**：GitHub Issue `#14`、三端基线 `#22`–`#28` 与目标 Android 版本平台约束。
- **执行动作**：
  1. 与用户对齐核心功能边界及全生命周期规范：首次安装与权限引导、VPN 权限拒绝与恢复、Wi-Fi / 5G 切换、分应用代理、电池优化白名单与主流厂商后台保活引导、异常崩溃恢复、配置导入导出以及应用数据重置清理。
  2. 核查 Android 14 / 15 / 16 官方平台变更与本仓库 Go Core SSOT 契约，禁止凭经验猜测。
- **门禁**：产品交互变更、架构调整或新增第三方依赖须先经用户确认。

### 阶段 2：信息架构与 Material 3 设计系统落地

- **输入**：确认后的功能清单与多形态设备（手机、大屏、折叠屏）适配要求。
- **执行动作**：
  1. 建立 4 Tab 主导航架构（`首页` / `节点` / `观测` / `设置`），大屏与折叠屏按 `WindowSizeClass` 自适应切换为 `NavigationRail`。
  2. 定义 Material 3 主题令牌：API 31+ 默认支持 Material You Dynamic Color，提供显式开关切换 TsubasaX 冰川蓝品牌色系（浅色 `#006BD9` / 深色 `#419DFF`）；固定语义状态色、等宽数值样式与无障碍对比度规则。
  3. 基于 [assets/brand/](../../assets/brand/tsubasax-icon.svg) 品牌矢量资产生成 Android Adaptive Icon（前景、背景与 Android 13+ Monochrome 单色主题图标）及 24 dp 单色状态栏 / 快捷磁贴图标。
- **产出**：页面信息架构、Material 3 主题与组件基线、品牌自适应图标资源。

### 阶段 3：Go Core AAR 适配与 Android 分层工程实现

- **输入**：阶段 2 设计基线与 [core/profile/ssot.go](../../core/profile/ssot.go) 契约。
- **执行动作**：
  1. **Go Core 适配**：在 [core/cmd/build-libtsubasax/main.go](../../core/cmd/build-libtsubasax/main.go) 为 Android 构建注入 16 KB ELF 对齐参数 `-Wl,-z,max-page-size=16384`；在 [core/profile/profile.go](../../core/profile/profile.go) 与 [core/profile/ssot.go](../../core/profile/ssot.go) 完善 `PlatformAndroid` 路由、私网排除（保持 FakeIP `198.18.0.0/15` 可路由）、默认 MTU、IPv6 策略与 `protect(fd)` 触发路径并补充 Go 单元测试。
  2. **纯逻辑下沉（`:core-model` / `:core-data`）**：将配置模型、SSOT 请求构造、`Subscription-Userinfo` 解析、分应用防回环规整、DataStore + Tink 加密存储、规则集配额管理、滚动日志与脱敏诊断包下沉至无 UI 依赖模块，确保可脱离真机与 AAR 快速执行单元测试。
  3. **独立 `:vpn` 进程实现（`:vpn-service`）**：实现 `TsubasaVpnService`、`DefaultNetworkMonitor`、`PlatformInterfaceBridge`、`TsubasaTileService` 与轻量 AIDL 通信，严格落实通知节流与分应用防回环约束。
  4. **Jetpack Compose UI 实现（`:app`）**：实现首页与 Tsubasa 深度协议遥测（`paths[]`、`hops[]`、`btlbw_mbps`、FEC/HARQ、AnyTLS 回退）、节点/订阅/策略组管理与测速、分应用代理选择器、观测页（连接 / DNS 决策与规则试算 / 日志）、扫码与二维码分享、设置与配置备份导入导出。
- **产出**：通过 `spotlessCheck`、`detekt` 与单元测试的分层代码库。

### 阶段 4：性能、内存、能耗与平台机制治理

- **输入**：功能完整的 Debug / Release 构建产物。
- **执行动作**：
  1. 校验 16 KB ELF 页对齐：使用 NDK `llvm-readelf --program-headers` 核查全部打包 `.so` 的 `LOAD` 段对齐值为 `0x4000`。
  2. 量化冷启动与内存：通过 `adb shell am start -W` 测量冷启动 TTID（目标 `<= 1.5 s`），通过 `adb shell dumpsys meminfo` 采样主进程与 `:vpn` 进程 PSS（目标整体 `<= 100 MiB`，`:vpn` 稳态 `<= 55 MiB`）。
  3. 验证内存压力与能耗治理：触发 `onTrimMemory` 回调核查内存回收；验证退入后台后 UI 进程零轮询唤醒、息屏后通知无无效重绘、Wi-Fi 与 5G 切网不断流且无 Socket 回环。
  4. 核查持久化与安全：验证 `lastGood` 损坏回退、磁盘配额清理、脱敏日志与诊断包不含任何明文凭据。
- **产出**：性能、内存、磁盘与稳定性指标全部达标的构建。

### 阶段 5：本地门禁、USB 真机实测与独立评审

- **输入**：通过阶段 4 治理的完整工作区变更。
- **执行动作**：
  1. 在本机按顺序执行快速失败门禁：`spotlessCheck -> detekt -> testDebugUnitTest -> lintDebug -> assembleDebug`（发版验收执行 `assembleRelease`）。
  2. 经 USB 连接真机安装测试，覆盖首次引导、VPN 权限拒绝恢复、快捷磁贴（含锁屏与未授权态）、Wi-Fi / 5G 切换、分应用白/黑名单、扫码生码、规则试算、深度协议遥测与息屏保活。
  3. 按根 [AGENTS.md](../../AGENTS.md) 要求启动独立 Subagent 执行 Code Review，清零全部 P0/P1 缺陷后复跑全量本地门禁与 CI 工作流。

---

## 3. UI/UX、无障碍与 Android 15/16 平台准则

### 3.1 导航与页面结构

主导航采用 4 Tab 结构（对齐 iOS 移动端信息架构），根据 `WindowSizeClass` 在紧凑屏使用底部 `NavigationBar`，在展开屏与折叠屏大屏自动切换为左侧 `NavigationRail`：

| 导航项 | 核心内容与承载能力 |
| :--- | :--- |
| **首页** | 一键开关与当前连接状态、模式切换（规则 / 全局 / 直连）、实时上下行速率图、会话时长与流量统计、Tsubasa 深度协议遥测（活跃路径丢包率、逐路 `paths[]` RTT、中继跳 `hops[]`、带宽估算 `btlbw_mbps`、FEC/HARQ、AnyTLS 回退态） |
| **节点** | 节点列表与延迟分级、策略组（`selector` / `urltest` / `fallback` / `loadbalance`）管理、订阅增删改查与 `Subscription-Userinfo` 流量及到期进度、在线与离线延迟测速、URI/Base64/扫码导入与单节点二维码分享 |
| **观测** | 通过 `SingleChoiceSegmentedButtonRow` 切换“连接 / DNS 与规则试算 / 日志”：活跃连接实时检索与单条/全量断开、`DNSDecisionsJSON` 检查器、`TryRuleJSON` 内存规则试算、分级脱敏日志流与诊断包导出 |
| **设置** | 分应用代理入口、自定义规则与 `.srs` 规则集管理、DNS 与 IPv6 配置、全局高级协议调优默认值、配置备份导入导出（脱敏 / 含凭据）、主题（跟随系统 / 浅色 / 深色）与 Dynamic Color 开关、电池优化与厂商后台保活指引、缓存清理与隧道修复 |

### 3.2 视觉令牌、Edge-to-Edge 与预测性返回

- **Dynamic Color 与品牌色**：API 31+ 默认启用 Material You Dynamic Color，并在设置页提供开关切换至 TsubasaX 冰川蓝品牌色系（浅色 `#006BD9` / 深色 `#419DFF`）。语义色（成功、告警、危险、下载、上传）在浅色与深色模式下均满足 WCAG AA 对比度要求。
- **数字防抖与无障碍区分**：速率、延迟、丢包率与会话计时统一启用等宽数字（`fontFeatureSettings = "tnum"`）；连接状态与延迟分级同时使用形状图标、颜色与文字标签表达，不依赖单一颜色。
- **触控与读屏**：全部可点击控件满足最低 `48×48 dp` 触控目标，图标按钮与复合卡片配置完整 `contentDescription` 与语义合并，兼容系统字体放大且无截断。
- **Edge-to-Edge 全屏适配**：入口 `MainActivity` 在 `setContent` 前调用 `enableEdgeToEdge()`，全量界面通过 `Scaffold` 与 `WindowInsets` 适配状态栏、手势导航栏与键盘 IME Insets，严禁内容被系统栏遮挡。
- **预测性返回（Predictive Back）**：清单声明 `android:enableOnBackInvokedCallback="true"`，导航与返回拦截全面采用 Compose Navigation 与 `PredictiveBackHandler`，严禁覆写已废弃的 `onBackPressed()`。

---

## 4. 工程、性能、能耗与平台红线

### 4.1 Android 14–16 系统机制红线

- **前台服务类型**：`TsubasaVpnService` 强制声明 `android:foregroundServiceType="specialUse"`，附带 `<property android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE" android:value="vpn" />` 及 `FOREGROUND_SERVICE`、`FOREGROUND_SERVICE_SPECIAL_USE` 权限。严禁使用在 Android 15 起受 6 小时运行时长限制的 `dataSync` 或 `mediaProcessing`，亦避免在普通第三方应用上下文使用易触发权限异常的 `systemExempted`。
- **前台通知节流**：使用 `IMPORTANCE_LOW` 静音通知渠道；连接状态切换（连接中 / 已连接 / 已断开）即时刷新，连接后的实时速率与流量统计刷新严格节流至 `>= 2000 ms`，息屏或统计无变化时跳过重绘；断开隧道时立即调用 `stopForeground(STOP_FOREGROUND_REMOVE)`。
- **Quick Settings Tile（API 34+）**：当 `VpnService.prepare(context)` 返回非空（尚未授予 VPN 权限）时，通过 `unlockAndRun` 配合 `PendingIntent`（`FLAG_IMMUTABLE`）调用 `TileService.startActivityAndCollapse(pendingIntent)` 拉起授权引导页或主界面；API 26–33 保留兼容调用分支。
- **16 KB ELF 页对齐**：全部打包进 APK / AAR 的原生 `.so`（包括 `arm64-v8a` 与 `x86_64`）的 ELF `LOAD` 段须满足 `16 KB`（`0x4000`）对齐。构建 `libtsubasax.aar` 时显式注入 `CGO_LDFLAGS="-Wl,-z,max-page-size=16384"`，并纳入构建门禁校验。
- **网络切换与出站防回环**：通过 `ConnectivityManager.registerDefaultNetworkCallback`（校验 `NET_CAPABILITY_INTERNET` 与 `NET_CAPABILITY_NOT_VPN`）监听默认网络切换，同步调用 `VpnService.setUnderlyingNetworks(...)` 与 Go Core `InterfaceUpdateListener.updateDefaultInterface(...)`；全部出站 Socket 经 `PlatformInterface.autoDetectInterfaceControl(fd)` 调用 `VpnService.protect(fd)` 防回环。
- **分应用代理防回环**：声明 `QUERY_ALL_PACKAGES` 列出已安装应用（支持搜索、用户应用与系统应用筛选）；`VpnService.Builder.addAllowedApplication`（白名单）与 `addDisallowedApplication`（黑名单）严格互斥，禁止在同一次 `Builder` 中混用；黑名单模式强制加入自身 `packageName`，白名单模式强制剔除自身 `packageName` 以彻底阻断回环。

### 4.2 性能、内存、磁盘与安全红线

| 维度 | 目标基线 | 工程保障措施 |
| :--- | :--- | :--- |
| **冷启动速度** | `<= 1.5 s`（TTID 首帧） | `Application.onCreate` 仅初始化 Timber 与轻量容器；Tink 主密钥初始化、DataStore 读取、规则集校验与 `:vpn` 绑定全部异步执行，主线程零阻塞 I/O |
| **内存占用（PSS）** | 整体常驻 `<= 100 MiB`（`:vpn` 进程目标稳态 `<= 55 MiB`） | `libtsubasax.aar` 启用 `with_low_memory` 并在 `SetupOptions` 设置 Android `MemoryLimitBytes`；节点保存时在 UI 进程预派生 Argon2id PSK 并立即 `FreeOSMemory`；注册 `ComponentCallbacks2.onTrimMemory` 转发核心内存回收；应用图标采用有界 LRU 缓存；日志视图内存上限 `1000` 条 |
| **空闲态能耗** | UI 退后台零轮询唤醒 | Compose 与 ViewModel 使用 `repeatOnLifecycle(Lifecycle.State.STARTED)` 订阅遥测、连接与日志，退后台自动取消轮询；息屏跳过通知刷新；无网络时停止无效探活 |
| **磁盘配额治理** | 滚动日志 `<= 50 MiB`（`5 x 10 MiB`，7 天清理）；`.srs` 缓存 `<= 32 MiB`（含 `.prev` 回滚）；诊断包 `<= 20 MiB` | 统一配额常量落在 `:core-model`；诊断包导出经过 `TsubasaXLogging` 脱敏引擎与敏感键过滤，剔除全部明文密钥、PSK、Token 与认证头 |
| **安全存储与恢复** | 零明文凭据落盘、异常可自愈 | 敏感配置使用 DataStore + Tink（`StreamingAead` + Android Keystore）加密落盘，禁用废弃的 `EncryptedSharedPreferences`；原子写入并维护 `lastGood` 回退副本，反序列化损坏自动回滚 |
| **保活、卸载与合规** | 完整生命周期与许可隔离 | 应用内提供电池优化白名单跳转与主流国产 ROM（MIUI/HyperOS、ColorOS、OriginOS、HarmonyOS/EMUI、OneUI）保活指引，提供清空缓存、重置配置与重建隧道入口；商业分发构建路径支持 `without_tsubasa` 裁剪隔离非商业许可代码 |

---

## 5. 本地构建、真机验收与 Definition of Done

### 5.1 本机环境前置准备

- **JDK**：OpenJDK 17+（推荐 OpenJDK 21，匹配 Android Studio 内置 JBR）。
- **Android SDK & NDK**：已安装 `platforms/android-36`、`build-tools/36.1.0`、`platform-tools`（`adb`）及 Android NDK `r28`（`ndk;28.x`），正确配置 `ANDROID_HOME` 与 `ANDROID_NDK_HOME`。
- **Go 与 `gomobile`**：安装 Go 1.27+，并安装与 CI 一致的 `github.com/sagernet/gomobile/cmd/gomobile@v0.1.13` 与 `gobind@v0.1.13`。

### 5.2 快速失败命令顺序

当工作区缺少 `core/dist/libtsubasax.aar` 或修改了 `core/` Go 代码时，先构建并校验核心 AAR（日常 USB 真机调试可仅编译 `android/arm64` 缩短耗时，发版与 CI 构建全量 `-platform android`）：

```bash
cd core && go run ./cmd/build-libtsubasax -target android -platform android/arm64 -version dev
```

使用 NDK 内置 `llvm-readelf` 核验打包进 AAR 的原生 `.so` 满足 `0x4000`（16 KB）对齐：

```bash
unzip -p core/dist/libtsubasax.aar jni/arm64-v8a/libtsubasax.so > /tmp/libtsubasax.so
llvm-readelf --program-headers /tmp/libtsubasax.so | grep LOAD
```

随后按顺序执行 Android 本地门禁（与 [.github/workflows/ci.yml](../../.github/workflows/ci.yml) 一致）：

```bash
cd android
./gradlew spotlessCheck detekt testDebugUnitTest lintDebug assembleDebug --no-daemon --console=plain
```

### 5.3 USB 真机安装与量化实测命令

```bash
adb devices
adb install -r android/app/build/outputs/apk/debug/app-debug.apk

# 冷启动 TTID 采样（目标 <= 1.5 s）
adb shell am force-stop io.github.shiyang1026.tsubasax
adb shell am start -W io.github.shiyang1026.tsubasax/.MainActivity

# 主进程与 :vpn 进程 PSS 内存采样（目标整体 <= 100 MiB，:vpn 稳态 <= 55 MiB）
adb shell dumpsys meminfo io.github.shiyang1026.tsubasax
adb shell dumpsys meminfo io.github.shiyang1026.tsubasax:vpn

# 运行期脱敏日志与网络切换事件核查
adb logcat -s TsubasaX:* TsubasaVpnService:*
```

### 5.4 交付前核查表（Definition of Done）

- [ ] 通过 `./gradlew spotlessCheck detekt testDebugUnitTest lintDebug assembleDebug`（发版前同步通过 `assembleRelease`），且 CI 中 `core-mobile-android` 与 `android-check` 全部绿灯
- [ ] `core/profile`、`core/cmd/build-libtsubasax`、`:core-model`、`:core-data` 与 `:vpn-service` 的公开契约、边界条件、Schema 向后兼容与故障回退逻辑已补充单元测试并通过
- [ ] 使用 `llvm-readelf --program-headers` 验证 AAR / APK 内全部原生 `.so` 的 `LOAD` 段对齐值为 `0x4000`（16 KB）
- [ ] 真机实测冷启动 TTID `<= 1.5 s`，常驻整体 PSS `<= 100 MiB`（`:vpn` 进程稳态 `<= 55 MiB`），退入后台无持续轮询唤醒
- [ ] 真机完成浅色 / 深色、Dynamic Color / 冰川蓝主题切换、大字号、Edge-to-Edge 系统栏适配与预测性返回手势核查，无截断、遮挡或数字跳动
- [ ] 真机实测首次 VPN 权限授权与拒绝恢复、`TileService`（含未授权态与锁屏态）、Wi-Fi / 5G 切网、分应用白/黑名单隔离（无回环）、扫码与生码、DNS 决策与规则试算、深度协议遥测及通知 `>= 2000 ms` 节流刷新
- [ ] 核查 DataStore + Tink 加密存储无明文凭据、`lastGood` 回退生效、滚动日志（`<= 50 MiB`）/`.srs` 缓存（`<= 32 MiB`）/ 诊断包（`<= 20 MiB`）配额受控且诊断包无敏感凭据泄漏
- [ ] 商业分发构建路径已核查 `without_tsubasa` 许可隔离，独立 Subagent Code Review 已清零全部 P0/P1 缺陷

---

## 6. 核心源码与一手参考资料

### 6.1 本仓库核心入口

- **构建与 CI**：[.github/workflows/ci.yml](../../.github/workflows/ci.yml)、[.editorconfig](../../.editorconfig)、[core/cmd/build-libtsubasax/main.go](../../core/cmd/build-libtsubasax/main.go)
- **Go Core SSOT 与 Android 桥接**：[core/libtsubasax/service.go](../../core/libtsubasax/service.go)、[core/libtsubasax/control.go](../../core/libtsubasax/control.go)、[core/libtsubasax/ssot.go](../../core/libtsubasax/ssot.go)、[core/libtsubasax/ruleset.go](../../core/libtsubasax/ruleset.go)、[core/libtsubasax/tz_android.go](../../core/libtsubasax/tz_android.go)、[core/profile/profile.go](../../core/profile/profile.go)、[core/profile/ssot.go](../../core/profile/ssot.go)、[core/profile/backup.go](../../core/profile/backup.go)
- **品牌资产**：[assets/brand/tsubasax-icon.svg](../../assets/brand/tsubasax-icon.svg)、[assets/brand/tsubasax-mark.svg](../../assets/brand/tsubasax-mark.svg)、[assets/brand/tsubasax-template.svg](../../assets/brand/tsubasax-template.svg)
- **跨端架构与同级平台规范**：[docs/architecture.md](../architecture.md)、[ios-development-workflow.md](ios-development-workflow.md)、[macos-development-workflow.md](macos-development-workflow.md)、[windows-development-workflow.md](windows-development-workflow.md)

### 6.2 一手官方文档与权威参考

- **前台服务、VPN 与快捷磁贴**：[Foreground service types — Android Developers](https://developer.android.com/develop/background-work/services/fgs/service-types)、[VpnService — Android Developers](https://developer.android.com/reference/android/net/VpnService)、[Create custom Quick Settings tiles — Android Developers](https://developer.android.com/develop/ui/views/quick-settings-tiles)
- **16 KB 页对齐**：[Support 16 KB page sizes — Android Developers](https://developer.android.com/guide/practices/page-sizes)
- **UI、Edge-to-Edge、预测性返回与 Material 3**：[Window insets in Compose — Android Developers](https://developer.android.com/develop/ui/compose/layouts/insets)、[Add support for the predictive back gesture — Android Developers](https://developer.android.com/guide/navigation/custom-back/predictive-back-gesture)、[Material Design 3](https://m3.material.io/)
- **现代安全存储**：[DataStore — Android Developers](https://developer.android.com/topic/libraries/architecture/datastore)、[Google Tink](https://developers.google.com/tink)
- **文档结构标准**：[Diátaxis](https://diataxis.fr/)
