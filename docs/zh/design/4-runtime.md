<a id="4-runtime-and-turn-ownership-hanu_runtime"></a>
# 4. 运行时与轮次所有权（`hanu_runtime`）

Worker 向 `Mail`（`runtime/queue.zig`）投递事件。只有 `engine.zig` 负责派发和提交。每次前台或后台提交后，运行时报告带新 head 的 `published`。`reconcileTo` 从不报告，因此前端只提交已发布历史。

<a id="headless-turns"></a>
## 无界面轮次

一个 JSON 控制器独占 `Runtime.run`、`drainCommands`、计量重置和轮次编号。当 `Runtime.run` 成功且没有待处理取消时，控制器在轮次锁下调用 `takeSteering()`。它只取队首的 Steering 命令；若取到任何命令，就继续同一轮。控制器确定结果后，导出期间的输入属于下一轮。它在同一把锁下写入 `result` 并清除活动标志。随后按顺序执行待处理的导航。`reconciled` 跟在 `result` 之后。

<a id="turn-file-capture"></a>
## 轮次文件采集

采集需要 `Options.record_files` 或 `Observer.files`：

- 首个获准的 Guard 在启动路径开始异步基线扫描。重试、Steering 和工具批次共用这份基线。结束扫描在交互式 `run` 返回或无界面控制器确定结果时开始。结果和交接都不等待它。
- 只有 owner 交付文件，且只针对当前谱系上最后发布的前台 head，即使轮次未完成。控制命令、后台结算和未发布的工作都没有文件结果。
- 应用将 `Options.record_files` 绑定到 `Session.appendTurnFiles`（[§3.1](3-dataplanes.md#turn-file-records)）。采集不增加模型输入或 JSON 事件。启动时移除已放弃且未加锁的扫描目录。

<a id="worktree-snapshots"></a>
### 工作树快照

L1 `exec/turn_diff` 在每个端点分别固定 Git HEAD，并在返回前重新检查。私有仓库通过 `alternates` 读取源对象。Git status 使用一份保留原 mtime 的索引副本。以 HEAD 初始化新索引，只用工作树中的变更内容覆盖索引，包括未被忽略的未跟踪文件和符号链接的目标文本。包括并发编辑和提交。重命名按一次删除加一次新增计算。排除子模块和嵌套仓库。

使用启动时的 `PATH`，忽略继承的 `GIT_*` 变量，并禁用 hooks、fsmonitor、分页和自动维护。私有仓库不运行用户 filter、外部 diff 或 textconv。若 Git 转换可能在检出时改变 blob，只将该路径标为 `unknown`，原因写 `Git conversion`。普通的 LF 编辑在 `text=auto` 或 `text eol=lf` 下保留计数。将 `/tmp/hanu-diff-<uid>` 下的目录保持为仅 owner 可访问，使用期间加锁，采集后删除。

<a id="background-tasks-and-auto-wake"></a>
## 后台任务与自动唤醒

邮箱锁保护 4 位就绪掩码和 4 个期望 token。在置位前拒绝陈旧代际。Worker 通过非阻塞 wake 管道发出信号，不接触 Store 或 UI。在闭合安全点，前台 owner 在锁外 join worker、发布结果并释放槽位，不碰前台终态队列。前台 worker 退出后由 UI 接管。

在换 head 或退出前，先停止前台工作并丢弃未发布计划。在旧分支上取消并结算后台任务。若结算失败，保持 `head` 不变。`/segment` 和前台取消让后台任务继续运行。

自动唤醒需要 `Options.canTask()`。只有在发布真实、非空白的人类输入后才武装，包括首条消息、`/skill` 展开或 Steering。即使在 `--resume` 时也以解除武装状态启动。取消、`/segment`、导航、退出和提供方终局错误清除提示并解除武装。绝不从历史、轮次数或空闲状态推断授权。

- 只有新结算且至少包含一个未取消结果的批次才能产生唤醒提示。记录控制 epoch、已发布 `head` 和末项 ID。同代提示合并，不排队。任何覆盖该批的请求都会消费提示。
- 优先级：退出、取消、导航和 `EffectsUnknown` 作为一组；人类输入；已有工具跟进；新提示。空闲时和打开 Guard 前都检查控制、`head`、凭据和预算。只有一个 owner 可以发送。

<a id="auto-wake-budget"></a>
### 自动唤醒额度

`meta.json` 持久化 `auto_used`（原生整数 `0..6`，默认 `0`）和 `auto_tripped`（布尔值，默认 `false`）。修尾前严格校验两者。分叉继承两者。只在发布人类轮次的那次 `meta.json` 写入中重置它们。同时清空进程内快退窗口。

`begin` 在签发 Ticket 前为每个逻辑后台请求预扣一次。传输重试共用 Guard。失败和取消不退款。自动轮次中的工具跟进继续扣额，直到人类接管。人类轮次中的工具跟进既不扣额，也不重置预算。

快退熔断使用 `.awake` 单调完成顺序。在一个人类周期内，滑动 `10,000 ms` 窗口中第 3 个不同任务耗时 `<= 2,000 ms` 时熔断。

- 计入正常和非零退出、信号、超时以及明确启动失败（按 `0 ms`）。
- 不计人类请求的取消、启动前撤销、重复通知、证据缺失，以及重置前完成但迟到的报告。
- 熔断随结算原子锁存。连当前自动发送也抑制。冷却、head 导航和重启都不能解锁。

<a id="fencing-and-head-changes"></a>
## 围栏与换头

取消、`/rewind`、`/branch`、`/clear` 和 `/segment` 推进运行时 Epoch，并使旧的发送凭证失效。重试只在该 Epoch 内推进 Ticket generation。预览、完成和唤醒都携带匹配的 key。发送前再次检查 Ticket。存储的事务 epoch 单独隔离磁盘上的草稿。

对账 head：

1. 停止模型和退避任务，并回收已启动的 Bash 进程组。只接受已发布的批次边界。只有在获得该 epoch 的全部已返回结果后，才清除 intent。
2. `selectHead` 原子发布新 ref，并恢复闭合上下文、`cwd` 和导出环境。
3. 在可能失败的任何前端通知之前，`reconcileTo` 重置链路、清理 Steering（交互取消时改为停放）并同步计量。随后报告 cwd、分支和 `.idle`。`--resume` 从磁盘恢复同一谱系，并使用新链路。

<a id="steering-and-paused-input"></a>
## Steering 与停放输入

忙时的普通输入共用一个有界 FIFO，包括在途提交。在邮箱锁下为交互提交分配不复用的 ID。在下一次请求快照中，owner 按顺序将其消费为 `user_message(source = .steer)`。即使重试或中断，已消费的输入也不能取回。未消费的文本从不进入会话或无界面事件。

取回在空编辑器接受原始文本后，只移除预期的尾项 ID。若用户先键入、粘贴或打开浮层，该项仍留在队列中。

交互取消（`Esc`、`Ctrl+C` 或 `/cancel`）停放所有未消费项，包括取消在满邮箱中越过的邮件。后台任务可以结算但不发送。

- 取回所有项以清空队列，或发送新消息按 FIFO 顺序恢复，停放项优先。空白输入、本地查看和被拒绝的提交不会恢复队列。
- 成功的 `/rewind ID`、`/branch`、`/clear` 和 `/segment` 丢弃队列。未知副作用、凭据缺失、会话不可用和退出也会清除队列。确认或恢复都不重放它。

在无界面 JSON 中，空闲时的第一条用户行预定一轮。活动中的 Steering 使用运行时队列。溢出的输入和取消后的行在独立 FIFO 中等待后续轮次。队列满时，再读一行检查是否为取消。其他行暂存到出现空位。轮次结束前忽略重复取消。没有活动或已预定的轮次时，取消报告 `NoActiveTurn`。

<a id="run-accounting"></a>
## 运行计量

每个[运行上限](5.3-herdr.md#run-limits)只替换各自的计量字段：`turn` 变为 `turns`，`elapsed` 变为 `time`，`cost` 包含上报的 worker 费用。分子覆盖本进程，包括此前的 stdin 轮次。超时从配置和会话设置之后的 `Runtime.init` 开始计时，并包含空闲时间。

每次尝试按其最新有效用量计费一次，即使不完整、失败、重试、取消、回退或从未提交。没有用量的拒绝、失败握手和未完成的写入不产生费用。否则，完整发送后缺少用量会使费用变为未知。

<a id="workers"></a>
## Worker

每次启动 Bash（包括后台任务）都会收到剩余 `HANU_MAX_TURNS`（本进程的响应）、`HANU_MAX_COST`（本进程加上报的 worker 费用）、`HANU_TIMEOUT`（整秒数加 `s`），硬限制模式下还有 `HANU_HARD_LIMITS=1`。费用未知时，软限制不传费用上限，硬限制则不保留额度。

当值为 `0` 或 `0s` 时，硬限制子进程拒绝启动（`BudgetExhausted`）。软限制子进程在启动时发出 `limit`，并在首条工具回执中附加提醒。子进程的显式参数可以提高继承的上限。

Bash 收到 `HANU_AGENT_LEDGER`（会话的 `agents/<parent_run>/`，权限 `0700`）和 `HANU_AGENT_RUN`（父进程的运行 ID）。无界面子进程即使恢复会话也使用新的随机运行 ID。每次计费和退出时，它原子替换自己的 `0600` 用量文件。

提醒和硬限制检查只计入本次运行的直接子进程，包括它们上报的后代费用。孙进程费用要到子进程下次写入才到达父进程，因此后台子进程的金额可能滞后。已上报总和达到上限后，硬限制父进程停止发送。并发子进程各自获得全部余额，并各自执行上限。

若子进程上报前退出、报告消失、worker 不是 Hanu、缺少 ledger 变量，或软限制扫描被截断，合计可能偏低。Bash 以同一用户运行，可以修改报告。见[§6.2](6-invariants.md#process-and-persistence-boundaries)。
