# 配置

优先级为 **CLI > `HANU_*` 环境变量 > `.hanu/config.json` > 用户配置 > 内建默认值**。用户配置取绝对 `$XDG_CONFIG_HOME/hanu/config.json`，否则取 `$HOME/.config/hanu/config.json`（需要绝对 `HOME`）。用户可在配置文件所在目录添加模型目录文件 `models.json`。模型 ID 相同时，`.hanu/models.json` 可逐字段覆盖用户设置，但不能设置 `price`。

在项目目录中执行 `hanu config show` 可查看各项配置的生效值和来源。例如，`project` 表示该值来自 `.hanu/config.json`，`env` 表示该值来自环境变量。命令输出会隐藏请求头的值。

网关、模型、推理强度、上下文容量和软预算可用 `HANU_BASE_URL`、`HANU_MODEL`、`HANU_REASONING_EFFORT`、`HANU_CONTEXT_WINDOW`、`HANU_CONTEXT_BUDGET` 或 CLI 参数覆盖。

如果网关拒绝连接，请在报错所示的地址启动网关，或更正用户配置里的 `base_url`。DNS 解析失败时，检查主机名。TLS 出错时，检查 URL 的协议和网关证书。

如果历史记录超出模型的上下文窗口，用 `/rewind` 回到较早的轮次，或用 `/branch NAME ID` 从该轮创建分支。`/compact` 也需要完整历史。

信任边界：Hanu 自动读取启动目录的 `.hanu/config.json`，不弹信任提示。项目配置不能设置 `providers`、`base_url`、`store`、`api_key_env`、`extra_headers`、`worker_api_key_env`、`mcp_servers`、`tui`、`symbols` 或 `aa_api_key_env`：读取这些键的命令遇到项目中的非 null 值即报 `InvalidConfig`，不读取该键的命令忽略它。其他受保护的键可有环境变量或命令行参数覆盖；`aa_api_key_env` 和 `worker_api_key_env` 只有环境变量。`Authorization`、`x-api-key` 和 `anthropic-version` 是保留请求头，不区分大小写。项目配置仍可改变 Skills 目录；`bash` 以当前用户权限运行，无命令审批或内置沙箱。提供凭据前请先检查陌生项目的配置。

启动或恢复 agent 会话时，Hanu 从启动目录向上查找最近的 `AGENTS.md`，最多读取 32 KiB 加入模型提示词。在 Git 工作树内时查找到工作树根目录为止；不在 Git 工作树内时只检查启动目录。符号链接仅在解析后的目标严格位于该根目录内时生效。Advisor 不查找该文件。

## 使用两个网关

在用户 `config.json` 中保留原有网关的顶层配置，在 `providers` 中添加第二个网关：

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

导出 `WORK_KEY` 和 `LOCAL_KEY`。命名服务商的密钥变量不能与顶层网关相同，也不能以 `MCP_` 开头。

只有顶层网关使用 `worker_api_key_env`。使用 `local` 时，前台和后台命令都不会收到 worker 密钥。

运行 `hanu status`，确认输出中有 `Provider: local` 和 `Key: env LOCAL_KEY`。再用 `hanu probe --model local/gpt-6.3-astra` 测试 `local`。要使用第一个网关，运行 `hanu --model gpt-6.3-astra`。只有已配置的名称才算前缀。例如，未配置 `vendor` 时，Hanu 会把完整的 `vendor/x` 发给第一个网关。

项目沿用用户选定的网关（默认模型为 `local/x` 时，`y` 表示 `local/y`），不能指定其他已配置的服务商前缀。

在 `models.json` 中使用相同的名称。`local/gpt-6.3-astra` 可沿用 `gpt-6.3-astra` 的 API、推理强度和上下文窗口，但要设置硬性费用上限，必须为它单独填写 `price`。

`/model` 列出两个网关的模型。选用另一个网关的模型时，Hanu 会重启并恢复同一会话。如果服务商在 `models.json` 中没有模型，请直接输入，例如 `/model local/gpt-6.3-astra`。此时 Hanu 使用 Responses API，除非目录中有去掉前缀后的同名模型。要使用其他 API，请在选择器中按 `a` 添加模型。

