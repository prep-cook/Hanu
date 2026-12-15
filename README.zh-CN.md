[English](README.md) | **简体中文**

# Hanu

Hanu 是面向 Linux 与 macOS 的终端编程助手：模型只用一个工具 `bash` 读写文件、运行程序。它沿用 FreeHand 的单工具思路和 `omp` 式终端交互；Zig `0.17.x` 将领域模型、存储/传输/执行、运行时和前端组成四层单向依赖图（DAG）。内联终端界面使用 `libvaxis`，脚本模式与它共享会话和执行逻辑，并支持交互式 `advisor` 角色与 4 槽隔离后台任务。

## 设计哲学

Hanu 保留 FreeHand 的灵魂，并补齐三个维度：

- **对模型极简**：Shell、Memory、Meter，尽可能少的宿主干预。
- **对人类友好**：舒服的 TUI、高信息密度、清晰的执行过程、随时可以介入。
- **对系统严谨**：可靠的持久化、恢复、重试、取消和副作用管理。

凝练为三条核心原则：

> **模型拥有决策权，用户拥有控制权，宿主负责事实的可靠性。**

每增加一个功能，先问三个问题：

1. 这是模型自己无法解决的问题吗？
2. 这是人类理解或控制 Agent 所必需的吗？
3. 这是宿主为了保证正确性必须承担的责任吗？

如果三个答案都是否，那就不应该加入。

## 构建与第一次运行

需要 Linux 或 macOS、Zig `0.17.x`，以及 `PATH` 上的 `bash` 和支持 `-0` 的 `env`。从仓库根目录运行：

```sh
zig build                 # 安装到 zig-out/bin/hanu；首次构建 TUI 需取得固定依赖
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

只需要脚本模式？改用 `zig build -Dtui=false`，无需下载 `libvaxis`；对应测试是 `zig build test -Dtui=false`。

**先确认项目信任边界。** Hanu 自动读取启动目录的 `.hanu/config.json`，不弹信任提示。项目配置不能设置 `base_url`、`api_key_env`、`extra_headers` 或 `aa_api_key_env`：读取某项的命令遇到项目中的非 null 值即报 `InvalidConfig`，不读取该项的命令会忽略它。只有用户配置、`HANU_*` 环境变量和 CLI 参数能覆盖这些项的内建默认值（`aa_api_key_env` 有 `HANU_AA_API_KEY_ENV`，没有 CLI 参数）。项目仍可改变 Skills 目录；`bash` 以当前用户权限运行，无命令审批或内置沙箱。请先检查陌生项目的配置，再提供凭据。

启动或恢复 agent 会话时，Hanu 从启动目录向上查找最近的 `AGENTS.md`，最多读取 32 KiB 加入模型提示词。查找到 Git 工作树根目录为止；不在 Git 工作树内时，到文件系统根目录为止。Advisor 不查找该文件。

默认连接 `http://127.0.0.1:8317/v1` 的 Responses 接口，模型为 `gpt-5.4`。将网关凭据放入环境变量 `HANU_API_KEY`；其他网关、模型、推理强度、上下文容量或软预算可用 `HANU_BASE_URL`、`HANU_MODEL`、`HANU_REASONING_EFFORT`、`HANU_CONTEXT_WINDOW`、`HANU_CONTEXT_BUDGET` 或 CLI 选项覆盖。

```sh
hanu probe                              # auto 分别探测 WS 和 SSE；无密钥：SKIP，退出 77，不发请求
hanu model list --refresh               # 查询并缓存网关模型列表与本地能力元数据
hanu                                    # 以默认 agent 角色启动 TUI，也可传一个首题参数
hanu advisor                            # 以 Advisor 角色启动 TUI（读取 ~/.config/hanu/advisor.md，开放 /bg 与后台任务）
hanu -p '说明这个项目如何运行测试'         # 最终回答写入 stdout，诊断写入 stderr
printf '%s\n' '{"user":"列出这些测试"}' | hanu --json-events
hanu skill list                         # 列出本地 Skills，无需模型调用
hanu config show                        # 列出每项设置及设定它的层
```

