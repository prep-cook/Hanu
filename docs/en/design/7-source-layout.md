# 7. Source layout

See the [directory map](../../../AGENTS.md#layout) for source and test locations and [§1](1-layers.md) for module ownership and allowed imports.

The Messages codec is in `src/provider/messages.zig`.

`src/config/auth.zig` resolves gateway credentials and identifies their source.
