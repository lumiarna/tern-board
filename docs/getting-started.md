# 新手使用指南

本指南带你从零安装并跑通 `tern-mdboard`，覆盖**纯 Markdown 看板**与**连接 `omp` Agent + Git Worktree** 两种使用姿势，以及常见配置范式与踩坑排查。

> 专有术语定义见 [GLOSSARY.md](../GLOSSARY.md)，完整任务语法见 [docs/references/task-syntax.md](./references/task-syntax.md)，泳道与完成收口规则见 [docs/references/workflow.md](./references/workflow.md)。

---

## 1. 两种使用姿势与环境要求

`tern-mdboard` 支持按需渐进启用能力，你可以先以纯 Markdown 看板开始，再逐步接入 AI Agent 与 Worktree：

| 模式 | 所需环境 | 解锁能力 |
| --- | --- | --- |
| **轻量看板模式** | **Tern**（必需，macOS / Linux / Windows 桌面端） | 多维看板（优先级 / 标签 / 日期三视图）、拖拽改优先级与合并任务、快捷改期、同 Block 编辑、直写 Markdown（兼容 Obsidian Tasks） |
| **Agent 联动模式** | 额外安装 **`omp` CLI** | 从卡片一键启动/关联 Agent 会话、实时状态高亮（等待输入 / 工作中 / 空闲 / 待验收）、看板「AI 排优先级」、`⚡` 自动派发、`🤖` 模型覆盖 |
| **Worktree 闭环模式** | 额外安装 **`wt`（Worktrunk CLI）** | 一键创建独立 Git Worktree 分支并迁移会话上下文、完成任务时自动串行 `wt merge` 合并清理分支 |

> **平台说明**：支持 **macOS / Linux / Windows** 桌面端 Tern；iOS 暂不支持。  
> **Worktree 零目录约定**：插件直接读取 Git 原生 `.git` / `.git/worktrees/*` 元数据识别分支归属与活跃会话目录，兼容 Worktrunk 默认兄弟目录、任意自定义 `worktree-path` 以及原生 `git worktree add`；若将 Worktree 放在仓库内部，扫描器也会自动跳过嵌套的 Git Worktree 目录。

---

## 2. 安装插件

### 方式一：通过 GitHub 直接安装（推荐）

```sh
tern plugin install github.com/lumiarna/tern-mdboard
```

后续升级到最新版本：

```sh
tern plugin install github.com/lumiarna/tern-mdboard --force
```

### 方式二：从本地目录安装或开发链接

```sh
# 本地克隆后安装
tern plugin install ./tern-mdboard

# 或以软链接方式加载（适合本地开发调试）
tern plugin link ./tern-mdboard
```

安装完成后，可在 Tern 中执行 `tern plugin list` 确认 `board` 插件已加载。

---

## 3. 五分钟跑通第一块看板

下面以“单个项目目录 + `TASKS.md`”跑通最小闭环（无需 `omp` 或 `wt`）：

### 第一步：进入项目根目录并打开看板

在 Tern 中打开你项目的根目录终端（注意：`tern-mdboard` **仅识别当前工作目录下的 `.tern/mdboard.json`，不会向上层父目录回溯**），打开命令面板并运行：

```text
MD Board: 打开看板
```

### 第二步：在配置浮层保存配置

首次打开时，由于尚未创建 `.tern/mdboard.json`，看板会自动弹出**可视化配置浮层**：

1. **收件箱文件（`sync.inbox_path`）**：默认已填入 `TASKS.md`（相对当前项目根目录，也可填 `~/Notes/Inbox.md`）。
2. **扫描路径（`sync.scan_paths`）**：初次使用可先留空（留空时默认只扫描收件箱文件）。
3. 其余可选字段保持默认即可，点击底部保存按钮。

保存后插件会自动生成 `.tern/mdboard.json` 并立即完成首次扫描。

### 第三步：创建并编辑第一条任务

1. 点击看板右上角 **「新建任务」**（或在命令面板运行 `MD Board: 新建任务`），输入任务标题并确认。
2. 卡片会立即出现在看板中，同时项目根目录的 `TASKS.md` 顶部会自动头插一行标准 Markdown 任务，例如：
   ```markdown
   - [ ] 梳理首版发布清单 ➕ 2026-12-25 🆔 1
   ```
