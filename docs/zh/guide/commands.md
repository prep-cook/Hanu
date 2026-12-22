# 命令与按键

执行 `hanu setup` 可选择[外观、服务商、密钥和模型](configuration.md#设置服务商)。

在项目目录中执行 `hanu status` 可查看下次启动时的模型、服务商、推理强度和密钥来源。Hanu 读取当前配置文件、环境变量和命令行参数，不打开会话，不连接服务商，也不显示密钥。

`hanu agent --help` 和 `hanu advisor --help` 列出全部参数（`--effort` 是 `--reasoning-effort` 的别名）；`hanu help OBJECT` 覆盖 `session`、`model`、`skill`、`mcp` 和 `config`；`hanu help mcp [ACTION]` 列出 MCP 命令或说明指定动作；`hanu help task` 说明后台任务。所有 `list` 和 `show` 默认输出表格；脚本可加 `-f json`，用可重复的 `-c COLUMN` 选择列。`hanu config set KEY VALUE` 写入用户配置；`--project` 写入 `.hanu/config.json`，并拒绝配置一节列出的仅限用户配置的键。

在空白输入框中输入 `/` 浏览命令，输入 `/help` 查看快捷键。空间足够时，输入框显示“给 Hanu 发消息…（/ 查看命令，/help 查看快捷键）”。输入消息后，底栏显示“Enter 发送”，本轮尚未结束时显示“Enter 加入队列”。放不下的提示会整条省略。

| 目标 | TUI 操作 |
|---|---|
| 发送与补充 | `Enter` 提交；忙时并入 Steering 队列。`Alt+Enter` / `Shift+Enter` 换行，`Tab` 补全；支持多行移动、按词编辑和历史回溯。`Ctrl+Y` / `Alt+Y` 粘回 `Ctrl+U/K/W` 删除的文本，`Ctrl+_` 撤销，`Ctrl+R` 搜索输入历史（输入关键字缩小范围，`Ctrl+R` 或 `↑` 查看更早的匹配，`Enter` 编辑匹配项，`Esc` 或 `Ctrl+G` 保留草稿）。多行粘贴按一次 `Enter` 提交；达到 20 行或 2 KiB 的粘贴显示为一个 `[粘贴内容：N 行]` 或 `[已粘贴 N KiB]` 标记，发送时展开原文。 |
| 编辑排队消息 | 编辑框为空时 `Alt+↑` 取回最近一条未发送输入；`↑` 仍查历史。取消本轮后队列暂停；下一条消息先按原顺序发送停放项。排队输入退出时不保存。 |
| 选择模型 | `/model` 列出模型目录中的上下文窗口和价格：`↑`/`↓` 选择模型，`←`/`→` 调整推理强度。`Enter` 保存为默认值，从下一轮开始生效；`s` 仅应用于当前会话。选用其他服务商的模型时，Hanu 会重启并恢复同一会话。`/model name/ID` 可选用未列出的模型。`/effort` 只调整推理强度，仅在当前使用默认模型时可以保存。 |
| 查看上下文 | 已完成的输出留在终端回滚缓冲区。`Ctrl+O`（也可用 `PgUp`，草稿为空时也可用 `Home`）打开展开全部单元的全窗口对话查看器，在查看器内按 `Ctrl+T` 显示或隐藏思考内容。`/context` 按大小降序列出已提交上下文行，显示类型、轮次、预览、大小和占比（`r` 切到文件顺序，`Enter` 打开整行，`i` 显示原始文件，`y` 复制文件）。`/compact [focus]` 请模型自行压缩上下文，Hanu 只发送这条请求。`q` / `Esc` 关闭全窗口视图。 |
| 查看计划进度 | `Ctrl+T` 打开 Progress，列出 `main` 与前 100 个后台任务的计划条或状态及耗时（`1`–`9` 跳转，`Enter` 展开待办，`o` 实时跟随，`[` `]` 切换行）。计划由模型写在 `$HANU_TODO_FILE`。忙时状态行显示 `todo 3/6 ▸ <当前项>`。 |
| 正在执行的 Bash 命令 | 主视图在对话记录下方显示命令条数和最新命令。按 `Ctrl+O` 查看实时输出。命令失败时，主视图保留最后几行输出。使用 Responses 的 Advisor 可按 `Ctrl+B` 将正在执行的命令转到后台。命令执行超过 2 秒后，状态行显示按键提示。在 tmux 中需连按两次 `Ctrl+B`。 |
| Bash 日志 | `Ctrl+P` 单次调用打开 Pager，多次调用打开 `/logs`。`/logs` 中 `f` 筛选失败/异常，`/` 实时过滤，`↑`/`↓` 选择，`Enter` 打开，`c` 查看完整命令，`b`/`Esc` 返回。Pager 中 `/` 搜索（智能大小写：小写可匹配任意大小写），`Home`/`End` 跳到首尾 512 KiB。 |
| 在全窗口视图中点击 | 在 `/help`、`/logs`、`/context`、`/rewind`、Bash 命令和日志查看器、进度面板和 `Ctrl+O` 查看器中，点击底部的操作标签相当于按一次对应的键。点击列表行可选中该行。点击已选中的行（包括默认选中行）相当于按 `Enter`。在 `/rewind` 中，这会回到该节点。窗口较窄时，部分标签会隐藏，按键仍然可用。 |
| 点击设置面板 | 点击标签页、视图名称或底部按键提示即可操作。在配置页点击一行选中它，再点击选中行即可编辑。点击字段可定位光标，点击掩码字段只切换焦点。要移除条目、保存或重启，请点击相应的操作提示。 |
| 点击 `/model` 和 `/effort` | 点击模型或推理强度只修改草稿。点击 `Enter` 提示可保存，点击 `s` 提示可仅应用于当前会话。面板打开时，滚轮控制选择器，Hanu 接收整个窗格的鼠标事件。只有按住终端的选择修饰键才能拖选文本。通常用 `Shift`，部分 macOS 终端用 `Option`。关闭面板后，终端恢复正常滚动和选择。 |
| 点击 `/resume` | 点击一个会话选中它，再点击选中的会话即可恢复。点击底部提示或范围行的 `Ctrl+A` 提示相当于按对应的键。滚轮移动列表。列表打开时，Hanu 和在 `/model` 中一样接收整个窗格的鼠标事件。 |
| 复制与链接 | 主视图的鼠标选择和 `Cmd`/`Ctrl`+点击链接由终端处理。全窗口视图中，左键拖选、双击或三击松手时经 OSC 52 复制，`y` 复制选区或已载入文本；`/copy`、`/copy code`、`/copy bash` 分别复制最近回答、代码块和完整 Bash 输出。`Ctrl`+点击打开链接（macOS 用 `open`，Linux 用 `xdg-open`，SSH 或无图形环境回退为 OSC 52 复制）。 |
| 分支与恢复 | `/rewind` 打开边界选择器（`Enter` 确认），`/rewind ID` 直接跳转，`/branch NAME [ID]` 新建或切换分支，`/clear` 回到根，`/ack-effects` 在你核实后解锁崩溃遗留副作用，不会重新执行命令。 |
| Advisor 后台任务 | 仅限使用 Responses 的交互式 `hanu advisor`。模型在 Bash 中用 `hanu task watch --timeout-s N -- '<cmd>'`（1–86400 秒）和 `hanu task cancel ID` 暂存启动和取消请求。每个用户周期最多自动请求 6 次。TUI 显示 `N tasks`，按槽号列出前几项，用 `+N` 表示隐藏的任务数。`/bg ls` 列出前 100 个任务。用 `/bg cancel ID` 或 `/bg cancel all` 停止任务，用 `/pager bg-…` 查看归档。只有使用顶层网关时才能为 Hanu worker 单独提供密钥：在用户配置中设置 `worker_api_key_env`（或 `HANU_WORKER_API_KEY_ENV`），值为保存该密钥的环境变量名。Bash 可以读取该密钥，父层密钥不会进入 Bash，worker 也不会再向下传递。 |
| 切换显示模式 | `/tui fullscreen` 把对话切换到全屏界面，`/tui default` 切回终端的回滚缓冲区。两者都会保存设置，并在同一会话中重启 Hanu，因此要先等轮次、排队的消息和后台任务结束。`/tui` 显示当前模式。设置了 `HANU_TUI` 时无法切换。 |
| 全屏对话的按键 | 只在执行 `/tui fullscreen` 后有效。按 `Ctrl+O` 或点击，可原地展开或收起一组命令。按 `Ctrl+F` 在对话中查找：输入关键词后按 `Enter`，用 `n` 和 `N` 跳到下一个和上一个匹配，按 `Esc` 返回。滚轮、`PgUp` 和 `PgDn` 滚动对话。草稿为空时，按 `Home` 跳到开头，按 `End` 恢复跟随新输出。 |
| 控制、主题与帮助 | `/retry` 查询状态，`/retry on` / `/retry off` 切换自动重试，`/segment` 重置连接段。忙时 `Esc` / `Ctrl+C` 或 `/cancel` 取消（`/` 弹窗打开时 `Esc` 先关闭弹窗）；空闲时 `Ctrl+C` 清草稿，空输入 1.5 秒内双 `Ctrl+C` 或 `/exit` 退出。`Ctrl+Z` 把 Hanu 挂起为 shell 作业（`fg` 恢复）；收到 SIGTERM 或 SIGHUP 时先交还终端，再与 `/exit` 一样退出；SIGHUP 之后或处于后台时，Hanu 最后写入终端的是交还终端时的模式重置（SIGHUP 之后只尽力写入），不打印退出行，`/resume` 也不重新启动。`/theme` 按内置与用户主题循环，`/theme NAME` 直接选择或热重载（只影响本地重绘，忙时可用）。`/image PATH` 预览本地图片，不写入模型上下文；助手回复中的本地 Markdown 图片自动渲染。`/` 打开分组命令弹窗（`Tab` 补全，`Enter` 执行，`Esc` 关闭）；`/skill NAME` 请求已索引 Skill；`/help` 查看快捷键。 |

模型可在 Bash 中用 `hanu task ls` 查询任务和请求中省略的通知。JSON 中的 `running` 是正在运行的进程数，`occupied` 是已占用的槽数，包括预留槽和待结算任务占用的槽。每页最多 100 条。将 `next_cursor` 的值作为 `hanu task ls --cursor N` 的参数，直到该字段为 `null`。