`--json-events` 从 stdin 每行读取一个 JSON 对象：`{"user":"文本"}`、`{"cancel":true}` 或 `{"control":"/retry off"}`。可用 `-p PROMPT` 启动首轮。首行是 schema 2 的 `start` 记录；启动失败时只输出 `start_error`。每轮输出一条带 `stop_reason` 的 `result`，控制命令不产生 `result`。读到 EOF 后，Hanu 完成本轮并处理完队列再退出。

JSON 输入来自管道或文件时，Hanu 读取到 EOF。stdin 为终端时不读取，`-p PROMPT --json-events` 在首轮结束后退出。纯文本 `-p` 不读取 stdin。

使用 `-p` 或 `--json-events` 时，可为整个进程设置上限，例如 `--max-turns 10 --max-cost 0.50 --timeout 30m`。轮数只计已完成的模型响应，失败请求报告的用量也计费，耗时包括空闲时间。默认在下一批工具回执中提醒模型，由模型决定是否继续。加上 `--hard-limits` 后，达到轮数或费用上限会阻止下一次请求（退出码 `3`），超时则取消当前任务（`124`）。费用硬限制要求模型目录中有单价。已发出的请求仍可能超支，要严格限制费用，请在网关设置预算。

`stop_reason` 的值为 `done`、`cancelled`、`error`、`turn_limit`、`cost_limit` 或 `timeout`。后三种也可能表示模型收到软限制提醒后正常完成了本轮。

加上 `--heartbeat 30s` 后，如果当前轮次连续 30 秒没有输出，Hanu 就发送心跳。间隔可设为 `1s` 到 `1h`。心跳写入 JSON 事件流，纯文本 `-p` 模式下写入 stderr。输出流忙时跳过本次心跳。

当 `stop_reason` 不为 `done` 时，Hanu 会在会话的 `handoff/` 目录下导出 JSON 和 Markdown 交接记录，不调用模型。`result.handoff` 列出两个文件的路径。用 `--handoff DIR` 更改目录，或用 `--no-handoff` 关闭自动导出。

`--handoff-note` 独立于自动导出，默认关闭。开启后，软限制提醒会请模型把进度和下一步写入 `$HANU_NOTE_FILE`。硬限制下不请求交接说明，也不增加轮次。

`probe` 每种选定传输只尝试一次；有凭据但探测失败时退出 1，不会报 SKIP。`hanu --help` 列出全部参数（`--effort` 为 `--reasoning-effort` 别名），`hanu help OBJECT` 说明 `session`、`model`、`skill`、`config`。所有 `list` 和 `show` 输出表格；脚本可加 `-f json`，`-c COLUMN`（可重复）选择列。`hanu config set KEY VALUE` 写入用户配置；`--project` 写入 `.hanu/config.json`，并拒绝仅限用户配置的键。配置优先级为 **CLI > `HANU_*` > `.hanu/config.json` > 用户配置 > 默认值**。用户配置取绝对 `$XDG_CONFIG_HOME/hanu/config.json`，否则取 `$HOME/.config/hanu/config.json`（需要绝对 `HOME`）；本地模型能力目录可放在 `~/.config/hanu/models.json` 与 `.hanu/models.json`。

在目录中为模型配置 `price`，例如 `{"version":1,"models":{"my-model":{"price":{"input":1.25,"cached_input":0.125,"output":10}}}}`。单价以每百万 token 的美元数计。省略 `cached_input` 时，缓存 token 按 `input` 单价计费。`hanu model show ID` 和 `hanu model list -c id -c price` 显示已配置的单价。计量行和 `/context` 用 `?` 表示费用未知，用 `$0` 表示已知费用为零；供应商未报告缓存用量时，费用带 `~` 前缀。

