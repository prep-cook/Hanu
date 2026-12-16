## 8. Appendix: Future Directions (M4, Not Yet Implemented)

V0–V1 forbid speculative empty interfaces and unused config keys. M4 would extend existing boundaries through `hanu_ext` in L3:

- Plugins combine a Skill with a CLI or MCP. Never embed a JS/Lua/WASM VM.
- Hooks default to an asynchronous, read-only `Observer`. It never blocks, limits concurrency to `4` and times out after `10 s`.
- Synchronous `pre_turn_inject` and `pre_exec_gate` require explicit opt-in and a hard `3 s` timeout. Persist `pre_turn_inject` in `EventTree` for deterministic rewind.
- External orchestration and ACP reuse the L2 `Command / DomainEvent` protocol for RPC.
