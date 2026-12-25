<p align="center">
  <img src="./assets/readme/hero.svg" width="100%" alt="tern-board：纯 Markdown 任务直连 Tern 多维看板，串联 omp 会话与 Worktree 自动收口">
</p>

**tern-board** 是面向 Tern 与 Markdown/Obsidian 工作流开发者的原生任务插件，在终端内将排期、AI 编码与分支收口统一到纯文本笔记：

- **Obsidian 兼容直写**：直接读写本地 `.md`，支持 13 项标准属性与 5 泳道映射（[语法参考](./docs/references/task-syntax.md)）。
- **多维看板**：优先级、标签、日期三视图瀑布流，支持硬截止曝光、拖拽合并、同 Block 编辑与 AI 排优先级。
- **`omp` Agent 联动**：卡片直达 `Agent Pane` 并实时显示状态，支持 `#tag` 路由、`🤖` 模型覆盖与 `⚡` 自动派发。
- **Worktree 原子收口**：支持独立分支开工或中途迁移，`✓ Done` 串行 `wt merge`、关闭 `Agent Pane` 并执行 `🔁`/`🏁`，冲突时保留现场排障（[工作流参考](./docs/references/workflow.md)）。

> 第一次上手推荐直接看 **[新手使用指南](./docs/getting-started.md)**，5 分钟跑通最小看板并了解 Worktrunk 目录约定与排查方法。

## 工作方式：一条 Markdown 任务的闭环

<p align="center">
  <img src="./assets/readme/workflow.svg" width="100%" alt="任务闭环：Markdown 记录排期 → 拉起 omp 会话（Doing）→ Worktree 隔离开发 → 点击 ✓ Done 合并清理并按需续建">
</p>

看板里的每次拖拽、排期与状态推进都直接写回你的源 `.md` 文件，在 Obsidian 或任意编辑器里看到的始终是同一份纯文本：

```markdown
# 1. 在看板新建任务：头插到收件箱文件（默认 TASKS.md）
- [ ] 梳理首版发布清单 ➕ 2026-12-25 🆔 A1

# 2. 从卡片启动 omp 会话并关联 Worktree：推进到 Doing，写回会话与分支元数据
- [/] 修复登录态刷新竞态 ⏫ 📅 2026-12-25 #auth 🆔 A12
    💬 0195a1b2-xxxx-xxxx-xxxx-xxxxxxxxxxxx 🌿 feat/auth 修复登录态刷新竞态

# 3. 点击 ✓ Done 完成收口：自动合并清理分支、关闭窗格，剥离 🌿 并补上 [x] 与 ✅
- [x] 修复登录态刷新竞态 ⏫ 📅 2026-12-25 ✅ 2026-12-25 #auth 🆔 A12
    💬 0195a1b2-xxxx-xxxx-xxxx-xxxxxxxxxxxx 修复登录态刷新竞态
```

## 设计边界

`tern-board` 在人机协同边界上坚持克制与确定性，以下取舍均为有意设计：

- **Markdown 是唯一事实源**：不引入私有任务数据库或副本；遇到重复 `Task ID` 或并发修改冲突时立即拦截写入并刷新盘面，绝不静默覆盖源文档。
- **人类拍板，Agent 不反向改看板**：不向 Agent 开放修改泳道、拆卡或归档写权限；Agent 只消费上下文并在终端执行，阶段推进与完成收口始终由人掌控。
- **真实终端现场优先**：立足 Tern 原生 `Agent Pane` 直接对话、随时介入，而非无头后台黑盒调度。
- **AI 严守预览确认边界**：AI 只生成优先级建议，不代改日期、新建或归档任务，未经勾选确认绝不写回。
- **派发与续建按门控触发**：`⚡ HH:MM` 按 `sync.scan_interval`（默认 `5m`、最小 `60s`）与手动同步评估，不承诺秒级唤醒；周期续建只认 `when done` 受控子集，其余规则原样保留并告警。

## 安装与快速开始

