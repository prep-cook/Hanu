**简体中文** | [English](../../en/rfc/feedback-rsi-v2.md) · [设计索引](../DESIGN.md)

# Hanu 反馈与递归自改进架构（RFC v2）

**状态：** 评审草案，取代 [RFC v1](https://paste.catmint.cc/2026-12-28/ac5319f3-ccdb-4612-84c6-921b1c26ce08/Hanu%20Feedback%20%26%20RSI%20Architecture%20%28RFC%20v1%29/hanu-feedback-rsi-design.md) 作为讨论稿。**基线：** `v0.1.0-alpha.6`（`bca6e7a`）。除明确标为基线的行为外，接口和数据格式都是提案，不是已发布功能。第 1–3 阶段明确最小文件属主、输入与脱敏基线（§3.1、§5.2）；第 6 阶段的插件、CLI 与 MCP 安全设计仍另议。

**评审请求：先批准第 1–3 阶段，交付可追溯的反馈和可重复的比较实验。** 只有当实验能区分真实改进、回归和证据不足时，才开始把模型适配写入日常运行配置。即使后续阶段不做，前三阶段也能独立用于排查问题、比较模型和验证 Hanu 自身的改动。

## 1. 目标与决策

Hanu 优化的是模型的工作方式：在给定项目、任务、模型和推理强度下，哪一种提示词、Skill 或工具组合能更可靠地完成任务？不训练模型权重。一次改进可以是增加一条规则，也可以是删掉一个已无帮助的插件，或证明不应该改动。

| 决策 | v2 约定 |
|---|---|
| 1A · 记忆与生效 | 保留。Advisor 可直接记录有证据的判断。改变实际行为的绑定、提示词、插件或代码，仍需验证与人工确认。 |
| 2A/B · 触发 | 保留手动与自选自动两种方向。先交付手动；自动只发起有预算的分析、产生提案，不自动生效。 |
| 3A · 可见范围 | Agent 仅加载当前模型适用的配置。Advisor 按需查询各模型的能力摘要，标明项目、样本和不确定性。 |
| 4A · 衡量 | 任务结果、操作摩擦、资源开销分别记录。完成响应、没有报错或无人反馈都不能证明任务成功。 |
| 5A · 验证 | 历史记录用于提出假设。只有从相同初始状态出发的对照实验，才支持适配效果比较。 |
| 6A · 发布 | 实验报告必须指向具体基线、候选内容、测试集和目标。发布切换一个版本；撤回也留下新记录。 |

**贯穿示例。** 用户反馈「精简上下文后丢了构建约束」。即使工具退出码为零、JSONL 合法、全程没有中断，任务仍可能失败。先找到受影响的历史片段，再把“保留构建约束”和“确实完成精简”写成两个独立检查。候选规则如果只让模型不再编辑文件，第二个检查会失败。

## 2. 谁记录、谁判断、谁验证

```mermaid
flowchart TD
    J[Published journal] --> E[Episode view]
    F[Feedback log] --> E
    E --> A[Advisor + rsi Skill]
    M[Capability memory] --> A
    A --> M
    A -->|propose| P[Candidate]
    A -->|no change or need evidence| L[Experiment history]
    P --> V[Paired evaluation]
    T[Frozen cases and checks] --> V
    V --> R[Experiment receipt]
    R --> H[Review]
    H -->|approve| B[Active profile binding]
    B --> N[Next eligible run]
    N --> J
    R --> L
    H --> L
    L --> A
```

遵循 [§0 功能准入](../design/0-philosophy.md)和 [§1 分层](../design/1-layers.md)。只有宿主能可靠观察、保存或约束的部分进入核心。模型负责解释和提案，不在 Zig 中写入“三次失败就改提示词”这类策略。

| 位置 | 职责 |
|---|---|
| L0 `hanu_model` | 定义可选的来源字段、反馈目标和纯提示词组装。无文件访问、无诊断策略。 |
| L1 `hanu_provider` | 将各协议响应转换成统一的可选观测值，不访问模型记忆。 |
| L1 `hanu_store` | 反馈追加、只读扫描、版本和实验记录。复用 journal 校验与 Stats 的 fork 去重；不调用模型。 |
| L2 `hanu_runtime` | 由运行时所有者冻结请求配置和反馈目标，在发布时关联节点；向前端提供只读查询和命令。 |
| L3 应用与前端 | 解析配置、选择不可变配置快照、展示反馈和报告。CLI 经 runtime 访问 store，不给 TUI 增加 config 或 store 依赖。 |
| 官方 `rsi` Skill 与外部评测程序 | Advisor 聚类、诊断和提案。评测程序驱动现有 headless 接口，执行预先确定的检查，独立写出结果。 |

常规请求不扫描全库，不等待反馈落盘，不调用评审模型。诊断可以选择 `no_change`、`need_evidence` 或 `propose`。一次实验原则上只改变一个因素。必须同时改动的组合按一个整体评估，不单独归功于其中某一项。

## 3. 从反馈定位到证据

### 3.1 反馈日志与目标

在 [§3.1 数据根目录](../design/3-dataplanes.md) 下使用 `feedback/<project_key>.jsonl`。项目键沿用启动目录规范绝对路径的摘要。跨项目的 Hanu 产品意见写入 `feedback/_global.jsonl`，不是所有项目反馈的副本。每行带版本和校验值。以下为省略外层封装、缩短标识符的示例。

```json
{
  "type": "feedback", "id": "fb-19", "ts_ms": 1798430000000,
  "source": "human", "rating": "down", "kind": "unknown",
  "note": "The offline build requirement disappeared after trimming.",
  "target": {"type": "tool_call", "project_key": "p1", "session_id": "s1",
             "node_id": 42, "call_id": "call-7"},
  "observed": {"head": 45, "branch": "main"}
}
```

- `source` 为 `human | advisor | eval`；`rating` 为 `up | down | note`；`kind` 为可选归类 `unknown | model | prompt | plugin | project | hanu_bug | other`。用户无需先诊断根因。反馈目标和提交时看到的 `head` 是两个字段。
- 目标为 `session`、`episode`、`model_turn`、`tool_call` 或 `host`。模型目标必须指向实际 `model_turn`；工具目标指向已发布的工具节点并核对 `call_id`。从目标节点读取模型和配置，不用当前选择补历史空缺。分支名是当时的显示信息，不是主键。
- 空闲时 `/fb` 默认选当前分支最近一次可定位的用户任务，展示目标供改选。运行中由所有者在接收时冻结 `(run_id, turn_seq)` 与可用的调用标识，先记 `pending`，再追加 `bind` 关联发布节点。取消、崩溃或目标未发布时保留为 `unbound` 或待核对，不猜上一个或下一个 `head`。未绑定反馈可读，但不算入模型统计。
- `resolution` 引用 `fb_id`，状态为 `triaged | promoted | rejected | reverted | wontfix`，可带 `proposal_id` 与说明。状态按日志顺序折叠，`triaged` 和 `reverted` 仍为未关闭。关闭反馈不改写评分或任务结果。会话删除后保留反馈并标记 `missing_evidence`。
- 每个反馈文件有独立的短写锁，追加、去重和轮转用同一把锁，不获取会话写锁。相同提交 ID、相同内容重试返回原回执，内容冲突报错。读者忽略未完成尾行，写者在锁内处理残尾，中段校验失败则报告损坏。仅同步落盘后才报告 `saved`。队列满、写失败或退出时未保存必须明确告知用户。
- **最小安全与脱敏基线（第 1–3 阶段）。** `feedback/`（以及 `models/` 等数据根下新建子目录）使用权限 `0700`，日志分段、路由描述文件与导出文件使用权限 `0600`，并通过 `hanu_ownership` 校验已打开的文件描述符（当前有效用户拥有、单硬链接、不跟随符号链接）。`export` 与 `mine` 脱敏 `private_env` 中的环境变量名和值（以及当前凭据和非空 `extra_headers` 值），且排除 `blobs/` 与 `credentials`。

### 3.2 接口

```text
# 第 1 阶段
/fb + [note]                /fb - [note]                /fb [bug|model] [note]
hanu [--run-purpose normal|eval|rsi] ...
hanu feedback add SID [--node ID] --rating up|down|note [--kind K] [--note TEXT]
                      [--acceptance accepted|rejected]
hanu feedback list [--project|--all] [--since DURATION] [--open] [-f table|json]
hanu feedback show FB_ID [-f json]
hanu feedback resolve FB_ID --status STATUS [--proposal ID] [--ref REF]
hanu feedback export [--project|--all] [--since DURATION] [--open] [-f jsonl|md]

# 第 2 阶段
hanu feedback mine [--project|--all] [--since DURATION] [--model ID] [-f table|json]
hanu feedback export ... --include-implicit

# 第 3 阶段
hanu --prompt-overlay FILE ...
```

命令与参数仅在所属阶段引入（§8）：`/fb`、`--run-purpose`、headless `feedback` 输入以及 `hanu feedback add / list / show / resolve / export`（仅显式反馈）属于第 1 阶段；`hanu feedback mine` 与 `export --include-implicit` 属于第 2 阶段；`--prompt-overlay FILE` 属于第 3 阶段。无参数 `/fb` 打开目标选择。第 1 阶段只需保存任务起点和观测时的结束节点，第 2 阶段再派生完整片段。CLI 未指定节点时只选最近的已发布任务，找不到则要求明确目标。默认在当前项目查询。Headless 接收单键 `feedback` 输入；显式 `node_id` 指当前会话已发布节点，省略时使用与 TUI 相同的冻结规则。示例：

```json
{"feedback":{"id":"fb-20","rating":"down","kind":"unknown","node_id":42,"note":"Missing build constraint"}}
```

单独输出 `feedback_ack`，包含提交 ID、保存结果和绑定状态；不启动轮次、不生成 `result`、不增加模型请求计数。只为使用此输入的客户端输出该回执。具体协议变更随实现写入 [§5.3](../design/5.3-herdr.md)。

### 3.3 Episode：派生一次用户任务

`ModelTurn` 是一次模型响应。`Episode` 是用户评价的任务片段。它是可重建视图，不增加 `EventTree` 节点，也不把日志当作完整工作区快照。

1. 沿已发布谱系，以 `source=prompt` 且没有 `shell` 的用户消息开始。后续模型响应、工具结果和 `steer` 属于这个片段；用户 `!` 命令回执不单独开任务。后台结果按来源关联，不能归给恰好正在运行的下一个任务。
2. 优先使用宿主记录的轮次结束边界。从第 1 阶段起，当一次前台轮次在发布至少一批前台节点后结束时，宿主追加一条带校验和的 `turn_end` 日志注解（`nodes: []`，沿用与 [`turn_files`](../design/3-dataplanes.md#turn-file-records) 相同的发布后注解帧格式，不增加 `EventTree` 节点，也不推进 `record_tip`），记录 `head`、`origin`（`human | auto`）和 `stop_reason`。同一已发布前台 `head` 至多有一条 `turn_end` 注解。崩溃时尽力而为缺失该注解或无此注解的旧会话，退回为以下一个独立请求前的最后节点或观测截止点截断，注明 `inferred` 或 `open`。独立唤醒（`origin=auto`）和归属不明的节点单列。截止点、`completed` 或终端 `done` 都不等于任务验收。
3. 每条路径用 `(project_key, session_id, start_node, end_node)` 定位，开放片段额外带观测截止点。分叉后分开呈现各路径；聚合按 [Stats 的已发布批次哈希链](../design/3-dataplanes.md) 去掉复制前缀。共享工作只计一次，继承同一任务的分支不作为独立实验样本。相同文本而来源不同的任务不合并。
4. 每个响应保留自己的配置。跨模型或跨配置的任务标为 `mixed`，可按响应分摊已知开销，不把整次结果归给最后一个模型。按 `run_purpose` 标明 `normal | eval | rsi`（默认 `normal`，通过单次运行的 `--run-purpose` 或 `HANU_RUN_PURPOSE` 传入，不写入 `config.json`；第 3 阶段的 `eval` 运行还会在独立的临时 `XDG_DATA_HOME` 中执行）。`eval` 与 `rsi` 不进入日常质量统计和自动触发。来源缺失的旧数据单独报告覆盖率。

### 3.4 分开报告结果、摩擦和成本

| 维度 | 可报告的值 | 不允许的推断 |
|---|---|---|
| 结果 | `verification`（pass、fail、unknown）；`acceptance`（accepted、rejected、unknown、mixed），保留来源与冲突 | 普通点赞不是测试通过；工具级差评不等于整项任务失败 |
| 摩擦 | 超时、被打断的响应、转向消息、失败调用序列、非当前路径上的工作 | 分支探索、补充需求或先写失败测试不等于能力不足 |
| 开销 | 已报告的 token、耗时、金额、人工介入次数及缺失数量 | 缺失不补零；不把已发布响应之和称为包含所有重试的账单 |

只有明确针对任务的 `--acceptance` 或同名结构化字段产生验收记录。与工具、宿主等目标组合时拒绝；同一任务出现相反结论则为 `mixed`。普通评分另列。报告 `pass / (pass + fail)` 时同时给出已验证数、总数、未知数和排除原因。`low_friction_episode` 仅描述观测，取代 v1 的 `clean_win`，不自动进入正例集。

**信号来源。** `timed_out`、`status=interrupted|incomplete`、`source=steer` 是节点事实。失败序列、命令前缀重复、低摩擦和变更频繁是带算法版本和参数的派生信号。离开当前谱系只叫 `off_lineage`，不推断用户撤销意图。`turn_files` 缺失或截断不能证明工作区未变。工具文本命中 `[context edit rejected:` 只算提示，只有结构化宿主记录才算确诊。`stream_dropped_after_tool`、`EffectsUnknown` 只用实际保留的宿主报告；不能从 `incomplete` 倒推。扫描损坏或未发布记录不贡献样本，报告跳过数量。

## 4. 模型身份、能力记忆与生效版本

### 4.1 分清请求时知道的内容和响应后看到的内容

| 标识 | 何时可知 | 用途 |
|---|---|---|
| `route_key` | 发请求前 | 对版本化的规范元组 `(normalized_base_url, api, profile?, wire_model)` 求摘要。模型目录按此索引，并在 `models/<route_key>/route.json` 中持久保存可读的反向映射（第 1 阶段，一次写入、不含凭据或请求头）；不同的请求别名仍保留原名。 |
| `served_model`、`system_fingerprint` | 收到响应后，可能缺失 | 记录服务端报告，不替换请求模型、定价或既有私有重放身份。 |
| `observed_era` | 事后判断 | 按时间、样本和行为探针提出的能力分期。允许更正、合并或判定不确定。 |
| `binding_rev`、`profile_hash` | 配置解析时 | 前者标识生效操作，后者标识实际适配内容。撤回可产生新版本号而复用旧内容。 |
| `effective_prompt_hash` | 本次提示词组装后 | 对实际组装的完整指令字节求摘要，包含工作目录、模式、项目指令和最终 Skill 索引；不包含普通对话历史。 |

`profile_hash` 覆盖组装格式版本、基础行为版本、角色、按顺序生效的规则和模型专属 Skill/插件内容摘要。排除时间、提案号、项目路径和证据引用。相同适配可跨项目比较，但仍按项目、任务类型、effort 和运行模式分层。项目指令不同会改变完整提示词摘要。文件内容变化即使不改变 Skill 索引文本，也应改变对应的适配摘要。

在 [ModelTurn](../../../src/model/types.zig) 上按阶段新增可选来源字段。**第 1 阶段新增五个可选字段：** `route_key`、`effective_prompt_hash` 和 `run_purpose`（`normal | eval | rsi`，来自 `--run-purpose` 或 `HANU_RUN_PURPOSE`，默认 `normal`，不写入 `config.json`）在发送前冻结；`served_model` 和 `system_fingerprint`（仅接受不超过 `128 B` 的可打印 ASCII 且不含当前凭据或非空 `extra_headers` 值，否则记为 `null`）在收到响应后补齐。后续阶段再按需增加同样在发送前冻结的 `profile_hash`（第 3/4 阶段）和 `binding_rev`（第 4 阶段）。宿主轮次结束边界在第 1 阶段通过 `turn_end` 日志注解记录（§3.3），不增加新的 `EventTree` 节点。首次使用某条路由时，第 1 阶段同时写入可读反向映射 `models/<route_key>/route.json`（含 `version`、`route_key`、`normalized_base_url`、`api`、可选 `profile`、`wire_model`；目录 `0700`、文件 `0600` 并经 `hanu_ownership` 校验，不含凭据和请求头）。完整、中断和未完成的已发布响应遵守同一规则。没有持久节点的重试不伪造节点。`jsonStringify` 省略 `null` 字段，确保旧记录重序列化后校验不变；不能据此承诺旧二进制能打开新日志。历史缺值不从今天的配置反推。

一个路由连续返回 `A → B → A` 时，记录窗口内的频次、缺失数和时间范围，最多形成一次待核实的漂移提示。与上一条不同不能证明权重升级；缺失不是新版本。必要时复跑固定行为探针，Advisor 再提出分期或撤回旧规则。**响应指纹和能力分期都不是运行配置的查找键。**

### 4.2 存储与作用域

```text
feedback/<project_key>.jsonl
models/<route_key>/
  route.json                    # immutable reverse map for route_key (phase 1)
  observations.json             # rebuildable window summary
  memory.json                   # scoped hypotheses, assessments, evidence
  history.jsonl                 # experiment and decision events
  profiles/<profile_hash>/      # immutable manifest, rules, optional skills
  bindings/<scope>/<role>.json  # current revision and profile reference
rsi/cases/<case_id>/
rsi/proposals/<proposal_id>/
rsi/experiments/<experiment_id>/
```

- 每个观测到的 `route_key` 一次写入 `route.json`（`0700`/`0600` 并经 `hanu_ownership` 校验，不含凭据或请求头）。`observations` 来源于宿主记录，可重建。`memory` 中每项含 `scope`、任务类型、假设、支持及反例引用、样本量、置信说明和最近复核时间。Advisor 可直接增补、修正或标为过时。`routing_summary` 是带证据的建议，不是自动路由规则。修改记忆不得改变相同输入下的配置解析结果。
- 新判断默认限定为 `project_key × route_key`。跨项目的模型级建议须列出至少两个独立项目的支持与反例，不能把同一仓库的两个工作树当作两份独立证据。项目约定归 `AGENTS.md` 或项目 Skill。任务类型可用于分析，不在运行中按推测的任务类型偷偷切换提示词。
- 绑定按 `route_key × role` 选择，优先级：显式临时实验配置 → 当前项目绑定 → 模型通用绑定 → Hanu 基础配置。取第一个完整版本，不隐式叠加。项目可显式选择基础配置以屏蔽通用绑定。生效版本损坏则回到基础配置并警告；实验指定的版本不可用则实验无效，不静默替换。
- `history` 保留无效、否定和撤回结果。用目标、假设、基线、候选和测试集识别重复实验。重试已被否定的方案时说明新证据或条件变化。不要承诺模型看过历史就不会重犯。

## 5. 先建立对照实验，再优化提示词

### 5.1 三种证据的上限

| 方法 | 可以回答 | 不能回答 |
|---|---|---|
| 历史审阅 | 哪些事件值得调查？ | 改一条规则当时是否会成功？ |
| 固定样例复现 | 某个版本能否满足指定检查？ | 相对当前版本是否改善？ |
| 成对评测 | 在声明的样例、环境和预算内，候选与基线孰优？ | 是否普遍适用于所有模型和项目？ |

**基线限制：** `--fork` 复制会话历史，不恢复文件。`-C` 跨工作树 fork 会返回 `CrossWorktree`；直接在另一启动目录下查原 SID 通常得到 `SessionNotFound`。见[启动逻辑](../../../src/app/launch.zig)、[现有测试](../../../src/app/fork_test.zig)和[会话说明](../guide/sessions.md)。保留这些语义。不能把最终 `head`、最终 Git 树或已知答案作为任务的起点。

### 5.2 Case 与实验计划

样例存放 `case.json`、`initial-state/`、`task.md` 和 `checks/`。记录任务前的文件、未提交变化、必要上下文、依赖版本和外部数据替身。需要前置多轮或长上下文历史的样例（如 `ctx-01`），可在 `initial-state/` 下附带一份可选的已脱敏只读夹具会话/上下文（通过可选 `seed_session` 引用，已脱敏 `private_env` 键和值，并排除 `credentials` 与私有重放 `blobs/`）。历史来源只用于追溯。无法复原时另建标注为 `synthetic` 的最小复现，或只保留审阅记录。

```json
{
  "id": "ctx-01", "kind": "synthetic", "family": "context_edit",
  "source": {"feedback_id": "fb-19", "session_id": "s1", "before_node": 40},
  "initial_state": "initial-state/", "seed_session": "initial-state/session/",
  "task": "task.md",
  "checks": ["valid_jsonl", "keep_offline_requirement", "remove_obsolete_section"],
  "pass": "all"
}
```

实验开始前冻结目标集、未参与提案的回归集、检查程序、主要指标、重复数、执行顺序、预算和通过门槛。冻结后改检查即新实验。下例只用于演示一次局部正确性修复，不是全局统计阈值。

```json
{
  "experiment_id": "exp-7", "target": "p1/route1/agent", "base_rev": 4,
  "baseline": "profile-A", "candidate": "profile-B", "suite": "suite-3",
  "model": "provider/model", "effort": "high", "mode": "headless",
  "primary": "task_pass", "target_cases": ["ctx-01", "ctx-02"],
  "regression_cases": ["keep-01", "keep-02"], "pairs_per_case": 3,
  "order": "alternate", "min_target_net_wins": 2, "max_regression_losses": 0,
  "max_turns_per_arm": 12, "timeout_per_arm": "3m", "max_total_cost_usd": "2.00"
}
```

1. 对每个样例、每次重复，从同一份 `initial-state/` 内容为每一侧分别准备独立的临时工作树与独立的临时 `XDG_DATA_HOME`。常规样例直接创建两个全新会话；需要前置历史的样例（如 `ctx-01`），由评测程序将 `initial-state/` 下可选的已脱敏只读夹具会话/上下文复制到每一侧临时 `XDG_DATA_HOME`（对应各自临时工作树的项目键下），并在该临时工作树内恢复或分叉运行。这既保留现有 `--fork` 的 `CrossWorktree`/`SessionNotFound` 语义，又把 `eval` 运行与用户的 `sessions/` 及 `Stats` 隔离。固定启动路径或做等价映射，核对输入摘要；固定 Hanu 构建、路由、effort、模式、项目指令、工具和预算，除非它们本身就是声明的实验变量。交替执行 A/B 与 B/A，不沿用上一侧的文件、答案或会话前缀。
2. 用 `-p PROMPT --json-events --hard-limits --run-purpose eval` 驱动单次运行。第 3 阶段只提供临时 `--prompt-overlay FILE`，不写日常配置。`FILE` 必须以非阻塞方式打开为普通文件，内容为有效 UTF-8 且不超过 `8 KiB`，拒绝解析后逃逸出允许根目录（如样例目录或启动目录）的符号链接。评测程序独立检查产物；模型的自述不是检查结果。记录每一侧的实际配置、服务端观测、检查结果、耗时、用量和停止原因。
3. 在检查可运行的情况下，任务超时、越过声明的任务限额或没有按要求产出，按计划记失败，不能选择性删除。环境初始化失败、检查器损坏或无法确认输入一致记 `invalid`。服务端漂移按预先声明的分层规则处理；无法比较则报告证据不足。缺失指纹单列，不假设两个缺失值证明后端相同。
4. 对每对结果计 `win`（仅候选通过）、`loss`（仅基线通过）、`both_pass`、`both_fail` 或 `invalid`。分别列目标集与回归集、每个样例和所有计划内的尝试。重复运行不是新增独立样例。

### 5.3 判定与回执

**先判可比性，再查回归，最后看主要指标。** 缺计划内配对、存在无效配对、关键预算不可核实或环境不可比时为 `inconclusive`。有效且完整但超过回归或资源门槛、主要指标未达标为 `fail`。全部满足才为 `pass`。只有 `pass` 能进入生效评审。有限样例的通过只支持该范围，不代表统计显著性。

| 示例（虚构） | 仅候选通过 | 仅基线通过 | 都通过 | 都失败 | 无效 |
|---|---:|---:|---:|---:|---:|
| 目标集 6 对 | 3 | 1 | 2 | 0 | 0 |
| 回归集 6 对 | 0 | 0 | 6 | 0 | 0 |

此例目标净胜 `3 − 1 = 2`，回归损失为零；假设预算也符合则可评审。若回归集有一对仅基线通过，则失败；若经费只够跑完 11 对，则证据不足。以精简为目标的实验应预先改用“任务通过不退化且提示词字节数下降”等门槛，不能看完结果再换指标。

评测程序输出不可变回执：实验 ID、目标、基线版本、两侧内容摘要、环境与测试集摘要、计划、逐对结果引用、汇总、开销和判定理由。Advisor 可以解释结果，但不能把 `fail` 改为 `pass`。复跑产生新回执。

## 6. 有限的模型适配

### 6.1 提示词和 Skill

对 [prompt.build](../../../src/model/prompt.zig) 做最小扩展。先按原顺序生成环境、Bash 和上下文协议、运行模式、Meter、角色与任务指令；在项目指令和 Skill 索引之前插入当前角色的适配规则。沿用现有 Advisor 自定义文本语义，Advisor 仍不自动加载 `AGENTS.md`。没有规则时，提示词字节必须与基线一致。

```json
{
  "version": 1, "base_prompt_version": 3, "role": "agent",
  "rules": [{"id":"ctx-keep-constraints",
             "text":"When trimming context, keep active build requirements and remove obsolete notes.",
             "evidence_refs":["fb-19","ctx-01"]}]
}
```

规则按数组顺序生效，ID 唯一，可单独增删。v2 不提供 `core_mode=replace`。精简时只删除已有适配，不覆写宿主基础指令。基础版本不匹配的旧规则需重测，普通运行回到基础配置并说明原因。

插件沿用 [§8](../design/8-future.md) 的 `Skill + CLI/MCP`，不增加第二个模型工具。先试模型专属 Skill；有证据表明仅靠指令不够时才引入确定性 CLI，最后才考虑 MCP。保留已有用户和项目 Skill 的解析；模型扩展使用独立名称，冲突或超出索引容量时明确报错，不挤掉项目条目。CLI 的 `skill`、`mcp` 查询与运行时必须解析同一份快照，不能只凭子进程所在目录推测模型。

### 6.2 生命周期与缓存

这是对现有 [§2.3](../design/2-model.md)、[§3](../design/3-dataplanes.md) 和 [§4](../design/4-runtime.md) 的**明确变更**。基线在创建和恢复时组装提示词，`/model` 不改变 `r.prompt`，下一次发送才检查模型是否变化。

- 创建或恢复时解析一次。运行中只在空闲且真正切换模型时准备新的不可变快照。所有者先完成解析与校验，再一起安装模型、计量配置、指令和工具视图。安装失败不留下半套配置。不修改历史投影和 `session_init.prompt_hash`。
- 仅切换 `/effort` 不重建。一次请求、重试及其工具续轮使用同一快照。记忆更新、指纹变化或外部发布不热更新运行中的任务。恢复会话时可选到新版本，以新响应上的来源为准。
- 下一次发送时，除已有重放条件外，再比较最近实际发送的模型身份、`effective_prompt_hash` 与工具配置摘要。不同则完整重放；`A → B → A` 中间未发送且最终输入相同，不额外丢弃可用的 WS 前缀。内容相同但版本号不同不强制重放。

## 7. 提案、发布、撤回

```text
hanu model list --memory
hanu model memory show MODEL
hanu model prompt show MODEL
hanu model prompt diff MODEL REV_A REV_B
hanu rsi run [--model ID] [--target-model ID] [--since DURATION] [--dry-run]
hanu rsi list
hanu rsi show PROPOSAL_ID
hanu rsi approve PROPOSAL_ID
hanu rsi reject PROPOSAL_ID [--reason TEXT]
hanu rsi revert MODEL REV [--role agent|advisor] [--project|--global]
```

默认 `/rsi` 或 `hanu rsi run` 手动调用配置的 Advisor 和官方 Skill。`--model` 选分析者，`--target-model` 选被评估者。`--dry-run` 只列证据范围、候选目标和预算，不调用模型、不写状态。`run` 只产出诊断和提案；用户另行启动 §5 评测，按提案 ID 关联回执。`show` 同时展示差异、支持和反对证据、回归、预算、适用范围及撤回目标。

| 改进对象 | 验证及发布路径 |
|---|---|
| 能力记忆 | 带来源追加判断，可更正；不产生绑定。 |
| 提示词或模型 Skill | §5 报告通过、人工确认后发布；移除规则同样走此路径。 |
| CLI 或 MCP 扩展 | 在相同流程上增加自身测试和启停检查。 |
| 项目 `AGENTS.md` 或 Skill | 项目范围内比较，检查长度与索引预算，人工确认后应用补丁。 |
| Hanu 自身 | 先写可复现的失败测试，修复并更新双语契约。按 [AGENTS.md](../../../AGENTS.md) 运行格式、headless 与 TUI 测试、`fast` 和适用的 `hc-ui`。走正常代码评审及合并，不由 `rsi approve` 改源码。 |

**模型配置状态转换：** `draft → evaluating → reviewable → promoted`。`fail` 和 `inconclusive` 回执保留，重试用新实验；人工拒绝为 `rejected`。审批时重新核对目标作用域、角色、当前解析到的基线版本及内容、候选摘要、测试集与回执。若项目继承模型通用配置，必须同时核对继承来源，发布项目版本不能覆盖通用版本。任一不符标为 `stale`，不得用旧结果发布。

**原子切换。** 按路由和角色串行处理绑定更新，在同一临界区内复核基线。先写完整不可变版本和带操作 ID 的发布意图，再原子替换唯一绑定文件，最后追加成功记录并更新关联反馈。绑定是生效事实。崩溃恢复先核对绑定的操作 ID：已切换则幂等补记，未切换则终止意图，不自动重做。撤回只能选择同一目标曾生效且仍兼容的版本，生成新版本号并记录 `reverted`，不删除历史。

**上线观察。** 发布前确定观察窗口，例如接下来 10 个可比的日常任务。按路由、项目、任务类型、effort 与适配版本对照，报告成功、未知、覆盖率、摩擦及开销。样本不足或任务构成改变时明确说明。前后差异只触发复查；重新评测后可提议精简或撤回，不据此自动改写配置。

## 8. 触发、资源与交付顺序

`manual` 为默认值；`off` 关闭提示和调度，不关闭手动反馈。到第 6 阶段才加入可选的 `auto`。触发依据是上次处理水位之后的新反馈或已合并的漂移事件，不是每次启动都重新计算同一批未关闭反馈。按事件去重；失败有退避。忽略 `eval`、`rsi` 和来源不明的自动输入。`HANU_RSI_MODE`、`HANU_RSI_MODEL` 是单次覆盖，不改配置文件。各阶段只引入实际使用的字段。

| 项目 | 建议上限与到界行为 |
|---|---|
| 指纹、反馈 | `system_fingerprint` 128 B（可打印 ASCII 且不含反射密钥），超限或非法记缺失；备注 1,024 B，单条编码后 4 KiB，超限拒绝。反馈与实验日志每段 16 MiB，轮转后保留索引和引用。 |
| 挖掘与导出 | 默认至多 200 个最近片段、1 MiB JSONL；按完整片段截断，报告 `truncated`、覆盖区间和省略数量。评测集不能静默截断。 |
| 配置 | 记忆快照 256 KiB；适配文本建议 2 KiB、硬上限 8 KiB（含第 3 阶段 `--prompt-overlay FILE`）。项目指令 32 KiB，Skill 总数 64、每行 160 个码点。超限候选不发布。 |
| 自动分析 | 并发 1；示例为 3 条新反馈或一次漂移、冷却 6 小时、每次 25 个完成响应、10 分钟、1 美元，并设每日累计预算。价格缺失或剩余预算不明时跳过。 |

沿用 [headless 限额语义](../guide/headless.md)：硬限额可以阻止下一次请求，不能追回在途费用。按实际已知开销累计；无法证明满足金额门槛的实验不得判通过。第 6 阶段的自动任务只提交提案，不启动无限的评测链。

| 阶段 | 可独立交付的结果 | 退出条件 |
|---|---|---|
| 1 · 观测与反馈 | 响应来源（`route_key` 与 `route.json`、`turn_end`、`run_purpose`）、`/fb`、headless 回执、反馈追加、查询、处理和显式脱敏导出 | 旧校验值、缺失或反射密钥的指纹、中断、并发写、重复提交、轮转、崩溃、运行中定位、`0700`/`0600` 属主与脱敏，以及 TUI 冒烟测试通过。 |
| 2 · 只读分析 | Episode、`mine`、隐式导出与分层报告 | 用分支、fork、混合模型、缺失文件注解和损坏日志的固定样本，验证不重复计数、不误报成功、不抢会话写锁。 |
| 3 · 评测 | 临时 `--prompt-overlay FILE`、固定与带种子历史样例、隔离 `XDG_DATA_HOME` 下的成对运行和独立回执 | 用已知修复、已知回归和不完整实验分别得到 `pass`、`fail`、`inconclusive`；非法 overlay 和逃逸符号链接被拒绝；不修改原会话、`Stats`、原工作区或日常绑定。 |
| 4 · 模型配置 | 版本化规则、能力记忆、查询、手动发布与撤回原语 | 空规则逐字节一致；改记忆不改行为；同模型改内容、只改 effort、未发送的 A/B/A、恢复与崩溃恢复测试通过。 |
| 5 · 手动 RSI | 官方 Skill、提案、评审 CLI、观察窗口 | 一条反馈完整走到发布和撤回；过期回执不能发布；否定结果保留；只读分析不修改生效状态。 |
| 6 · 可选扩展 | 按需求分别引入专属 Skill、CLI、MCP、自动分析 | 各扩展有独立效果证据；名称冲突、预算、并发、去重和递归触发测试通过。不要求同时上线。 |

每阶段随实现同步更新中英文契约、资源表和测试。**第一个里程碑的验收不是生成一条新提示词，而是对同一条反馈，能展示任务起点、固定检查、两侧结果，以及为什么应该采用、拒绝或暂缓候选。**
