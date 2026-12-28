# macOS 平台开发流程与工程化规范

本规范用于指导 `tsubasax` macOS 原生客户端（Apple Silicon）的全链路研发，涵盖三层架构边界、SwiftUI 与 Swift 6 工程实现、macOS 14–26 Tahoe Liquid Glass 视觉准则、零空闲功耗与内存治理、双模式 `tsubasax-helper` 特权服务编排，以及 Developer ID 签名、Apple 公证、Retina DMG 与 Sparkle 2 自动更新分发流程。

文档结构与 [docs/platforms/ios-development-workflow.md](ios-development-workflow.md) 保持一致，遵循 Diátaxis 框架；全局通用纪律以根 [AGENTS.md](../../AGENTS.md) 为单一事实源。

---

## 1. 平台基线、模块边界与工具链

### 1.1 运行与架构基线

- **目标平台**：Apple Silicon (`arm64`) 专用，最低部署版本 **macOS 14.0 (Sonoma)**，针对 **macOS 26 (Tahoe)** 在浮动功能层启用原生 Liquid Glass 并保留 macOS 14/15 材质降级与 Reduce Transparency 不透明降级。
- **三层隔离映射**：
  - **Proxy Core**：嵌入应用包 `Contents/MacOS/tsubasax-core`（由 `core/cmd/build-libtsubasax -target desktop -platform darwin/arm64` 构建），承担线协议、规则分流、本地 60 秒无锁流量环形桶（`GET /tsubasax/traffic-history`）与环回 Control API。
  - **Platform Helper**：嵌入应用包 `Contents/MacOS/tsubasax-helper`（`desktop/crates/tsubasax-helper` + `desktop/crates/tsubasax-ipc`），默认以非特权用户态启动接管系统代理（零管理员密码、零系统目录写入）；启用 TUN 或遇到 macOS 15+ `networksetup` 管理员策略限制时，通过 macOS 原生管理员授权弹窗一次性安装传统系统 LaunchDaemon（`/Library/LaunchDaemons/io.github.shiyang1026.tsubasax.helper.plist`，`root:wheel 0644`），并将 `tsubasax-helper` 与 `tsubasax-core` 经临时文件原子锁定安装至 `/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.{helper,core}`（`root:wheel 0755`，清除 quarantine），通信套接字位于 `/var/run/tsubasax/tsubasax-helper.sock`，状态目录位于 `/Library/Application Support/TsubasaX/state`。安装脚本按应用实际签名自动生成对端校验参数：签名版附加 `--macos-peer-requirement` 与 `--macos-core-requirement` 校验 TeamIdentifier；开源未签名版要求 `.app` 位于 `/Applications/` 并附加 `--macos-allowed-bundle-dir "<AppBundle>/Contents/MacOS"`，经 `LOCAL_PEERTOKEN` + `Security.framework`（`SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity` + `SecCodeCopyPath`）校验对端进程来自该应用包且签名完好（开源未签名与签名版行为一致，规避 `SMAppService` BTM/LWCR 数据库强绑定 Developer ID 与卡死限制）；`SMAppService.mainApp` 仅保留用于开机登录项。
  - **UI 与桌面核心层**：`apple/Sources/TsubasaXDesktopCore/`（Unix Domain Socket IPC 客户端、绕过系统代理的环回 Control API 客户端、零空闲轮询状态机、Shell 代理导出、路径防呆与订阅拉取）+ 共享模块 `TsubasaXShared` / `TsubasaXDesignSystem` + 原生界面壳 `apple/Apps/macOS/`。严禁在 UI 层或 Helper 中实现线协议或路由判定逻辑。

### 1.2 工具链与单一事实源

工具版本统一以 [.github/workflows/ci.yml](../../.github/workflows/ci.yml) 与 [.github/workflows/build-macos.yml](../../.github/workflows/build-macos.yml) 为单一事实源：

| 类别 | 选用工具 | 仓库入口 | 工程职责 |
|---|---|---|---|
| **工程生成** | XcodeGen (`2.49.1`) | [apple/project-macos.yml](../../apple/project-macos.yml) / `make apple/gen-macos` | 生成 `apple/TsubasaXMac.xcodeproj`（构建产物不入库） |
| **模块化与测试** | SwiftPM (`6.0`) + XCTest | [apple/Package.swift](../../apple/Package.swift) / `make apple/test` | 宿主侧单元测试覆盖 `TsubasaXShared`、`TsubasaXCoreBridge` 与 `TsubasaXDesktopCore` |
| **格式化与静态检查** | SwiftFormat + SwiftLint (`--strict`) | `make apple/fmt-check` / `make apple/lint` | 零强解包、零隐式解包、单文件 ≤ 500 行、行宽 ≤ 120 列 |
| **自动更新** | Sparkle 2 (`2.7.0+`, MIT) | [SparkleUpdaterController.swift](../../apple/Apps/macOS/Services/SparkleUpdaterController.swift) | EdDSA 验签、固定 `macos-appcast` Release 通道、商业版独立 `appcast-commercial.xml` |
| **安装包打包** | `dmgbuild` + Python 脚本 | [deploy/scripts/build-macos-dmg.py](../../deploy/scripts/build-macos-dmg.py) / `make apple/dmg` | 生成 620×340 pt 无字极简 Retina 背景与 `.VolumeIcon.icns` |
| **签名与公证** | `codesign` + `notarytool` + `stapler` | [.github/workflows/build-macos.yml](../../.github/workflows/build-macos.yml) | 自底向上 Hardened Runtime 签名（含 `tsubasax-core`、`tsubasax-helper` 与 Sparkle 嵌套 XPC）并装订公证票据 |

