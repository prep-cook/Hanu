## 1. Strict L0–L3 Layered Isomorphic Architecture (Compile-Time Locked by `build.zig`)

Hanu's 4 layers follow `honk`'s `IR → Dataplane → Control → Frontend/App` model. Arrows point from each module to its dependencies.

```mermaid
graph TB
    subgraph L3["L3 · app & frontend (Wiring · Config · Isomorphic Frontends · Terminal Protocol)"]
        MAIN["main.zig · cli.zig · config\nCLI / Config Merge / Model Catalog / Skills Scan / DI Wiring"]
        TUI["tui (direct libvaxis)\nInline Region · Cells · Live Area · Composer · Footer"]
        HEAD["headless\nPlain Text / JSONL Event Stream Frontend"]
        TP["term_proto\nPure OSC 7501 / 7 / 2 / 8 / 52 Encoders"]
    end

    subgraph L2["L2 · runtime (Sole Control Plane)"]
        ENG["hanu_runtime (engine.zig · queue.zig · background.zig)\nSingle-Threaded State Machine · Single Mail · Epoch Fencing\nHead Reconciliation reconcileTo() · Steering · Background Slots & Auto-Wake"]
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
| L0 | `hanu_model` | `honk-ebpf-common` + IR | Closed ADTs, strongly typed IDs, `EventTree` (6 semantic node kinds only), pure `materialize`/`validate`, `ShellSnapshot`, `ProgramStatus`, `MeterSnapshot` and the FreeHand prompt (~200 words) | `std` only | No external I/O, `std.Io` handle, OpenAI fields (`response_id`/`segment_id`/`prompt_cache_key`), `libvaxis` or escape sequences |
| L1 | `hanu_store`<br>`hanu_provider`<br>`hanu_exec`<br>`hanu_mcp` | `honk-outbound` + `honk-nfqueue` + persistence | Each takes only narrow `Opts` value structs.<br>Store: persistence and content-addressed blobs.<br>Provider: API codecs, WS/SSE framing and retries.<br>Exec: real `bash -c` with `ShellSnapshot` and bounded output.<br>MCP: tools over stdio. | `L0` + `std`; `hanu_mcp` uses only `std` | No dependencies on each other or on `config`. Only `store` manages the persisted tree. `provider`/`exec`/`mcp` never mutate it directly. |
| L2 | `hanu_runtime` | `honk-core` control plane + generational registry | All control decisions: one bounded `Mail`, epoch fencing, inline `reconcileTo()`, steering queue, background slots and auto-wake. Derives the authoritative `ProgramStatus` and calls frontend observers synchronously. | `L0` + `L1` | No `libvaxis`, escape sequences or second event queue |
| L3 | `hanu_app`<br>(`config` / `term_proto` / `tui` / `headless` / `main`) | `honk-config` + `observe` + UI/CLI entry | Loads layered config, scans the model catalog and Skills, and wires dependencies. Provides pure OSC 7501/7/2/52 encoding, OSC 8 target validation, an `omp`-inspired TUI using `libvaxis` directly, and a headless frontend. | `L0`–`L2`; only `tui` depends on `libvaxis` | Never send network requests or spawn business subprocesses directly, mutate `EventTree` or add forwarding wrappers around `libvaxis`. |

### 1.1 Five Isomorphic Unifications & Sole Proven Performance Exemption

1. Responses uses `provider/codec.zig` for WS and HTTP SSE. Chat Completions uses `provider/chat.zig` for SSE. Both use `provider/common.zig` for history, Bash validation and results, and `provider/segment.zig` for retry policy.
2. TUI and headless share `L2.Runtime` and `L3.term_proto` (OSC 7501/7/2). The core has no `if (is_tui)` branches.
3. Forward progress, `ContextEdit`, `/rewind`, `--resume` and WS replay all use one pure L0 function, `project`. `materialize` takes an allocator, tree, head and resolved blobs. For a verified journal, `materializeJournal` needs only the latest baseline blob.
4. The model's `[meter ...]` and the human view (TUI footer and `/context`) are pure renderings of the same `L0.Budget`. `MeterSnapshot` supplies cumulative totals.
5. `ContextEdit` snapshots and provider `opaque_blobs` share one L1 `blobs/<sha256>` store. TUI streaming and truncated model output share one L1 `exec/sink.zig`.

The only pre-registered performance exemption is `L1 exec/sink.zig` (`KEEP(perf-exemption)`). Both pipes read directly into the preview ring. The fixed payload limit ([§6.1](6-invariants.md#61-compile-time-bounded-resource-contracts)) covers neither total memory per call nor process RSS. Both overflow thresholds use the same archive path ([§3.3](3-dataplanes.md#33-hanu_exec-real-bash--c--host-managed-shellsnapshot-design-c--bounded-sink)).

`L3 tui` needs no exemption for standard Zig `frame.reset(.retain_capacity)` or for caching line wraps by width.
