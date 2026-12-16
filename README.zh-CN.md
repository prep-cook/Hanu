<p align="center"><img src="docs/assets/hanu.svg" width="120" alt="Hanu"></p>

# Hanu

Hanu 是面向 Linux 与 macOS 的终端编程助手，模型只用一个工具 `bash` 读写文件、运行程序。

[English](README.md) | **简体中文**

Hanu 沿用 FreeHand 的单工具思路和 `omp` 式终端交互。Zig `0.17.x` 将领域模型、存储/传输/执行、运行时和前端组成四层单向依赖图（DAG）；内联 TUI 直接使用 `libvaxis`，headless 脚本模式共享同一会话与执行运行时，交互式 `advisor` 会话提供 4 个隔离后台任务槽并按额度自动唤醒。设计哲学、架构和完整按键参考见 [docs/zh/DESIGN.md](docs/zh/DESIGN.md)。

## 构建

需要 Linux 或 macOS、Zig `0.17.x`、`bash`，以及 `PATH` 上支持 `-0` 的 `env`。从仓库根目录运行：

```sh
zig build                 # 安装到 zig-out/bin/hanu；首次构建 TUI 需取得固定依赖
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

只构建脚本模式时运行 `zig build -Dtui=false`（不下载 `libvaxis`）；对应测试是 `zig build test -Dtui=false`。

## 快速开始

默认连接 `http://127.0.0.1:8317/v1` 的 OpenAI Responses 接口，模型为 `gpt-5.4`。将网关凭据放入环境变量 `HANU_API_KEY`。

```sh
hanu                                    # 以默认 agent 角色启动 TUI，也可传一个首题参数
hanu advisor                            # 以 Advisor 角色启动 TUI（读取 ~/.config/hanu/advisor.md，仅 Responses 支持后台任务）
hanu -p '说明这个项目如何运行测试'         # 最终回答写入 stdout，诊断写入 stderr
hanu probe                              # Responses 默认探测 WS 和 SSE，Chat 和 Messages 仅探测 SSE
hanu model list --refresh               # 查询并缓存网关模型列表与本地能力元数据
hanu skill list                         # 列出本地 Skills，无需模型调用
hanu mcp ls                             # 列出已配置服务当前提供的工具
hanu mcp show SERVER TOOL               # 查看工具的输入参数模式
hanu mcp call SERVER TOOL '{}'          # 调用无需参数的工具
hanu config show                        # 列出每项设置及设定它的层
```

`probe` 读取模型目录，对每种选定的传输方式只尝试一次。无密钥时输出 `SKIP`，退出码为 `77`，不发请求。任一探测失败时退出码为 `1`。

## 命令与按键

`hanu agent --help` 和 `hanu advisor --help` 列出全部参数（`--effort` 是 `--reasoning-effort` 的别名）；`hanu help OBJECT` 覆盖 `session`、`model`、`skill`、`mcp` 和 `config`；`hanu help mcp [ACTION]` 列出 MCP 命令或说明指定动作；`hanu help task` 说明后台任务。所有 `list` 和 `show` 默认输出表格；脚本可加 `-f json`，用可重复的 `-c COLUMN` 选择列。`hanu config set KEY VALUE` 写入用户配置；`--project` 写入 `.hanu/config.json`，并拒绝配置一节列出的仅限用户配置的键。

