# Configuration

Precedence is **CLI > `HANU_*` environment > `.hanu/config.json` > user config > built-in defaults**. User config is read from absolute `$XDG_CONFIG_HOME/hanu/config.json`, otherwise `$HOME/.config/hanu/config.json` (requires an absolute `HOME`). The optional user catalog `models.json` goes beside the user config. For matching model IDs, `.hanu/models.json` can override individual fields except `price`.

Run `hanu config show` in the project directory to see each effective value and its source. For example, `project` means the value comes from `.hanu/config.json`, and `env` means an environment variable overrides it. Hanu hides header values.

Override the gateway, model, reasoning effort, context window or soft budget via `HANU_BASE_URL`, `HANU_MODEL`, `HANU_REASONING_EFFORT`, `HANU_CONTEXT_WINDOW`, `HANU_CONTEXT_BUDGET`, or CLI flags.

If the gateway refuses the connection, start it at the reported address or correct `base_url` in your user config. For DNS errors, check the hostname. For TLS failures, check the URL scheme and the gateway certificate.

If the history exceeds the model’s context window, use `/rewind` to select an earlier turn or `/branch NAME ID` to start a branch there. `/compact` needs the full history too.

Trust boundary: Hanu loads `.hanu/config.json` from the launch directory without a trust prompt. Project configuration can never set `providers`, `base_url`, `store`, `api_key_env`, `extra_headers`, `worker_api_key_env`, `mcp_servers`, `tui`, `symbols` or `aa_api_key_env`: every command that reads one of these keys rejects a non-null project value with `InvalidConfig`, and commands that do not read it ignore it. Other protected keys may have environment or flag overrides; `aa_api_key_env` and `worker_api_key_env` have only environment overrides. Hanu reserves `Authorization`, `x-api-key` and `anthropic-version` regardless of case. Project configuration can still change Skills directories; `bash` runs with the current user's privileges, with no per-command approval prompt or built-in sandbox. Inspect unfamiliar project configs before supplying credentials.

For the agent role, Hanu adds up to 32 KiB of the nearest `AGENTS.md` to the model prompt at session start and on `--resume`. Inside a Git worktree, the search starts at the launch directory and stops at the worktree root; outside Git, Hanu checks only the launch directory. Symlinks are followed only when their resolved target stays strictly inside that root; Advisor skips the search.

## Using two gateways

Keep your current gateway at the top level of your user `config.json`. Add the second one under `providers`:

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

Export `WORK_KEY` and `LOCAL_KEY`. A named provider must use a different key variable from the flat gateway and cannot use an `MCP_` variable.

Only the flat gateway uses `worker_api_key_env`. With `local`, neither foreground nor background commands receive a worker key.

Run `hanu status` and check for `Provider: local` and `Key: env LOCAL_KEY`. Run `hanu probe --model local/gpt-6.3-astra` to test `local`. Use `hanu --model gpt-6.3-astra` for the first gateway. Only a configured prefix selects a provider. For example, `vendor/x` stays intact unless you define `vendor`.

A project inherits the user’s gateway (`y` becomes `local/y` under `local/x`); Hanu rejects a different configured prefix.

Use the same names in `models.json`. `local/gpt-6.3-astra` can reuse the API, effort levels and window of `gpt-6.3-astra`, but needs its own `price` for a hard cost limit.

`/model` lists the models of both gateways. Choosing one on the other gateway restarts Hanu into the same session. If a provider has no entry in `models.json`, type the model yourself, for example `/model local/gpt-6.3-astra`. Hanu then uses the Responses API unless the catalog has an entry for the ID after the prefix. For another API, add the model with `a` in the picker.

