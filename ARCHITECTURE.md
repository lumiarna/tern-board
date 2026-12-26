本文定义 `tern-mdboard` 的 COLA 分层、双 VM 拓扑、同步与端口契约。所有约束服从单一前提：**纯文本 Markdown 文件是唯一长期事实源（任务语法兼容 Obsidian）**。阅读本文后，开发者可定位模块归属，安全修改同步与工作流，也可接入新 Agent、Worktree 或 ADE 宿主。专有术语见 [GLOSSARY.md](GLOSSARY.md)，任务语法与写回契约见 [docs/references/task-syntax.md](docs/references/task-syntax.md)，泳道与清理契约见 [docs/references/workflow.md](docs/references/workflow.md)。

## 核心原则与架构约束

系统的长期资产完全沉淀在纯文本 Markdown 文件中（任务语法兼容 Obsidian，文件可位于项目内或任意目录），本地仅持久化全局单调 `next-id` 计数器与看板视图偏好，终端宿主与 AI 工具均属可替换外壳：

- **单一 Markdown 事实源直写**：Markdown 源文档中的 `Source Task` 是唯一事实源。所有任务属性、5 泳道映射及 `💬`/`🌿` 正文元数据直接读写于源文档，不维护额外任务副本；任何适配器不得要求私有任务存储格式。
- **单向依赖与依赖倒置**：领域层与应用层定义外部能力端口，基础设施层提供具体实现，应用层仅编排用例，适配层仅翻译外部交互。
- **跨 ADE 轻路径**：`domain` 与 `app` 全量零宿主全局 `tern` 引用且零跨层依赖，可在 Lune 离线运行；对接非 Luau 宿主时，经 Lune CLI 输出 JSON 协议，由外部宿主以薄插件壳调用。
- **并发保护优先于覆盖写入**：遇到必填配置缺失、重复 `Task ID`（同文件或跨文件）、`inbox_path` 父目录不存在或标题/备注并发文本竞争（字段级 CAS 失配）时，系统立即拦截写入并刷新盘面，**绝不静默覆盖或误删 `Source Task`**。

## COLA 分层与目录结构契约

仓库代码按 COLA 四层 + Bootstrap 组合根组织于 `lib/` 子目录下，逻辑依赖与物理目录均由静态门禁零容忍强制：

```mermaid
flowchart TB
    Bootstrap["window.luau / host.luau / lib/bootstrap.luau (组合根)"]
    Adapter["lib/adapter/ (Tern Window & Host 视图/命令/未来 CLI)"]
    App["lib/app/ (纯用例编排 · 零 tern/omp/wt 耦合)"]
    Domain["lib/domain/ (MD 模型 · 状态机 · 领域端口 · SystemGateway)"]
    Infra["lib/infra/{fs,agent,worktree,host,platform}/ (FS · omp · Worktrunk · Tern · OS)"]

    Bootstrap --> Adapter
    Bootstrap --> App
    Bootstrap --> Infra
    Adapter --> App
    App --> Domain
    Infra -.->|实现端口| Domain
    Infra -.->|实现端口| App
```

