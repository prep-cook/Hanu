# Messages SSE fixtures

The codec tests feed these frames through `wire_sse.Frames`. They exercise the
provider side of M3, without an HTTP client, a session or a Bash process.

- `calls.sse`: two Bash previews with omitted thinking and a redaction between
  them. Cut after the first block stop for a late drop. Replay with both results
  and steering, or switch producer and check that the private blocks stay local.
- `thinking.sse`: replay the recorded thinking deltas and signature together.
  The test checks both SHA-256 digests after decoding the next request.
- `answer.sse`: use after the calls or a retry. Cut after `message_start` for
  an early drop or cancellation. Both streams report 5 fresh tokens, 2 writes,
  3 reads and 1 then 7 output tokens. The second report has zero placeholders.
- `overload.sse`: [Anthropic's error example](https://platform.claude.com/docs/en/build-with-claude/streaming#error-events).
  Use the data as a 529 body before success or send the event after text.

Sources: [Pydantic AI recordings at 23514ad](https://github.com/pydantic/pydantic-ai/tree/23514adba1ab096aeb7079bd4a4ef94ec10146fc/tests/models),
`anthropic/cassettes/test_fast_mode/test_fast_mode_provider_details[standard-stream].yaml`
(empty thinking and text), `cassettes/test_anthropic/test_anthropic_model_thinking_part_stream.yaml`
(nonempty thinking, with the public answer shortened to `OK`),
`cassettes/test_anthropic/test_anthropic_model_thinking_part_redacted_stream.yaml`
(redaction) and `cassettes/test_anthropic/test_multiple_parallel_tool_calls.yaml`
(tool events). The fixtures combine excerpts, renumber blocks, substitute Bash
and the test model, and adjust counts. The `calls.sse` signature is split across two
frames. Its bytes and the redacted data are unchanged. These are offline
replay tests, not signatures for the assembled prompt.

## CLI and fake server

`messages.py` serves `calls.sse`, `answer.sse` and `overload.sse` through the CLI transport.
The following captures use `anthropic-version: 2023-06-01`. They omit request
and message IDs, retain tool IDs and preserve the recorded signature bytes.

- `text.sse`, `tool.sse`, `replay.sse`: a text answer and a Bash round trip.
- `signed.sse`, `truncated.sse`: signed thinking before Bash and a `max_tokens`
  stop during thinking. Only the former enters replay.
- `parallel.sse`, `cached.sse`, `growth.sse`: two calls and two follow-ups.
  Cache reads rise from 0 to 13,124 to 13,406 tokens as the breakpoint moves.
- `models.json`: the model list with input and output limits.
- `budget.json`, `temperature.json`, `effort.json`, `choice.json`, `unknown.json`:
  four HTTP 400 responses and one HTTP 404.
