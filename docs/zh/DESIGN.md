[English](../en/DESIGN.md) | **简体中文**

# Hanu 架构设计文档（V2 · 分层同构收敛版）

> **定位**：结合 [FreeHand](https://github.com/microsoft/FreeHand) 的极简高自主权模型契约、[The Harness Playbook](https://stencil.so/blog/harness-playbook) 的统一状态树与确定性对账、以及 [`daeuniverse/honk`](https://github.com/daeuniverse/honk) 的严格单向分层同构纪律，用 **Zig `0.17.x` + `libvaxis`** 构建轻量、低延迟、高信息密度且原生适配 **`herdr-core` (`hc`)** 的 Agent Harness（支持 Linux 与 macOS）。

---

## 0. 项目哲学、功能准入门槛与反膨胀红线

Hanu 保留 FreeHand 的灵魂，并补齐三个维度：

- **对模型极简**：Shell、Memory、Meter，尽可能少的宿主干预。
- **对人类友好**：舒服的 TUI、高信息密度、清晰的执行过程、随时可以介入。
- **对系统严谨**：可靠的持久化、恢复、重试、取消和副作用管理。

> **模型拥有决策权，用户拥有控制权，宿主负责事实的可靠性。**

**功能准入门槛（新增任何特性前必问三题，三否即拒）：**

1. 这是模型自己无法解决的问题吗？
2. 这是人类理解或控制 Agent 所必需的吗？
3. 这是宿主为了保证正确性必须承担的责任吗？

**架构裁决序与工程红线：**

1. **实证热路径性能豁免（唯一例外） > 同构合一（默认最高） > 函数式核心 / 指令式外壳**。
2. **零 Wire 倒灌 & 零反向依赖**：API 字段（`previous_response_id`、`prompt_cache_key`、`encrypted_content`、`reasoning_content`）、HTTP/WS 细节、`libvaxis` 类型与终端转义符严禁渗入 L0/L2 控制核心；编译期由 `build.zig` 模块 DAG 强制锁死。
3. **零假抽象 & 零伪双模**：不写 1-impl 转发壳（如包装 `libvaxis` 的自定义 `Canvas`）、不造偶发模式开关（如 `inline|alt` 双布局引擎）、不暴露内部队列/缓冲大小为配置项、不往生产代码塞 `*_with` 测试钩子、零全局可变状态。
4. **旁路不阻塞主流程**：链路任务负责 WS 保活。读取方跟不上时，Hanu 可以丢弃 Bash 实时预览和 headless 心跳。
5. **V0 Non-Goals（首版自由）**：无命令审批弹窗、无沙箱拦截笼、无 20 个特化工具、无黑盒自动压缩、无嵌入式脚本 VM。

---

## 1. L0–L3 严格分层同构架构（由 `build.zig` 编译期锁定）

收敛为 **4 层**（对齐 `honk` 的 `IR → Dataplane → Control → Frontend/App` 四平面；L1 数据面只收窄 Option struct，**零依赖 `config`**）：

```mermaid
graph TB
    subgraph L3["L3 · app & frontend (装配 · 配置 · 同构前端 · 终端协议)"]
        MAIN["main.zig · cli.zig · config\nCLI / 配置合并 / 模型目录 / Skills 扫描 / DI 装配"]
        TUI["tui (直接使用 libvaxis)\n内联区域 · 单元 · 活动区 · 输入框 · 底栏"]
        HEAD["headless\n纯文本 / JSONL 事件流前端"]
        TP["term_proto\n纯函数 OSC 7501 / 7 / 2 / 8 / 52"]
    end

    subgraph L2["L2 · runtime (唯一核心控制面)"]
        ENG["hanu_runtime (engine.zig · queue.zig · background.zig)\n单线程状态机 · 单一 EventQueue · Epoch Fencing\n换头对账 reconcileTo() · Steering · 后台槽与自动唤醒"]
    end

    subgraph L1["L1 · dataplane (四个相互独立的 I/O 数据面)"]
        STR["hanu_store\nsession.jsonl · meta.json · 单内容寻址 blobs · working/context.jsonl · handoff"]
        PROV["hanu_provider\nResponses 与 Chat Completions 编解码器 · 重试策略\nWS 帧载体 / SSE 帧载体 · 模型目录观测"]
        EXEC["hanu_exec\n真 bash -c + ShellSnapshot 事务 · PGID\n48 KiB Head+Tail+Preview · 原始字节归档"]
        MCP["hanu_mcp\nJSON-RPC 2.0 · stdio · tools/list · tools/call"]
    end

    subgraph L0["L0 · model (零 I/O 纯领域内核)"]
        MOD["hanu_model\nEventTree · WorkingContext 纯物化/校验\nShellSnapshot · ProgramStatus · MeterSnapshot · Prompt · Task"]
    end

    MAIN --> PROV
    MAIN --> MCP
    MAIN --> TUI
    MAIN --> HEAD
    MAIN --> ENG
    TUI --> ENG
    TUI --> TP
    TUI --> MOD
    HEAD --> ENG
    HEAD --> TP
    HEAD --> MOD
    TP --> MOD

    ENG --> STR
    ENG --> PROV
    ENG --> EXEC
    ENG --> MOD

    STR --> MOD
    PROV --> MOD
    EXEC --> MOD
```

| 层 | 模块 | `honk` 类比 | 唯一职责 | 允许依赖 | 禁令（编译期/审查红线） |
|---|---|---|---|---|---|
| **L0** | `hanu_model` | `honk-ebpf-common` + IR | 封闭 ADT、强类型 ID、`EventTree`（仅 6 种语义节点）、纯函数 `materialize`/`validate`、`ShellSnapshot`、`ProgramStatus`、`MeterSnapshot`、FreeHand ~200 词 Prompt | 仅 `std` | **零 I/O**、零 `std.Io`、零 OpenAI 字段（无 `response_id`/`segment_id`/`prompt_cache_key`）、零 `libvaxis`、零转义符 |
| **L1** | `hanu_store`<br>`hanu_provider`<br>`hanu_exec`<br>`hanu_mcp` | `honk-outbound` + `honk-nfqueue` + 持久化 | 四大**互相零依赖**的数据面：持久化与内容寻址 Blob；API 编解码、WS/SSE 分帧与重试策略；真 `bash -c` + `ShellSnapshot` 执行与有界输出采集；通过 stdio 调用 MCP 工具。全部仅接收窄 `Opts` 值结构。 | `L0` + `std`；`hanu_mcp` 仅依赖 `std` | 互相零依赖；**零依赖 `config`**；仅 store 管理持久树，provider/exec/mcp 不直接改树 |
| **L2** | `hanu_runtime` | `honk-core` 控制面 + 代际注册表 | 唯一控制决策者：单一有界 `EventQueue`、**Epoch Fencing**、内联 `reconcileTo()` 对账、Steering 队列、后台槽与自动唤醒、权威派生 `ProgramStatus` 与同步前端观察者分发。 | `L0` + `L1` | **零 `libvaxis` 依赖**、零转义符、不持第二套事件队列 |
| **L3** | `hanu_app`<br>(`config` / `term_proto` / `tui` / `headless` / `main`) | `honk-config` + `observe` + UI/CLI 入口 | 分层配置加载、模型目录与 Skills 扫描、纯函数 OSC 7501/7/2/52 编码与 OSC 8 目标校验、直接使用 `libvaxis` 的偏 `omp` TUI、Headless 前端、DI 装配。 | `L0`–`L2`（仅 `tui` 依赖 `libvaxis`） | 不直接发网络请求或起业务子进程、不改写 `EventTree`、不包装假 `libvaxis` 转发壳 |

### 1.1 五大同构合一与唯一实证性能豁免

- **五大同构合一**：
  1. **WS 与 HTTP SSE**：Responses 在两种传输方式下共用 `provider/codec.zig`。Chat Completions 使用独立的 SSE 编解码器 `provider/chat.zig`。两者共用 `provider/common.zig` 处理历史、校验 Bash 调用并统一结果格式。重试策略由 `provider/segment.zig` 定义。
  2. **TUI 与 Headless**：共享同一 `L2.Runtime` 与同一 `L3.term_proto`（OSC 7501/7/2），内核零 `if (is_tui)` 分叉。
  3. **推进 / `ContextEdit` / `/rewind` / `--resume` / WS 重放**：全部收敛为 L0 单一纯函数 `materialize(tree, head)`。
  4. **模型 `[meter ...]` 与 TUI 底栏、`/context`**：同一 `L0.Budget` 的两个纯渲染视图，累计用量来自 `MeterSnapshot`。
  5. **内容寻址存储**：`ContextEdit` 快照与 provider `opaque_blobs` 共用 L1 单一 `blobs/<sha256>` 存储；TUI 实时流与模型截断结果共用 L1 单一 `exec/sink.zig`。
- **唯一预挂牌的性能豁免位**：
  - **`L1 exec/sink.zig`（`KEEP(性能豁免)`）**：采集器的 payload 固定为 `48 KiB`（`4 KiB` head + `12 KiB` tail + `32 KiB` preview 环）。两个管道直接读入环；超过 `16 KiB` 或 `200` 行走同一条溢出归档路径（§3.3）。这不是单次调用或进程的总内存上限。
  - *(注：`L3 tui` 使用标准 Zig `frame_arena.reset(.retain_capacity)` 与简单的按宽缓存折行切片，属语言惯用写法，不构成破同构豁免。)*

---

## 2. L0：纯领域内核与分层真源模型（`hanu_model`）

### 2.1 纯净的不可变事件树（仅 6 种语义节点）

`src/model/types.zig` 定义 `EventNode { id, parent_id, kind, ts_ms }`。根节点没有父节点，其余节点各有一个父节点；持久分支是指向已提交边界的引用，不复制历史。链路重连、重试等待、屏幕重绘都不是事件树节点。

| `NodeKind` | 持久内容 |
|---|---|
| `session_init` | 初始 `ShellSnapshot`、启动环境中稳定变量的指纹、模型名和系统提示哈希 |
| `user_message` | 文本以及来源 `prompt` 或 `steer` |
| `model_turn` | `model`（请求中指定、用于计费的模型）、回答、公开的推理摘要、工具调用、提供方私有重放 blob 的哈希、usage、`completed` / `incomplete` |
| `tool_exec` | `call_id`、命令、可选的 `description`、实际 cwd、退出/超时/取消状态、头尾文本、字节数、归档路径/完整性、耗时、可选下一份 shell 快照 |
| `context_edit` | `prev_hash` 与新基线的 `snapshot_blob`（也是编辑后的哈希） |
| `background_result` | 宿主 ID、来源 head、分支 SHA-256、终态/退出码、耗时、观察/保存字节、可空相对归档及完整性；不含命令、输出或 shell |

`ShellSnapshot` 只含 cwd 和相对启动环境的导出变量差异（设值或取消）。`ProgramStatus` **只有五种**：`.idle`、`.working`、`.done`、`.blocked`、`.@"error"`。`term_proto.clear` 是 L3 退出时发送的 OSC 动作，不是第六种状态，也不是 `/clear` 命令。

### 2.2 分层上下文：闭合历史物化不变量（修复开放 `call_id` 竞态）

`begin` 从已提交的 head 物化一次闭合历史，而不是读回可编辑文件。执行期间 `working/context.jsonl` 指向本代草稿，Bash 可经 `$HANU_CONTEXT_FILE` 编辑；尚未返回的工具结果不在基线里。示例（每行独立 JSON）：

```jsonl
{"kind":"user","text":"检查分段代码"}
{"kind":"assistant","tool_calls":[{"call_id":"fc_01","name":"bash","args":{"command":"ls src/provider"}}]}
{"kind":"tool_output","call_id":"fc_01","output":"codec.zig …"}
{"kind":"note","text":"已核对编解码器；保留此摘要。"}
```

判别键是 `kind`，不是 `role` 或 `type`。`user`、`note` 要有 `text`。`note` 可以闭合开放的 `user`，故 `user → note` 和 `note → user → note` 都合法；单独 `user` 到 EOF 仍然拒绝。**不能用 note 代替或分隔工具输出**：`assistant.tool_calls` 后须紧跟等量、同序、同 ID 的 `tool_output`。Responses 和 Chat 都把 `note` 重放为带 `[context note]` 前缀的 assistant 消息，不冒充用户输入。Chat 仅在有可用推理内容时发送 `reasoning_content`。缺少推理内容不影响重放笔记或编辑过的行。

闭合边界还可出现只读行 `{"kind":"background_result","id":"bg-41-2-1"}`。只准原样保留紧前投影中有序的引用子序列，不能新增、重复、跨分支借用、夹带字段、插入开放轮次或复活已删引用。删行不会删除事件和归档。恢复时每个编辑按父投影验证，不用未来节点授权过去。

1. 派发 Bash 前，Responses 必须通过 `response.completed` 校验，Chat 必须先收到有效的 `tool_calls` 结束原因，再收到 `[DONE]`。在此之前，参数已确认的调用只作预览。调用按序执行，启动前持久化 intent。
2. 通过原子替换写草稿。全部结果返回后，L0 校验草稿：行类型合法、调用 ID 唯一且不与本批冲突、输出逐项按序匹配、轮次闭合。assistant 行的 `opaque_ref`（单个）和 `opaque_refs`（多个）互斥；每个引用必须是祖先节点已授权的私有重放 blob 的**完整 SHA-256（64 个十六进制字符）**。
3. 在改动内存节点或追加日志**之前**，检查含本轮消息、模型和工具结果的最终投影。合法编辑作为同一批的首个 `context_edit`；发布后断开旧前缀。草稿不合法或追加后超 `8 MiB`，尽力将已读草稿存入 `working/context.jsonl.rejected`，恢复原基线，尝试在其上提交本轮；能放得下时把诊断附于最后一个工具结果。若原基线也放不下，保留旧 head，只结清能逐项核对的已返回结果；真实崩溃留下的未决 intent 仍是 `EffectsUnknown`。
4. Hanu 将提供方私有的重放数据存入 `blobs/<sha256>`。日志和投影都用 blob 内容的 SHA-256 引用它。哈希涵盖来源指纹，指纹由 API、规范化后的端点和请求指定的模型生成。Responses 保存密文。Chat 将推理文本**以明文存储在磁盘上**。Chat 的 blob 还保留 `null` 与空字符串的区别及原始参数字符串。Kimi 重放完整的 assistant 消息，即使没有工具调用也保留 `null` 正文。其他 Chat 配置仅在消息含工具调用时将缺失的正文发为 `null`，否则发送 `""`。恢复这些字段前，Chat 会核对 `profile`、投影中的文本和工具调用，以及上一条 assistant 消息的哈希。
5. 全量重放时，Hanu 保留每一行，但略去 API、端点或模型与当前请求不符的私有推理。切回原配置后，下次全量重放会重新发送原来的私有推理。未绑定来源的旧 blob 视为来自 Responses，只随 Responses 请求发送。可续传的 WS 请求跳过先前的 blob。
6. 若所选历史中的引用格式有误，或 blob 缺失、损坏，Hanu 在本地报错 `PrivateHistoryMismatch`，不发请求、不重试、不提交。请恢复原配置、回退到私有历史之前，或新建会话。

扫描在解析每行前计数（从 1 开始，末尾 LF 不另计）。拒稿只传错误码和按值位置，不带原文或 ID。例如 `UnclosedCalls at line 10; assistant@9 expects tool_output #1`、`OpenTurn at EOF after 1; open user@1`。仅可恢复的草稿读取或链接错误（`FileNotFound`、`NotRegular`、`NotLink`、`InvalidDraftLink`、`FileChanged`）标 `(read)`；其他系统 I/O 错误直接上抛，不转为拒稿。草稿超限为 `ContextTooLarge (draft)`，追加超限沿用 `ContextTooLarge`。批末 `[context edit rejected: …]` 与同步诊断共用格式；仅注解放不下时，从原始结果去注解重封，仍向人报告原因。

### 2.3 FreeHand 极简 Prompt 与双向 Meter

`model/prompt.zig` 在创建会话及每次请求时按 `start_dir`、`os`、`shell`、指令、Skills 索引的固定顺序构造首部。`start_dir` 是根 `session_init.initial_shell.cwd`，不是当前目录。`--resume` 沿用原根，不改旧 `prompt_hash`。版本或 Skills 变化仍可改变首部；首部稳定不保证上游缓存命中。唯一工具是 `bash(command, timeout_s?, cwd?, description?)`。

无论是否配置服务，Agent 和 Advisor 都在 Bash 段落后加入固定的一行：`Run hanu mcp ls in Bash to discover available MCP servers and tools.` 本次发布只改变一次前缀。增删服务不会改变提示词或 `bash` 工具模式，配置中的服务名也不会写入前缀。模型通过 Bash 运行 CLI（§5.1）发现工具。

启动或恢复 agent 会话时，Hanu 从 `start_dir` 向上读取首个普通文件 `AGENTS.md`，查找到最近含 `.git` 文件或目录的目录为止，否则到文件系统根目录为止。内容附在指令末尾、Skills 索引之前；超过 32 KiB 时在 UTF-8 字符边界截断，并加上截断标记。查找或读取失败、文件为空或内容不是有效的 UTF-8 时，不添加此段。若既有会话新增此段，恢复后的首次请求不会命中旧的提示词缓存前缀。Advisor 不读取 `AGENTS.md`。

仅当交互式 Advisor 使用的 API 支持后台结果时，宿主才在提示词中声明 `hanu task watch --timeout-s N -- 'ONE SHELL COMMAND'`、`hanu task ls`、`hanu task cancel ID`。它们是 Bash 内的暂存协议，不是新模型工具。后台通知、归档和工具输出都不是用户授权。

指令用一句话说明计划文件：`$HANU_TODO_FILE`（`working/todo.md`），每行一项，`- [x]` 已完成、`- [>]` 进行中、`- [ ]` 待办，由 Bash 像普通文件一样写入。每次 Bash 调用结算后宿主读取该文件，忽略格式不符的行，最多读 64 KiB、200 项，并在内存中记下每项状态变化的时间；文件内容不进入模型上下文。

每个新工具结果附加一行，例如：

```text
[meter last_in=80/200(cfg) last_cached=5 file=420/8388608 total=180/95/6 cost=? turn=2 elapsed=3s result=exit:0]
[meter last_in=80/200(cfg) last_cached=5 file=420/8388608 total=180/95/6 cost=$0.42/$0.50 turns=8/10 time=24m33s/30m result=exit:0]
[meter last_in=(pre-edit)/200(cfg) last_cached=? file=42/8388608 total=220/105/9 cost=? turn=3 elapsed=4s result=exit:7 cwd="/work"]
```

- `last_in` 是该次实测输入 / 配置容量。输入包含缓存读取和写入的 token，`last_cached` 只计同轮的读取量。`0*` 表示记录为零（上游可能未报）；`?` 表示未知。编辑获准时输入测自编辑前，标 `(pre-edit)`，不报旧命中。底栏不展示缓存明细；`/context` 和 headless 文本同口径，JSON 事件保留原数值或 null。
- 可选软预算只报告事实。配置后，`last_in` 紧跟 `soft=461000(130%)`；百分比取最近实测输入 × 100 / 软预算，整数截断、不封顶、不扣缓存、不用累计量。陈旧或未实测报 `soft=461000(?)`。`/context` 和 headless `[budget]` 显示 `soft 461000 (130%)`，陈旧时括号内为 `pre-edit (stale)`，未实测为 `?`。关闭时这些文本都省略软预算。`--json-events` 的 `budget.soft_budget` 始终是最终 token 数，关闭为 `0`。
- 软预算随当前配置投影，恢复与换头不沿用历史配置。只有新工具回执封入当时的软预算，旧回执原样重放；不改 `MeterSnapshot` 或日志的 `usage`。系统提示词只含静态图例。达到预算不会触发压缩、清理或阻断请求。
- 设置运行上限只替换对应的 `turn`、`cost`、`elapsed` 字段。分子统计整个进程，包括此前的 stdin 轮次。设置费用上限后，费用分子还计入 worker 上报的费用，不逐个列出 worker。`total` 仍按当前谱系统计。每次请求按最后一次上报的有效用量计费一次，即使响应不完整、请求失败、重试、取消、回退或提交失败。未报告用量时，若服务端返回拒绝状态、握手失败或请求未写完，则不计费；否则请求写完后没有用量，费用记为未知（`?`）。`~` 表示估算费用。
- 超时从 `Runtime.init` 完成配置和会话初始化后开始计时，包括等待下一轮 stdin 输入的时间。
- `file` 是**追加本批 user、assistant 和工具行之前**的闭合基线字节数 / 上限。接受编辑用新基线，回退从 raw 按旧基线重封。发布后人端 Budget 才含本批完整投影。
- `total` 是当前谱系累计的 `in/cached/out`。Hanu 按当前目录单价计算每个已完成响应的费用，各项相加后四舍五入到微美元。任一响应费用未知时，累计费用显示 `?`；已知为零时显示 `$0`。若任一响应未报告缓存读取量，则该响应按读取量为零计算，累计费用带 `~` 前缀。`turn` 按已完成模型轮次计，`elapsed` 从本次运行开始到该模型完成；同批多工具不重复累加。每条 `result` 分别取 `cancelled`、`timeout`、`exit:<code>` 或 `no_exit_code`。
- 从批前 `ShellSnapshot` 依次应用有效 `next_shell`。只有批末默认目录发生变化或本批接受编辑时，才在最后一条工具回执附 `cwd`。它不是命令的单次覆盖目录；非零正常退出可能提交，超时/取消不提交。回执路径为单行 JSON 字符串，不可表示时用 `cwd=?`，可用 `pwd -P` 核实。无工具不补发；旧回执作为数据原样重放，TUI 与 OSC 7/2 只取权威快照。

---

## 3. L1：四个独立的 I/O 数据面（`hanu_store` · `hanu_provider` · `hanu_exec` · `hanu_mcp`）

### 3.1 `hanu_store`：单内容寻址存储与崩溃一致落盘

从**启动项目目录的规范绝对路径**计算 SHA-256（64 个十六进制字符），不是 Git 分支或当前 Bash cwd。会话目录：`${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`。只接受绝对 `XDG_DATA_HOME`；缺失或相对时用绝对 `HOME` 的 `.local/share`，两者都不可用则不能持久化。请在原启动项目目录运行 `--resume` 和 `hanu session …`，或在最前面加 `-C DIR`：Hanu 先进入 `DIR`，再读取配置、提示词和会话。

```text
<sid>/
├── session.jsonl                  # 单写者；节点批次和可选的 turn_files 记录各带校验和
├── name                           # 可选显示名称，由 -n 在创建时写入一次
├── meta.json                      # 原子发布 head、分支表、epoch、context_hash、intents、pending_bg 和遥测
├── working/context.jsonl          # 闭合投影；执行期间可编辑本代 edit-<epoch>.jsonl
├── working/context.jsonl.rejected # 最近一次成功留证的拒稿内容
├── working/todo.md                # 模型的计划（$HANU_TODO_FILE），只有 TUI 读取
├── working/task-<epoch>-<call>-<nonce>/{state,staging}.json   # 临时交接，恢复时忽略
├── handoff/<nonce>-t<turn>.{json,md}  # 宿主按轮次导出的交接记录
├── handoff/<nonce>-note.md            # 模型为本次运行写的交接说明，可选
├── agents/<parent_run>/<child_run>.json  # 每个 worker 进程最近上报的用量
├── artifacts/bg/<epoch>-<sha256(id)>.log
├── blobs/<sha256>                 # 编辑基线和私有重放 blob 共用
└── artifacts/<epoch>-<sha256(call_id)>.log
```

清理已退役的 `edit-<epoch>.jsonl` 和写入 `working/context.jsonl.rejected` 留证均为 best-effort：不递归删除目录，失败不阻断发布或恢复，也不使已发布状态失效。`session.jsonl`、`meta.json`、`working/context.jsonl` 的写入和同步错误仍须上抛。

最后一个前台批次同步到磁盘、`meta.json` 发布会话头且运行时发出 `Report.published` 后，控制者为该轮追加并同步一条可选的 `turn_files` 记录。`head` 是会话节点 ID，不是 Git HEAD。只有这种记录允许 `nodes:[]`。`hash` 是紧凑 JSON 对象 `{"turn_files":{…}}` 的 SHA-256，以小写十六进制表示。节点批次仍只对节点数组计算哈希。

`turn_files` 包含 `head`、`state`、可为空的 `reason`、`truncated` 和 `files`。每项文件记录包含相对工作树根目录的 `path`、`status`（`A`、`M`、`D`、`T` 或 `unknown`）以及可为空的 `added`、`deleted`、`reason`。写入时按路径字节排序，不保存补丁。每条记录编码后最多 64 KiB，最多保留 200 项，只保留完整条目。列表不全时标记 `truncated`。没有变化时，`state` 为 `ok`，`truncated` 为 `false`，`files` 为空数组。`unavailable` 和 `not_git` 只说明原因。若追加前崩溃，该轮没有记录，不表示没有变化。会话读入日志时记下每条已校验记录的位置；`Session.turnFiles` 按 head 读回单条记录，只接受当初校验过的原始字节（以整行摘要比对），前端无需再扫描日志，记录内容仍留在磁盘上。

读取时校验哈希、大小、条数和路径严格递增顺序，并确认 `head` 是此前已发布的前台批次末尾。同一会话头不允许重复记录。文件记录不推进 `record_tip`，不新增批次边界，也不改变投影或用量。追加失败时，存储层将日志截回原长度并同步，修复失败则必须重新恢复会话。运行时发出警告，不重试命令，也不改变本轮结果。

启动环境指纹包含 `PATH` 和 `HOME`，不包含 `TERM`、`TMUX_PANE`、`WINDOWID`、`DISPLAY`、`SSH_TTY`、`SSH_CONNECTION`、`SSH_AUTH_SOCK`、`MOSH_*` 等与终端、窗格、窗口和连接有关的变量。恢复会话后，命令继承这些变量的当前值，除非 shell 环境增量中记录了对它们的修改。

每次新建或恢复会话时，Hanu 都在启动目录探测一次 Git。TUI 和 headless 模式都遵循这一规则，包括 `-c`、`--resume` 和 `/resume` 重新启动。`meta.json` 只保留最近一次启动的 `git_branch`（Git 分支短名）、`git_worktree`（工作树根目录的绝对路径）和 `git_common_dir`（同一仓库各工作树共用的 Git 目录的绝对路径）。

`git symbolic-ref` 在首次提交前也能读到分支名。HEAD 分离时，分支名为空，`git rev-parse` 仍能独立读取两个路径。这些命令共用 2 秒时限，每条命令最多读取 64 KiB 输出；到时限仍在执行的命令先收到 `SIGKILL` 再被回收，忽略 `SIGTERM` 的命令也无法拖住探测。查询失败时，Hanu 将对应字段留空，会话照常启动。开始新一轮或切换目录都不会更新这三个字段。

`hanu session list -c git_branch` 显示记录的 Git 分支。`hanu session show SID` 和 `hanu session export SID -f json` 输出全部三个字段。`branch` 列和 TUI 会话头、底栏中工作目录旁的分支名都指 `/branch` 选择的会话分支。

`meta.json` 的遥测字段是 `status`（状态标签）、`turn_count`、`usage`（含 `cost_microusd`）、`context_edits`、`cwd`；初始模型名在 `session_init`。恢复时先验证日志、已发布边界和环境指纹，再修复半行并按所选谱系重建投影和遥测。

Hanu 在提交时校验新增的私有重放 blob，在构建全量重放请求时校验所选历史引用的 blob（§2.2）。恢复会话时不读取这些 blob。即使有 blob 缺失或损坏，也可以恢复会话并回退到受影响的轮次之前。

注册批将最多四项 `pending_bg`（槽号、ID、来源 epoch/head/分支、超时、命令摘要、取消标记）和 head 一次发布，之后才启动。无活动 Guard 和前台 intent、head 已闭合时按槽批量提交纯结果，与移除对应 pending 同一发布点。普通提交不清后台。如果 `model_turn` 记录缺少 `model` 字段，日志就无法通过哈希校验。遇到 `RecordHashMismatch` 时，`--resume` 提示日志可能已损坏或由旧版 Hanu 写入，建议新建会话。

`hanu --resume SID --fork` 从原会话已发布的历史新建会话。`-c --fork` 选择本目录最新的完整会话，包括正在运行的会话，跳过尚未发布元数据的副本。两种方式都不写入原会话，也不锁定其日志。原会话有未决前台命令、`pending_bg` 或结果未知的操作时，Hanu 拒绝复制。请等操作结束，或在核实外部影响后到原会话执行 `/ack-effects`。

创建新目录前，Hanu 按恢复会话时的规则核对原会话的启动环境指纹。Hanu 以一次读取的 `meta.json` 为准，逐批校验并复制日志，直到包含 `record_tip` 的批次，即使当前 `head` 更早。复制时只在读取日志长度时短暂持有原会话目录的共享锁。写入方追加文件记录时持有该目录的独占锁，直到同步或回滚结束。该批次之后的完整文件记录也一并复制，遇到下一个节点批次、无法解析的行或先前确定的文件末尾就停止。没有 `record_tip` 时只复制到最后一个完整行。不复制残缺的尾行或 Git 临时文件。副本保留各分支的头、当前分支及其头、epoch、`context_hash`、`record_tip` 和 `unpublished`。不可变的 blob 优先用硬链接，不能链接时复制，再校验哈希。若基线没有单独存为 blob，则从历史重建。副本通过校验后才进入常规恢复流程。

Hanu 复制各分支引用的归档并核对大小。TUI 能打开这些副本，但 Hanu 不改写带校验和的日志。因此，模型在副本历史中看到的前台命令归档路径（`[archive: /abs/...]`）仍指向原会话的文件。删除原会话后，这些路径就会失效，即使归档副本还在。

Hanu 不复制 `working/` 下的文件，包括待办计划（`working/todo.md`）。恢复时根据所选历史重建 `working/context.jsonl`。副本保留历史用量，但运行限额只计入本次进程及其 worker 的用量。

复制、校验、恢复或前端启动失败时，Hanu 只删除本次新建的目录。错误信息包含原因和会话 ID。使用 `--json-events` 时只输出一条 `start_error`。启动成功后，即使某轮失败，仍可恢复副本。

新会话在 `meta.json` 中用 `fork: {"session":"SID"}` 记录来源。`hanu session show SID` 和 `hanu session export SID -f json` 的 `forked_from` 字段显示原会话 ID，以后恢复副本时仍保留该值。如果创建会话时未用 `--fork`，JSON 中的字段值为 `null`。副本有独立的 SID 和 `prompt_cache_key`。`-n` 和 `--session-id` 指定新会话的名称和 ID。Git 字段取自本次启动时的探测结果，不沿用原会话的值。原会话的 worker 属于原来那次运行，因此不复制 `agents/` 用量账本。

**两个会话修改的是同一批文件。** 指定 `-C DIR` 时，Hanu 分别从原工作目录和 `DIR` 向上查找最近的 `.git` 文件或目录。若原目录在 Git 工作树内，而两边的工作树根目录不同，Hanu 以 `2` 退出，不跨项目搜索。可用 `hanu session export SID -f md` 导出交接记录，再到目标目录新建会话。

`hanu session log <sid>` 只按项目路径定位会话，不加载模型/重试配置，不用凭据。它读取 meta，顺扫并校验日志至已发布 head，再按父链从根输出 JSONL；**不是 O(1) 查询**，不会修日志尾部、改草稿或占用写锁。

`hanu session list`、`show`、`export` 同样不加锁、不读配置、不用凭据，并按每行自己的记录哈希校验日志。校验失败的行连同行号标为不完整，不会被跳过，后续各行照常读取。`list` 按最新已发布节点的 `ts_ms` 排序；`meta.json` 不含时间戳，因此还没有轮次的会话改用日志文件的修改时间。`export` 不调用模型，输出状态、启动路径、head、已发布谱系上执行过的命令及退出码、用量和最后一条回答：JSON 输出是确定的，`-f md` 输出 Markdown 报告。`complete` 仅在恢复流程会接受该会话时为真，恢复时丢弃的残缺尾行仍列入 `incomplete`，但 `complete` 仍为真。`meta.json` 无法读取时以 `meta_error` 报告。`hanu session rm` 和 `prune --older DURATION` 从检查到删除全程持有日志的排他锁，即运行中的 Hanu 持有的那把锁，因此运行中的会话不会被删除；没有日志的目录（仍在启动的会话）也不会被删除。`prune` 只处理名称是合法会话 ID 的目录，并在持锁后重新读取最近活动。`-n NAME` 把至多 64 字节、首尾不是空格的可打印文本写入可选的 `name` 文件，`/rename` 用同一规则；`--session-id ID` 为新会话指定 ID，规则与 `--resume` 的 ID 相同。两者都不改动 `session.jsonl` 或 `meta.json`。

`hanu session export SID -f json` 将校验通过的 `turn_files` 内容按从根到当前会话头的谱系顺序列入 `changed_files`，不运行 Git。坏行记入 `incomplete`，不影响后续有效记录。Markdown 导出和 `session log` 不含这些文件记录。交接记录中的 `changed_files` 独立统计整次运行的变化。

`session show`、`session log`、`session export` 和交接记录都不展开私有重放 blob，也不输出私有推理内容。Hanu 从不预览私有推理内容。`ModelTurn.reasoning_summary` 只记录公开摘要。Chat 留空该字段。

headless 交接记录沿用上述谱系校验和 JSON、Markdown 导出规则。每个文件以 `0600` 权限原子写入。记录还包括恢复命令、起始 head、停止原因、已达到的上限、进程用量、耗时和可选的交接说明。宿主发出 `start` 后在后台查询 Git 状态，标记已有改动。导出时列出未提交的路径。如果 HEAD 变动，还会列出两次提交之间有差异的路径。路径超过 200 条或 Git 输出超过 64 KiB 时，宿主最多保留前 200 条完整路径，并将 `changed_files.truncated` 设为 `true`。探测失败或不在 Git 工作区时，`changed_files` 为 `null`，原因见 `changed_files_error`。探测或导出失败都不改变本轮结果和退出码。

### 3.2 `hanu_provider`：API 编解码、WS 分段与重试

`wire_sse.Frames.next` 返回 `{event?, data}`。它跳过流开头的 UTF-8 BOM，识别 LF、CRLF 和 CR 三种行尾。空行表示一帧结束。帧内至少有一个 `data` 字段时，返回最后一个事件名和用 LF 连接的 `data` 字段值。注释和保活空行不产生帧。

读帧时原样返回 `[DONE]`。Chat 必须在 `[DONE]` 之前收到成功的结束原因和用量报告。用量报告无效时，DeepSeek 和 GLM 仍可完成。Kimi 的用量报告若无效（如缓存读写量之和超过输入量），即使结束原因表示成功，Hanu 也会在执行 Bash 前拒绝该响应。Hanu 按最后一份有效报告计费；若所有报告均无效，费用记为未知。一次结束事件可同时确认多个调用。传输层在读取下一帧前逐个发出预览，收到 `[DONE]` 后才允许执行。Responses 编解码器忽略 SSE 事件名，从 JSON 读取事件类型。若在终止事件之前收到 `[DONE]`，则按断链处理，不算成功完成。

Kimi 可在结束原因之后、`[DONE]` 之前发送带 `choices:[]` 的用量报告。L1 优先读取根对象的 `usage`，其次读取第 0 个选项的 `usage`。`prompt_tokens` 已含缓存读写量，`completion_tokens` 已含推理用量。读取量取 `prompt_tokens_details.cached_tokens`，缺失时取 `cached_tokens`。按 [Moonshot 缓存文档](https://platform.moonshot.ai/docs/guide/context-caching.md)，写入量取 `prompt_tokens_details.cache_write_tokens`。缺失时按写入量为零计费，因为 Moonshot 只对收取缓存写入费用的模型报告写入量；若实际有写入而响应漏报，费用会偏低。其他已支持的配置按写入量为零计算。

L3 将模型目录中的选择交给 L1 的 `transport.zig`。只有这个模块按 API 选择编解码器、端点路径和传输方式。它保留代理路径，去掉末尾的 `/responses` 或 `/chat/completions`，再追加一次所选路径。两种 API 都采用 Bearer 认证，不跟随重定向。Chat 在分配重试预算前将 `auto` 和 `sse` 解析为 SSE，遇到 `ws` 或 `store:true` 则报 `InvalidConfig`。

`transport.zig` 持有连接。只有 Responses 使用 `previous_response_id`、WS 段时钟和以会话 ID 为值的 `prompt_cache_key`。`segment.zig` 的 `Link.roll` 和 `Budget.failed` 是纯决策。链路字段不写入 L0。

每次发布后台结果立即重置链路，再通知观察者。所选历史中若含 `background_result`，Chat 在本地报 `BackgroundReplayUnsupported`，不发送请求，也不消耗尝试次数。Responses 的下一请求全量重放：由谱系授权表解析引用，仅用 `developer` 发送带固定警示的受限元信息（每项 ≤1024 B，不传命令、原始分支、cwd 或输出）。实际用户消息仍在历史之后。自动唤醒只发闭合历史，`messages=[]`，WS 不带 `previous_response_id`，SSE 语义相同。不伪造用户或 note；若提供方拒绝 `developer`，明确报错并解除武装，不改角色重发。

| 切段时机 | 条件 | 下一次请求 |
|---|---|---|
| 用户消息边界 | 段龄 ≥ `ws_soft_ttl_s`（默认 2700 s）或空闲 ≥ `ws_idle_ttl_s`（默认 480 s） | 新 WS，全量重放 |
| 工具边界 | 段龄 ≥ `min(ws_soft_ttl_s + 480, 3300)`（默认 3180 s） | 等当前 Bash 返回，再在发送前切段；不打断正在运行的工具 |
| 前缀改变 | 合法上下文编辑、换 head、显式 `/segment` | 清空旧前缀；从选定 head 重放 |
| 对端丢失状态 | `websocket_connection_limit_reached` / `previous_response_not_found` | 按共享预算重连重放；即使错误带 HTTP 400，也先按状态丢失处理，不当成不支持 WS |

**阶段决定是否重试。** `auto` 的 WS **升级握手**遇普通 `400/404/426/501` 可降级 SSE；连续 3 次临时握手失败（包括响应头前 EOF 或半截响应头）也可降级。降级仍消耗同一个请求预算，显式 `ws` 不暗切 SSE。对于 **HTTP POST**，普通 `400` 和 `401/403/404/422` 快速失败，不因这些状态降级；命名状态丢失的例外见上表。非法头、TLS 初始化或证书校验失败也不按临时断链重试。

- **请求进度超时**：SSE 收到成功响应头、WS 开始一次请求后，连续 `300 s` 未解码出新的 API 进度事件就断开，按下述断链规则处理。只有解码出 API 进度事件才重置计时，SSE 注释、空行和 WS Ping/Pong 均不重置。此期限可立即取消，不是整轮时限，也不是请求间的 `ws_idle_ttl_s`。
- **可重试**：首个内容前的传输中断、超时、HTTP `408/429/500/502/503/504/529`、`server_error` 等已知的流内临时错误，以及 WS 关闭码 `1001/1006/1011/1012/1013`。这也改变了 Responses 的重试行为：如果 HTTP 状态码不在上述列表中（如 `402` 或 `409`），`server_error` 等临时错误码不再触发重试。上文所列的 WS 状态丢失例外仍然适用。Chat 不识别 WS 恢复码。正文、私有推理和工具数据均算作内容。流式响应中途断连或收到上述 WS 关闭码时，只要当前响应没有未结算的副作用，Hanu 默认就会重试。这样做是安全的：工具只在收到 `response.completed` 后才执行，因此中途断开的响应尚未执行任何工具，此前已提交的工具调用和结果也不会改变。重试沿用 `retry.max_attempts` 和退避策略。将 `retry.retry_on_midstream_drop` 设为 `false` 可改为保留部分响应并标记为 `incomplete`。
- **退避**：从首次请求计入 `max_attempts`。指数延时 `ms = min(max_delay_ms, initial_delay_ms × backoff_factor^(attempt−1))`，Full Jitter 在 `[0, ms]` 取整数；启用 `respect_retry_after` 时再取不低于 `Retry-After` 的延时（受 `max_delay_ms` 限制）。等待期间仍为 `.working`，输入框上方状态行显示下次尝试、原因与剩余时间；取消或 `/retry off` 可打断等待。
- **收发所有权**：一个独立任务独占 WS 的读写，Bash 运行期间也能收帧；每 25 s 发 Ping，对 Ping 回 Pong，对 Close 尽力刷出回帧再报告断链。SSE 发送完整历史，不依赖 WS 前缀。

### 3.3 `hanu_exec`：真 `bash -c` + 宿主托管 `ShellSnapshot`（方案 C）与有界 Sink

- **唯一工具 Schema**：`bash(command: string, timeout_s?: int [1..86400, default 120], cwd?: string, description?: string)`。只有 `command` 必填。模型可用 5–10 个词简述命令的用途，建议使用主动语态。Hanu 拒绝非字符串的 `description`，也不会执行说明中的内容。
- **L1 可替换契约**：`(base_env, ShellSnapshot, CommandSpec) -> (ToolExecResult, ?NextShellSnapshot)`。
- **非登录 `bash -c` + 原生 `execve`/`chdir`（修复 `bash -lc` 覆盖 `.venv` `PATH` 漏洞）**：
  1. Hanu 在计算 `base_env` 指纹前移除父进程密钥变量、默认和用户指定的 AA 密钥变量、worker 密钥来源变量，以及 `HANU_WORKER_KEY`、`HANU_API_KEY_ENV`、`HANU_CONTEXT_FILE`、`HANU_TODO_FILE`、`HANU_NOTE_FILE`、`HANU_TASK_*`、`HANU_AGENT_*`、`HANU_MAX_*`、`HANU_TIMEOUT` 和 `HANU_HARD_LIMITS`。
  2. 每次调用都合并 `base_env` 和 `snapshot.env_delta`，排除上述变量。只有前台调用会收到宿主提供的上下文、任务、待办和交接笔记路径。若配置了 worker 密钥，宿主最后向前后台调用注入 `HANU_API_KEY_ENV=HANU_WORKER_KEY`，并将密钥写入 `HANU_WORKER_KEY`。`spawn` 通过原生 `chdir(effective_cwd)` 和 `execve` 运行非登录 `bash -c`，子进程设置 `setpgid(0, 0)` 和 `stdin = /dev/null`。
  3. 退出捕获：wrapper 先静默探测已解析的绝对路径 `env -0`，不支持则明示依赖失败（退出 126），不执行用户命令。探测通过后安装本 shell 的唯一 `EXIT` trap；正常尾声 `builtin exit "$?"`、提前 `exit` 与 `set -e` 均由它将 `pwd -P` 与 `env -0` 写入宿主私有临时状态文件，保留命令输出与退出码。
  4. 事务提交：过滤密钥变量和瞬态变量（如 `PWD`、`SHLVL`、`HANU_*`、`HC_*`、`REX_*`）算出紧凑 `env_delta`（上限 `64 KiB` / `512` 条）；仅在进程正常退出、状态捕获有效且未取消/超时时接受候选快照（退出码不必为 0），超时或 `Esc` 强杀（`SIGTERM(-pgid) -> 2s -> SIGKILL(-pgid) -> waitpid`）时保留原快照；显式 `cwd` 覆盖仅对该调用有效。
- **后台隔离**：冻结进入注册 Bash 前的有效环境与本次 effective cwd；各自独立 PGID、超时、取消位和快照，不接收前台宿主路径或父进程凭据，不捕获导出、不回写主 shell 或 OSC。从首字节独占归档（目录 0700、文件 0600），失败或截短标 `log_incomplete`，继续排空。不是文件系统沙箱。
- **前台输出的两个契约**：stdout/stderr 按观测排空顺序进入同一收集器。超过 `16 KiB` 或 `200` 行时，先补写此前字节，再将后续原始字节流写到 `artifacts/<epoch>-<sha256(call_id)>.log`，不把模型提供的 ID 当作路径。归档是 best-effort：写入失败仍继续排空，`log_incomplete` 表示可能不完整；成功归档逐字节保真。仅在头尾之间实际省略字节时，展示文本插入标明省略字节数的分隔行。模型头尾文本和送往 UI 的预览才作 UTF-8 替换（包括截在字符中间的边界），所以线上 `function_call_output.output` 是字符串。
- **工作树快照**：`exec/turn_diff` 在每次扫描开始时固定 Git HEAD，返回前再次核对。私有仓库通过 `alternates` 读取源仓库的对象。查询状态时使用保留原修改时间的索引副本。另建索引，从 HEAD 出发，只用工作树中有变化的文件内容覆盖对应条目，包括未忽略的未跟踪文件和符号链接文本。比较结果包含并发编辑和提交。重命名计为一次删除和一次新增，跳过子模块和嵌套仓库。交接记录仍单独调用 Git 查询状态。
- **轮次扫描隔离**：Git 使用启动时的 PATH，清除继承的 `GIT_*` 变量，禁用钩子、fsmonitor、分页器和自动维护。私有仓库不执行用户配置的过滤器、外部 diff 或 textconv。若 Git 转换可能导致索引缓存的内容与工作树文件不同，仅将该路径标为 `unknown`，原因为 `Git conversion`。设置 `text=auto` 或 `text eol=lf` 时，仍统计普通 LF 文本的增删行数。`/tmp/hanu-diff-<uid>` 下的私有目录仅限所有者访问，使用期间加锁，采集结束后删除。

### 3.4 `hanu_mcp`：通过 stdio 调用 MCP 工具

`Command.list` 和 `Command.call` 每次各启动一个服务进程，单独建进程组。客户端在 `/` 下用绝对路径直接执行程序，参数原样传入，不经过 shell。找不到可执行文件时，Linux 和 macOS 都返回 `SpawnFailed`。子进程只接收 `PATH`、`HOME` 和显式指定的环境变量。客户端丢弃 stderr，每行收发一条 UTF-8 JSON-RPC 2.0 消息。服务以用户身份运行，没有沙箱。只有 L3 的 `hanu mcp` 命令调用此模块，运行时不依赖 MCP。

- **版本协商**：先发带 `2026-07-28` 元数据的 `server/discover`。若收到新版专用错误码以外的 RPC 错误，向同一子进程发一次 `initialize`。`3 秒` 到期时，先处理已缓冲的完整消息。若仍未收到答复，也发 `initialize`，但继续等待发现结果。任何阶段都响应 `ping`。以先到的有效结果为准，迟到的发现结果仍可胜出。新版错误（`-32020` 至 `-32022`）终止协商。服务必须声明工具能力。协商为 `2025-03-26`、`2025-06-18` 或 `2025-11-25` 时，先发 `notifications/initialized` 再使用工具。
- **工具**：游标原样传回，包括 `""`，直到字段缺失或值为 null。跳过并统计名称不符合 `[A-Za-z0-9_.-]{1,128}` 的工具。这些工具仍计入列表上限，不能调用。拒绝可调用工具重名和列表不完整的情况，保留输入 schema。调用前先校验参数是单个 JSON 对象，再启动服务。保留各类内容块，区分 `isError` 和 RPC 错误。六月版和十一月版支持资源链接和结构化对象。新版要求 `resultType: complete`，结构化内容可以是任意 JSON 值。不访问引用地址，不执行服务端指令。
- **退出**：超时或取消时，尽力为未完成的请求发送 `notifications/cancelled`，但不取消 `initialize`。关闭 stdin 后，最多等 `250 毫秒`。若服务进程仍在运行，向进程组发 SIGTERM，再等最多 `500 毫秒`。服务进程一退出或等待时间一到，就立即向进程组发 SIGKILL，再回收服务进程。这样可以在进程组 ID 被复用前终止组内剩余的后代进程。

---

## 4. L2：单一核心控制面与代际围栏（`hanu_runtime`）

- **所有权**：worker 向 `runtime/queue.zig` 的单一有界邮箱投递事件；`engine.zig` 的控制者负责派发和提交。UI 观察者接收报告，不直接改写已发布的 head。前台或后台每提交一批，运行时报告 `published` 并带上新 head；`reconcileTo` 对账从不报告，所以前端只提交已发布的历史。
- **本轮文件变更**：仅当设置了 `Options.record_files` 或 `Observer.files` 时，运行时才在首个 Guard 获准后从启动目录异步采集基线。重试、Steering 和各批工具调用共用同一份基线。交互模式下 `run` 返回时、无界面模式下控制器确定本轮结果时，启动结束扫描，不推迟结果输出或交接。只有控制者能交付文件变更，归属当前谱系中本轮最后发布的前台 head，含未完成的轮次。控制命令、后台结算和未发布的工作不产生文件结果。应用将 `Options.record_files` 绑定到 `Session.appendTurnFiles`（§3.1）。采集不新增模型输入或 JSON 事件。启动时清理已失锁的遗留扫描目录。
- **Headless JSON 轮次**：控制器独占 `Runtime.run` 和 `drainCommands`，重置本轮用量并编号。一批结束时，控制器取出队首的 Steering，让迟到的输入仍可并入本轮。控制器持输入锁写入 `result` 并清除活动标记。待执行的导航在此之后按序处理，`reconciled` 晚于 `result`。
- **后台**：同一邮箱锁保护四位就绪掩码与四个期望 token，旧代际在置位前拒绝。worker 不操作 Store 或 UI，只敲非阻塞 wake 管道。前台 owner 或其退出后接管的 UI 在闭合安全点锁外 join、发布并释放槽，不占前台终态队列。真正换头与退出先停前台，丢弃未发布计划，再在旧分支取消并结算后台，失败不换头。`/segment` 和前台取消不杀后台。
- **自动唤醒**：仅当 `Options.canTask()` 为真，且已成功发布真实、非空白的人类输入（含首题、`/skill` 展开或 steering）后才启用。新结算批至少含一个非取消结果才可产生唤醒提示；单个提示绑定控制代际、已发布 head 和末项 ID，同代合并，不排队。退出、取消、导航、未知副作用优先于人类输入，其次是原有工具跟进，最后才是新唤醒。任何请求若已包含该批就消费提示。空闲时和开 Guard 前复核控制、head、凭据和额度；只有一个 owner 能发送。
- **会话额度**：Meta 的 `auto_used`（原生整数 0..6）和 `auto_tripped`（布尔）缺省为 0、false，修尾前严格校验。`--fork` 原样保留这两个值。只在成功发布人类轮的同一次 Meta 写入中重置两者，清空进程内快退窗。显式后台起因在 `begin` 中按逻辑请求预扣一次，之后才签发 Ticket；传输重试共用 Guard，失败或取消不退款。自动轮的工具跟进也扣额，直到真实人类接管；人类轮本身的工具跟进不扣额，也不重置。
- **快退熔断**：按 `.awake` 单调完成时间排序；同一人类周期内，10,000 ms 滑窗中第 3 个不同任务耗时 ≤2,000 ms 即熔断，含正常/非零退出、信号、超时及明确启动失败（按 0 ms）。不计人控取消、未启动撤销、重复通知、证据缺失和重置前已完成的迟到项。随结算结果原子锁存，连本次自动发送也抑制；不靠冷却、换头或重启解锁。
- **两层围栏**：取消、`/rewind`、`/branch`、`/clear`、`/segment` 等导航推进 runtime 的 **Epoch**，使旧发送凭证失效。普通重试仍在同一 Epoch，只换 **Ticket generation**；预览/结束/唤醒都带相应的 key，发送前再检查 Ticket。磁盘上的草稿另由 store 的事务 epoch 隔离。
- **换头**：先停模型/退避任务、回收已启动的 Bash 进程组。只接受已发布的批边界；要结清 intent 必须有本代已返回的全部结果。`selectHead` 原子发布新引用，恢复闭合上下文、cwd 和导出环境。`reconcileTo` 在任何可失败的前端通知前重置链路、清理 Steering（交互取消改为停放）、同步 meter，再报告 cwd/分支/`.idle`。`--resume` 则从磁盘恢复同一条谱系，并以新链路启动。
- **Steering**：忙时的普通输入进入同一 FIFO，含在途邮件最多 16 条。交互投递在邮箱锁内获得不复用的序号；owner 在下一轮请求快照中按序合入 `user_message(source = .steer)`，此后即使请求重试或取消也不再可取回。取回只匹配预期尾项的序号，编辑器确认接收原文后才移除。新按键、粘贴或浮层先占用编辑器则保留原项。未消费文本不写入会话或 headless 事件。
- **停放**：交互 `Esc`、`Ctrl+C` 或 `/cancel` 取消本轮后，未消费项标为 `paused`，包括被满载取消越过的旧邮件。后台可结算但不续发；取空即解除，或在成功接纳下一条非空消息后先发旧项再发新项。空白、查看类命令和入队失败不续发。成功的 `/rewind ID`、`/branch`、`/clear`、`/segment` 清除旧队列；未知副作用、凭据缺失、会话不可用或退出也清除，确认或恢复时不会重放。
- **Headless JSON 输入**：空闲时，首条用户消息预定下一轮。正在进行的轮次使用运行时的 16 个 Steering 槽位；超出容量的输入和取消后收到的输入进入 16 条容量的 FIFO，留待后续轮次。FIFO 满时读取下一行：取消请求立即处理，其他输入等到有空位再入队。本轮结束前忽略重复取消。没有进行中或已预定的轮次时，取消请求会报告 `NoActiveTurn`。
- **运行上限**：`-p` 和 `--json-events` 支持 `--max-turns`（1–10000 个已完成的响应）、`--max-cost`（正数美元，最多六位小数）、`--timeout`（正整数加 `s`、`m`、`h`、`d` 或 `w`，含空闲时间）和 `--hard-limits`。命令行参数优先于 `HANU_MAX_TURNS`、`HANU_MAX_COST`、`HANU_TIMEOUT` 和 `HANU_HARD_LIMITS`（`1` 或 `0`），配置文件不支持这些选项。默认在本批最后一条工具回执中合并提醒，每项只提醒一次。发布成功才算送达；若提醒会使投影超过 8 MiB，则留到下一批再发。若缺少必需的单价，L3 不传价格。即使某次请求没有写入缓存，Kimi 也要求配置 `cache_write`。软限制下，费用未知时只警告（`known:false`），缺少单价时 `start.limits.cost_enforced` 为 `false`。硬限制下，设置费用上限但缺少单价会导致启动失败。`CostUnenforceable` 错误消息会指出 `models.json` 中缺少的字段：`price` 或 `price.cache_write`。运行期间，达到上限或费用变为未知时，硬限制会阻止新请求和重试，超时则取消当前任务。空闲超时只发带 `idle:true` 的 `limit` 事件，不发 `result`。

- **子进程上限**：每次启动 Bash（含后台任务）时，宿主传入剩余轮数 `HANU_MAX_TURNS`（只扣本进程的响应）、剩余费用 `HANU_MAX_COST`（扣本进程和 worker 上报的费用）、剩余时间 `HANU_TIMEOUT`（整秒加 `s`）。硬限制还传入 `HANU_HARD_LIMITS=1`。费用未知时，软限制不传费用上限，硬限制按余额为零处理。继承值为 `0` 或 `0s` 时，硬限制下子进程拒绝启动（`BudgetExhausted`，退出码 `3`）；软限制下启动时发出 `limit` 事件，首条工具回执附带提醒。子进程可以用命令行参数提高上限。
- **费用统计**：Bash 收到 `HANU_AGENT_LEDGER`（会话的 `agents/<parent_run>/` 目录，权限 `0700`）和 `HANU_AGENT_RUN`（父进程的运行 ID）。每次计费后和退出时，无界面子进程原子替换自己的用量文件（权限 `0600`），即使恢复会话也使用新的随机运行 ID。软提醒和硬限制只计入本次运行的直接子进程及其上报的后代费用。父进程要等子进程下次写入用量文件才能计入孙进程的费用，因此后台子进程的后代费用可能延迟计入。自身费用加上已上报费用达到硬上限后，父进程不再发送请求。每个子进程执行自己的上限，但并发子进程各自拿到全部余额。首次上报前退出、文件丢失或被删除、非 Hanu 程序、缺少环境变量或软限制下读取数量超限都可能导致少计。同一用户的 Bash 可以改写文件。严格的费用上限应由网关执行。

- **交接说明**：开启后，软限制提醒会请模型在停止前把进度、剩余工作、下一步和注意事项写入 `$HANU_NOTE_FILE`。只有前台 Bash 能收到这个路径。宿主不会为此增加轮次，硬限制下也不会请求交接说明。宿主只读取本次启动后修改的 UTF-8 普通文件，不跟随符号链接。

---

## 5. L3：同构前端、偏 `omp` 的 `libvaxis` TUI 与 `herdr` 全特性

### 5.1 配置极简化（`config.zig`，仅保留必要配置项 + `retry` 块）

`Options.canTask()` 要求恢复的角色为 Advisor、本次会话为交互式，且 `transport.Options.supportsBackground()` 为真。只有 Responses 支持后台结果。使用 Chat 时，引擎不添加任务指令，不创建暂存文件，也不启用自动唤醒。`/bg` 返回 `TaskUnavailable`。CLI 不读会话，只通过 `HANU_TASK_STATE` / `HANU_TASK_STAGING` 访问本调用私有目录。以固定的 state FD 限时加锁，顺序折叠并原子替换 staging；宿主在 Bash 返回后封口复核。仅正常退出 0 才接纳该条操作，批发布才生效。`watch` 后撤销不启动；对运行中任务请求取消不提前释放槽。

优先级从高到低：**CLI flags > `HANU_*` 环境变量 > 启动目录 `.hanu/config.json` > 用户配置 > 内建默认值**。用户配置取绝对 `$XDG_CONFIG_HOME/hanu/config.json`，否则取绝对 `$HOME/.config/hanu/config.json`。`/retry [on|off|status]` 是当前运行时的控制，不改配置文件。

**命令行。** 单独的动词负责启动或检查：`hanu [agent|advisor]`、`probe`、`task`、`usage --agents`、`help`。`hanu usage --agents [SID] [-f table|json] [-c COLUMN]` 列出该会话中 worker 的各次运行，末行为 `total`。在 Hanu 的 Bash 中省略 SID 时读取 `$HANU_AGENT_LEDGER`。`cost` 和 `children_cost` 分别汇总自身和后代的费用，单位为微美元。状态通过对象及其动作管理：`session list|show|log|rm|prune|export`、`model list|show`、`skill list|show`、`mcp ls|show|call`、`config show|get|set`；`hanu help OBJECT [ACTION]` 与 `--help` 输出同一页。所有 `list` 和 `show` 默认输出表格（管道中也一样），并接受 `-f table|json` 和可重复的 `-c COLUMN`；列名既是表头，也是 JSON 键。在终端中，若某行会折行，则按显示宽度截断最后一个自由文本列（如 `first_message`）并加省略号；ID 不截断，输出到管道时保留完整值。`model` 的 JSON 保留带版本的外层结构（`version`、`query`、`sources`、`models`、`warnings`、`error`），`-c` 只裁剪每个模型的字段。`-C DIR` 必须放在最前面。在顶层，`-c`/`--continue` 恢复本目录中最新、且没有被运行中的 Hanu 占用的会话（在 `agent` 或 `advisor` 之后只选该角色）；在对象动作之后，`-c` 选列。`config show` 列出每个键的生效值和设定它的层（`default`、`models.json`、`user`、`project` 或 `env`），并隐藏请求头的值。`config set KEY VALUE` 按目标层校验整个文件后写入；`--project` 写入 `.hanu/config.json`，并拒绝下述仅限用户配置的键。已移除的 `hanu log`、`hanu models`、`hanu skills` 报未知命令，错误信息给出替代命令。

**模型目录**：用户配置和项目配置所在目录都可放置版本为 1 的 `models.json`。模型 ID 完全相同时，项目配置逐字段覆盖用户配置。合并后校验 API、配置组合及推理强度。`hanu model list` 和 `show` 显示 `api`、`profile`，`show` 还显示字段来源。Hanu 不根据模型名或 `/models` 响应选择 API。若没有指定 `api` 或其值为 `"unknown"`，Hanu 会警告并使用 Responses。

`"api":"chat_completions"` 要求 `profile` 为 `deepseek`、`glm` 或 `kimi`，其他 API 不接受 `profile`。三者均发送 `stream:true`，不发送 Responses 专用字段。`reasoning_effort` 可选 `low`、`high`（默认）或 `max`。仅当指令非空时，Chat 才在消息列表开头发送 `system` 消息。DeepSeek 和 GLM 启用 `thinking.type:"enabled"`。Kimi 始终启用思考，省略 `thinking`，设置 `max_tokens:16384`。DeepSeek 和 Kimi 均发送 `stream_options.include_usage:true`。GLM 设置 `thinking.clear_thinking:false` 和 `tool_stream:true`，省略 `stream_options`。

**MCP 命令。** 每次执行都启动新的 stdio 服务进程。三个动作均支持 `-f`/`--format table|json` 和可重复的 `-c`/`--column COLUMN`，按指定顺序输出列。工具名以短横线开头时，在所有选项之后、工具名之前加 `--`。管道不改变默认输出。

- `hanu mcp ls` 依次联系各服务，输出 `server`、`tool`、`status`，先按服务名再按工具名排序。JSON 为数组。服务没有工具或不可用时，工具名为 null，状态分别为 `live` 和 `unavailable`。部分失败时保留成功行。未配置服务时只输出表头或 `[]`。
- `hanu mcp show SERVER TOOL` 读取指定服务的工具列表，精确匹配名称后输出 `server`、`tool`、`description`、`input_schema`。JSON 为单个对象。
- `hanu mcp call SERVER TOOL JSON` 接受一个 JSON 对象（无参数用 `{}`），直接调用一次，不先列举工具。纯文本保留文本块顺序和换行，转义终端控制字符，其他内容用 `[image]`、`[audio]`、`[resource]`、`[resource_link]` 或 `[structured only: use -f json]` 占位。仅加 `-f table` 仍输出纯文本，`-c` 选列。`-f json` 返回单个对象，未选列时包含 `server`、`tool`、`is_error`、`content`、`structured_content`。重新编码参数模式和结果，保留内容块类型和 base64。

成功退出 `0`，用法错误（包括参数 JSON 无效）退出 `2`，中断退出 `130`，其他失败退出 `1`。环境变量缺失或为空时，仅对应服务失败，不返回 `77`。在启动该服务前报告 `MissingEnvironment`，注明服务名和变量名。工具报错（`isError: true`）时仍输出结果，退出 `1`；省略该字段视为 false。RPC 错误只向 stderr 报告服务名、方法和错误码，不输出原始载荷。丢失回复时警告操作结果未知，不重试。

即使是 `ls` 也会以当前用户身份运行程序，没有沙箱。服务可以读取文件或脱离进程组。Bash 能读取 MCP 凭据。服务可能滥用输入、误导模型或把密钥回显到 Bash 归档（§3.3）。回复不代表授权，不访问 URI 或参数模式引用。

**MCP 配置。** `mcp_servers` 是仅限用户配置的映射。`config set` 整体替换，`config show` 和 `get` 只显示名称与传输方式。项目值为 `null` 时继承，其他值（包括 `{}`）均在启动进程前报错。聊天启动时离线校验定义。MCP 只从两层配置中读取这一项，无需模型凭据。

每项必须指定 `"transport":"stdio"` 和绝对路径 `command`。可选的 `args`（原样传入的字符串数组）和 `env`（目标变量名到 `MCP_` 开头的变量名的映射）默认为空。变量名须符合 shell 命名规则，目标不能是 `HOME`、`PATH`，也不能以 `LD_`、`DYLD_` 或 `HANU_` 开头。拒绝未知或重复字段、控制字符和无效 UTF-8。

**信任边界（V0）**：项目可以无弹窗覆盖 Skills 目录，但不能设置 `base_url`、`api_key_env`、`worker_api_key_env`、`mcp_servers`、`extra_headers` 或 `aa_api_key_env`：读取某项的命令遇到启动目录 `.hanu/config.json` 中的非 null 值即报 `InvalidConfig`，不读取该项的命令会忽略它。`mcp_servers` 只能在用户配置中设置，其他受保护的键可有环境变量或命令行参数覆盖；`aa_api_key_env` 和 `worker_api_key_env` 分别可用 `HANU_AA_API_KEY_ENV` 和 `HANU_WORKER_API_KEY_ENV` 覆盖，均无 CLI 参数。两个模型目录均不能设置基础 URL 或凭据。额外请求头中不得出现 `Authorization`、`x-api-key` 或 `anthropic-version`，不区分大小写。worker 密钥来源不能是保留变量，值不能为空，也不能与父进程密钥相同。使用 `HANU_WORKER_KEY` 的子进程忽略 worker 配置，不再传递密钥。缺少凭据时，`hanu -p` 输出 `SKIP`，退出码为 `77`。先审查不熟悉项目的配置，再提供凭据或运行模型；Bash 使用当前用户权限，无命令审批或内置沙箱。下列为默认配置：

```json
{
  "base_url": "http://127.0.0.1:8317/v1",
  "api_key_env": "HANU_API_KEY",
  "worker_api_key_env": null,
  "mcp_servers": {},
  "model": "gpt-5.4",
  "context_window": 0,
  "context_budget": 0,
  "theme": "main",
  "reasoning_effort": "medium",
  "transport": "auto",
  "store": false,
  "handoff_note": false,
  "ws_soft_ttl_s": 2700,
  "ws_idle_ttl_s": 480,
  "retry": {
    "enabled": true,
    "max_attempts": 11,
    "initial_delay_ms": 1000,
    "max_delay_ms": 60000,
    "backoff_factor": 2.0,
    "jitter": true,
    "respect_retry_after": true,
    "retry_on_midstream_drop": true
  },
  "skills_dirs": ["~/.agents/skills", ".hanu/skills"],
  "extra_headers": {}
}
```

`handoff_note` 默认为 `false`。可用 `HANU_HANDOFF_NOTE`（`true`、`false`、`1` 或 `0`）或 `--handoff-note`、`--no-handoff-note` 覆盖。命令行同时指定 `--hard-limits` 和 `--handoff-note` 会报错。即使指定 `--no-handoff`，`start.handoff_note` 仍表示是否启用交接说明，启用时 `start.note_file` 给出路径。只有智能体在本轮写入了可读的说明，`result.note_file` 才返回该路径，否则为 `null`。

`context_window`（`HANU_CONTEXT_WINDOW`、`--context-window N`）是配置容量，`0` 表示未知。`context_budget`（`HANU_CONTEXT_BUDGET`、`--context-budget VALUE`）是可选软预算。两项分别按上述优先级合并，最后才换算与检查范围。例如用户配置 `{"context_budget":0.5}` 配合 `--context-window 200000` 得到 100000 token。

- 整数 `0`：默认关闭，也可用 `--context-budget 0` 关闭继承值。
- 正整数：绝对 token 数。容量未知时也可用；容量已知时不能超过容量。
- `0` 和 `1` 之间的小数（如 `0.25`）：要求容量已知。乘以最终容量后四舍五入，结果必须大于零且小于容量。

`context_budget` 在 JSON 中必须是数字，不能是字符串或 `null`。所有来源的预算都只接受 ASCII 十进制写法：`0`、无前导零的正整数或 `0.` 后接至少一位且不全为零的数字。禁止符号和科学计数法，环境变量和 CLI 值也不能有首尾空白。比例按十进制精确换算，只在最后四舍五入一次。

合法 JSON 中的预算值或已提供的环境变量、CLI 预算参数无效时报 `InvalidConfig`。文件级 JSON 语法错误（如裸数字 `010`）保留原解析诊断，CLI 缺值报 `MissingOptionValue`。这些词法规则仅针对软预算，不改变 `context_window` 的既有解析。

`models.json` 的模型条目可配置 `"price":{"input":4,"cached_input":1,"cache_write":5,"output":8}`，单位为美元/百万 token。`input` 和 `output` 必填，`cached_input` 默认为 `input`。单价须为非负 JSON 十进制数，不接受科学计数法，小数部分最多九位（不计末尾的零）。项目目录中的价格会整体覆盖用户目录中同一模型的价格。`hanu model show ID` 显示已配置的单价及其来源；`hanu model list -c price` 把单价加入表格。AA 基准价格仅供参考，不用于计费。

L0 的 `Price.cache_write` 可选。`Price.charge` 接收输入量 I、缓存读取量 C、输出量 O 和临时传入的缓存写入量 W。按 `(I−C−W)×input + C×(cached_input ?? input) + W×cache_write + O×output` 计算，W 为零时跳过写入项。每次请求尝试只对总和四舍五入一次，单位为微美元。费率按十亿分之一存入 `u64`，超出范围时拒绝目录。用 `u128` 求和，费用超出 `u64` 时记为未知。按上述单价，I/C/W/O 为 10/3/0/7 和 10/3/2/7 时分别收取 87 和 89 微美元。计量行和日志均保留 10/3/7，不添加写入量字段。

### 5.2 单一权威 `libvaxis` TUI（删伪双模、删假转发壳）

唯一交互前端直接用 `vaxis.Window` / `Style` / `Key` 在主屏内联绘制，主视图不使用 Alt-Screen。已完成的单元（cell）只向终端打印一次，随滚动进入终端自身的回滚缓冲区（宽度变化或屏幕变矮时全部重新打印，见**区域**）；仍在变化的内容放在贴底的活动区。`cells.zig` 只有一套单元布局，同时绘制三处：已提交行、活动区和 `Ctrl+O` 查看器。`region.zig` 管理区域，`slash.zig` 实现 `/` 命令弹窗。单元、状态行、后台任务栏、历史搜索面板、弹窗、全窗口视图和查看器都经同一个组件模块 `ui.zig` 绘制字形、分隔线、按键提示、对齐的列、选中行和面板标题；一个扫描源码的测试禁止其他文件直接写字形或自行拼分隔线。卡片布局和折行按终端宽度计算；`render_text.zig` 保留可显示的 SGR 样式，去掉能改标题等状态的控制串。只有 `diff` / `patch` 代码块和统一差异片段按增删着色，普通 Markdown 列表不着色。键盘、resize 与阶段变化可立即唤醒绘制；被动文本/推理/工具预览在 1000 ms 窗口内合并。空闲时阻塞等事件，退出时先交还终端（见**终端生命周期**），再在主屏打印会话 ID 以及 `hanu --resume` 和 `hanu session log` 命令。

**活动区从上到下**依次是：未完成的单元、`Ctrl+R` 历史面板、状态行、后台任务、排队输入、上分隔线、1–4 行输入框、下分隔线和一行底栏。终端首行留给已提交的对话；进行中的单元超出高度时只显示最新几行，上方标 `… N lines above`。极矮的终端优先保住输入框和光标，再保留状态行与底栏。主视图关闭鼠标上报：滚轮、拖选/双击/三击选择和 `Cmd`/`Ctrl`+点击链接都由终端自己处理。`Ctrl+O` 查看器、`Ctrl+T` Progress、Pager、`/logs`、`/context`、`/help` 和 `/rewind` 选择器是 Alt-Screen 上的全窗口视图，开启鼠标上报；关闭后恢复区域。

**提交规则**：谱系单元要等运行时报告其所在批次已发布（`Report.published`，每次前台或后台提交后发出）才提交。回答和未完成的轮次视为已发布；本地提示排到最前时提交。取消或 `/segment`（head 不变）丢弃未发布的单元；`/rewind`、`/branch`、`/clear`（换 head）先把可见行滚走，再打印分隔线和恢复后的谱系。

**区域**：启动时向终端查询光标行（`CSI 6n`，等待 500 ms）。行数和列数都没变的 resize 事件直接忽略。宽度变化或屏幕变矮时，Hanu 与 Claude Code 一样清空屏幕和终端回滚缓冲区（`ED 2`、`ED 3`、光标回到左上角），按新尺寸从单元模型重新打印整份对话，再画活动区，全部在一次写入内完成，并包在同步输出中。Hanu 启动前的终端输出随回滚缓冲区一起丢失；`/rewind`、`/branch`、`/clear` 之后只重新打印当前一页。只变高时保留区域：Hanu 查询光标行并把活动区下移。200 ms 内没有回应，或回应期间又发生 resize，都按查询失败处理，改为重新打印。全窗口视图占用 Alt-Screen 期间，主屏上的工作暂停；关闭视图或退出时，先让区域跟上当前尺寸。除重新打印外，Hanu 从不移到区域上方，从不向上擦除，也从不清空回滚缓冲区。

**终端生命周期**：交还终端只走一个收尾函数。它把已提交的行留在主屏，关闭 Alt-Screen、鼠标上报、指针形状、括号粘贴和 kitty 键盘协议，向 hc 发送 `clear`，再恢复 Hanu 启动时的行规程。重复调用不做任何事；之后除非 `fg` 把终端交回 Hanu，不再改动终端模式。退出时它先于 shutdown 等待 worker 和后台槽位结束，因此慢的一轮或正在回收的 Bash 调用不会让终端停在原始模式或 Alt-Screen。等待 worker 和停止后台槽位期间发布的单元（例如被取消一轮的中断提示）随后以纯文本行打印，最后是退出行。写入这两者之前都要检查：Hanu 的进程组在前台，且终端没有挂断。检查不通过时，Hanu 不再向终端写任何内容：不打印纯文本行；标准输出和标准错误是终端时改指向 `/dev/null`，因此退出行和暂存的日志行被丢弃；`/resume` 也不重新启动。
- **SIGTERM、SIGHUP**：与 `/exit` 走同一条退出路径。这两个信号和 SIGWINCH 的处理函数只记录信号并写唤醒管道。主循环先取走这条记录，再等待 worker、重新接管终端或绘制；光标查询等待先取走记录，再读终端。启动时的光标查询等待中收到信号，直接退出，不画第一帧。唤醒管道关闭前，先撤掉处理函数，并等其他线程上仍在执行的处理函数结束。读终端遇到输入结束或读取出错（例如终端挂断）时，按 SIGHUP 的方式退出；在光标查询等待中也是如此，不再绘制。两种情况下，会阻塞的收尾写入直接丢弃，恢复行规程时不等待输出排空。
- **`Ctrl+Z`**：原始模式关闭了 `ISIG`，所以它以按键形式到达。非粘贴的 `Ctrl+Z` 在任何浮层之前处理：Hanu 交还终端，丢弃与它一起读到的其余输入，作为 shell 的作业停止。在本进程组重新拥有终端之前（每次唤醒和每秒各检查一次），Hanu 不做任何终端 I/O：`bg` 之后进行中的一轮继续运行但不绘制，收到 SIGTERM 时退出且不向终端写入，设置了 `stty tostop` 时也是如此。回到前台后重新进入原始模式并打开各项模式，查询光标行，在该处开始新区域，不发送 `ED 2` 或 `ED 3`；旧区域的行留在 shell 输出上方。新区域开始之前收到信号而退出时，只恢复终端模式，不重绘旧区域，因为它的行可能已经移动。打开着的全窗口视图回到 Alt-Screen。
- **`/resume` 重新启动**：`exec` 在收尾和退出行之后执行。失败时 stderr 只显示一次 `could not relaunch: ERR · hanu --resume ID`，Hanu 以状态 1 退出。
- **不保证的情况**：panic 时尽力重置基本模式和行规程，不关闭终端描述符；其他线程上的 panic 先等进行中的收尾结束，panic 之后的收尾不做任何事。SIGKILL、已经断开的终端、信号到达前已经阻塞的写入，以及在所有权检查和它保护的写入之间发生的作业控制变化，不在保证范围内。`Ctrl+Z` 之后，如果 `fg` 之后在光标查询的回复到达前收到 SIGTERM，收尾的重置（`CR` 加 `ED 0`）可能清除 shell 打印在光标下方的输出。

**单元**：会话头含像素小鸡、`Hanu` 与构建版本（首个发布前为提交短哈希）、模型 · effort、cwd（分支）；用户消息带 `❯` 条；回答以 `◆` 开头；折叠的推理显示为 `◇ Thought · size (ctrl+o)`；每次 Bash 调用一个单元；轮次末尾一行摘要（调用数 · 耗时 · token · 异常），其下是本轮变更的文件。

- 正文下方按槽显示最多四个后台任务，按列对齐：ID、单行命令预览、状态与计时、运行中任务输出的最后一行（每秒至多从归档读一次）。`staged` 尚未发布，`cancel staged` 是未发布的取消，`cancel requested` 正等待停机，`ready` 等待结算，`unknown` 不猜测命令或耗时。只有前台工作时才按各自启动时间刷新运行中任务的耗时/超时，其余时间静态显示等待状态和超时上限。矮屏先折叠为 `+N`，再让位于最后一行正文，改在状态行提示 `bg N`；空时不占行。
- 使用 Responses 时，交互式 Advisor 在后台任务运行期间可继续聊天。自动轮不动编辑区、光标和输入历史，回车仍可 steering。六次用尽显示 `Auto paused 6/6 · send a message`，快退显示 `rapid exits · /bg · send a message`；自然结束用 `done`，有未发工具结果时用 `blocked(question)`，不盖过未知副作用、认证或错误。已有任务继续收尾，可用 `/bg` 查询或取消。
- 待执行输入紧贴输入框上方，位于后台任务下方。按顺序显示最近三条单行预览，`+N` 表示折叠的更早项，`›` 指向可取回的尾项；两区都空时不占行。
- 状态行忙时显示 `◇ <命令> · 41s · esc to interrupt`（首次调用前为 `◇ working`），其他时候显示重试等待、错误、待确认副作用或临时操作反馈；待执行输入区放不下时才显示 `steer N`，后台任务区放不下时才显示 `bg N`。忙时若有计划，行尾加 `todo 3/6 ▸ <当前项>`，按宽度截断；错误、重试或待确认副作用取代忙碌状态时一并去掉。耗时按秒、分秒、小时分钟递进。临时反馈不覆盖错误、异常完成、待确认副作用或重试。空闲且无事可报时不占行。
- 底栏为 `◆ Hanu  model · effort · cwd (branch) · ctx ~14% · 150k/922k`（Advisor 会话为 `◆ Hanu Advisor`）。不足 100 列时不显示本次输入/容量，再窄依次去掉 cwd、effort 和模型。容量未知时显示 `ctx 1.2k/?`。有效实测输入达到或超过软预算时，上下文数字染为 `warning`，百分比仍以容量为分母。已编辑的陈旧读数或工作文件达到 6 MiB 时改报 `edited · file …` 或 `file …`。链路段、精确缓存数（含 `0*`）、累计输入输出、费用和轮次在 `/context` 查看。
- 整段 `<hc from="ID">…</hc>` 用户消息显示为 `❯ hc:ID  …`，可缩短独立的深层路径；历史输入、链接目标与模型消息仍用原文。查看器中拖选以屏幕预览的实际字素和列为准，不会复制未显示的命令前缀；`/copy` 系列和日志核查不读预览。

**每次 Bash 调用**各占一个单元：`● Bash(cmd)`，命令截为一行，输出在 `⎿` 下方，保留输出自带的 SGR 样式。运行中显示最后三行；已结束但还不能提交的调用在活动区压成一行（`● Bash(ls) · exit 0 · 1.2s`）。正常结束显示前五行和 `… +N lines (ctrl+o to expand)`，有归档时附归档大小。失败改为显示尾部：非零退出在 `exit N` 下留最后六行；超时、结果未知、无退出码和日志不完整在标签下留最后四行；取消留最后三行，灰色显示。`Ctrl+O` 查看器展开全部调用。轮次摘要将 `no exit` 与未回收的 `unknown` 分开计数。

**本轮文件变更**排在该轮最后一个单元之后：正常结束的轮次是摘要，中途停止的轮次是未完成的回答、中断提示或最后一次调用。控制者经 `Observer.files`（§4）交付文件。导航会先结束采集，再由运行时报告中断，所以该轮仍处于 `working` 时送达的文件先留在视图中，等状态离开 `working` 后再显示；Git 不会推迟最后一个单元，也不会改写回滚缓冲区。`View.restore` 用自身的视图指针注册该回调。回调在视图锁内复制文件，仅当视图显示的是会话当前谱系时追加一个摘要单元，每个 head 只追加一次。没有变更的轮次和 Git 工作树以外的目录不显示任何内容。该单元沿用 Bash 输出的布局：最多五个文件，每个文件一行标题，如 `src/界.zig  +3 −1`（路径用 `text`，新增行数用 `success`，删除行数用 `error`），其下 `⎿` 后显示差异片段折行后的前五行和 `… +N lines (ctrl+o to expand)`，最后是 `+N files`。`@@` 行用 `focus`；`+`、`-` 行分别铺 `diff_add_bg`、`diff_del_bg`，折行沿用所在行的颜色。`Ctrl+O` 显示保留的全部文件和差异片段。宽度不足时，标题先省略前导目录（`…/src/界.zig`），再去掉行数，最后按字素截断文件名。路径中的控制字节、无效 UTF-8 和反斜杠显示为转义（`\x1b`、`\n`、`\\`）；差异片段逐行去掉终端控制序列和 SGR，控制序列不会跨行。以下提示用 `warning`：整轮不可用时为 `Diff unavailable (timeout)`（或 `too many dirty paths`、`dirty data over 16 MiB`、`scan incomplete`、`snapshot failed`）；单个文件为 `PATH  unavailable (binary)` 或 `(file too large)`；补丁超限时标题保留行数，其下为 `patch unavailable (size limit)`；列表截断时为 `File list truncated`。恢复会话或重建谱系时，经会话的索引（§3.1）读回各轮的 `turn_files` 记录并显示其文件标题，在同样的单元中显示于该轮之后，不含差异片段。

简单查找、读取与 Git 命令在头行可显示为 `search`、`read` 和 `git 子命令`，只对基准和参数角色明确的路径相对 cwd 或 HOME 缩写，搜索模式不缩写；复合或多行 Shell 不解释，仅做单行截断。以上均不改变执行参数、原始日志、事件或持久化内容。

主题名按 `--theme NAME` → `HANU_THEME` → 项目配置 → 用户配置选择，默认 `main`。配置层只校验 `^[a-z][a-z0-9_-]{0,31}$`，并把解析好的用户配置目录传给 TUI；`-Dtui=false` 不依赖 vaxis，也不加载主题文件。内置 `main`、`moon`、`dawn`、`mist` 保持主画布和输入框透明。`mist` 用浅蓝色区分对话和工具卡，适合 Rosé Pine Dawn 终端底色（`#faf4ed`）。

TUI 只从用户目录 `${XDG_CONFIG_HOME:-$HOME/.config}/hanu/themes/<name>.json` 加载主题（只认绝对根目录，常规文件，不超过 16 KiB）。项目只能选择名称，不能提供色板。用户文件优先于同名内置主题；只有找不到文件或没有配置目录时才查内置。启动时无法解析所选主题报 `InvalidTheme`，不遗留新建的空会话目录，不删除 `--resume` 目标；运行中则在状态行提示，保留当前主题、草稿和光标。

例如，将以下内容保存为 `~/.config/hanu/themes/sky.json`，执行 `/theme sky`。修改后再次执行同一命令即可重读文件，不需要后台监听。Markdown 缓存角色而非 RGB，切换时可直接重绘。

```json
{
  "base": "mist",
  "vars": { "ink": "#164767" },
  "colors": { "user_fg": "ink", "link": "ink", "composer_bg": "" }
}
```

`base` 可选，只引用一套内置色板，不递归读取同名文件。`vars` 可选，只能定义 `#RRGGBB` 或 `""`（终端默认色，背景即透明）。`colors` 必填，值可直接写颜色或引用变量名。未知键、未定义变量和非法值都会报错。省略 `base` 时须写全 21 个角色：

- 文字与结构：`text`、`subtle`、`muted`、`border`、`accent`。
- 背景：`tool_bg`、`overlay_bg`、`user_bg`、`selection_bg`、`composer_bg`、`diff_add_bg`、`diff_del_bg`。透明图片依次选用 `tool_bg`、`overlay_bg` 中的 RGB 底色合成，均透明时使用 `#1f1d2e`。
- 前景与状态：`user_fg`、`user_border`、`focus`、`link`、`tool_cmd`、`code`、`success`、`warning`、`error`。

`--resume` 和换头重建历史时，未完成的模型轮次明确标注 `[incomplete — not in model context]`；Bash 卡仅移除附加的单行 `[meter …]`，保留其后的上下文编辑拒绝诊断。

| 操作 | 语义 |
|---|---|
| 编辑器 `Enter`；`Alt/Shift+Enter`；`Tab` | 提交（忙时排队）；换行；补全命令或 Skill。Bracketed Paste 中的换行不提交。控制命令语法错误、Skill 未匹配或入队失败时保留原文和光标 |
| `Left/Right`、`Backspace/Delete` | 按字素簇移动或删除，不拆开组合字符和 ZWJ 表情 |
| `Ctrl+Y`、`Alt+Y`；`Ctrl+_` | `Ctrl+U`、`Ctrl+K`、`Ctrl+W`、`Alt+Backspace` 删除的文本进入 8 项 kill ring，`Backspace`/`Delete` 不进入。`Ctrl+Y` 在光标处粘回最新一项；紧接 yank 后按 `Alt+Y` 换成更早一项，到底后回到最新。`Ctrl+_`（终端也可能发送 `Ctrl+/` 或 `Ctrl+7`）撤销上一次草稿编辑并恢复光标：连续输入按词合并，一次粘贴或一次 yank 连同其后的 `Alt+Y` 各算一步，最多 64 步、1 MiB。提交、`Ctrl+C` 清空、历史回溯、补全和 `Alt+↑` 会丢弃撤销记录；不支持重做 |
| `Ctrl+R` | 从新到旧搜索输入历史（子串匹配，ASCII 不区分大小写）。输入框所在行显示 `search: QUERY` 和 `N/M` 或 `no match`，任何屏幕尺寸下都能看到搜索状态；行数足够时，状态行上方的面板列出最多四条匹配。继续输入会缩小范围；`Ctrl+R`/`↑` 跳到更早的匹配，`↓` 跳到更新的匹配。`Enter` 像历史回溯一样把匹配项载入编辑器但不发送，之后按 `↓` 回到草稿；`Esc`/`Ctrl+G` 结束搜索并保留草稿；`Ctrl+C` 结束搜索，忙时同时取消本轮；其他编辑键先载入匹配项再执行原功能。`Ctrl+P` 和未绑定的键不结束搜索。查询最长 256 B；无匹配时保留草稿。从历史或队列载入的文本中，Plane 16 私用区字符会替换为 U+FFFD |
| 大段 Bracketed Paste | 一次粘贴达到 20 行或 2 KiB 时显示为一个 `[pasted N lines]` 标记（单个长行显示 `[pasted N KiB]`）。光标移动、`Backspace`/`Delete`、kill 和撤销都把标记当作一个整体；kill ring 保存粘贴的原文。发送时展开全部标记，会话、对话记录、排队输入和输入历史都保存完整文本，64 KiB 上限也按完整文本计算。草稿发送或清空前最多 256 个标记、1 MiB；超出后粘贴保持原文 |
| `/` | 在输入框上方打开分组的命令弹窗。`Tab` 补全，`Enter` 执行；弹窗打开时 `Esc` 只关闭弹窗，不取消本轮。`/exit` 与双按 `Ctrl+C` 一样退出 |
| `Ctrl+O`；查看器内 `Ctrl+T` | 在 Alt-Screen 打开全窗口对话查看器，所有单元展开。查看器内 `Ctrl+T` 显示或隐藏推理，`y` 复制选区，`PgUp/PgDn`、`Home/End` 和滚轮滚动，拖动选择，`Esc`/`q`/`Ctrl+O` 关闭 |
| `Ctrl+T` | 打开 Progress：每条工作线（`main` 与各后台任务）占一行，显示状态圆点、ID、标题、计划进度条或状态词和耗时；运行中的排在前面，其次是等待和失败，已完成的折叠为 `N done`，会话总费用靠右。`1`–`9` 跳到对应行，`↑↓` 选择，`Enter` 展开一行的计划项（已完成项灰显并附用时，当前项显示计时和 `now`，待办项灰显）；`PgUp/PgDn` 和滚轮滚动列表；`o` 以只读方式实时跟随所选行（main 显示最近的单元，任务显示命令和输出末尾；任务结束后仍停留在该任务，显示最后的输出），`[` `]` 切换行，`Esc` 先返回再关闭 |
| `/context` | 打开 Context：已提交的 `working/context.jsonl` 的只读快照，每个上下文行占一行，按大小降序，显示序号、类型（助手文本为 `answer`，带工具调用的助手行为 `call`，以及 `user`、`bash`、`note`、`bg`）、轮次、去除控制字符的单行预览（调用行先显示命令）、占比条、大小和占文件的比例。不小于 4 KiB 且占文件十分之一以上的行，类型和大小以警告色显示。标题栏靠右显示输入占比（`ctx ~14% · 150k/922k`）、文件大小与用量和软预算占比，文件用量与账目中的写法一致；按键提示上方的一行灰字显示轮次、费用、累计与上一轮 token、编辑次数、blob 数、cwd 和环境变量差异。`↑↓`、`PgUp/PgDn`、`Home/End` 选择；`r` 在大小顺序与文件顺序间切换，所选行不变；`Enter` 在文本视图中打开整行；`i` 打开列表出现前 `/context` 的视图，即完整账目（head、行数、note 数、用户计数、精确数值、wire）加原始文件，标题为 `Context · working/context.jsonl (read only)`；两种视图内 `/` 查找、`y` 复制、`Esc` 返回；列表中 `y` 复制整个文件，`Esc` 关闭。窗口变窄时按固定顺序整列隐藏，各列互不重叠：预览、占比条、轮次、占比、类型，最后是大小 |
| `Ctrl+P` 或 `/pager` | `Ctrl+P` 多次调用时打开日志列表，单次直接进入 Pager；`/logs` 默认无筛选，`/pager` 直接查看当前调用输出。列表 `Enter` 打开所选日志，列表或 Pager 按 `c` 查看 `Bash command` 原命令页；从列表进入的两种页面按 `b` 或 `Esc` 返回并保留筛选、选中调用与滚动位置。大归档一次只读 `512 KiB`，显示字节区间；初始及 `Home` 显示文件头，`End` 切到文件尾并显示真实末行 |
| 日志列表 `f` 与 `/` | `f` 切换全部/仅非零退出和硬异常（含日志不完整）；`/` 实时筛选原 `#N`、完整命令和保留的净化输出（`retained`），不读取归档中段。最多 256 字节，有 ASCII 大写则区分大小写。`Enter` 确认，空查询清除，`Esc` 取消编辑；筛选不改变原序号。完整归档请进入 Pager 搜索 |
| `PgUp/PgDn`、`Home/End`、滚轮 | 主视图：有草稿时 `Home/End` 移至编辑器当前行首/行尾；草稿为空时 `PgUp` 打开查看器并上翻一页，`Home` 打开查看器并停在顶部，`PgDn`/`End` 无作用。滚轮滚动终端自身的回滚缓冲区。在查看器和其他全窗口视图中只滚动该视图，滚轮、拖选和滑块即时共享同一滚动位置；改变宽度时以正文首字节或搜索命中重定位，仍在滚动头部时按头部字节定位。非编辑态 `q` 关闭浮层；`Esc` 优先返回来源列表，无来源则关闭，均不中断后台轮次 |
| 左键拖选、双击、三击 | 在查看器及 Pager、Context、Help 正文中分别选择文本、词、逻辑行，松手即复制；单击清选区。拖到首末行时每次拖动事件滚一行，不启空闲计时器。主视图中由终端自己选择 |
| 右侧细滑块（仅查看器） | 按全宽布局判断溢出，每帧只决定一次是否让出最右一列；若窄表格退化成普通文本后刚好装下，滑块占满轨道。左键点轨道跳转，拖滑块滚动，不触发复制 |
| `/copy`、`/copy code`、`/copy bash` | 复制最近非空助手回答、该回答中最后一个完整围栏的代码正文（保留末尾换行）、最近 Bash 调用已返回的输出（未返回、结果未知、日志不完整时拒绝；有归档时核对实际大小与观测字节并读取完整归档，大小不符、短读或超过 1 MiB 则提示而不复制截断片段；恢复内联输出时仅移除附加回执，不删除命令打印的 `[meter …]`）。无效参数保留草稿及光标。支持 Tab 补全，不发模型请求，不写会话 |
| 浮层 `y` | Pager、Context、Help 中复制选区；无选区时复制当前装载的正文（归档仅当前窗口）。固定或滚动的元数据都不属于正文；空范围不会在同一次按键下退化为全文复制。`/` 搜索输入时 `y` 仍是普通字符 |
| 主视图 `Alt+↑` | 仅在空编辑框且未浏览历史时取回最近的未消费输入。恢复原始多行文本或 `/skill NAME`，光标置末尾，不再次记入历史。普通 `↑`/`↓` 不变。终端需发送带 Alt 修饰的方向键 |
| 主视图 `Esc`、`Ctrl+C` | 依次由打开的查看器或浮层、`/` 弹窗、编辑器处理。编辑器中忙时均取消本轮；空闲时 `Esc` 无作用，`Ctrl+C` 清草稿，空草稿时 1.5 秒内双按退出，不用于复制。残缺或超长鼠标帧不会吞掉非粘贴态的中断键 |
| `Ctrl+Z` | 非粘贴时在任何视图中把 Hanu 挂起为 shell 作业；`fg` 让它回到 shell 输出下方，`bg` 让进行中的一轮继续运行但不绘制（见**终端生命周期**） |
| `Ctrl+左键`（Ctrl+Click） | 主视图中 `Cmd`/`Ctrl`+点击由终端处理。查看器或浮层中的链接由 Hanu 打开：桌面直接调用 `open`（macOS）或 `xdg-open`（Linux），不经过 Shell。最多 4 个在途任务，满时提示忙，不排队。SSH、Linux 无图形环境或无法启动程序时改用 OSC 52 复制链接；启动后按退出结果更新状态行，非零或异常退出不复制，不覆盖较新的操作反馈 |
| `/rewind` 或 `/rewind ID`；`/branch NAME [ID]` | 打开已提交边界选择器（Enter 选择），或直接换头；创建/切换会话分支。ID 可为 `root`，不操作 Git |
| `/resume`；`/rename [NAME]` | `/resume`，以及不带会话 ID 的 `hanu --resume`（在会话头之后立即打开），打开本目录的会话选择器，按最近活动倒序排列，布局与 Claude Code 一致：顶部一条 `▔` 边线，`Resume session` 标题，搜索行（`⌕ type to search`），其下一行变暗显示范围（本目录名，即当前会话启动目录的最后一段，或 `all projects`；开启 `Ctrl+B` 时后接 ` · 分支名`），再往下每个会话占两行，会话之间空一行。第一行是名称或首条消息，超出窗口宽度时在完整字符处截断；第二行变暗，依次是最近活动时间（`3m ago`、`2h ago`，更早显示 UTC 日期）、该会话最近一次启动时的 Git 分支、角色（`agent` 不显示）、日志大小、`bg`（会话有已登记但未结算的后台任务）和状态。列表只读取每个日志开头到第一条用户消息为止的部分，长会话与短会话开销相同，最近活动时间取日志文件的修改时间。当前会话标为 `current`，在第一条消息或命名之前不列出；`hanu --resume` 切换到其他会话后，留下的空会话会保留，与启动 Hanu 后立即退出的情况相同；被其他运行中的 Hanu 占用的会话标为 `in use`；在另一稳定启动环境中创建、`--resume` 会拒绝的会话标为 `other env`；没有日志的会话标为 `incomplete`；这些会话都不可选，标题变暗。输入文字按名称、ID 或首条消息过滤；没有匹配时显示 `No sessions match "TEXT".`，底栏变为 `esc to clear`。`Esc` 先清空搜索，搜索为空时再关闭选择器。选择器是主屏幕底部的面板，盖住活动区和最新的对话行，关闭后这些行原样恢复；面板占满屏幕上最早几行以下的空间，会话较短时上方留出会话头及其下的空行（不足 41 列时为两行）；留给面板的行数不足 12 行时占满全屏。与主视图一样，面板不开启鼠标报告。`Space` 此时才读取所选会话的日志，只读到列表读取时的头节点，在全窗口视图中用主界面的单元格只读显示完整对话记录，从末尾开始，图片只显示名称、不读取文件，下方显示最近活动时间和消息数；`↑`/`↓`、`PgUp`/`PgDn`、`Home` 和 `End` 滚动，`Enter` 恢复该会话，`Esc` 回到列表。`Ctrl+R` 在第一行编辑所选会话的名称：`Enter` 在持有该会话日志锁时按 `hanu -n` 的规则保存，因此期间被其他 Hanu 占用的会话会被拒绝、标为 `in use`，底栏说明原因；`Esc` 取消；改名期间滚轮不移动正在改名的行；搜索条件随即作用于新名称。滚轮把选中项滚出视野后，`Enter` 和 `Space` 只把它滚回视野。`Ctrl+A` 在本目录与会话根目录下所有项目之间切换，保留搜索条件；此时第二行末尾显示每个会话的启动目录，家目录写作 `~`，过长时从左侧截断。`Ctrl+B` 只显示最近一次启动时位于当前分支上的会话；`Ctrl+W` 显示本仓库所有工作树的会话，即 `git_common_dir` 与当前值相同的会话。当前分支和 Git 目录取启动目录此刻的状态：选择器打开时由一个工作线程（不在终端线程上）按启动时的方式探测一次；探测找到仓库之前或探测失败时，沿用本会话最近一次启动记录的值。探测结果不改变屏幕上的任何内容，包括列表、选中项以及进行中的改名或预览；`Ctrl+B` 和 `Ctrl+W` 按下时才取当时已知的值。关闭选择器时不等待探测结束，探测结果随之丢弃。`Ctrl+B` 可与任一范围同时开启，并保留搜索条件。`Ctrl+A` 和 `Ctrl+W` 各自切换到自己的范围，再按一次回到本目录；底栏按当前显示的范围说明每个键的作用。两者中第一次按下的键读取所有项目的会话，每次打开选择器只读一次，之后的切换只过滤这份列表。开启 `Ctrl+W` 时与 `Ctrl+A` 相同，第二行末尾也显示启动目录。第二行完整保留时间、大小和状态：过长的分支先缩短，最少保留四列，然后才缩短目录；范围行同样先缩短分支，再缩短目录名。当前会话没有分支（HEAD 处于分离状态或不在仓库中）时 `Ctrl+B` 不起作用，不在仓库中时 `Ctrl+W` 不起作用，底栏说明原因。底栏用 Claude Code 的措辞列出这些按键，按窗口宽度换行。`Enter` 先重新检查所选会话的锁，并确认恢复流程接受其日志；若是其他项目的会话，还确认其启动目录仍然存在且仍对应同一项目。检查不通过时，当前会话继续，列表重新读取，该会话标为 `in use`、`incomplete` 或 `moved`，底栏显示原因。否则 `Enter` 按 `/exit` 的方式结束当前会话，丢弃与之同时读入的按键，再以本次启动的命令行替换当前进程：`--base-url`、`--api-key-env` 等参数全部保留，`-C` 改为绝对路径，其他项目的会话则改为该会话的启动目录，`-c`、`--resume`、`-n`、`--session-id`、角色和初始提示词换成 `--resume ID`，角色由会话恢复。新命令行还用 `--resume-project` 传入已检查的项目目录，该选项只由这次重新启动添加；若新进程的目录现在对应另一个项目则拒绝启动，`--json-events` 模式下输出 `ProjectMoved` 启动错误。`/rename NAME` 按 `hanu -n` 的规则（1 到 64 字节可打印文本，首尾不是空格）为当前会话命名，不带参数时显示当前名称 |
| `/bg`、`/bg ls`、`/bg cancel ID`、`/bg cancel all` | 使用 Responses 的交互式 Advisor 列槽和最近 16 个结果，或立即请求停止；all 同时禁止本批继续注册。状态栏空位显示 `bg` 数量，`/pager bg-…` 查看对应归档 |
| `/segment`、`/clear`、`/cancel` | 保持 head 并重置段；回到根；取消当前轮。都不撤销工作区文件 |
| `/compact [focus]` | 在历史末尾发送一条普通用户消息，请模型改写 `$HANU_CONTEXT_FILE` 来压缩上下文；带参数时附加 `Keep what matters for: <focus>`。宿主不做摘要，不改写历史，也不改系统提示。忙时与键入的消息一样排队 |
| `/usage`、`/cost` | 打开与 `/resume` 选择器相同布局的底部面板（顶部 `▔` 边线，上方保留会话头；剩余不足 12 行时占满整屏），含 `Session`、`Agents` 和 `Stats` 三页：`←`/`→` 或 `Tab` 循环切换，`↑`/`↓`、`PgUp`/`PgDn`、`Home`、`End` 滚动，`Esc` 或 `q` 关闭。Session 直接读取视图计量值，与进度面板的数字同源，不另行累加：费用（按限额输出的格式显示精确金额；有响应缺少目录单价时显示 `—`，供应商未报告缓存用量时带 `~`）、缓存命中率（缓存 token 除以输入 token）、已完成响应数，按模型分行列出当前谱系的用量；模型没有单价时加注 `* no price for MODEL; set it in the model catalog`。会话导出的 JSON 在 `usage_by_model` 中按模型汇总同一批响应。Agents 按 `hanu usage --agents SID` 的方式读取本会话全部运行目录下的 worker 用量文件，每次打开该页及按 `r` 时在工作线程上重新读取（首次读完前显示 `loading…`，关闭面板会取消读取）：每个 worker 一行，按启动时间排序，列出短运行 ID、状态、模型、轮数、费用和其下 worker 的费用（未知时显示 `—`），最后是汇总轮数和费用的 `total` 行。无法读取或无效的条目跳过，合计显示 `—*` 并加注 `* unreadable entries skipped; total unknown`；没有 worker 的会话显示 `no worker runs in this session`。各列按最宽的单元格定宽，金额不截断；窄面板依次省略 children、模型、轮数和状态列；过长的模型名按剩余宽度截断，最窄时截断运行 ID。Stats 按 `/resume` 中 `Ctrl+A` 的方式列出会话根目录下的全部会话，在一个工作线程上逐条读取每个日志，只保留合计（读完前显示 `loading…`，关闭或重新打开面板会取消读取），统计所有分支上已完成的响应，按每条响应记录的模型归类。因此 Stats 统计日志记录的响应，包括已回退的分支；运行限额还计入失败尝试报告的用量，这部分不写入日志。含坏行的日志跳过并计数（`2 sessions unreadable`）；未以换行结尾的最后一行是运行中的 Hanu 尚未写完的记录，直接跳过。页面显示最近 52 周的热力图，每个 UTC 日一格，按输入加输出 token 着色（无用量为 `·`，`░▒▓█` 按当日用量占最高一日的四分位），宽度不足 60 列时省略；其下是会话数、活跃天数、总费用（范围内没有任何响应有单价时显示 `—`），以及每个模型的输入、缓存、输出 token、费用和占比。`r` 按响应时间在全部时间、7 天和 30 天之间切换。窄面板按宽度截断模型名，先省略占比列，再省略缓存列。 |
| `/theme [name]` | 指定或重载主题。省略参数按 `main` → `moon` → `dawn` → `mist` → 按名称排序的用户主题循环。Tab 补全使用同一列表（去重，最多 64 项）；只在本地重绘，不入队、不写会话或配置 |
| `/context`、`/skill NAME`、`/help` | 查看已提交投影；请求模型使用已索引的 Skill；查看交互帮助 |
| `/retry [on\|off\|status]` | 切换或查询当前自动重试策略 |

查看器中的选区锚定折行后的虚拟行，沿用正文布局，按完整字素簇高亮和抽取；去掉卡片框线与填充，拼回软折行及折行处的空白，保留硬换行。表格按逻辑行、列槽抽取，列内合并软折行，列间用 TAB 分隔，保留空列和空行。流式修改或替换块使该块及后续行定位失效，触及失效区的选区整体取消并提示，不复制残片；未受影响的历史选区保留。计时变化导致命令裁剪或吸顶组头遮住选中行时同样取消；仅图标变化不取消。滚动快照以净化文本重叠定位，无法唯一确认正文锚时退回命令行并提示。

正文显示将 TAB 展开成四个空格。`/copy` 系列与浮层整段 `y` 保留净化后的原始 TAB，换行统一为 LF。渲染与 `/copy code` 共用围栏规则：最多缩进三个空格，反引号围栏的说明中不能再含反引号。复制经 OSC 52 请求终端写入剪贴板，原文上限 `1 MiB`，超限不发送。状态行反馈发送结果，实际写入取决于终端授权。

纯文本 `-p` 不读取 stdin，只将最终回答写入 stdout。会话头、工具记录、预算、诊断和中间回答写入 stderr。本轮失败或取消时，stdout 为空。可用 SIGINT 取消本轮。无 ID 的 `/rewind` 选择器和其他浮层仍仅限 TUI。

### 5.3 `herdr-core` (`hc`) 全特性原生契约（同构兼容 `rex` 与 Ghostty）

`src/term_proto/root.zig` 是不打开终端的纯编码器。TUI 输出 OSC 并能响应 `OSC 7501 ; ?`；headless 纯文本仅在 stdout 为 TTY 且可打开 `/dev/tty` 时发送 OSC。`--json-events` 不发送 OSC。

`--json-events` 从 stdin 每行读取一个只含一键的对象：`{"user":"文本"}`、`{"cancel":true}` 或 `{"control":"/rewind 3"}`。用户文本按原样处理，不解析为控制命令；空字符串和纯空白文本会被拒绝，不启动轮次。`control` 使用 headless 斜杠语法，包括 `/branch`、`/segment`、`/clear`、`/retry` 和 `/ack-effects`。无效输入只报告行号和原因，不回显内容。原始 `Esc` 和 `Ctrl+C` 字节不会取消 JSON 轮次；进程收到 SIGINT 仍会取消。

`--json-events` 从管道或文件读取到 EOF，不读取终端 stdin。stdin 为终端且指定 `-p` 时，首轮结束后退出。

首行 `{"start":{...}}` 报告协议版本、程序版本、会话 ID、模型、推理强度、角色和恢复状态。用 `--fork` 启动时，`resumed` 为 `true`，`forked_from` 为原会话 SID。其他启动方式下 `forked_from` 为 `null`，包括以后恢复该副本时。启动失败只输出 `start_error`，例如 `{"start_error":{"schema":2,"code":"MissingCredential","message":"missing credential; no request sent"}}`。`-p PROMPT` 立即启动首轮。各轮共用一个会话，可沿用同一 WS 段。写入 `result` 即结束本轮，导航和空闲状态在此之后。读到 EOF 后，Hanu 完成本轮，再按顺序处理队列；控制命令不产生 `result`。

如果调用带有说明，`tool_call` 事件会在 `args.command` 之外列出 `args.description`。

空闲时，接收用户消息即预定下一轮，无需等控制器启动。紧随其后的取消请求会取消该轮，用户消息则作为该轮的 Steering。

使用 `--heartbeat 30s` 时，只有当前轮次连续 30 秒没有输出，Hanu 才发送心跳。阶段为 `model`、`tool`、`retry_wait` 或 `settling`。`elapsed_ms` 从本轮开始计时，`call_id` 最多保留 64 字节。纯文本模式向 stderr 写入 `[heartbeat] tool 1m35s · quiet 30s · turn 3`。JSON 示例：

```jsonl
{"heartbeat":{"turn":3,"phase":"tool","call_id":"c1","phase_ms":95000,"quiet_ms":30000,"elapsed_ms":1440000}}
```

`run` 返回后、写入 `result` 前，宿主为 `stop_reason` 不等于 `done` 的每一轮导出交接记录，包括 `EffectsUnknown`，不调用模型。`start.handoff_dir` 默认为会话的 `handoff/` 目录。用 `--handoff DIR` 指定目录，或用 `--no-handoff` 关闭导出。`result.handoff` 包含 `json` 和 `md` 两个路径，未导出时为 `null`。初始化失败时，`start.handoff_dir` 为 `null`。需要导出的轮次会在 `result.handoff_error` 和 stderr 警告中说明初始化或写入失败的原因。

```jsonl
{"result":{"schema":2,"turn":1,"status":"done","stop_reason":"done","effects_unknown":false,"error":null,"limits_crossed":[],"input_tokens":3,"output_tokens":2,"cached_tokens":0,"cost_microusd":12,"cost_own":12,"cost_children":0,"cost_total":12,"duration_ms":15,"session_id":"turn-session","head":4,"limits":null,"handoff":null,"handoff_error":null}}
```

- `turn`：当前进程内的轮次编号，从 1 开始。控制命令不增加编号。
- `status`：结束状态。完成为 `done`，请求被阻止为 `blocked`，取消为 `cancelled`，失败为 `error`。
- `effects_unknown`：若本轮因未查明的副作用而受阻，值为 `true`。Hanu 不会自动重跑相关操作。
- `stop_reason`：错误和用户取消优先于上限。只有本轮先前已执行过工具，且后续响应因传输中断（`.drop`）或 WS 关闭（`.closed`）而只收到部分内容、最终记为 `incomplete` 时，`result` 和两种格式的交接记录才报告 `stream_dropped_after_tool`，状态为 `error`。TUI 当场提示断连前工具已执行，恢复会话后只显示通用的未完成提示。因硬限制停止，或发布软限制提醒后正常完成时，按优先级依次取 `timeout`、`cost_limit`、`turn_limit`。最后一次响应未调用工具时，即使达到上限也可正常结束（`done`）。`limits_crossed` 列出本轮新达到的所有上限。

Token 数和 `cost_microusd` 汇总本轮各次请求。`limit` 和 `result` 都按微美元报告进程费用：`cost_own`、`cost_children`（worker 上报的自身和后代费用）、`cost_total`，未知值为 `null`。`duration_ms` 是单调时钟测得的本轮耗时。退出码取最后一轮的结果：成功（含软限制提醒）为 `0`，出错为 `1`，轮数或费用硬限制阻止请求为 `3`，未知副作用为 `4`，取消为 `130`。硬超时（`124`）或 SIGINT（`130`）结束进程时覆盖最后一轮的退出码；未启动任何轮次且正常读到 EOF 时退出 `0`。启动失败时，硬限制额度耗尽为 `3`，缺少凭据为 `77`，用法错误为 `2`，其他错误为 `1`。

| 特性 | 可观察行为 |
|---|---|
| OSC 7501 | 发送五种 `ProgramStatus` 的状态、可选 kind/msg；退出时另发 `term_proto.clear`。`hc get`、`hc wait`、`hc send --wait` / `--if` 可据此同步 |
| OSC 7 / OSC 2 | 启动或提交 cwd 后报告转义的目录 URI 和标题；换头恢复亦然。`herdr-core 0.1.17` 顶层 `cwd` 是启动目录；TUI 同步自身的前台 cwd，`hc get --json` 的 **`foreground.cwd`** 才反映已提交目录 |
| OSC 8 / OSC 52（仅 TUI） | 正文识别 `http://`、`https://`、`file://`；仅 Markdown 显式链接还可指向本地路径，按已提交 cwd 解析并转义。链接目标限 2048 字节，驻留池限 1024 条 / 512 KiB。裸链接剥离常见中英文句末标点，显式目标不裁剪标点，无效链接沿用外层样式。折行共用链接 ID；点击与悬停直接读 vaxis 单元格，重绘后按最近坐标校准指针，仅形状变化时发 OSC 22。复制是否生效取决于终端权限 |
| 首题与多行输入 | 首个 `idle` 在输入就绪的首帧绘制之后发出；可接收 `hc` 的首题投递。`hc send` 粘贴块先完整进入编辑器，最终 Enter 只提交一次 |
| `hc read --lines N` | 已提交的单元就在终端回滚缓冲区中，hc 直接读取，无需翻页拼接；这是读屏，不是会话日志 API。要取已发布谱系，使用 §3.1 的只读 `hanu session log <sid>` |
| 中断与退出 | 编辑器中忙时 Esc / 单次 Ctrl+C 取消本轮，不退出进程；空闲时 Esc 不退出，空输入上 1.5 秒内双 Ctrl+C 才退出。运行时先标记本轮结束，再发出 `done`，因此即使工作线程还在收尾，双按 Ctrl+C 也能退出。已有输入时第一次 Ctrl+C 清输入 |
| 宿主环境 | Bash 继承启动环境中的 `HC_*` / `REX_*`；不将这些宿主变量作为跨轮 `env_delta` 固化 |

---

## 6. 模块契约、有界资源与负空间审计表（硬不变量）

> 任何 PR 修改下述容量、预算或相位，必须同步更新本表。

### 6.1 编译期有界资源契约

| 模块 | 资源 | 编译期常量 / 默认上界 | 饱和/超限行为 |
|---|---|---|---|
| **L0 `feedback`** | 批末 `cwd` 字段（含前导空格）/ 拒稿诊断正文 | 各 `256 B` | 路径转义后放不下用 `cwd=?`，诊断回退短错码 |
| **L2 `engine`** | 邮箱 / Steering | `256` 个事件 / `16` 条消息 | 可舍弃预览，为控制和 worker 结束事件留位；Steering 满则拒入并提示 |
| **worker 用量** | 每次读取的文件数 / 单个文件大小 | `256` / `4 KiB` | 只读普通文件，不跟随符号链接。文件无效、过大或无法读取时，合计费用未知。同一次父进程运行的用量文件超过 256 个时，宿主发出警告，在 `limit` 事件和交接记录中标记 `ledger_truncated:true`。软限制按已读文件合计，硬限制按费用未知处理。 |
| **L3 headless JSON** | stdin 行 / 待处理 FIFO | 每行 `256 KiB`，解码后用户文本 `64 KiB` / `16` 行，另预读 1 行 | 拒绝过长输入并报告诊断；FIFO 满时保留下一个非取消输入，等待空位 |
| **L3 心跳** | 静默间隔 / 单行长度 | `1 秒`–`1 小时` / `256 B` | 轮次已变、锁忙、缓冲区非空或零超时 `POLLOUT` 检查未通过时跳过。只写一次，不重试，不改变文件描述符的阻塞模式。 |
| **headless 交接记录** | 命令 / 路径 / 单次 Git 探测 / 交接说明 | 最近 200 条 / 200 条 / 64 KiB、2 秒 / 32 KiB | `commands_omitted` 表示省略的命令数，`truncated` 表示路径列表是否截断。交接说明在 UTF-8 字符边界截断，末尾加 `[truncated]`。 |
| **L2 自动续算** | 每人类周期 ≤6 次逻辑请求，不受运行上限影响 | 最多 1 个合并提示、3 条快退时间记录 | 第六次可闭合已授权的工具，但 6/6 或熔断时拒绝新的自动 watch；未能跟进时清 WS 前缀，下一人类请求重放工具结果 |
| **L2 后台槽** | 预留 + 活动 + 未结算 ≤4，无等待池 | 每命令 UTF-8 ≤4096 B，必须指定 `--timeout-s`（1..86400 秒）；每调用 ≤16 操作、每批 ≤64，state/staging ≤8/64 KiB | 每项预留 128 B 投影空间；每份归档 ≤64 MiB，最多同时 256 MiB；四个采集器 payload 共 192 KiB，含前台 240 KiB，不含快照、栈、历史归档等 |
| **L2 `engine`** | 轮次扫描 / 邮箱回执 | 一个采集线程、一份独立持有的结果 | 首次派发工具或本轮结束时基线仍未就绪，返回 `scan incomplete`。进入下一轮或导航前取消未完成的采集，结果仍归原 head。回收后才能复用，退出时在输出后收取结果。 |
| **L1 `exec/turn_diff`** | 单次扫描 / Git 标准输出 / 变更路径 / 变更数据 | `.awake` 时钟 `2 秒` / 每条命令 `64 KiB` / `1,024` 条 / `16 MiB` | 拒绝不完整的状态列表。超时、路径或数据超限、Git 错误或扫描期间发生竞争时，快照不可用。每批最多对 512 个临时文件计算哈希。 |
| **L1 `exec/turn_diff`** | 文件大小 / 单份补丁 / 补丁合计 / 文件列表 | 两端各 `1 MiB` / `64 KiB` / `256 KiB` / `200` 个文件，原始列表和编码后的元数据各 `64 KiB` | 对超限的脏文件只比较大小、修改时间和可执行位，有变化时标为 `unknown`。大文件和二进制文件不保留内容。补丁超限时保留行数，列表超限时只保留完整条目。 |
| **L3 TUI 本轮文件** | 折叠显示的文件 / 每个文件的行数 / 复制的差异片段 | `5` 个文件、折行后 `5` 行；`Ctrl+O` 中全部显示 / 沿用上方 L1 补丁上限 | 路径转义控制字节；差异片段去掉控制序列和 SGR。恢复的轮次只显示日志中的标题，不含差异片段。 |
| **L1 `exec/sink`** | 采集器 payload（非进程 RSS） | `48 KiB` = 4 KiB head + 12 KiB tail + 32 KiB preview | 超 `16 KiB` 或 `200` 行尽力归档原始字节；邮箱的 UTF-8 预览副本另计 |
| **L1 `exec/bash`** | 超时 / 候选 `env_delta` | 默认 `120s`、最多 `86400s` / `64 KiB`、`512` 条 | 超时/取消按 PGID 发 TERM，再升级 KILL 并回收；delta 超限**整份候选快照作废**，保留上一份，不截断提交 |
| **L3 `mcp`** | 格式化输出 / 命令期限 | `4 MiB` / `ls` 和 `show` 为 `30 秒`，`call` 为 `60 秒` | 缓冲后输出，超限不输出残缺 JSON。各服务共享期限。收到 SIGINT 或 SIGTERM 时按 §3.4 清理。 |
| **L3 config** | `mcp_servers` | 每个配置文件 `64 KiB`，最多 `16` 个服务 | 名称须唯一并匹配 `[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`。联系服务前拒绝无效定义。 |
| **L1 `mcp`** | 参数 / 单行 / 命令累计 stdout / 嵌套 / 列表 | `64 KiB` / `1 MiB` / `4 MiB` / `128` 层 / `32` 页且最多 `256` 个工具 | 拒绝超限、非法 UTF-8 和无效 base64，不截断 JSON。 |
| **L1 `mcp`** | 命令期限（单调时钟） | 列表 `30 秒`，调用 `60 秒`，含启动和协商 | 进度消息不延长期限。超时取消并回收，见 §3.4。 |
| **L1 `provider`** | Bash `description` | `160 B` | 将连续的控制字符和空白字符合并为一个空格，去掉首尾空格，按 UTF-8 字符边界截断。结果为空则省略该字段。 |
| **L1 `provider`** | 使用 SSE 或 WS 的 Responses、使用 SSE 的 Chat | Kimi 每次请求最多输出 `16,384` 个 token。SSE 每行、每个事件的数据各限 `1 MiB`，每条流的事件数据合计限 `16 MiB`，输出项最多 `1,024` 个 | 超限按协议错误处理。SSE 的数据大小包括连接 `data` 字段的 LF。 |
| **L1 `provider`** | WS 软/硬/空闲/心跳；重试 | 默认 `45m/53m/8m/25s`；`max_attempts <= 64`（默认 11），`max_delay_ms <= 300000`（默认 60000） | 只在请求边界切段；握手降级、退避和快速失败的条件见 §3.2 |
| **L1 `store`** | 草稿与最终闭合投影 | `8 MiB` | 草稿拒绝后保留 `.rejected`（超长草稿只保存已读的有界前缀）；原基线加本轮也放不下时不推进 head，见 §2.2 |
| **L3 `config`** | Skills 索引（不是扫描时间上限） | `64` 条 / `160` 字符每条 | 有序、去重；`hanu skill list` 对截断给出提示 |

### 6.2 显式负空间清单

| # | 绕过 / 边界场景 | 闭合策略 |
|---|---|---|
| 0 | 崩溃后前台未决 intent 或无本地所有权的 `pending_bg` | 有未决操作或结果未知时，`--fork` 拒绝复制，即使原会话还在运行。`EffectsUnknown` 禁止发送、换头和重跑；不从 staging、未发布行、PID 或日志猜测终态。`start` 报告 `unknown_effects` / `unknown_bg` 和 `auto_rerun:false`。受阻轮次报告 `effects_unknown:true`；若为最后一轮，退出 `4`。核实外部进程与工作区后，`/ack-effects` 清除两类未知、推进 epoch，不改 head、不撤销。已发布结果不重复结算。 |
| 1 | 子进程用 `setsid` 等方式显式脱离 PGID | 首版自由允许自主后台；PGID 回收覆盖所有未显式脱离的子孙树，不误杀宿主机其他进程。 |
| 2 | `/rewind` 不回滚工作区 Git/文件 | 仅回退 `EventTree`、`working/context.jsonl`、`ShellSnapshot` 与 WS 链，弹窗明示不改工作区文件。 |
| 3 | WS/SSE 中途断连（已有部分输出或参数） | 默认 `retry_on_midstream_drop = true`。即使此前已执行过工具，也只丢弃本次的部分响应，在预算内重试。如果重试已关闭、次数已用完或 WS 关闭码不允许重试，则记录 `model_turn(status = .incomplete)`。 |
| 4 | `cook-router` 重启 / `store: false` 缓存丢失 | L0+L1 持有完整 `WorkingSnapshot` 与 `blobs/`，收到 `previous_response_not_found` 后，在预算允许且所选私有引用通过 §2.2 的校验时开新段全量重放。 |
| 5 | 模型写坏 `working/context.jsonl` 或孤立 `call_id` | 仅在闭合历史上校验，失败留 `.rejected` 并回滚，诊断回传模型自修正。 |
| 6 | 命令覆盖或清除 `EXIT` trap，或 `exec` 绕过状态捕获 | 正常尾声不另采集；未得到完整捕获时保持上一有效 `ShellSnapshot`，绝不污染 `$?` 与输出。 |
| 7 | 非导出局部 shell 变量/函数不跨轮保留 | 仅持久化 `cwd` 与导出环境变量（`export`/`PATH`/`.venv`），防止 completion 函数膨胀快照。 |
| 8 | 借重启、复制会话、换头、本地控制或伪造可编辑历史补额度 | `--fork` 不补额度，也不解除熔断。计数与闩锁不随谱系移动。不从历史、轮数或空闲状态重建授权；启动及 `--resume` 均未武装。`/cancel`、`/segment`、导航、退出、提供方终局错误清除提示并解除武装；查看 `/bg`、`/theme`、`/retry`、`/ack-effects` 等均不补额。 |
| 9 | 运行硬限制 | 不额外调用模型。收到用量前，最后一次请求可能已超支。本地限制只能尽力执行，不能防篡改。需要严格限额时，请在网关设置预算。 |
| 10 | worker 凭据 | 用户单独指定 worker 密钥。所有 Bash 命令都能读取它。过滤环境变量不能替代沙箱。Bash 子进程仍可通过 Linux 的 `/proc/<pid>/environ` 或 macOS 的 `ps` 读取父进程的环境变量。如果模型把 worker 密钥复制到另一个导出的变量中，会话就会把该值记录在 `env_delta` 中。 |
| 11 | `tools/call` 答复丢失 | 不重试，在命令诊断中标记 `effects_unknown`。RPC 错误只报告方法和错误码，不暴露服务返回的消息或数据。 |
| 12 | 终端停在原始模式或 Alt-Screen | 退出、SIGTERM、SIGHUP、`Ctrl+Z` 以及 `/resume` 重新启动前都走同一个可重复调用的收尾函数，先于 shutdown 的等待执行，并忽略写入错误；行规程不会被恢复第二次。panic 时经 vaxis 尽力重置基本模式。SIGKILL 和已经断开的终端不在保证范围内。 |

---

## 7. Zig `0.17.x` 源码布局与已验收里程碑

### 7.1 目录树（花括号列出同目录的文件；测试和禁止导入夹具略）

```text
build.zig                    # 组装 DAG、可选 TUI、单测与负编译守卫
build.zig.zon                # 固定的 libvaxis 懒依赖
src/
├── model/{types,context,prompt,feedback,task}.zig                           # L0：值、谱系、投影、反馈、任务
├── store/{files,session,handoff,inventory}.zig                              # L1：持久化、交接与只读会话清单
├── provider/{probe,common,codec,chat,segment,transport,wire_ws,wire_sse,catalog}.zig    # L1：API 编解码、传输与目录观测
├── exec/{bash,sink,snapshot,turn_diff}.zig                                  # L1：执行与快照
├── mcp/{root,rpc,stdio}.zig                                                 # L1：MCP stdio 客户端
├── runtime/{engine,queue,background}.zig                                    # L2：控制、邮箱与后台槽
├── app/{main,cli,objects,output}.zig                                        # L3：CLI 语法、对象命令、MCP 装配与输出
├── config/{config,mcp,skills,models,advisor,cache,files}.zig                # L3：配置、MCP 定义、模型目录与 Skills
├── term_proto/root.zig                                                      # L3：OSC 编码
├── headless/root.zig                                                        # L3：纯文本 / JSONL
└── tui/{app,region,cells,view,slash,ui,command,input,render_text,overlays,progress,todo,selection,find,pager,markdown,media,theme}.zig # L3：交互前端
```

### 7.2 已验收里程碑（M0 → M3）

| 里程碑 | 实现与验证边界 |
|---|---|
| M0 | 锁定模块图、依赖与配置优先级；编译真实 libvaxis 和探针。缺凭据时 `probe` 返回 SKIP，不是鉴权成功 |
| M1a | 事件树、单写者事务、Bash 快照及有界采集；用跨重启执行和归档原始字节验收 |
| M1b | WS/SSE 共享编解码/预算，headless 驱动同一控制者；以对端实收帧和真实 Bash 启动次数验证围栏 |
| M2 | Alt-Screen 编辑器（已由 §5.2 的内联区域取代）、卡片、滚动、状态协议；在私有 PTY / hc server 验证首题、粘贴、翻页、Steering 和中断 |
| M3 | 分支与换头、`/context`、Pager、恢复；验证运行中取消和重放、TTL 切段、握手降级及保存的宿主遥测 |

---

## 8. 附录：未来设想（M4，尚未实现）

V0–V1 **严禁提前写任何空壳接口或未用配置项**；以下扩展在 M4 仅利用既有边界自然生长：
- **Plugins / Hooks / RPC（L3 新增 `hanu_ext`）**：绝不内嵌 JS/Lua/WASM VM。能力插件 = Skill+CLI 或 MCP；Hooks 区分默认异步只读 `Observer`（有界并发 4、超时 10s、不阻塞主干）与显式 opt-in 硬超时（3s）同步 `pre_turn_inject`（结果必须入 `EventTree` 保 Rewind 确定性）/ `pre_exec_gate`；外部编排/ACP 直接复用 L2 同一 `Command / DomainEvent` 协议。

---

## 9. 已定部署默认值（M0–M3）

1. **网关**：默认 `http://127.0.0.1:8317/v1`，请求 `/v1/responses`，从 `HANU_API_KEY` 取 Bearer token；普通会话默认 `transport=auto`、`store=false`。`hanu probe --model ID` 读取同一模型目录。`auto` 模式下，Responses 分别探测 WS 和 SSE，Chat 仅探测 SSE。每种传输只尝试一次，时限 20 秒，不执行 Bash。探测结果包含 API、传输方式和用量，Kimi 还显示 `writes`。任一探测失败时退出码为 `1`，缺少凭据时不连网，退出码为 `77`。
2. **会话位置**：选择 XDG 用户数据目录而非项目内目录，按启动目录的规范绝对路径哈希隔离（§3.1）。`.hanu/config.json` 是项目配置，不是会话库。
3. **分段窗口**：软 TTL `2700s`、空闲 `480s`、工具硬护栏 `min(soft+480, 3300)s`。这是客户端边界策略，不保证上游连接一定存活；连接先失效时按 §3.2 处理。
