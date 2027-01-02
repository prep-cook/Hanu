<a id="2-domain-model-hanu_model"></a>
# 2. 领域模型（`hanu_model`）

<a id="21-immutable-event-tree"></a>
## 2.1 不可变事件树

`src/model/types.zig` 定义 `EventNode { id, parent_id, kind, ts_ms }`。除无父节点的根之外，每个节点只有一个父节点。持久分支指向已提交边界，不复制历史。重连、重试等待和重绘从不创建节点。

| `NodeKind` | 持久化内容 |
|---|---|
| `session_init` | 初始 `ShellSnapshot`、启动环境中稳定变量的指纹、排除的密钥变量名（仅新会话）、模型名和系统提示词哈希 |
| `user_message` | 文本及来源 `prompt` 或 `steer`；有图片时另存 `images`，记录每张图片的 SHA-256、类型（`png` 或 `jpeg`）和字节数。[用户执行的命令](4-runtime.md#user-commands)没有文本，结果保存在 `shell` 中 |
| `model_turn` | `model`（用于计费的模型全名）、`provider`（指定服务商时）、`effort`、助手文本、公开推理摘要、工具调用、提供方私有重放 blob 的哈希、usage、`completed` / `incomplete` / `interrupted`，以及可选来源元数据（`route_key`、`effective_prompt_hash`、`run_purpose`、`served_model`、`system_fingerprint`、`profile_hash`；为 `null` 时省略） |
| `bash_handover` | 不进入投影的闭合回执：调用 ID、任务 ID（含 epoch 和调用序号）、槽号、分支、命令哈希、超时、字节数、交接时的输出和 `handed_to_background` |
| `tool_exec` | `call_id`、命令、可选 `description`、有效 cwd、退出、超时或取消状态，转入后台时改记 `task_id`、头尾文本、字节数、归档路径/完整性、归档不完整时的 `saved_bytes`、耗时、可选下一份 shell 快照 |
| `context_edit` | `prev_hash` 与新基线 `snapshot_blob`（也是编辑后的哈希） |
| `background_result` | 宿主 ID、来源 head、分支 SHA-256、终态/退出码、耗时、观察/保存字节、可选的归档相对路径、`log_incomplete`、触发的上限（`cut`）、首个丢弃字节的位置（`cut_offset`，从 0 起算）和独立的 I/O 错误（`archive_error`）；不含命令、输出或 shell 状态 |

`ShellSnapshot` 保存 `cwd` 和自启动以来导出变量的变化（设置或取消设置）。`ProgramStatus` 恰好有五种状态：`.idle`、`.working`、`.done`、`.blocked` 和 `.@"error"`。

<a id="22-closed-history"></a>
## 2.2 闭合历史

推进会话、编辑、回退、恢复和重放均使用 L0 的纯投影函数 `project`。`materialize` 接收分配器、树、head，以及所有相关编辑已解析的 blob。`materializeJournal` 只需要最新的基线 blob，因为摄取时会按父投影校验每次编辑。

`begin` 对已提交的 `head` 投影一次。基线不包含当前批次。执行期间，`working/context.jsonl` 指向本代草稿。Bash 通过 `$HANU_CONTEXT_FILE` 编辑该草稿；草稿从不提供基线。

每行包含一个 JSON 对象：

- 使用 `kind`，不使用 `role` 或 `type`。`user` 和 `note` 都必须有 `text`。`note` 可以闭合一个未闭合的 `user`。拒绝文件末尾的 `user`。
- `assistant.tool_calls` 后必须立即按顺序为每个调用放置一行 `tool_output`，ID 必须匹配。note 不能替代或分隔这些输出。
- Responses、Chat 和 Messages 将 `note` 重放为带 `[context note]` 前缀的助手消息，从不作为用户输入。Chat 仅在可用时发送 `reasoning_content`。缺少推理内容不会阻止 note 或编辑后的行。
- 在闭合边界，可以出现只读引用，例如 `{"kind":"background_result","id":"bg-41-2-1"}`。编辑只能保留紧前投影中有序的子序列。不得新增或重复引用、跨分支借用、添加字段、向未闭合轮次中插入或恢复已删除的引用。删除行不会删除事件和归档。
- `user` 行可以带有 `images`，描述符与对应消息相同。编辑可以保留、删除描述符，或将其移到另一条 `user` 行，每个描述符的出现次数不得超过紧前投影。其他描述符一律以 `UnauthorizedImage` 拒绝。
- 恢复时每个编辑按父投影验证，不用未来节点授权过去。接受编辑或注册前，在 `8 MiB` 的闭合投影中为每个待结算 ID 预留 `82 B`，65,536 个 ID 共占 `5.125 MiB`。规范编码的结果行最长 69 字节，另有至多两个换行符。

<a id="from-preview-to-commit"></a>
投影时，`incomplete` 响应及本批待提交的用户消息都不进入模型上下文。`interrupted` 响应保留这些消息，用中断前收到的回答闭合本批消息，没有回答文本时用 `(no answer yet)`。仅在投影中给回答追加 `\n\n[The user interrupted this response here.]`。更新用户消息数和文件大小，保留上次测量值、过期标记和累计用量。

### 从预览到提交

1. 已封口的调用仍是预览，直到 Responses 校验 `response.completed`，或 Chat 收到有效的 `tool_calls` 结束事件并随后收到 `[DONE]`。Messages 要求 `tool_use` 之后收到 `message_stop`。忽略 Bash schema 未定义的参数名。调用的 ID 可用，但工具名不是 `bash` 或参数不可用时，不执行任何命令，直接记为失败结果。结果以 `InvalidToolCall` 开头，写明错误，并引用最多 200 字节的参数，本轮继续。日志将其命令记为空字符串。按顺序运行 Bash 调用。每次启动前持久化其 intent。
2. 原子替换草稿。所有结果返回后，L0 校验行类型、闭合轮次、有序输出和唯一调用 ID。任何 ID 都不得与本批冲突。助手行可以使用 `opaque_ref`（单个）或 `opaque_refs`（多个），不能同时使用。每个引用都必须是经祖先节点授权的私有重放 blob 的完整 SHA-256 哈希（64 个十六进制字符）。
3. 在修改内存节点或向日志追加之前，检查包含当前消息、模型轮次和工具结果的最终投影。将有效的 `context_edit` 放在同一批的首位。
4. 若草稿未通过校验，或追加超出[投影上限](6-invariants.md#61-resource-limits)，尝试按已读内容将草稿保存到 `working/context.jsonl.rejected`。恢复原基线并基于它提交本轮。若放得下，将拒绝诊断附加到最后一条工具结果。
5. 若连原基线也放不下本批，保留旧 head。仅结算逐项验证过的已返回结果。崩溃后未解决的 intent 保持 `EffectsUnknown`。

<a id="private-replay-data"></a>
### 私有重放数据

编辑快照、图片和提供方的 `opaque_blobs` 共用内容寻址存储 `blobs/<sha256>`。新的私有 blob 包含 API、规范化端点和请求模型的指纹。

- Responses 存储密文。Chat 的推理内容和 Messages 的思考文本都**以明文存入磁盘**。Chat 保留原始参数字符串（无效调用除外），并区分 `null` 与空内容。恢复这些字段前，它检查 profile、投影文本和调用，以及前一条助手消息的哈希。
- Kimi 重放整条助手消息，包括没有调用时的 `null` 内容。其他 Chat profile 在内容缺失时发送 `""`，除非该消息包含工具调用。
- 全量重放发送每一行，但省略来自其他 API、端点或模型的私有推理内容。切回后，下一次全量重放恢复原生产者的推理内容。思考内容之前发送的任何内容改变后，Messages 也省略该思考内容（[§3.2](3-dataplanes.md#32-provider-transport-hanu_provider)）。未绑定的旧 blob 只发给 Responses。WS 续传跳过之前的 blob。
- 在选定历史中，引用格式错误，或 blob 缺失、损坏时，会在任何请求、重试或提交之前于本地停止重放：`PrivateHistoryMismatch: restore original settings, rewind before private history or start fresh`。
- 读取日志时，如果 `steer` 消息带有图片，或图片超过[大小上限](6-invariants.md#61-resource-limits)，则以 `InvalidBatch` 拒绝。
- 选定历史中的图片缺失、损坏，或大小、类型与描述符不符时，同样在本地停止重放，报告 `ImageUnavailable`。绝不静默省略图片。

<a id="draft-diagnostics"></a>
### 草稿诊断

解析前从 1 开始计行。末尾的 LF 不增加行。报告错误码和位置，绝不报告原始内容或 ID：`UnclosedCalls at line 10; assistant@9 expects tool_output #1` 或 `OpenTurn at EOF after 1; open user@1`。

只有可恢复的读取或链接错误带有 `(read)`：`FileNotFound`、`NotRegular`、`NotLink`、`InvalidDraftLink`、`FileChanged`。其他系统 I/O 错误直接向上传播。过大的草稿报告 `ContextTooLarge (draft)`，追加溢出报告 `ContextTooLarge`。

批末 `[context edit rejected: …]` 使用同步诊断格式。若只有该注解导致溢出，则根据原始输出重新封口结果并去掉该注解。仍向用户报告原因。

<a id="23-prompt-and-meter"></a>
## 2.3 提示词与计量

运行时在创建会话、恢复会话或空闲时实际切换模型时，用 `model/prompt.zig` 构建头部快照。请求复用 `r.prompt`。如果启动环境有变化，在下一条用户消息前插入宿主提示，不改动头。发布消息时，在节点和投影行中记录 `environment_notice:true`，并清除待发送标记。重试、工具调用后的请求和再次恢复会话时，提示的位置不变。Responses 使用开发者消息，Chat 使用系统消息，Messages 使用带 `Host:` 前缀的独立文本块。头顺序为：`start_dir`、`os`、`shell`、指令、Skills 索引。`start_dir` 是根 `session_init.initial_shell.cwd`，不是当前目录。`--resume` 保留该根和原始 `prompt_hash`。版本或 Skills 变化可能改变头。头稳定不能保证命中上游缓存。

`/model` 和 `/effort` 都不改写 `session_init` 或投影。会话内只有模型 ID 改变时才会替换 `r.prompt`。其余输入固定时，调整推理强度只能改变 `reasoning.effort`（Responses WS 和 SSE）、`reasoning_effort`（Chat）或 `output_config.effort`（Messages）的字符串值。请求体的其他字节必须完全一致。

Agent 和 Advisor 只暴露 `bash(command, timeout_s?, cwd?, description?)`。两者的提示词都在 `bash` 指令之后始终附上一句 `If you need Hanu subcommands (MCP tools, skills, models, sessions, config, or feedback), run hanu --help in Bash.` 服务列表不改变前缀，也不改变工具 schema。

无界面运行且无人值守时，Hanu 在会话的缓存前缀中为 Responses、Chat 和 Messages 添加同一行：`This run is unattended: no one will reply until it ends. Do the task now; do not stop to ask for approval.` 单用 `-p` 时，Hanu 不读取标准输入。使用 `--json-events` 时，如果标准输入是终端、`/dev/null` 或普通文件，Hanu 也会添加这一行。TUI 和通过管道或套接字接收 JSON 输入的会话可以实时接收回复，因此省略这一行。

模型可能给出计划、请求批准后就结束运行。此时调用方收到退出码 `0`，但模型没有做任何改动。项目负责人于 2026-12-20 决定，Hanu 只告知模型运行结束前无人回复，不检测审批请求，不阻止运行结束，也不改变退出码。

在 agent 启动或恢复时，从 `start_dir` 向上搜索，直到最近的包含 `.git` 文件或目录的目录；不在任何 Git 工作树内时，只检查 `start_dir`。将找到的第一个真实路径严格位于该根目录内的普通文件 `AGENTS.md`（允许根内符号链接，忽略逃逸到根外的符号链接）追加到指令中、Skills 索引之前。超过 32 KiB 的文件按 UTF-8 边界截断并标记截断。查找或读取错误、空文件和无效 UTF-8 不添加段落。添加段落会改变恢复时的前缀。Advisor 跳过此查找。

`model/prompt.zig` 暴露 `base_prompt_version`（`1`）和 `Options.overlay_rules`。当已绑定的规则或临时选项 [`--prompt-overlay FILE`](5.1-config.md#command-contracts) 提供非空规则时，`prompt.build` 紧接在角色/Advisor 说明之后、`AGENTS.md`（`opts.project`）与 Skills 索引之前，按数组顺序插入 `\nAdditional instructions:\n` 与逐条 `- <rule.text>\n`。当 `overlay_rules` 为空（没有生效的规则配置或 `rules: []`）时，`prompt.build` 完全跳过该区块，使 Agent 和 Advisor 的组装结果与基线逐字节一致。`src/model/prompt_overlay.zig` 严格校验第 1 版覆盖文件 schema（拒绝 `core_mode` 等未知键、重复键、重复规则 ID 及不兼容的 `base_prompt_version` 或 `role`），并将 `profile_hash` 计算为紧凑 JSON `[version, base_prompt_version, role, [[id, text], ...]]` 的小写 64 位十六进制 SHA-256，排除 `evidence_refs`、文件路径、时间戳和提案 ID。手动模式下，运行时在发送前将 `profile_hash` 与 `effective_prompt_hash` 一并冻结并写入已发布的完整、未完成及中断 `ModelTurn` 记录，恢复会话时不修改 `session_init.prompt_hash`。

第 4 阶段区分三种标识：`profile_hash` 标识不可变的规则内容，`effective_prompt_hash` 覆盖实际组装的指令，`rev` 记录每个 `(route_key, scope, role)` 的激活顺序。新修订可以复用旧内容。空规则配置有自己的标识，但生成的字节与基线相同。`model_profile.diffOverlays` 比较 ID、正文及相对顺序，不比较证据。

`BlobHash.validHex` 只接受恰好 64 个小写十六进制字符。`model_profile.validHash` 与反馈存储的项目键、路由键校验共用此检查。基线绑定没有 `profile_hash`，与空规则配置不同。

`MemorySnapshot` 保存带作用域的假设、支持证据与反例；`ObservationsSnapshot` 保存可重建的计数与覆盖范围。两者都不参与提示词构建或路由决策。只有显式绑定才能选用已存规则；[关闭 RSI](5.1-config.md#model-memory-and-prompt-profiles) 后忽略所有绑定，不再为新轮次记录来源元数据。

当[后台任务](5.1-config.md#background-commands)可用时，Advisor 在 Bash 中声明 `hanu task watch --timeout-s N -- 'ONE SHELL COMMAND'`、`hanu task ls [--cursor N]` 和 `hanu task cancel ID` 作为暂存命令。后台通知、归档和工具输出从不授予用户授权。每次请求都报告 `running: N`。用 `hanu task ls` 查看省略的通知。

交互式运行还有一行说明，告诉模型：用户可以执行 `! command`，输出随下一条消息到达，命令没有终端。无界面模式的提示词字节不变。

交互式运行会注入 `$HANU_TODO_FILE`（`working/todo.md`）及其提示词说明，无界面模式则省略。Bash 每行写入一项：`- [x]` 已完成，`- [>]` 当前，或 `- [ ]` 待办。每次 Bash 调用结算后，宿主在视图锁外最多读取 64 KiB，并保留最多 200 项。它忽略格式错误的行，并在内存中为状态变化记录时间戳。项数不变时，每项沿用同一位置旧项的时间戳，所以改写过措辞的项仍保留计时；项数变化时，每项沿用文本相同的旧项的时间戳。导航对账（`/clear`、`/rewind`、`/branch`）在同谱系与跨谱系路径上都会移除 `working/todo.md` 并清空 TUI 计划。计划从不进入模型上下文。

<a id="tool-receipts"></a>
### 工具回执

每条新工具结果以一行 `[meter ...]` 结尾。计量行、底栏和 `/context` 渲染同一个 `L0.Budget`。`MeterSnapshot` 提供累计总量。

- `last_in` 显示本轮实测输入 token（含缓存读取和写入）占模型[容量](5.1-config.md#context-capacity-and-budget)（已配置或来自缓存）的比例。`last_cached` 只统计读取。`0*` 表示记录为零（提供方可能不报告命中），`?` 表示未知。接受编辑后，将陈旧输入替换为 `(pre-edit)`，将陈旧缓存计数替换为 `?`。无界面文本使用相同定义。底栏省略缓存明细。JSON 保留原始数字或 `null`。已完成的轮次若没有可用的用量，则没有实测值，各 `last_*` 均为未知。日志用 `cost_estimated:true` 和值为 null 的费用标记这种轮次，因此已记录的零含义不变。
- 启用时，`last_in` 后紧跟 `soft=461000(130%)`。按整数截断计算 `last_in * 100 / soft_budget`，不封顶、不扣缓存、不用累计量。陈旧或未实测的轮次显示 `soft=461000(?)`。`/context` 和无界面 `[budget]` 显示 `soft 461000 (130%)`，括号中代入 `pre-edit (stale)` 或 `?`。禁用的预算从文本中消失。`--json-events` 始终在 `budget.soft_budget` 中报告最终 token 数（禁用时为 `0`）。
- 使用当前配置，恢复或换头时不沿用历史设置。只有新回执记录当前预算。旧回执作为数据原样重放，不改 `MeterSnapshot` 或日志中的 `usage`。提示词只在静态说明中解释软预算。达到预算从不触发压缩、裁剪或阻止请求。
- `total` 汇总谱系的 `in/cached/out`。若任一响应费用未知，累计 `cost` 为 `?`；已知为零时为 `$0`。缺少读取计数意味着读取为零，并带 `~` 估算前缀。
- `turn` 统计已完成的模型轮次。`elapsed` 测量从运行开始到模型完成的时间，即使一批中有多次调用也只计一次。每个 `result` 为 `cancelled`、`timeout`、`exit:<code>`、`no_exit_code` 或 `handed_to_background`。运行上限见[§4](4-runtime.md#run-accounting)。
- `file` 显示加入本批之前的基线字节数占上限的比例。已接受的编辑使用新基线。回退时按旧基线重新封口原始输出。发布后用户看到完整投影大小。

交接时保留头尾输出，另起一行写 `moved to background by the user, task ID X`，把 X 换成完整任务 ID。没有输出时，以此行开头。照常附上 meter。这次调用不计入失败，回执不含退出码、最终归档路径或 shell 快照。

从批前 `ShellSnapshot` 开始，按顺序应用有效的 `next_shell` 快照。只有最后一条回执包含 `cwd`，且仅当默认目录改变或宿主接受编辑时。绝不报告调用局部的覆盖目录。路径编码为单行 JSON 字符串，无法表示时用 `cwd=?`。用 `pwd -P` 检查。没有工具的批次没有回执。

<a id="local-stats"></a>
### 本机用量统计

Stats 统计本机所有分支上已发布且已完成的 `model_turn`，包括回退前的响应。即使多个分叉会话保留了同一条响应，也只计一次。按日志中的 `model` 分组，模型 ID 为空时单列为未知模型，不用启动时的模型名补全。

- 每条响应计一次请求。token 总量为输入量与输出量之和。输入量已包含缓存读写量，命中量只计读取。日志目前不记录写入量。只有统计范围内至少一条响应记录了写入量，才显示这一项，明确记录为零也算。只要有一条响应缺少写入量，对应行和合计的写入量就记为未知。
- 按 `floor(ts_ms / 86400000)` 计算响应所在的 UTC 日期，不看文件时间。全部历史涵盖所有日期。近 7 天和近 30 天分别包括今天和此前 6 个或 29 个完整的 UTC 日期。按项目键和会话 ID 区分会话，同一会话在统计范围内只计一次。
- 当天只要有响应就算活跃，即使 token 数为零。最长连续活跃天数取连续活跃日期的最大长度。当前连续活跃天数从今天往前数；今天没有响应时，从昨天往前数。两天都不活跃则为零。
- 会话时长为统计范围内首条与末条响应的时间差，包含空闲时间。只有一条响应时，时长为零。时长相同，按字节序先选项目键最小的，再选会话 ID 最小的。最活跃日取所有模型合计 token 数最多的一天，并列时取最早的日期。范围内没有响应时，两项连续活跃天数均为零，不选最长会话和最活跃日。

<a id="episodes-outcomefrictioncost-and-derived-signals"></a>
### 任务片段、结果/摩擦/成本分离与派生信号

`src/model/episode.zig`（经 `hanu_model.episode` 重导出，仅导入 `std`、`types.zig` 和 `user_feedback.zig`）定义只读分析使用的可重建任务视图和纯规约函数，不新增 `EventTree` 节点。

- **片段标识与边界。** `Episode` 用 `EpisodeId { project_key, session_id, start_node, end_node, cutoff? }` 定位一条任务路径，其中 `cutoff { head, ts_ms? }` 仅在 `.open` 片段中非空。`Boundary` 区分 `recorded`（已校验的 `turn_end` 注解）、`inferred`（在下一条独立提示前截断）和 `open`（在分支末端或观测截断点截断）。`EpisodeOrigin` 区分 `human`、`auto` 和 `unknown`。`EpisodePurpose` 将旧日志缺失的 `ModelTurn.run_purpose` 映射为 `unknown`，片段内混用用途时按保守优先级 `eval > rsi > normal > unknown` 归并并标记 `mixed_run_purpose`。当同一片段的响应跨越不同模型/路由或推理强度时，`summarizeResponses` 标记 `mixed_models` 或 `mixed_efforts`，并将片段级的 `route_key`/`model` 或 `effort` 置为 `null`，绝不归功于最后一条响应。
- **结果与摩擦、评分严格分离。** `EpisodeOutcome` 的 `verification`（`pass | fail | unknown`）默认为 `unknown`；第 2 阶段绝不从退出码 `0`、完成状态、低摩擦或点赞推断 `pass` 或 `fail`。`foldAcceptance` 仅从已绑定且目标为 `episode`、携带显式 `acceptance` 的反馈记录中折叠 `acceptance`（`accepted | rejected | unknown | mixed`），在 `acceptance_evidence` 中保留全部来源，并在 `accepted` 与 `rejected` 冲突时记为 `mixed`。普通 `ratings`（任务级 `up/down/note` 与子级 `model_turn`/`tool_call` 反馈 `child_up/child_down/child_note`）与结果严格分离。`OutcomeSummary`（`mergeOutcome`）提供 `verifiedCount() = pass + fail` 和 `verifiedPassRate() ?f64`（已校验数为零时返回 `null`）。
- **直接事实与带版本的派生信号。** `NodeFrictionFacts` 记录直接节点与保留宿主报告的事实（`timed_out_tools`、`failed_tools`、`cancelled_tools`、`interrupted_turns`、`incomplete_turns`、`steer_messages`、`context_edits`、`background_spawned`、按来源归因的 `bg_*`、仅来自保留宿主报告的 `stream_dropped_after_tool` 与 `effects_unknown_reported`，以及 `turn_files_state`）。仅 `TurnFilesCoverage.complete` 允许报告 `changed_files_count: ?u32`；`partial`、`unavailable` 与 `missing` 必须保持 `null`。`DerivedSignals`（`deriveSignals`）序列化 `algo_version`（`1`）和 `SignalParams` 阈值（`failure_seq_min_len = 2`、`repeated_prefix_min_count = 3`、`repeated_prefix_max_bytes = 64`、`high_churn_min_tool_calls = 8`、`high_churn_min_model_turns = 6`、`high_churn_min_steers = 2`）：描述性的 `off_lineage`（不代表撤销意图）、连续非正常模型 `tool_exec` 的 `failure_sequence`（排除 `!` 用户 shell）、空白折叠且 UTF-8 安全截断至 `<= 64 B` 的 `repeated_prefix`、`high_churn`、`context_edit_rejected_hint`（匹配 `tool_exec.head_tail_output` 中的 `"[context edit rejected:"` 文本提示），以及描述性的 `low_friction_episode`（要求 `boundary == .recorded`、`origin == .human`、`stop_reason == .done`、`responses_completed >= 1`、零节点摩擦、零派生摩擦且无负面反馈；绝不设置 `verification` 或 `acceptance`）。
- **诚实成本与指纹漂移。** `ResponseRecord.fromModelTurn` 对 `incomplete` 和 `interrupted` 轮次保持 token、费用和耗时字段为 `null`，绝不填零。`EpisodeCost`（`mergeCost`）在累加已知小计的同时显式记录缺失响应数；只要存在任一缺口，`completeCostMicrousd()`、`completeTokens()` 和 `completeDurationMs()` 即返回 `null`，且已发布响应小计绝不标作包含所有重试的账单。`DriftSummary`（`computeDrift`）汇总按时间排序的非空 `system_fingerprint` 频次、跳变、缺失数、振荡（`A → B → A`）以及每个路由/窗口最多一条 `drift_hint`；`null` 缺失绝不制造跳变或触发漂移。