| COLA 层次 | 物理目录 | 归属模块 | 依赖红线（静态门禁强制） | 端口与解耦方式 |
| :--- | :--- | :--- | :--- | :--- |
| Domain | `lib/domain/` | `const`、`text`、`path_util`、`worktree_index`、`system_gateway`、`task_*`（含 `task_recurrence`）、`board_model`、`board_ai`、`id_allocator`、`state`、`status`、`config`、`config_form`、`reconcile_duplicates` | 仅依赖同层 `domain`，零全局 `tern` 与零宿主 `WindowCx`/`PaneInfo`/UI 协议耦合 | 纯领域模型、跨平台路径代数、纯内存 Worktree 拓扑索引与状态机；经 `IdAllocatorStoragePort` 与 `SystemGateway` 依赖倒置 |
| App | `lib/app/` | `draft`、`cmd_ports`、`source_sync`、`source_clean_done`、`source_conflicts`、`scanner`、`cmd_session`、`cmd_worktree_*`、`cmd_auto_start` | 仅依赖 `domain` 与同层 `app`（经端口注入外部能力），零全局 `tern` | 经 `DraftHostPort`/`AgentSessionPort`、`SourceSyncRuntime`/`ScannerRuntime` 与 `cmd_ports`（`FsPort`/`AgentPort`/`WorktreePort`/`HostPort`/`SystemGateway`）解耦 |
| Infrastructure | `lib/infra/` | `fs/`（`store`、`paths`）；`agent/`（`omp`、`agent_probe`）；`worktree/`（`git_worktree`、`worktree`）；`host/`（`command_env`、`pane_registry`）；`platform/`（`system_posix`、`system_windows`、`system`） | 仅依赖 `domain` 或同子域 `infra`；五个子域互不依赖 | 五子域正交实现；OS 平台差异统一收敛在 `platform/`，与 Tern 宿主 `host/` 解耦 |
| Adapter | `lib/adapter/` | `sync_host`、`sync_client`、`commands`、`orchestrator`、`board_cards`、`board_config_view`、`board_view`、`board_bridge`、`board_host*` | 仅依赖 `domain`、`app` 与同层 `adapter`，不直接依赖 `infra` 实现，不承载领域规则 | 纯路径走 `path_util`，外部与 OS 能力经 `cmd_ports`（Window 侧）与 `HostInfraPorts`/`SyncHostPorts`（Host 侧）注入 |
| Bootstrap | 根入口 + `lib/bootstrap.luau` | [window.luau](window.luau)、[host.luau](host.luau)、[lib/bootstrap.luau](lib/bootstrap.luau) | 根入口单文件 ≤ 120 行，负责分片加载与组合装配；任何内层模块严禁反向依赖 Bootstrap | `window.luau` 经 `lib/bootstrap.luau`、`host.luau` 经 `board_host`/`sync_host.set_ports` 统一装配五子域 `infra` 与内层端口 |

当前静态门禁由 [tests/architecture_invariants_test.luau](tests/architecture_invariants_test.luau) 并行执行两道零容忍防线：

- **拓扑、物理目录与入口门禁**：递归扫描 `lib/**/*.luau`，校验物理子目录与 `COLA_TARGET_LAYERS` 一一对应、无重名模块、相对 `require` 全部可解析、全局 require 图无环、`MODULE_LAYERS`（Layer 1–5 单向依赖）、分片加载拓扑顺序一致、全量 `--!strict`，以及 Window VM 不加载 Host 专属模块。
- **COLA 零容忍依赖门禁**：按 `COLA_TARGET_LAYERS` 直接校验所有跨层依赖边（零白名单、零例外）；对全部 `domain`/`app` 模块及 `EXTRA_ZERO_HOST_MODULES`（`omp`、`git_worktree`、`pane_registry`、`system_posix`、`system_windows`、`board_cards`、`board_view`、`board_config_view`，权威清单见门禁源码）无条件强制零全局 `tern` 引用（禁止 `tern.*`、`= tern` 与 `_G.tern` 绕过），并对全部 `domain` 模块强制零宿主类型与 UI 协议引用（`WindowCx`/`PaneInfo`/`omp.session`/`paste_to_pane`/`is_pane_ready`）。

## 端口与适配器契约

系统通过五个正交基础设施子域承接端口契约，核心端口定义位于 `lib/app/cmd_ports.luau`（`FsPort`、`AgentPort`、`WorktreePort`、`HostPort`）与 `lib/domain/system_gateway.luau`（`SystemGateway`），切片端口位于 `lib/domain/id_allocator.luau`（`IdAllocatorStoragePort`）、`lib/app/draft.luau`（`AgentSessionPort`/`DraftHostPort`）、`lib/app/source_sync.luau`（`SourceSyncRuntime`）、`lib/app/scanner.luau`（`ScannerRuntime`）、`lib/adapter/sync_host.luau`（`SyncHostPorts`）与 `lib/adapter/board_host_sync.luau`（`HostInfraPorts`）。