TUI 内置四套主题：`main`（默认）、`moon`、`dawn`（Rosé Pine）与浅色的 `mist`。可用 `hanu --theme dawn`、环境变量 `HANU_THEME` 或配置项 `"theme": "dawn"` 选择，也支持将自定义 JSON 色板放在 `~/.config/hanu/themes/<name>.json` 并用 `/theme <name>` 热重载。

## 会话与交互

在**原启动目录**运行 `hanu --resume <sid>` 可继续会话，`hanu -c` 继续该目录最新的会话；放在最前面的 `-C DIR` 视同在 `DIR` 中启动。会话角色和启动环境指纹必须匹配。指纹包含 `PATH` 和 `HOME`，不包含 `TERM`、`TMUX_PANE`、`WINDOWID`、`SSH_CONNECTION` 等与终端、窗格、窗口和连接有关的变量。`-n NAME` 为新会话命名，`--session-id ID` 指定其 ID。若崩溃后留有未决前台或后台副作用（`EffectsUnknown`），核实工作区和外部进程后用 `/ack-effects` 解锁（不会自动重跑）。`hanu session list` 按最近活动列出本目录的会话，`session show <sid>` 显示单个会话。`hanu session log <sid>` 只读扫描已发布 head 的谱系，输出 JSONL，不加载模型或重试配置，也不用密钥。`session export <sid> [-f json|md]` 不调用模型，输出执行过的命令及退出码、用量和最后一条回答，校验失败的日志行标为不完整。`session rm <sid>` 和 `session prune --older 30d` 不会删除运行中或仍在启动的会话。会话保存在 `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`；忽略相对 `XDG_DATA_HOME`，若也没有绝对 `HOME` 就不能持久化。