| 目标 | TUI 操作 |
|---|---|
| 发送与补充 | `Enter` 提交；忙时并入 Steering 队列。`Alt+Enter` / `Shift+Enter` 换行，`Tab` 补全；支持多行移动、按词编辑和历史回溯。`Ctrl+Y` / `Alt+Y` 粘回 `Ctrl+U/K/W` 删除的文本，`Ctrl+_` 撤销，`Ctrl+R` 搜索输入历史。多行粘贴按一次 `Enter` 提交；达到 20 行或 2 KiB 的粘贴显示为一个 `[pasted N lines]` 或 `[pasted N KiB]` 标记，发送时展开原文。 |
| 编辑排队消息 | 编辑框为空时 `Alt+↑` 取回最近一条未发送输入；`↑` 仍查历史。取消本轮后队列暂停；下一条消息先按原顺序发送停放项。排队输入退出时不保存。 |
| 查看上下文 | 已完成的输出留在终端自身的回滚缓冲区。`Ctrl+O` 打开展开全部单元的全窗口对话查看器（草稿为空时 `PgUp` / `Home` 也可打开），查看器内 `Ctrl+T` 切换 Thinking。`/context` 按大小降序列出已提交上下文行，显示类型、轮次、预览、大小和占比（`r` 切到文件顺序，`Enter` 打开整行，`i` 显示原始文件，`y` 复制文件）。`/compact [focus]` 请模型自行压缩上下文，Hanu 只发送这条请求。`q` / `Esc` 关闭全窗口视图。 |
| 查看计划进度 | `Ctrl+T` 打开 Progress，列出 `main` 与各后台任务的计划条或状态及耗时（`1`–`9` 跳转，`Enter` 展开待办，`o` 实时跟随，`[` `]` 切换行）。计划由模型写在 `$HANU_TODO_FILE`。忙时状态行显示 `todo 3/6 ▸ <当前项>`。 |
| Bash 日志 | `Ctrl+P` 单次调用打开 Pager，多次调用打开 `/logs`。`/logs` 中 `f` 筛选失败/异常，`/` 实时过滤，`↑`/`↓` 选择，`Enter` 打开，`c` 查看完整命令，`b`/`Esc` 返回。Pager 中 `/` 搜索，`Home`/`End` 跳到首尾 512 KiB。 |
| 复制与链接 | 主视图的鼠标选择和 `Cmd`/`Ctrl`+点击链接由终端处理。全窗口视图中，左键拖选、双击或三击松手时经 OSC 52 复制，`y` 复制选区或已载入文本；`/copy`、`/copy code`、`/copy bash` 分别复制最近回答、代码块和完整 Bash 输出。`Ctrl`+点击打开链接（macOS 用 `open`，Linux 用 `xdg-open`，SSH 或无图形环境回退为 OSC 52 复制）。 |
| 分支与恢复 | `/rewind` 打开边界选择器（`Enter` 确认），`/rewind ID` 直接跳转，`/branch NAME [ID]` 新建或切换分支，`/clear` 回到根，`/ack-effects` 解锁崩溃遗留副作用。 |
| Advisor 后台任务 | 仅限使用 Responses 的交互式 `hanu advisor`：模型在 Bash 内通过 `hanu task watch --timeout-s N -- '<cmd>'`（N 必填，1–86400）、`task ls`、`task cancel ID` 管理最多 4 个隔离槽，并按额度自动唤醒（每个用户周期 6 次请求 + 快退熔断）。用户用 `/bg [ls\|cancel ID\|cancel all]` 查看或中止，用 `/pager bg-…` 查看归档。这样启动的 worker Hanu 使用自己的密钥：在用户配置中设置 `worker_api_key_env`（或 `HANU_WORKER_API_KEY_ENV`），值为保存该密钥的环境变量名。Bash 可以读取该密钥，父层密钥不会进入 Bash，worker 也不会再向下传递。 |
| 控制、主题与帮助 | `/retry` 查询状态，`/retry on` / `/retry off` 切换自动重试，`/segment` 重置连接段。忙时 `Esc` / `Ctrl+C` 或 `/cancel` 取消（`/` 弹窗打开时 `Esc` 先关闭弹窗）；空闲时 `Ctrl+C` 清草稿，空输入 1.5 秒内双 `Ctrl+C` 或 `/exit` 退出。`Ctrl+Z` 把 Hanu 挂起为 shell 作业（`fg` 恢复）；收到 SIGTERM 或 SIGHUP 时先交还终端，再与 `/exit` 一样退出；SIGHUP 之后或处于后台时，Hanu 最后写入终端的是交还终端时的模式重置（SIGHUP 之后只尽力写入），不打印退出行，`/resume` 也不重新启动。`/theme` 按内置与用户主题循环，`/theme NAME` 直接选择或热重载（只影响本地重绘，忙时可用）。`/image PATH` 预览本地图片，不写入模型上下文；助手回复中的本地 Markdown 图片自动渲染。`/` 打开分组命令弹窗（`Tab` 补全，`Enter` 执行，`Esc` 关闭）；`/skill NAME` 请求已索引 Skill；`/help` 查看快捷键。 |

## 会话与恢复

