<p align="center"><img src="docs/assets/hanu.svg" width="120" alt="Hanu"></p>

# Hanu

Hanu is a terminal coding agent for Linux and macOS whose model uses one tool, `bash`. It runs as a terminal UI or headless in scripts, on one shared runtime.

**English** | [简体中文](README.zh-CN.md)

<p align="center"><img src="docs/assets/chat.en.png" alt="Hanu fixes a failing test: a grouped Bash summary, the test output, a short answer and the diff of cart.py"></p>

## Install

Requires Linux or macOS, and `bash` and an `env` supporting `-0` on `PATH`.

```sh
v=0.1.0-alpha.10 target=x86_64-linux       # or aarch64-linux, aarch64-macos
curl -fLO https://github.com/prep-cook/Hanu/releases/download/v$v/hanu-$v-$target.tar.gz
tar -xzf hanu-$v-$target.tar.gz hanu
mkdir -p ~/.local/bin && install -m 755 hanu ~/.local/bin/   # or another directory on PATH
```

The [release page](https://github.com/prep-cook/Hanu/releases) has the checksums and known limits. The macOS binary is not notarized: after downloading it with a browser, run `xattr -d com.apple.quarantine hanu`.

## Build from source

Requires Zig `0.17.1` as well. From the repository root:

```sh
zig build                 # Installs to zig-out/bin/hanu; first TUI build fetches pinned dependencies
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

For script mode only, run `zig build -Dtui=false` (skips fetching `libvaxis`); the matching test command is `zig build test -Dtui=false`.

## Quick start

From your project directory:

```sh
hanu                                    # The first start opens setup: look, provider, key, model
hanu -p 'Explain how to run the tests'  # Scripts: one turn, final answer on stdout
hanu setup                              # Change the look, provider, key or model
```

Type a request and press `Enter`. `Esc` cancels a turn, `/help` shows the keys and `/exit` quits.

`hanu -c` continues the last session. In chat, `/model` switches model, or provider with `Tab`, and `/tui fullscreen` goes fullscreen. An existing `credentials` file also stops setup from opening by itself.

<table>
<tr>
<td width="50%" valign="top"><img src="docs/assets/setup.en.png" alt="First screen of hanu setup: choose Auto, Dark or Light, with a preview"></td>
<td width="50%" valign="top"><img src="docs/assets/model.en.png" alt="The /model picker: OpenAI and Anthropic tabs, models with context size and price, and reasoning effort"></td>
</tr>
</table>

In fullscreen mode, click a file name to read the file at the line in question. A window at least 121 columns wide shows it beside the chat, and a narrower one uses the full page. The lines changed in that turn are marked. In any mode, `/open PATH` opens a file.

<p align="center"><img src="docs/assets/reader.en.png" alt="Fullscreen chat on the left with underlined file names, and src/timer.zig open at line 17 on the right with the changed lines marked"></p>

Markdown files open laid out. Press `m` to switch to the source and back.

<table>
<tr>
<td width="50%" valign="top"><img src="docs/assets/markdown.en.png" alt="README.md laid out: headings, a code block, a list and a table"></td>
<td width="50%" valign="top"><img src="docs/assets/markdown-source.en.png" alt="The same file as source, with line numbers"></td>
</tr>
</table>

Fullscreen chat shows the pictures in an answer. Click one to see it on a full page, or use `/open chart.png` in any mode. Terminals with Kitty graphics, such as kitty and Ghostty, show pictures sharply. Other terminals, and the chat outside fullscreen mode, show color blocks.

<table>
<tr>
<td width="50%" valign="top"><img src="docs/assets/preview.en.png" alt="A sharp chart in the chat, with click to open in its title"></td>
<td width="50%" valign="top"><img src="docs/assets/picture.en.png" alt="The same chart on a full page, sharp enough to read every number"></td>
</tr>
</table>

Inside tmux, sharp pictures also need this line in `~/.tmux.conf`. Then run `tmux source-file ~/.tmux.conf`.

```tmux
set -g allow-passthrough on
```

## Memory use

Hanu is one native binary with no JavaScript or other runtime underneath. Idle memory after the first screen:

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
- [Configuration](docs/en/guide/configuration.md)
- [Sessions and resume](docs/en/guide/sessions.md)
- [Headless mode](docs/en/guide/headless.md)
- [Architecture and design](docs/en/DESIGN.md)

## Contributing

This repository does not accept pull requests from outside contributors. Report bugs and suggestions in issues.

[AGPL-3.0-only](LICENSE)
