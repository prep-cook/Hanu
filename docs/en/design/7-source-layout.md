# 7. Source layout

See the [directory map](../../../AGENTS.md#layout) for source and test locations and [§1](1-layers.md) for module ownership and allowed imports.

The Messages codec is in `src/provider/messages.zig`.

`src/config/auth.zig` resolves gateway credentials and identifies their source. `src/config/credentials.zig` checks saved keys against the selected gateway and stages changes for the batch writer in `src/config/files.zig`.

`src/ownership.zig` checks the owner of an open descriptor for `config`, `hanu_store` and `hanu_exec`.

`src/store/inventory.zig` walks sessions and verifies journal batches. `src/store/stats.zig` owns the daily cache and range summaries. `src/runtime/engine.zig` exports both APIs. L3 resolves the private cache directory and supplies the clock reading.