在原启动目录运行 `hanu --resume <sid>` 继续会话，或用 `hanu -c` 继续该目录最新的会话。放在最前面的 `-C DIR` 视同在 `DIR` 中启动。会话角色和启动环境指纹必须匹配；指纹包含 `PATH` 和 `HOME`，不包含 `TERM`、`TMUX_PANE`、`WINDOWID`、`SSH_CONNECTION` 等终端、窗格、窗口和连接变量。`-n NAME` 为新会话命名，`--session-id ID` 指定其 ID。

想换个思路又不改动原对话，可以运行 `hanu --resume <sid> --fork` 或 `hanu -c --fork`。新会话从原会话已发布的历史继续，无需退出原会话。`-n NAME` 和 `--session-id ID` 指定新会话的名称和 ID。**两个会话修改的是同一批文件。** 请等前台命令和后台任务结束后再运行 `--fork`。

若崩溃后留有未决前台或后台副作用（`EffectsUnknown`），核实工作区和外部进程后运行 `/ack-effects` 解锁（不会自动重跑）。

`hanu usage --agents [SID]` 列出各次 worker 运行的用量和合计，费用以微美元计。在 Hanu 的 Bash 中可省略 `SID`。`--max-cost` 计入 worker 上报的费用。

`hanu session list` 按最近活动列出本目录的会话，`session show <sid>` 显示单个会话。`session log <sid>` 只读扫描并校验到 `head` 的已发布谱系，输出 JSONL，不加载模型或重试配置，也不用凭据。`session export <sid> [-f json|md]` 不调用模型，输出执行过的命令及退出码、用量和最后一条回答，校验失败的日志行标为不完整。`session rm <sid>` 和 `session prune --older 30d` 不会删除运行中或仍在启动的会话。会话保存在 `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`；相对 `XDG_DATA_HOME` 会被忽略，没有绝对 `HOME` 时不能持久化。

`hanu session export <sid> -f json` 的 `changed_files` 按当前谱系列出各轮工作树的净变化，包括同期的外部编辑。每条记录对应本轮结束时的会话 `head`。状态为 `ok`、`files` 为空且 `truncated` 为 `false` 才表示没有变化。`unavailable` 和 `not_git` 表示无法取得列表，原因见 `reason`。缺少条目表示该轮没有记录。导出只读日志，不运行 Git，列出路径和增删行数，不含补丁。Markdown 和整次运行的交接记录沿用各自的格式。

TUI 中 `/resume` 按最近活动列出本目录的会话，每个会话两行：名称或首条消息，然后是最近活动时间、Git 分支、角色、日志大小、有未结算后台任务时的 `bg` 和状态。输入文字即搜索，`Esc` 清空搜索。`Space` 预览完整对话。`Enter` 结束当前会话并在同一终端继续所选会话。

`Ctrl+R` 重命名所选会话，`Ctrl+A` 在本目录与所有项目间切换，`Ctrl+B` 只显示当前 Git 分支的会话，`Ctrl+W` 另外列出本仓库其他工作树的会话，搜索为空时 `Esc` 关闭。当前会话、被其他 Hanu 占用的会话（`in use`）及在其他启动环境中创建的会话（`other env`）不可选。列表打开后才被占用或损坏的会话会在按 `Enter` 时发现，当前会话继续。新进程保留本次启动的参数，其他项目的会话在其启动目录中继续。`/rename NAME` 为当前会话命名，`/rename` 显示当前名称。

`/rewind` 不是 `git reset`：它移动会话 head，恢复闭合上下文和已提交的 Bash `cwd`/导出环境，并重置 WS 前缀。改写的工作区文件、Git 引用和其他外部副作用不会回滚。

## Headless 模式

`hanu -p 'PROMPT'` 只运行一轮：最终回答写入 stdout，诊断写入 stderr，不读取 stdin。

`--json-events` 从 stdin 每行读取一个 JSON 对象：`{"user":"文本"}`、`{"cancel":true}` 或 `{"control":"/retry off"}`。可用 `-p PROMPT` 启动首轮。事件流以一条 schema 2 的 `start` 记录开头（启动失败时为 `start_error`），每轮输出一条带 `stop_reason` 的 `result`；控制命令不产生 `result`。读到 EOF 后，Hanu 完成当前轮并处理完队列再退出。来自管道或文件的 JSON 输入读取到 EOF；终端 stdin 被忽略，因此 `-p PROMPT --json-events` 在首轮结束后退出。