| 端口类型 | 核心原语 | 实现目录 | 实现模块 | 显式负向边界 |
| :--- | :--- | :--- | :--- | :--- |
| `SystemGateway` | `home_dir`、`temp_dir`、`path_env`、`resolve_executable`、`wrap_exec_argv`、`build_exec_env`、`quote_shell_arg`、`refresh_login_path`、`check_process_alive`、`read_file_heads` | `lib/infra/platform/` | `system_posix`、`system_windows`、`system` | `system_posix`/`system_windows` 零全局 `tern` 依赖；不感知任务模型、Tern Pane 或特定工具业务规则 |
| `FsPort` / `IdAllocatorStoragePort` | `read_text`、`write_text`、`kv_get`/`kv_set`/`kv_upsert_bounded`、全局 `next-id` 持久化 | `lib/infra/fs/` | `store`、`paths` | 不承载 CAS 冲突决策、重复 ID 仲裁或 Worktree 目录探测 |
| `AgentPort` / `AgentSessionPort` | `build_omp_start_command`、`build_omp_resume_command`、`list_sessions`、`resolve_jsonl_paths_batch`、`read_first_line_titles_batch`、`probe_*` | `lib/infra/agent/` | `omp`、`agent_probe` | `omp` 零全局 `tern` 依赖；不硬编码 Worktree 目录模板；文件头读取先走 64 KiB 有界 `fs_read` 快路径，超大 `.jsonl` 经 `SystemGateway.read_file_heads` 跨平台异步流式读头，绝不无界读取整文件；窗格探针隔离在 `agent_probe` |
| `WorktreePort` | `list_repo_worktrees`、`inspect_cwd`、`resolve_dir_for_branch`、`validate_branch_input`、`build_wt_create_argv`、`exec_wt_streaming`、`merge_worktree_for_card`、`save_pending_merge` | `lib/infra/worktree/` | `git_worktree`、`worktree` | `git_worktree` 零全局 `tern` 依赖，通过 Git 原生 `.git` / `.git/worktrees/*` 元数据做零进程拓扑发现；不承载通用 OS `PATH`/可执行文件解析，不修改卡片泳道、正文 `🌿` 或关闭窗格 |
| `HostPort` / `DraftHostPort` | `find_pane_info`、`focus_existing_pane_across_sessions`、`close_card_session_panes`、`process_run`、`timer`、`fs_*`、`kv_ops` | `lib/infra/host/` | `command_env`、`pane_registry` | 不解析 `.jsonl` 会话文件、不组装 `omp`/`wt` 命令 |

端口扩展遵守两条演进约束：

- **垂直切片优先**：新增或重构端口时，先沿单一用例落地最小原语（如启动会话并回写 `💬`），再在 Lune 用非 `omp` Fake Adapter 验证零泄漏，最后扩展会话迁移或 AI 排期等能力。
- **Markdown 元数据前向兼容**：正文 `💬 <session_id> [🌿 <branch>] [<title>]` 无前缀时归属默认 `omp`；解析器已为未来多 Agent 扩展预留 `<provider>:<id>` 前缀（当前仅内置 `omp` 实现），兼容既有笔记。

## 运行时双 VM 拓扑

Tern 宿主将窗口逻辑与原生块视图拆入两个独立 Luau VM，入口分别为 [window.luau](window.luau) 与 [host.luau](host.luau)：

```mermaid
flowchart LR
    W["Window VM (window.luau · 50ms UI 预算)<br/>sync_client 轻量镜像 · 6 条命令 · 窗格/会话/Tab 交互"]
    RPC["cx.hosts:send (kind=sync_engine / board)<br/>+ tern.kv (KV_SYNC_STATE 单调 rev 快照)"]
    RT["tern-mdboard://board 路由 (仅命令/会话/弹窗)"]
    H["Host VM (host.luau · 2000ms Worker 预算)<br/>sync_host 内存权威直写引擎 ⇄ 同 VM 直连 Board Block"]
    FS["磁盘 (Markdown 源文档 + next-id)"]

    W -->|sync_now / mutate / complete / create / delete RPC| RPC
    RPC -->|reply + 紧凑 SyncProjectSummary| H
    H -->|会话 / Worktree / 同步 / 建卡弹窗 / toast| RT
    RT -->|Window 命令交互| W
    H <--> FS
```

- **Host VM 单一写者**：`host.luau` 与 `lib/adapter/sync_host.luau` 运行在全局单实例 worker 线程（单次回调预算 **2,000ms**），作为 `Source Task` 唯一写者持有运行期内存快照 `proj.src_map`，并独占执行纪元门控周期扫描与无标题 `Agent Session Link` 自愈。
- **同 VM 内存直连与路由边界**：看板 Block（`mdboard.main`）运行在同一 Host VM 内，经 `host.luau` 注入的同 VM 端口直读 `sync_host` 快照并触发单卡/批量写回与删卡，不落盘任务索引缓存，也不经 Window VM 绕环；`tern-mdboard://board` 仅转发需调用 `WindowCx` 的交互命令（启动/跳转 `Agent Session`、新建 Worktree、完成任务、同步/建卡弹窗与 Toast）。
- **Window VM 轻量摘要**：`window.luau` 与 `lib/adapter/sync_client.luau` 运行在 **50ms** UI 线程，仅消费 `KV_SYNC_STATE` 发布的紧凑 `SyncProjectSummary`（`linked_sessions`、`card_lanes`、`auto_start_cards`、单调 `rev`），以 0-parse O(1) 刷新状态栏、Tab 颜色与存活 `Agent Pane`。
- **分片引导与 50ms UI 预算**：Tern 对 Window VM 单次回调施加 50ms 执行预算（chrome 格式化器 4ms）。[window.luau](window.luau) 按 10ms 时间片与 1ms 定时器分批加载模块，iOS 宿主直接早退；加载超 20 秒转入阻塞态并弹出告警，加载期间的 `process_exit` 事件先缓存，待就绪后补发。

