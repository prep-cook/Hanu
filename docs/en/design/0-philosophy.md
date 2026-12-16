## 0. Philosophy, Feature Admission Gate & Anti-Bloat Red Lines

> **The model owns decisions, the user owns control, and the host owns factual reliability.**

Hanu follows FreeHand's division of responsibility:

- Give the model Shell, Memory and Meter. Keep host interference to a minimum.
- Give people a comfortable, information-dense TUI that shows what runs and lets them intervene immediately.
- Make the host responsible for reliable persistence, recovery, retries, cancellation and side effects.

Before adding a feature, ask all three questions. Reject it if all three answers are "no".

1. Is this a problem the model cannot solve on its own?
2. Is this necessary for a human to understand or control the agent?
3. Is this a responsibility the host must own to guarantee correctness?

**Engineering rules**

1. Prefer one implementation for equivalent behavior, then a functional core with an imperative shell. Only a proven hot-path performance need can override that order ([§1.1](1-layers.md#11-five-isomorphic-unifications--sole-proven-performance-exemption)).
2. Keep dependencies one-way. `build.zig` enforces imports at compile time. Check field use separately. L0 and L2 must never see API fields (`previous_response_id`, `prompt_cache_key`, `encrypted_content`, `reasoning_content`), HTTP/WS details, `libvaxis` types or terminal escapes.
3. Do not wrap a single implementation just to forward calls (for example, `Canvas` around `libvaxis`). Forbid speculative modes such as dual `inline|alt` layout engines. Never expose internal queue or buffer sizes as settings, put `*_with` test hooks in production or use mutable globals.
4. Side channels must never block or veto the main path. The link task handles WS keepalive. Hanu can drop Bash previews and headless heartbeats rather than wait for a slow reader.
5. V0 excludes command approval modals, sandboxing, a set of 20 specialized tools, black-box automatic compaction and an embedded scripting VM.
