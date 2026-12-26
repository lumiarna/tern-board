以纯文本 Markdown 文件为唯一事实源（任务语法兼容 Obsidian），在 Tern 原生多维看板中按优先级、标签与日期排期、直接写回源任务，并与 AI Agent 会话及本地代码分支联动的任务管理上下文。

## Language

### Tasks & Cards

**Source Task**:
Markdown 文档中带有复选框的标准任务行及其下属缩进正文，是系统中任务的唯一持久化事实源。
_Avoid_: Raw task, source line

**Sub-task**:
嵌套在某个任务缩进正文内部的清单项；属于父任务正文的一部分，不独立拥有 **Task ID**，亦不单独展示为看板卡片。
_Avoid_: Child task, nested task, bullet item

**Clean Title**:
从任务行中剥离复选框及所有内联属性（日期、标签、**Priority**、**Task ID** 等）后剩下的纯任务描述文本。
_Avoid_: Raw text, task text, summary

### Board & Views

**Board**（看板）:
直连 Host 内存权威投影的多维任务工作台（Block ID 为 `mdboard.main`），按 **View**、**Scope** 及顶部「未开始」「已完成」开关投影 **Source Task**，支持拖拽排期与同 Block 编辑直写源笔记。
_Avoid_: 整理台, Organizer, task list

**Lane**（泳道）:
表达 **Source Task** 流转状态的五种泳道状态，直接映射为 Markdown 复选框：`Backlog`（`[ ]`）、`Ready`（`[<]`）、`Doing`（`[/]`）、`Review`（`[?]`，可选暂存而非必经阶段）、`Done`（`[x]`）。主链路通常从 `Doing` 直接收口进入 `Done`。
_Avoid_: Column, status, 状态栏

**View**（视图）:
**Board** 中决定卡片聚合维度的结构切换，包含按 **Priority**（优先级）、按标签（标签）与按日期（日期）三种维度。
_Avoid_: 分组, Grouping, 视角

**Scope**（范围）:
**Board** 优先级视图与标签视图下用于筛选可见任务的切片条件，包含全部（默认）、今天、明天与 7 天内。
_Avoid_: Filter, 视图过滤, 今日

**Priority**（优先级）:
表示任务相对重要性的六档分级：最高（1）、高（2）、中（3）、无（0）、低（4）、最低（5）。
_Avoid_: P0–P5（UI 展示时）, 紧急度

**Hard Deadline**（硬截止）:
截止日期已到今天或逾期的任务（默认仅计入未完成任务；勾选顶部「已完成」后同步按同一日期规则纳入已完成任务），不受 **Scope** 与未开始折叠隐藏；在日期视图首个时间栏中亦不受搜索过滤隐藏。
_Avoid_: 死线任务, 逾期任务（与 **Soft Plan** 混用时）

**Soft Plan**（软计划）:
计划日期（`⏳`）在今天或之前、且尚未触发 **Hard Deadline**（无截止日期或截止日期晚于今天）的待推进任务。
_Avoid_: 今日计划（与逾期软计划并列时）, 计划任务

### Identity & Synchronization

**Task ID**:
附加在任务行末尾、用于在跨文件扫描与直写定位中唯一标识同一个 **Source Task** 的全局单调纯数字编号（默认形如 `1`、`2`，同时兼容解析既有的字母数字 ID）。
_Avoid_: Card ID, task key

**Sync Inbox**（同步收件箱）:
`.tern/mdboard.json` 中强制配置的 `sync.inbox_path` 目标 `.md` 笔记，专门用于头插持久化在 **Board** 内新建的任务。
_Avoid_: Default file, capture note, 收集箱

### Sessions & Worktrees

**Tern Session**（Tern 会话）:
Tern Host 上的命名工作区容器，用于组织一组有序的 Tab 与 Pane。
_Avoid_: 裸 Session, workspace, 裸「会话」

**Agent Session**（Agent 会话）:
持久化在磁盘的 AI Agent 对话记录，由 UUID 唯一标识并通过 **Agent Session Link** 与任务关联；任意时刻所有 **Tern Session** 中最多只有一个活跃的 **Agent Pane** 承载同一个 **Agent Session**。
_Avoid_: 裸 Session, chat, thread, conversation, 裸「会话」

**Agent Session Link**（Agent 会话链接）:
任务或卡片正文中的 `💬 <uuid> [🌿 <branch>] [<title>]` 引用行，用于建立任务与 **Agent Session**（及其关联代码分支）之间的关联。
_Avoid_: Session link, chat link, 裸「会话链接」

**Agent Pane**:
当前正在运行某个 **Agent Session** 交互进程的终端 Pane。
_Avoid_: Session pane, agent window

**Worktree Branch Marker**:
记录在任务正文中、用于声明该任务所绑定本地代码分支的 `🌿 <branch>` 标记（UI 中 Worktree 保留英文）。
_Avoid_: Worktree tag, 工作树
