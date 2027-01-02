# 配置

优先级为 **命令行参数 > `HANU_*` 环境变量 > `.hanu/config.json` > 用户配置 > 默认值**。用户配置是 `~/.config/hanu/config.json`（`XDG_CONFIG_HOME` 设为绝对路径时为 `$XDG_CONFIG_HOME/hanu/config.json`）。常用变量包括 `HANU_REASONING_EFFORT`、`HANU_CONTEXT_WINDOW` 和 `HANU_CONTEXT_BUDGET`。`hanu config show` 列出每项的生效值和来源。如果[其他用户可以修改你的用户配置](../design/5.1-config.md)，Hanu 不会启动，并提示修复方法。

`reasoning_effort` 只对设置它时生效的模型有效。写在用户配置中时，对应用户配置的 `model`。如果项目、环境变量或 `--model` 选择了其他模型，Hanu 使用该模型在 `models.json` 中的 `default_effort`；未设置时为 `medium`（Chat Completions 为 `high`）。如果模型列出的强度不含该级别，也没有默认值，必须明确指定，否则 Hanu 报告 `EffortRequired` 并退出。要在单次运行中同时指定两者，请一起传入 `--model` 和 `--effort`。

## 设置向导与 /config

`hanu setup` 依次询问外观、服务商、密钥和模型，然后写入用户文件。没有用户配置和已保存密钥时，首次直接运行 `hanu` 也进入向导；URL 及其密钥已由变量或参数提供时除外。

- **服务商：** OpenAI、Anthropic、DeepSeek、GLM、Kimi，或任意 OpenAI 兼容地址（Responses API）。
- **密钥：** 如果服务商对应的变量已设置（`OPENAI_API_KEY`、`ANTHROPIC_API_KEY`、`DEEPSEEK_API_KEY`、`ZAI_API_KEY`、`MOONSHOT_API_KEY`，兼容地址为 `HANU_API_KEY`），Hanu 直接使用，不另存一份。
- **中国大陆账号：** 使用 Kimi 或 GLM 时，把 URL 改为服务商提供的地址。
- **模型列表：** 获取失败时，修改后再按 `Enter`，或按 `Ctrl+S` 手动输入模型 ID。筛选匹配名称的任意部分。输入的文本不是列表中的 ID 时，也可在第一行将其用作模型 ID。

`/config` 在会话中编辑设置。`[` `]` 切换用户和项目文件，`Enter` 编辑、再按一次暂存，`r` 重置，`Ctrl+S` 查看更改，`Enter` 保存，`Esc` 放弃。`skills_dirs`，以及用户文件中的 `extra_headers` 和 `mcp_servers` 以列表打开：`a` 添加、`e` 编辑、`d` 删除，`[` `]` 调整目录顺序，`Ctrl+G` 返回。请求头的值和 MCP 参数在屏幕上隐藏，但以明文写入 `config.json`。由环境变量提供的项只读。语言、主题和 `notify` 保存后立即生效，`tui` 和 `symbols` 下次启动生效，其余从下次会话起生效。

## 服务商

未经设置向导时，Hanu 用 `HANU_API_KEY` 中的密钥连接 `http://127.0.0.1:8317/v1` 的 Responses API，模型为 `gpt-5.4`。`HANU_BASE_URL` 和 `HANU_MODEL` 可覆盖地址和模型。

要使用第二个服务商，在 `/config` 中选择用户配置并打开**添加服务商**，或手动写入用户 `config.json`：

```json
{
  "base_url": "https://gateway.example/v1",
  "api_key_env": "WORK_KEY",
  "providers": {
    "local": {"base_url": "http://127.0.0.1:8317/v1", "api_key_env": "LOCAL_KEY"}
  },
  "model": "local/gpt-6.3-astra"
}
```

