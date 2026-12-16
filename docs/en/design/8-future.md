## 8. Appendix: Future Directions (M4, Not Yet Implemented)

V0–V1 **strictly prohibit speculative empty interfaces or unused config keys**; M4 extensions grow naturally from existing boundaries:
- **Plugins / Hooks / RPC (`hanu_ext` in L3)**: Never embed a JS/Lua/WASM VM. Capability plugins = Skill + CLI or MCP; Hooks separate default async read-only `Observer` (bounded concurrency `4`, timeout `10 s`, non-blocking) from explicit opt-in hard-timeout (`3 s`) synchronous `pre_turn_inject` (persisted into `EventTree` for deterministic Rewind) and `pre_exec_gate`; external orchestration/ACP reuses L2's existing `Command / DomainEvent` protocol.

---

