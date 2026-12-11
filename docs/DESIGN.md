# Hanu 架构设计文档（V2 · 分层同构收敛版）

> **定位**：结合 [FreeHand](https://github.com/microsoft/FreeHand) 的极简高自主权模型契约、[The Harness Playbook](https://stencil.so/blog/harness-playbook) 的统一状态树与确定性对账、以及 [`daeuniverse/honk`](https://github.com/daeuniverse/honk) 的严格单向分层同构纪律，用 **Zig `0.17.0` + `libvaxis`** 构建轻量、低延迟、高信息密度且原生适配 **`herdr-core` (`hc`)** 的 Agent Harness。

---

## 0. 架构裁决序与反膨胀红线

1. **实证热路径性能豁免（唯一例外） > 同构合一（默认最高） > 函数式核心 / 指令式外壳**。
2. **零 Wire 倒灌 & 零反向依赖**：OpenAI Responses 字段（`previous_response_id`、`prompt_cache_key`、`encrypted_content`）、HTTP/WS 细节、`libvaxis` 类型与终端转义符严禁渗入 L0/L2 控制核心；编译期由 `build.zig` 模块 DAG 强制锁死。
3. **零假抽象 & 零伪双模**：不写 1-impl 转发壳（如包装 `libvaxis` 的自定义 `Canvas`）、不造偶发模式开关（如 `inline|alt` 双布局引擎）、不暴露内部队列/缓冲大小为配置项、不往生产代码塞 `*_with` 测试钩子、零全局可变状态。
4. **旁路不否决主干**：TUI 渲染与遥测落盘绝不阻塞 WS 心跳或 Bash 管道。
5. **V0 Non-Goals（首版自由）**：无命令审批弹窗、无沙箱拦截笼、无 20 个特化工具、无黑盒自动压缩、无嵌入式脚本 VM。

---

## 1. L0–L3 严格分层同构架构（由 `build.zig` 编译期锁定）

收敛为 **4 层 / 6 核心模块**（对齐 `honk` 的 `IR → Dataplane → Control → Frontend/App` 四平面；L1 数据面只收窄 Option struct，**零依赖 `config`**）：

```mermaid
graph TB
    subgraph L3["L3 · app & frontend (装配 · 配置 · 同构前端 · 终端协议)"]
        MAIN["main.zig · config.zig\nCLI / 配置合并 / Skills 扫描 / DI 装配"]
        TUI["tui (直接使用 libvaxis)\nAlt-Screen 视口 · BashCard · Editor · Footer"]
        HEAD["headless\n纯文本 / JSONL 事件流前端"]
        TP["term_proto\n纯函数 OSC 7501 / OSC 7 / OSC 2"]
    end

    subgraph L2["L2 · runtime (唯一核心控制面)"]
        ENG["hanu_runtime (engine.zig)\n单线程状态机 · 单一 EventQueue · Epoch Fencing\nDOM-Diff reconcileTo() · Steering"]
    end

    subgraph L1["L1 · dataplane (三大互相零依赖 I/O 数据面)"]
        STR["hanu_store\nsession.jsonl · meta.json · 单内容寻址 blobs · working/context.jsonl"]
        PROV["hanu_provider\nOpenAI Responses 同构编解码 · 纯分段状态机\nWS 帧载体 / SSE 帧载体"]
        EXEC["hanu_exec\n真 bash -c + ShellSnapshot 事务 · PGID\n有界 48KiB Head+Tail+Spill Sink"]
    end

    subgraph L0["L0 · model (零 I/O 纯领域内核)"]
        MOD["hanu_model\nEventTree · WorkingContext 纯物化/校验\nShellSnapshot · ProgramStatus · MeterSnapshot · Prompt"]
    end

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
| **L0** | `hanu_model` | `honk-ebpf-common` + IR | 封闭 ADT、强类型 ID、`EventTree`（仅 5 种语义节点）、纯函数 `materialize`/`validate`、`ShellSnapshot`、`ProgramStatus`、`MeterSnapshot`、FreeHand ~200 词 Prompt | 仅 `std` | **零 I/O**、零 `std.Io`、零 OpenAI 字段（无 `response_id`/`segment_id`/`prompt_cache_key`）、零 `libvaxis`、零转义符 |
| **L1** | `hanu_store`<br>`hanu_provider`<br>`hanu_exec` | `honk-outbound` + `honk-nfqueue` + 持久化 | 三大**互相零依赖**的数据面：持久化与内容寻址 Blob；Responses 协议栈与 WS/SSE 分段；真 `bash -c` + `ShellSnapshot` 执行与有界输出采集。全部仅接收窄 `Opts` 值结构。 | `L0` + `std` | 互相零依赖；**零依赖 `config`**；不读写 `EventTree`；不私藏跨 Epoch 会话策略 |
| **L2** | `hanu_runtime` | `honk-core` 控制面 + 代际注册表 | 唯一可变状态持有者：单一有界 `EventQueue`、**Epoch Fencing**、内联 `reconcileTo()` 对账、Steering 队列、权威派生 `ProgramStatus` 与同步前端观察者分发。 | `L0` + `L1` | **零 `libvaxis` 依赖**、零转义符、不持第二套事件队列 |
| **L3** | `hanu_app`<br>(`config` / `term_proto` / `tui` / `headless` / `main`) | `honk-config` + `observe` + UI/CLI 入口 | 分层配置加载与 Skills 扫描、纯函数 OSC 7501/7/2 编码、直接使用 `libvaxis` 的偏 `omp` TUI、Headless 前端、DI 装配。 | `L0`–`L2`（仅 `tui` 依赖 `libvaxis`） | 不直接发网络请求或起业务子进程、不改写 `EventTree`、不包装假 `libvaxis` 转发壳 |

### 1.1 五大同构合一与唯一实证性能豁免

- **五大同构合一**：
  1. **WS 与 HTTP SSE**：100% 共享 `provider/codec.zig` 与 `provider/segment.zig`，差异仅限于极薄字节载体（`wire_ws` / `wire_sse`）。
  2. **TUI 与 Headless**：共享同一 `L2.Runtime` 与同一 `L3.term_proto`（OSC 7501/7/2），内核零 `if (is_tui)` 分叉。
  3. **推进 / `ContextEdit` / `/rewind` / `--resume` / WS 重放**：全部收敛为 L0 单一纯函数 `materialize(tree, head)`。
  4. **模型 `[meter ...]` 与人类 TUI Footer**：同一 `L0.MeterSnapshot` 的两个纯渲染视图。
  5. **内容寻址存储**：`ContextEdit` 快照与 provider `opaque_blobs` 共用 L1 单一 `blobs/<sha256>` 存储；TUI 实时流与模型截断结果共用 L1 单一 `exec/sink.zig`。
- **唯一预挂牌的性能豁免位**：
  - **`L1 exec/sink.zig`（`KEEP(性能豁免)`）**：固定 `48 KiB` 上界（`4 KiB` head + `12 KiB` tail + `32 KiB` preview 环），超出 `16 KiB` 或 `200` 行无缝流写 `artifacts/call_<id>.log`。满足三门槛：硬内存防 OOM 上界、仅隔离字节载体不裂语义、显式常数预算。
  - *(注：`L3 tui` 使用标准 Zig `frame_arena.reset(.retain_capacity)` 与简单的按宽缓存折行切片，属语言惯用写法，不构成破同构豁免。)*

---

## 2. L0：纯领域内核与分层真源模型（`hanu_model`）

### 2.1 纯净的不可变事件树（仅 5 种语义节点）

移除传输层瞬态事件（WS 切段属于 L1 `provider` 瞬态链路，不污染会话历史树）：

```zig
pub const NodeId = enum(u64) { root = 0, _ };
pub const Epoch = enum(u64) { initial = 1, _ };
pub const BlobHash = [32]u8;

pub const EventNode = struct {
    id: NodeId,
    parent_id: ?NodeId,
    ts_ms: i64,
    kind: NodeKind,
};

pub const NodeKind = union(enum) {
    session_init: SessionInit,     // initial_shell: ShellSnapshot, model, prompt_hash
    user_message: UserMessage,     // text, source: enum { prompt, steer }
    model_turn: ModelTurn,         // reasoning_summary, assistant_text, tool_calls[],
                                   // opaque_blobs: []BlobHash, usage, cost_usd, status
    tool_exec: ToolExec,           // call_id, name, command, effective_cwd, timeout_s,
                                   // exit_code, timed_out, cancelled, head_tail_output,
                                   // total_bytes, spill_path, duration_ms, next_shell: ?ShellSnapshot
    context_edit: ContextEdit,     // prev_hash, next_hash, snapshot_blob: BlobHash,
                                   // items_before, items_after, est_tokens_delta
};

pub const ShellSnapshot = struct {
    cwd: []const u8,
    env_delta: []const EnvEntry,   // 相对启动 base_env 的导出变量增删 (set/unset)
};

pub const ProgramStatus = union(enum) {
    idle,
    working: struct { msg: ?[]const u8 = null, progress: ?u8 = null },
    done: struct { msg: ?[]const u8 = null },
    blocked: struct { kind: enum { permission, question, auth }, msg: ?[]const u8 = null },
    @"error": struct { msg: ?[]const u8 = null },
    clear,
};

pub const LinkStatus = struct {    // 通用链路遥测 (不暴露 OpenAI 字段给 L0)
    transport: enum { ws, sse, disconnected },
    segment_seq: u32,
    age_s: u32,
    soft_ttl_s: u32,
};
```

### 2.2 分层上下文：闭合历史物化不变量（修复开放 `call_id` 竞态）

- **`working/context.jsonl` 严格只物化「已闭合的历史轮次」**（截至上一完整 Turn 结束；不包含当前正在执行的 `ModelTurn` 与未返回的 `tool_call`）：
  ```jsonl
  {"id":"i001","kind":"user","tokens_est":42,"text":"排查 ws 重连边界并补测试"}
  {"id":"i002","kind":"assistant","tokens_est":180,"opaque_ref":"9f2a...","text":"先查分段状态机。","tool_calls":[{"call_id":"fc_01","name":"bash","args":{"command":"rg segment src/"}}]}
  {"id":"i003","kind":"tool_output","call_id":"fc_01","tokens_est":920,"output":"...","meter":"[meter ...]"}
  {"id":"i004","kind":"note","tokens_est":55,"text":"[summary] 已定位问题，旧日志已剪。"}
  ```
- **执行时序（100% 无条件闭环校验，天然兼容单/多并列工具调用）**：
  1. 本轮 `ModelTurn` 产出 1..K 个 `tool_call`，执行前 `working/context.jsonl` 保持为**已闭合历史**（记录 `pre_hash`）。
  2. 顺序执行本轮全部 `bash` 调用（每次可读写 `$HANU_CONTEXT_FILE`）。
  3. 全部调用完成后统一检测 `post_hash != pre_hash`：
     - 用 L0 纯函数 `validateWorkingContext()` 做无条件全称校验：合法 JSONL + 封闭 `kind` + **每个 `tool_call.call_id` 必有且仅有 1 个匹配 `tool_output.call_id`** + `opaque_ref` 存在或为空。
     - **合法**：写入 `blobs/<post_hash>`，追加 `ContextEdit` 节点（排在本轮 `ModelTurn` 之前入树或以新快照为基线再挂本轮结果），通知 L1 `provider` 前缀已变更；随后追加本轮 `ModelTurn` + `ToolExec[]` 并重新物化 `working/context.jsonl`。
     - **非法**：备份损坏稿至 `working/context.jsonl.rejected`，原子恢复原文件，将简洁诊断附加到最后一条 `tool_output` 交由模型自修复。
- **Opaque Blob 水合**：OpenAI `store: false` 下体积庞大的 `reasoning.encrypted_content` 仅存 L1 `blobs/<sha256>`，文件里只放短十六进制前缀句柄 `"opaque_ref"`。模型保留该行 → L1 `provider/codec.zig` 自动水合原密文；模型删行或改为 `note` → 干净丢弃。

### 2.3 FreeHand 极简 Prompt 与双向 Meter

- **System Prompt（~200 词，`model/prompt.zig`）**：仅陈述 `cwd`/`os`/`shell`、唯一工具 `bash(command, timeout_s?, cwd?)`、`$HANU_CONTEXT_FILE` 的 JSONL 格式与原子写/配对规则、`[meter ...]` 读法，以及（如有）L3 扫描传入的紧凑 Skills 单行索引（每条 `<= 160` 字符、上限 `64` 条）。
- **双向 `MeterSnapshot`**：L0 唯一真源同时渲染给模型的 `[meter ctx=24.3k/200k(12%) in=18.2k(cached=15.0k,82%) out=1.1k cost=$0.041 turn=6 elapsed=42s link=ws#2(14m/45m) ctx_file=...]` 与 TUI Footer。

---

## 3. L1：三大独立 I/O 数据面（`hanu_store` · `hanu_provider` · `hanu_exec`）

### 3.1 `hanu_store`：单内容寻址存储与崩溃一致落盘

```text
<session_root>/<session_id>/
├── session.jsonl                  # EventTree 追加写 (启动容错截断半行)
├── meta.json                      # 原子 rename (head, status, model, usage, cost, context_edits, cwd)
├── working/
│   ├── context.jsonl              # 已闭合历史投影 (原子 rename)
│   └── context.jsonl.rejected     # 校验失败保留稿
├── blobs/<sha256>                 # 统一内容寻址存储 (ContextEdit 快照 + Provider Opaque Blobs)
└── artifacts/call_<call_id>.log   # 超大 bash 输出可读归档 (供模型 rg/sed 查阅)
```

### 3.2 `hanu_provider`：OpenAI Responses、本机 `cook-router`、WS 自然分段与统一自动重试

内部五组件：`codec.zig`（纯 JSON 编解码，WS/SSE 100% 共享）· `segment.zig`（纯状态机，**同构合一管理分段决策与自动重试退避，绝不写两套重试循环**）· `wire_ws.zig`（`std.Io` RFC 6455 客户端 + 并发 Ping/Pong）· `wire_sse.zig`（`std.Io` SSE 行解析器）· `transport.zig`（`auto` 协商 WS→SSE 降级 + 可中断退避休眠 + Epoch 标注）。

- **OpenAI 状态严格私有在 L1 `provider`**：`previous_response_id`、`prompt_cache_key`（由 `session_id` 派生以保切段后前缀缓存局部性）、WS 连接打开时间戳全部由 `provider/segment.zig` 持有，绝不泄漏到 L0。
- **自然分段（Natural Segmentation）四级触发（纯函数 `decideSegment(state, now_ms, trigger)` 裁决）**：

| 优先级 | 分段原因 | 判定条件 | 安全边界动作 |
|---|---|---|---|
| **P1 主动最佳** | 用户轮次软滚动 | 用户发起新轮次时 `age >= ws_soft_ttl_s`（默认 45m）或 `idle >= ws_idle_ttl_s`（默认 8m） | 静默关闭旧 WS、开新 WS，`previous_response_id = null` 全量重放 `WorkingSnapshot`（带同一 `prompt_cache_key`）。 |
| **P2 主动硬护栏** | 自主多轮工具安全切段 | 连续工具循环中 `age >= ws_hard_guard_s`（推导为 `min(ws_soft_ttl_s + 480, 3300)`，默认 53m） | 在 `response.completed` 与当前 `bash` 完成后、下一次 `response.create` 前主动切段，绝不在 60m 硬上限流式中途撞墙。 |
| **P3 语义主动** | 前缀变更 | L2 通知 `ContextEdit`、`/rewind`、`/branch` 或 `/model` | 重置 `previous_response_id = null`，下一轮以瘦身后的 `WorkingSnapshot` 开新段（与 FreeHand 自裁剪正反馈）。 |
| **P4 被动兜底** | 异常 / 强中断 | `websocket_connection_limit_reached`、`previous_response_not_found`、断连、`Esc` 强中断 | ① 首 delta 前出错：走下方**统一自动重试与退避状态机**，开新段全量重放，连续 WS 握手失败按 `ws_fallback_threshold` 降级 HTTP SSE；② 半流断连：默认落盘 `ModelTurn(status = .incomplete)` 不静默重放副作用（仅当显式开启 `retry.retry_on_midstream_drop` 且尚未执行工具时，丢弃未提交半轮后重试）；③ `Esc` 中断：立即终止休眠、有序关闭并重建 WS 防止残帧污染。 |

- **统一自动重试（`Auto-Retry`，同构内建于 `segment.zig`）**：针对本机 `cook-router` / `cliproxy` 常见上游瞬时繁忙（如 HTTP `503 auth_unavailable`、`429`、`529`、上游分组切换）提供可配置、可观测、可随时中断的退避重试：
  - **错误精确分类（零静默吞错）**：
    - *可自动重试*：HTTP `408 / 429 / 500 / 502 / 503 / 504 / 529`、错误码 `rate_limit_exceeded / server_error / overloaded / auth_unavailable / websocket_connection_limit_reached / previous_response_not_found`、TCP 建连/重置/TLS 超时、WS 异常关闭（`1001/1006/1011/1012/1013`）及首 delta 前 EOF。
    - *立即快速失败（绝不空等退避）*：HTTP `400`（除上述两个 WS 状态码）、`401`、`403`、`404`、`422`（`invalid_request_error` / `context_length_exceeded`）。
  - **退避算法**：指数退避 `min(max_delay_ms, initial_delay_ms * backoff_factor^(attempt-1))` + 可选 Full Jitter；当 `respect_retry_after = true` 时尊重服务端 `Retry-After` 头（并受 `max_delay_ms` 钳制，防止异常长头挂死）。
  - **可中断与 `herdr-core` 状态联动**：退避等待期间发出 `ProviderEvent.retrying { epoch, attempt, max_attempts, wait_ms, reason }` → L2 保持 `ProgramStatus = .working(msg = "retry 2/8 in 4s (503)")`（不提前发 `error` 误唤醒 `hc wait`），TUI 实时显示倒计时；用户按 `Esc`/`Ctrl-C` 或 `/rewind` 递增 `active_epoch` 后 `< 10ms` 立即打断休眠；仅当重试耗尽或 `retry.enabled = false` 才落到 `ProgramStatus = .@"error"`。
- **并发保活**：`wire_ws.zig` 在独立 `std.Io` 任务中持续收帧并每 `25s` 发 Ping/Pong，长耗时 `bash` 绝不饿死 WS 心跳。
- **`cook-router` 零摩擦适配**：默认支持明文 `http://127.0.0.1` / `ws://127.0.0.1`，`ws_url` 自动从 `base_url` 推导（`http->ws` / `https->wss` + `/responses`），`transport = auto` 遇 `400/404/426/501` 自动平滑降级 HTTP SSE，默认 `store = false`（随时可本地全量无损重放）。

### 3.3 `hanu_exec`：真 `bash -c` + 宿主托管 `ShellSnapshot`（方案 C）与有界 Sink

- **唯一工具 Schema**：`bash(command: string, timeout_s?: int [1..86400, default 120], cwd?: string)`。
- **L1 可替换契约**：`(base_env, ShellSnapshot, CommandSpec) -> (ToolExecResult, ?NextShellSnapshot)`。
- **非登录 `bash -c` + 原生 `execve`/`chdir`（修复 `bash -lc` 覆盖 `.venv` `PATH` 漏洞）**：
  1. Hanu 启动时采样一次 `base_env`（自然保留用户 `PATH` 及 `HC_TERMINAL_ID` / `HC_TERMINAL_SOCKET` / `REX_BLOCK`）。
  2. 每次执行：在 `spawn` 时通过 OS 原生 `chdir(effective_cwd)` 与 `execve(base_env + snapshot.env_delta + HANU_*)` 注入环境（**零 shell 转义注入、零 `/etc/profile` 重置 `PATH`**），运行非登录 `bash -c <wrapper>`，子进程 `setpgid(0, 0)`，`stdin = /dev/null`。
  3. 退出捕获：wrapper 在正常尾声（+ 防重入 `EXIT` trap 兜底提前 `exit`/`set -e`）把 `pwd` 与 `env -0` 写入宿主私有临时状态文件，绝不碰 `stdout`/`stderr` 与 `$?`。
  4. 事务提交：过滤瞬态变量（`_`/`SHLVL`/`PWD`/`OLDPWD`/`PPID`/`BASHPID`/`EUID`/`UID`/`HANU_*`）算出紧凑 `env_delta`（上限 `64 KiB` / `512` 条）；**仅正常退出时提交 `NextShellSnapshot`**，超时或 `Esc` 强杀（`SIGTERM(-pgid) -> 2s -> SIGKILL(-pgid) -> waitpid`）事务丢弃未提交状态，零脏 shell。
- **有界输出 Sink（`exec/sink.zig`，性能豁免位）**：单次调用常驻内存 `<= 48 KiB`，超 `16 KiB` 或 `200` 行顺序落盘至 `artifacts/call_<id>.log` 并在输出末尾附完整路径。

---

## 4. L2：单一核心控制面与代际围栏（`hanu_runtime`）

合并原 `engine.zig` 与 `reconciler.zig` 为**单一内聚模块 `runtime/engine.zig`**：

- **单一事件队列（`EventQueue`, cap = 256）**：`Transport Worker`、`Exec Worker` 与前端输入统一投递到此队列；主线程单线程无锁执行 `engine.step(ev)`，并在同一循环末尾批量同步通知前端（零第二重 `DomainEvent` 队列、零跨线程锁争用）。
- **Epoch Fencing（代际围栏）**：任何 `Esc` 中断、`/rewind`、`/branch`、`/clear` 或切段重试均递增 `active_epoch += 1`；L1 异步事件在入口首行校验 `if (ev.epoch != self.active_epoch) return;` 直接丢弃迟到帧与僵尸退出信号。
- **内联声明式对账 `reconcileTo(target_head)`**：统一处理 Rewind / Branch / Resume / Cancel：
  1. 递增 `active_epoch`；
  2. 取消在飞模型流 + 回收活跃 `bash` PGID；
  3. 调用 L0 `materialize(tree, target_head)` + L1 `store.syncWorkingContext` 原子覆写 `working/context.jsonl`；
  4. 从 `root -> target_head` 恢复最新已提交 `ShellSnapshot`（若 `cwd` 变化触发 `cwd_changed` → L3 `OSC 7`）；
  5. 通知 L1 `provider` 重置前缀链（`previous_response_id = null`）；
  6. 清空 `steering_queue`、切 `ProgramStatus = .idle` 并通知前端重绘。
- **Steering 排队**：忙碌时用户提交进入有界 `steering_queue`（cap = 16），在下一轮 Turn 边界自动合入 `UserMessage(source = .steer)`。

---

## 5. L3：同构前端、偏 `omp` 的 `libvaxis` TUI 与 `herdr` 全特性

### 5.1 配置极简化（`config.zig`，仅保留必要配置项 + `retry` 块）

优先级：`CLI flags > 环境变量 > .hanu/config.json > ~/.config/hanu/config.json`（同时支持 `--auto-retry` / `--no-auto-retry` / `--retry-max <N>` / `--retry-max-delay-ms <MS>` 与 TUI 内 `/retry [on|off|status]`）；内部队列/缓冲上界均为编译期常量，不污染配置面：

```json
{
  "base_url": "http://127.0.0.1:8080/v1",
  "api_key_env": "HANU_API_KEY",
  "model": "gpt-5.4",
  "reasoning_effort": "medium",
  "transport": "auto",
  "store": false,
  "ws_soft_ttl_s": 2700,
  "ws_idle_ttl_s": 480,
  "retry": {
    "enabled": true,
    "max_attempts": 8,
    "initial_delay_ms": 1000,
    "max_delay_ms": 30000,
    "backoff_factor": 2.0,
    "jitter": true,
    "respect_retry_after": true,
    "retry_on_midstream_drop": false
  },
  "skills_dirs": ["~/.agents/skills", ".hanu/skills"],
  "extra_headers": {}
}
```

### 5.2 单一权威 `libvaxis` TUI（删伪双模、删假转发壳）

经核对 Zig `libvaxis`（原生支持 Zig `0.17` `std.process.Init` + `std.Io`）：`vx.render()` 是标准全屏网格 Cell Diff 引擎（无 Go-vaxis 的 primary-screen append 活区）。因此 Hanu 采取**唯一权威 Alt-Screen 虚拟视口模式**（对齐 Pi 1.0+ `fullscreen` 默认架构），并在 `tui/` 内**直接使用 `vaxis.Window` / `vaxis.Style` / `vaxis.Key`**（零 1-impl 转发壳，L0–L2 已物理隔绝 `libvaxis`）：

```text
┌─ Hanu ── /data/code/Hanu (main) ─────────────────────────── gpt-5.4 · medium ─┐
│  ┃ you                                                                        │
│  ┃ 帮我检查 ws 重连后 previous_response_id 失效的边界条件并补测试                │
│  ▸ Thinking (1.8s · 312 tok) [Ctrl+T 展开]                                     │
│  ╭─ $ rg -n "previous_response_id" src/ ───────────────────── ✓ 0 · 0.04s ───╮ │
│  │ src/provider/segment.zig:42:  last_response_id: ?[]const u8 = null,       │ │
│  ╰───────────────────────────────────────── 14 lines (Ctrl+O 展开 / 回车全屏) ─╯ │
│  ── ✂ Context edited: 38.4k → 12.6k (-67%) · ↻ WS seg#2 ─────────────────────  │
├───────────────────────────────────────────────────────────────────────────────┤
│ > Enter 发送 / 忙碌时排队 Steer · Shift+Enter 换行 · / 命令与 Skill 补全        │
├───────────────────────────────────────────────────────────────────────────────┤
│ gpt-5.4 │ WS seg#2 14m/45m │ ctx 12.6k/200k 6% ▓░░░░░ │ cache 84% │ $0.038   │
└───────────────────────────────────────────────────────────────────────────────┘
```

- **高信息密度单 `bash` 呈现**：流式 `BashCard`（参数流式即现骨架 → 运行期 10 行滚尾视口 + spinner + 计时/超时 → 结束短输出内联、长输出自动折叠摘要 + 尾 4 行，出错保留尾 12 行，支持 `Ctrl+O` 原地折展与全屏 Pager）；纯函数 `tui/render_text.zig` 负责 SGR 颜色安全透传（剥除破坏终端状态的 CSI/OSC）、Unified Diff 着色与增量 Markdown 排版。
- **渲染纪律**：主循环排空当前就绪事件后再执行单次 `vx.render()`（天然合并高频流式 delta + DECSET 2026 同步输出零闪烁）；每帧临时内存走 `frame_arena.reset(.retain_capacity)`；空闲态 0% CPU；退出 Alt-Screen 后在主屏打印 1 行会话摘要与 `hanu --resume <id>` / `hanu log <id>` 命令。

### 5.3 `herdr-core` (`hc`) 全特性原生契约（同构兼容 `rex` 与 Ghostty）

由 L3 共享纯编码器 `src/term_proto.zig`（仅依赖 L0，零 `libvaxis`，TUI 与 Headless 共用）实现：

| `herdr-core` 特性 | Hanu 确定性实现 |
|---|---|
| **OSC 7501 Program Status** | 随 L2 `ProgramStatus` 即时发射 `ESC ] 7501 ; state=<idle\|working\|done\|blocked\|error\|clear>:app=hanu[:kind=...][:msg=<b64>] ESC \`；退出 `defer` 必发 `clear`；兼容 `OSC 7501 ; ?` 查询。使 `hc get`、`hc send --wait`、`hc send --if idle\|working`、`hc wait --children all` 全程零轮询精准驱动。 |
| **OSC 7 实时目录 + OSC 2 标题** | 联动 `ShellSnapshot.cwd`，启动、`bash` 中 `cd` 及 `/rewind` 时立即发射 `OSC 7`（`file://<host><cwd>`）与 `OSC 2`。 |
| **`hc run <first_message>` 零丢消息** | 首版自由无隐藏信任弹窗；完成渲染进入事件循环后才发射首条 `state=idle:app=hanu`，保障 `first_message.sent == true`。 |
| **`hc send` & Bracketed Paste** | 原生开启 `CSI ?2004h`：多行粘贴整块入编辑器，紧随 `Enter` 立即提交；`working` 态自动进 `steering_queue`。 |
| **`hc read --lines N` 零卡顿** | ① 完整上报 OSC 7501（`working` 时 `hc` 按契约立即返回不卡）；② Alt-Screen 视口在 **1 帧（`< 16ms`）** 内响应 `PageUp`/`PageDown`/SGR 1006 滚轮，彻底避免 25s 超时 `[hc] incomplete`；③ 另提供 `hanu log <sid>` 供脚本 O(1) 直读完整文本。 |
| **`hc interrupt` 防误杀** | `working` 态 `Esc` 或单次 `Ctrl-C` 均只停当前 Turn/PGID 回 `idle` 绝不退出；`idle`/`done` 态 `Esc` 永不退出，空输入 `Ctrl-C` 须 **1.5s 内双击**才退出。 |
| **`HC_*` 透传 & 遥测 `meta.json`** | `base_env` 完整保留 `HC_*` / `REX_*` 给子 `bash`；`meta.json` 原子记录 `status`/`turn_count`/`usage`/`cost_usd`/`context_edits`/`cwd`。 |

---

## 6. 模块契约、有界资源与负空间审计表（硬不变量）

> 任何 PR 修改下述容量、预算或相位，必须同步更新本表。

### 6.1 编译期有界资源契约

| 模块 | 资源 | 编译期常量 / 默认上界 | 饱和/超限行为 |
|---|---|---|---|
| **L2 `engine`** | `EventQueue` / `steering_queue` | `256` 条 / `16` 条 | 主循环批量排空合并渲染；Steering 满则拒入并提示 |
| **L1 `exec/sink`** | 单次 `bash` 常驻 RAM | `48 KiB`（4K head + 12K tail + 32K preview） | 超 `16 KiB` 或 `200` 行无缝流写 `artifacts/call_<id>.log` |
| **L1 `exec/bash`** | `timeout_s` / `ShellSnapshot.env_delta` | 默认 `120s`（上限 `86400s`）/ `64 KiB`（`512` 条） | 超时 `SIGTERM(-pgid) -> 2s -> SIGKILL` 不提交快照；`env_delta` 超限截断告警 |
| **L1 `provider`** | WS 软/硬/空闲/心跳 · 自动重试硬顶 | 软 `45m` / 硬护栏 `53m` / 空闲 `8m` / Ping `25s` · `max_attempts <= 64`（默认 `8`）/ `max_delay_ms <= 300000`（默认 `30s`） | 自然边界切段；可重试瞬时错按指数退避+抖动重试，连续 WS 握手失败 `3` 次降级 HTTP SSE；不可重试错立即 fail-fast |
| **L1 `store`** | 单次上下文编辑文件上限 | `8 MiB` | 超限拒绝解析、留 `.rejected` 并恢复原文件 |
| **L3 `config`** | Skills 索引上界 | `64` 条 / `160` 字符/条 | 超限截断并告警 |

### 6.2 显式负空间清单

| # | 绕过 / 边界场景 | 闭合策略 |
|---|---|---|
| 1 | `bash` 内 `nohup`/`setsid` 脱离 PGID | 首版自由允许自主后台；PGID 回收覆盖所有未显式脱离的子孙树，不误杀宿主机其他进程。 |
| 2 | `/rewind` 不回滚工作区 Git/文件 | 仅回退 `EventTree`、`working/context.jsonl`、`ShellSnapshot` 与 WS 链，弹窗明示不改工作区文件。 |
| 3 | WS/SSE 半流断连（已有部分输出/参数） | 默认 `retry_on_midstream_drop = false`：落盘 `ModelTurn(status = .incomplete)` 绝不静默重复副作用；即使开启也仅允许在尚未发出工具调用副作用时丢弃半轮后重试。 |
| 4 | `cook-router` 重启 / `store: false` 缓存丢失 | L0+L1 持有完整 `WorkingSnapshot` 与 `blobs/`，收到 `previous_response_not_found` 自动开新段全量重放。 |
| 5 | 模型写坏 `working/context.jsonl` 或孤立 `call_id` | 仅在闭合历史上校验，失败留 `.rejected` 并回滚，诊断回传模型自修正，绝不发注定 400 的请求。 |
| 6 | 命令覆盖 `trap EXIT` 且显式 `exit` 绕过状态捕获 | 正常尾声优先采集；两者均被覆盖时保持上一有效 `ShellSnapshot`，绝不污染 `$?` 与输出。 |
| 7 | 非导出局部 shell 变量/函数不跨轮保留 | 仅持久化 `cwd` 与导出环境变量（`export`/`PATH`/`.venv`），防止 completion 函数膨胀快照。 |

---

## 7. Zig `0.17.0` 精简目录树与实施路线

### 7.1 目录树（17 个核心源码文件，比 V1 削减近半）

```text
build.zig                    # 编译期强制 L0 -> L1 -> L2 -> L3 模块 DAG
build.zig.zon                # 唯一第三方依赖: libvaxis (Zig 0.17)
src/
├── main.zig                 # [L3] CLI 解析、子命令 (tui / headless / log) 与 DI 装配
├── root.zig                 # 聚合单测与 std.testing.fuzz 入口
├── model/                   # [L0] 零 I/O 纯领域内核 (hanu_model)
│   ├── types.zig            # IDs, EventTree, ShellSnapshot, ProgramStatus, MeterSnapshot, Command/Event
│   ├── context.zig          # WorkingItem, materialize(), validateWorkingContext()
│   └── prompt.zig           # FreeHand ~200 词 Prompt + Skill 索引拼装
├── store/                   # [L1] 持久化数据面 (hanu_store)
│   ├── session.zig          # session.jsonl 追加恢复 + meta.json 原子写
│   ├── blobs.zig            # 统一内容寻址 blobs/<sha256>
│   └── working.zig          # working/context.jsonl 原子物化、哈希探测与 .rejected 回滚
├── provider/                # [L1] OpenAI Responses 协议栈与分段数据面 (hanu_provider)
│   ├── codec.zig            # [纯函数] Responses JSON 编解码 (WS/SSE 100% 共用)
│   ├── segment.zig          # [纯状态机] 自然分段决策 (Soft-TTL / Hard-Guard / ContextEdit / Fallback)
│   ├── wire_ws.zig          # [薄载体] std.Io RFC 6455 客户端 + 并发 Ping/Pong
│   ├── wire_sse.zig         # [薄载体] std.Io HTTP SSE 行解析器
│   └── transport.zig        # auto 协商、退避重连与 Epoch 标注
├── exec/                    # [L1] 真 bash -c + ShellSnapshot 数据面 (hanu_exec)
│   ├── sink.zig             # [性能豁免] 48 KiB Head+Tail+Preview 环 + artifacts 溢出落盘
│   └── bash.zig             # PGID、execve/chdir 注入、状态后捕获与超时/取消升级链
├── runtime/                 # [L2] 核心控制面 (hanu_runtime)
│   └── engine.zig           # 单线程状态机、单一 EventQueue、Epoch Fencing、内联 reconcileTo()、Steering
├── config.zig               # [L3] 分层配置 (9 项) + Skills SKILL.md frontmatter 扫描
├── term_proto.zig           # [L3] 纯函数 OSC 7501 / OSC 7 / OSC 2 编码 (tui/headless 共用)
├── headless.zig             # [L3] 无 TUI 同构前端
└── tui/                     # [L3] 偏 omp 的 libvaxis 同构前端 (直接使用 vaxis，零转发壳)
    ├── app.zig              # TUI 循环、Alt-Screen、Bracketed Paste、防误杀 Esc/Ctrl-C、快捷键
    ├── render_text.zig      # [纯函数] SGR 安全净化、Unified Diff 着色、增量 Markdown 折行
    ├── widgets.zig          # Viewport、可折叠 BashCard、多行 Editor、Meter Footer
    └── overlays.zig         # /rewind 树选择器、/context 检查器、日志 Pager
```

### 7.2 分阶段原子里程碑（M0 → M3）

| 里程碑 | 范围 | 验收与消融标准 |
|---|---|---|
| **M0：骨架与接口探针** | `build.zig` 锁死 L0–L3 编译期 DAG；引入 Zig `0.17` 兼容 `libvaxis`；实现 `config.zig` + 本机 `cook-router` Responses WS/SSE 最小探针。 | `zig build test` 通过；验证反向跨层 `@import` 编译期报错；实测本机 `cook-router` WS 帧、`store: false` 与 `usage` 语义。 |
| **M1：L0–L2 + Headless + Skills 闭环** | `model/`、`store/`、`provider/`（同构 `codec`+`segment`+`wire_ws`/`wire_sse`）、`exec/`（`bash -c` + `ShellSnapshot` + 48KiB `sink`）、`runtime/engine.zig`、`term_proto.zig`、`headless.zig`、`config` Skills 扫描。 | 单测 + `std.testing.fuzz` 覆盖 RFC 6455、SSE、闭合历史 `validateWorkingContext`、`ShellSnapshot` 增量过滤、OSC 7501 编码、`segment.zig` 100 步时钟仿真；实跑验证 `.venv`/`cd` 跨轮延续、超时回滚快照与模型自裁剪触发自然分段。 |
| **M2：偏 `omp` 的 `libvaxis` TUI + `herdr` 联调** | `tui/app.zig`、`render_text.zig`、`widgets.zig`（含 `/skill` 补全、Steering、防误杀中断）。 | 真终端零闪烁、CJK 对齐、空闲 0% CPU；**真 `herdr-core` (`hc`) 实测通过**：`hc run --bg ... hanu "<first_message>"`、`hc get` 实时 7501 + OSC 7 `cwd`、`hc send --wait`、`hc send --if working`、`hc read --lines 60` 秒翻不卡、`hc interrupt` 边界不误杀。 |
| **M3：Rewind / Branch 与对抗边界加固** | `tui/overlays.zig`（`/rewind` 树、`/context`、Pager）、`/branch`、`/segment`、`--resume` 恢复、WS 断连/60m 上限回归矩阵。 | 演练运行中 Rewind（杀 PGID + Epoch Fencing 丢弃迟到帧 + 重建 `context.jsonl` + 回滚 `ShellSnapshot` 发 OSC 7 + 重置 WS 链）；模拟 `websocket_connection_limit_reached` & `previous_response_not_found` 无感重建与 SSE 降级。 |

---

## 8. 附录：V1 远期扩展挂点（M4，不污染 V0–V1 活跃 DAG）

V0–V1 **严禁提前写任何空壳接口或未用配置项**；以下扩展在 M4 仅利用既有边界自然生长：
- **MCP（L1 新增 `hanu_mcp`）**：宿主持久连接池（stdio / Streamable HTTP）+ 会话 UDS `$HANU_CONTROL_SOCK`，默认由模型经 `bash` 调用 `hanu mcp list/schema/call`（**0 `tools[]` Token Tax**，UDS 断开即发 `notifications/cancelled`，大输出自动走 `exec/sink.zig`）；仅对用户显式 `pin_native` 工具按 L0 既有 `ToolCall.name` 同构直出。
- **Plugins / Hooks / RPC（L3 新增 `hanu_ext`）**：绝不内嵌 JS/Lua/WASM VM。能力插件 = Skill+CLI 或 MCP；Hooks 区分默认异步只读 `Observer`（有界并发 4、超时 10s、不阻塞主干）与显式 opt-in 硬超时（3s）同步 `pre_turn_inject`（结果必须入 `EventTree` 保 Rewind 确定性）/ `pre_exec_gate`；外部编排/ACP 直接复用 L2 同一 `Command / DomainEvent` 协议。

---

## 9. 进入 M0 前的 3 个确认项

1. **本机 `cook-router`**：默认地址/端口、鉴权头，以及是否支持 `ws://.../v1/responses`？
2. **会话落盘目录**：默认放项目内 `.hanu/sessions/` 还是 `~/.local/share/hanu/sessions/<project-hash>/`？
3. **WS 默认分段窗口**：默认 `ws_soft_ttl_s = 2700`（45m）/ `ws_idle_ttl_s = 480`（8m），上游是否有更短的连接上限？
