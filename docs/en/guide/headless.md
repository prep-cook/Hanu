# Headless mode

`hanu -p 'PROMPT'` runs one turn: the final answer goes to stdout, diagnostics to stderr, and stdin is never read.

`--json-events` reads one JSON object per stdin line: `{"user":"text"}`, `{"cancel":true}`, or `{"control":"/retry off"}`. An optional `-p PROMPT` starts the first turn. The stream opens with one schema-2 `start` record (or `start_error` if startup fails) and emits one `result` with `stop_reason` per turn; controls emit no `result`. EOF finishes the active turn and drains queued input before exit. Pipe or file JSON input is read until EOF; terminal stdin is ignored, so `-p PROMPT --json-events` exits after the first turn.

SIGHUP (`129`), SIGINT (`130`), SIGQUIT (`131`) and SIGTERM (`143`) cancel the active turn. Hanu stops the foreground Bash process group before exiting. Further signals cannot interrupt this cleanup. If Hanu started with SIGHUP ignored (for example, under `nohup`), it keeps ignoring SIGHUP.

After cleanup, Hanu gives the handoff and turn file capture a total of 5 seconds. If time runs out, Hanu skips the remaining work and still writes the result. Output has a separate limit: Hanu stops writing only if the stream accepts no bytes for 500 ms. A stalled reader may miss part or all of the last record.

Hanu exits with the first signal’s code. If another signal arrives after cleanup, Hanu exits immediately with the new signal’s code.

With `-p` or `--json-events`, set process-wide limits such as `--max-turns 10 --max-cost 0.50 --timeout 30m`. Hanu counts completed model responses, charges final usage even on failed attempts, and includes idle time. By default the model receives a notice on the next tool receipt and can continue; `--hard-limits` blocks the next request (exit `3`) or cancels on timeout (`124`). A sent request can exceed the limit, so use a gateway budget for a strict cap. `stop_reason` is `done`, `cancelled`, `error`, `stream_dropped_after_tool`, `turn_limit`, `cost_limit` or `timeout`. A limit reason can also mean the turn completed after a soft notice.

For `--max-cost`, set `price.input` and `price.output` in the model catalog. Kimi and Messages also require `price.cache_write`. If a required rate is missing, a soft limit warns and cost stays unknown; `--hard-limits` exits before sending a request (`CostUnenforceable`, exit `2`). If cost becomes unknown during a run, a hard cost limit blocks the next request or retry.

`--heartbeat 30s` reports an active turn after 30 seconds without output (choose an interval from `1s` to `1h`). Heartbeats go to the JSON stream, or to stderr with plain `-p`, and are skipped while the stream is busy.

When `stop_reason` is not `done`, Hanu exports JSON and Markdown to the session's `handoff/` directory without calling the model; `result.handoff` gives both paths. Use `--handoff DIR` to change the directory or `--no-handoff` to disable exports. `--handoff-note` (off by default) asks the model at a soft limit to write progress and next steps to `$HANU_NOTE_FILE`; hard limits never request a note or grant another turn.

## Provider deadlines and billing

The same rules apply to SSE and WebSocket requests:

1. DNS, connection setup, TLS and the WebSocket upgrade share 20 seconds. After that, Hanu disconnects after 300 seconds without upload progress, response headers or stream activity. Upload progress counts when a write returns.
2. Once Hanu hands the entire request to the connection, a disconnect before a terminal event means the provider may have billed the attempt, even if the server received only part of the request. Hanu reports unknown cost. Retries are on by default. Set `retry.retry_on_midstream_drop` to `false` to prevent these retries.
3. After 30 minutes without text, reasoning, refusal or tool data, Hanu stops without retrying. The provider has billed the generation. Keep-alives and status events reset only the idle timer.

Retries never repeat earlier tool calls. If a disconnect leaves a response incomplete after tools ran earlier in the same turn, `result` and the handoff report `stream_dropped_after_tool`.

With `retry.respect_retry_after` enabled, Hanu accepts `Retry-After` as whole seconds or an IMF-fixdate. The wait cannot exceed `retry.max_delay_ms`.
