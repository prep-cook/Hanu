**English** | [简体中文](../zh/DESIGN.md)

# Hanu architecture and design

| Section | File | Scope |
|---|---|---|
| §0 | [0-philosophy.md](design/0-philosophy.md) | Feature criteria and design rules |
| §1 | [1-layers.md](design/1-layers.md) | Module dependencies and forbidden imports |
| §2 | [2-model.md](design/2-model.md) | Event tree, context edits, prompt and meter |
| §3 | [3-dataplanes.md](design/3-dataplanes.md) | Storage, provider, Bash and MCP |
| §4 | [4-runtime.md](design/4-runtime.md) | Turn ownership, cancellation, steering and limits |
| §5.1 | [5.1-config.md](design/5.1-config.md) | Configuration, named providers, commands and model catalog |
| §5.2 | [5.2-tui.md](design/5.2-tui.md) | Terminal interaction and session switching |
| §5.3 | [5.3-herdr.md](design/5.3-herdr.md) | Terminal protocol, headless events and exit codes |
| §6 | [6-invariants.md](design/6-invariants.md) | Resource limits, failures and recovery rules |
| §7 | [7-source-layout.md](design/7-source-layout.md) | Source layout |
| §8 | [8-future.md](design/8-future.md) | M4 proposals for plugins, hooks and RPC |

## Review drafts (not current contracts)

- [Feedback and recursive self-improvement (RFC v2)](rfc/feedback-rsi-v2.md)