使用 `-p` 或 `--json-events` 时，可设置进程级上限，例如 `--max-turns 10 --max-cost 0.50 --timeout 30m`。轮数只计已完成的模型响应，失败请求报告的用量也计费，耗时包含空闲时间。默认在下一批工具回执中提醒模型，由模型决定是否继续；加上 `--hard-limits` 后，达到轮数或费用上限会阻止下一次请求（退出码 `3`），超时则取消（退出码 `124`）。已发出的请求仍可能超支，严格限额请在网关设置预算。`stop_reason` 取值为 `done`、`cancelled`、`error`、`stream_dropped_after_tool`、`turn_limit`、`cost_limit` 或 `timeout`。上限原因也可能表示模型收到软限制提醒后完成了本轮。

设置 `--max-cost` 时，请在模型目录中配置 `price.input` 和 `price.output`。Kimi 和 Messages 还需要 `price.cache_write`。缺少必需的单价时，软限制会发出警告，费用显示为未知；加上 `--hard-limits` 后，Hanu 会在发送请求前报 `CostUnenforceable` 并退出（退出码 `2`）。运行中费用变为未知时，硬限制会阻止下一次请求或重试。

流式响应中途断连时，Hanu 默认重试，不会重复执行此前的工具调用。将 `retry.retry_on_midstream_drop` 设为 `false` 可关闭中途断连重试。如果本轮此前已执行过工具，后续响应因中途断连最终未能完成，`result` 和交接记录中的 `stop_reason` 均为 `stream_dropped_after_tool`。

`--heartbeat 30s` 在当前轮次连续 30 秒没有输出时报告活跃状态（间隔可设为 `1s` 到 `1h`）。心跳写入 JSON 事件流，纯文本 `-p` 模式下写入 stderr；输出流忙时跳过。

`stop_reason` 不为 `done` 时，Hanu 不调用模型，向会话的 `handoff/` 目录导出 JSON 和 Markdown 交接记录，`result.handoff` 给出两个路径。用 `--handoff DIR` 更改目录，或用 `--no-handoff` 关闭导出。`--handoff-note` 默认关闭，开启后软限制提醒会请模型把进度和下一步写入 `$HANU_NOTE_FILE`；硬限制下不请求交接说明，也不增加轮次。

## 配置

优先级为 **CLI > `HANU_*` 环境变量 > `.hanu/config.json` > 用户配置 > 内建默认值**。用户配置取绝对 `$XDG_CONFIG_HOME/hanu/config.json`，否则取 `$HOME/.config/hanu/config.json`（需要绝对 `HOME`）。用户可在配置文件所在目录添加模型目录文件 `models.json`。模型 ID 相同时，`.hanu/models.json` 逐字段覆盖用户设置。

网关、模型、推理强度、上下文容量和软预算可用 `HANU_BASE_URL`、`HANU_MODEL`、`HANU_REASONING_EFFORT`、`HANU_CONTEXT_WINDOW`、`HANU_CONTEXT_BUDGET` 或 CLI 参数覆盖。

信任边界：Hanu 自动读取启动目录的 `.hanu/config.json`，不弹信任提示。项目配置不能设置 `base_url`、`api_key_env`、`extra_headers`、`worker_api_key_env`、`mcp_servers` 或 `aa_api_key_env`：读取这些键的命令遇到项目中的非 null 值即报 `InvalidConfig`，不读取该键的命令忽略它。只有用户配置能设置 `mcp_servers`。其他受保护的键可有环境变量或命令行参数覆盖（`aa_api_key_env` 和 `worker_api_key_env` 有对应的环境变量，没有 CLI 参数）。`Authorization`、`x-api-key` 和 `anthropic-version` 是保留请求头，不区分大小写。项目配置仍可改变 Skills 目录；`bash` 以当前用户权限运行，无命令审批或内置沙箱。提供凭据前请先检查陌生项目的配置。

启动或恢复 agent 会话时，Hanu 从启动目录向上查找最近的 `AGENTS.md`，最多读取 32 KiB 加入模型提示词。查找到 Git 工作树根目录为止；不在 Git 工作树内时到文件系统根目录为止。Advisor 不查找该文件。

### 使用本地 MCP 服务