3. 点击选中这张卡片，可以：
   - 在泳道行直接切换 `Backlog` / `Ready` / `Doing` / `Review`；
   - 点击快捷按钮将「截止」或「计划」设为「今天」「明天」或 `+7d`；
   - 再次点击或进入同 Block 编辑抽屉，修改标题、日期、标签、备注与周期规则。
4. 切回任意编辑器（或 Obsidian）修改 `TASKS.md` 后，点击看板工具栏 **「同步」** 图标按钮（刷新图标）或等待周期扫描（默认 `5m`），改动会实时同步到看板。

---

## 4. 日常排期与看板交互

### 三视图与聚焦范围

- **视图切换**：工具栏左侧支持切换 **优先级**、**标签**、**日期** 三种瀑布流视图。
- **范围筛选**：在「优先级」与「标签」视图下，可按 `全部`、`今天`、`明天`、`7 天内` 快速收窄待办范围。
- **未开始与已完成开关**：工具栏提供默认关闭的 `未开始 (N)`（开始日期 `🛫` 晚于今天）与 `已完成 (N)` 勾选框，按需展开。
- **硬截止保护**：截止日期 `📅` 为今天或已逾期的任务属于 **Hard Deadline（硬截止）**，不受范围筛选或未开始开关隐藏。

### 拖拽操作

- **跨大组拖拽**：直接将卡片拖到目标优先级分组或标签分组，即刻写回源 Markdown。
- **合并任务**：在同一分组（或同大组内跨优先级子组）将卡片拖放到另一张卡片上，可选择合并任务——原卡片的正文、标签、会话/分支与缺失属性会并入目标卡片，并删除原卡片。

### AI 排优先级（需要 `omp` CLI）

1. 确保终端中可直接运行 `omp -p` 并已配置默认可用模型。
2. 点击看板工具栏 **「AI 排优先级」**（带原生星芒图标），选择评估范围（未分配优先级的任务 / 当前视图全部未完成任务），可选填本次排序偏好说明。
3. AI 分析完成后会展示带理由的预览列表，**所有建议仅在你勾选确认后才批量写回源文档**。

---

## 5. 进阶：联动 `omp` Agent 与 Git Worktree

### 启动与绑定会话

1. **普通会话开工**：选中任意未完成卡片，点击 **「新建会话」**。插件会将源任务推进至 `Doing`（`[/]`），拉起 `omp` Agent Pane 并把任务标题与正文草稿粘贴到输入框；你确认回车启动后，插件自动捕获会话 UUID 与标题并写回任务正文：
   ```markdown
   - [/] 修复登录态刷新竞态 ➕ 2026-12-25 🆔 2
       💬 0195a1b2-xxxx-xxxx-xxxx-xxxxxxxxxxxx 修复登录态刷新竞态
   ```
2. **从已有对话补建或关联任务**：如果你已在 `omp` Agent 窗格直接开始干活，可在底部状态栏或命令面板运行 `MD Board: 新建任务`（以当前会话标题补建任务并落入 `Doing`），或运行 `MD Board: 关联任务` 将当前会话直接挂到看板中已有的未完成任务（`Backlog`/`Ready` 自动推进至 `Doing`）。
3. **从看板手动关联已有会话**：选中卡片点击 **「关联会话」**，可从当前项目及 Worktree 的历史 `omp` 会话中挑选绑定（`Backlog`/`Ready` 同步推进至 `Doing`）。
4. **状态高亮与直达**：绑定活跃会话的卡片左侧会按状态高亮（等待输入 / 工作中 / 空闲 / 待验收），点击卡片上的会话条目即可直接切到对应 Agent Pane。

### Worktree 隔离与中途升级

- **直接建 Worktree 开工**：选中卡片点击 **「新建 Worktree」**，输入分支名后插件会调用 `wt switch --create` 在独立目录建分支并写入 `🌿 <branch>`，随后在新分支目录启动 `omp`。
- **普通会话中途升级**：如果你先用普通会话调研方案，确认要改代码时，直接在那个 `omp` 窗格运行 `MD Board: 新建 Worktree`（或点击底部状态栏对应按钮），插件会建好分支并自动把当前会话迁移过去续跑。

