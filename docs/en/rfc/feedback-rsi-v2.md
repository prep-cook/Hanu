**English** | [简体中文](../../zh/rfc/feedback-rsi-v2.md) · [Design index](../DESIGN.md)

# Hanu Feedback and Recursive Self-Improvement (RFC v2)

**Status:** Draft for review. Replaces [RFC v1](https://paste.catmint.cc/2026-12-28/ac5319f3-ccdb-4612-84c6-921b1c26ce08/Hanu%20Feedback%20%26%20RSI%20Architecture%20%28RFC%20v1%29/hanu-feedback-rsi-design.md) as the discussion draft. **Baseline:** `v0.1.0-alpha.6` (`bca6e7a`). Unless explicitly described as baseline behavior, interfaces and formats are proposals, not shipped features. Phases 1–3 define a minimal file-ownership, input and redaction baseline (§3.1, §5.2); broader plugin, CLI and MCP security design for phase 6 stays deferred.

**Decision requested: approve phases 1–3 first.** Deliver traceable feedback and repeatable comparisons. Do not change everyday model behavior until an experiment can distinguish an improvement from a regression or insufficient evidence. The first three phases stand on their own for troubleshooting, comparing models and testing changes to Hanu.

## 1. Goal and decisions

For a given project, task, model and reasoning effort, which combination of instructions, Skills and tools completes the work more reliably? Hanu adapts how the model works, not its weights. A useful result might be a new rule, removal of an obsolete plugin or evidence that no change is warranted.

| Decision | v2 contract |
|---|---|
| 1A · Memory and activation | Retained. Advisor may record evidence-backed assessments directly. Changes to active bindings, prompts, plugins or code still require verification and human approval. |
| 2A/B · Triggers | Keep manual and opt-in automatic modes. Ship manual first. Automatic jobs run bounded analysis and write proposals only. |
| 3A · Visibility | An Agent loads only the configuration applicable to its model. Advisor can query cross-model capability summaries with project, sample size and uncertainty. |
| 4A · Measurement | Track task outcome, friction and cost separately. Completion, no errors and no feedback are not proof of success. |
| 5A · Verification | Use traces to generate hypotheses. Compare adaptations only from equivalent initial states. |
| 6A · Promotion | Bind each experiment report to its baseline, candidate content, suite and target. Activate one revision at a time. Reverting creates a new record. |

**Running example.** A user reports that trimming context lost a build requirement. The command may have exited zero, produced valid JSONL and finished without interruption. Locate the relevant history, then check both that the requirement survives and that obsolete content is actually removed. A rule that simply discourages editing fails the second check.

## 2. Who records, diagnoses and verifies?

```mermaid
flowchart TD
    J[Published journal] --> E[Episode view]
    F[Feedback log] --> E
    E --> A[Advisor + rsi Skill]
    M[Capability memory] --> A
    A --> M
    A -->|propose| P[Candidate]
    A -->|no change or need evidence| L[Experiment history]
    P --> V[Paired evaluation]
    T[Frozen cases and checks] --> V
    V --> R[Experiment receipt]
    R --> H[Review]
    H -->|approve| B[Active profile binding]
    B --> N[Next eligible run]
    N --> J
    R --> L
    H --> L
    L --> A
```

Follow [§0 admission](../design/0-philosophy.md) and [§1 layers](../design/1-layers.md). The core owns what only the host can reliably observe, persist or enforce. The model interprets evidence and proposes changes. Zig never encodes a policy such as “three failures mean the prompt needs editing.”

| Location | Responsibility |
|---|---|
| L0 `hanu_model` | Optional provenance fields, feedback targets and pure prompt assembly. No file access or diagnostic policy. |
| L1 `hanu_provider` | Normalize optional observations across protocols without reading model memory. |
| L1 `hanu_store` | Append feedback, scan read-only, store revisions and experiments. Reuse journal verification and Stats fork deduplication. No model calls. |
| L2 `hanu_runtime` | The owner freezes request configuration and feedback targets, associates published nodes and exposes queries and commands to frontends. |
| L3 application and frontends | Resolve settings, select immutable configuration snapshots, present feedback and reports. CLI uses the runtime to reach storage; TUI gains no config or store imports. |
| Official `rsi` Skill and external evaluator | Advisor clusters, diagnoses and proposes. The evaluator drives the existing headless interface, executes predetermined checks and records results independently. |

Ordinary requests never scan the corpus, wait for feedback persistence or invoke a judge. Diagnosis can return `no_change`, `need_evidence` or `propose`. Vary one factor per experiment where possible. If changes must travel together, evaluate the bundle without crediting any one component.

## 3. From feedback to evidence

### 3.1 Feedback log and targets

Use `feedback/<project_key>.jsonl` under the [§3.1 data root](../design/3-dataplanes.md). Reuse the digest of the canonical absolute launch directory. `feedback/_global.jsonl` holds Hanu-wide product feedback, not copies of every project's records. Each line has a version and checksum. This example omits the envelope and abbreviates identifiers.

```json
{
  "type": "feedback", "id": "fb-19", "ts_ms": 1798430000000,
  "source": "human", "rating": "down", "kind": "unknown",
  "note": "The offline build requirement disappeared after trimming.",
  "target": {"type": "tool_call", "project_key": "p1", "session_id": "s1",
             "node_id": 42, "call_id": "call-7"},
  "observed": {"head": 45, "branch": "main"}
}
```

- `source` is `human | advisor | eval`; `rating` is `up | down | note`; optional `kind` is `unknown | model | prompt | plugin | project | hanu_bug | other`. Users need not diagnose the cause. The target is distinct from the `head` visible at submission.
- Target `session`, `episode`, `model_turn`, `tool_call` or `host`. A model target must refer to an actual `model_turn`. A tool target identifies a published tool node and checks `call_id`. Read model and profile from the target, never from today's selection. The branch name is display context, not an identity.
- At idle, `/fb` offers the most recent identifiable user task on the selected branch and lets the user change it. During a run the owner freezes `(run_id, turn_seq)` and any known call identity at submission. Record `pending`, then append `bind` upon publication. Cancellation, crashes and missing targets leave the record `unbound` or pending reconciliation. Never guess the previous or next `head`. Display unbound feedback but exclude it from model statistics.
- `resolution` references `fb_id` with status `triaged | promoted | rejected | reverted | wontfix` and optional `proposal_id` and note. Fold in append order; `triaged` and `reverted` are open. Closing feedback does not edit ratings or outcomes. Deleting a session leaves feedback marked `missing_evidence`.
- A short per-log writer lock covers append, deduplication and rotation without taking the session writer lock. Retry the same submission ID and payload to get the original receipt; reject conflicting reuse. Readers ignore an incomplete tail. Writers handle torn tails under the lock and report interior corruption. Report `saved` only after sync. Show queue saturation, write errors and unsaved feedback on exit.
- **Minimal security and redaction baseline (phases 1–3).** Create `feedback/` (and new data-root subdirectories such as `models/`) with mode `0700`, log segments, route descriptors and exported files with mode `0600`, and verify open descriptors through `hanu_ownership` (effective-user owned, single-link, without following symlinks). `export` and `mine` redact `private_env` keys and values (along with active credential and nonempty `extra_headers` values) and exclude `blobs/` and `credentials`.

### 3.2 Interfaces

```text
# Phase 1
/fb + [note]                /fb - [note]                /fb [bug|model] [note]
hanu [--run-purpose normal|eval|rsi] ...
hanu feedback add SID [--node ID] --rating up|down|note [--kind K] [--note TEXT]
                      [--acceptance accepted|rejected]
hanu feedback list [--project|--all] [--since DURATION] [--open] [-f table|json]
hanu feedback show FB_ID [-f json]
hanu feedback resolve FB_ID --status STATUS [--proposal ID] [--ref REF]
hanu feedback export [--project|--all] [--since DURATION] [--open] [-f jsonl|md]

# Phase 2
hanu feedback mine [--project|--all] [--since DURATION] [--model ID] [-f table|json]
hanu feedback export ... --include-implicit

# Phase 3
hanu --prompt-overlay FILE ...
```

Commands and flags ship only in their phase (§8): `/fb`, `--run-purpose`, headless `feedback`, and `hanu feedback add / list / show / resolve / export` (explicit feedback only) belong to phase 1; `hanu feedback mine` and `export --include-implicit` belong to phase 2; `--prompt-overlay FILE` belongs to phase 3. Bare `/fb` opens the target selector. Phase 1 need only store the task start and the end node observed at submission. Phase 2 derives the full episode. Without a node, CLI uses only the latest published task and requires an explicit target if none exists. Queries default to the current project. Headless accepts a single-key `feedback` input. A supplied `node_id` names a published node in this session; otherwise use the TUI capture rule. Example:

```json
{"feedback":{"id":"fb-20","rating":"down","kind":"unknown","node_id":42,"note":"Missing build constraint"}}
```

Emit a separate `feedback_ack` with submission ID, persistence result and binding status. Do not start a turn, emit `result` or increment model request counts. Only clients using this input receive that acknowledgment. Update [§5.3](../design/5.3-herdr.md) with the implementation.

### 3.3 Episode: a derived user task

A `ModelTurn` represents one model response. An `Episode` is the task segment the user evaluates. It is a rebuildable view, not a new `EventTree` node or a workspace snapshot.

1. Start at a published `source=prompt` user message without `shell`. Include subsequent responses, tool results and `steer` messages. User `!` receipts do not start tasks. Attribute background results to their origin, not the next task that happens to be running.
2. Prefer the host-recorded turn boundary. Starting in phase 1, when a foreground turn ends after publishing at least one foreground batch, the host appends one checksummed `turn_end` journal annotation (`nodes: []`, using the same post-publication annotation framing as [`turn_files`](../design/3-dataplanes.md#turn-file-records), without adding an `EventTree` node or advancing `record_tip`) carrying `head`, `origin` (`human | auto`) and `stop_reason`. At most one `turn_end` annotates a given published foreground `head`. Best-effort omission on crash or legacy sessions without `turn_end` fall back to cutting before the next independent request or at the observation cutoff, marking `inferred` or `open`. Separate autonomous wakes (`origin=auto`) and ambiguous nodes. A cutoff, `completed` or terminal `done` is not acceptance.
3. Locate each path by `(project_key, session_id, start_node, end_node)` plus a cutoff for open segments. Present diverged paths separately. Deduplicate copied prefixes with [Stats' published batch hash chain](../design/3-dataplanes.md). Count shared work once. Branches inheriting a task are not independent experimental samples. Do not merge unrelated tasks with identical text.
4. Retain per-response configuration. Mark a task spanning models or profiles `mixed`; attribute known response costs separately, not the outcome to the last model. Tag `run_purpose` as `normal | eval | rsi` (default `normal`, supplied per run via `--run-purpose` or `HANU_RUN_PURPOSE` without editing `config.json`; phase 3 `eval` runs additionally execute in an isolated temporary `XDG_DATA_HOME`). Exclude `eval` and `rsi` from daily quality measures and triggers. Report coverage separately for legacy records of unknown origin.

### 3.4 Separate outcome, friction and cost

| Dimension | Report | Never infer |
|---|---|---|
| Outcome | `verification` (pass, fail, unknown); `acceptance` (accepted, rejected, unknown, mixed), preserving sources and conflicts | A thumbs-up is not a test pass. A tool complaint is not a task failure. |
| Friction | Timeouts, interrupted responses, steering, failed call sequences, off-path work | Trying a branch, adding requirements or writing a failing test first is not a capability deficit. |
| Cost | Reported tokens, duration, spend, human interventions and counts of missing values | Do not fill gaps with zero or call published response totals an invoice including all retries. |

Only explicit task-level `--acceptance` or the corresponding structured field records acceptance. Reject it for non-task targets such as tools and host feedback. Conflicting verdicts on one task yield `mixed`. Report ordinary ratings separately. Alongside `pass / (pass + fail)`, show verified count, total, unknowns and exclusions. `low_friction_episode` replaces v1's `clean_win` as a description, not an automatically selected positive example.

**Signal provenance.** `timed_out`, `status=interrupted|incomplete` and `source=steer` are node facts. Failure sequences, repeated prefixes, low friction and churn are derived signals with algorithm versions and parameters. Work outside the selected lineage is `off_lineage`, not evidence of intent to undo. Missing or partial `turn_files` does not prove no changes. A `[context edit rejected:` match is only a hint unless backed by a structured host record. Report `stream_dropped_after_tool` and `EffectsUnknown` only from retained host reports; do not infer them from `incomplete`. Exclude corrupt or unpublished records and report skipped counts.

## 4. Model identity, capability memory and active revisions

### 4.1 Separate request identity from response observations

| Identifier | Known when | Meaning |
|---|---|---|
| `route_key` | Before send | Digest a versioned canonical tuple `(normalized_base_url, api, profile?, wire_model)`. Index model directories by it and persist the readable reverse map in `models/<route_key>/route.json` (phase 1, write-once, no credentials or headers). Keep the original requested alias. |
| `served_model`, `system_fingerprint` | After the response, if present | Provider observations do not replace the requested model, pricing or existing private replay identity. |
| `observed_era` | Retrospective assessment | A behavioral period inferred from time, samples and probes. Allow correction, merging and uncertainty. |
| `binding_rev`, `profile_hash` | During resolution | The former identifies an activation; the latter identifies adaptation content. A revert can reuse old content with a new revision. |
| `effective_prompt_hash` | After prompt assembly | Digest the full assembled instruction bytes, including launch path, mode, project instructions and final Skills index, but not ordinary conversation history. |

`profile_hash` covers assembly format version, base behavior version, role, ordered active rules and model-specific Skill/plugin content digests. Exclude timestamps, proposal IDs, project paths and evidence references. Compare the same adaptation across projects but stratify by project, task family, effort and mode. Project instruction changes affect the full prompt digest. Changes to a model Skill's content affect the profile even if its index line is unchanged.

Add optional provenance fields to [ModelTurn](../../../src/model/types.zig) as each phase needs them. **Phase 1 adds five optional fields:** `route_key`, `effective_prompt_hash` and `run_purpose` (`normal | eval | rsi`, supplied via `--run-purpose` or `HANU_RUN_PURPOSE`, default `normal`, never saved to `config.json`) are frozen before send; `served_model` and `system_fingerprint` (accepted only when printable ASCII `<= 128 B` with no reflected active credential or nonempty `extra_headers` value, otherwise `null`) are filled after the response. Later phases add `profile_hash` (phase 3/4) and `binding_rev` (phase 4), likewise frozen before send. Host turn-end boundaries are recorded via the phase 1 `turn_end` journal annotation (§3.3) rather than a new `EventTree` node. On first use of a route, phase 1 writes the readable reverse map `models/<route_key>/route.json` (`{version, route_key, normalized_base_url, api, profile?, wire_model}`, mode `0600` under `0700` directories verified via `hanu_ownership`, without credentials or headers). Apply this to published complete, interrupted and incomplete responses alike. Do not synthesize nodes for retries without published records. Omit `null` fields in `jsonStringify` to preserve checksums on reserialization of old records. This does not imply that old binaries can open new journals. Do not backfill from current settings.

If one route returns `A → B → A`, record frequencies, missing counts and the time span and raise at most one drift hint per window. A change does not prove a weights upgrade; absence is not a new version. Rerun fixed behavioral probes when useful. Advisor may suggest a new period or removal of an old rule. **Neither response fingerprints nor behavioral periods select active profiles.**

### 4.2 Storage and scope

```text
feedback/<project_key>.jsonl
models/<route_key>/
  route.json                    # immutable reverse map for route_key (phase 1)
  observations.json             # rebuildable window summary
  memory.json                   # scoped hypotheses, assessments, evidence
  history.jsonl                 # experiment and decision events
  profiles/<profile_hash>/      # immutable manifest, rules, optional skills
  bindings/<scope>/<role>.json  # current revision and profile reference
rsi/cases/<case_id>/
rsi/proposals/<proposal_id>/
rsi/experiments/<experiment_id>/
```

- Persist `route.json` once per observed `route_key` (`0700`/`0600` + `hanu_ownership`, no credentials or headers). Rebuild `observations` from host records. Each `memory` entry carries `scope`, task family, hypothesis, supporting and contrary references, sample count, confidence rationale and last review. Advisor may add, correct or mark assessments obsolete. `routing_summary` is advice backed by evidence, not routing policy. Changing memory alone must not change resolution for identical inputs.
- Start with `project_key × route_key`. Cross-project recommendations must cite support from at least two independent projects and list any counterexamples. Two worktrees of one repository do not qualify. Put project conventions in `AGENTS.md` or project Skills. Task family supports analysis; a guessed task family never changes a live prompt.
- Select by `route_key × role`, in order: explicit temporary experiment profile → project binding → model-wide binding → Hanu base. Use the first complete profile without implicit layering. A project may explicitly pin the base. A broken active version falls back to base with a warning; a missing requested experiment version invalidates the experiment instead.
- Retain invalid, negative and reverted results in `history`. Identify repeats by target, hypothesis, baseline, candidate and suite. Explain new evidence or changed conditions before repeating a rejected idea. Reading history alone cannot guarantee that a model never repeats a mistake.

## 5. Establish controlled comparisons before optimizing prompts

### 5.1 What the evidence can establish

| Method | Can answer | Cannot answer |
|---|---|---|
| Trace review | Which events merit investigation? | Would changing a rule have fixed the task? |
| Fixed fixture | Does one version satisfy specific checks? | Is it better than the current version? |
| Paired evaluation | Which version performs better on these cases within this environment and budget? | Will it generalize to every model and project? |

**Baseline constraint:** `--fork` copies session history, not file state. Forking across worktrees with `-C` returns `CrossWorktree`; looking up the original SID from another launch directory normally returns `SessionNotFound`. See [launch](../../../src/app/launch.zig), the [existing test](../../../src/app/fork_test.zig) and [sessions guide](../guide/sessions.md). Preserve these semantics. Do not start a task with the final `head`, final Git tree or known answer.

### 5.2 Cases and experimental plan

A case contains `case.json`, `initial-state/`, `task.md` and `checks/`. Capture pre-task files, uncommitted changes, required context, dependency versions and substitutes for external data. Cases needing prior multi-turn or long-context history (such as `ctx-01`) may include an optional sanitized, read-only fixture session/context under `initial-state/` (referenced via optional `seed_session`, with `private_env` keys/values redacted and `credentials` and private replay `blobs/` excluded). Historical references provide provenance only. If reconstruction is impossible, build a minimal reproduction marked `synthetic` or retain only a trace review.

```json
{
  "id": "ctx-01", "kind": "synthetic", "family": "context_edit",
  "source": {"feedback_id": "fb-19", "session_id": "s1", "before_node": 40},
  "initial_state": "initial-state/", "seed_session": "initial-state/session/",
  "task": "task.md",
  "checks": ["valid_jsonl", "keep_offline_requirement", "remove_obsolete_section"],
  "pass": "all"
}
```

Before running, freeze target cases, regression cases withheld from proposal development, checks, primary metric, repetitions, order, budget and thresholds. Changing checks creates a new experiment. This example illustrates a local correctness fix, not a universal statistical threshold.

```json
{
  "experiment_id": "exp-7", "target": "p1/route1/agent", "base_rev": 4,
  "baseline": "profile-A", "candidate": "profile-B", "suite": "suite-3",
  "model": "provider/model", "effort": "high", "mode": "headless",
  "primary": "task_pass", "target_cases": ["ctx-01", "ctx-02"],
  "regression_cases": ["keep-01", "keep-02"], "pairs_per_case": 3,
  "order": "alternate", "min_target_net_wins": 2, "max_regression_losses": 0,
  "max_turns_per_arm": 12, "timeout_per_arm": "3m", "max_total_cost_usd": "2.00"
}
```

1. For each case and repetition, create an isolated temporary worktree and an isolated temporary `XDG_DATA_HOME` per arm from identical `initial-state/` content. Start two fresh sessions—or, for cases needing prior history (such as `ctx-01`), copy the optional sanitized, read-only fixture session/context from `initial-state/` into each arm's temporary `XDG_DATA_HOME` under that arm's temporary worktree project key and resume or fork it inside that same temporary worktree. This preserves existing `--fork` `CrossWorktree`/`SessionNotFound` semantics while keeping `eval` runs isolated from the user's `sessions/` and `Stats`. Fix or map launch paths equivalently and compare input digests. Hold Hanu build, route, effort, mode, project instructions, tools and budgets fixed except for the declared treatment. Alternate A/B and B/A. Never inherit the previous arm's files, answers or session prefix.
2. Drive each arm with `-p PROMPT --json-events --hard-limits --run-purpose eval`. Phase 3 provides only the temporary `--prompt-overlay FILE` override and does not change normal settings. `FILE` must open in nonblocking mode as a regular file containing valid UTF-8 of at most `8 KiB`, rejecting symlinks that escape the allowed root (such as the case or launch directory). The evaluator checks artifacts independently; self-reported success is not a check. Record actual profiles, provider observations, checks, duration, usage and stop reasons per arm.
3. When checks can run, count task timeouts, declared task-limit violations and missing required output as failures under the plan. Do not drop them selectively. Mark setup errors, broken checkers and unconfirmed input equivalence `invalid`. Follow predeclared strata for provider drift. Report insufficient evidence when arms are incomparable. Report missing fingerprints separately; two missing values do not prove a common backend.
4. Classify each pair as `win` (candidate alone passes), `loss` (baseline alone passes), `both_pass`, `both_fail` or `invalid`. Report target and regression sets separately, with per-case details and every planned attempt. Repetitions are not additional independent cases.

### 5.3 Verdict and receipt

**Check comparability, then regressions, then the primary metric.** Missing planned pairs, any invalid pair, unverifiable required budgets or incomparable environments yield `inconclusive`. For complete valid experiments, a regression or resource threshold violation, or a missed primary target, yields `fail`. Only `pass` qualifies for promotion review. Passing a finite suite supports only that scope; it does not establish statistical significance.

| Illustrative data | Candidate only | Baseline only | Both pass | Both fail | Invalid |
|---|---:|---:|---:|---:|---:|
| Target, 6 pairs | 3 | 1 | 2 | 0 | 0 |
| Regression, 6 pairs | 0 | 0 | 6 | 0 | 0 |

Here target net wins are `3 − 1 = 2`, with no regression losses. If budgets hold, the candidate qualifies for review. One baseline-only pass in the regression set would fail it. Funding only 11 pairs would be inconclusive. For pruning, predeclare a criterion such as no task pass-rate regression and fewer prompt bytes. Do not switch metrics after seeing the results.

The evaluator emits an immutable receipt with experiment ID, target, baseline revision, both content digests, environment and suite digests, plan, per-pair references, aggregates, costs and reasoning for the verdict. Advisor can explain a `fail` but cannot change it to `pass`. Reruns get new receipts.

## 6. Bounded model adaptations

### 6.1 Prompts and Skills

Extend [prompt.build](../../../src/model/prompt.zig) minimally. Keep the existing order of environment, Bash and context protocol, mode, Meter, role and task instructions. Insert the current role's rules before project instructions and the Skills index. Keep existing Advisor customization semantics. Advisor still skips automatic `AGENTS.md` loading. With no rules the prompt must be byte-identical to the baseline.

```json
{
  "version": 1, "base_prompt_version": 3, "role": "agent",
  "rules": [{"id":"ctx-keep-constraints",
             "text":"When trimming context, keep active build requirements and remove obsolete notes.",
             "evidence_refs":["fb-19","ctx-01"]}]
}
```

Apply rules in array order. IDs are unique; rules can be added and removed individually. v2 does not offer `core_mode=replace`. Pruning removes adaptations, not base instructions. Rules for an incompatible base version need reevaluation. Ordinary runs fall back to base with a diagnostic.

Keep [§8](../design/8-future.md)'s `Skill + CLI/MCP` model without exposing a second model tool. Start with a model-specific Skill. Add a deterministic CLI only with evidence that instructions alone fall short, and consider MCP last. Preserve user and project Skill resolution. Namespace model extensions. Report conflicts or capacity errors rather than hiding project entries. CLI `skill` and `mcp` lookups must resolve the same snapshot as the runtime, not guess the model from a child process's directory.

### 6.2 Lifecycle and caching

This **amends** [§2.3](../design/2-model.md), [§3](../design/3-dataplanes.md) and [§4](../design/4-runtime.md). The baseline builds prompts at creation and resume. `/model` leaves `r.prompt` unchanged; the next send checks for a model change.

- Resolve once at creation or resume. During a run, prepare a new immutable snapshot only on a real model switch at idle. The owner resolves and validates first, then installs model, meter settings, instructions and tool view together. Failure leaves no partial configuration. Do not edit the historical projection or `session_init.prompt_hash`.
- Effort-only changes never rebuild. Pin one snapshot for a request, retries and tool continuations. Memory updates, fingerprint changes and external promotions never hot-swap a live task. Resume can select a newer revision; use the provenance of each new response.
- Before the next send, in addition to existing replay conditions, compare model identity, `effective_prompt_hash` and tool configuration digest with the last actual send. Replay fully on a mismatch. For `A → B → A` without an intervening request and with identical final inputs, keep an otherwise valid WS prefix. A new revision with identical content does not itself force replay.

## 7. Proposals, promotion and reversion

```text
hanu model list --memory
hanu model memory show MODEL
hanu model prompt show MODEL
hanu model prompt diff MODEL REV_A REV_B
hanu rsi run [--model ID] [--target-model ID] [--since DURATION] [--dry-run]
hanu rsi list
hanu rsi show PROPOSAL_ID
hanu rsi approve PROPOSAL_ID
hanu rsi reject PROPOSAL_ID [--reason TEXT]
hanu rsi revert MODEL REV [--role agent|advisor] [--project|--global]
```

By default `/rsi` or `hanu rsi run` manually invokes the configured Advisor and official Skill. `--model` selects the analyst, `--target-model` the subject. `--dry-run` lists evidence scope, targets and budget without calling a model or writing state. `run` delivers only diagnoses and proposals. Start the §5 evaluator separately and associate receipts by proposal ID. `show` presents the diff, supporting and contrary evidence, regressions, budget, scope and rollback target.

| Change | Verification and activation |
|---|---|
| Capability memory | Append a sourced, correctable assessment. Do not create a binding. |
| Prompt or model Skill | Require a passing §5 receipt and human approval. Same path for removing rules. |
| CLI or MCP extension | Also require self-tests and checks for enabling and disabling it. |
| Project `AGENTS.md` or Skill | Compare within the project and check length and index budgets. Apply the patch after human approval. |
| Hanu itself | Start with a failing reproduction, fix it and update bilingual contracts. Follow [AGENTS.md](../../../AGENTS.md) for formatting, headless and TUI tests, `fast` and applicable `hc-ui` checks. Use normal code review and merge, not `rsi approve` to change source. |

**Model profile lifecycle:** `draft → evaluating → reviewable → promoted`. Keep `fail` and `inconclusive` receipts and use a new experiment for retries. Human rejection records `rejected`. On approval recheck target scope, role, currently resolved baseline revision and content, candidate digest, suite and receipt. For an inherited baseline also check the source binding. A project promotion must not overwrite the model-wide version. A mismatch means `stale`; never activate on the old result.

**Atomic switch.** Serialize binding updates by route and role. Recheck the baseline within that critical section. Write the complete immutable revision and a promotion intent carrying an operation ID, atomically replace the one binding file, then record success and update linked feedback. The binding determines activation. On recovery check the binding's operation ID first: idempotently finish bookkeeping if switched, otherwise abort the intent without replaying it. Revert only to a previously active, still compatible revision of that target. Allocate a new revision and record `reverted` without deleting history.

**Follow-up.** Predeclare a window, for example the next 10 comparable everyday tasks. Compare by route, project, task family, effort and adaptation revision. Report successes, unknowns, coverage, friction and cost. Flag insufficient samples or a changing task mix. Before/after differences trigger investigation only. Reevaluate before proposing a prune or revert; never rewrite bindings based on the difference alone.

## 8. Triggers, limits and rollout

`manual` is the default. `off` disables hints and scheduling, not manual feedback. Add opt-in `auto` only in phase 6. Process new feedback beyond the last handled cursor or coalesced drift events, not the same open backlog on every launch. Deduplicate events and back off on failure. Ignore `eval`, `rsi` and automatic inputs of unknown origin. `HANU_RSI_MODE` and `HANU_RSI_MODEL` are per-run overrides, not config edits. Introduce settings only when their phase uses them.

| Resource | Proposed limits and boundary behavior |
|---|---|
| Fingerprints and feedback | `system_fingerprint` 128 B (printable ASCII, no reflected secret), otherwise missing. Reject notes above 1,024 B or encoded records above 4 KiB. Rotate feedback and experiment logs at 16 MiB per segment, retaining indexes and references. |
| Mining and export | Default to the newest 200 segments and at most 1 MiB JSONL. Truncate whole segments. Report `truncated`, coverage interval and omitted counts. Never silently truncate an evaluation suite. |
| Configuration | Memory snapshot 256 KiB. Target 2 KiB of adaptation text, hard limit 8 KiB (including phase 3 `--prompt-overlay FILE`). Project instructions 32 KiB, 64 Skills total, 160 code points per index line. Do not promote oversized candidates. |
| Automatic analysis | Concurrency 1. Example: 3 new feedback records or a drift event, 6-hour cooldown, 25 completed responses, 10 minutes and USD 1 per job, plus a daily aggregate budget. Skip if prices or remaining budget are unknown. |

Use existing [headless limits](../guide/headless.md). A hard limit can stop the next request but cannot undo in-flight charges. Accumulate known spend. An experiment cannot pass an unverifiable monetary gate. Phase 6 automatic jobs submit proposals only and do not initiate unbounded evaluation chains.

| Phase | Independently useful deliverable | Exit criteria |
|---|---|---|
| 1 · Observation and feedback | Response provenance (`route_key` + `route.json`, `turn_end`, `run_purpose`), `/fb`, headless receipts, append/query/resolve and explicit redacted export | Exercise legacy checksums, missing/reflected fingerprints, interruption, concurrent writes, duplicates, rotation, crashes, live targeting, `0700`/`0600` ownership/redaction and TUI smoke tests. |
| 2 · Read-only analysis | Episodes, `mine`, implicit export and stratified reporting | Branch, fork, mixed model, missing annotation and corrupt journal fixtures demonstrate no double counting, invented wins or session writer lock. |
| 3 · Evaluation | Temporary `--prompt-overlay FILE`, fixed and seeded cases, paired runs in isolated `XDG_DATA_HOME` and independent receipts | A known fix, known regression and incomplete run yield `pass`, `fail`, `inconclusive` respectively; invalid overlays and escaping symlinks are rejected. Original sessions, `Stats`, workspaces and everyday bindings remain unchanged. |
| 4 · Model configuration | Rule revisions, capability memory, inspection, manual promotion and revert primitives | Test byte equality for empty rules, inert memory changes, same model with changed content, effort only, unsent A/B/A, resume and crash recovery. |
| 5 · Manual RSI | Official Skill, proposals, review CLI and follow-up | Take one feedback record through promotion and revert. Stale receipts cannot promote. Negative results survive. Read-only analysis leaves active state alone. |
| 6 · Optional extensions | Independently introduce model Skills, CLI, MCP and automatic analysis as needed | Require evidence for each extension. Test collisions, budgets, concurrency, deduplication and recursive triggers. No obligation to ship all at once. |

Update both languages, resource tables and tests with each implemented phase. **The first milestone succeeds when one feedback record leads to an inspectable starting state, fixed checks, both sets of results and a reason to accept, reject or defer a candidate. Generating a new prompt is not the milestone.**
