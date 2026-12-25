本仓库的 Issue 与 Spec 作为 Markdown 文件存放在 `.scratch/` 目录下（Issue tracker: Local Markdown）。

## 约定

- 每个特性对应独立目录：`.scratch/<feature-slug>/`
- `<feature-slug>` 统一以 `YYYYMMDD-` 为前缀
- Spec 文件路径为 `.scratch/<feature-slug>/spec.md`
- 实现 Issue 位于 `.scratch/<feature-slug>/issues/<NN>-<slug>.md`；每个 Issue 一个文件，从 `01` 开始编号，严禁合并为单个文件
- Issue 负责人在每个 Issue 顶部 `Status:` 行标记 Triage 状态（使用规范角色名称，如 `needs-triage`、`ready-for-agent`）
- 讨论与对话历史追加在文件末尾 `## Comments` 标题下

## 当 Skill 声明 "publish to the issue tracker"

调用方在 `.scratch/<feature-slug>/` 下新建对应文件（目录缺失则自动创建）。

## 当 Skill 声明 "fetch the relevant ticket"

调用方直接读取引用路径对应的文件。用户通常直接传入文件路径或 Issue 编号。