---

## 2. 桌面 UI/UX 与 Liquid Glass 准则

- **双层材质分离**：macOS 26 Tahoe Liquid Glass 仅用于系统浮动功能层（侧边栏、工具栏、L2 浮动 Toast），内容层卡片、多列规则表、连接表、日志流与原生分组设置表禁止套用玻璃材质。
- **克制的原生控件**：
  - 主窗口采用 5 项 `NavigationSplitView`（`概览 ⌘1`、`策略 ⌘2`、`规则 ⌘3`、`连接 ⌘4`、`日志 ⌘5`），工具栏采用单色 SF Symbols 图标按钮；卡片内部与侧边栏底部采用留白分组，不堆砌多余水平分割线。
  - 菜单栏 `MenuBarExtra(.window)` 采用 280 pt 扁平面板，入口图标使用官方单色羽翼模板图标（`MenuBarIcon`），默认关闭菜单栏实时速率以降低空闲唤醒。
  - 规则表采用原生多列布局与 14 pt 原生 Checkbox，禁用药丸堆砌；连接页采用可排序原生 `Table` + 进程图标缓存 + 右侧可折叠 `Inspector`；设置页采用 4 标签原生 `Form(.grouped)`。

---

## 3. 全生命周期与性能/能耗/磁盘红线

| 维度 | 目标基线 | 工程保障措施 |
|---|---|---|
| **冷启动速度** | ≤ 1.0 s | 启动异步探测已有 Helper，不阻塞主线程磁盘与网络操作 |
| **空闲态 CPU 与能耗** | 0% 空闲唤醒 | `MacPollingCoordinator` 结合 `NSWindow.occlusionState`、弹窗开闭、`showMenuBarSpeed` 与 `NSWorkspace.willSleepNotification` 自动断开全部 WebSocket (`/traffic`, `/logs`) 并取消轮询任务 |
| **视图失效隔离** | 高频数据不触碰全局树 | 将 1 Hz 遥测（`MacTelemetryStore`）、连接表（`MacConnectionsStore`）与日志（`MacLogStore`）从根 `MacAppState` 彻底拆分 |
| **内存占用** | 空载 UI ≤ 80 MiB | 连接进程图标统一经 `NSCache(countLimit: 128)` 复用；日志视图内存上限 1000 条并按需懒渲染 |
| **磁盘占用治理** | 日志 ≤ 50 MiB / `.srs` ≤ 32 MiB / 诊断包 ≤ 20 MiB | 滚动日志 5×10 MiB 7 天清理；`LaunchDaemons` 不写无轮转 stderr 文件；敏感凭证以 `0600` 权限独立存放于 `secrets.json`（不随诊断包导出） |
| **安全安装与退场** | 无脏残留 | `MoveToApplicationsPrompt` 防止从 DMG / App Translocation 直接运行（开源未签名版启用特权服务亦强制要求位于 `/Applications/`）；`Settings → 网络` 提供一键「移除服务」停止核心、强制回滚网络、注销开机登录项（`SMAppService.mainApp`）与历史 BTM 记录，并经管理员授权执行 `launchctl bootout` 与彻底删除 `/Library/LaunchDaemons/io.github.shiyang1026.tsubasax.helper.plist`、`/Library/PrivilegedHelperTools/io.github.shiyang1026.tsubasax.{helper,core}`、`/var/run/tsubasax` 与 `/Library/Application Support/TsubasaX`，回落用户态后可直接拖入废纸篓卸载 |

---

## 4. 验收门禁（Definition of Done）

1. **核心与 Helper**：`core` 含 `/tsubasax/traffic-history` 竞态测试与无 `with_tsubasa` 商业构建绿灯；`desktop` 在 Linux、Windows、macOS 三端 `clippy -D warnings` 与测试全绿。
2. **Apple 客户端**：`make apple/fmt-check`、`make apple/lint`、`swift build`、`swift test`（macOS Runner）及 `xcodebuild`（iOS + macOS arm64）零错误通过。
3. **打包与合规**：`build-macos-dmg.py` 语法检查与 Retina 背景生成通过；商业构建（`without_tsubasa=true`）隔离 `tsubasa` 代码、许可证与独立 Sparkle `appcast-commercial.xml`；非商业构建内置 `LICENSE-TSUBASA.txt` 与 `NOTICE.txt`。
4. **独立评审**：完成独立 Subagent Code Review 并清零全部 P0/P1 缺陷。