## 核心协作流程与并发不变量

### 直写通道、纪元栅栏与并发保护

Markdown 源文档的扫描与直写由 Host 侧 `sync_host` 驱动，遵循单写者与纪元栅栏约束：

- **Channel 1（即时直写通道）**：响应看板同 VM 直调或 Window 命令 RPC 的单卡/批量修改、原子完成收口（`complete_card`：`🔁` 续建 + `🏁 keep/delete`）、建卡与删卡；写前先校验跨文件 `proj.duplicate_keys` 并重读目标源笔记做同文件重复 `Task ID` 扫描（`find_task_in_content_by_id`），离散属性在磁盘最新任务行上无损合并，标题/备注经 `expected_clean_title` / `expected_notes` 字段级 CAS 校验防覆盖外部并发编辑；每次写盘递增项目 `epoch` 并即时刷新内存快照、触发同 VM 看板重绘与 `KV_SYNC_STATE` 发布。
- **Channel 2（全量扫描通道）**：在 2000ms Host Worker 预算下按 120ms 时间片与 16ms 让步遍历 `scan_paths ∪ { inbox_path }`（上限 2000 文件，4000 目录，1000 条有效任务），为无 ID 源任务单调回填 `🆔 <n>`；启动时冻结 `epoch`，若提交前 `epoch` 变更则丢弃本轮整表覆盖并排队重启扫描。
- **配置门禁**：`.tern/mdboard.json` 必填合法 `.md` 文件路径 `sync.inbox_path`，`sync.scan_paths` 可选（留空时默认仅扫描 `inbox_path`）；`scan_paths` 与 `inbox_path` 均不可用时拦截扫描并锁定在配置浮层，仅缺失 `inbox_path` 时允许只读浏览并拦截新建任务（写前校验父目录存在性，绝不跨级建目录）。

### 会话捕获与跨重载恢复

启动 `Agent Session` 与多分支 Worktree 合入均涉异步进程，须抵御插件随时 Reload：

- **草稿与会话捕获**：创建 `Agent Pane` 前冻结目录快照，待输入框就绪粘贴提示词（每 150ms 重试，上限 80 次），再轮询新增会话文件（每 250ms，上限 60 秒）并补全标题；活跃捕获状态写入 `tern.kv`（TTL 1 小时），重载后按存活 `Agent Pane` 续跑。
- **Worktree 串行合入检查点**：单项目互斥执行创建或合入（超时 10 分钟）。多分支合入按正文顺序串行，并在 `tern.kv` 落盘检查点；重载后凭进程退出事件续跑，遇冲突则保留原泳道，并拉起排障会话。
- **存活 `Agent Pane` 自愈**：宿主触发窗格关闭或重载冷启动时，系统校验 `Agent Pane` 存活态与 `Agent Session` UUID；未精确匹配时拒绝关闭 `Agent Pane`。

## 扩展接入指南

完成对应端口收口后，接入新外部工具只需在目标边界新增实现，并在组合根切换装配：

| 扩展目标 | 目标变更落点 | 验收门禁 |
| :--- | :--- | :--- |
| 接入新 Coding Agent | 在 `lib/infra/agent/` 实现 `AgentPort` / `AgentSessionPort`，按需声明能力集 | 与 `omp` 实现共跑同一套 Lune 契约测试 |
| 替换 Worktree 工具 | 在 `lib/infra/worktree/` 实现 `WorktreePort` 与目录匹配规则 | 覆盖创建、串行合入、冲突中断与跨重载恢复测试 |
| 适配新 ADE 宿主（非 Luau） | 在 `lib/adapter/` 新增 Lune CLI 入口暴露 `lib/app/` 用例，宿主侧写薄壳 | 零 `tern.*` 依赖下离线跑通全量同步与命令用例 |
