# Headless 模式

`hanu -p 'PROMPT'` 只运行一轮：最终回答写入 stdout，诊断写入 stderr，不读取 stdin。本轮结束后，若 stdin 管道中仍有数据，Hanu 会在 stderr 发出警告。加 `-c` 或 `--resume SID` 可接续会话。

提示为空白、以 `/usage` 或 `/model gpt-6` 这类终端界面命令开头，或只有一个 `/claer` 这样的未知命令时，Hanu 不发送请求，以退出码 `2` 退出。要发送这类文本，请在前面加一个词。`/etc/hosts is wrong` 这类文本照常发送。

## 图片

`hanu -p '这里有什么问题？' --image shot.png` 随提示发送一个 PNG 或 JPEG 文件。重复 `--image` 可发送多个。Hanu 根据文件开头的字节判断类型，不看文件名，并原样发送文件。

- 每张图片最大 10 MiB，当前历史中的图片合计最大 16 MiB。新图片会使合计超限时，Hanu 不发送任何内容；回退到较早的图片之前即可腾出空间。
- 模型需支持图片输入，否则提供方会拒绝请求。图片已在历史中时（例如切换模型后），之后的轮次同样会失败；请回退到该图片之前，或新建会话。
- 会话保存图片，每次重放历史都会再次发送。旧版 Hanu 无法打开含有图片的会话。

## JSON 事件

`--json-events` 从 stdin 每行读取一个 JSON 对象：`{"user":"文本"}`、`{"cancel":true}`、`{"control":"/retry off"}` 或 `{"feedback":{"rating":"up"}}`。

- 可用的控制命令是 `/retry`、`/bg`、`/branch`、`/rewind ID`、`/clear`、`/segment`、`/cancel` 和 `/ack-effects`，它们不产生 `result`。写在 `user` 中时，Hanu 拒绝执行，也不发送。
- `feedback` 评价会话或最近一个任务：`rating` 为 `up`、`down` 或 `note`，`note` 字段填写说明。它不启动轮次，结果以 `feedback_ack` 返回。见[全部字段](../design/5.3-herdr.md#json-input)。
- 事件流以一条 schema 2 的 `start` 记录开头（启动失败时为 `start_error`），每轮输出一条带 `stop_reason` 的 `result`。
- 读到 EOF 后，完成当前轮和队列中的输入再退出。
- 终端 stdin 被忽略，因此 `-p PROMPT --json-events` 运行一轮后退出。

全部事件及其字段见[事件表](../design/5.3-herdr.md#events)。

## 上限

配合 `-p` 或 `--json-events` 使用：

| 参数 | 作用 |
|---|---|
| `--max-turns N` | 已完成的模型响应数，1–10000 |
| `--max-cost USD` | 需要 `price.input` 和 `price.output`（[价格](configuration.md#限额与价格)）；Kimi 和 Messages 还需 `price.cache_write`。Responses 未设置它也能启动，但响应报告了缓存写入量时，费用未知。计入 worker 上报的费用 |
| `--timeout DURATION` | 进程运行时间（含空闲），如 `30m` |
| `--hard-limits` | 阻止下一次请求（退出码 `3`），超时则取消（`124`） |
| `--heartbeat DURATION` | 报告长时间无输出的轮次，`1s` 到 `1h`；写入 JSON 事件流，`-p` 下写入 stderr |

上限默认是软性的：模型在下一次工具结果中收到提醒，可以继续，所以 `*_limit` 停止原因也可能出现在本轮已完成时。硬限制也无法中止已发出的请求；需要严格限额时，请在网关设置预算。设了硬性费用上限，但缺少 `--max-cost` 必需的单价时，Hanu 不发送请求就退出（`CostUnenforceable`，退出码 `2`）。之后费用变为未知时，Hanu 拒绝发送下一次请求。

软性的 `--timeout` 也会停止重试：到时间后，重试等待立即结束，失败的请求不再重试。原本会重试的轮次以最后一次服务商错误告终，`stop_reason` 为 `timeout`；若这是最后一轮，退出码为 `1`，本轮启动过命令时为 `5`。本来就不重试的失败保留原有原因。已发出的请求仍可在[服务商超时](#provider-deadlines-and-billing)内完成。

`stop_reason` 取值为 `done`、`cancelled`、`error`、`stream_dropped_after_tool`、`turn_limit`、`cost_limit` 或 `timeout`。

## 交接记录

`stop_reason` 不为 `done` 时，Hanu 不调用模型，向会话的 `handoff/` 目录写入 JSON 和 Markdown 交接记录，`result.handoff` 给出路径。`--handoff DIR` 更改目录，`--no-handoff` 关闭。`--handoff-note` 让模型在软限制时把进度和下一步写入 `$HANU_NOTE_FILE`，不能与 `--hard-limits` 同用。

## 退出码与信号

| 退出码 | 含义 |
|---|---|
| `0` | 成功 |
| `1` | 失败，或模型没有给出回答 |
| `2` | 用法错误 |
| `3` | 触发硬限制 |
| `4` | 执行结果未知（[崩溃之后](sessions.md#崩溃之后)） |
| `5` | 与 `1` 相同，但本轮已启动过命令，重新运行同一提示词可能重复其副作用 |
| `77` | 没有 API 密钥 |
| `124` | 硬超时 |
| `129`、`130`、`131`、`143` | SIGHUP、SIGINT 或取消、SIGQUIT、SIGTERM |

收到信号后，Hanu 取消当前轮次，终止前台 Bash 进程组，保存你的消息、命令及其结果，最多用 5 秒写交接记录，然后写出结果。输出连续 500 毫秒写不进任何字节时放弃。清理完成后再收到信号，立即以该信号的退出码退出。在 `nohup` 下保持忽略 SIGHUP。

<a id="provider-deadlines-and-billing"></a>
## 服务商超时与计费

SSE 和 WebSocket 都适用：

1. 建立连接（含 TLS 和 WebSocket 升级）限时 20 秒。此后连续 300 秒没有上传进展、响应头或响应流活动就断开。
2. 整个请求交给连接后，若在终止事件前断连，服务商仍可能计费，Hanu 报告费用未知。默认会重试；`retry.retry_on_midstream_drop: false` 禁止这类重试。同一请求有两次尝试因 300 秒限制结束时，Hanu 不再重试。
3. 连续 30 分钟没有文本、推理、拒答或工具数据时停止，不重试。本次生成会计费。

使用 `-p` 时，每次重试在 stderr 输出一行 `[retry 2/11] in 1000ms · REASON`。重试不会重复执行此前的工具调用。本轮执行过工具、且连接中断或关闭后部分响应最终未能补全时，结果为 `stream_dropped_after_tool`；若因软性 `--timeout` 停止重试，则为 `timeout`。启用 `retry.respect_retry_after` 时遵循 `Retry-After`（秒数或 HTTP 日期），等待不超过 `retry.max_delay_ms`。对于原样重发的请求，如果剩余尝试都按此上限等待仍短于要求的时间，本轮立即结束，错误中注明等待时间，如 `retry after 46m18s`。
