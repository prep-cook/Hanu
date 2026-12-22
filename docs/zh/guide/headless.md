# Headless 模式

`hanu -p 'PROMPT'` 只运行一轮：最终回答写入 stdout，诊断写入 stderr，不读取 stdin。

`--json-events` 从 stdin 每行读取一个 JSON 对象：`{"user":"文本"}`、`{"cancel":true}` 或 `{"control":"/retry off"}`。可用 `-p PROMPT` 启动首轮。事件流以一条 schema 2 的 `start` 记录开头（启动失败时为 `start_error`），每轮输出一条带 `stop_reason` 的 `result`；控制命令不产生 `result`。读到 EOF 后，Hanu 完成当前轮并处理完队列再退出。管道或文件的 JSON 输入读取到 EOF；终端 stdin 被忽略，因此 `-p PROMPT --json-events` 在首轮结束后退出。

Hanu 收到 SIGHUP（`129`）、SIGINT（`130`）、SIGQUIT（`131`）或 SIGTERM（`143`）后取消当前轮次，终止前台 Bash 进程组，再退出。清理进程期间收到的信号不会中断清理。如果启动时已忽略 SIGHUP（例如通过 `nohup` 启动），Hanu 会继续忽略它。

清理完成后，Hanu 最多用 5 秒导出交接记录并记录本轮文件变更。时间用尽时，Hanu 跳过未完成的工作，仍会写入结果。输出单独计时：只有连续 500 毫秒未能写入任何字节，Hanu 才会放弃写入。下游停止读取时，最后一条记录可能不完整或缺失。

默认退出码由第一个信号决定。清理完成后若再次收到信号，Hanu 会立即退出，退出码由新信号决定。

使用 `-p` 或 `--json-events` 时，可设置进程级上限，例如 `--max-turns 10 --max-cost 0.50 --timeout 30m`。轮数只计已完成的模型响应，失败请求的最终用量也计费，耗时包含空闲时间。默认在下一批工具回执中提醒模型，由模型决定是否继续；加上 `--hard-limits` 后，达到轮数或费用上限会阻止下一次请求（退出码 `3`），超时则取消（退出码 `124`）。已发出的请求仍可能超支，严格限额请在网关设置预算。`stop_reason` 取值为 `done`、`cancelled`、`error`、`stream_dropped_after_tool`、`turn_limit`、`cost_limit` 或 `timeout`。上限原因也可能表示模型收到软限制提醒后完成了本轮。

设置 `--max-cost` 时，请在模型目录中配置 `price.input` 和 `price.output`。Kimi 和 Messages 还需要 `price.cache_write`。缺少必需的单价时，软限制会警告且费用未知；`--hard-limits` 会在发送请求前报 `CostUnenforceable` 并退出（退出码 `2`）。运行中费用变为未知时，硬限制会阻止下一次请求或重试。

`--heartbeat 30s` 在当前轮次连续 30 秒没有输出时报告活跃状态（间隔可设为 `1s` 到 `1h`）。心跳写入 JSON 事件流，纯文本 `-p` 模式下写入 stderr；输出流忙时跳过。

`stop_reason` 不为 `done` 时，Hanu 不调用模型，向会话的 `handoff/` 目录导出 JSON 和 Markdown 交接记录，`result.handoff` 给出两个路径。用 `--handoff DIR` 更改目录，或用 `--no-handoff` 关闭导出。`--handoff-note` 默认关闭，开启后软限制提醒会请模型把进度和下一步写入 `$HANU_NOTE_FILE`；硬限制下不请求交接说明，也不增加轮次。

<a id="provider-deadlines-and-billing"></a>
## 服务商超时与计费

SSE 和 WebSocket 都遵守以下规则：

1. DNS 解析、建立连接、TLS 握手和 WebSocket 升级共用 20 秒。此后，若连续 300 秒上传没有进展、未收到响应头或响应流没有活动，Hanu 就断开连接。上传进度以写入操作返回为准。
2. Hanu 将整个请求交给连接后，若未收到终止事件就断连，服务商可能已计费，即使服务端只收到了部分请求。Hanu 提示本次费用未知。默认允许重试。将 `retry.retry_on_midstream_drop` 设为 `false` 可禁止这类重试。
3. 发完请求后，若连续 30 分钟未收到文本、推理、拒答或工具数据，Hanu 就停止等待，不再重试。服务商已为本次生成计费。保活信号和状态事件只能重置空闲计时。

重试不会重复执行此前的工具调用。如果本轮已执行过工具，后续响应因断连最终未能完成，`result` 和交接记录中的 `stop_reason` 均为 `stream_dropped_after_tool`。

启用 `retry.respect_retry_after` 后，Hanu 只接受用整数秒或 IMF-fixdate 格式的日期表示的 `Retry-After`。等待时间不超过 `retry.max_delay_ms`。
