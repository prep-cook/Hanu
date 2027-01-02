<a id="3-independent-io-data-planes"></a>
# 3. 独立 I/O 数据面

<a id="31-session-storage-hanu_store"></a>
## 3.1 会话存储（`hanu_store`）

- 项目键是启动目录规范绝对路径的 SHA-256（64 个小写十六进制字符）。Git 分支和当前 Bash cwd 都不影响该键。
- 会话位于 `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`。若 `XDG_DATA_HOME` 缺失或为相对路径，则使用绝对 `HOME` 下的 `.local/share`。两个绝对根都不可用时，创建和恢复会话以 `MissingDataHome` 失败。

```text
<data_root>/
├── feedback/<project_key>.jsonl   # 带校验和的 feedback、bind 与 resolution 记录（16 MiB 轮转）
├── feedback/_global.jsonl         # Hanu 全局宿主反馈
├── models/<route_key>/
│   ├── route.json                 # 一次写入的 route_key 可读反向映射（不含凭据和请求头）
│   ├── memory.json
│   ├── memory.intent.json
│   ├── observations.json
│   ├── history.jsonl
│   ├── profiles/<profile_hash>/{manifest.json,profile.json}
│   └── bindings/<scope>/<role>.{json,intent.json,lock}
└── sessions/<project_key>/<sid>/
    ├── session.jsonl                  # 单一写入者；带校验和的节点批次、turn_files 与 turn_end 注解
    ├── name                           # 可选显示名，来自 -n，创建时设置或之后重命名
    ├── meta.json                      # 原子发布 head、分支、epoch、context_hash、intents、pending_bg 与遥测
    ├── working/context.jsonl          # 闭合投影；执行期间指向本代草稿 edit-<epoch>.jsonl
    ├── working/context.jsonl.rejected # 最近一次保存的拒绝草稿
    ├── working/todo.md                # 模型计划（$HANU_TODO_FILE），仅由 TUI 读取
    ├── working/task-<epoch>-<call>-<nonce>/{state,staging}.json   # 临时交接，恢复时忽略
    ├── handoff/<nonce>-t<turn>.{json,md}  # 每个停止轮次的宿主导出
    ├── handoff/<nonce>-note.md            # 每次运行的可选模型说明
    ├── agents/<parent_run>/<child_run>.json  # 每个 worker 进程的最新用量
    ├── bin/hanu                       # 指向当前执行文件的链接，仅在 PATH 中没有 hanu 时创建
    ├── artifacts/bg/<epoch>-<sha256(id)>.log
    ├── blobs/<sha256>                 # 由编辑基线、图片和私有重放 blob 共用
    └── artifacts/<epoch>-<sha256(call_id)>.log
```

始终传播 `session.jsonl`、`meta.json` 和 `working/context.jsonl` 的写入与同步错误。移除已退役的 `edit-<epoch>.jsonl` 文件和保存 `working/context.jsonl.rejected` 都是尽力而为。这两种操作都不得递归删除目录。失败不得阻塞发布或恢复，也不得使已发布状态失效。

<a id="stats-snapshot-and-cache"></a>
### Stats 快照与缓存

工作线程调用 `hanu_runtime.stats.load(gpa, io, root, cache, now_ms)`，传入可遍历的会话根目录、`Config.openCacheDir(io)` 返回的可选缓存目录和一次读取的当前时间。调用方负责关闭目录。快照的 `summary(.all)`、`summary(.week)` 和 `summary(.month)` 均不访问磁盘。用完后调用 `destroy()` 释放快照。

