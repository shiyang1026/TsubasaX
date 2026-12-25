# Git Commit 规范

本规范基于 [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/) 与 [Chris Beams: How to Write a Git Commit Message](https://cbea.ms/git-commit/) 制定，用于保持提交历史清晰、支持语义化版本判定与自动化变更日志生成。

## 提交消息格式

提交消息统一使用英文编写，结构如下：

```text
<type>(<scope>): <subject>

[optional body]

[optional footer(s)]
```

- **Header（必填）**：由 `type`、可选 `scope` 与 `subject` 组成，单行长度控制在 50 字符以内，上限 72 字符。
- **空行分隔**：存在 `body` 或 `footer` 时，与前一段之间保留一个空行。
- **Body（可选）**：当 Header 已完整表达变更含义时省略 Body；仅在需要说明变更背景、设计取舍或影响范围时补充，每行折行不超过 72 字符。
- **Footer（可选）**：用于声明破坏性变更或关联 GitHub Issue。

## 字段定义

### Type（全小写）

| Type | 用途 |
| :--- | :--- |
| `feat` | 新增功能 |
| `fix` | 修复缺陷 |
| `refactor` | 代码重构（无外部行为变更） |
| `perf` | 性能优化 |
| `test` | 新增或修改测试 |
| `docs` | 文档变更 |
| `ci` | CI/CD 工作流与构建配置变更 |
| `build` | 构建系统或外部依赖变更 |
| `chore` | 其余维护性变更 |
| `revert` | 回滚历史提交 |

### Scope（与 Monorepo 目录对齐）

`scope` 选用小写目录或子系统名：`core`、`server`、`desktop`、`apple`、`android`、`deploy`、`ci`、`docs`。跨多个顶层目录时可省略 `scope`。

### Subject 规则

- 使用祈使句（Imperative Mood），使句子可接在 “If applied, this commit will ...” 之后（例如 `add`、`fix`、`remove`，禁用 `added`、`fixes`）。
- 开头小写，结尾不加句号。
- 描述具体变更内容，禁用 `update`、`fix bug` 等空泛词组。

### Body 与 Footer 规则

- Body 说明变更动因（Why）与行为影响（What），避免逐行复述代码 diff。
- **破坏性变更**：在 `:` 前加 `!`（如 `feat(core)!: replace ipc framing`），并在 Footer 中以 `BREAKING CHANGE:` 说明迁移方式。
- **关联 Issue**：存在对应 Issue 时在 Footer 标注 `Closes #<id>`、`Fixes #<id>` 或 `Refs #<id>`，禁止编造编号。
- **禁止 AI 署名**：提交消息中禁止附加任何 AI 助手或机器人的 `Co-authored-by:` 尾注。

## 原子化与提交前要求

- 每次提交聚焦单一独立目标，不相关的修改拆分为独立提交。
- 提交前核对 `git diff`，确认变更范围与 `type`/`scope` 一致且通过本地验证。

## 示例

```text
feat(core): add tsubasa outbound adapter
```

```text
fix(desktop): restore system proxy on helper crash

Persist pre-connect proxy settings before enabling TUN or system proxy
so unexpected process termination cleanly rolls back host network state.

Fixes #14
```

```text
refactor(server)!: switch control api auth to bearer token

BREAKING CHANGE: tsubasax-ctl now requires --token or TSUBASAX_CONTROL_TOKEN when
connecting to tsubasax-control.
```
