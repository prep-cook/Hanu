<a id="6-limits-and-invariants"></a>
# 6. 上限与不变量

<a id="61-resource-limits"></a>
## 6.1 资源上限

| 模块 | 资源 | 上界 | 边界行为 |
|---|---|---|---|
| L0 `feedback` | 批末 `cwd`（含前导空格）/ 拒绝诊断正文 | 各 `256 B` | 转义后的路径超限时使用 `cwd=?`。诊断回退为短错误码。 |
| L2 `engine` | 邮箱 / Steering | `256` 个事件 / `16` 条消息 | 丢弃预览以预留空间给控制和 worker 退出事件。满时拒绝 Steering 并给出通知。 |
| Worker ledger | 每次父进程扫描的报告数 / 文件大小 | `256` / `4 KiB` | 读取普通文件，不跟随符号链接。无效、超大或不可读报告使合计未知。扫描溢出时发出警告，并在 limit 事件和交接记录中设置 `ledger_truncated:true`。软限制使用小计。硬限制将其视为未知。 |
| L3 无界面 JSON | stdin 行 / 待处理 FIFO | 每行 `256 KiB`，解码后的用户文本 `64 KiB` / `16` 行加一行前瞻 | 用诊断拒绝超大输入。满时暂存下一条非取消行，不丢弃。 |
| L3 `config` | 凭据文件 / 密钥 | `128 KiB` / `1` 至 `8192` 个可见 ASCII 字节 | 超限时拒绝读写。诊断信息不含密钥。 |
| L3 启动 | 暂存的日志 | `16` 行，每行 `4224 B` | 可完整显示 `4096 B` 的 HTTP 目标地址。记录丢弃的行数。 |
| L3 heartbeat | 静默间隔 / 行 | `1 s`–`1 h` / `256 B` | 跳过陈旧轮次、忙锁、已缓冲输出或失败的零时长 `POLLOUT` 检查。只做一次原始写入，不重试，也不改变描述符模式。 |
| 无界面交接 | 命令 / 路径 / Git 探测 / 交接说明 | 最近 200 / 200 / 各 64 KiB 和 2 s / 32 KiB | 报告 `commands_omitted` 和 `truncated`。按 UTF-8 边界截断交接说明并追加 `[truncated]`。 |
| L2 auto-wake | 每人类周期的逻辑请求数，不受运行上限影响 | 6 个请求、1 个合并提示 | 第 6 次请求可以闭合已授权的工具。达到上限时，拒绝新的自动 `watch`。对没有跟进的批次，清除 WS 前缀并在下一次人类轮次重放。 |
| **L2 后台槽** | 各层均校验 32 位索引和计数 | 65,536 个槽（0–65,535），无等待队列。未分配的槽占 0 字节，空槽索引各占 4 字节，不含分配器余量。 | 预留、运行中、取消中、已就绪或已收集但未结算的任务各计一次。撤销预留立即释放槽。系统进程数或文件描述符上限可能使启动提前失败，结果中注明原因。 |
| **L1 任务交接** | 命令 / 操作数 / 暂存 | UTF-8 命令最多 4,096 字节，必填 `--timeout-s`（1–86400 秒）。注册和取消合计每次调用最多 16 项，每批最多 64 项。暂存上限 `64 KiB`。 | `state.json` 的外层结构占用最多 256 字节，每槽最多 320 字节（含归档进度），共最多 20,971,776 字节。发布前拒绝超限操作。 |
| **后台策略** | 同时占用的槽数 / 启动时预留的描述符 | `background.max_tasks` 默认 `0`，结构上限 65,536 / 64 个描述符 | 按占用数而非最大槽号检查暂存、预留和发布。超限立即返回 `max_tasks`，注明配置值或结构上限。调低上限不影响已有记录。 |
| **L1 后台启动** | 描述符峰值 / 通知索引 | Linux 6 个，macOS 4 个 / 启动项 384 字节，结果项 1,024 字节 | 归档目录在启动前关闭。峰值包括归档、空设备、一条输出管道和 Linux 的错误管道。 |
| **L1 后台存储** | `meta.json` / 闭合投影 / 日志记录 | `40 MiB`（空待结算列表时最多 8 MiB，每项含分隔符最多 512 字节）/ `8 MiB`（每个待结算 ID 预留 82 字节）/ `64 MiB`（每个终态节点含分隔符按 962 字节计算，满载时共 60.125 MiB） | 取消和确认时也检查元数据的两项上限。为日志外层结构留出空间，写入前拒绝超限操作。 |
| L2 `engine` | 轮次扫描 / 邮箱回执 | 一个采集 worker 和一份自有结果 | 若首次派发工具或闭合时基线仍在运行，报告 `scan incomplete`。进入下一轮或导航前，在原 head 取消未完成工作。复用前回收，退出时在输出后排空。 |
| L1 `exec/turn_diff` | 每个端点 / Git stdout / 脏路径 / 脏数据 | awake 时钟 `2 s` / 每条命令 `64 KiB` / `1,024` / `16 MiB` | 拒绝不完整状态。超时、路径或字节超限、Git 错误和竞争使快照不可用。每批最多对 512 个临时文件计算哈希。 |
| L1 `exec/turn_diff` | 文件大小 / 补丁 / 补丁合计 / 列表 | 每侧 `1 MiB` / `64 KiB` / `256 KiB` / `200` 个文件。原始元数据和编码后的元数据各限 `64 KiB`。 | 对超大脏文件比较大小、修改时间和可执行位。将变化标为 `unknown`。省略大文件或二进制文件的内容。补丁溢出时保留计数，列表溢出时只保留完整条目。 |
| L1 `exec/sink` | 前台缓冲区，非进程 RSS | 固定 `48 KiB` = `4 KiB` head + `12 KiB` tail + `32 KiB` 预览环 | 超过 `16 KiB` 或 `200` 行时尝试归档原始字节。邮箱的 UTF-8 预览副本另计。 |
| L1 `exec/archive` | 每个任务一个写线程 | 读取缓冲区 `16 KiB`。单任务默认上限 `5 GiB`，所有运行中任务合计默认上限 `20 GiB`。 | 计入预留空间和已保存字节，不计历史文件。 |
| L1 `exec/bash` | 超时 / 候选 `env_delta` | 默认 `120 s`，最大 `86400 s` / `64 KiB`、`512` 项 | 超时或取消时：`SIGTERM(-pgid) -> 2s -> SIGKILL(-pgid) -> waitpid`。溢出 delta 整份丢弃，并保留上一份快照。 |
| L3 `mcp` | 格式化 stdout | `4 MiB` | 先缓冲再打印。拒绝溢出，不输出残缺 JSON。SIGINT 和 SIGTERM 触发清理。 |
| L3 config | `mcp_servers` | 每个配置文件 `64 KiB`，`16` 个服务 | 要求名称唯一并匹配 `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`。在联系服务前拒绝无效定义。 |
| L1 `mcp` | 参数 / 单行 / 命令 stdout / 嵌套 / 列表 | `64 KiB` / `1 MiB` / `4 MiB` / `128` 层 / `32` 页和 `256` 个工具 | 拒绝溢出、无效 UTF-8 和格式错误的 base64。绝不截断 JSON。 |
| MCP | 单调期限 | `ls` 和 `show` 为 `30 s`，`call` 为 `60 s` | 各服务共享一个期限，包括启动和协商。进展绝不延长它。[取消并回收](3-dataplanes.md#34-mcp-over-stdio-hanu_mcp)。 |
| L1 `provider` | 错误消息 | 转义控制字符后最多 `200 B` | JSON 响应只取 `error.message`，非 JSON 响应只取首行。处理 HTTP、SSE 和 WebSocket 错误时，先将请求使用的密钥（来自环境变量或凭据文件）和非空的额外请求头值替换为 `[redacted]`，再转义、截断。截断时保留完整的 UTF-8 字符、转义序列和脱敏标记。不得附加请求内容或请求头。 |
| L1 `provider` | Bash `description` | `160 B` | 将连续控制字符和空白合并为一个空格。去掉首尾空白并在 UTF-8 边界截断。省略空 description。 |
| L1 `provider` | 提供方流 | 每行 SSE 和每个事件 payload `1 MiB`；每条流的 payload 共 `16 MiB`；`1,024` 个输出项。Kimi 的请求最多允许输出 `16,384` 个 token。Messages 使用模型的 `max_tokens` 设置，未设置时上限为 `16,384`。Messages 每个块最多嵌套 128 层。 | 溢出是协议错误。payload 大小计入 SSE `data` 字段之间的 LF 分隔符。 |
| L1 `provider` | 重试 | `max_attempts <= 64`，`max_delay_ms <= 300000` | 回退和退避见[§3.2](3-dataplanes.md#retries-and-io)。 |
| L1 `store` | 草稿和最终闭合投影 | `8 MiB` | 超大草稿在 `.rejected` 中只保留有界读取前缀。回滚见[§2.2](2-model.md#22-closed-history)。 |
| L3 `config` | Skills 索引（不是扫描时间） | `64` 条 / 每条 `160` 个码点 | 排序去重。`hanu skill list` 对截断发出警告。 |

<a id="62-recovery-and-side-effects"></a>
## 6.2 恢复与副作用

<a id="unknown-effects"></a>
### 未知副作用

崩溃后存在未决前台 intent 或无主的 `pending_bg` 表示 `EffectsUnknown`。阻止发送、换 head 和重新运行。绝不从 staging、未发布行、PID 或日志推断已完成。`start` 报告 `unknown_effects` / `unknown_bg` 和 `auto_rerun:false`。
- `unknown_bg` 列出所有无主的待结算 ID。受阻轮次报告 `effects_unknown:true`，若为最后一轮则退出 `4`。有未决操作或结果未知时，`--fork` 拒绝复制，即使原会话还在运行。

在使用 `/ack-effects` 前核实外部进程和工作区。确认会清除两类不确定性、推进 epoch、保留 `head` 且不撤销任何内容。绝不重复结算已发布结果。

<a id="process-and-persistence-boundaries"></a>
### 进程与持久化边界

- 启动时将 `RLIMIT_NOFILE` 软上限提高到硬上限，不改变硬上限。Bash 子进程继承新的软上限。若内核拒绝，查找允许的最高值，重新读取并报告实际值。后台任务共用会话目录，依次检查描述符、打开归档并启动 Bash。若无法确定余量，或启动峰值后不足 64 个空闲描述符，任务不启动，已发布的 ID 以 `spawn_failed` 结算，`cause` 为 `fd_headroom`。诊断列出上限、用量、需求和预留数。前台和后台都用 `std.process.spawn` 启动 Bash。若启动失败，任务以 `spawn_failed` 结算，`cause` 记录 Zig 错误名（如 `SystemResources`），没有退出码。Hanu 不重试，也不中断其他任务。
- 只有父进程写归档。读管道或写磁盘时不持有邮箱锁，也不等待其他任务释放空间。
- V0 允许自主后台守护进程。若子进程显式脱离 PGID（例如通过 `setsid`），只回收仍在组内的后代，绝不回收无关的宿主机进程。
- 只回退 `EventTree`、`working/context.jsonl`、`ShellSnapshot` 和 WS 链。在选择器中警告 Git 和工作区文件保持不变。
- `cook-router` 重启或 `store: false` 缓存驱逐不能清除本地 `WorkingSnapshot` 或 `blobs/`。[全量重放](3-dataplanes.md#replay-and-segment-boundaries)要求有效的私有引用。
- 硬运行上限不允许额外的模型轮次。最后一次尝试可能在用量到达前就已超过上限。上限是尽力而为的，无法防篡改。严格预算必须在网关执行。
- 如果网关返回的模型目录字符串包含请求密钥或非空的额外请求头值，Hanu 拒绝这次响应，不缓存也不显示。向 Artificial Analysis 发请求时，只用对应的环境变量密钥，不发送网关的额外请求头。
- Hanu 从 Bash 环境及其快照中排除网关和 worker 的密钥来源变量以及 `HANU_EXTRA_HEADERS`。worker 密钥不能与父进程实际使用的密钥相同，即使父进程使用的是已保存的密钥。嵌套的 worker 只用环境变量中的密钥，不再向下传递。以同一用户身份运行的 Bash 和 MCP 程序仍可读取明文凭据文件。
- 若用户设置了 worker 密钥，每条 Bash 命令都能读取它。环境变量过滤不是沙箱。Bash 子进程仍可在 Linux 通过 `/proc/<pid>/environ`、在 macOS 通过 `ps` 读取父进程环境。若模型把 worker 密钥复制到另一个导出变量，会话会将其记录在 `env_delta`。
- 绝不重试丢失的 `tools/call` 回复。在命令诊断中标记 `effects_unknown`。在 stderr 按服务、方法和数字错误码报告 RPC 错误，绝不报告对端的消息或数据。
- 预留描述符不能保证启动成功。只结算失败的任务。若进程已经启动但缺少终态证据，则保留 `EffectsUnknown`。

| # | 故障 | 规则 |
|---|---|---|
| 12 | 终端停在原始模式或备用屏幕 | 退出、收到 SIGTERM 或 SIGHUP、按 `Ctrl+Z` 挂起，以及 `/resume` 重启前，都使用同一个[收尾函数](5.2-tui.md#terminal-lifecycle)。先收尾，再等待 worker 和后台槽结束。收尾忽略写入错误，不重复恢复行规程。发生 panic 时，vaxis 尽力重置基本模式。收到 SIGKILL 或终端已断开时，不保证恢复。 |