1. 每次打开时遍历所有项目和有效的会话 ID，不跟随目录符号链接。按项目键和会话 ID 查找缓存，核对日志的设备号、inode 号、大小和纳秒级修改时间。日志同步后，`meta.json` 仍可能发布新批次，因此也要核对它的这四项信息。
2. 缓存未命中时，从日志开头逐批校验，忽略末尾没有换行符的行。暂存已发布批次的统计结果，整份日志通过校验后才计入总量。日志文件不存在时视为空。日志损坏、缺少根节点或无法读取已有的 `meta.json` 时，丢弃该会话的全部统计结果，计入不可读会话数。
3. 先统计源会话，再统计分叉会话。`meta.json` 只记录源会话 ID，不记录分叉位置。对每个项目，按顺序将上一批的累计哈希值与本批的哈希值合并后再计算哈希，以识别已发布批次的公共前缀。分叉会话只统计公共前缀之后的响应。两份日志出现差异后，即使后续批次相同，也分别计数。
4. 缓存保存会话索引键、源会话 ID、公共前缀中最后一个含响应的批次 ID、计入统计的批次 ID、按天和模型汇总的计数以及每行首末两条响应的时间。会话有变动时替换原有统计结果，删除会话后移除对应记录。缓存命中时也要核对公共前缀的边界，以免删除源会话后漏计分叉会话保留的响应。缓存不保存对话内容和校验器状态。先生成三个范围的完整快照，再按[容量上限](6-invariants.md#61-resource-limits)淘汰缓存记录。

`Config.cache_dir` 优先选用 `$XDG_CACHE_HOME/hanu/usage-stats-v1.json`，其次为 `$HOME/.cache/hanu/usage-stats-v1.json`。忽略相对路径。没有绝对路径或无法打开私有目录时，不使用磁盘缓存。JSON 无效、校验和不符、版本不匹配或会话根目录的设备号或 inode 号变化时，重建缓存。更改统计规则、校验规则或单位时，递增缓存版本号。

只读取当前有效用户拥有、权限为 `0600` 且硬链接数为 1 的缓存文件。SHA-256 校验和能检出文件损坏，但不使用密钥，有权改写文件的人也能替换校验和。同一会话中日期和模型组合重复、缓存读取量超过输入量、请求计数不一致或响应时间范围超出所在行的 UTC 日期时，丢弃缓存。

<a id="turn-file-records"></a>
### 轮次文件记录

存储同步最后一批前台数据，并在 `meta.json` 中发布其 head。只有收到 `Report.published` 后，owner 才能为本轮追加并同步一条 `turn_files` 记录。其 `head` 是会话节点 ID，不是 Git HEAD。缺少记录不表示本轮没有文件变更。

- 只有这条记录使用 `nodes:[]`。其 `hash` 是紧凑 JSON `{"turn_files":{…}}` 的小写 SHA-256。节点批次只对节点数组计算哈希。
- 字段包括 `head`、`state`、可空的 `reason`、`truncated` 和 `files`。每个文件包含相对工作树根目录的 `path`、`status`（`A`、`M`、`D`、`T` 或 `unknown`），以及可空的 `added`、`deleted` 和 `reason`。
- 按路径字节排序。省略差异片段。在[列表上限](6-invariants.md#61-resource-limits)内保留完整条目。用 `truncated` 标记不完整列表。
- 无文件变更的轮次使用 `state:"ok"`、`truncated:false` 和 `files:[]`。`unavailable` 和 `not_git` 状态给出原因，而不是变更列表。
- 读取方校验哈希、上限、严格路径顺序和此前发布的前台边界。拒绝同一 head 的第二条记录。摄取日志期间，会话按位置和整行摘要为每条已校验记录建立索引。`Session.turnFiles` 读取某个 head 的记录，只接受这些确切字节。payload 留在磁盘上，前端从不重新扫描日志。
- 注解从不推进 `record_tip`、增加批次边界，也不影响投影或用量。若追加失败，存储截断到之前的偏移并同步。修复失败需要恢复流程。运行时发出警告，但不重试命令，也不改变轮次结果。

<a id="feedback-log-route-map-and-turn-end-annotations"></a>
### 反馈日志、路由映射与轮次结束注解

- **轮次结束注解。** 手动模式下，前台轮次发布至少一个前台批次后，owner 追加一条带校验和的 `turn_end` 注解（`nodes:[]`，哈希对象为紧凑 JSON `{"turn_end":{…}}`），记录 `head`、`origin`（`human` 或 `auto`）和 `stop_reason`。每个已发布的前台 `head` 最多对应一条 `turn_end`，重复记录无法通过校验。与 `turn_files` 相同，`turn_end` 从不推进 `record_tip`，并在 `--fork` 时随已校验注解一并复制。
- **反馈日志。** 项目反馈保存在数据根目录下的 `feedback/<project_key>.jsonl`（宿主级反馈保存在 `feedback/_global.jsonl`）。`feedback/` 目录权限为 `0700`，日志分段文件权限为 `0600`，所有已打开描述符都经 `hanu_ownership` 校验（归当前有效用户所有、单硬链接、不跟随符号链接）。每行是一条带版本和校验和的 JSONL 封套（编码后 `<= 4 KiB`，说明为 `<= 1,024 B` 且不含 NUL 的有效 UTF-8），承载 `feedback`、`bind` 或 `resolution` 负载。只有 `run_id` 和 `turn_seq` 与 `pending` 记录一致的 `bound` 才能设定反馈目标，且只设定一次；它可以取代之前的 `unbound`。反馈状态变为 `bound` 后，忽略后续的 `bind` 记录。
- **加锁、恢复与轮转。** 按日志独立的短写锁覆盖追加、幂等去重（相同提交 ID 与语义负载返回原回执；冲突复用被拒绝）以及 `16 MiB` 分段轮转，从不占用任何会话写锁。读取方忽略末尾半行；写入方在锁内修复残缺尾部，并拒绝内部损坏。所引用的会话被删除后，折叠后的反馈标记为 `missing_evidence`。
- **路由反向映射。** 手动模式下，首次使用请求前计算的 `route_key` 时，运行时尽力一次写入 `models/<route_key>/route.json`（`0700`/`0600` 并经 `hanu_ownership` 校验），记录 `{version, route_key, normalized_base_url, api, profile?, wire_model}`，不含任何凭据或请求头。URL 或模型名包含密钥或请求头的值时不写入。`ModelTurn` 可选携带请求前冻结的 `route_key`、`effective_prompt_hash`、`profile_hash` 和 `run_purpose`，以及响应后观察到的 `served_model` 和 `system_fingerprint`；JSON 序列化省略 `null` 字段以保持旧日志校验和不变。已发布轮次的叠加规则哈希 `profile_hash` 会传入反馈来源元数据（`show` 与导出）和挖掘出的逐条响应。仅当各响应的哈希一致时，任务片段才报告该共同值。

<a id="model-profiles-and-bindings"></a>
### 模型规则与绑定

反馈和模型存储共用 `src/store/private.zig` 的描述符校验、锁和分段追加逻辑。`models/<route_key>/` 下创建私有目录（`0700`）和普通文件（`0600`），校验所有权，不跟随符号链接。拒绝多重硬链接。若原子替换在打开和取文件状态之间移除了旧文件的链接（`nlink == 0`），仅允许读取方按原名重开，总共最多尝试四次。路径确实不存在时仍返回 `FileNotFound`。

`profiles/<profile_hash>/` 中的两个文件作为不可变整体发布，加载时校验清单、哈希、角色和基线版本。每个 `bindings/<scope>/<role>.json` 选用一份规则或固定基线；作用域为项目键或 `global`。仅当项目绑定不存在时才允许继承。`resolveActive` 加载全局绑定后再次检查项目，若已有本地绑定则重试，避免漏掉并发写入的基线固定操作。绑定损坏或持续变动时警告并使用基线，不选用全局规则。

写入方按目标绑定、继承的全局来源（如有）、历史日志的顺序加锁，不锁会话。发布时在锁内复核实际生效的修订号、作用域和哈希。先持久化切换意图，再**原子重命名绑定文件使其生效**，向 `history.jsonl` 追加带校验和的事件，最后清除意图。读取方只看绑定。下次写入时丢弃未提交的意图；若当前绑定的 `op_id` 和内容与意图一致，则幂等补写历史后再清除意图。回退分配新的本地修订号，不截断历史。

无锁读取历史时，扫描前后比较已封存分段的数量和最大序号。若任一值发生变化，或已列出的活动文件 `history.jsonl` 在轮转时消失，则重新扫描（总共最多尝试四次，之后返回 `HistoryChanged`）。仅创建活动文件不算轮转。

持有 `memory.lock` 时，先将新快照摘要写入 `memory.intent.json`，再**原子替换 `memory.json` 以提交**，随后追加历史事件并清除意图。下次编辑前，仅在磁盘字节与摘要相符时幂等补写历史。快照缺失或不同则丢弃意图，绝不将其重放到 `memory.json`。`observations.json` 由本地信号推导，可重新生成。两种快照都不会激活规则。

<a id="read-only-episode-mining-and-implicit-bundle-export"></a>
### 只读任务挖掘与隐式组合导出

`src/store/signals.zig`（仅通过 `hanu_runtime.signals` 向 L3 暴露）以完全只读、无锁的方式重建任务片段、聚合分层质量/摩擦/成本/漂移摘要，并生成显式与隐式组合导出：

- **无锁有界扫描与分叉去重。** 通过 `scan`（`follow_symlinks = false`）遍历 `<data_root>/sessions/<project_key>/<sid>`，绝不获取 `session.jsonl` 写锁，也绝不打开 `blobs/` 或 `credentials`。默认将扫描上限限制为最新的 `200` 个会话分段（按 `session.jsonl` 修改时间降序，并以 `project_key`、`sid` 打破平局），报告 `included_segments`、`omitted_segments`、`truncated`、`coverage_start_ms` 与 `coverage_end_ms`。按防环拓扑顺序先处理源会话再处理分叉会话（即使源会话落在最新 `200` 个之外，也仅遍历其祖先链以填充 `seen_batch_chains`）。每个已校验的已发布批次计算树祖先哈希链 `chain(root) = sha256(sha256(project_key) || B.hash)`、`chain(B) = sha256(chain(parent_batch(B)) || B.hash)`，确保复制的分叉前缀和片段内分支绝不重复统计片段、响应、token、费用或漂移。
- **损坏与未发布排除。** `meta.json` 或 `session_init` 缺失或损坏时跳过整个会话（计入 `skipped_corrupt`）。静默忽略末尾残缺行，保证并发写入不导致扫描失败。内部损坏行及其依赖节点被排除（`skipped_corrupt`）；损坏的 `turn_end` 被排除，使片段回退为 `inferred`/`open`。超出 `meta.record_tip` 或位于 `meta.unpublished` 的未发布批次被排除（`skipped_unpublished`）。
- **片段重建与分层聚合。** 标记 `meta.head` 的祖先为 `on_selected_lineage`，遍历所有已校验的已发布根到叶路径（`{leaves} ∪ {meta.head}`）。人类任务从已发布的 `user_message(source=.prompt, shell=null)` 开始；若某批以 `!` 命令回执开头并紧跟新提示，则先关闭前一个未闭合片段，且 `!` 回执绝不开启任务，也不计入模型 `tool_exec` 失败或震荡次数。`background_result` 节点按 `origin_head` 归属至来源片段而不并入下一任务（孤立来源计入 `exclusions.ambiguous_nodes`）。没有开放片段的独立前台 `model_turn` 若由 `turn_end(origin=.auto)` 闭合则记为 `origin=auto`，否则记为 `unknown`。`stream_dropped_after_tool` 仅读取自 `turn_end.stop_reason` 或有界只读的 `handoff/*.json`（`<= 1 MiB` 普通文件、`O_NOFOLLOW`），`effects_unknown_reported` 仅读取自匹配的保留 `handoff/*.json`（`effects_unknown == true`），绝不从 `incomplete` 或实时 `meta.intents` 推断。仅关联 `feedback.loadExplicit` 快照中 `binding == .bound` 的显式反馈（`unbound`/`pending`/`missing_evidence` 计入 `exclusions`）。跨模型片段的逐条响应花费、token 与漂移分别计入各自响应的分层，而混合片段的结果与摩擦保留在专用 `mixed` 分层中。`everyday` 严格只汇总 `run_purpose == .normal and origin == .human`，`eval`/`rsi` 分层单独列于 `excluded_strata`，旧记录缺口报告在 `legacy_coverage`。
- **项目范围。** `feedback mine --all` 的默认表格在 `model` 后插入 `project_key`，区分其他字段相同的分层。`feedback list --all` 同样在 `id` 后插入 `project`。单项目表格、显式 `-c` 选列及 JSON 的列或结构不变。
- **每次导出只加载一次显式反馈。** `feedback.loadExplicit` 一次读取并折叠日志。指定 `--include-implicit` 时，`signals.exportBundle` 使用包含已关闭及时间窗口前证据的完整快照关联任务片段。随后 `feedback.renderExplicit` 对显式输出应用 `--open` 和 `--since`，不重读日志。组合导出还包括按会话组织的 `episode` 分段和按路由生成的 `drift_summary` 记录。
- **脱敏。** 挖掘与导出排除 `blobs/` 和 `credentials`。共用的 `Redactor` 对 `private_env` 键名与值、环境变量中的网关密钥和 worker 密钥及非空 `extra_headers` 值脱敏。由于从不读取已保存的密钥，粘贴到说明中的该密钥不会脱敏。JSON、JSONL 和 Markdown 中，同一敏感 ID 及其引用使用相同的稳定化名 `redacted-<32hex>`，避免用统一的文本标记混淆不同 ID。其他 ID 不变。范围包括顶层网关、所有服务商，以及被环境变量替换的名称。无法读取设置时，挖掘与导出会失败，因为无法判断哪些请求头的值需要脱敏。
- **导出上限。** 两种导出模式均由 `ExportBudget` 在 `1 MiB` 的 JSONL 总预算内为首行 `export_meta`（含换行符）预留 `512 B`。从新到旧选取最多 `200` 个完整分段，按从旧到新顺序输出，漂移记录使用剩余字节。报告截断状态、省略计数和覆盖时间区间。

<a id="launch-environment-and-git"></a>
### 启动环境与 Git

启动指纹包含 `PATH` 和 `HOME`，但不包含终端、窗格、窗口和连接相关变量，例如 `TERM`、`TMUX_PANE`、`WINDOWID`、`DISPLAY`、`SSH_TTY`、`SSH_CONNECTION`、`SSH_AUTH_SOCK` 和 `MOSH_*`。恢复后的命令继承当前值，除非 shell delta 覆盖它们。

持有日志锁时，比较过滤后的启动环境指纹与 `meta.json` 中的 `launch_hash`。旧会话缺少该字段时，使用 `session_init.base_env_hash`。最新指纹与 Git 字段一同发布。指纹不同时，启动时提示一次，并设置 `environment_notice`，随下一条用户消息告知模型。指纹差异不妨碍恢复会话。分叉与直接来源会话比较，只更新副本。

恢复或分叉前，`inspectLaunch` 读取角色和私有变量名，校验通往已发布 head 的谱系。使用该谱系最后一条 `model_turn`，不使用根节点的模型或其他分支上较新的轮次。旧轮次计算校验和时仍省略 `effort` 和 `provider`，恢复时采用启动默认值。使用记录的选择前，在恢复锁内再次核对 head。不一致时返回 `SessionChanged`。

`session_init.key_names` 记录顶层网关、所有命名服务商、worker 和 AA 的密钥变量名，去重后受配置和日志大小限制。恢复会话时，`meta.json` 的 `private_env` 保存已记录和当前使用的密钥变量名。计算指纹和应用 shell 增量时均排除这些变量。不记录密钥值。

两个前端每次启动时都在启动目录探测一次 Git，包括 `-c`、`--resume` 和 `/resume` 重启。`meta.json` 只保留这些最新值。轮次和目录变化从不刷新它们：

- `git_branch`：最近一次启动的短分支名。首次提交前 `git symbolic-ref` 也可用。分离的 HEAD 给出空分支。
- `git_worktree` 和 `git_common_dir`：工作树根目录的绝对路径，以及仓库各工作树共享的 Git 目录绝对路径。`git rev-parse` 不依赖分支读取这些值，即使 HEAD 处于分离状态。
- Git 命令共用 2 秒期限。每条命令最多返回 64 KiB。到期时，Hanu 在回收任何剩余命令前发送 `SIGKILL`，因此忽略 `SIGTERM` 不能拖住探测。失败的查找使受影响字段保持为空，启动继续。

<a id="recovery-and-background-registration"></a>
### 恢复与后台登记

将运行中的 Bash 转入后台时，单独写入带校验和的 `bash_handover` 批次。日志同步后，原子替换一次元数据，同时推进 `head`、分支头和 `record_tip`，仅将本次调用的 intent 换成以交接节点为来源的 `pending_bg` 项。Guard 的基准 head 随之推进，epoch、草稿和投影不变。`bg-<epoch>-<ordinal>-17` 必须与交接节点完全匹配。操作 1–16 仍须来自成功登记的 watch。交接期间保留前台和后台两条可能的归档路径。

- `meta.json` 记录 `status`、`turn_count`、`usage`（含 `cost_microusd`）、`context_edits` 和 `cwd`。`session_init` 保存初始模型名。恢复流程先校验日志和已发布边界，再截断半行，并为所选谱系重建投影和遥测。
- 提交时检查新的私有 blob 和图片，全量重放时检查选中的 blob（[§2.2](2-model.md#private-replay-data)）。恢复时不读取 blob，因此即使 blob 损坏或缺失，也能回退到引用它之前。
- 修改日志前，按 §6.1 检查编码后的字节数。创建、读写和恢复都采用相同的结构上限。修复日志尾部前，先为 ID、分支祖先、来源批次和已结算结果建立索引，校验角色、epoch、超时、命令哈希、槽号唯一性及对应的祖先节点。保留校验和、`record_tip` 和未发布记录的排除规则。规范编码省略缺失的可选字段，旧记录通过校验即可直接读取。如果 `model_turn` 记录缺少 `model` 字段，日志就无法通过哈希校验。遇到 `RecordHashMismatch` 时，`--resume` 提示日志可能已损坏或由旧版 Hanu 写入，建议新建会话。
- `interrupted` 批次只包含待提交的用户消息（如有）和一条非空白回答，没有文本时为 `(no answer yet)`。日志保存回答原文，不保存该回答的调用、推理或私有 blob。导出和交接报告的 `last_answer` 使用投影文本。`complete` 仍表示日志是否完整。旧版无法读取新状态。
- 只有独占恢复通过校验后才清理孤立归档。先标记所有分支已发布的引用，保留待结算 ID 和未决 intent 可能产生的文件。通过已固定且不跟随符号链接的目录句柄，只删除可识别且无引用的普通文件。无法确定时跳过，执行 `/ack-effects` 后再试。检查或复制会话时不清理原会话。
- 登记批次在启动前将 `pending_bg` 记录与 `head` 原子发布。每项记录槽位、ID、来源 epoch/head/branch、超时、`command_sha256` 和取消标记。单行预览留在内存中。普通提交从不清除后台任务。当 `head` 已闭合且没有活动 Guard 或前台 intent 时，按槽位顺序提交仅含后台结果的批次，并在同一次发布中清除对应条目。每批最多新增 64 个任务。结算时不等待编号更小的槽。
- 按 64 位整数校验 `saved_bytes` 和 `observed_bytes`，不套用当前上限。截断时，`cut_offset` 必须等于已保存字节数，且小于已读取字节数。即使归档丢失，重放和导出仍使用日志中的记录。

<a id="forks"></a>
### 分叉

`hanu --resume SID --fork` 从已发布历史创建会话。`-c --fork` 选择本目录最新的完整会话，即使它正在运行，但跳过没有已发布元数据的副本。两种形式都不写入源会话，也不获取其日志锁。未决前台 intent、`pending_bg` 或未知副作用会阻止分叉。先在源会话中结算，或在源会话使用 `/ack-effects` 前核实外部影响。

1. 读取一次 `meta.json` 作为快照。即使 `head` 更早，也校验直到 `record_tip` 的每一批。
2. 短暂以共享模式锁定源目录以固定文件末尾。注解写入者在追加和同步或回滚期间持有排他目录锁。在 tip 之后，加入完整注解，直到下一个节点批次、无法解析的行或固定的文件末尾。没有水位时，复制到最后一条完整行。绝不复制残缺尾部或 Git 临时文件。
3. 保留所有分支 head、选中的分支和 head、epoch、`context_hash`、`record_tip` 和 `unpublished`。不可变 blob 尽可能用硬链接，否则复制。校验其哈希。缺少基线 blob 时，从历史重建基线。
4. 创建归档条目前，先检查目标文件系统的剩余空间和 inode 数能否容纳日志、元数据、blob 和克隆开销。用 reflink 为各分支已结算的归档创建独立副本，每个文件只有一个硬链接。若文件系统不支持 reflink，先确认空间足够完整复制，再用固定大小的缓冲区逐段复制。核对源文件身份和大小、目标文件长度，并确认同步成功。后台归档和不完整的前台归档应与 `saved_bytes` 等长，其他归档应与 `total_bytes` 等长。旧记录中不完整的前台归档没有 `saved_bytes`，只要文件不超过 `total_bytes` 就按现状复制。大小不符时返回 `ArchiveSizeMismatch`。TUI 能打开这些副本，但 Hanu 不改写带校验和的日志。因此，模型在副本历史中看到的前台命令归档路径（`[archive: /abs/...]`）仍指向原会话的文件。删除原会话后，这些路径就会失效，即使归档副本还在。
5. 跳过 `working/`，包括 `working/todo.md`。正常恢复前校验副本，恢复流程会从选定历史重建 `working/context.jsonl`。继承谱系用量，但不复制原运行的 `agents/` 账本。

分叉获得新的 SID 和 `prompt_cache_key`。`-n` 和 `--session-id` 作用于新会话。重新探测 Git，并在 `meta.json` 中记录 `fork: {"session":"SID"}`。

若复制、恢复或前端启动失败，只删除为分叉创建的目录。报告原因和会话 ID。启动后，即使轮次失败，分叉仍可恢复。

**两个会话会编辑同一批文件。** 使用 `-C DIR` 时，从原 cwd 和 `DIR` 开始，比较各自最近的包含 `.git` 文件或目录的祖先目录。若原会话位于工作树中且根目录不同，退出码为 `2`，不再搜索其他项目。用 `hanu session export SID -f md` 导出交接记录，然后在那里新建会话。

<a id="32-provider-transport-hanu_provider"></a>
## 3.2 提供方传输（`hanu_provider`）

L3 将模型目录中的设置传给 `transport.zig`，由这个 L1 模块选择编解码器、端点路径、认证方式和传输方式。它保留代理路径，去掉末尾的 `/responses`、`/chat/completions` 或 `/messages`，再追加一次所选路径。Responses 和 Chat 使用 Bearer 认证。Messages 在路径末尾缺少 `/v1` 时补上该后缀，使用 `x-api-key`，不发送 `Authorization`。三个 API 都拒绝重定向。在分配重试次数前，Chat 和 Messages 将 `auto` 和 `sse` 解析为 SSE，遇到 `ws` 或 `store:true` 则报 `InvalidConfig`。

Responses 在 WS 和 HTTP SSE 下共用 `provider/codec.zig`。Chat Completions 通过 SSE 使用 `provider/chat.zig`。Messages 的 SSE 编解码器位于 `provider/messages.zig`。这些编解码器共用 `provider/common.zig` 处理历史、Bash 校验、可选的 `served_model` / `system_fingerprint` 响应观测（`system_fingerprint` 仅接受 `<= 128 B` 的非空白可打印 ASCII 且不含反射密钥或非空 `extra_headers`，并在完整、中断与失败响应中保留）和结果，使用 `provider/segment.zig` 处理重试。`http.zig`（经 `transport.zig` 重导出）提供用于计算 `route_key` 的基础 URL 规范化辅助函数。

<a id="sse-frames-and-usage"></a>
### SSE 帧与用量

`wire_sse.Frames.next` 返回 `{event?, data}`。跳过开头的 UTF-8 BOM。注释行表示连接仍然有效，不会提交或清空正在解析的帧。接受 LF、CRLF 和 CR。空行结束一帧。若至少有一个 `data` 字段，返回最后一个事件名和用 LF 连接的 data 值。将 `[DONE]` 作为 data 原样传递。

- Responses 从 JSON 读取事件类型，忽略 SSE 名称。在终止事件之前收到 `[DONE]` 表示连接断开，而不是成功。
- 网关可能自行在 Responses 请求中加入 OpenAI 托管的 `image_generation` 工具。跳过所有 `image_generation_call` 项，不论其状态；保留回答的其余内容，包括图片之前的推理。最终的 `output` 可以缺少此前流式传输的图片，其他各项仍须一致。图片不会写入日志，也不会进入后续请求或前端；用一条 `diagnostic` 说明图片未保存，前端报告失败不会中止本轮。图片可能在 token 之外另行计费，因此保留 token 计数，并将该响应的费用记为未知，响应随后失败时也一样。多张图片合计超过[流上限](6-invariants.md#61-resource-limits)时，该响应失败。
- Chat 要求在 `[DONE]` 之前收到成功的结束事件。一次结束事件可以封口多个调用。读取下一帧前，排空所有已就绪的预览。
- 回答完整，但用量报告缺失或不可用（计数缺失、类型错误或互相矛盾）时，Responses 和 Chat 保留回答，并将费用记为未知。报告为零的计数仍按零处理。
- Chat 的计数是累计值，因此以最后一份报告为准。有效报告之后又收到不可用的报告时，费用也记为未知。
- Responses 失败事件的用量报告不可用时，费用记为未知，而不是零。

Kimi 可以在结束事件与 `[DONE]` 之间发送带 `choices:[]` 的用量。优先取根 `usage`，其次取 choice 0。`prompt_tokens` 包含读取和写入。`completion_tokens` 包含推理内容。

Chat 接受 `prompt_tokens_details.cached_tokens`、根 `cached_tokens` 和 `prompt_cache_hit_tokens`。所有提供的读取计数必须一致。若存在 `prompt_cache_miss_tokens`，它必须等于输入减去读取数（没有读取时按零计）。

Responses 读取 `input_tokens_details.cached_tokens` 和 `input_tokens_details.cache_write_tokens`。OpenAI 的 `input_tokens` 包含这两项（见 [Prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching)），Hanu 对所有网关都按此约定计算。缺少写入量时按零计。读取与写入之和超过输入量时，完整回答保留 token 计数，费用记为未知；失败事件的这份报告视为不可用。

对 Kimi，写入量使用 `prompt_tokens_details.cache_write_tokens`，参见 [Moonshot 缓存指南](https://platform.moonshot.ai/docs/guide/context-caching.md)。Moonshot 只对计费写入的模型报告写入量。缺少写入量时按零计；未报告的写入会使费用成为下界。其他 profile 的写入量按零计。

**Anthropic Messages。** Hanu 在 `POST /v1/messages` 和查询模型目录的 GET 请求中都发送 `anthropic-version: 2023-06-01`。[`2026-10-21` 版 API](https://platform.claude.com/docs/en/api/versioning) 对所有模型都拒绝 `temperature`、`top_p` 和 `top_k`。Hanu 不发送这三个参数。

会话请求启用自适应思考并设置 `display:"summarized"`，通过 `output_config.effort` 设置推理强度，不手动指定思考预算。Hanu 在本地拒绝 `none`、`minimal` 和 `ultra`。模型自动选择工具，`input_schema` 沿用共用的 Bash 参数定义。请求顶层和最后一个系统提示块（如有）都用 `cache_control` 指定五分钟的 `ephemeral` 缓存。顶层缓存断点随对话延长而后移。

编解码器合并相邻的同角色消息。下一条用户消息先按调用顺序列出所有 `tool_result` 块，再追加引导消息。每个结果块带对应的调用 ID 和回执，不含 `is_error`。任何一行都可以没有 blob。没有引用或引用来自其他来源时，重放公开文本和调用。遇到后台结果则在本地报错。

每条已完成的 assistant 消息对应一个 blob，保留[原始内容块及其顺序](https://platform.claude.com/docs/en/build-with-claude/thinking-tool-workflows)，包括空思考文本、签名、脱敏数据和原始工具参数。工具参数不补默认值，也不改写 JSON 数字。无效调用以 `bash` 为名重放，输入不是 JSON 对象，或流式参数的嵌套达到 128 层时，改为 `{}`。内容块开头直接给出的输入达到这一深度时，整个响应报错。blob 还保存两个摘要：一个对应本条 assistant 消息投影中的文本和调用，另一个对应此前发送的全部内容，即系统提示、工具，以及每个内容块及其角色，包括思考、工具结果和图片。每次请求前，编解码器核对这两个摘要。本条消息被编辑过或带有多个引用时，重放公开文本和调用。只有此前的内容改变，或旧 blob 没有这个摘要时，发送原始内容块，但去掉 `thinking` 和 `redacted_thinking`，因为[签名绑定此前的全部内容](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking/prefix-checks)。服务端拒绝历史前缀时不重试。

SSE 事件名若存在，须与 JSON 类型一致。`message_start` 和首个 `message_delta` 之间的块须按连续索引依次开始和结束。只预览文本、思考摘要和参数已确认的 Bash 调用，签名、已遮盖的思考内容和工具数据也算作已收到部分内容。摘要由 `content_block_start` 中的文本和后续增量组成。带签名的块按收到的内容原样重放，摘要从不另行发送。忽略未知通知。收到至少一个增量事件和 `message_stop` 后，无调用时仅 `end_turn` 和 `stop_sequence` 表示成功，有调用时仅 `tool_use` 表示成功。截断和 `pause_turn` 视为未完成。`refusal` 单独标明拒答，丢弃已保存的部分文本、摘要和调用，按未完成处理。已显示的预览不会撤回。结束原因缺失、未知或矛盾均为协议错误。流内限流、API 错误、超时和过载分别按 429、500、504 和 529 判断是否重试。

Messages 合并 `message_start.message.usage` 和 `message_delta.usage` 的累计用量，逐字段取最大值。编解码器忽略错误事件中的用量，也不读取 `total_tokens`。输入量为 `input_tokens`、`cache_read_input_tokens` 和 `cache_creation_input_tokens` 之和。若有[缓存写入明细](https://platform.claude.com/docs/en/build-with-claude/prompt-caching#1-hour-cache-duration)，编解码器按缓存时长分项求和。写入总量缺失或为 `null` 时采用分项之和，总量与明细不符时报错。缓存命中量只计读取，写入量另传给 `Price.charge`，按 `price.cache_write` 计费。缺少读取量时费用为估算值，缺少写入量时费用未知。回答完整但没有用量，或任一用量报告无效时，仍保留该回答，用量和费用记为未知。收到终止错误事件时，保留最后一份有效的合并报告。

<a id="replay-and-segment-boundaries"></a>
### 重放与分段边界

只有 Responses 使用 `previous_response_id`、WS 分段时钟，以及作为 `prompt_cache_key` 的会话 ID。`segment.zig` 的 `Link.roll` 和 `Budget.failed` 只根据输入作出判断，不产生副作用。SSE 总是发送完整历史。分段上限不能保证套接字存活。

带图片的用户消息先发送文本，再逐张发送图片。文本为空时，Chat Completions 和 Messages 不发送文本块：

| API | 文本 | 图片 |
|---|---|---|
| Responses | `input_text` | `input_image`，内容为数据 URL |
| Chat Completions | `text` | `image_url`，内容为数据 URL |
| Messages | `text` | `image`，内容为 base64 `source` |

不支持图片输入的模型会拒绝请求。被拒绝的新图片不进入历史。历史中已有的图片会使之后的每个请求失败，因此携带图片的请求收到 HTTP 400、413、415 或 422 时，错误信息以 `rewind before it or start fresh` 结尾。

WS 续传只发送新消息中的图片。base64 直接写入请求正文。

在 `/model` 或 `/effort` 中确认选择时，连接不变。下次发送时，`Session.budget` 对比本次和上次请求的**模型 ID 与 `effective_prompt_hash`**。任一变化就重置连接并完整重放。仅调整推理强度、修订号变化但指令相同，或 A → B → A 期间未发送请求时，只有最终两项均相同，才能复用其他条件仍满足的 WS 前缀。

转入后台即完成本次工具调用。按顺序执行已获准的其余调用，在下一次允许的 Responses 请求中依次发送结果，无需等待任务退出。不要重复发送启动通知或工具输出。同一条持久化的结算记录可以多次重放。

发布后台结果会立即重置链路，且发生在通知观察者之前。Chat 和 Messages 在发送或消耗尝试次数之前，以 `BackgroundReplayUnsupported` 在本地拒绝任何选中的 `background_result`。Responses 在下一次请求时执行全量重放：

- 通过谱系授权表解析引用。只将它们作为 `developer` 项发送，并附带固定警告和有界元数据（每项 `<= 1024 B`）。这些项绝不发送命令、原始分支名、cwd 或输出。实际用户消息跟在历史之后。
- 运行中的任务若触及上限或发生 I/O 错误，下次允许发请求时附上 `[background_archive]`。这类通知与启动和完成通知共用 15 个名额。结算时，`[background_result]` 仍保留这些信息。截断本身不触发请求。
- 启动结果、完成通知和请求摘要都报告运行中的任务数和 `memory: X GiB available of Y GiB`。Linux 读取 `MemAvailable` 和 `MemTotal`。若 cgroup v2 设有上限，Y 为 `memory.max`，X 取 `MemAvailable` 和 `max(0, memory.max − memory.current)` 中的较小值。macOS 用 `host_statistics64` 读取空闲、不活跃和可清除的页数，三者之和乘以页大小为 X，`hw.memsize` 为 Y。缺失的值显示为 `unknown`。模型自行判断是否继续，宿主不因内存余量拒绝任务或发出警告。
- 启用后台任务时，每次 Responses 请求最多携带 16 条后台 `developer` 消息，每条最多 1,024 字节。其中一条摘要用 `[background] running: N` 报告仍在运行的进程数，包括正在停止的进程。暂存、就绪和结果未知的任务不计入。`[background_start]` 标明上一批启动的任务 ID。启动和终态通知共用其余 15 个名额。先校验所选谱系的全部引用，再选取最新的 15 条通知，按原顺序发送。超出时摘要另起一行显示“+N more, see `hanu task ls`”，N 是省略的通知数。每次重放都选最新的通知，较早的结果可能始终需要手动查询。即使没有运行数，只要省略了通知，就保留一条摘要显示省略数。宿主数据不可信，消息不含 shell 状态。
- 同一逻辑请求重试时沿用已选的通知。WS 续传、全量重放、SSE 和恢复会话都遵守同一上限。续传时先校验历史只含工具输出，再将元数据附在必需的工具输出之后。所有工具输出、可编辑的 ID 行和日志结果均保留。省略通知不会触发额外请求。
- 自动唤醒只发送闭合历史、`messages=[]`，且 WS 不带 `previous_response_id`。SSE 语义相同。绝不伪造用户行或 note 行。若提供方拒绝 `developer` 项，明确报错并解除自动唤醒武装，不换角色重试。

| 切段触发 | 条件 | 下一次请求 |
|---|---|---|
| 用户消息边界 | 段龄 ≥ `ws_soft_ttl_s`（默认 `2700 s`）或空闲 ≥ `ws_idle_ttl_s`（默认 `480 s`） | 新 WS，全量重放 |
| 工具边界 | 段龄 ≥ `min(ws_soft_ttl_s + 480, 3300)`（默认 `3180 s`） | 等当前 Bash 返回，再在发送前切段；绝不打断运行中的工具 |
| 前缀改变 | 已接受的上下文编辑、换 head、显式 `/segment`，或响应中有[无效调用](2-model.md#from-preview-to-commit) | 清空旧前缀；从选中的 head 重放 |
| 对端丢失状态 | `websocket_connection_limit_reached` / `previous_response_not_found` | 在共享预算内重连并全量重放；即使 HTTP 400 也按状态丢失处理，而非 WS 不支持 |
| 对端拒绝续传 | 请求带有 `previous_response_id`，对端返回状态 `400` 且 `param` 为 `previous_response_id`，不论错误代码 | 与 `previous_response_not_found` 相同；请求未带该字段时，错误保留自己的代码 |

<a id="retries-and-io"></a>
### 重试与 I/O

- 在 `auto` 的 WS 升级握手期间，若收到普通 `400/404/426/501` 或连续 3 次瞬态握手失败，则在同一请求预算内回退到 SSE。这些失败包括响应头之前 EOF 和被截断的响应头。显式 `ws` 从不静默切换。
- WS 升级失败时，只要收到 HTTP 响应头，Hanu 就显示 `http N`，即使读取错误响应体超时。若两次 WS 连接都在收到首个数据帧前断开，且允许重试，`auto` 会改用 SSE 完成本次请求的剩余尝试。Ping 和 Pong 不算数据帧。
- 对 HTTP POST，普通 `400` 和 `401/403/404/422` 直接失败，不重试也不回退。状态丢失仍是例外。绝不将无效响应头、TLS 初始化错误或证书失败当作瞬态断连重试。
- 报告 HTTP 和流式请求错误时，附上[限制长度的错误消息](6-invariants.md#61-resource-limits)。HTTP 错误响应体最多读取 `64 KiB`。对于 `401/403/404/422`（包括被拒绝的 WS 升级），最多等待响应体 1 秒。响应体未收完时，只有已收到的内容是一个完整的 JSON 值才使用。等待错误响应体期间取消时，保留已收到的状态码，因此本次尝试不计费。错误消息不影响重试判断。流式错误帧容忍数值型 `code`/`status` 和字符串形式的 `error`。Responses 的 `error` 事件也可以把 `message` 放在最上层。协议错误在摘要中附带经脱敏与限长的阶段名和错误名。Chat 工具调用的编号有空缺时，报告协议错误 `ToolCallIndexGap`；某个调用没有 ID、名称和参数时，报告 `EmptyToolCall`。调用 ID 缺失、为空、过长或重复时，结果无法对应到调用，也是协议错误。以上情况都不执行其中任何调用。
- 连接被拒绝、打开连接超时、DNS 解析失败或 TLS 出错时，显示失败阶段和脱敏后的网关 URL。上下文超限时，提示用 `/rewind` 回到较早的轮次或用 `/branch` 从该轮创建分支，因为 `/compact` 也要发送完整历史。Messages 因 `max_tokens` 停止时，提示调高该模型的 `max_tokens`。
- SSE 和 WS 共用[超时与计费规则](../guide/headless.md#provider-deadlines-and-billing)。取消立即生效。请求间的 `ws_idle_ttl_s` 不影响正在进行的请求。段龄和空闲时间都计入系统睡眠时间。
- [Anthropic Messages 的 `ping`](https://platform.claude.com/docs/en/build-with-claude/streaming#ping-events)、[SSE 注释（如 DeepSeek 的 `: keep-alive`）](https://api-docs.deepseek.com/quick_start/rate_limit)和收到的 [WS Ping 帧](https://www.rfc-editor.org/rfc/rfc6455#section-5.5.2)都会重置空闲计时，空行和 WS Pong 不会。
- 可重试的错误包括断连、超时、HTTP `408/429/500/502/503/504/529`、已知瞬态流错误（如 `server_error`）和 WS 关闭码 `1001/1006/1011/1012/1013`。已收到部分输出后，遇到 `server_error` 等流错误时，Hanu 将响应标为不完整，不再重试。此时只有启用 `retry_on_midstream_drop`，且连接中断或 WS 返回可重试的关闭码，才可能重试。请求完整发出后，若同一请求有两次尝试因空闲超时结束，则不再重试，无论超时前收到过什么，也无论两次之间是否有其他失败。HTTP 错误的响应体停滞到空闲超时也计入次数（`401/403/404/422` 除外），且不计费。瞬态错误码不能使未列出的 HTTP 状态（如 `402` 或 `409`）变得可重试。Chat 和 Messages 都不处理 WS 恢复码。
- 若当前响应有未结算的副作用，不得重试。重试时只丢弃当前响应，保留此前已提交的调用和结果。发完请求后若断连且不再重试，则提交 `model_turn(status = .incomplete)`。
- `max_attempts` 包含首次尝试。计算 `ms = min(max_delay_ms, initial_delay_ms × backoff_factor^(attempt−1))`。启用抖动时，在 `[0, ms]` 内使用整数 Full Jitter。启用 `respect_retry_after` 时，将 `Retry-After`（来自 HTTP 响应头或 Responses WS `error` 帧的 `headers`）作为下限，并以上限 `max_delay_ms` 封顶。如果该等待时间超过剩余尝试次数 × `max_delay_ms`，则按预算耗尽处理，立即停止，并在错误原因前注明等待时间，如 `http 429, retry after 46m18s: rate limited`。若软超时已到，本轮仍以 `timeout` 结束。触发 WS 回退到 SSE 或需要完整重发的失败仍会重试。只接受整数秒或 IMF-fixdate 格式的日期，如 `Sun, 06 Nov 1994 08:49:37 GMT`。保持 `.working`，在编辑器上方显示尝试次数、原因和倒计时。取消或 `/retry off` 立即结束等待。
- 即使 Bash 正在运行，也有一个专用任务处理 WS 读写。每 `25 s` 发送 Ping，收到 Ping 时回复 Pong，并在报告断连前尝试刷新 Close 回复。空闲套接字上收到未预期的文本帧时，将链路按可重试断连退役，不永久阻塞下一次请求。

<a id="33-bash-execution-hanu_exec"></a>
## 3.3 Bash 执行（`hanu_exec`）

`(base_env, ShellSnapshot, CommandSpec) -> (ToolExecResult, ?NextShellSnapshot)`

要求 `command` 为字符串。可选字段为正整数 `timeout_s`、字符串 `cwd` 和字符串 `description`（主动语态，5–10 个词）。拒绝非字符串 description。绝不执行 description。[§6.1](6-invariants.md#61-resource-limits) 规定超时、快照和输出上限。

<a id="shell-transaction"></a>
### Shell 事务

1. 从 `base_env` 移除顶层网关和所有命名服务商的密钥变量、worker 密钥来源变量、`HANU_WORKER_KEY`、`HANU_API_KEY_ENV`、`HANU_EXTRA_HEADERS`、`HANU_CONTEXT_FILE`、`HANU_TODO_FILE`、`HANU_NOTE_FILE`、`HANU_TASK_*`、`HANU_AGENT_*`、`HANU_MAX_*`、`HANU_TIMEOUT` 和 `HANU_HARD_LIMITS`。计算指纹前，同时移除默认和配置的 AA 密钥变量。Bash 从不接收这些变量。
2. 每次调用合并 `base_env` 与 `snapshot.env_delta`，排除上述名称和 `GPG_TTY`（pinentry 据此打开终端）。保留 `SSH_AUTH_SOCK` 等代理套接字。只在前台调用中添加宿主上下文、任务、待办和交接说明路径。只有父进程使用顶层网关且已配置 worker 密钥时，前台和后台调用才会获得 `HANU_API_KEY_ENV=HANU_WORKER_KEY`、`HANU_WORKER_KEY` 中的 worker 密钥、`HANU_BASE_URL` 中的实际基础 URL 和 `HANU_MODEL` 中的模型全名。若父进程使用命名服务商且 worker 密钥非空，则只传递 `HANU_AGENT_WORKER_KEY_WITHHELD=1`，以便子进程说明未收到密钥的原因。

   提示词要求模型执行 `hanu`。若本次调用的 PATH 中除链接目录外没有可执行的 `hanu`，则在会话目录中创建指向当前执行文件的链接 `bin/hanu`，并将该目录加到 PATH 最后一项之前。L3 在启动时解析一次执行文件路径并向下传递。恢复会话后执行文件可能改变，因此每次这样调用时都检查链接。若未设置 PATH 或无法创建链接，Bash 照常执行，只是找不到 `hanu`。提示词、`base_env` 和指纹均不变。从 Bash 启动的 `hanu` 会在启动 PATH 中继承该目录，因此在其他环境恢复它的会话时，可能显示环境已变更的提示。
3. `spawn` 在 Linux 上使用 `fork` 和 `execve`，在 macOS 上使用 `posix_spawn`。它以 `chdir(effective_cwd)`、`setsid` 和 `stdin = /dev/null` 运行 `bash -c`。Bash 只继承输出管道和捕获文件。Linux 5.11 之前的内核还会传递 Hanu 自身继承的文件。使用非登录 shell 可防止 `bash -lc` 覆盖 `.venv` 的 `PATH`。显式 `cwd` 仅作用于一次调用。

   Bash 在独立会话中运行，没有控制终端。打开 `/dev/tty` 会立即失败，因此依赖它的密码提示既不会覆盖 TUI，也不会等待按键。Bash 的 PID 同时是进程组 ID，供超时、取消和转入后台时使用。这不是沙箱：命令仍可按设备路径打开终端，密钥代理或图形化 askpass 仍可应答。

   若子进程未创建，该调用记为失败结果并写明原因，本轮继续。`CommandTooLong` 给出命令大小和系统上限：Linux 上单个参数最多 32 页（页大小为 4 KiB 时即 128 KiB），macOS 上参数和环境变量合计最多 1 MiB。`CwdTooLong` 表示路径或其中某一级名称过长。
4. 用绝对路径静默探测 `env -0`。若不支持，在执行命令前以 `126` 退出。否则安装 `EXIT` trap，将 `pwd -P` 和 `env -0` 的结果写入私有文件描述符，与命令输出分开。安装此 trap 后，Bash 3.2 可能在变量展开出错并终止时误报成功。在 Bash 4 之前的版本中，若启用了 `errexit` 且 `BASH_COMMAND` 显示的命令不是 `exit`、`\exit`、`builtin exit` 或 `command exit`，包装脚本会将退出码 `0` 改为 `1`。`eval` 返回后，包装脚本自身用 `builtin exit` 退出。
5. 过滤私有密钥和瞬态变量（`PWD`、`SHLVL`、`GPG_TTY`、`HANU_*`、`HC_*`、`REX_*`）以形成 `env_delta`。在此之前，无论本次调用是否加入过，都从 PATH 中移除会话的链接目录，不改动其他内容：以其他变量名导出的 PATH 副本仍保留该目录。该目录既不在最前也不在最后，因此 `${PATH%:*}` 和 `${PATH#*:}` 删除的正是用户要删的那一项。按位置一次删除多项时，该目录可能被算作其中一项，结果会多保留一项。若 PATH 只有一项，该目录排在最后，`${PATH#*:}` 会保存空的 PATH。局部变量和函数不持久化。只在正常退出时提交有效捕获，即使退出码非零。超时、取消或缺少捕获时保留上一份快照。若命令覆盖 trap 或调用 `exec`，绝不尝试第二次捕获。若命令已执行且 Bash 正常退出，但未能获取有效快照，Hanu 在工具结果中追加一行，说明工作目录和环境变量的更改未保存。

<a id="output-capture"></a>
### 输出采集

每次启动 Bash 都将 `stdout` 和 `stderr` 接到同一条管道。启动后父进程关闭写端，按管道中的字节顺序读取。Shell 状态另行传递。

**转入后台。** 在两次读取之间暂停，此时已读 N 字节。刷新并核验已固定的溢出文件，在同一文件系统内将它重命名到 `artifacts/bg/`，保留打开的描述符，不复制日志。未溢出时，从 sink 写入 `[0,N)` 的原始字节，不使用预览文本。只计入额度允许的前缀，截掉溢出文件中的超额部分并记录截断位置。发布前预留一个归档线程，复用新登记的 watch 所用的归档逻辑。若无法启动归档线程，Bash 继续在前台运行。发布后，归档线程从 N 处继续读取，归档失败后仍读完管道。原监督线程等待任务的唤醒事件。即使处于空闲退避期，有输出、收到取消请求或关闭会话时也会立即唤醒。

**新登记的 watch。** 每项任务冻结登记它的 Bash 调用之前的有效环境，以及该调用的有效 `cwd`。每项任务有独立的 PGID、超时、取消标志和快照。任务不接收前台宿主路径或父凭据，不捕获导出变量，也不改变主 shell 或 OSC 状态。从字节 0 开始独占归档（目录 `0700`，文件 `0600`）。每个任务由父进程中的一个专用线程读管道、写归档。每次读取前，取 `16 KiB`、单任务余量和总余量中的最小值，用原子比较交换操作预留这部分空间。共享计数器包含预留量。读写后只计实际写入的字节，短写时也退回未用的部分。没有输出时不预留空间。

余量为零时，立即改为只读不存，不等待其他任务，也不恢复写入。恰好写满后读到 EOF，归档仍然完整。丢弃第一个字节时，记下 `archive_max` 或 `archive_total` 和字节偏移量，设置 `log_incomplete`。交接后不得先超限写入再截短文件，也不因输出过多而终止子进程。读取后丢弃仍会消耗 CPU。

刷新缓冲区并同步文件后，核对路径是否仍指向已打开的文件，检查大小，再关闭文件。I/O 错误与触及上限分开记录。路径或大小不符时，不返回归档路径。

Linux 后台 Bash 在运行命令前尝试将 `oom_score_adj` 设为当前值与 500 中较大者。所有后代进程（包括守护进程）都会继承此值。读写失败不影响启动。进程若收到 `SIGKILL`，结果记录信号 9，不推断原因。

**前台输出。** `exec/sink.zig` 读取合并后的输出。达到任一溢出阈值时，刷新之前的字节，并将后续原始字节流式写入 `artifacts/<epoch>-<sha256(call_id)>.log`。绝不把模型 ID 用作路径组成部分。最多保存 `background.archive_max` 字节。丢弃第一个字节时，设置 `log_incomplete`，并在工具结果中报告 `cut archive_max` 和字节偏移量。写入失败时同样设置 `log_incomplete`，并停止归档。只要归档不完整，就用 `saved_bytes` 记录已写入的字节数，包括部分写入。继续读取管道，更新预览和尾部输出。交接到后台后才计入后台任务的归档总量。

对两类归档，写入失败时继续排空并设置 `log_incomplete`。

仅在头尾之间缺少字节时插入带省略字节数的分隔符。只在模型头尾字符串和 UI 预览中替换无效 UTF-8（包括拆开的码点），以保持传输的 JSON 字符串合法。

<a id="34-mcp-over-stdio-hanu_mcp"></a>
## 3.4 通过 stdio 调用 MCP（`hanu_mcp`）

只有 L3 的 `hanu mcp` 命令使用此模块。`Command.list` 和 `Command.call` 每次都各自以用户身份在独立会话中启动一个服务，没有控制终端，也没有沙箱。在 `/` 下不经过 shell 直接执行程序。找不到可执行文件时，Linux 和 macOS 都返回 `SpawnFailed`。只传递 `PATH`、`HOME` 和显式绑定。每行交换一条 UTF-8 JSON-RPC 2.0 消息。服务在握手完成前未作应答即退出时，报告其退出码或信号。

stderr 经单独的管道持续读取，从不等待，内存中只保留末尾部分。仅当握手失败且 Hanu 自身的 stderr 是终端时，才在错误下方显示其中最后至多 5 行。该服务 `env` 绑定的值替换为 `[redacted]`，因上限而截断的首行丢弃，控制字符转义。其他情况一律丢弃，因此模型通过 Bash 运行 `hanu mcp` 时看不到这些内容。

- 发送带 `2026-07-28` 元数据的 `server/discover`。收到非新版专用 RPC 错误时，向同一子进程发送一次 `initialize`。若 `3 s` 后仍在等待，先处理已缓冲的行，再发送 `initialize`，并保留发现请求。随时响应 `ping`。以先到的有效结果为准，即使发现结果迟到。新版错误 `-32020` 至 `-32022` 终止协商。
- 要求服务声明工具能力。协商结果为 `2025-03-26`、`2025-06-18` 或 `2025-11-25` 时，先发送 `notifications/initialized` 再使用工具。
- 跟随不透明游标（包括 `""`），直到字段缺失或为 null。跳过名称不符合 `[A-Za-z0-9_.-]{1,128}` 的工具。这些工具计入列表上限，但绝不调用。拒绝可调用工具重名和不完整列表。保留输入 schema。
- 对调用，在启动前校验参数是一个 JSON 对象。保留带类型的内容块，并区分 `isError` 与 RPC 失败。六月版和十一月版增加资源链接和结构化对象。新版结果要求 `resultType: complete`，并允许任意结构化 JSON 值。绝不获取引用，也不执行服务端指令。
- 超时或取消时，尝试为未完成请求发送 `notifications/cancelled`，但绝不针对 `initialize`。关闭 stdin 后等待最多 `250 ms` 使其退出。若仍在运行，向进程组发送 SIGTERM，再最多等待 `500 ms`。服务退出或宽限期结束时，立即向进程组发送 SIGKILL，再回收服务。这样可在进程组 ID 复用前终止剩余后代进程。