### 一键完成收口

当任务完成时，通过以下任一入口触发收口：
- 看板选中卡片（或编辑层）泳道行右侧的 **`✓ Done`** 按钮；
- 在已关联任务的 `omp` 窗格点击底部状态栏 **「完成任务」** 或在命令面板运行 `MD Board: 完成任务`。

插件会自动按顺序完成：
1. 若任务绑定了 `🌿 <branch>`，串行调用 `wt merge` 合并并清理分支（若遇合并冲突则保留原泳道与现场，并自动新开 `omp` 会话协助排障）；
2. 关闭已关联的存活 Agent Pane；
3. 将源任务写为 `[x]` 并补上 `✅ YYYY-MM-DD`，若配置了 `🔁`（受控周期规则）与 `🏁 keep / delete`，在同一次写入中原子生成下期任务并按需清理本期。

> 已完成任务如需返工，勾选顶部 `已完成 (N)` 后点击卡片泳道行任意活跃泳道（`Backlog` / `Ready` / `Doing` / `Review`）即可重开并自动清除 `✅`。

### 进阶标题行标记速览

在任务标题行中可直接写（或在同 Block 编辑抽屉中配置）：

- `⚡` 或 `⚡ 09:30`：到达计划/开始日期与时刻后，扫描完成自动拉起 `omp` 会话并提交任务提示词（精度随 `sync.scan_interval` 周期与手动同步触发）。
- `🤖 <model>`：覆盖该任务启动 `omp` 时使用的模型（如 `🤖 slow` 或 `🤖 provider/model-id:high`），非法模型会直接报错拦截。
- `🔁 every day` / `🔁 every weekday` / `🔁 every 2 weeks on Friday`（均可选附加 `when done`）：完成收口时自动接力续建下一期。
- `🏁 delete`：完成收口时自动删除本期任务块（搭配 `🔁` 时原地替换为下期）。

---

## 6. 两种典型配置范式

配置文件始终位于 `<项目根目录>/.tern/mdboard.json`，可随时通过看板工具栏 **「配置」** 图标按钮（齿轮图标）可视化编辑。

### 范式 A：单仓库独立任务文件（最简）

适合把任务直接放在当前代码仓库内的 `TASKS.md`：

```json
{
  "sync": {
    "inbox_path": "TASKS.md"
  }
}
```

### 范式 B：多项目共享 Obsidian Vault + 标签路由

适合将所有项目的任务统一放在共享笔记库（如 `~/Notes/Tasks`），通过标签区分项目，并把不同标签的任务路由到不同代码仓与 Tern Session：

```json
{
  "sync": {
    "inbox_path": "~/Notes/Inbox.md",
    "scan_paths": ["~/Notes/Tasks", "./docs/todo.md"],
    "exclude_tags": ["#archive", "#someday/*"],
    "scan_interval": "5m"
  },
  "agent": {
    "cwd": ".",
    "tag_sessions": {
      "#backend": { "session": "api", "cwd": "~/Workspace/api" },
      "#frontend": { "session": "web", "cwd": "~/Workspace/web" }
    }
  }
}
```

关键字段说明：
- `sync.inbox_path`：看板新建任务的头插目标 `.md` 文件（写前会校验父目录已存在，不跨级自动建目录）；扫描时自动纳入。
- `sync.scan_paths`：额外扫描的目录或 `.md` 文件列表，支持 `~` 与相对项目根目录路径；留空时仅扫描 `inbox_path`。
- `sync.default_tag`（可选，单项目筛选专用，**与 `agent.tag_sessions` 互斥**）：看板新建任务自动附带该标签；配置后，所有扫描目标（含 `inbox_path`）仅同步包含该标签或其层级子标签的源任务。可视化配置表单在存在 ≥ 1 条非空 `agent.tag_sessions` 路由时禁止同时保存 `sync.default_tag`；若直接手改 `.tern/mdboard.json` 同时配置两者，看板保留既有扫描过滤行为并在顶栏显示警告提示引导修复。
- `sync.exclude_tags`：排除匹配的标签（支持 `*` 通配符与层级子标签，优先级高于 `default_tag`）。
- `sync.scan_interval`：后台周期扫描间隔，默认 `5m`，最小 `60s`（支持 `s` / `m` / `h` / `d`）。
- `agent.cwd`：启动 `omp` 时的默认工作目录，缺省为项目根目录。
- `agent.tag_sessions`：按任务标签路由到指定 `Tern Session` 与仓库目录。

