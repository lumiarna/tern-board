本参考定义 `tern-mdboard` 的泳道复选框映射、命令执行契约、多分支合并恢复与 `Done` 归档清理守卫。专有术语沿用仓库 `GLOSSARY.md` 约定。

## 泳道与复选框映射

| Lane（泳道） | `Source Task` 复选框 | 状态定义 |
| :--- | :---: | :--- |
| Backlog | `- [ ]` | 待整理与排期的收集池 |
| Ready | `- [<]` | 意图明确、可随时启动的就绪队列 |
| Doing | `- [/]` | 执行中（含 Agent 编码与门禁自检） |
| Review | `- [?]` | 可选暂存泳道（非主链路必经阶段） |
| Done | `- [x]` / `- [X]` | 已完成（附 `✅ YYYY-MM-DD`） |

主链路为 `Backlog / Ready → Doing → Done`：任务通常从 `Doing` 直接点击 `✓ Done` 或运行 `MD Board: 完成任务` 进入收口，无需经过 `Review`。`Review` 不会由插件自动写入，仅来自手动切换泳道或外部 Markdown 源文件中的 `[?]`；当任务处于 `Review` 泳道且无可探测的关联会话运行状态时，卡片左侧状态条回退显示琥珀色（`board.agent-review`）。

## 状态流转与命令契约

```mermaid
flowchart TD
    IN["Backlog [ ] / Ready [<]"] -->|"新建会话 / 关联任务 / 关联会话 / ⚡ 自动派发"| DO["Doing [/] · Agent Pane"]
    IN -->|"新建 Worktree"| DW["Doing [/] · Worktree 🌿"]
    DO & DW -->|"可选暂存"| RV["Review [?]"]
    DO & DW & RV -->|"完成任务 (无 🌿)"| DN["Done [x] · 关 Pane"]
    DW & RV -->|"完成任务 (含 🌿)"| MG{"串行 wt merge"}
    MG -->|"全部成功"| DN
    MG -->|"冲突 / pre-merge 失败"| CF["保持原泳道与 🌿 · 新开 omp 排障"]
    CF -.->|"修复后重试"| MG
    DN -->|"清理已完成任务 (≥30天)"| CL["永久删除 Source Task"]
```

Tern 命令面板注册 6 条 `MD Board:` 命令（[commands.luau](../../lib/adapter/commands.luau)）；上下文门控命令与底部状态栏共享同一纯内存（`< 4ms`）可见性判定：

| 命令 | 可见时机 | 作用 |
| :--- | :--- | :--- |
| `MD Board: 打开看板` | 全局 | 打开当前项目看板（未配置或无有效扫描源时弹出配置浮层） |
| `MD Board: 新建任务` | 全局 | 单行输入头插写入收件箱；在未关联任务的 `omp` `Agent Pane` 执行时自动绑定 `Agent Session` 并落入 `Doing` |
| `MD Board: 关联任务` | 已有活跃会话且未关联任务的 `omp` `Agent Pane` | 将当前 `omp` `Agent Session` 绑定至目标看板中归属本仓库（或尚未归属仓库）的已有未完成任务；`Backlog`/`Ready` 自动推进至 `Doing`，按需自动补标并直写 `💬` |
| `MD Board: 编辑任务` | 已关联任务的 `omp` `Agent Pane` | 在看板同 Block 编辑层实时编辑当前任务 |
| `MD Board: 新建 Worktree` | 已关联未完成任务的 `omp` `Agent Pane` | 创建独立 Worktree 分支、迁移会话并写入 `🌿` |
| `MD Board: 完成任务` | 已关联未完成任务的 `omp` `Agent Pane` | 合并清理 Worktree 分支、标记完成并直写源任务 |

- **单向 `Done` 门禁与同构泳道行**：
  - **进入 `Done` 唯一管线**：未完成卡片进入 `Done` 仅走 `complete-task`，入口含命令面板 `MD Board: 完成任务`、卡片泳道行与编辑层的独立 `✓ Done` 按钮。普通泳道切换（`set-lane` / `editor-set-lane`）仅限 `Backlog`、`Ready`、`Doing`、`Review` 四个活跃泳道，禁止绕过收口直接写入 `Done`。在编辑层点击 `✓ Done` 时，系统先同步落盘未保存的标题、备注与时刻改动，再派发完成命令，不做前端乐观覆写。
  - **退出 `Done`（Reopen）**：勾开 `已完成 (N)` 后，在看板选中已完成卡片（展开泳道行）或编辑层点击任意活跃泳道即可直接 Reopen，自动剥离 `✅` / `❌`；不回滚或删除此前已生成的下期周期任务（对齐 Obsidian Tasks）。
