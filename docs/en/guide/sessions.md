# Sessions and resume

From the original launch directory, `hanu --resume <sid>` resumes a session and `hanu -c` continues the newest one there. `-C DIR` (placed first) acts as if Hanu started in `DIR`. An explicit role must match the session. `-c` skips sessions with no messages, name or additional branch. If Hanu skips an unreadable session, it reports the ID and the reason. `-n NAME` names a new session and `--session-id ID` picks its ID.

Resume and fork use the model and effort from the last turn on the selected branch. Use `--effort high` to change the effort or `--model local/gpt-6.3-astra` to choose another model. Hanu reads the provider’s current settings, not a saved URL or key from the session. If you removed the provider, the TUI names the default model it will use instead. Scripts must pass `--model` in that case.

You can resume or fork after changing `PATH`, `HOME` or other variables. Hanu uses the current environment, then applies the exports and unsets saved at the selected turn. If the launch environment differs from the previous run, Hanu tells you once and informs the model with your next message. Terminal and connection changes such as `TERM` or `SSH_CONNECTION` don't count. If you move `HOME`, keep `XDG_DATA_HOME` pointing to the original data directory so Hanu can find the session.

Commands don't inherit current or recorded key variables, even after you change `api_key_env`.

To try another approach without changing the original conversation, run `hanu --resume <sid> --fork` or `hanu -c --fork`. The new session starts from the published history, even if the original is still open. **Both sessions edit the same files.** Pending foreground commands or unsettled background tasks block the fork. The new session gets private copies of settled archives from every branch.

After a crash, `EffectsUnknown` blocks sending, changing heads and rerunning commands. With `--json-events`, `start.unknown_bg` lists every background task whose outcome is unknown. Check external processes and the workspace before running `/ack-effects`. It clears both foreground and background warnings without undoing or rerunning commands.

`hanu usage --agents [SID]` lists worker runs and totals in micro-USD. Omit `SID` inside Hanu Bash. `--max-cost` includes reported worker costs.

`hanu session list` shows this directory's sessions, newest activity first; `session show <sid>` shows one. `session log <sid>` scans and verifies the published lineage up to `head` read-only and outputs JSONL without loading model/retry config or credentials. `session export <sid> [-f json|md]` reports executed commands with exit codes, usage and the last answer without a model call, marking any journal line that fails verification as incomplete. `session rm <sid>` and `session prune --older 30d` never delete a running or starting session. Sessions are stored at `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`; relative `XDG_DATA_HOME` is ignored, and without an absolute `HOME` persistence is unavailable.

`hanu session export <sid> -f json` includes `changed_files` for turns on the selected history. Each entry reports net worktree changes, including concurrent edits, by session `head`. Hanu skips ignored untracked files at the start of a turn. Adding a file to `.gitignore` during the turn does not count as deleting it. If `truncated` is false, `ok` with an empty `files` list means Hanu detected no changes. `unavailable` and `not_git` explain why there is no list. A missing entry means Hanu has no record for that turn. Export reads the journal without running Git. It includes paths and line counts, not patches. Markdown and run-wide handoffs keep their own formats.

## Pick a session

Open `/resume` in the TUI or run `hanu --resume` without an ID. Under the title, check the folder and session count. If there's only one session here, the arrows have nowhere to move. Press `Ctrl+A` to include other projects. Press it again to return to this folder.

- Type to search by name, ID or first message. `Esc` clears the search, then closes the picker.
- `Ctrl+B` filters by the current Git branch. `Ctrl+W` includes this repository's other worktrees.
- Use `↑` and `↓` to select any row. Dim rows include the current session, sessions in use and sessions Hanu can't read. Press `Enter` on a dim row to see why. Your session stays open.
- `Space` previews a conversation. `Enter` switches to the selected session in its launch folder, keeping your command-line settings. `Ctrl+R` renames it. Outside the picker, use `/rename NAME` for the current session.

The picker and `-c` include sessions with a name or an extra branch even before the first message. `hanu session list` also includes empty sessions. If you open the TUI and leave without starting a turn, Hanu removes the untouched session, even when you switch to another one. Giving it a name or explicit ID keeps it.

`/rewind` is not `git reset`: it moves the session head, restores closed context and committed Bash `cwd`/exported environment, and resets the WS prefix. Modified workspace files, Git refs and other external side effects are never reverted.
