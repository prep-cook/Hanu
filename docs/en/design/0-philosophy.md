# 0. Philosophy and feature admission

The model decides how to work with Shell, Memory and Meter. The user needs to see what runs and be able to intervene immediately. The host owns persistence, recovery, retries, cancellation and the record of side effects.

## Admission gate

Reject a feature if all three answers are "no".

1. Does it solve a problem the model cannot solve on its own?
2. Does a person need it to understand or control the agent?
3. Must the host provide it to guarantee correctness?

Under question 3, protecting Hanu and the journal is the host's responsibility. A higher Linux OOM score makes the kernel more likely to kill a background process than interrupt a journal write. macOS has no Linux OOM score adjustment and takes no extra step.

## Design rules

- Prefer one implementation for equivalent behavior, then a functional core with an imperative shell. Only a proven hot path justifies an exception ([§1](1-layers.md#performance-exception)).
- No single-implementation forwarding wrappers, speculative modes, mutable globals or production `*_with` test hooks. Keep internal queue and buffer sizes out of configuration.
- Side channels must never block or veto the main path. Drop previews or heartbeats rather than wait for a reader.
- V0 excludes approval dialogs, sandboxing, a suite of specialized model tools, opaque automatic compaction and an embedded scripting VM.