**即使是 `ls` 也会以当前用户身份运行本地程序，没有沙箱。** 只配置可信的服务。Bash 能读取 MCP 凭据，服务输出可能进入会话归档。模型通过唯一的工具 Bash 执行这些命令。MCP 命令本身不需要模型 API 密钥。

假设 `/opt/bin/notes` 是提供 `echo` 工具的 stdio 服务。若服务需要令牌，请在启动 Hanu 前导出 `MCP_NOTES_TOKEN`。`config set` 会替换整个服务映射。不需要令牌时可省略 `env`。

```sh
hanu config set mcp_servers '{"notes":{"transport":"stdio","command":"/opt/bin/notes","args":["--stdio"],"env":{"TOKEN":"MCP_NOTES_TOKEN"}}}'
hanu mcp ls
hanu mcp show notes echo
hanu mcp call notes echo '{"text":"hello"}'
hanu mcp call notes echo '{"text":"hello"}' -f json -c tool -c content
```

请使用可执行文件的绝对路径。Hanu 在 `/` 中原样传入参数，只传递 `PATH`、`HOME` 和显式绑定的变量。每个目标变量都映射到以 `MCP_` 开头的变量名，不要填写密钥值。`config get mcp_servers` 只显示服务名与传输方式。绑定的变量缺失或为空时，对应服务不可用。每次调用都通过 stdio 实时联系服务，不使用缓存，不支持 HTTP。

`call` 在管道中也默认输出文本。用 `-f json` 获取带类型的内容，用 `-c` 选择字段。工具名为 `-echo` 时，运行 `hanu mcp show notes -- -echo`。部分服务不可用或工具报错时仍输出结果，退出码为 `1`。若回复丢失，请先确认操作是否生效，再决定是否重试。

### 模型目录：DeepSeek、GLM 和 Kimi

在 `models.json` 中指定 `api` 和 `profile`。Hanu 不会根据模型 ID 或网关的 `/models` 列表推断这两个字段。若省略 `api` 或设为 `"unknown"`，Hanu 会警告并使用 Responses。Chat Completions 要求 `profile` 为 `deepseek`、`glm` 或 `kimi`，其他 API 不接受 `profile`。模型目录无效时，Hanu 会在标准错误中指出文件和原因。如果出错的字段分别来自用户和项目模型目录，错误消息会列出两个文件。

```json
{
  "version": 1,
  "models": {
    "deepseek-flash": {"api": "chat_completions", "profile": "deepseek", "default_effort": "high"},
    "deepseek-v4-pro": {"api": "chat_completions", "profile": "deepseek", "default_effort": "high"},
    "glm-5.3": {"api": "chat_completions", "profile": "glm", "default_effort": "high"},
    "glm-5.4": {"api": "chat_completions", "profile": "glm", "default_effort": "high"},
    "kimi-k3": {"api": "chat_completions", "profile": "kimi", "default_effort": "high"},
    "kimi-k3.1-pro": {"api": "chat_completions", "profile": "kimi", "default_effort": "high"}
  }
}
```

每次运行只使用一个可信的基础 URL。请将对应的 Bearer 令牌放入 `HANU_API_KEY` 或 `--api-key-env` 指定的环境变量中。`profile` 不决定请求发往哪里。请通过用户配置的 `base_url`、`HANU_BASE_URL` 或 `--base-url` 指定地址。Hanu 保留代理路径，只追加一次 `/chat/completions`。

```sh
hanu model list --offline -c id -c api -c profile
hanu probe --model deepseek-flash --base-url https://api.deepseek.com --api-key-env DEEPSEEK_API_KEY
hanu probe --model glm-5.4 --base-url https://api.z.ai/api/paas/v4 --api-key-env GLM_API_KEY
hanu probe --model kimi-k3 --base-url https://api.moonshot.ai/v1 --api-key-env MOONSHOT_API_KEY
```

使用 Chat 时，`transport` 设为 `"auto"` 或 `"sse"` 都使用 SSE。设为 `"ws"` 或启用 `store: true` 会报 `InvalidConfig`。DeepSeek 和 GLM 显式启用思考模式。Kimi 始终启用思考，Hanu 不发送 `thinking`，每次请求的输出上限为 16,384 个 token。探测结果中的 `writes` 表示缓存写入量。用 `--effort low|high|max` 指定推理强度，默认为 `high`。用 `hanu model show ID` 查看 `profile` 及其来源。

