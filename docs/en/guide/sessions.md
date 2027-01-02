# Sessions and resume

Sessions belong to the directory Hanu was started in. Run these there, or put `-C DIR` first.

| To | Use | Keeps | Workspace files |
|---|---|---|---|
| Resume | `hanu -c` (newest), `hanu --resume [SID]`, `/resume` | The same session and history | Not changed |
| Fork | `hanu --resume SID --fork`, `hanu -c --fork` | A copy of the history in a new session; the original stays | Not changed; both sessions edit the same files |
| Branch | `/branch NAME [ID]` | A named conversation branch in this session, from the current or given turn | Not changed |
| Rewind | `/rewind [ID]`, `/clear` | History up to that turn, with its context, working directory and exported variables | Not changed |

Rewinding is not `git reset`: file edits, Git refs and other side effects stay.

`-n NAME` names a new session and `--session-id ID` picks its ID. `--resume` takes either; if several sessions have the name, it needs the ID. `-c` skips sessions with no messages, name or extra branch. A role given on the command line must match the session's.

## What carries over

- **Model and effort** come from the last turn on the branch; `--model` and `--effort` override them. If that provider is gone, the TUI names the default it uses instead, and scripts must pass `--model`.
- **Environment** is your current one plus the exports and unsets saved at that turn. Hanu says once if the launch environment changed. Key variables are not passed to commands.
- If you move `HOME`, keep `XDG_DATA_HOME` pointing at the original data directory.

`--fork` copies all branches and their logs. A fork is blocked while a foreground command is pending or a background task is unfinished.

## Pick a session

`/resume`, or `hanu --resume` without an ID:

| Key | Effect |
|---|---|
| Type | Search by name, ID or first message; `Esc` clears, then closes |
| `↑`/`↓`, `Enter` | Select and resume. `Enter` on a dim row says why it cannot open. During a turn you can browse, but not open another session |
| `Space` | Preview |
| `Ctrl+R` | Rename (`/rename NAME` for the current session) |
| `Ctrl+A` | All projects, or this folder |
| `Ctrl+B` | Current Git branch only |
| `Ctrl+W` | Include this repository's other worktrees |

## After a crash

`EffectsUnknown` means commands may or may not have run, and blocks sending until you act. Check processes and the workspace, then run `/ack-effects`. It never reruns or undoes anything.

Damage to the journal can prevent a session from being resumed. If the damage comes after the last saved record, `hanu --resume SID --fork` can make a copy that continues. If it fails, `hanu session export SID` prints what is still readable.

## Manage sessions

| Command | Effect |
|---|---|
| `hanu session list` | This directory's sessions, newest first |
| `hanu session show SID` | One session's details |
| `hanu session export SID [-f json\|md]` | Commands, exit codes, usage and last answer, without a model call |
| `hanu session log SID` | Verified history as JSONL |
| `hanu session rm SID`, `hanu session prune --older 30d` | Delete; running sessions are kept |
| `hanu usage --agents [SID]` | Worker usage in micro-USD |

The list includes sessions that workers started in this directory. `hanu usage --agents SID` shows the session IDs of the non-interactive workers that session `SID` started.

Sessions are stored under `${XDG_DATA_HOME:-~/.local/share}/hanu/sessions/`.

The JSON export also lists `changed_files` per turn: paths and line counts of the net worktree changes made while a command ran ([format](../design/5.1-config.md#sessions)). The match uses file times, so it is not exact ([limits](../design/4-runtime.md)). A change that another program makes during a command is listed too. A file that another program changes again after the command is not listed.

If you leave the TUI without starting a turn, the new session is removed on exit unless you named it, chose its ID or ran `/clear`, `/rewind`, `/branch` or `/segment`.