To add a gateway without editing the file, open `/config`, choose User and open Add provider. Fill in the name, URL and key variable, then save as described [below](#check-the-gateway-key). To change a gateway, open its row. If you change the URL, a saved key stays with the old address. Choose Replace to save one for the new address.

## Set up a provider

Run `hanu setup` to choose the look, provider, key and model. On the key screen, `Enter` asks the provider for its models. If that fails, read the reason, correct the field and press `Enter` again, or press `Ctrl+S` and type the model ID.

If a variable such as `OPENAI_API_KEY` is set, Hanu uses it and saves no copy. For a Kimi or GLM account in mainland China, change the URL to the one your provider gives you. If setup says that a variable or flag overrides your choice, remove it and start again. Setup changes only your own files; a project can still choose another model.

## Check the gateway key

Run `hanu status` to check the next launch without contacting the gateway. `Key: env NAME` means the named variable supplies the key. For a named provider, Hanu checks its `api_key_env`. Otherwise it checks the variable selected by `--api-key-env`, `HANU_API_KEY_ENV`, user `api_key_env` or the default `HANU_API_KEY`, in that order. An invalid nonempty value stops the launch.

If the variable is unset or empty, Hanu checks `$HOME/.config/hanu/credentials`, even when `XDG_CONFIG_HOME` points elsewhere. `Key: saved (GLM)`, for example, means the saved GLM key matches the selected API, profile and final base URL, including the proxy path. If you see `Key: none`, check the model in your user catalog and any URL overrides.

Hanu resolves `$HOME` once, so `$HOME` or any parent directory can be a symlink. Below `$HOME`, Hanu refuses to read or save keys if `.config`, `hanu` or `credentials` is a symlink.

The credentials file holds **plaintext**. Bash and MCP programs running as you can read it. Use a regular file with one link, owned by you. If Hanu reports group or other read access, run:

```sh
chmod 600 "$HOME/.config/hanu/credentials"
```

Hanu never repairs the file automatically. A valid environment key still works. Nested workers and Artificial Analysis use only environment keys. Hanu warns before sending a key over non-loopback HTTP. Use HTTPS for remote gateways. Provider error messages hide the active key and nonempty extra header values.

To store a key in `/config`, choose User:

1. Open Provider, or the row of a named provider. For the flat gateway, use `[` and `]` to choose the provider and `↑` and `↓` to move between fields. Check `base_url` and `api_key_env`. You can clear extra headers when changing destinations.
2. On API key, choose Save or Replace. Press `↓` and type or paste the key. Blank input never deletes a key. Choose Remove to delete the record. Use environment requires a nonempty variable. If you unset it later, Hanu still checks for a matching saved key.
3. Press `Enter` to stage. If you changed providers, choose a model or press `a` to add one. Separate supported efforts with commas, for example `low,high`. Use `[` and `]` to choose the default effort. Press `e` to edit a model’s prices in USD per million tokens. `Ctrl+G` returns to the Config list.
4. Press `Ctrl+S`. Check the destination, header names and key source before pressing `Enter`. Non-loopback HTTP requires a second confirmation. After saving, choose Later to keep the current connection or Restart now to reload settings and resume this session.

You can also click the fields and choices. Click the key field to focus it before pasting. Choosing Save in the form does not write the key. Click the `Ctrl+S` label to review the changes, then follow the `Enter` prompts at the bottom. Clicking a row twice cannot approve HTTP, save a key or restart Hanu.

Switching providers resets `api_key_env` to `HANU_API_KEY`. Unset the old variable in your shell. Commands can read it in new sessions and in resumed sessions that never used it as a key.

Changing `api_key_env` does not require a new session. On resume or `--fork`, commands inherit neither the current key variables nor those recorded by this session. Hanu records the names, not the keys. [Other environment changes](sessions.md) no longer block resume.

## Limit Advisor background tasks

In the project directory, run `hanu config set background.max_tasks 3`, then `hanu config get background.max_tasks` to check the effective value. Project settings can override the user file. In a new interactive Advisor session on Responses, a fourth watch returns `background.max_tasks=3 reached` rather than waiting if three slots are occupied. `/bg ls` shows occupied and running counts.

| Key | Default | Purpose |
|---|---|---|
| `background.max_tasks` | `0` | Limit occupied slots. `0` adds no user limit. Positive integers may not exceed 65,536. |
| `background.auto_limit` | `0` | Limit automatic requests (including tool follow-ups) per human turn. `0` adds no limit. |
| `background.archive_max` | `5 GiB` | Size limit for each foreground or background Bash archive. |
| `background.archive_total` | `20 GiB` | Archive budget across live tasks, excluding historical archives. |

Use positive integer byte counts or strings such as `"512 MiB"` with a positive integer and `KiB`, `MiB` or `GiB`. The total may be smaller than the per-task limit.

At either limit Hanu keeps the saved prefix. The command keeps running. Hanu counts and discards further output from that task, even if space becomes available later. `/bg ls` shows saved and observed bytes. The next model request and the final result report which limit applied (`archive_max` or `archive_total`) and the byte offset of the cut. Older archives still take up disk space.

Hanu tries to raise the soft file descriptor limit to the hard limit at startup. It reserves 64 descriptors when launching tasks. `fd_headroom` means insufficient or unknown capacity. If Bash fails to start, the task result names the error, for example `spawn_failed: SystemResources`. Other tasks continue.

Start results, completion notices and request summaries report the running count and `memory: X GiB available of Y GiB`. Linux reads `MemAvailable` and `MemTotal`. With a finite cgroup v2 limit, Y is `memory.max` and X is the smaller of `MemAvailable` and `max(0, memory.max − memory.current)`. On macOS, X is the sum of free, inactive and purgeable pages from `host_statistics64` times the page size. Y is `hw.memsize`. Missing values read `unknown`. The model decides how to proceed. Hanu neither warns nor refuses work based on memory.

On Linux, background Bash tries to set `oom_score_adj` to the greater of its current value and 500 before running the command. All descendants inherit the adjustment, including daemons. Read or write failure does not block launch. A `SIGKILL` result reports signal 9 without guessing the cause.

## Use a local MCP server

**Even `ls` runs local programs as you.** Configure only servers you trust. The model runs these commands through Bash, its only tool; Bash can read MCP credentials, and server output can enter the session archive. No model API key is required for the MCP CLI.

For example, `/opt/bin/notes` is a stdio server with an `echo` tool. Export `MCP_NOTES_TOKEN` before starting Hanu if it needs a token. `config set` replaces the entire server map. Omit `env` if no token is needed.

```sh
hanu config set mcp_servers '{"notes":{"transport":"stdio","command":"/opt/bin/notes","args":["--stdio"],"env":{"TOKEN":"MCP_NOTES_TOKEN"}}}'
hanu mcp ls
hanu mcp show notes echo
hanu mcp call notes echo '{"text":"hello"}'
hanu mcp call notes echo '{"text":"hello"}' -f json -c tool -c content
```

Use an absolute executable path. Hanu passes arguments literally in `/` and forwards only `PATH`, `HOME` and explicit bindings. Map each target to an `MCP_` variable name, never a secret value. `config get mcp_servers` shows only server names and transports. A missing or empty binding makes that server unavailable. Every command contacts servers live over stdio. There is no cache or HTTP transport.

`call` prints text even on a pipe. Use `-f json` for typed content or `-c` to select fields. For a tool named `-echo`, use `hanu mcp show notes -- -echo`. Partial lists and tool errors still print results but exit `1`. If a reply is lost, check what happened before calling again.

## Model catalog: DeepSeek, GLM and Kimi

Set `api` and `profile` in `models.json`. Hanu never infers either from a model ID or the gateway's `/models` list. If `api` is absent or `"unknown"`, Hanu warns and uses Responses. Chat Completions requires a `deepseek`, `glm` or `kimi` profile. Other APIs do not accept `profile`. If the catalog is invalid, Hanu names the file and reason on stderr, or both files when fields from both catalogs cause the error.

```json
{
  "version": 1,
  "models": {
    "deepseek-flash": {"api": "chat_completions", "profile": "deepseek", "default_effort": "high"},
    "deepseek-v4-pro": {"api": "chat_completions", "profile": "deepseek", "default_effort": "high"},
    "glm-5.3": {"api": "chat_completions", "profile": "glm", "default_effort": "high"},
    "glm-5.4": {"api": "chat_completions", "profile": "glm", "default_effort": "high"},
    "kimi-k3": {"api": "chat_completions", "profile": "kimi", "default_effort": "high"},
    "kimi-k3.1-pro": {"api": "chat_completions", "profile": "kimi", "default_effort": "high"}
  }
}
```

Choose one trusted base URL per run. Export the corresponding Bearer token in `HANU_API_KEY` or the variable named by `--api-key-env`. The profile never sets the destination; use `base_url` in the user config, `HANU_BASE_URL` or `--base-url`. Hanu preserves proxy paths and appends `/chat/completions` once.

```sh
hanu model list --offline -c id -c api -c profile
hanu probe --model deepseek-flash --base-url https://api.deepseek.com --api-key-env DEEPSEEK_API_KEY
hanu probe --model glm-5.4 --base-url https://api.z.ai/api/paas/v4 --api-key-env GLM_API_KEY
hanu probe --model kimi-k3 --base-url https://api.moonshot.ai/v1 --api-key-env MOONSHOT_API_KEY
```

Chat uses SSE for `transport: "auto"` or `"sse"`. `"ws"` and `store: true` cause `InvalidConfig`. DeepSeek and GLM explicitly enable thinking. Kimi’s thinking mode is always on. Hanu omits `thinking` and requests up to 16,384 output tokens. The Kimi probe reports cache writes as `writes`. Use `--effort low|high|max` (default `high`). `hanu model show ID` shows the profile and its source.

**Chat reasoning is stored in plaintext** under the session's `blobs/` directory. Hanu omits private reasoning when switching APIs, endpoints or models. Notes and edited rows can replay without reasoning. Chat does not support Advisor background tasks: `/bg` is refused: the TUI says why and headless runs report `TaskUnavailable`. If the selected history contains background results, resume on Responses or rewind before those results.

## Claude via Anthropic Messages

Set the endpoint and key variable in your **user** `config.json`:

```json
{
  "base_url": "https://api.anthropic.com",
  "api_key_env": "ANTHROPIC_API_KEY",
  "model": "claude-sonnet-5-5"
}
```

In `models.json` beside it, select `messages` without a `profile`:

```json
{
  "version": 1,
  "models": {
    "claude-sonnet-5-5": {"api": "messages"},
    "claude-opus-5-5": {"api": "messages"}
  }
}
```

Export `ANTHROPIC_API_KEY` in your shell, then run `hanu probe` from your project. Look for `sse PASS: api=messages` and token counts, including cache writes. Then try `hanu -p 'Run pwd and report the directory.'` and `hanu -c -p 'Which directory was that?'`.

Messages requires SSE (`auto` or `sse`) and `store:false`. It uses adaptive thinking with `--effort low|medium|high|xhigh|max` (default `medium`). **Hanu stores thinking text in plaintext** in the session's `blobs/` directory. On resume it replays signed blocks unchanged only for the original API, endpoint and model.

If a response stops at `max_tokens`, raise `max_tokens` in the model’s `models.json` entry. Hanu requests 16,384 output tokens by default. Stay within the model’s synchronous output limit.

## Pricing and usage

Add `price` to the model entry in `models.json`. Replace these example rates with your own in USD per million tokens. Use nonnegative decimals without exponents and at most nine fractional digits, excluding trailing zeros. Set `price` only in the user catalog. If a project entry contains `price`, Hanu warns once and treats that model’s price as unknown, even if the user catalog lists a price. Check the rates with `hanu model show ID` or `hanu model list -c id -c price`.

```json
{"price": {"input": 4, "cached_input": 1, "cache_write": 5, "output": 8}}
```

Input includes cache reads and writes. `cached` counts reads only. Without `cached_input`, reads cost the same as ordinary input. For 10 input tokens including 3 reads and 2 writes, plus 7 output tokens, the example rates give `5×4 + 3×1 + 2×5 + 7×8 = 89` µUSD. Hanu rounds the sum once per attempt.

The meter and `/context` show `?` for unknown cost and `$0` for known zero. If the provider omits reads, Hanu estimates the cost with zero reads and adds a `~` prefix.

If a Kimi response omits `prompt_tokens_details.cache_write_tokens`, Hanu counts zero writes. Moonshot reports writes only for models that bill them, so if it ever drops the field after a real write, the shown cost is a lower bound. A hard cost cap still requires `price.cache_write` at startup.

In chat, `/status` shows the current session and key source. `/config` lists where each setting came from. `/usage` and `/cost` open Usage. Use `Tab` or `→` to cycle through Status, Config, Usage and Stats. `Shift+Tab` or `←` goes back. Scroll with `↑`/`↓` and close with `Esc`.

In Config, press `[` or `]` to choose the user or project file. Press `Enter` to edit a setting and again to stage it, or `r` to reset it. Press `Ctrl+S` to review and `Enter` to save. `Esc` discards unsaved changes. Settings supplied by environment variables are read-only. Language and theme changes apply on save. `tui` and `symbols` apply on the next start; to switch the display mode now, use [`/tui`](commands.md). Other changes apply next session.

Open `skills_dirs` in either file, or `extra_headers` and `mcp_servers` in the user file. Press `a` to add, `e` to edit or `d` to remove an entry. In the directory list, use `[` and `]` to change the search order. In a form, use `↑` and `↓` to switch fields. Press `Enter` to stage the entry and `Ctrl+G` to return to the main list. Header values and literal arguments are masked on screen but stored as plaintext. Switching tabs or suspending Hanu clears unsaved masked input.

In Usage, press `[` or `]` to switch between Session and Agents. Session shows this session's cost, cache hit rate and tokens from the meter. Agents lists this session's workers from the same ledger as `hanu usage --agents`, with a total; `r` reads it again. Stats covers every session on this machine: a 52-week activity heatmap, then sessions, active days and per-model tokens, cost and share; `r` switches between all time, 7 days and 30 days. A model without a price shows `—` and a note to set one.

## Themes

By default, `"theme": "auto"` follows the terminal's background: `main` on dark, `dawn` on light. A terminal that does not report its background gets `main`, and the Linux console gets a 16-colour palette. The built-in themes are dark `main` and `moon`, and light `dawn` (all Rosé Pine) and `mist`. Select one via `hanu --theme dawn`, `HANU_THEME`, or `"theme": "dawn"`. Place custom JSON palettes at `~/.config/hanu/themes/<name>.json` and reload them live with `/theme <name>`. The name `auto` is reserved.

## Symbols

`"symbols"` in the user file, or `HANU_SYMBOLS`, selects the symbols Hanu draws with. Changes apply on the next start.

| Value | Symbols |
|---|---|
| `auto` (default) | `ascii` on the Linux console (`TERM=linux`) or when the locale is not UTF-8, otherwise `unicode` |
| `unicode` | The standard set |
| `nerd` | Icons for the working mark, bowl, check mark and prompt. The terminal must use a [Nerd Font](https://www.nerdfonts.com) |
| `ascii` | ASCII plus the box lines, blocks and arrows in the console's default font |

Inside tmux on the Linux console, `TERM` is no longer `linux`; set `HANU_SYMBOLS=ascii` there. Copying in Hanu gives the original text. Text you select with the terminal's own mouse selection has the symbols you see.

## Language

The TUI's `/` popup, `/help` and settings panel come in English, Traditional Chinese (Taiwan) and Simplified Chinese. Select one with `"language": "zh-TW"` (`en`, `zh-TW` or `zh-CN`) or `HANU_LANGUAGE`. Unset, Hanu follows the locale: `LC_ALL`, then `LC_MESSAGES`, then `LANG`. `zh_TW`, `zh_HK` and `zh_Hant` select Traditional Chinese, any other `zh` Simplified Chinese, anything else English. On the Linux console (`TERM=linux`) it is always English. `hanu config show` reports that case with the source `locale`. Commands, keys and headless output stay English.