**Chat 的推理文本以明文保存在会话的 `blobs/` 目录中。** 切换 API、端点或模型时，Hanu 会略去其他来源的私有推理。笔记和编辑过的行即使没有推理文本也能重放。Chat 不支持 Advisor 后台任务，`/bg` 返回 `TaskUnavailable`。所选历史中若有后台结果，请使用 Responses 恢复会话，或回退到这些结果之前。

### 通过 Anthropic Messages 使用 Claude

在**用户配置** `config.json` 中指定端点和存放密钥的环境变量：

```json
{
  "base_url": "https://api.anthropic.com",
  "api_key_env": "ANTHROPIC_API_KEY",
  "model": "claude-sonnet-5-5"
}
```

在同目录的 `models.json` 中选择 `messages`，省略 `profile`：

```json
{
  "version": 1,
  "models": {
    "claude-sonnet-5-5": {"api": "messages"},
    "claude-opus-5-5": {"api": "messages"}
  }
}
```

在 shell 中导出 `ANTHROPIC_API_KEY`，然后在项目目录执行 `hanu probe`。探测成功时，输出包含 `sse PASS: api=messages` 和各项用量，包括缓存写入量。执行 `hanu -p '请执行 pwd 并报告当前目录。'`，再用 `hanu -c -p '刚才在哪个目录？'` 恢复会话。

Messages 仅支持 SSE（`auto` 或 `sse`），要求 `store:false`。模型采用自适应思考，用 `--effort low|medium|high|xhigh|max` 指定推理强度，默认为 `medium`。**Hanu 将思考文本以明文保存在会话的 `blobs/` 目录中。** 恢复会话时，只有 API、端点和模型都与原来相同，Hanu 才会原样重放带签名的思考块。

### 价格和用量

在 `models.json` 的模型条目中添加 `price`。以下单价仅用于演示，单位为美元/百万 token，请按实际账单填写。单价须为非负十进制数，不能用科学计数法，小数部分最多九位（不计末尾的零）。项目中的 `price` 会整体覆盖用户为同一模型配置的 `price`。用 `hanu model show ID` 或 `hanu model list -c id -c price` 核对生效的单价。

```json
{"price": {"input": 4, "cached_input": 1, "cache_write": 5, "output": 8}}
```

输入量包含缓存读取量和写入量，`cached` 只计读取量。省略 `cached_input` 时，读取按 `input` 计费。按上例，10 个输入 token 中有 3 个读自缓存、2 个写入缓存，另有 7 个输出 token，费用为 `5×4 + 3×1 + 2×5 + 7×8 = 89` 微美元。每次请求尝试只对总和四舍五入一次。

计量行和 `/context` 用 `?` 表示费用未知，用 `$0` 表示已知费用为零。若供应商未报告读取量，Hanu 按读取量为零估算，费用带 `~` 前缀。

如果 Kimi 的响应中缺少 `prompt_tokens_details.cache_write_tokens`，Hanu 按写入量为零计费。Moonshot 只对收取缓存写入费用的模型报告写入量；若实际有写入而响应漏报，显示的费用会偏低。设置费用硬上限时，启动前仍须配置 `price.cache_write`。

TUI 中 `/usage`（或 `/cost`）打开有三页的面板。Session 页显示计量行记录的本会话费用、缓存命中率和 token 用量。Agents 页读取与 `hanu usage --agents` 相同的用量文件，列出本会话的 worker 及合计；`r` 重新读取。Stats 页汇总本机全部会话：52 周活动热力图，以及会话数、活跃天数和按模型的 token、费用与占比；`r` 在全部时间、7 天和 30 天之间切换。没有单价的模型显示 `—`，并提示配置单价。

### 主题

TUI 内置四套主题：`main`（默认）、`moon`、`dawn`（Rosé Pine）与浅色的 `mist`。可用 `hanu --theme dawn`、`HANU_THEME` 或 `"theme": "dawn"` 选择，也支持将自定义 JSON 色板放在 `~/.config/hanu/themes/<name>.json` 并用 `/theme <name>` 热重载。

## 参与贡献

本仓库不接受外部贡献者的拉取请求。问题和建议请通过 issue 反馈。

[架构与设计](docs/zh/DESIGN.md) · [AGPL-3.0-only 许可证](LICENSE)
