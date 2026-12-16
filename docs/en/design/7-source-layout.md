## 7. Zig `0.17.x` Source Layout & Accepted Milestones

### 7.1 Directory Tree (brace notation groups sibling files; tests and forbidden-import fixtures omitted)

```text
build.zig                    # Module DAG assembly, optional TUI, unit tests & negative compile guards
build.zig.zon                # Pinned lazy libvaxis dependency
src/
├── model/{types,context,prompt,feedback,task}.zig                           # L0: values, lineage, projection, feedback, tasks
├── store/{files,session,handoff,inventory}.zig                              # L1: persistence, handoff & read-only session inventory
├── provider/{probe,common,codec,chat,segment,transport,wire_ws,wire_sse,catalog}.zig    # L1: API codecs, transport & catalog observation
├── exec/{bash,sink,snapshot,turn_diff}.zig                                  # L1: execution & snapshots
├── mcp/{root,rpc,stdio}.zig                                                 # L1: MCP over stdio
├── runtime/{engine,queue,background}.zig                                    # L2: control plane, mailbox & background slots
├── app/{main,cli,objects,output}.zig                                        # L3: CLI grammar, object commands, MCP wiring and output
├── config/{config,mcp,skills,models,advisor,cache,files}.zig                # L3: config, MCP definitions, model catalog & Skills
├── term_proto/root.zig                                                      # L3: OSC encoding
├── headless/root.zig                                                        # L3: plain text / JSONL frontend
└── tui/{app,region,cells,view,slash,ui,command,input,render_text,overlays,progress,todo,selection,find,pager,markdown,media,theme}.zig # L3: interactive frontend
```

### 7.2 Accepted Milestones (M0 → M3)

| Milestone | Implementation & Verification Boundary |
|---|---|
| M0 | Locked the module DAG, dependencies and config precedence. Compiled real `libvaxis` and `probe`. Missing credentials return `SKIP`, never authentication success. |
| M1a | Event tree, single-writer transactions, Bash snapshots and bounded output capture. Verified across restarts and with byte-exact archives. |
| M1b | WS and SSE share a codec and budget. Headless drives the same runtime. Verified wire frames at the peer and counted real Bash spawns under fencing. |
| M2 | Alt-Screen editor (later replaced by the inline region, [§5.2](5.2-tui.md#52-single-authoritative-libvaxis-tui-no-pseudo-dual-mode-no-wrapper-shells)), cards, scrolling and status protocol. Verified first prompt, paste, paging, steering and interrupts in a private PTY / `hc` server. |
| M3 | Branches, head reconciliation, `/context`, Pager and crash recovery. Verified in-flight cancel and replay, TTL segmentation, handshake fallback and persisted host telemetry. |