- **派发开工（`Backlog / Ready` → `Doing`）**：在卡片或编辑层点击「新建会话」/「新建 Worktree」，或在已关联任务的 `omp` `Agent Pane` 触发 `MD Board: 新建 Worktree`。插件将 `Source Task` 推入 `Doing`（`[/]`），按 `#tag` 路由至目标 `Tern Session`（含 Worktree 时先建分支并直写 `🌿 <branch>`），再按可选的 `🤖 <model>` 构造 `omp` 命令（自动拆分 `--model` 与 `--thinking`）。随后插件粘贴标题与用户正文草稿（剥离 `💬`/`🌿`/`⚠️` 行，空标题时仅粘贴正文）；人工确认回车后，直写绑定 `💬 <uuid> [🌿 <branch>] [<title>]`。
- **关联已有任务 / 关联会话（`Backlog / Ready` → `Doing`）**：在未关联任务的本地 `omp` `Agent Pane` 点击状态栏「关联任务」或运行 `MD Board: 关联任务`，从目标看板按统一排序规则平铺展示的未完成非 Callout 任务中挑选目标（配置 `agent.tag_sessions` 时自动隐藏指向其他仓库目录或标签冲突的任务）；确认后直写 `💬 <uuid> [🌿 <branch>] [<title>]`、将 `Backlog` / `Ready` 推进至 `Doing`（`Doing` / `Review` 保持原泳道）、在唯一匹配具体 `#tag` 且无冲突时自动补标并保持焦点在当前窗格。看板卡片与编辑层的「关联会话」同步遵循相同的 `Backlog` / `Ready` → `Doing` 推进规则与 Callout 写回拦截。
- **`⚡ [HH:MM]` 到期自动派发**：扫描完成后，`cmd_auto_start` 筛选带 `⚡` 标记、未绑定会话的 `Backlog` / `Ready` 任务，取 `gate_date = max(⏳, 🛫)`（均无视同当天），满足 `(gate_date < today) or (gate_date == today and now_hhmm >= (auto_start_time or "00:00"))` 时串行入队启动 `omp` Agent Session，并记录失败抑制以防反复重拉；非法模型配置会报错并进入失败抑制而不回落默认模型。

## 完成收口、周期续建与冲突恢复

通过 `MD Board: 完成任务`（`complete-task`）或卡片/编辑层泳道行右侧独立 `✓ Done` 按钮触发完成收口：

- **无 `🌿 <branch>`**：插件关闭关联的存活 `Agent Pane`，直接执行单次原子完成落盘（`source_sync.complete_card`）。
- **含 1 个或多个 `🌿 <branch>`**：插件保持 `Agent Pane` 开启，按正文顺序串行执行 `wt -C <repo_cwd> merge --branch <branch_i> --format json -y`，写检查点以支持跨 Reload 续跑。每合入一条分支即关闭该分支存活 `Agent Pane` 并剥离对应 `🌿 <branch_i>`；全部分支合入后，关闭剩余 `Agent Pane` 并执行单次原子完成落盘（`source_sync.complete_card`）。
- **单次原子完成落盘（`🔁` + `🏁` 协同）**：写前执行双重复 `Task ID` 守卫（跨文件 + 同文件）；若任务带受控 `🔁` 规则（`every [N] day(s)`、`every weekday`、`every [N] week(s)` 或 `every [N] week(s) on <Monday..Sunday>`，可选 `when done`）且存在参考日期（优先级 `📅 > ⏳ > 🛫`），按规则基准日（不带 `when done` 取原参考日期，带 `when done` 取完成当天）推算下期日期并平移其余日期、写入 `➕ <today>`、分配新 `🆔`、重置 `[ ]` 并剥离正文 `💬`/`🌿`/`⚠️` 元数据：
  - **无有效续建 + `🏁 keep`（默认）**：本期写为 `[x] ... ✅ <today>`；
  - **无有效续建 + `🏁 delete`**：整块永久删除本期任务行及归属缩进正文；
  - **有效续建 + `🏁 keep`（默认）**：单次写回中本期写为 `[x] ... ✅ <today>`，在**紧上方**原地插入下期任务块；
  - **有效续建 + `🏁 delete`**：单次写回中直接用下期任务块**原地替换**本期任务块（杜绝先删后写失败断链）；
  - 非受控 `🔁` 规则（如按月/按年/多星期）或缺少参考日期时，原样保留文本、跳过续建并弹出警告提示，仍按 `🏁` 完成本期。
- **合并冲突或 `pre-merge` 失败**：插件立即中止后续分支，Worktrunk 保留冲突现场；**任务保持原泳道与未合并的 `🌿 <branch_i>`（绝不提前触发 `🏁 delete` 或 `🔁` 续建）**，插件在冲突目录新开 `omp`（无独立 worktree 时打开当前分支目录），粘贴冲突提示供人工排障并绑定新 `💬` 行；修复后再次运行完成收口续跑剩余分支。

## `Done` 归档清理契约

在看板工具栏打开项目配置浮层，于底部「维护操作」分区手动触发「清理已完成任务」，作用于当前看板所属项目（配置缺失、无有效扫描源或 `.tern/mdboard.json` 损坏时隐藏该分区）。经分区内就地行内二次确认后，插件从源文档中永久删除 `Done` 中完成日期（`✅ YYYY-MM-DD`）满 30 天（含截止日）的 `Source Task`（**删除不可恢复**）；清理与未保存的配置表单草稿相互独立，执行完成后保持配置浮层打开并刷新看板。

- **整批安全门禁**：项目尚未完成首次扫描或本轮扫描不完整时，整批清理被拦截，须先在看板点击「同步」。
- **单卡跳过守卫**：清理计划自动跳过下列任务，并在提示中输出跳过明细：无 `✅` 完成日期、未满 30 天、存在存活 `Agent Pane`、源文件路径未知或存在重复 `Task ID`。
- **TOCTOU 一致性与编辑层收口**：确认期间若待清理集合或会话状态变化，插件中止本次清理并提示重试；被删卡片若正在看板同 Block 编辑层打开，刷新快照时自动关闭编辑层。
