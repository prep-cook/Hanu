# 1. Layers and forbidden imports

`build.zig` enforces module imports at compile time. It cannot check which fields a caller reads. Arrows point to dependencies.

```mermaid
graph TB
    subgraph L3["L3 · Application and frontends"]
        MAIN[hanu_app] --> CFG[config]
        MAIN --> TUI[tui]
        MAIN --> HEAD[headless]
        TUI --> TP[term_proto]
        HEAD --> TP
    end
    subgraph L2["L2 · Control"]
        ENG[hanu_runtime]
    end
    subgraph L1["L1 · Data planes"]
        STR[hanu_store]
        PROV["hanu_provider: Responses, Chat Completions, Messages"]
        EXEC[hanu_exec]
        MCP[hanu_mcp]
    end
    subgraph L0["L0 · Model"]
        MOD[hanu_model]
    end
    MAIN --> ENG
    MAIN --> PROV
    MAIN --> MCP
    CFG --> PROV
    CFG --> MOD
    CFG --> UID[hanu_ownership]
    STR --> UID
    EXEC --> UID
    TUI --> ENG
    TUI --> MOD
    HEAD --> ENG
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

| Layer | Responsibility | Boundary |
|---|---|---|
| L0 | Closed types, strongly typed IDs, `EventTree`, pure projection and validation, shell and meter snapshots, prompt | `std` only. No external I/O or `std.Io` handle. `std.Io.Writer.fixed` formats bytes in memory. |
| L1 | Independent I/O modules with narrow `Opts` values | No peer imports or `config`. Only `store` manages the persisted tree. `hanu_mcp` uses only `std`. |
| L2 | One bounded mailbox (`Mail`), epoch fencing, inline `reconcileTo()`, steering and background tasks | The runtime alone derives `ProgramStatus` and notifies observers synchronously. |
| L3 | Configuration, catalog and Skills lookup, wiring, terminal protocol and both frontends | Never send network requests, launch tools or mutate `EventTree` directly. Only `tui` imports `libvaxis`. |

L3 resolves and saves choices for `/model` and `/effort`. Both commands stay in the TUI. The TUI passes public values to the runtime owner. It never imports `config` or `hanu_store`, and receives no raw settings, headers or credentials from the selection callback. User feedback (`/fb`) likewise goes through `hanu_runtime` commands and snapshots rather than opening storage directly. Plan and task displays belong to the TUI. Progress addresses tasks by full ID and sends confirmed cancellations through the runtime mailbox, never directly to a process. Settlement previews read the saved prefix through `hanu_runtime.openArchiveAt` without rewriting model receipts.

`zig build test-dag` compiles `src/exec/deny_*.zig` with the `hanu_exec` import table, and compiles `src/tui/deny_store.zig` and `src/headless/deny_store.zig` with each frontend's real import table. It checks that the compiler rejects `hanu_store`, `config` and relative imports outside the module where forbidden. The `roundtrip_test` integration test imports both `hanu_exec` and `hanu_store` under its own root.

Keep API fields (`response_id`, `segment_id`, `previous_response_id`, `prompt_cache_key`, `encrypted_content`, `reasoning_content`), HTTP/WS details, `libvaxis` types and terminal escapes out of L0 and L2. `tui` and `headless` share the runtime and `term_proto`. The core has no `if (is_tui)` branches.

L0 defines Unicode space separators and single-line controls. Callers decide which characters to reject. `hanu_ownership` shares descriptor ownership checks, private permissions and directory sync without a peer import between data planes. `Refusal` records why a user file was refused: a cause and the path to display. `config` fills it in. The CLI prints it in English, and the TUI words it from its language table.

During a Bash handover L1 `exec` retains the pipe and the only right to reap. L2 arbitrates controls, asks L1 `store` to publish the transfer and gives the existing future to a task slot. Frontends receive values, never process handles.

Within `hanu_store`, `session.zig` owns publication. `journal.zig` supplies framing and replay; `scan.zig` uses the same framing for read-only inventory and Stats. Only recovery repairs torn tails. Neither inventory nor archives imports the writer. See the [source layout](7-source-layout.md).

`hanu_provider` imports only `std` and `hanu_model`. `zig build test-dag` compiles negative fixtures with the provider’s actual imports: importing `hanu_store`, `config` or a relative path outside `src/provider` must fail. Inside the module, catalog GETs and model requests share HTTP primitives. Neither depends on the other.

## Performance exception

`L1 exec/sink.zig` is the only approved exception (`KEEP(perf-exemption)`). Foreground Bash uses one output pipe. Read it directly into the preview ring. Background tasks use `exec/archive.zig` without a ring. Streaming previews and truncated model output use the same collector. [§6.1](6-invariants.md#61-resource-limits) bounds only its payload, not all memory per call.

`L3 tui` needs no exception for `frame.reset(.retain_capacity)` or caching line wraps by width.
