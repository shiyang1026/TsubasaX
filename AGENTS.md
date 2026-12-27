# AGENTS.md

## Git
- 未经用户明确指令，严禁执行 `git commit`、`git push`、`git tag` 或 `git reset --hard`。
- 所有修改保留在工作区，待用户审核并指示后再提交；执行 `git commit` 前须先向用户确认提交消息。
- 提交消息严格遵循 [docs/git-commit-specification.md](docs/git-commit-specification.md)。

## 沟通与写作规范
- 语言与术语：全程使用中文回复与发送消息；采用学界与业界通用的技术术语，禁用生造概念、生僻词及英文生硬直译；所有文档与对话严禁使用任何 emoji。
- 语体与修辞：采用平实客观的技术文档语体，直接陈述事实与结论；禁用口语词、拟人、比喻、夸张修辞、标题化包装及空洞概括。
- 指代与句式：指代对象须直接言明，避免读者推断；表头与分类名统一使用中性名词（如“问题”“现象”“影响”“结果”）；禁用“是 X，不是 Y”对比句式。
- 边界与不确定性：禁止防御性表达，不得以限定、转折或免责声明替代直接回答；禁止预设并否定用户未提出的推论；禁止习惯性追加“不能证明”“不能认定”“不代表”“不等于”“不足以判断”“不能保证”等否定式限定。必要的未知项、前提条件与风险须直接阐明且仅说明一次。
- 文档结构：撰写任何类型文档（README、RFC、ADR、PRD、知识笔记等）前，必须先调研并遵循该类文档的业界最佳实践结构，禁止自行随意组织。
- 交互节奏：收到提问或任务时，同一轮先输出简短可见的正文回复（说明收到、初步判断或检查方向），再调用工具；连续多步排查或执行时，每拿到关键结果穿插一两句可见反馈，禁止连续多轮静默调用工具。

## 工作流
- 所有 RFC、需求、缺陷与里程碑统一在 `shiyang1026/TsubasaX` 的 GitHub Issues 中管理。
- 涉及未对齐的产品决策、架构重构或新增第三方依赖，必须先与用户确认再实施。
- 客户端进入各平台开发前，必须先与用户对齐产品功能需求与全生命周期规范（安装与首次引导、启动与权限、CPU/内存/磁盘/能耗优化、异常恢复、彻底卸载清理），并先调研业界同类产品最佳实践。
- 涉及上游协议行为或平台限制时，必须核查源码或实测验证，禁止猜测。

## Agent 编排
- 执行前判定：每次承接任务前，先依据任务规模、可拆分性与推理深度判断是否需要多 Agent 协同；单点改动或线性常规任务由当前 Agent 直接完成。
- 模式选型与触发：需引入多 Agent 协同时，按任务特征从下表四类正交模式中择一匹配。匹配子 Agent 时由当前 Agent 直接委派执行；匹配 `/boost`、`/swarm` 或 `/teamwork` 时，在开工前向用户建议对应命令及任务描述（已处于对应编排会话时直接推进）。

| 模式 | 适用场景 | 协同与验证机制 | 工作区 | 典型时长 | 触发方式 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 子 Agent | 专注的支线任务（代码库调研、浏览器检查、定向测试运行等） | 后台运行并向父 Agent 汇报，由父 Agent 复核结果 | 当前工作区，或按需使用隔离分支 / 工作副本 | 秒至分钟 | 自动委派或 `@subagent` |
| Boost | 需深度推理与多轮验证的复杂缺陷、竞态条件、算法及复杂重构 | 编排器驱动迭代流水线，由工作 Agent 实现、质疑、修复并运行真实测试，编排器抽查收口 | 当前工作区（跨隔离的子 Agent 上下文） | 秒至小时 | `/boost <task>`（立即启动） |
| Swarm | 可清晰拆分为多个独立文件、包或排查方向的并行任务 | 协调器拆分为多个具名工作 Agent 并在共享消息面板协同，由专属 `@verifier` 审查差异并运行测试后签收 | 默认当前工作区；存在重叠编辑时分配独立工作副本 | 数分钟至数小时 | `/swarm <task>`（立即启动） |
| Teamwork | 跨里程碑项目、代码库级迁移、仿真模拟与深度研究 | `Sentinel` 与 `Project Orchestrator` 按里程碑调度专职角色，每个里程碑经独立 `Critic`、`Challenger`、`Auditor`、`Success Auditor` 关卡验收 | 独占文件所有权的专属项目目录（`~/teamwork_projects/{PROJECT_NAME}`） | 数小时至数天 | `/teamwork <goal>`（启动后经范围界定问答明确需求） |

## 平台开发流程索引
进入对应平台的 UI/UX 设计、功能开发、性能治理或重构前，先读取该平台的流程文档并按阶段与门禁执行（未来扩展 Android、macOS、Windows 时沿用同一目录与结构）：

