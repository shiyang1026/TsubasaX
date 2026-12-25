# Windows 平台开发流程与工程化规范

本规范用于指导 `tsubasax` Windows x64 原生客户端的全链路研发，涵盖三层架构边界、`longbridge/gpui-kit` 工程实现、与 macOS / iOS 对齐的视觉与信息架构、Windows 窗口与键盘规范、零空闲功耗与内存治理、双模式 `tsubasax-helper` 编排，以及 Inno Setup 安装包与便携版分发流程。

文档结构与 [ios-development-workflow.md](ios-development-workflow.md)、[macos-development-workflow.md](macos-development-workflow.md) 保持一致，遵循 [Diátaxis](https://diataxis.fr/) 框架；全局通用纪律以根 [AGENTS.md](../../AGENTS.md) 为单一事实源。需求与验收范围以 GitHub Issue [#11](https://github.com/shiyang1026/TsubasaX/issues/11)（客户端实现）与 [#21](https://github.com/shiyang1026/TsubasaX/issues/21)（UI/UX 对齐重构）为准。

---

## 1. 平台基线、模块边界与工具链

### 1.1 运行与架构基线

- **目标平台**：Windows 10 / 11 x64（`x86_64-pc-windows-msvc`）。Windows 11 使用 `Segoe UI Variable`，Windows 10 回退到 `Segoe UI`。
- **三层隔离映射**：
  - **Proxy Core**：`tsubasax-core.exe`（由 `core/cmd/build-libtsubasax -target desktop -platform windows/amd64` 构建），承担线协议、规则分流、60 秒流量历史与环回 Control API。
  - **Platform Helper**：`tsubasax-helper.exe`（`desktop/crates/tsubasax-helper` + `desktop/crates/tsubasax-ipc`）。默认由 UI 以用户态子进程拉起，仅接管系统代理；启用 TUN 时经 UAC 注册 `TsubasaXHelper` 特权服务，经命名管道 ACL 鉴权接入。
  - **UI**：`tsubasax-windows-ui.exe`（`desktop/crates/tsubasax-windows-ui`）。`runtime.rs` 承载状态机与 Control API / IPC 轮询，`ui/` 仅负责呈现与命令派发。严禁在 UI 层实现线协议或路由判定逻辑。

### 1.2 工具链与单一事实源

工具版本统一以 [.github/workflows/ci.yml](../../.github/workflows/ci.yml)（`rust-check-windows` Job）与 [.github/workflows/release-windows.yml](../../.github/workflows/release-windows.yml) 为单一事实源：

| 类别 | 选用工具 | 仓库入口 | 工程职责 |
|---|---|---|---|
| **UI 框架** | `gpui-kit` 1.0（`gpui-pre` + `component` + `assets`） | [desktop/Cargo.toml](../../desktop/Cargo.toml) | 组件、主题令牌、窗口标题栏、通知与对话框 |
| **格式化与静态检查** | `rustfmt` + `clippy -D warnings`（workspace 级 `pedantic`、禁止 `unwrap`/`expect`/`unsafe`） | `cargo fmt --all -- --check` / `cargo clippy --workspace --all-targets -- -D warnings` | 静态约束替代人为约定 |
| **测试** | `cargo-nextest`（缺失时回退 `cargo test`） | `cargo nextest run --workspace` | 覆盖 `client_core_tests`、`bridge_integration`、`ipc_contract`、`helper_runtime` 契约 |
| **编译缓存** | `sccache`（自建 Runner 持久化） | `ci.yml` | 缩短增量构建耗时 |
| **图标资源** | Windows SDK `rc.exe` | [build.rs](../../desktop/crates/tsubasax-windows-ui/build.rs) | 嵌入 PE 图标资源 ID 1 |
| **安装包与便携版** | Inno Setup `6.4.3`（最低 `6.3.0`）+ 原生安装/卸载向导 | `release-windows.yml` | 产出 `-setup.exe`、`-portable.zip` 与 `SHA256SUMS` |

---

## 2. UI/UX 准则

### 2.1 设计事实源

- 视觉令牌、页面结构、文案与交互以 macOS 客户端源码为准（[apple/Apps/macOS/Views](../../apple/Apps/macOS/Views)、[TsubasaXTheme.swift](../../apple/Sources/TsubasaXDesignSystem/Theme/TsubasaXTheme.swift)、[MacPalette.swift](../../apple/Apps/macOS/Views/Shell/MacPalette.swift)）。
- 组件选型、状态表达与可访问性遵循 [GPUI Kit Design Guides](https://gpui-kit.com/docs/design-guides.md)；窗口、键盘与字体遵循 Microsoft Learn 的 Windows 应用设计指南（见第 6 节）。
- macOS 专属能力不移植：Liquid Glass 材质、红绿灯按钮、菜单栏弹窗、独立设置窗口。

### 2.2 设计令牌

- **品牌色**：冰川蓝 `#006BD9`（浅色）/ `#419DFF`（深色），用于主操作、选中态与焦点环。`warning` 使用橙色（`#C2410C` / `#FB923C`），与品牌色在色相上严格区分。
- **语义色**：`connected` `#188F41` / `#30D158`；`danger` `#C72125` / `#FF595E`；下载图表 `#0274BD` / `#3DBFFB`；上传图表 `#4F69D1` / `#85A3FC`。
- **中性色**：画布 `#F2F4F8` / `#0E1015`；卡片 `#FFFFFF` / `#1E2229`；三级文字 `#141A24` `#576173` `#808A99`（深色为白色 0.94 / 0.60 / 0.38 不透明度）；分隔线黑色 0.08 / 白色 0.09 不透明度。
- **字体**：使用系统字体，不内嵌字体文件。正文 `Segoe UI Variable`（回退 `Segoe UI`），中文 `Microsoft YaHei UI`，等宽 `Cascadia Mono`（回退 `Consolas`）。速率、延迟、时长等高频变化数值使用等宽字体，防止布局晃动。
- **字号与密度**：正文 13 px，辅助文字 11–12 px，卡片标题 12.5 px，概览主计时 24 px；导航行高 32 px，表格行高 34–38 px。
- **圆角**：卡片与表格容器 14 px，策略组卡与节点磁贴 12 px，导航行 9 px，小型控件 6–7 px。
- 应用代码只引用 `cx.theme()` 语义令牌或 `ui::theme` 中命名的派生令牌，原始色值仅允许出现在主题定义中。

### 2.3 窗口外壳

- **统一标题栏**：只保留一行 `TitleBar`（约 40 px）。左侧是侧边栏折叠按钮与品牌标识，右侧在系统窗口按钮之前放当前页面的操作区。页面内容区不再重复显示页面标题。标题栏空白区域保持可拖动，交互控件优先接收输入。
- **侧边栏**：宽 204 px。自上而下为品牌区（应用图标、`TsubasaX`、状态点、“{状态} · {入站模式}”副标题）、导航项 `概览 / 策略 / 规则 / 连接 / 日志`（“连接”在运行中显示活跃连接计数）、底部 `设置` 入口。折叠后隐藏侧边栏，折叠状态持久化。
- **反馈分层**：Toast（`gpui-kit` `Notification`）在窗口顶部居中显示，约 3 秒后自动消失，同一时刻只显示一条；需要用户处理的问题（UAC 授权、特权服务异常、版本不一致）使用右下角常驻 Banner，带操作按钮与关闭按钮。
- **确认对话框**：不可恢复的操作（删除订阅及其节点、删除节点、断开全部连接）弹确认框，标题写明对象，确认按钮写明动作；删除单条规则不弹确认。

### 2.4 页面结构

| 页面 | 结构 |
|---|---|
| 概览 | 两列网格：状态控制卡（计时、电源按钮、入站模式）与链路拓扑卡一行；实时活动（60 柱上下镜像，停止后显示上次会话）一行；快捷出口与本地接入一行；服务可达性卡（Windows 独有）位于末行 |
| 策略 | 分段 `策略组 / 订阅与节点`；策略组卡最多 3 张，下方为所选组的 3 列节点磁贴，支持筛选与按延迟排序 |
| 规则 | 分段 `自定义规则 / 规则集`；6 列表格（启用、序号、类型、匹配条件、备注、出口动作），支持搜索、编辑、调整优先级 |
| 连接 | 分段 `全部 / 代理 / 直连` + 搜索；4 列可排序表格 + 右侧可折叠详情面板（宽 262 px） |
| 日志 | 级别分段 + 关键字过滤 + 暂停 / 清空 / 导出诊断包；等宽日志流，内存上限 1000 条 |
| 设置 | 主窗口内页面，左侧切换 5 个分区：常规 / 代理与网络 / DNS 与规则 / 特权服务与修复 / 关于与更新 |

### 2.5 键盘快捷键

macOS 的 `⌘` 映射为 `Ctrl`。`Ctrl+Alt` 组合在部分键盘布局上等同于 `AltGr`，不用于应用快捷键。

| 命令 | 快捷键 |
|---|---|
| 切换到概览 / 策略 / 规则 / 连接 / 日志 | `Ctrl+1` … `Ctrl+5` |
| 打开设置 | `Ctrl+,` |
| 显示或隐藏侧边栏 | `Ctrl+B` |
| 启动 / 停止代理 | `Ctrl+K` |
| 刷新订阅 | `Ctrl+R`、`F5` |
| 全部节点测速 | `Ctrl+Shift+T` |
| 复制终端代理命令 | `Ctrl+Shift+C` |
| 修复网络 | `Ctrl+Shift+F` |
| 聚焦当前页搜索框（连接、日志、规则） | `Ctrl+F` |
| 断开全部连接（连接页） | `Ctrl+Shift+X` |
| 对话框取消 / 确认 | `Esc` / `Enter` |

### 2.6 Windows 本地化能力

- **终端代理命令**：提供 PowerShell（`$env:HTTP_PROXY=...`）、CMD（`set HTTP_PROXY=...`）与 Git Bash（`export ...`）三种格式，格式在设置中选择。
- **系统托盘**：沿用原生托盘菜单，菜单项与 macOS 菜单栏弹窗对齐（代理总开关、出站模式、系统代理 / TUN、默认出口、复制终端代理命令、刷新订阅、修复网络、主窗口、设置、退出）。
- **规则**：进程规则支持选取本地 `.exe` 文件并预填进程名。
- **多语言**：保留简体中文与英文两套文案。

---

## 3. 全生命周期与性能 / 能耗 / 磁盘红线

| 维度 | 目标基线 | 工程保障措施 |
|---|---|---|
| **冷启动** | ≤ 1.0 s 显示首帧 | Helper 探测与配置加载在后台运行时线程执行，不阻塞 UI 线程 |
| **空闲态 CPU** | 窗口最小化或隐藏到托盘时无周期性重绘 | `AppController::set_ui_visible(false)` 暂停 UI 侧同步；Control API 拉取按“可见页面”订阅，离开页面即停止对应轮询 |
| **数据拉取节奏** | 与 macOS 订阅计划一致 | 流量推送仅在概览可见时订阅；连接快照仅在连接页与概览拉取；日志流仅在日志页订阅；策略组快照仅在策略页拉取 |
| **渲染失效隔离** | 高频数据不触发整窗重建 | 仅在 `revision` 变化或概览计时秒数变化时 `cx.notify()` |
| **内存占用** | 空载 UI ≤ 80 MiB | 日志内存上限 1000 条；连接表与日志使用虚拟列表 |
| **磁盘配额** | 日志 ≤ 50 MiB、规则集缓存 ≤ 32 MiB、诊断包 ≤ 20 MiB | `DEFAULT_LOG_RETENTION_BYTES`、`DEFAULT_RULESET_CACHE_BUDGET_BYTES`、`MAX_DIAGNOSTIC_BUNDLE_BYTES`（[model.rs](../../desktop/crates/tsubasax-windows-ui/src/model.rs)） |
| **异常恢复** | Helper 崩溃后网络设置可回滚 | `RepairNetwork` 命令与 Helper 崩溃自愈逻辑，UI 仅负责触发与展示结果 |
| **安装与卸载** | 无残留 | 原生安装 / 卸载向导（`--install-wizard` / `--uninstall-wizard`），卸载时注销 `TsubasaXHelper` 服务、清理开机自启与系统代理 |

---

## 4. 本地开发与验收

### 4.1 本地快速失败命令顺序

Windows 主机默认未安装 `make`，以下命令在 PowerShell 中执行：

```powershell
Set-Location desktop
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo nextest run --workspace
cargo build -p tsubasax-helper -p tsubasax-windows-ui
```

`core/` 无本地产物或有变更时，先构建核心：

```powershell
Set-Location core
go run ./cmd/build-libtsubasax -target desktop -platform windows/amd64 -version dev
```

### 4.2 便携沙盒启动

与 `Makefile` 的 `dev/stage-client` 目标等价：

```powershell
New-Item -ItemType Directory -Force .dev-run/client | Out-Null
Copy-Item -Force desktop/target/debug/tsubasax-windows-ui.exe, desktop/target/debug/tsubasax-helper.exe .dev-run/client/
Copy-Item -Force core/dist/tsubasax-core-windows-amd64.exe .dev-run/client/tsubasax-core.exe
Copy-Item -Force assets/brand/tsubasax.ico .dev-run/client/
New-Item -ItemType File -Force .dev-run/client/.portable | Out-Null
Set-Location .dev-run/client; $env:RUST_LOG = "info"; ./tsubasax-windows-ui.exe
```

### 4.3 截图验收

`gpui_kit::driver` 的截图能力仅支持 macOS 与 Linux。Windows 上使用 Win32 `PrintWindow`（`PW_RENDERFULLCONTENT`）截取窗口，逐页核对浅色与深色主题、窗口最小尺寸（880×580）、侧边栏折叠态以及 125% / 150% 缩放下的截断与错位。

### 4.4 验收门禁（Definition of Done）

1. `cargo fmt --check`、`cargo clippy -D warnings`、`cargo nextest run --workspace` 与 `cargo build` 在 Windows 本机全部通过，`ci.yml` 中 `rust-check` 与 `rust-check-windows` 绿灯。
2. 所有页面完成浅色与深色截图核对，无布局错位、文字截断、仅凭颜色区分状态的问题。
3. 键盘可完成导航、启停代理与对话框确认取消；`Esc` 关闭最上层浮层并把焦点还给触发控件。
4. 最小化到托盘后无周期性重绘与无效轮询，空载 UI 内存不超过 80 MiB。
5. 完成独立 Subagent Code Review 并清零全部 P0/P1 缺陷。

---

## 5. 核心源码入口

- **窗口与壳层**：[app.rs](../../desktop/crates/tsubasax-windows-ui/src/app.rs)、[ui/mod.rs](../../desktop/crates/tsubasax-windows-ui/src/ui/mod.rs)、[ui/theme.rs](../../desktop/crates/tsubasax-windows-ui/src/ui/theme.rs)、[ui/components.rs](../../desktop/crates/tsubasax-windows-ui/src/ui/components.rs)
- **状态与命令**：[runtime.rs](../../desktop/crates/tsubasax-windows-ui/src/runtime.rs)、[control_api.rs](../../desktop/crates/tsubasax-windows-ui/src/control_api.rs)、[model.rs](../../desktop/crates/tsubasax-windows-ui/src/model.rs)
- **平台集成**：[platform_win.rs](../../desktop/crates/tsubasax-windows-ui/src/platform_win.rs)（托盘、开机自启、服务注册）、[setup_engine.rs](../../desktop/crates/tsubasax-windows-ui/src/setup_engine.rs)（安装 / 卸载）

---

## 6. 一手参考资料

- [GPUI Kit Design Guides](https://gpui-kit.com/docs/design-guides.md)、[GPUI Kit Coding Guides](https://gpui-kit.com/docs/coding-guides.md)
- [Title bar customization — Microsoft Learn](https://learn.microsoft.com/windows/apps/develop/title-bar)、[Title bar design — Microsoft Learn](https://learn.microsoft.com/windows/apps/design/basics/titlebar-design)
- [Typography in Windows — Microsoft Learn](https://learn.microsoft.com/windows/apps/design/signature-experiences/typography)
- [Keyboard accelerators — Microsoft Learn](https://learn.microsoft.com/windows/apps/design/input/keyboard-accelerators)
- [Notification area — Microsoft Learn](https://learn.microsoft.com/windows/win32/shell/notification-area)
- [PrintWindow function — Microsoft Learn](https://learn.microsoft.com/windows/win32/api/winuser/nf-winuser-printwindow)
