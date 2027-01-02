# Commands and keys

In an empty composer, type `/` to list commands (`Tab` completes, `Enter` runs or completes a command that needs an argument, `Esc` closes) or `/help` to see the keys. Other names work too, such as `/settings` for `/config` and `/quit` for `/exit`; when no name starts with what you typed, `Enter` only completes the closest guess. A mistyped command is not sent: Hanu keeps the draft and names the likely command. To send text that starts with `/` as a message, type a space first.

[Ask and interrupt](#ask-and-interrupt) · [Run a command yourself](#run-a-command-yourself) · [Look at output](#look-at-output) · [Switch model or provider](#switch-model-or-provider) · [Sessions](#sessions) · [Background tasks](#background-tasks) · [Fullscreen and mouse](#fullscreen-and-mouse) · [Settings and usage](#settings-and-usage) · [From the shell](#from-the-shell)

## Ask and interrupt

| Key or command | Effect |
|---|---|
| `Enter` | Send. During a turn, queue the message to steer it |
| `Alt+Enter`, `Shift+Enter` | New line |
| `@` | List files and folders here. Type to narrow, `Tab` or `Enter` inserts the path, `Esc` closes. The model reads the file itself |
| `! COMMAND` | [Run a command yourself](#run-a-command-yourself) |
| `Alt+↑` on an empty draft | Take back the newest queued message |
| `Esc`, `Ctrl+C`, `/cancel` | Stop the turn and pause the queue. Hanu keeps your message, any answer text and the commands with their results, so you can ask it to continue. A stopped command may have changed files. Queued messages go first when you send again |
| `Ctrl+C` when idle | Clear the draft. Twice within 1.5 s on an empty draft exits |
| `/exit` | Exit. Queued messages are not saved |
| `Ctrl+Z` | Suspend; `fg` returns |
| `Ctrl+R` | Search input history: type, `Ctrl+R` or `↑` for older, `Enter` edits, `Esc` keeps your draft |
| `Ctrl+G` | Edit the draft in `$VISUAL`, else `$EDITOR`. If neither is set, Hanu uses `nano`, or `vi` without it. The saved text becomes the draft when the editor ends; a running turn goes on. `Ctrl+_` restores the old draft |
| `Ctrl+A` / `Ctrl+E`, `Alt+B` / `Alt+F` | Line start or end; move by word |
| `Ctrl+U` / `Ctrl+K` / `Ctrl+W` | Erase to line start, to line end, or a word |
| `Ctrl+Y` / `Alt+Y`, `Ctrl+_` | Paste erased or older text; undo |
| `Ctrl+V` | Add the picture in the clipboard of the computer Hanu runs on. Linux needs `wl-paste` or `xclip` |
| `/skill NAME` | Run a [Skill](configuration.md#skills-and-mcp) |

A paste of 20 lines or 2 KiB or more shows as one `[pasted …]` token and is sent in full; over 64 KiB, the paste is refused.

To send an image, drop a PNG or JPEG file on the terminal or paste its full path. The draft shows `[Image #1]`. An image can be up to 10 MiB, and the images in a session up to 16 MiB together. A message with an image cannot be queued during a turn. In a draft that starts with `!` or `/`, the path stays text.

## Run a command yourself

Type `! git status` and press `Enter`. Hanu runs the command at once and shows its last lines while it runs. `Esc` stops it and keeps the output so far.

- **The model sees the output** with your next message. It does not answer by itself. Hanu saves the output in the session, so do not run commands that print keys here.
- **Password input is not supported**, and neither are full-screen programs: the command has no terminal. Run those in another one.
- `cd` and `export` do not last. Each command starts in the model's current directory.
- You cannot run a command during a turn. To send a message that starts with `!`, type a space first.
- After 32 commands, send a message before the next one. Exiting, or moving to another turn or branch, discards output you have not sent.

## Look at output

In inline mode, finished output stays in the terminal scrollback.

| Key or command | Effect |
|---|---|
| `Ctrl+O`, `PgUp`, `Home` on an empty draft | Full transcript with everything expanded; `Ctrl+T` there shows or hides thinking |
| `Ctrl+P`, `/logs` | Bash logs (`Ctrl+P` opens a single log directly). `↑`/`↓` select, `Enter` opens, `c` shows the command, `f` filters failures, `/` filters |
| In a log | `/` searches (lowercase ignores case), `Home`/`End` jump to the first or last 512 KiB, `b` returns to the list |
| `/pager [bg-ID]` | Open a Bash log or a background task's output |
| `Ctrl+T` | Progress: todo list and background tasks (right pane beside fullscreen chat at 121+ columns; `Tab` switches focus). `1`–`9` jump, `Enter` expands todos or opens a task's pager, `p` opens the pager, `d` shows or hides done tasks, `x` cancels a running or staged task, `o` follows live |
| `/context` | What the model sees, largest first. `r` file order, `Enter` open, `i` raw file, `y` copy |
| `/compact [FOCUS]` | Ask the model to shorten its context |
| `/copy`, `/copy code`, `/copy bash` | Copy the last answer, its code block or the last Bash output |
| `/open PATH[:LINE]` | Read a local file without sending it to the model. `/open src/main.zig:17` highlights line 17 |
| `/image PATH` | Preview a local image without sending it to the model |
| `q`, `Esc` | Close a full-window view |

In fullscreen chat or the expanded transcript, click an underlined path in an answer or the changed-file list. `+` marks lines that turn added. `/open` and restored sessions show no change marks.

`/open README.md` shows the formatted document. Press `m` to see the source or switch back without losing your place or search result. This works for `.md` and `.markdown` in any letter case. `/open README.md:23` and clicks in the changed-file list show the source first.

Search includes Markdown syntax. If a match is hidden, press `m` to see it. Drag to copy the displayed text or press `y` without a selection to copy the source. Pictures appear as text.

`/open` tries the launch directory first, then the Git worktree root. It also accepts absolute paths, `~/`, spaces and symbolic links. Text files must use UTF-8, contain no NUL bytes and fit in 1 MiB before and after tab expansion.

Fullscreen chat shows local pictures sharply on terminals that support Kitty graphics and Unicode placeholders. Other terminals, inline mode and the expanded transcript show them as half blocks.

To see a picture on its own page, click its preview or filename in fullscreen chat or the expanded transcript. In inline or fullscreen mode, you can also type `/open chart.png`. Hanu opens PNG, JPEG, BMP, GIF and QOI files up to 8 MiB and 4096 pixels per side. It shows a half-block preview first. On terminals with those features, a sharper picture replaces it. Press `y` to copy the path. Press `Esc` or `q` to return to the previous view.

Inside tmux, the sharper picture needs tmux 3.3 or later and this line in `~/.tmux.conf`. It lets programs in tmux send control sequences straight to your terminal.

```tmux
set -g allow-passthrough on
```

Run `tmux source-file ~/.tmux.conf` to apply it, then open the picture again. If the half blocks stay, the terminal you attached from may not support Kitty graphics, or a slow connection delayed its answer.

In fullscreen chat, a window at least 121 columns wide shows the text file on the right. You can send messages and watch the reply on the left. Click another path to read a different file. A narrower window shows just the file. Resizing keeps your place on both sides.

The reader has focus when it opens. Click either side or press `Tab` to switch focus. In chat, `Tab` still completes commands. The wheel scrolls the side under the pointer. Drag to copy text from one side only.

In the reader, press `/` to search and `n` or `N` for the next or previous match. Press `Esc` to cancel the search prompt. To close the reader, click `← back` or press `Esc` or `q` with the reader focused. Reopen the file to see later changes.

## Switch model or provider

| Command | Effect |
|---|---|
| `/model` | Pick a model: `Tab`/`Shift+Tab` provider, `↑`/`↓` model, `←`/`→` effort, `Enter` save as default, `s` this session only. `a` adds and `e` edits a model |
| `/model [PROVIDER/]ID` | Use a model that is not listed |
| `/effort` | Change reasoning effort only. `Enter` saves only while you use your default model; `s` this session only |

A choice applies from the next turn. Choosing a model on another provider or with another `api` or connection setting restarts Hanu into the same session. A conversation with background results cannot move to Chat Completions or Messages. If project config overrides your new default, the running session does not change. To add a provider, see [Providers](configuration.md#providers).

`/model` and `/effort` offer the `efforts` you list for the model in `models.json`. Without them, they offer the levels that `hanu model list` last reported, plus the level in use and the one a launch would use, such as the default `medium`.

## Sessions

| Command | Effect |
|---|---|
| `/resume` | Switch to another session, once the current turn ends |
| `/rename [NAME]` | Name this session, or show its name |
| `/export [PATH]` | [Save the conversation](#save-the-conversation) as a Markdown file |
| `/rewind [ID]` | Return to an earlier turn; without an ID, pick one |
| `/branch NAME [ID]` | Create or switch to a conversation branch |
| `/clear` | Rewind to an empty history; other branches stay |
| `/ack-effects` | After a crash, unlock once you have checked what ran |
| `/segment` | Start a fresh provider connection segment |

The `ID`s for `/rewind` and `/branch` are those in the `/rewind` list. To change an earlier message, choose the turn before it in that list (`#0 root` for the first message). The message appears in the composer; edit it and send it. If the composer stays empty, as after `/rewind ID`, press `↑` until the message appears. This works while the message is still in the input history.

### Save the conversation

`/export` writes the current branch to `hanu-NAME-DATE-TIME.md` in the current directory. An unnamed session uses the start of its ID. The file holds your messages, the answers, and each command with its exit code; it leaves out thinking, command output and image data. During a turn, the unfinished part is missing.

`/export PATH` picks the file. An existing file is never replaced. Only you can read the new file, but it can hold secrets from messages and commands.

## Background tasks

Background tasks need `hanu advisor` on the Responses API. The model starts them.

| Key or command | Effect |
|---|---|
| `Ctrl+B` | Move the running Bash command to the background (press twice in tmux) |
| `/bg`, `/bg ls` | List tasks |
| `/bg cancel ID`, `/bg cancel all` | Stop tasks |
| `/pager bg-ID` | Read a task's output |

To limit them, see [Limits and prices](configuration.md#limits-and-prices).

## Fullscreen and mouse

| Command or key | Effect |
|---|---|
| `/tui fullscreen`, `/tui default` | Use a full screen, or return to inline mode. Saves the setting and restarts into the same session |
| `/tui` | Show the current mode |

`/tui` cannot switch during a turn, with queued messages or unfinished background tasks, or while `HANU_TUI` is set.

In fullscreen:

| Key or mouse | Effect |
|---|---|
| Wheel, `PgUp`, `PgDn` | Scroll; on an empty draft `Home` goes to the start and `End` follows new output |
| Click a command group | Open or close the group |
| `Ctrl+O` | Open the full transcript if the reader or Progress pane is open. Otherwise toggle a visible command group or background settlement card |
| `Ctrl+F` | Find: `Enter` goes to a match, `n`/`N` next or previous, `Esc` returns. `Ctrl+T` there shows or hides thinking |
| Click a key hint | Same as pressing the key |
| Click a command in the `/` list | Complete it without running it |
| Click a background task's row | Open its log, once it has one |

**What can be clicked elsewhere.** Inline chat leaves the mouse to the terminal. `/model`, `/effort`, `/resume`, full-window views and fullscreen capture it:

- Click a footer label to press its key.
- Click a row or option to select it, and click a row again to act like `Enter` (in `/rewind`, this rewinds). In `/model` and `/effort`, clicking only selects; in `/model`, click a provider name to show its models.
- In settings, click a tab or field. Double-clicking never approves HTTP, saves a key or restarts. The `/ack-effects` and `/bg cancel` hints and the exit reminder ignore clicks.

**Selecting text.** In inline chat, select and `Cmd`/`Ctrl`-click links as usual. In fullscreen chat and full-window views other than Progress and settings, drag, double-click or triple-click to copy on release (OSC 52). In those views `y` also copies the selection; in chat it types a letter. Copying also works inside tmux 3.2 or later with its default settings. `Ctrl`+click opens a link (over SSH it copies the link). For the terminal's own selection, including in `/model` and `/resume`, hold your terminal's bypass key while dragging: usually `Shift`, or `Option` in some macOS terminals.

## Settings and usage

| Command | Effect |
|---|---|
| `/status` | Running session, model and key source |
| `/config` | [Edit settings](configuration.md#setup-and-config) |
| `/usage`, `/cost` | Cost and tokens. `Tab`/`←`/`→` switch tabs, `[` `]` switch views, `r` refreshes or changes the range |
| `/theme [NAME]` | Cycle themes, or choose one |
| `/retry [on\|off\|status]` | Set or show automatic retry for this session |
| `/fb [+\|-\|bug\|model] [NOTE]` | Save feedback on this computer. Without arguments, pick a target. `hanu feedback list` shows what is saved |
| `/help` | Keys and commands |

## From the shell

| Command | Effect |
|---|---|
| `hanu 'fix the failing test'` | Start the TUI with a first message |
| `hanu advisor` | Advisor role: adds `~/.config/hanu/advisor.md` and background tasks |
| `hanu setup` | Choose look, provider, key and model |
| `hanu status` | Preview the next launch's model, provider, effort and key source, without contacting anyone |
| `hanu probe` | Test the gateway with one request per transport. Exits `77` without a key, `1` on failure |
| `hanu model list`, `hanu model show ID` | Models; `--refresh` queries the gateway |
| `hanu skill list`, `hanu skill show NAME` | Local Skills |
| `hanu mcp ls`, `show`, `call` | [MCP tools](configuration.md#skills-and-mcp) |
| `hanu config show`, `get`, `set` | Settings; `set --project` writes `.hanu/config.json` |
| `hanu session list` | [Sessions](sessions.md#manage-sessions) of this directory |

`-C DIR`, placed first, acts as if Hanu started in `DIR`. `hanu help COMMAND` or `--help` lists options. `list` and `show` accept `-f json` and `-c COLUMN`.