不想手动编辑文件时，可在 `/config` 中选择用户配置，打开“添加服务商”。填写名称、URL 和密钥变量，再按[下文](#检查网关密钥)的步骤保存。要修改网关，请打开对应的行。修改 URL 后，已保存的密钥仍绑定旧地址。要为新地址保存密钥，请选择“更换”。

## 设置服务商

执行 `hanu setup`，选择外观、服务商、密钥和模型。在密钥界面按 `Enter`，Hanu 会向服务商请求模型列表。如果失败，请按提示的原因修改后再按 `Enter`，或按 `Ctrl+S` 手动输入模型 ID。

如果已设置 `OPENAI_API_KEY` 等变量，Hanu 直接使用，不另存一份。使用中国大陆的 Kimi 或 GLM 账号时，请将 URL 改为服务商提供的地址。如果提示某个变量或参数覆盖了选择，请移除后重新启动。设置向导只修改用户自己的文件，项目仍可选用其他模型。

## 检查网关密钥

执行 `hanu status` 可查看下次启动时使用的密钥来源，不会连接网关。`Key: env NAME` 表示密钥来自变量 `NAME`。指定服务商时，Hanu 检查该服务商的 `api_key_env`。否则，Hanu 按 `--api-key-env`、`HANU_API_KEY_ENV`、用户配置中的 `api_key_env`、默认值 `HANU_API_KEY` 的顺序选定一个变量名。变量值非空但无效时，Hanu 停止启动。

如果变量未设置或值为空，Hanu 会检查 `$HOME/.config/hanu/credentials`。设置 `XDG_CONFIG_HOME` 不会改变这个路径。例如，`Key: saved (GLM)` 表示已保存的 GLM 密钥与所选 API、`profile` 和最终生效的基础 URL（含代理路径）匹配。如果看到 `Key: none`，请检查用户模型目录中的模型设置，以及是否有其他设置覆盖了基础 URL。

Hanu 只解析一次 `$HOME`，因此 `$HOME` 本身或任一上级目录都可以是符号链接。如果 `$HOME` 下的 `.config`、`hanu` 或 `credentials` 是符号链接，Hanu 就拒绝读取或保存密钥。

凭据文件以**明文**保存密钥。以你的身份运行的 Bash 和 MCP 程序都能读取它。该文件必须是你所有的普通文件，硬链接数为 1。如果 Hanu 提示组或其他用户有读权限，请执行：

```sh
chmod 600 "$HOME/.config/hanu/credentials"
```

Hanu 不自动修复凭据文件。环境变量中的有效密钥仍可使用。嵌套的 worker 和 Artificial Analysis 只使用环境变量中的密钥。通过非回环 HTTP 发送密钥前，Hanu 会发出警告。访问远程网关时请使用 HTTPS。Hanu 会隐藏服务商错误消息中的当前密钥和非空的额外请求头值。

要在 `/config` 中保存密钥，请选择用户配置：

1. 打开“服务商”，或打开命名服务商所在的行。对于顶层网关，用 `[` 和 `]` 选择服务商，用 `↑` 和 `↓` 切换字段。检查 `base_url` 和 `api_key_env`。换用其他地址时，可清除额外请求头。
2. 在“API 密钥”一栏选择“保存”或“更换”。按 `↓`，输入或粘贴密钥。留空不会删除密钥。要删除记录，请选择“移除”。选择“使用环境变量”时，变量必须有值。清空变量后，Hanu 仍会查找匹配的已保存密钥。
3. 按 `Enter` 暂存。如果更换了服务商，请选择模型，或按 `a` 添加模型。用逗号分隔支持的推理强度，例如 `low,high`。用 `[` 和 `]` 选择默认强度。按 `e` 可编辑所选模型的单价，单位为美元／百万个 token。按 `Ctrl+G` 返回配置列表。
4. 按 `Ctrl+S`，核对地址、请求头名称和密钥来源，再按 `Enter`。非回环 HTTP 需要再次确认。保存后选择“稍后”可保留当前连接。选择“立即重启”会重新加载配置并恢复同一会话。

也可以用鼠标选择字段和选项。粘贴密钥前，先点击密钥输入框。选择“保存”不会立即写入密钥。点击底部的 `Ctrl+S` 提示核对更改，再按提示点击 `Enter`。双击一行不会允许使用 HTTP、保存密钥或重启 Hanu。

切换服务商时，`api_key_env` 会重置为 `HANU_API_KEY`。请在 shell 中用 `unset` 取消设置旧变量。新会话中的命令可以读取它，恢复的会话如果从未用它作为密钥变量，命令也可以读取它。

更改 `api_key_env` 后仍可恢复会话。恢复会话或执行 `--fork` 时，命令不会继承当前或本会话已记录的密钥变量。Hanu 只记录变量名，不记录密钥。[其他环境变化](sessions.md)也不妨碍恢复会话。

## 限制 Advisor 后台任务数

在目标项目目录中执行 `hanu config set background.max_tasks 3`，再用 `hanu config get background.max_tasks` 确认生效值。项目配置可覆盖用户配置。启动交互式 Advisor 并使用 Responses 后，已有三个任务占用槽时，第四次注册会返回 `background.max_tasks=3 reached`，不会排队。`/bg ls` 显示占用数和运行数。

| 配置项 | 默认值 | 用途 |
|---|---|---|
| `background.max_tasks` | `0` | 限制同时占用的槽数。`0` 不另设上限，正整数最大为 65,536。 |
| `background.auto_limit` | `0` | 限制每个人类轮次的自动请求数（含工具跟进）。`0` 不设上限。 |
| `background.archive_max` | `5 GiB` | 每个前台或后台 Bash 命令的归档上限。 |
| `background.archive_total` | `20 GiB` | 所有未结算任务的归档总预算，不含历史归档。 |

归档大小可写成正整数字节数，也可写成带 `KiB`、`MiB` 或 `GiB` 的正整数字符串。总预算可低于单个任务的上限。

达到任一上限后，Hanu 保留已写入的内容，命令继续运行。后续输出只计字节数，不再写入，即使后来有了余量也不恢复写入。`/bg ls` 显示已保存和已读取的字节数。下一次模型请求和最终结果会注明触发的上限（`archive_max` 或 `archive_total`）及截断位置（字节偏移量）。历史归档仍占用磁盘空间。

Hanu 启动时尝试将文件描述符软上限提高到硬上限，后台启动时预留 64 个描述符。`fd_headroom` 表示余量不足或未知。若 Bash 启动失败，任务结果会列出错误名，例如 `spawn_failed: SystemResources`。其他任务继续运行。

启动结果、完成通知和请求摘要都报告运行中的任务数和 `memory: X GiB available of Y GiB`。Linux 读取 `MemAvailable` 和 `MemTotal`。若 cgroup v2 设有上限，Y 为 `memory.max`，X 取 `MemAvailable` 和 `max(0, memory.max − memory.current)` 中的较小值。macOS 用 `host_statistics64` 读取空闲、不活跃和可清除的页数，三者之和乘以页大小为 X，`hw.memsize` 为 Y。缺失的值显示为 `unknown`。模型自行判断是否继续，宿主不因内存余量拒绝任务或发出警告。

Linux 后台 Bash 在运行命令前尝试将 `oom_score_adj` 设为当前值与 500 中较大者。所有后代进程（包括守护进程）都会继承此值。读写失败不影响启动。进程若收到 `SIGKILL`，结果记录信号 9，不推断原因。

## 使用本地 MCP 服务

**即使是 `ls` 也会以当前用户身份运行本地程序。** 只配置可信的服务。模型通过唯一的工具 Bash 执行这些命令；Bash 能读取 MCP 凭据，服务输出可能进入会话归档。MCP 命令本身不需要模型 API 密钥。

例如 `/opt/bin/notes` 是提供 `echo` 工具的 stdio 服务。需要令牌时，在启动 Hanu 前导出 `MCP_NOTES_TOKEN`。`config set` 会替换整个服务映射。不需要令牌时可省略 `env`。

```sh
hanu config set mcp_servers '{"notes":{"transport":"stdio","command":"/opt/bin/notes","args":["--stdio"],"env":{"TOKEN":"MCP_NOTES_TOKEN"}}}'
hanu mcp ls
hanu mcp show notes echo
hanu mcp call notes echo '{"text":"hello"}'
hanu mcp call notes echo '{"text":"hello"}' -f json -c tool -c content
```

请使用可执行文件的绝对路径。Hanu 在 `/` 中原样传入参数，只传递 `PATH`、`HOME` 和显式绑定的变量。每个目标变量都映射到以 `MCP_` 开头的变量名，不要填写密钥值。`config get mcp_servers` 只显示服务名与传输方式。绑定的变量缺失或为空时，对应服务不可用。每次调用通过 stdio 实时联系服务，无缓存，不支持 HTTP。

`call` 在管道中也默认输出文本。用 `-f json` 获取带类型的内容，用 `-c` 选择字段。工具名为 `-echo` 时，运行 `hanu mcp show notes -- -echo`。部分服务不可用或工具报错时仍输出结果，退出码为 `1`。若回复丢失，请先确认操作是否生效，再决定是否重试。

## 模型目录：DeepSeek、GLM 和 Kimi

在 `models.json` 中指定 `api` 和 `profile`。Hanu 不会根据模型 ID 或网关的 `/models` 列表推断这两个字段。若省略 `api` 或设为 `"unknown"`，Hanu 会警告并使用 Responses。Chat Completions 要求 `profile` 为 `deepseek`、`glm` 或 `kimi`，其他 API 不接受 `profile`。模型目录无效时，Hanu 在标准错误中指出文件和原因，出错字段来自用户和项目两个目录时列出两个文件。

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

每次运行只使用一个可信的基础 URL。请将对应的 Bearer 令牌放入 `HANU_API_KEY` 或 `--api-key-env` 指定的环境变量中。`profile` 不决定请求发往哪里：请通过用户配置的 `base_url`、`HANU_BASE_URL` 或 `--base-url` 指定地址。Hanu 保留代理路径，只追加一次 `/chat/completions`。

```sh
hanu model list --offline -c id -c api -c profile
hanu probe --model deepseek-flash --base-url https://api.deepseek.com --api-key-env DEEPSEEK_API_KEY
hanu probe --model glm-5.4 --base-url https://api.z.ai/api/paas/v4 --api-key-env GLM_API_KEY
hanu probe --model kimi-k3 --base-url https://api.moonshot.ai/v1 --api-key-env MOONSHOT_API_KEY
```

使用 Chat 时，`transport` 设为 `"auto"` 或 `"sse"` 都使用 SSE。设为 `"ws"` 或启用 `store: true` 会报 `InvalidConfig`。DeepSeek 和 GLM 显式启用思考模式。Kimi 始终启用思考，Hanu 不发送 `thinking`，每次请求的输出上限为 16,384 个 token。探测结果中的 `writes` 表示缓存写入量。用 `--effort low|high|max` 指定推理强度，默认为 `high`。用 `hanu model show ID` 查看 `profile` 及其来源。

**Chat 的推理文本以明文保存在会话的 `blobs/` 目录中。** 切换 API、端点或模型时，Hanu 会略去其他来源的私有推理。笔记和编辑过的行即使没有推理文本也能重放。Chat 不支持 Advisor 后台任务，`/bg` 会被拒绝：TUI 说明原因，无界面运行报告 `TaskUnavailable`。所选历史中若有后台结果，请使用 Responses 恢复会话，或回退到这些结果之前。

## 通过 Anthropic Messages 使用 Claude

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

如果响应因 `max_tokens` 停止，请在 `models.json` 中调高该模型的 `max_tokens`。Hanu 默认请求 16,384 个输出 token。设置值不能超过模型的同步输出上限。

## 价格和用量

在 `models.json` 的模型条目中添加 `price`。以下单价仅供演示，单位为美元/百万 token，请按实际账单填写。单价须为非负十进制数，不能用科学计数法，小数部分最多九位（不计末尾的零）。只能在用户目录中设置 `price`。如果项目条目含有 `price`，Hanu 会警告一次，并将该模型的单价视为未知，即使用户已设置单价。用 `hanu model show ID` 或 `hanu model list -c id -c price` 核对生效的单价。

```json
{"price": {"input": 4, "cached_input": 1, "cache_write": 5, "output": 8}}
```

输入量包含缓存读取量和写入量，`cached` 只计读取量。省略 `cached_input` 时，读取按 `input` 计费。按上例，10 个输入 token 中有 3 个读自缓存、2 个写入缓存，另有 7 个输出 token，费用为 `5×4 + 3×1 + 2×5 + 7×8 = 89` 微美元。每次请求尝试只对总和四舍五入一次。

计量行和 `/context` 用 `?` 表示费用未知，用 `$0` 表示已知费用为零。若供应商未报告读取量，Hanu 按读取量为零估算，费用带 `~` 前缀。

如果 Kimi 的响应中缺少 `prompt_tokens_details.cache_write_tokens`，Hanu 按写入量为零计费。Moonshot 只对收取缓存写入费用的模型报告写入量；若实际有写入而响应漏报，显示的费用会偏低。设置费用硬上限时，启动前仍须配置 `price.cache_write`。

在对话中，`/status` 显示当前会话和密钥来源，`/config` 列出各项配置的来源，`/usage` 和 `/cost` 打开用量页。按 `Tab` 或 `→` 依次切换状态、配置、用量和统计，按 `Shift+Tab` 或 `←` 反向切换。按 `↑`/`↓` 滚动，按 `Esc` 关闭。

在配置页按 `[` 或 `]` 选择用户或项目配置文件。按 `Enter` 编辑，再按 `Enter` 暂存。要重置某项配置，在列表中按 `r`。按 `Ctrl+S` 查看更改，按 `Enter` 保存。`Esc` 放弃未保存的更改。环境变量提供的配置项只读。语言和主题在保存后立即生效。`tui` 和 `symbols` 在下次启动时生效。要立即切换显示模式，请使用 [`/tui`](commands.md)。其他更改从下次会话起生效。

用户和项目配置都可编辑 `skills_dirs`。`extra_headers` 和 `mcp_servers` 只能在用户配置中编辑。按 `a` 添加、`e` 编辑、`d` 删除。在目录列表中按 `[` 或 `]` 调整查找顺序。在表单中按 `↑` 和 `↓` 切换字段，按 `Enter` 暂存条目，按 `Ctrl+G` 返回主列表。请求头的值和字面量参数在屏幕上隐藏，以明文存入文件。切换标签页或挂起时，Hanu 会清除隐藏字段中未保存的输入。

在用量页按 `[` 或 `]` 切换会话和子智能体视图。Session 视图显示计量行记录的本会话费用、缓存命中率和 token 用量。Agents 视图读取与 `hanu usage --agents` 相同的用量文件，列出本会话的 worker 及合计；`r` 重新读取。Stats 页汇总本机全部会话：52 周活动热力图，以及会话数、活跃天数和按模型的 token、费用与占比；`r` 在全部时间、7 天和 30 天之间切换。没有单价的模型显示 `—`，并提示配置单价。

## 主题

默认值 `"theme": "auto"` 跟随终端背景：深色背景用 `main`，浅色背景用 `dawn`。终端不报告背景色时使用 `main`，Linux 控制台使用 16 色调色板。内置主题有深色的 `main` 和 `moon`，以及浅色的 `dawn`（以上均为 Rosé Pine）和 `mist`。可用 `hanu --theme dawn`、`HANU_THEME` 或 `"theme": "dawn"` 选择，自定义 JSON 色板放在 `~/.config/hanu/themes/<name>.json`，用 `/theme <name>` 热重载。`auto` 是保留名称。

## 符号

用户配置文件中的 `"symbols"` 或环境变量 `HANU_SYMBOLS` 选择 Hanu 使用的符号。更改在下次启动时生效。

| 值 | 符号 |
|---|---|
| `auto`（默认） | 在 Linux 控制台（`TERM=linux`）上或 locale 不是 UTF-8 时使用 `ascii`，其他情况使用 `unicode` |
| `unicode` | 标准符号 |
| `nerd` | 用图标表示工作指示器、碗、对勾和提示符。终端须使用 [Nerd Font](https://www.nerdfonts.com) |
| `ascii` | ASCII，以及控制台默认字体中的框线、方块和箭头 |

在 Linux 控制台上使用 tmux 时，`TERM` 不再是 `linux`，请设置 `HANU_SYMBOLS=ascii`。在 Hanu 中复制得到原文。用终端自身的鼠标选择功能复制时，得到的是屏幕上的符号。

## 语言

TUI 的 `/` 弹窗、`/help` 和设置面板提供英文、繁体中文（台湾）和简体中文。用 `"language": "zh-CN"`（`en`、`zh-TW` 或 `zh-CN`）或 `HANU_LANGUAGE` 选择。未设置时跟随 locale，依次读取 `LC_ALL`、`LC_MESSAGES`、`LANG`：`zh_TW`、`zh_HK` 和 `zh_Hant` 选择繁体中文，其他 `zh` 选择简体中文，其余为英文。在 Linux 控制台（`TERM=linux`）上一律为英文。此时 `hanu config show` 将来源显示为 `locale`。命令、按键和 headless 输出保持英文。