| 想做什么 | 在 TUI 中操作 |
|---|---|
| 发消息或补充指令 | `Enter` 提交；忙时排入下一轮（Steering）。`Alt+Enter` / `Shift+Enter` 换行，`Tab` 补全；支持多行移动、按词编辑和历史回溯；`Ctrl+Y` / `Alt+Y` 粘回 `Ctrl+U/K/W` 删除的文本，`Ctrl+_` 撤销；`Ctrl+R` 搜索输入历史；粘贴多行后按一次 `Enter`，达到 20 行或 2 KiB 的粘贴显示为一个 `[pasted N lines]` 或 `[pasted N KiB]` 标记，发送时展开为原文 |
| 重编排队消息 | 编辑框为空时按 `Alt+↑` 取回最近一条未消费输入；普通 `↑` 仍查历史。取消本轮后队列暂停，下次发消息时先按原顺序发送停放项。退出不保存排队输入。 |
| 查看工具与上下文 | 已完成的输出留在终端自身的回滚缓冲区。`Ctrl+O` 打开全窗口对话查看器并展开所有单元，草稿为空时按 `PgUp` / `Home` 也会打开；查看器内 `Ctrl+T` 显示或隐藏 Thinking，`PgUp/PgDn`、`Home/End`、滚轮或右侧可拖拽滑块滚动。`/context` 按大小降序列出已提交的上下文行，显示类型、轮次、预览、大小和占比；`r` 切换为文件顺序，`Enter` 打开整行，`i` 查看完整账目和原始文件，`y` 复制整个文件。`Ctrl+T` 打开 Progress：`main` 与各后台任务的计划进度条或状态及耗时；`1`–`9` 跳行，`Enter` 展开计划项，`o` 实时跟随一行，`[` `]` 切换行。忙时状态行显示计划 `todo 3/6 ▸ <当前项>`，计划由模型写在 `$HANU_TODO_FILE`。`q` / `Esc` 关闭全窗口视图 |
| 查看与搜索 Bash 日志 | `Ctrl+P` 单次调用直接进 Pager，多次打开 `/logs` 列表；`/logs` 支持 `f` 仅看异常、`/` 实时过滤、`↑`/`↓` 选择、`Enter` 打开、`c` 看原命令、`b`/`Esc` 返回。Pager 支持 `/` 搜索与大归档窗口滑动（`Home`/`End` 跳首尾 512 KiB） |
| 选区复制与超链接 | 主视图中鼠标选择和 `Cmd`/`Ctrl`+点击链接由终端处理。查看器和其他全窗口视图中，左键拖选/双击/三击松手即经 OSC 52 复制，按 `y` 复制选区或当前正文；`/copy`、`/copy code`、`/copy bash` 分别复制最近回答、代码块与完整 Bash 输出；在这些视图中 `Ctrl+左键` 打开链接（macOS 调 `open`、Linux 调 `xdg-open`，无图形/SSH 回退复制） |
| 回到某轮或另开分支 | `/rewind` 选边界（`Enter` 确认），`/rewind ID` 直接回退，`/branch NAME [ID]` 新建或切换分支；`/clear` 回到根；`/ack-effects` 确认并解锁崩溃遗留副作用 |
| 切换或命名会话 | `/resume` 按最近活动列出本目录的会话，每个会话两行：名称或首条消息，下面是最近活动时间、角色、日志大小、`bg`（有未结算的后台任务）和状态。输入文字即搜索，`Esc` 清空搜索；`Space` 预览完整对话记录；`Enter` 结束当前会话并在同一终端继续所选会话；`Ctrl+R` 重命名所选会话；`Ctrl+A` 在本目录与所有项目之间切换；搜索为空时按 `Esc` 关闭。当前会话、被其他 Hanu 占用（`in use`）的会话和在其他启动环境中创建（`other env`）的会话不可选；列表打开后才被占用或损坏的会话会在按 `Enter` 时被发现，当前会话继续。新进程保留本次启动的参数，其他项目的会话在其启动目录中继续。`/rename NAME` 为当前会话命名，`/rename` 显示当前名称 |
| Advisor 后台任务 | 仅交互式 `hanu advisor` 可用：模型在 Bash 内通过 `hanu task watch [--timeout-s N] -- '<cmd>'` / `task ls` / `task cancel ID` 管理最多 4 个隔离后台槽并在结算后自动唤醒（每人类周期上限 6 次请求 + 快退熔断）；用户可用 `/bg [ls\|cancel ID\|cancel all]` 查看或中止，`/pager bg-…` 看归档 |
| 控制请求与工具 | `/retry` 查重试状态，`/retry on`、`/retry off` 切换；`/segment` 重置连接段。忙时 `Esc` / `Ctrl+C` 或 `/cancel` 中断（`/` 弹窗打开时 `Esc` 先关闭弹窗）；空闲时 `Ctrl+C` 清草稿，空输入 1.5 秒内双 `Ctrl+C` 或 `/exit` 退出 |
| 切换主题 | `/theme` 按内置与用户主题循环，或用 `/theme NAME` 直接切换/热重载。只影响当前界面，忙时也可切换 |
| 预览本地图片 | `/image PATH` 在当前视口预览本地图片（不写入模型上下文）；助手回复中的本地 Markdown 图片也会自动渲染 |
| 使用命令、技能或帮助 | `/` 在输入框上方打开分组的命令弹窗（`Tab` 补全，`Enter` 执行，`Esc` 关闭）；`/skill NAME` 请求使用已索引的 Skill；`/help` 查看快捷键 |

**`/rewind` 不是 `git reset`**：它移动会话 head，恢复上下文和已提交的 Bash 目录/导出环境，重置 WS 前缀。已改写的工作区文件、Git 引用和其他外部副作用都不会回滚。

在 `herdr-core` (`hc`) 中无需插件：TUI 用 OSC 7501 报告状态，用 OSC 7 / OSC 2 报告目录和标题，支持 `hc send --wait` 与 `hc read --lines N`。hc 0.1.17 的顶层 `cwd` 是启动目录，已提交的前台目录看 `foreground.cwd`。

[架构与配置细节](docs/zh/DESIGN.md) · [MIT 许可证](LICENSE)
