<p align="right"><strong>English</strong> | <a href="./README.zh-CN.md">简体中文</a></p>

# tern-mdboard

**tern-mdboard** (`MD Board`) is a native Luau plugin for the [Tern](https://stencil.so/tern) terminal multiplexer that brings Markdown-first task planning, [omp](https://omp.sh) agent sessions, and Git worktree landing into one plain-text workflow:

- **Direct Markdown sync**: Reads and writes local `.md` files with no private database, supporting 13 Obsidian Tasks emoji properties and 5 status lanes.
- **Multi-view native board**: Switch between Priority, Tag, and Date views with hard-deadline surfacing, drag-and-drop updates, card merging, inline editing, and preview-confirmed AI prioritization.
- **`omp` agent integration**: Launch or jump directly to linked agent panes with live status indicators, `#tag` repository/session routing, `🤖` model overrides, and `⚡` scheduled auto-dispatch.
- **Atomic Git worktree landing**: Start or migrate a task into an isolated worktree branch; clicking **`✓ Done`** serially runs `wt merge`, closes the agent pane, writes back `[x]` / `✅`, and handles `🔁` recurrence or `🏁` completion actions (preserving the workspace on merge conflict).

> **Note:** The in-Tern plugin UI and detailed reference guides under `docs/` are currently in **Simplified Chinese**.

## Board Preview

<p align="center">
  <img src="./assets/readme/board-overview.png" width="100%" alt="tern-mdboard priority view showing deadlines, dates, tags, recurrence rules, linked omp sessions, Git worktree branches, and one-click Done landing">
</p>

## How a Task Flows in Plain Markdown

Every drag, reschedule, and status transition writes straight back to your `.md` source files:

```markdown
# 1. Create a task from the board (prepended to your inbox file, default TASKS.md)
- [ ] Prepare initial release checklist ➕ 2026-12-25 🆔 1

# 2. Launch an omp session & worktree from the card (moves to Doing, records session & branch)
- [/] Fix auth token refresh race ⏫ 📅 2026-12-25 #auth 🆔 12
    💬 0195a1b2-xxxx-xxxx-xxxx-xxxxxxxxxxxx 🌿 feat/auth Fix auth token refresh race

# 3. Click ✓ Done to land: merges & cleans up the worktree, closes the pane, strips 🌿, marks [x] & ✅
- [x] Fix auth token refresh race ⏫ 📅 2026-12-25 ✅ 2026-12-25 #auth 🆔 12
    💬 0195a1b2-xxxx-xxxx-xxxx-xxxxxxxxxxxx Fix auth token refresh race
```

## Design Boundaries

`tern-mdboard` keeps human-in-the-loop control explicit and deterministic:

- **Markdown is the single source of truth**: No hidden SQLite or shadow task store. Duplicate task IDs or concurrent external edits block writes and refresh the board instead of silently overwriting your notes.
- **Humans drive the board, agents execute**: Agents never mutate board lanes, split cards, or archive tasks behind your back; stage transitions and `✓ Done` landing stay under human control.
- **Live terminal panes over headless black boxes**: Work happens in real Tern `Agent Pane`s you can inspect or interrupt at any time.
- **Preview-gated AI assistance**: AI prioritization only proposes changes and never writes back without explicit confirmation.
- **Predictable dispatch & recurrence**: `⚡ HH:MM` auto-dispatch evaluates on `sync.scan_interval` (default `5m`, minimum `60s`) and manual sync; `🔁` recurrence supports a controlled day/weekday/week subset and preserves unsupported rules with a warning.

## Requirements & Installation

| Dependency | Required | Scope |
| :--- | :---: | :--- |
| Tern Desktop (macOS / Linux / Windows) | Yes | Native multi-view Markdown board and all commands (desktop only, not iOS) |
| `omp` CLI | Optional | Starting/linking agent sessions, AI prioritization, `⚡` auto-dispatch |
| `wt` (Worktrunk CLI) | Optional | Creating and serially merging/cleaning up Git worktree branches |
| [Lune](https://lune-org.github.io/docs) | Dev only | Running the offline unit test suite and architecture invariants |

### Install via Tern CLI

```sh
tern plugin install github.com/lumiarna/tern-mdboard
```

Run `tern plugin list` to verify `mdboard` is loaded. To upgrade later, re-run with `--force`.

### Configure & Open a Board

1. Open a terminal pane in your **project root** and run **`MD Board: 打开看板`** from the Tern command palette.
2. On first open, a visual configuration overlay pops up with `TASKS.md` as the default inbox. Save it to generate `.tern/mdboard.json` and run the initial sync.
3. Click the gear icon on the board toolbar anytime to edit scan paths, tag filters, `#tag` agent routing, or maintenance options.

> **Important:** `tern-mdboard` only checks `.tern/mdboard.json` in the **current working directory** and does not walk up parent directories.

<details>
<summary><strong>Local Development, Linking & Tests</strong></summary>

```sh
# Install from a local clone
tern plugin install ./tern-mdboard

# Or link for live development
tern plugin link ./tern-mdboard
```

Run the offline Lune test suite (zero Tern host dependency, includes COLA architecture checks):

```sh
# Full test suite
lune run tests/run_all.luau

# Single test file (without .luau suffix)
lune run tests/run_one.luau board_test
```

</details>

## Documentation (Chinese)

- Getting Started & Configuration Patterns: [docs/getting-started.md](./docs/getting-started.md)
- Glossary: [GLOSSARY.md](./GLOSSARY.md)
- Markdown Task Syntax & Extensions: [docs/references/task-syntax.md](./docs/references/task-syntax.md)
- Lane State Machine, Commands & Cleanup Contracts: [docs/references/workflow.md](./docs/references/workflow.md)
- Architecture & COLA Layering: [ARCHITECTURE.md](./ARCHITECTURE.md)

## License

Released under the [MIT License](./LICENSE).
