# Headless mode

`hanu -p 'PROMPT'` runs one turn: the final answer goes to stdout, diagnostics to stderr, and stdin is not read. After the turn, Hanu warns on stderr if a pipe on stdin still holds data. Add `-c` or `--resume SID` to continue a session.

Hanu exits `2` without a request when the prompt is blank, starts with a command of the terminal interface such as `/usage` or `/model gpt-6`, or is a single unknown word such as `/claer`. To send such text, put a word before it. Text such as `/etc/hosts is wrong` is sent as it is.

## Images

`hanu -p 'What is wrong here?' --image shot.png` sends a PNG or JPEG file with the prompt. Repeat `--image` to send more. Hanu reads the type from the first bytes, not the file name, and sends the file unchanged.

- Each image can be up to 10 MiB. The images in the current history can total 16 MiB. If a new image would exceed the total, Hanu sends nothing; rewind to before an earlier image to make room.
- The model must accept images. If it does not, the provider refuses the request. When the image is already in the history, for example after a model switch, later turns fail too; rewind to before the image or start a new session.
- The session keeps the image and sends it again whenever it replays the history. Older versions of Hanu cannot open a session that contains an image.

## JSON events

`--json-events` reads one JSON object per stdin line: `{"user":"text"}`, `{"cancel":true}`, `{"control":"/retry off"}` or `{"feedback":{"rating":"up"}}`.

- Controls are `/retry`, `/bg`, `/branch`, `/rewind ID`, `/clear`, `/segment`, `/cancel` and `/ack-effects`. They emit no `result`. As `user` text they are refused, not sent.
- `feedback` rates the session or its latest task: `rating` is `up`, `down` or `note`, and `note` adds text. It starts no turn and is answered by `feedback_ack`. See [all fields](../design/5.3-herdr.md#json-input).
- The stream starts with a schema-2 `start` record (`start_error` on failure) and emits one `result` with a `stop_reason` per turn.
- EOF finishes the active turn and the queued input, then exits.
- Terminal stdin is ignored, so `-p PROMPT --json-events` exits after one turn.

For every event and its fields, see the [table of events](../design/5.3-herdr.md#events).

## Limits

With `-p` or `--json-events`:

| Flag | Effect |
|---|---|
| `--max-turns N` | Completed model responses, 1–10000 |
| `--max-cost USD` | Needs `price.input` and `price.output` ([prices](configuration.md#limits-and-prices)); Kimi and Messages also `price.cache_write`. Responses starts without it, but a reported cache write then makes the cost unknown. Includes reported worker costs |
| `--timeout DURATION` | Process time including idle, such as `30m` |
| `--hard-limits` | Block the next request (exit `3`) or cancel on timeout (`124`) |
| `--heartbeat DURATION` | Report a quiet turn, `1s` to `1h`; to the JSON stream, or stderr with `-p` |

Limits are soft by default: the model is told with its next tool result and may continue, so a `*_limit` stop reason can also follow a completed turn. Even a hard limit cannot stop a request already sent; set a budget at the gateway for a strict cap. With a hard cost limit and without a price that `--max-cost` needs, Hanu exits before sending anything (`CostUnenforceable`, exit `2`). If the cost becomes unknown later, it refuses the next request.

A soft `--timeout` also stops retries. A retry wait ends at the limit, and no request is retried after it. A turn that would have retried then fails with the last provider error and `stop_reason` `timeout`, and if it is the last turn, Hanu exits `1`, or `5` after a command. A failure that Hanu does not retry keeps its own reason. A request already sent may finish within the [provider deadlines](#provider-deadlines-and-billing).

`stop_reason` is `done`, `cancelled`, `error`, `stream_dropped_after_tool`, `turn_limit`, `cost_limit` or `timeout`.

## Handoff

When `stop_reason` is not `done`, Hanu writes JSON and Markdown handoff files to the session's `handoff/` directory without calling the model; `result.handoff` gives the paths. `--handoff DIR` changes the directory and `--no-handoff` turns this off. `--handoff-note` asks the model at a soft limit to write progress and next steps to `$HANU_NOTE_FILE`; it cannot be combined with `--hard-limits`.

## Exit codes and signals

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | Failure, or the model ended without an answer |
| `2` | Usage error |
| `3` | Hard limit |
| `4` | Unknown effects ([after a crash](sessions.md#after-a-crash)) |
| `5` | Same as `1`, but a command started in this turn, so running the prompt again can repeat its effects |
| `77` | No API key |
| `124` | Hard timeout |
| `129`, `130`, `131`, `143` | SIGHUP, SIGINT or cancel, SIGQUIT, SIGTERM |

On a signal, Hanu cancels the turn, stops the foreground Bash process group, saves your message and the commands with their results, spends at most 5 s on the handoff and writes the result. Output that accepts no bytes for 500 ms is abandoned. A second signal after cleanup exits at once with its code. Under `nohup`, SIGHUP stays ignored.

## Provider deadlines and billing

These apply to SSE and WebSocket:

1. Connecting, including TLS and the WebSocket upgrade, has 20 s. After that, 300 s without upload progress, response headers or stream activity disconnects.
2. Once the whole request is handed to the connection, a disconnect before the final event may still be billed, and Hanu reports unknown cost. Hanu retries by default; `retry.retry_on_midstream_drop: false` stops these retries. After two attempts of one request end at the 300 s limit, Hanu stops retrying it.
3. After 30 minutes without text, reasoning, refusal or tool data, Hanu stops without retrying. The generation is billed.

With `-p`, each retry prints a `[retry 2/11] in 1000ms · REASON` line on stderr. Retries never repeat earlier tool calls. If tools ran in the turn and a partial response stays incomplete after a dropped or closed connection, the turn ends as `stream_dropped_after_tool`, or as `timeout` if a soft `--timeout` stopped the retry. With `retry.respect_retry_after`, `Retry-After` (seconds or an HTTP date) is honoured up to `retry.max_delay_ms`. If Hanu would repeat the same request and the requested wait is longer than the remaining attempts can cover at that limit, the turn ends at once and the error names the wait, such as `retry after 46m18s`.
