## 1. Strict L0–L3 Layered Isomorphic Architecture (Compile-Time Locked by `build.zig`)

Converged into **4 layers** (aligned with `honk`'s `IR → Dataplane → Control → Frontend/App` planes; L1 dataplanes accept narrow option structs only and have **zero dependency on `config`**):

```mermaid
graph TB
    subgraph L3["L3 · app & frontend (Wiring · Config · Isomorphic Frontends · Terminal Protocol)"]
        MAIN["main.zig · cli.zig · config\nCLI / Config Merge / Model Catalog / Skills Scan / DI Wiring"]
        TUI["tui (direct libvaxis)\nInline Region · Cells · Live Area · Composer · Footer"]
        HEAD["headless\nPlain Text / JSONL Event Stream Frontend"]
        TP["term_proto\nPure OSC 7501 / 7 / 2 / 8 / 52 Encoders"]
    end

    subgraph L2["L2 · runtime (Sole Control Plane)"]
        ENG["hanu_runtime (engine.zig · queue.zig · background.zig)\nSingle-Threaded State Machine · Single EventQueue · Epoch Fencing\nHead Reconciliation reconcileTo() · Steering · Background Slots & Auto-Wake"]
    end

    subgraph L1["L1 · dataplane (Four Mutually Independent I/O Dataplanes)"]
        STR["hanu_store\nsession.jsonl · meta.json · Content-Addressed blobs · working/context.jsonl · handoff"]
        PROV["hanu_provider\nResponses & Chat Completions Codecs · Retry Policy\nWS Wire / SSE Wire · Catalog Observation"]
        EXEC["hanu_exec\nReal bash -c + ShellSnapshot Transaction · PGID\n48 KiB Head+Tail+Preview · Raw-Byte Archiving"]
        MCP["hanu_mcp\nJSON-RPC 2.0 · stdio · tools/list · tools/call"]
    end

    subgraph L0["L0 · model (Zero-I/O Pure Domain Core)"]
        MOD["hanu_model\nEventTree · Pure WorkingContext Materialize/Validate\nShellSnapshot · ProgramStatus · MeterSnapshot · Prompt · Task"]
    end

    MAIN --> PROV
    MAIN --> MCP
    MAIN --> TUI
    MAIN --> HEAD
    MAIN --> ENG
    TUI --> ENG
    TUI --> TP
    TUI --> MOD
    HEAD --> ENG
    HEAD --> TP
    HEAD --> MOD
    TP --> MOD

    ENG --> STR
    ENG --> PROV
    ENG --> EXEC
    ENG --> MOD

    STR --> MOD
    PROV --> MOD
    EXEC --> MOD
```

| Layer | Module | `honk` Analogy | Sole Responsibility | Allowed Deps | Prohibitions (Compile-Time / Review Red Lines) |
|---|---|---|---|---|---|
| **L0** | `hanu_model` | `honk-ebpf-common` + IR | Closed ADTs, strongly typed IDs, `EventTree` (6 semantic node kinds only), pure `materialize`/`validate`, `ShellSnapshot`, `ProgramStatus`, `MeterSnapshot`, FreeHand ~200-word prompt | `std` only | **Zero I/O**, zero `std.Io`, zero OpenAI fields (no `response_id`/`segment_id`/`prompt_cache_key`), zero `libvaxis`, zero escape sequences |
| **L1** | `hanu_store`<br>`hanu_provider`<br>`hanu_exec`<br>`hanu_mcp` | `honk-outbound` + `honk-nfqueue` + persistence | Four **mutually independent** dataplanes: persistence & content-addressed blobs; API codecs, WS/SSE framing and retry policy; real `bash -c` + `ShellSnapshot` execution & bounded output capture; MCP tools over stdio. All take narrow `Opts` value structs only. | `L0` + `std`; `hanu_mcp` uses only `std` | Mutually independent; **zero dependency on `config`**; only `store` manages the persisted tree; `provider`/`exec`/`mcp` never mutate the tree directly |
| **L2** | `hanu_runtime` | `honk-core` control plane + generational registry | Sole control decision maker: single bounded `EventQueue`, **Epoch Fencing**, inline `reconcileTo()`, Steering queue, background slots & auto-wake, authoritative `ProgramStatus` derivation, synchronous frontend observer dispatch. | `L0` + `L1` | **Zero `libvaxis` dependency**, zero escape sequences, never holds a second event queue |
| **L3** | `hanu_app`<br>(`config` / `term_proto` / `tui` / `headless` / `main`) | `honk-config` + `observe` + UI/CLI entry | Layered config loading, model catalog & Skills scanning, pure OSC 7501/7/2/52 encoding & OSC 8 target validation, `omp`-inspired direct-`libvaxis` TUI, Headless frontend, DI wiring. | `L0`–`L2` (only `tui` depends on `libvaxis`) | Never issues network requests or spawns business subprocesses directly, never mutates `EventTree`, never wraps `libvaxis` in fake forwarding shells |

### 1.1 Five Isomorphic Unifications & Sole Proven Performance Exemption

- **Five isomorphic unifications**:
  1. **WS and HTTP SSE**: Responses uses `provider/codec.zig` over both transports. Chat Completions has its own SSE codec (`provider/chat.zig`). The codecs share `provider/common.zig` for history, Bash validation and results. `provider/segment.zig` defines retry policy.
  2. **TUI and Headless**: Share the exact same `L2.Runtime` and `L3.term_proto` (OSC 7501/7/2), with zero `if (is_tui)` branching in the core.
  3. **Forward progress / `ContextEdit` / `/rewind` / `--resume` / WS replay**: All converge on a single L0 pure function `materialize(tree, head)`.
  4. **Model `[meter ...]` and TUI footer / `/context`**: Two pure render views of the same `L0.Budget`, with cumulative totals from `MeterSnapshot`.
  5. **Content-addressed storage**: `ContextEdit` snapshots and provider `opaque_blobs` share a single L1 `blobs/<sha256>` store; TUI live streaming and model-truncated output share a single L1 `exec/sink.zig`.
- **Sole pre-registered performance exemption**:
  - **`L1 exec/sink.zig` (`KEEP(perf-exemption)`)**: Collector payload is fixed at `48 KiB` (`4 KiB` head + `12 KiB` tail + `32 KiB` preview ring). Both pipes read directly into the ring; exceeding `16 KiB` or `200` lines enters one unified spill-archive path ([§3.3](3-dataplanes.md#33-hanu_exec-real-bash--c--host-managed-shellsnapshot-design-c--bounded-sink)). This is the collector payload bound, not a total per-call or process RSS cap.
  - *(Note: `L3 tui` uses standard Zig `frame_arena.reset(.retain_capacity)` and simple width-keyed line-wrap caching — idiomatic Zig, not an isomorphism exemption.)*

---

