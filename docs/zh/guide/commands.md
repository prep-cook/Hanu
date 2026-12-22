# 命令与按键

在空输入框中输入 `/` 列出命令（`Tab` 补全；`Enter` 执行，需要参数的命令只补全；`Esc` 关闭），输入 `/help` 查看按键。

[提问与中断](#提问与中断) · [查看输出](#查看输出) · [切换模型或服务商](#切换模型或服务商) · [会话](#会话) · [后台任务](#后台任务) · [全屏与鼠标](#全屏与鼠标) · [设置与用量](#设置与用量) · [在 shell 中使用](#在-shell-中使用)

## 提问与中断

| 按键或命令 | 作用 |
|---|---|
| `Enter` | 发送。轮次运行中则排队，用于引导模型 |
| `Alt+Enter`、`Shift+Enter` | 换行 |
| 空草稿上按 `Alt+↑` | 取回最新的排队消息 |
| `Esc`、`Ctrl+C`、`/cancel` | 中断当前轮次并暂停队列。Hanu 保留已收到的回答文本，你可以让它继续回答。下次发送时，队列中的消息先发出 |
| 空闲时按 `Ctrl+C` | 清空草稿。空草稿上 1.5 秒内连按两次退出 |
| `/exit` | 退出。排队的消息不保存 |
| `Ctrl+Z` | 挂起，`fg` 返回 |
| `Ctrl+R` | 搜索输入历史：输入关键字，`Ctrl+R` 或 `↑` 找更早的，`Enter` 编辑，`Esc` 保留原草稿 |
| `Ctrl+A` / `Ctrl+E`、`Alt+B` / `Alt+F` | 跳到行首或行尾；按词移动 |
| `Ctrl+U` / `Ctrl+K` / `Ctrl+W` | 删到行首、删到行尾、删一个词 |
| `Ctrl+Y` / `Alt+Y`、`Ctrl+_` | 粘贴删掉的或更早删掉的文本；撤销 |
| `/skill NAME` | 运行一个 [Skill](configuration.md#skills-与-mcp) |

粘贴内容达到 20 行或 2 KiB 时显示为一个 `[pasted …]` 标记，发送时仍是全文；超过 64 KiB 的粘贴会被拒绝。

## 查看输出

行内模式下，已完成的输出留在终端回滚区。

| 按键或命令 | 作用 |
|---|---|
| `Ctrl+O`、`PgUp`、空草稿上按 `Home` | 打开全部展开的完整记录；其中按 `Ctrl+T` 显示或隐藏思考 |
| `Ctrl+P`、`/logs` | Bash 日志（只有一条时 `Ctrl+P` 直接打开）。`↑`/`↓` 选择，`Enter` 打开，`c` 查看命令，`f` 只看失败项，`/` 过滤 |
| 日志内 | `/` 搜索（全小写时忽略大小写），`Home`/`End` 跳到首个或末个 512 KiB，`b` 返回列表 |
| `/pager [bg-ID]` | 打开 Bash 日志或后台任务的输出 |
| `Ctrl+T` | 进度：待办与后台任务。`1`–`9` 跳转，`Enter` 展开待办，`o` 实时跟随 |
| `/context` | 模型能看到的内容，按大小排列。`r` 按文件顺序，`Enter` 打开，`i` 原始文件，`y` 复制 |
| `/compact [FOCUS]` | 让模型压缩上下文 |
| `/copy`、`/copy code`、`/copy bash` | 复制最新回答、其中的代码块或最近的 Bash 输出 |
| `/image PATH` | 预览本地图片，不发给模型 |
| `q`、`Esc` | 关闭全窗口视图 |

## 切换模型或服务商

| 命令 | 作用 |
|---|---|
| `/model` | 从任一服务商选模型：`↑`/`↓` 选模型，`←`/`→` 选推理强度，`Enter` 保存为默认值，`s` 仅用于当前会话。`a` 添加模型，`e` 编辑 |
| `/model [PROVIDER/]ID` | 使用列表中没有的模型 |
| `/effort` | 只调整推理强度。仅当正在使用默认模型时，`Enter` 才会保存；`s` 仅用于当前会话 |

选择从下一轮起生效。选用另一个服务商的模型时，Hanu 重启并回到同一会话。如果项目配置覆盖了新默认值，当前会话不变。添加服务商见[服务商](configuration.md#服务商)。

## 会话

| 命令 | 作用 |
|---|---|
| `/resume` | 切换到另一个会话，需等当前轮次结束 |
| `/rename [NAME]` | 为当前会话命名；不带参数时显示名称 |
| `/rewind [ID]` | 回到较早的轮次；不带 ID 时弹出列表 |
| `/branch NAME [ID]` | 创建或切换对话分支 |
| `/clear` | 回退到空历史，其他分支保留 |
| `/ack-effects` | 崩溃后，核对过实际执行了什么再解锁 |
| `/segment` | 开始新的服务商连接分段 |

`/rewind` 和 `/branch` 的 `ID` 是 `/rewind` 列表中显示的编号。

## 后台任务

后台任务要求使用 `hanu advisor` 和 Responses API，由模型发起。

| 按键或命令 | 作用 |
|---|---|
| `Ctrl+B` | 把运行中的 Bash 命令转入后台（tmux 中按两次） |
| `/bg`、`/bg ls` | 列出任务 |
| `/bg cancel ID`、`/bg cancel all` | 停止任务 |
| `/pager bg-ID` | 查看任务输出 |

限制任务数量见[限额与价格](configuration.md#限额与价格)。

## 全屏与鼠标

| 命令或按键 | 作用 |
|---|---|
| `/tui fullscreen`、`/tui default` | 进入全屏，或回到行内模式。保存设置并重启到同一会话 |
| `/tui` | 显示当前模式 |

轮次运行中、有排队消息、后台任务未结束或设置了 `HANU_TUI` 时，`/tui` 无法切换。

全屏模式下：

| 按键或鼠标 | 作用 |
|---|---|
| 滚轮、`PgUp`、`PgDn` | 滚动；空草稿上 `Home` 到开头，`End` 重新跟随新输出 |
| `Ctrl+O`、点击命令组 | 展开或收起该组 |
| `Ctrl+F` | 查找：`Enter` 跳到匹配项，`n`/`N` 下一个或上一个，`Esc` 返回。其中按 `Ctrl+T` 显示或隐藏思考 |
| 点击按键提示 | 等同按下该键 |
| 点击 `/` 列表中的命令 | 补全但不执行 |
| 点击后台任务行 | 打开其日志（有日志时） |

**其他可点击的位置。** 行内对话把鼠标留给终端。`/model`、`/effort`、`/resume`、全窗口视图和全屏模式会接管鼠标：

- 点击底部标签等于按下对应按键。
- 点击行或选项即选中，再点一次行等于按 `Enter`（在 `/rewind` 中即回退）。`/model` 和 `/effort` 中点击只选中。
- 在设置面板中可点击标签页和输入框。双击不会批准 HTTP、保存密钥或重启。`/ack-effects`、`/bg cancel` 的提示和退出提醒不响应点击。

**选择文本。** 行内对话中照常选择文本，用 `Cmd`/`Ctrl` 点击打开链接。全屏对话和除进度、设置外的全窗口视图中，拖动、双击或三击后松开即复制（OSC 52）。这些视图中 `y` 也复制选区，对话中 `y` 只是输入字母。按住 `Ctrl` 点击打开链接（经 SSH 时改为复制链接）。要使用终端自身的选择功能（`/model` 和 `/resume` 中也是如此），拖动时按住终端的旁路键：通常是 `Shift`，部分 macOS 终端是 `Option`。

## 设置与用量

| 命令 | 作用 |
|---|---|
| `/status` | 当前会话、模型和密钥来源 |
| `/config` | [编辑设置](configuration.md#设置向导与-config) |
| `/usage`、`/cost` | 费用和 token。`Tab`/`←`/`→` 切换标签页，`[` `]` 切换视图，`r` 刷新或更改统计范围 |
| `/theme [NAME]` | 轮换主题，或指定一个 |
| `/retry [on\|off\|status]` | 设置或查看本会话的自动重试 |
| `/help` | 按键与命令 |

## 在 shell 中使用

| 命令 | 作用 |
|---|---|
| `hanu '修复失败的测试'` | 启动 TUI 并发送首条消息 |
| `hanu advisor` | Advisor 角色：读取 `~/.config/hanu/advisor.md`，支持后台任务 |
| `hanu setup` | 选择外观、服务商、密钥和模型 |
| `hanu status` | 预览下次启动的模型、服务商、推理强度和密钥来源，不联网 |
| `hanu probe` | 每种传输方式向网关发一次请求。无密钥时退出码为 `77`，失败为 `1` |
| `hanu model list`、`hanu model show ID` | 查看模型；`--refresh` 向网关查询 |
| `hanu skill list`、`hanu skill show NAME` | 本地 Skills |
| `hanu mcp ls`、`show`、`call` | [MCP 工具](configuration.md#skills-与-mcp) |
| `hanu config show`、`get`、`set` | 查看和修改设置；`set --project` 写入 `.hanu/config.json` |
| `hanu session list` | 本目录的[会话](sessions.md#管理会话) |

放在最前面的 `-C DIR` 视同在 `DIR` 中启动。用 `hanu help COMMAND` 或 `--help` 查看选项。`list` 和 `show` 支持 `-f json` 和 `-c COLUMN`。
