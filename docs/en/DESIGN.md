**English** | [简体中文](../zh/DESIGN.md)

# Hanu Architecture & Design (V2 · Converged Layered Isomorphism)

> **Positioning**: Combines [FreeHand](https://github.com/microsoft/FreeHand)'s minimal, high-autonomy model contract, [The Harness Playbook](https://stencil.so/blog/harness-playbook)'s unified state tree and deterministic reconciliation, and [`daeuniverse/honk`](https://github.com/daeuniverse/honk)'s strict unidirectional layered isomorphism discipline — built in **Zig `0.17.x` + `libvaxis`** as a lightweight, low-latency, high-density Agent Harness with native **`herdr-core` (`hc`)** integration (supporting Linux and macOS).

---

| Section | File | Scope |
|---|---|---|
| §0 | [0-philosophy.md](design/0-philosophy.md) | Feature criteria and design rules |
| §1 | [1-layers.md](design/1-layers.md) | Module dependencies and forbidden imports |
| §2 | [2-model.md](design/2-model.md) | Event tree, context edits, prompt and meter |
| §3 | [3-dataplanes.md](design/3-dataplanes.md) | Storage, provider, Bash and MCP |
| §4 | [4-runtime.md](design/4-runtime.md) | Turn ownership, cancellation, steering and limits |
| §5.1 | [5.1-config.md](design/5.1-config.md) | Frontend configuration, CLI and model catalog |
| §5.2 | [5.2-tui.md](design/5.2-tui.md) | Terminal layout, keys and slash commands |
| §5.3 | [5.3-herdr.md](design/5.3-herdr.md) | Terminal protocol, headless events and exit codes |
| §6 | [6-invariants.md](design/6-invariants.md) | Resource limits, failures and recovery rules |
| §7 | [7-source-layout.md](design/7-source-layout.md) | Zig modules and accepted milestones |
| §8 | [8-future.md](design/8-future.md) | M4 proposals for plugins, hooks and RPC |
| §9 | [9-defaults.md](design/9-defaults.md) | Gateway, session location and segment lifetimes |