| 依赖 | 必需性 | 适用范围 |
| :--- | :---: | :--- |
| Tern（macOS / Linux 桌面端） | 必需 | 运行纯 Markdown 多维看板与全部命令 |
| `omp` CLI | 可选 | 启动/关联 `Agent Session`、`✨ AI 排优先级`、`⚡` 自动派发 |
| `wt`（Worktrunk CLI） | 可选 | 创建与串行合并清理独立 Git Worktree 分支 |
| Lune | 仅开发测试 | 运行本地单元测试与架构门禁 |

### 安装插件

在终端通过 Tern CLI 直接从 GitHub 安装（后续升级加 `--force` 覆盖安装）：

```sh
tern plugin install github.com/lumiarna/tern-board
```

安装后可运行 `tern plugin list` 确认 `board` 已加载。本地路径安装与开发软链接见下方折叠说明。

### 打开并保存看板配置

1. 在 **项目根目录** 的终端里打开 Tern 命令面板，执行 `Board: 打开看板`。
2. 首次打开会自动弹出**可视化配置浮层**：收件箱默认 `TASKS.md`，扫描路径可先留空，直接点击保存即生成 `.tern/board.json` 并完成首次同步。
3. 已配置项目可点击工具栏「同步」右侧的 **「配置」**，随时修改任务源、标签过滤、Agent 路由与维护项。

> 注意：插件只读取当前工作目录下的 `.tern/board.json`，**不会向父目录回溯**。多项目共享 Obsidian Vault 配置见[新手使用指南第 6 节](./docs/getting-started.md#6-两种典型配置范式)。

### 开始排期与推进

- **日常排期**：在「优先级 / 标签 / 日期」三种视图间切换，拖拽卡片改优先级或标签、快捷改期；在 Obsidian 或本地编辑器修改 Markdown 后，点工具栏「同步」或等待周期扫描即可刷新看板。
- **接入 Agent（需 `omp` CLI）**：选中卡片点击「新建会话」，插件自动拉起 `Agent Pane`、粘贴任务草稿并写回 `💬` `Agent Session Link`；或在标题写 `⚡` 让满足计划/开始日期与时刻门控的任务自动派发。
- **接入 Worktree 闭环（额外需 `wt`）**：Worktrunk 的 `worktree-path` 必须配置为仓库内固定模板：

  ```toml
  worktree-path = ".worktrunk/worktrees/{{ branch | sanitize }}"
  ```

  配置后，卡片上的「新建 Worktree」即可在独立分支开工，结束后点击 **`✓ Done`** 自动合并收口。详见[新手指南第 1 节](./docs/getting-started.md#1-两种使用姿势与环境要求)。

<details>
<summary><strong>本地开发、软链接调试与测试（点击展开）</strong></summary>

本地克隆仓库后，可从父目录或替换为实际克隆路径安装；开发调试推荐软链接加载：

```sh
# 本地安装（./tern-board 指向本地克隆目录）
tern plugin install ./tern-board

# 开发调试用软链接
tern plugin link ./tern-board
```

本地测试基于 [Lune](https://lune-org.github.io/docs) 运行（零 Tern 宿主依赖，包含 COLA 架构门禁）：

```sh
# 全部单测与架构门禁
lune run tests/run_all.luau

# 单个测试文件（不含 .luau 后缀）
lune run tests/run_one.luau board_test
```

</details>

## 文档导航

- 新手从零上手与排查：[docs/getting-started.md](./docs/getting-started.md)
- 领域术语表：[GLOSSARY.md](./GLOSSARY.md)
- Obsidian 任务语法矩阵与扩展规范：[docs/references/task-syntax.md](./docs/references/task-syntax.md)
- 泳道状态机、命令入口、冲突恢复与清理契约：[docs/references/workflow.md](./docs/references/workflow.md)
- 系统架构、COLA 分层与扩展契约：[ARCHITECTURE.md](./ARCHITECTURE.md)

## 许可证

本项目采用 [MIT License](./LICENSE) 开源。
