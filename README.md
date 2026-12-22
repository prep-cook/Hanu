<p align="center"><img src="docs/assets/hanu.svg" width="120" alt="Hanu"></p>

# Hanu

Hanu is a terminal coding agent for Linux and macOS whose model uses one tool, `bash`. An inline TUI and a headless mode share one runtime. See the [design docs](docs/en/DESIGN.md), [philosophy](docs/en/design/0-philosophy.md), [architecture](docs/en/design/1-layers.md) and [TUI behavior](docs/en/design/5.2-tui.md).

**English** | [简体中文](README.zh-CN.md)

## Build

Requires Linux or macOS, Zig `0.17.x`, `bash`, and an `env` supporting `-0` on `PATH`. From the repository root:

```sh
zig build                 # Installs to zig-out/bin/hanu; first TUI build fetches pinned dependencies
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

For script mode only, run `zig build -Dtui=false` (skips fetching `libvaxis`); the matching test command is `zig build test -Dtui=false`.

## Quick start

Run `hanu`. The first start asks for the look, provider, key and model, then opens the chat. Run `hanu setup` to change them later.

For scripts, export the gateway URL in `HANU_BASE_URL` and its key in `HANU_API_KEY`. Without a URL, Hanu connects to the OpenAI Responses API at `http://127.0.0.1:8317/v1`. The default model is `gpt-5.4`.

Run `hanu status` to check the [key source](docs/en/guide/configuration.md) without sending a request. A nonempty environment key takes precedence over a matching saved key. Hanu warns before sending a key over non-loopback HTTP; use HTTPS for remote gateways.

To replace a key from the chat, open `/config` and choose Provider in User settings. Check `base_url`. On the API key row, press `[` or `]` to choose Save or Replace, then `↓` to enter the key. Hanu masks the input and stores one plaintext key per provider in `~/.config/hanu/credentials` (mode `0600`). Only Restart now switches the current connection.

In chat, use `/model` to choose a local catalog entry or `/effort` to adjust reasoning effort without switching models. Press `Enter` to save your default or `s` to apply the choice only to this session. `/effort` can save only when you’re using your default model. A [project override](docs/en/design/5.1-config.md#model-choices) can leave the running session unchanged after a save.

`/status` shows the running session and key source. `/config` shows effective values and their sources. Press `[` or `]` to choose User or Project, `Enter` to edit, then `Ctrl+S` to review and `Enter` to save. `/usage` opens the session meter. Press `Tab` there for machine-wide Stats. Use `[` or `]` to switch between Overview and Models, `r` to change the range and `Esc` to close.

Edit `skills_dirs` in either scope. For `extra_headers` and `mcp_servers`, choose User. In [each list](docs/en/design/5.2-tui.md#editing-settings), use `a` to add, `e` to edit and `d` to remove. Press `Ctrl+G` to return to the main list. Hanu masks header values and MCP arguments on screen but saves them as plaintext in `config.json`.

```sh
hanu                                    # Start TUI in default agent role; accepts an optional first message
hanu setup                              # Choose the look, provider, key and model
hanu advisor                            # Start TUI in Advisor role (~/.config/hanu/advisor.md, background tasks on Responses)
hanu -p 'Explain how to run the tests'  # Final answer on stdout; diagnostics on stderr
hanu probe                              # Responses: WS and SSE by default. Chat and Messages: SSE only
hanu model list --refresh               # Query and cache gateway models alongside local capability metadata
hanu skill list                         # List local Skills without making a model request
hanu mcp ls                             # List live tools from configured servers
hanu mcp show SERVER TOOL               # Inspect a tool's input schema
hanu mcp call SERVER TOOL '{}'          # Call a tool that takes no arguments
hanu config show                        # Show each setting and the layer that set it
```

`probe` reads the model catalog and makes one attempt per selected transport. Without a key it prints `SKIP` and exits `77` without sending a request. Any failed check exits `1`.

## Memory use

Hanu is one statically linked binary with no JavaScript or other runtime underneath. Idle memory after the first screen:

| Agent | Version | Idle RSS | Peak RSS (VmHWM) |
|---|---|---|---|
| Hanu | 0.1.0-alpha | 4.8 MiB | 4.8 MiB |
| Codex CLI | 0.178.0 | 86–90 MiB | 99–102 MiB |
| Claude Code | 2.1.348 | 102.7 MiB | 105–107 MiB |
| Gemini CLI | 0.74.0 | 421 MiB | 421 MiB |
| OpenCode | 1.19.6 | 1.7–1.8 GiB | 1.8–2.3 GiB |

Measured on Linux x86_64 on 2026-12-17. Each agent started in a 120×40 pseudo-terminal with an empty `HOME` and sat idle for 12 seconds. The figures sum `/proc/<pid>/status` over the agent's process tree, across two runs. Gemini CLI and OpenCode were installed from npm. Memory grows with a long conversation, so these are lower bounds for every agent.

## Documentation

- [Commands and keys](docs/en/guide/commands.md)
- [Sessions and resume](docs/en/guide/sessions.md)
- [Headless mode](docs/en/guide/headless.md)
- [Configuration](docs/en/guide/configuration.md): configuration, MCP, the model catalog (DeepSeek, GLM, Kimi), Claude via Messages, pricing and usage, themes and the interface language
- [Architecture and design](docs/en/DESIGN.md)

## Contributing

This repository does not accept pull requests from outside contributors. Report bugs and suggestions in issues.

[AGPL-3.0-only](LICENSE)
