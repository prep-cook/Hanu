# Configuration

Precedence is **command-line flags > `HANU_*` variables > `.hanu/config.json` > user config > defaults**. The user config is `~/.config/hanu/config.json` (`$XDG_CONFIG_HOME/hanu/config.json` if that is set to an absolute path). `HANU_REASONING_EFFORT`, `HANU_CONTEXT_WINDOW` and `HANU_CONTEXT_BUDGET` are among the variables; `hanu config show` prints each effective value and where it comes from. Hanu does not start if [another user could change your user config](../design/5.1-config.md); the message gives the repair.

`reasoning_effort` applies only to the model that was in effect where you set it. In the user config, that is the user config's `model`. If a project, a variable or `--model` then selects another model, Hanu uses that model's `default_effort` from `models.json`, or else `medium` (`high` for Chat Completions). If the model lists its efforts without that level and has no default, set one explicitly; otherwise Hanu stops with `EffortRequired`. To set both for one run, pass `--model` and `--effort` together.

## Setup and /config

`hanu setup` asks for the look, provider, key and model, then saves them to your user files. The first plain `hanu` with no user config and no saved key starts the same way, unless the URL and its key already come from variables or flags.

- **Providers:** OpenAI, Anthropic, DeepSeek, GLM, Kimi, or any OpenAI-compatible URL (Responses API).
- **Key:** if the provider's variable is set (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`, `DEEPSEEK_API_KEY`, `ZAI_API_KEY`, `MOONSHOT_API_KEY`, or `HANU_API_KEY` for a compatible URL), Hanu uses it and saves no copy.
- **Mainland China:** for Kimi or GLM, change the URL to the one your provider gives you.
- **Model list:** if loading it fails, fix the field and press `Enter`, or press `Ctrl+S` and type the model ID. The filter matches any part of a name. Text that is not a listed ID is also offered as the model ID, in the first row.

`/config` edits settings inside a session. `[` `]` switch between the User and Project files, `Enter` edits and then stages a value, `r` resets it, `Ctrl+S` reviews and `Enter` saves. `Esc` discards. `skills_dirs`, and in the User file `extra_headers` and `mcp_servers`, open as lists: `a` adds, `e` edits, `d` removes, `[` `]` reorder directories and `Ctrl+G` goes back. Header values and MCP arguments are masked on screen but saved as plaintext in `config.json`. Values set by environment variables are read-only. Language, theme and `notify` apply on save, `tui` and `symbols` on the next start, everything else in the next session.

## Providers

Without setup, Hanu connects to the Responses API at `http://127.0.0.1:8317/v1` with the model `gpt-5.4` and the key in `HANU_API_KEY`. `HANU_BASE_URL` and `HANU_MODEL` override the first two.

To use a second provider, open `/config`, choose User and open **Add provider**, or add it to your user `config.json` by hand:

```json
{
  "base_url": "https://gateway.example/v1",
  "api_key_env": "WORK_KEY",
  "providers": {
    "local": {"base_url": "http://127.0.0.1:8317/v1", "api_key_env": "LOCAL_KEY"}
  },
  "model": "local/gpt-6.3-astra"
}
```