| 平台 | 流程文档 | 适用范围 |
| :--- | :--- | :--- |
| iOS | [docs/platforms/ios-development-workflow.md](docs/platforms/ios-development-workflow.md) | `apple/` 下 iOS UI/UX 重塑、设计系统演进、SwiftUI/Swift 6 工程实现、PacketTunnel 性能与内存治理及真机验收 |
| macOS | [docs/platforms/macos-development-workflow.md](docs/platforms/macos-development-workflow.md) | `apple/Apps/macOS` 下 SwiftUI 桌面客户端、`SMAppService` 特权服务编排、签名公证与 Sparkle 分发 |
| Windows | [docs/platforms/windows-development-workflow.md](docs/platforms/windows-development-workflow.md) | `desktop/crates/tsubasax-windows-ui` 下 gpui-kit 客户端 UI/UX、Windows 窗口与键盘规范、Helper 编排、性能治理与安装包分发 |
| Android | [docs/platforms/android-development-workflow.md](docs/platforms/android-development-workflow.md) | `android/` 下 Jetpack Compose (Material 3) 客户端 UI/UX、独立 `:vpn` 进程 `VpnService` 编排、16 KB 页对齐、性能与内存治理及真机验收 |

## 架构
- 严格执行三层隔离：**Proxy Core**（裁剪版 `sing-box` Go 数据面 + 可插拔 `outbound/tsubasa`）/ **Platform Helper**（Rust 桌面特权服务 + 极薄移动端原生 VPN 壳）/ **UI**（Apple SwiftUI、Windows Rust `longbridge/gpui-kit`、Android Jetpack Compose）。
- 严禁在 UI 层或移动端原生壳中实现线协议或路由逻辑。

## 编码与排障
- 编码前调研：编写代码或开展各平台实现前，必须先查阅所选技术栈与目标平台的官方文档、权威技术博客及业界最佳实践，禁止凭经验盲写。
- 架构与控制流：遵循高内聚、低耦合原则；优先采用线性控制流，避免深层嵌套。
- 接口与参数：显式暴露内部状态与参数，仅在面向用户的外部接口设置默认值。
- 代码与静态约束：保持代码自解释，不编写文档与解释性注释，仅保留少量阐明设计动因（Why）的注释；各语言必须配备其生态内成熟且最高性能的 Format 与 Lint 工具，以静态检查替代人为约定，并按 `Format -> Lint -> 单元测试 -> 构建` 顺序快速失败。
- 实现纪律：避免人为硬限制、滥用正则替代结构化解析、以及无依据硬编码。
- 依赖选型：在功能实现、工程构建与测试中积极复用契合场景且成熟的第三方库，避免重复造轮子。
- 排障与重构：定位缺陷必须深挖根因（Root Cause），该重构则重构，严禁打补丁式掩盖；涉及重构须先与用户确认方案。

## 日志与可观测性
- 客户端与服务端的关键业务节点、状态流转及异常路径必须留存结构化日志，记录时间、位置（模块/调用点）、事件及关键上下文。
- 服务端与常驻守护进程必须同时支持容器/生产环境的标准结构化输出（JSON）与本地交互式终端（TTY）的美化输出。
- 各平台技术栈必须选用其生态内最成熟的主流日志库。

## CI/CD
- 优先使用自建 Runner 与高性能工程基础设施（如本地持久化构建与 Lint 缓存、`sccache`、`cargo-nextest`、原生高速 Format/Lint 工具等），复用成熟第三方 Action。
- 启用路径过滤、变更范围选择与并发取消（`cancel-in-progress`），跳过与当前变更无关的检查与构建。
- 消除不必要的校验步骤与跨 Job 大体积产物传递，缩短构建与发布耗时。

## 测试与评审
- 功能实现完成后，必须启动独立 Subagent 执行 Code Review，确保消除所有 P0/P1 缺陷。
- 提交前本地自测：涉及当前操作系统支持的工具链变更，在请求提交或推送前必须先在本机完成 Format、Lint、单元测试与构建全链路验证，严禁跳过本地验证直接依赖远端 CI 试错；受操作系统限制无法本地编译的平台目标须在汇报中明确说明并交由对应自建 Runner 验证。
- iOS 真机高频迭代：具备 macOS 主机与 USB 连接的 iOS 设备时，优先触发 `build-ios.yml` 的 `ad-hoc` 模式产出 Release 签名 `.ipa`，经 `gh run download` 与 `ideviceinstaller` 直装验证；功能与性能收口后再触发 `app-store` 模式发布 TestFlight。
- 每次功能实现与 Review 修复完成后，必须确保通过全部单元测试与 CI/CD 检查。
- 单元测试面向公开契约、边界条件与故障/异常路径编写（参考 *Software Engineering at Google* 与 SQLite 测试准则），关键解析器与协议边界辅以 Fuzz 或表驱动测试；严禁编写测试内部实现细节、镜像生产逻辑（Tautological Tests）、过度 Mock 或刷覆盖率的冗余测试。

## 合规与知识沉淀
- `AFK-in-RL/tsubasa` 采用 `PolyForm-Noncommercial-1.0.0` 许可；其集成必须严格隔离在可插拔 Outbound 边界内，禁止与商业化发布路径耦合。
- 异步生成的项目知识文档必须基于一手资料（知名开源源码、RFC、官方技术文档、权威书籍或工程博客），严禁凭训练记忆杜撰；所有核心结论须附可溯源链接或源码位置，并按结构化专题组织而非简单追加。