---

## 7. 常见问题排查（FAQ）

**1. 为什么命令面板里找不到 `MD Board: 关联任务`、`编辑任务`、`新建 Worktree`、`完成任务`？**  
这 4 条上下文门控命令按当前聚焦窗格状态动态显示（避免误操作无关窗格）：`MD Board: 关联任务`（及状态栏「新建任务」「关联任务」按钮）仅在聚焦**已有落盘活跃会话且未关联任务的本地 `omp` Agent 窗格**时显示；`MD Board: 编辑任务`、`新建 Worktree`、`完成任务` 仅在聚焦**已关联任务的本地 `omp` Agent 窗格**时显示（已完成任务还会隐藏后两条）。平时在看板内直接点击卡片操作条与编辑抽屉即可完成相同操作。

**2. 我明明在仓库根目录配了 `.tern/mdboard.json`，为什么在子目录运行 `MD Board: 打开看板` 提示未配置？**  
设计上 `tern-mdboard` 严格只检查当前 `<cwd>/.tern/mdboard.json`，**不会向父目录回溯**（防止多个嵌套目录误挂到错误看板）。请切回项目根目录打开看板，或在已打开的看板 Tab 中操作。

**3. 为什么不能直接把卡片拖进 `Done`，或者泳道里 `Done` 单独隔开？**  
进入 `Done` 受单向完成门禁保护，必须走 `✓ Done` 或 `MD Board: 完成任务`，以确保关联 Worktree 分支被安全合并、存活窗格被清理以及 `🔁` / `🏁` 规则原子执行，避免半成品状态残留。

**4. 新建任务时报错提示父目录不存在？**  
`tern-mdboard` 写入 `sync.inbox_path` 前会校验父目录存在性，且有意不跨级自动建目录（防拼写错误污染磁盘）。请先手工创建目标目录，或在「配置」中修正 `sync.inbox_path`。

**5. Markdown 代码块里的 `- [ ] 示例` 被扫描成了真实任务并加上了 `🆔`？**  
常规扫描器不跳过围栏代码块（` ``` `）或 HTML 注释。避免在被扫描目录的文档示例里写带匹配标签的 `- [ ]`，或将该目录/标签加入 `sync.exclude_tags`、改为仅扫描专门的任务目录。

**6. Worktree 创建后，会话没有自动关联或标签未自动匹配？**  
确认该 Worktree 目录内存在正常的 Git `.git` 指针文件且指向当前已注册看板的主仓库（`git worktree list` 中可见），并确认对应的主仓库已通过 `MD Board: 打开看板` 或 `agent.tag_sessions` 注册。若在外部终端手工新建了 Worktree，切回聚焦该 `omp` 窗格即可触发即时识别。

**7. 如何清理长期积压的已完成任务？**  
点击看板工具栏 **「配置」** 图标按钮，在 **「维护操作」** 分区点击 **「清理已完成任务」**。系统会先计算完成日期（`✅ YYYY-MM-DD`）满 30 天的任务列表并要求二次确认，同时自动跳过仍有存活会话或存在重复 ID 的任务。

---

## 下一步阅读

- 领域术语表：[GLOSSARY.md](../GLOSSARY.md)
- Obsidian Tasks 兼容矩阵与写回细节：[docs/references/task-syntax.md](./references/task-syntax.md)
- 泳道流转、冲突恢复与清理契约：[docs/references/workflow.md](./references/workflow.md)
- 架构分层与扩展接入：[ARCHITECTURE.md](../ARCHITECTURE.md)