**Switch with [`/model`](commands.md#switch-model-or-provider).** `local/gpt-6.3-astra` uses the `local` provider; a name without a configured prefix uses the top-level one. A named provider's key variable must differ from the top-level one and not start with `MCP_`; named providers ignore `--api-key-env` and `HANU_API_KEY_ENV`. Project config can name a model but not move it to another provider. Check with `hanu status` and `hanu probe --model local/gpt-6.3-astra`. Details are in [named providers](../design/5.1-config.md#named-providers).

### Model catalog

A model that needs an API other than Responses must be listed in `models.json`, beside your user config or in `.hanu/` (a saved key works only if your user file names the same API). Setup writes this for you; by hand:

```json
{
  "version": 1,
  "models": {
    "deepseek-v4-pro": {"api": "chat_completions", "profile": "deepseek", "default_effort": "high"},
    "claude-sonnet-5-5": {"api": "messages", "max_tokens": 32000}
  }
}
```

`api` is `responses`, `chat_completions` or `messages`. Chat Completions also needs `profile`: `deepseek`, `glm` or `kimi`. Hanu never guesses these from the model name. `.hanu/models.json` can override fields for a project, except `price`. With `messages`, raise `max_tokens` if answers stop at the limit (default 16,384).

Chat and Messages store reasoning as plaintext in the session directory and do not support background tasks. More in [model catalog](../design/5.1-config.md#model-catalog).

## API keys

`hanu status` shows where the next launch gets its key: `env NAME`, `saved (…)` or `none`. A non-empty environment variable wins over a saved key. The variable is chosen by `--api-key-env`, `HANU_API_KEY_ENV`, `api_key_env`, then `HANU_API_KEY`.

To save or replace a key, open `/config`, choose User and open **Provider** (or a named provider's row). Check `base_url`; on **API key**, press `[` or `]` for Save or Replace, `↓` to type it, `Enter` to stage and `Ctrl+S` to review. Choose **Restart now** to use it in this session. Blank input never deletes a key; Remove does.

Saved keys are **plaintext** in `~/.config/hanu/credentials` (mode `0600`), and Bash and MCP programs run as you can read them. If Hanu reports group or other read access:

```sh
chmod 600 "$HOME/.config/hanu/credentials"
```

A saved key is tied to its URL and API: change either and save it again. Use HTTPS for remote gateways. Commands Hanu runs do not inherit the key variables. After you switch provider in `/config`, `unset` the old variable in your shell, or commands in sessions that never used it can read it.

Those commands still run as you. On Linux, Hanu requests protection at startup: while it is in effect, your other processes need `CAP_SYS_PTRACE` to read its environment or memory, and Hanu leaves no core dump. A relaunch lifts it briefly. Commands can still read:

- the saved key
- shell startup files that export a key
- the environment of the shell or script that started Hanu
- on macOS, Hanu's own environment

Advisor background tasks on the top-level gateway can get a separate key: set `worker_api_key_env` (or `HANU_WORKER_API_KEY_ENV`) to its variable name. Bash can read that key. Hanu does not pass it the main key.

## Look

**Theme.** `auto` (default) follows the terminal background. Setup also offers Dark and Light. Built-ins are `main` and `moon` (dark), `dawn` and `mist` (light). Set `theme`, `HANU_THEME` or `--theme`. Your own palettes go in `themes/NAME.json` beside the user config; `/theme NAME` reloads them.

**Symbols.** Set `symbols` in the user config or `HANU_SYMBOLS`:

| Value | Use |
|---|---|
| `auto` (default) | ASCII on the Linux console or a non-UTF-8 locale, otherwise Unicode |
| `unicode` | Standard symbols |
| `nerd` | Icons; needs a [Nerd Font](https://www.nerdfonts.com) |
| `ascii` | ASCII and console box characters. Set it in tmux on the Linux console |

**Display mode.** `tui` or `HANU_TUI`: `default` (inline) or `fullscreen`. See [`/tui`](commands.md#fullscreen-and-mouse).

**Notifications.** When a turn of 10 s or more ends or needs you while the terminal is out of focus, Hanu notifies you. Set `notify` in the user config or in `/config`:

| Value | Use |
|---|---|
| `auto` (default) | Desktop notification in Ghostty, kitty, iTerm2, WezTerm and Sumie on Linux, otherwise the terminal bell. In tmux, the bell |
| `bell` | Terminal bell |
| `off` | None |

## Language

`language` or `HANU_LANGUAGE`: `en`, `zh-TW` or `zh-CN`. Unset, Hanu follows `LC_ALL`, `LC_MESSAGES`, then `LANG`. The Linux console is always English, as are headless and CLI output.

## Limits and prices

`context_window` sets the model's capacity and `context_budget` a soft budget, as a token count or, with a configured `context_window`, a fraction such as `0.5`. Without `context_window`, Hanu uses the limit last cached by `hanu model list`. For turn, cost and time limits in scripts, see [Headless](headless.md#limits).

If history no longer fits the window, `/rewind` to an earlier turn or `/branch NAME ID` there; `/compact` needs the full history too.

To show cost, add a `price` in USD per million tokens to the model in your user `models.json`:

```json
{"price": {"input": 4, "cached_input": 1, "cache_write": 5, "output": 8}}
```

These rates are examples. `input` and `output` are required; `cached_input` defaults to `input`. Kimi and Messages also need `cache_write`. So does a Responses model that reports cache writes; without it, the cost of those responses is unknown. A `price` in a project catalog makes that model's cost unknown. The meter shows `?` for unknown cost and `~` for an estimate. See [pricing](../design/5.1-config.md#pricing).

Advisor background tasks:

| Key | Default | Limit |
|---|---|---|
| `background.max_tasks` | `0` (none) | Tasks at once |
| `background.auto_limit` | `0` (none) | Automatic requests per message from you |
| `background.archive_max` | `5 GiB` | Saved output per command |
| `background.archive_total` | `20 GiB` | Saved output across live tasks |

Output past a size limit is discarded while the command keeps running. See [background commands](../design/5.1-config.md#background-commands).

## Skills and MCP

**Skills** are `<dir>/<name>/SKILL.md` files. Hanu looks in `skills_dirs` (default `~/.agents/skills` and `.hanu/skills`). List them with `hanu skill list` and run one with `/skill NAME`.

**MCP** servers are local stdio programs in the user config. **Even listing their tools runs them as you**, so add only ones you trust. The model reaches them through Bash.

```sh
hanu config set mcp_servers '{"notes":{"transport":"stdio","command":"/opt/bin/notes","args":["--stdio"],"env":{"TOKEN":"MCP_NOTES_TOKEN"}}}'
hanu mcp ls
hanu mcp show notes echo
hanu mcp call notes echo '{"text":"hello"}'
```

`config set` replaces the whole server map. Use an absolute `command`. `env` maps the server's variable to one of yours starting `MCP_`, never to a secret value; export it before starting Hanu. A server receives only `PATH`, `HOME` and these. HTTP servers are not supported. See [MCP configuration](../design/5.1-config.md#mcp-configuration).

## Project files and trust

Hanu loads `.hanu/config.json` from the launch directory without asking, and Bash runs as you with no approval prompt or sandbox. Project config cannot set the gateway, keys, headers, providers, MCP servers, `store`, `tui`, `symbols` or `notify`, but it can change `skills_dirs`. Check unfamiliar projects before giving them credentials. See [trust boundary](../design/5.1-config.md#trust-boundary).

In the agent role, Hanu also adds the nearest `AGENTS.md` (up to 32 KiB, no higher than the Git worktree root) to the prompt.

## Connection problems

- Connection refused: start the gateway at the reported address, or correct `base_url`.
- DNS error: check the hostname.
- TLS error: check the URL scheme and the gateway certificate.
