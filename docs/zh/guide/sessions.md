# 会话与恢复

在原启动目录运行 `hanu --resume <sid>` 继续会话，或用 `hanu -c` 继续该目录最新的会话。放在最前面的 `-C DIR` 视同在 `DIR` 中启动。指定的角色必须与会话角色一致。`-c` 跳过没有消息、名称或额外分支的会话。遇到不可读的会话，Hanu 会列出跳过的会话 ID 和原因。`-n NAME` 为新会话命名，`--session-id ID` 指定其 ID。

恢复或分叉时，Hanu 使用所选分支最后一轮的模型和推理强度。用 `--effort high` 调整强度，或用 `--model local/gpt-6.3-astra` 改选模型。Hanu 从服务商的当前配置读取连接信息，不从会话中恢复地址或密钥。如果已删除该服务商，TUI 会提示改用哪个默认模型。此时，脚本须明确指定 `--model`。

更改 `PATH`、`HOME` 等变量后，仍可恢复会话或创建分叉。Hanu 使用当前环境，再按所选轮次的记录设置或取消导出的变量。如果启动环境与上次运行时不同，Hanu 会提示一次，并在你发送下一条消息时告知模型。`TERM`、`SSH_CONNECTION` 等终端和连接变量不计入比较。更改 `HOME` 后，请将 `XDG_DATA_HOME` 指向原来的数据目录，以便 Hanu 找到会话。

即使更改了 `api_key_env`，命令也不会继承当前或已记录的密钥变量。

想换个思路又不改动原对话，可以运行 `hanu --resume <sid> --fork` 或 `hanu -c --fork`。新会话从原会话已发布的历史继续，无需退出原会话。**两个会话修改的是同一批文件。** 有未决前台命令或未结算的后台任务时，Hanu 拒绝复制。新会话单独保存各分支已结算任务的归档副本。

崩溃后若出现 `EffectsUnknown`，Hanu 会禁止发送消息、切换 head 和重跑命令。使用 `--json-events` 时，`start.unknown_bg` 列出所有结果未知的后台任务。请先核实外部进程和工作区，再运行 `/ack-effects`。这会同时清除前台和后台警告，不会撤销或重跑命令。

`hanu usage --agents [SID]` 列出各次 worker 运行的用量和合计，费用以微美元计。在 Hanu 的 Bash 中可省略 `SID`。`--max-cost` 计入 worker 上报的费用。

`hanu session list` 按最近活动列出本目录的会话，`session show <sid>` 显示单个会话。`session log <sid>` 只读扫描并校验到 `head` 的已发布谱系，输出 JSONL，不加载模型或重试配置，也不用凭据。`session export <sid> [-f json|md]` 不调用模型，输出执行过的命令及退出码、用量和最后一条回答，校验失败的日志行标为不完整。`session rm <sid>` 和 `session prune --older 30d` 不会删除运行中或仍在启动的会话。会话保存在 `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`；相对 `XDG_DATA_HOME` 会被忽略，没有绝对 `HOME` 时不能持久化。

`hanu session export <sid> -f json` 的 `changed_files` 按当前谱系列出各轮工作树的净变化，包括同期的外部编辑。每条记录对应本轮结束时的会话 `head`。每轮开始时，Hanu 跳过已被忽略的未跟踪文件。本轮把文件加入 `.gitignore` 不算删除。状态为 `ok`、`files` 为空且 `truncated` 为 `false`，表示 Hanu 未检测到变化。`unavailable` 和 `not_git` 表示无法取得列表，原因见 `reason`。缺少条目表示该轮没有记录。导出只读日志，不运行 Git，列出路径和增删行数，不含补丁。Markdown 和整次运行的交接记录沿用各自的格式。

## 选择会话

在 TUI 中输入 `/resume`，或运行不带 ID 的 `hanu --resume`。标题下方显示当前文件夹和会话数。若这里只有一个会话，按方向键不会移动。按 `Ctrl+A` 显示所有项目的会话，再按一次返回当前文件夹。

- 输入文字，按名称、ID 或首条消息搜索。按 `Esc` 清空搜索，再按一次关闭选择器。
- `Ctrl+B` 只显示当前 Git 分支的会话。`Ctrl+W` 将本仓库其他工作树的会话也列出来。
- 用 `↑` 和 `↓` 选择任意一行。当前会话、其他 Hanu 正在使用的会话和无法读取的会话以暗色显示。选中这些行后，按 `Enter` 可查看原因，当前会话不会关闭。
- 按 `Space` 预览对话。按 `Enter` 切换到所选会话的启动目录并继续对话，保留本次启动的命令行设置。按 `Ctrl+R` 重命名所选会话。在选择器外，用 `/rename NAME` 重命名当前会话。

即使没有消息，只要会话有名称或额外分支，就能在选择器中找到它，也能用 `-c` 继续。`hanu session list` 还会列出空会话。如果打开 TUI 后没有开始对话就退出或切换会话，Hanu 会删除未使用的新会话。已命名或明确指定 ID 的会话会保留。

`/rewind` 不是 `git reset`：它移动会话 head，恢复闭合上下文和已提交的 Bash `cwd`/导出环境，并重置 WS 前缀。改写的工作区文件、Git 引用和其他外部副作用不会回滚。
