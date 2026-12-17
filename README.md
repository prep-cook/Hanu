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

By default Hanu connects to the OpenAI Responses API at `http://127.0.0.1:8317/v1` with model `gpt-5.4`. Export your gateway credential in `HANU_API_KEY`.

```sh
hanu                                    # Start TUI in default agent role; accepts an optional first message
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

## Documentation

- [Commands and keys](docs/en/guide/commands.md)
- [Sessions and resume](docs/en/guide/sessions.md)
- [Headless mode](docs/en/guide/headless.md)
- [Configuration](docs/en/guide/configuration.md): configuration, MCP, the model catalog (DeepSeek, GLM, Kimi), Claude via Messages, pricing and usage, themes and the interface language
- [Architecture and design](docs/en/DESIGN.md)

## Contributing

This repository does not accept pull requests from outside contributors. Report bugs and suggestions in issues.

[AGPL-3.0-only](LICENSE)