**用 [`/model`](commands.md#切换模型或服务商) 切换。** `local/gpt-6.3-astra` 使用 `local` 服务商；不带已配置前缀的名称使用顶层配置。命名服务商的密钥变量不能与顶层相同，也不能以 `MCP_` 开头；它们忽略 `--api-key-env` 和 `HANU_API_KEY_ENV`。项目配置可以指定模型，但不能换到另一个服务商。用 `hanu status` 和 `hanu probe --model local/gpt-6.3-astra` 检查。细节见[命名服务商](../design/5.1-config.md#命名服务商)。

### 模型目录

模型使用 Responses 以外的 API 时，须写入 `models.json`（用户配置旁或 `.hanu/` 中；已保存的密钥要求用户文件写明同一 API）。设置向导会代写；手动格式如下：

```json
{
  "version": 1,
  "models": {
    "deepseek-v4-pro": {"api": "chat_completions", "profile": "deepseek", "default_effort": "high"},
    "claude-sonnet-5-5": {"api": "messages", "max_tokens": 32000}
  }
}
```

`api` 可取 `responses`、`chat_completions` 或 `messages`。Chat Completions 还要求 `profile` 为 `deepseek`、`glm` 或 `kimi`。Hanu 不按模型名推断这两项。`.hanu/models.json` 可为项目覆盖字段，`price` 除外。使用 `messages` 时，如果回答因长度上限中断，调高 `max_tokens`（默认 16,384）。

Chat 和 Messages 把推理文本以明文存入会话目录，且不支持后台任务。详见[模型目录](../design/5.1-config.md#model-catalog)。

## API 密钥

`hanu status` 显示下次启动的密钥来源：`env NAME`、`saved (…)` 或 `none`。非空的环境变量优先于已保存的密钥。变量名依次取自 `--api-key-env`、`HANU_API_KEY_ENV`、`api_key_env`、`HANU_API_KEY`。

要保存或更换密钥，打开 `/config`，选择用户配置，打开**服务商**（或命名服务商所在行）。核对 `base_url`；在 **API 密钥**一栏按 `[` 或 `]` 选择“保存”或“更换”，按 `↓` 输入，`Enter` 暂存，`Ctrl+S` 查看更改。要在当前会话使用，选择**立即重启**。留空不会删除密钥，删除请选“移除”。

已保存的密钥以**明文**存放在 `~/.config/hanu/credentials`（权限 `0600`），以你身份运行的 Bash 和 MCP 程序都能读取。如果 Hanu 提示组或其他用户可读，请执行：

```sh
chmod 600 "$HOME/.config/hanu/credentials"
```

已保存的密钥绑定 URL 和 API，任一改变后须重新保存。远程网关请使用 HTTPS。Hanu 执行的命令不继承密钥变量。在 `/config` 中切换服务商后，请在 shell 中 `unset` 旧变量，否则从未用过它的会话里，命令可以读到它。

这些命令仍以你的身份运行。在 Linux 上，Hanu 启动时请求内核保护。保护生效期间，你的其他进程须有 `CAP_SYS_PTRACE` 才能读取它的环境和内存，它也不产生核心转储。重新启动时，保护会短暂失效。命令仍可读取：

- 已保存的密钥
- 导出密钥的 shell 启动文件
- 启动 Hanu 的 shell 或脚本的环境
- 在 macOS 上，Hanu 自身的环境

顶层网关上的 Advisor 后台任务可使用单独的密钥：把 `worker_api_key_env`（或 `HANU_WORKER_API_KEY_ENV`）设为对应变量名。Bash 能读到这个密钥，但 Hanu 不把主密钥传给它。

## 外观

**主题。** `auto`（默认）跟随终端背景，设置向导另提供深色和浅色。内置 `main`、`moon`（深色）和 `dawn`、`mist`（浅色）。用 `theme`、`HANU_THEME` 或 `--theme` 指定。自定义色板放在用户配置旁的 `themes/NAME.json`，用 `/theme NAME` 重新加载。

**符号。** 在用户配置中设置 `symbols`，或用 `HANU_SYMBOLS`：

| 值 | 用途 |
|---|---|
| `auto`（默认） | Linux 控制台或非 UTF-8 locale 用 ASCII，其他用 Unicode |
| `unicode` | 标准符号 |
| `nerd` | 图标，需要 [Nerd Font](https://www.nerdfonts.com) |
| `ascii` | ASCII 和控制台框线字符。在 Linux 控制台的 tmux 中请设置它 |

**显示模式。** `tui` 或 `HANU_TUI`：`default`（行内）或 `fullscreen`。见 [`/tui`](commands.md#全屏与鼠标)。

**通知。** 轮次用时达到 10 秒，结束或需要你处理时终端不在焦点上，Hanu 会通知你。在用户配置或 `/config` 中设置 `notify`：

| 值 | 用途 |
|---|---|
| `auto`（默认） | 在 Ghostty、kitty、iTerm2、WezTerm 和 Linux 上的 Sumie 中发送桌面通知，其他终端响铃。在 tmux 中响铃 |
| `bell` | 终端响铃 |
| `off` | 不通知 |

## 语言

`language` 或 `HANU_LANGUAGE`：`en`、`zh-TW` 或 `zh-CN`。未设置时依次读取 `LC_ALL`、`LC_MESSAGES`、`LANG`。Linux 控制台一律为英文，headless 和命令行输出也是英文。

## 限额与价格

`context_window` 设置模型容量，`context_budget` 设置软预算，可填 token 数；配置了 `context_window` 时也可填 `0.5` 这样的比例。未设置 `context_window` 时，Hanu 采用 `hanu model list` 最近缓存的上限。脚本中的轮数、费用和时间上限见 [Headless](headless.md#上限)。

历史超出窗口时，用 `/rewind` 回到较早轮次，或用 `/branch NAME ID` 从那里分支；`/compact` 也需要完整历史。

要显示费用，在用户 `models.json` 的模型条目中添加 `price`，单位为美元/百万 token：

```json
{"price": {"input": 4, "cached_input": 1, "cache_write": 5, "output": 8}}
```

以上单价仅为示例。`input` 和 `output` 必填；`cached_input` 默认等于 `input`。Kimi 和 Messages 还需要 `cache_write`。会报告缓存写入量的 Responses 模型也需要设置它，否则这些响应的费用未知。项目目录中写了 `price` 的模型，费用视为未知。计量行用 `?` 表示费用未知，`~` 表示估算。见[定价](../design/5.1-config.md#pricing)。

Advisor 后台任务：

| 配置项 | 默认值 | 限制对象 |
|---|---|---|
| `background.max_tasks` | `0`（不限） | 同时运行的任务 |
| `background.auto_limit` | `0`（不限） | 你每发一条消息后的自动请求数 |
| `background.archive_max` | `5 GiB` | 单个命令保存的输出 |
| `background.archive_total` | `20 GiB` | 运行中任务保存的输出总量 |

超过大小上限后的输出被丢弃，命令继续运行。见[后台命令](../design/5.1-config.md#background-commands)。

## Skills 与 MCP

**Skills** 是 `<dir>/<name>/SKILL.md` 文件。Hanu 在 `skills_dirs`（默认 `~/.agents/skills` 和 `.hanu/skills`）中查找。用 `hanu skill list` 列出，用 `/skill NAME` 运行。

**MCP** 服务是写在用户配置中的本地 stdio 程序。**即使只是列出工具，也会以你的身份运行它们**，只添加可信的服务。模型通过 Bash 调用。

```sh
hanu config set mcp_servers '{"notes":{"transport":"stdio","command":"/opt/bin/notes","args":["--stdio"],"env":{"TOKEN":"MCP_NOTES_TOKEN"}}}'
hanu mcp ls
hanu mcp show notes echo
hanu mcp call notes echo '{"text":"hello"}'
```

`config set` 替换整个服务映射。`command` 要用绝对路径。`env` 把服务所需变量映射到你以 `MCP_` 开头的变量名，不要填密钥值；启动 Hanu 前先导出。服务只收到 `PATH`、`HOME` 和这些变量。不支持 HTTP 服务。见 [MCP 配置](../design/5.1-config.md#mcp-configuration)。

## 项目文件与信任

Hanu 不经询问就读取启动目录的 `.hanu/config.json`，Bash 以你的身份运行，没有审批提示和沙箱。项目配置不能设置网关、密钥、请求头、服务商、MCP 服务、`store`、`tui`、`symbols` 和 `notify`，但可以改 `skills_dirs`。向陌生项目提供凭据前请先检查。见[信任边界](../design/5.1-config.md#trust-boundary)。

agent 角色下，Hanu 还会把最近的 `AGENTS.md`（最多 32 KiB，向上不超过 Git 工作树根目录）加入提示词。

## 连接问题

- 连接被拒绝：在报错的地址启动网关，或更正 `base_url`。
- DNS 错误：检查主机名。
- TLS 错误：检查 URL 协议和网关证书。
