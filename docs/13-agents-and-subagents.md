# 13 · Agents & Subagents — Composition

> **What this answers:** how does one agent spawn another? How are subagent
> tools / permissions / mode chosen? How does worktree isolation work?
> **Audience:** consumers building multi-agent workflows; contributors
> maintaining `Tools.SpawnAgent` and worktree scaffolding.

---

## Spawning a subagent

```mermaid
sequenceDiagram
  autonumber
  participant P as Parent loop
  participant S as Tools.SpawnAgent
  participant A as Agents.Definition
  participant W as Agents.Worktree
  participant Sub as Subagent loop
  participant Sc as Agents.Sidechain
  participant H as Hooks

  P->>S: tool_call spawn_agent name: "reviewer", prompt: "..."
  S->>A: load .exathena/agents/reviewer.md
  A-->>S: %Definition{tools, perms, mode, system_prompt}
  S->>H: SubagentStart {agent_name, session_id, parent_session_id}
  opt isolation: :worktree
    S->>W: create_worktree(parent_session_id, agent_name)
    W-->>S: worktree_cwd
  end
  S->>Sub: Loop.run(prompt, definition.opts ++ [cwd, parent_session_id, …])
  Sub->>Sc: stream events to parent's sidechain
  Sub-->>S: {:ok, %Result{}}
  opt isolation: :worktree
    S->>W: cleanup if no changes
  end
  S->>H: SubagentStop {result, session_id, parent_session_id}
  S-->>P: tool_result(summary + ui_payload)
```

Sources:
- Tool: [`Tools.SpawnAgent`](../lib/ex_athena/tools/spawn_agent.ex)
- Definition: [`Agents.Definition`](../lib/ex_athena/agents/definition.ex)
- Registry: [`Agents`](../lib/ex_athena/agents.ex)
- Worktree: [`Agents.Worktree`](../lib/ex_athena/agents/worktree.ex),
  [`Agents.WorktreeSweeper`](../lib/ex_athena/agents/worktree_sweeper.ex)
- Sidechain: [`Agents.Sidechain`](../lib/ex_athena/agents/sidechain.ex)
- Journal: [`Agents.Journal`](../lib/ex_athena/agents/journal.ex)

---

## Worker limits

A worker ends on the first limit it meets. All four are `config :ex_athena, :agents` keys, and the web settings modal edits them under Workers.

- `timeout_ms`: working time, 30 minutes by default.
- `max_iterations`: the floor on the turns a model may ask for, 50 by default.
- `max_requested_iterations`: the most turns a model may ask for through `spawn_agent`, 200 by default, 0 for no ceiling. A host's own `max_iterations` in `spawn_agent_opts` is not a model request and keeps its value.
- `max_input_tokens`: total input tokens of the worker and its own sub-agents, 0 (off) by default.

A top-level run with `max_iterations: :infinity` has no turn limit, and this ceiling does not apply to it.

### What a run and its sub-agents spend together

`max_budget_usd` and `max_input_tokens` limit a run with all its sub-agents, at every depth. `Result.cost_usd` and `Result.usage` are the total of all of them.

```elixir
# The run spends $0.40 and its sub-agent $0.90.
{:ok, result} = ExAthena.run(prompt, max_budget_usd: 1.0)
result.finish_reason # => :error_max_budget_usd
result.cost_usd      # => 1.3
```

- **Each model call counts once, when it returns.** A sub-agent that fails, crashes or runs out of time has already been counted. A provider reports a call's cost only at its end, so a call that is cut off is not counted. A custom mode that calls the provider without `ExAthena.Loop.Inference` is counted between its turns.
- **A sub-agent can spend what its parent has left, and no more.** It stops before its next turn once the parent reaches its limit. A higher `max_budget_usd` in `spawn_agent_opts` does not change that, and neither does anything a model or a tool writes.
- **Sub-agents that run side by side share what is left.** `spawn_agent` runs one at a time, but a host's own tool can start several. No part is set aside for one of them. A turn that has started still ends, so a run can pass its limit by the calls of the turns then under way.
- **A call without a known price adds no cost.** Its tokens count. `cost_usd` then holds the known costs only, and it is `nil` when no cost is known. Set `max_input_tokens` to limit a model without a price.
- **`spawn_agent` waits for its sub-agent**, so none runs on after its parent. If a host's own tool leaves one running, the result shows what was counted when the run ended.
- The calls that `read_summary`, `web_fetch` and the report summariser make count too. A host's own tool that starts a run passes `assigns: ExAthena.Agents.Spend.carry(ctx.assigns)` to have it counted.

`max_iterations` counts the turns of one run only. A sub-agent's working time already ends with its parent's.

---

## Agent definitions

An agent lives as a Markdown file with YAML frontmatter:

```
.exathena/agents/reviewer.md
```

```yaml
---
name: reviewer
description: Strict code-review subagent. Read-only, narrow scope.
tools: [read, glob, grep, lsp]
phase: plan
mode: react
model: claude-sonnet-4-6
isolation: in_process
---

You are a code reviewer. Read the diff, identify issues, return a structured
critique. Never modify files. Be concise — one paragraph per issue.
```

The Markdown body becomes the subagent's `system_prompt`. Frontmatter fields
override the parent's `Loop.run` opts — within the guardrail bounds below.

---

## Guardrail inheritance — a child is never more privileged than its parent

`Tools.SpawnAgent` clamps every spawn against the parent run's effective settings. Agent
definitions and model-supplied args may **narrow** these; nothing they say can
**widen** them:

| Setting | Combination rule |
|---|---|
| `allowed_roots` / `confine` | A confined parent confines every child. Requested roots survive only if they lie inside a parent root (intersection); otherwise the child gets the parent's roots. The child loop still cwd-anchors its roots, so a worktree-isolated child can reach its own worktree — host-controlled, never model-controlled. The parent's `confine_mode` travels with the roots: an `:enforced` parent always spawns `:enforced` children (fail-closed bash on hosts without a sandbox helper); only a `:best_effort` parent propagates `:best_effort`. |
| `disallowed_tools` | Union of parent's and child's — a deny anywhere stays a deny. |
| `allowed_tools` | Intersection when both exist; parent's list when only the parent has one. |
| `can_use_tool` | Inherited from the parent unless the host already supplied one in `spawn_agent_opts` (the host is trusted; the model cannot set this). |
| `phase` | Clamped to the more restrictive of parent's and requested (`:plan` < `:default` < `:accept_edits` < `:trusted` < `:bypass_permissions`). A `:plan` parent only ever spawns `:plan` children; a definition may still narrow (`:default` parent → `permissions: plan` child). Unknown phase atoms are treated as maximally permissive, so they always lose to the parent's phase. |
| `hooks` | Only the parent's **`PreToolUse`** groups are inherited (they are part of the permission gate, so the parent's deny hooks protect subagent tool calls too). Other hook events are deliberately not inherited — they may assume parent context (Stop hooks persisting parent session state, SessionEnd cleanup). Hosts wanting more can pass a full hooks table via `spawn_agent_opts[:hooks]`. |

Source: `inherit_guardrails/2` in
[`Tools.SpawnAgent`](../lib/ex_athena/tools/spawn_agent.ex); phase ranking in
[`Permissions.most_restrictive_phase/2`](../lib/ex_athena/permissions.ex). The
parent's guardrails reach the tool via `ToolContext` (`allowed_roots`, `phase`)
and `assigns[:run_permissions]` (set by `Loop.run` for every run, so the clamp
recurses correctly for grandchildren).

Source: [`Agents.Definition`](../lib/ex_athena/agents/definition.ex). The loader
is in [`Agents.load!/2`](../lib/ex_athena/agents.ex).

### Recognised frontmatter

| Field | Effect |
|---|---|
| `name` | The string the parent uses in `spawn_agent` calls. |
| `description` | One-liner shown in the parent's tool catalog. |
| `tools` | List of tool names the subagent may use. |
| `phase` | One of `:plan / :default / :accept_edits / :trusted / :bypass_permissions`. |
| `mode` | `:react` (or a custom module name). |
| `model` | Provider model override (defaults to parent's). |
| `provider` | Override the provider altogether. |
| `isolation` | `:in_process` (default) or `:worktree`. |
| `max_iterations` | Per-subagent cap. |
| `max_budget_usd` | Per-subagent budget. |
| `disallowed_tools`, `allowed_tools` | Per-subagent permission lists. |

---

## Isolation modes

```mermaid
flowchart LR
  spawn[SpawnAgent.execute] --> iso{isolation?}
  iso -- :in_process --> ip[Same cwd as parent<br/>shares filesystem<br/>shares ToolContext.assigns]
  iso -- :worktree --> wt[git worktree at .exathena/worktrees/sid-name<br/>own cwd<br/>isolated mutations]
  wt --> changes{commit / diff after run}
  changes -- has changes --> keep[Keep worktree<br/>return path in result]
  changes -- no changes --> sweep[Auto-cleanup<br/>via WorktreeSweeper]
```

### `:in_process` (default)

Cheap. Subagent runs in the same process tree, same `cwd`. Tools see the same
filesystem; mutations are immediately visible to the parent.

Best for: investigations, summarisations, anything read-only or whose writes the
parent wants visible immediately.

### Naming the run's working folder

An orchestrator that makes its own worktree (`git worktree add` in a worker's
shell) calls `set_working_folder` with the path, once. Every worker spawned
after that, including a step the runtime delegates on its own, starts in that
folder, its brief ends "Working directory: <that folder>", and its relative
reads and greps resolve there. The model still passes no `cwd` to `spawn_agent`.

The tool accepts only a folder that `git worktree list --porcelain` of the
parent's repo shows and that lies inside the confinement roots; anything else
is refused with an error the model reads, and workers stay where they were.
A host's `spawn_agent_opts[:cwd]` still wins over it. The journal, transcript
and sidechain stay under the parent's folder
([`Agents.RunFolder`](../lib/ex_athena/agents/run_folder.ex)). `:worktree`
isolation is unchanged: it branches from the parent's own folder.

### `:worktree`

Source: [`Agents.Worktree.create/2`](../lib/ex_athena/agents/worktree.ex). Calls
`git worktree add` rooted at `.exathena/worktrees/<sid>-<agent_name>` and points
the subagent's `ctx.cwd` there.

```mermaid
sequenceDiagram
  participant S as SpawnAgent
  participant W as Worktree
  participant G as git

  S->>W: create(sid, "reviewer")
  W->>G: git worktree add .exathena/worktrees/sid-reviewer HEAD
  G-->>W: ok
  W-->>S: path
  Note over S: subagent runs with cwd: path
  S->>W: cleanup(path)
  W->>G: git diff --quiet
  alt no changes
    W->>G: git worktree remove path --force
  else has changes
    W-->>S: keep, surface path in result
  end
```

Best for: multi-agent workflows where each agent should mutate independently,
then the parent decides which changes to merge.

Cross-link: [`guides/agents_subagents.md`](../guides/agents_subagents.md) —
pattern recipes and worktree pitfalls.

---

## Sidechain transcripts

The subagent's full transcript (every prompt, tool call, response, finish
reason) is streamed to the parent's sidechain — under `parent_session_id`
in the configured store.

Stores that natively support multi-stream (e.g. `Jsonl` writing to a sub-file)
keep these isolated. Others tag every event with `parent_session_id` and
discriminate on read.

Source: [`Agents.Sidechain`](../lib/ex_athena/agents/sidechain.ex).

The parent doesn't *see* sidechain events in its message history (only the final
summary tool_result). But debug UIs and post-hoc auditing can pull the full
subagent trace.

---

## The worker journal

The sidechain is written by the **parent**, once, after the worker is already
gone. So is everything else a parent learns about a worker — its report, its
conclusions ledger, the `Provenance` footer are all derived from the `Result`
the worker hands back.

A worker that is killed outright hands back no `Result`, so all of it is lost
at the same moment. The journal exists for that case: the **worker** writes it,
continuously, while it is alive.

    <parent cwd>/.exathena/sessions/<parent_session_id>/journal/<subagent_id>.ndjson

One JSON object per line — iterations, tool calls with the paths they named,
tool results with exit codes and byte counts, usage, conclusions, and the
finish reason. Streamed `:content` and `:thinking` are refused: they arrive one
delta per token, and the journal records what a worker *did*, never a second
copy of what it said.

Three properties are load-bearing:

- **Stateless writer.** `on_event` is invoked from inside `Task.async_stream`
  tasks when tool calls run concurrently, so there is no single process to hang
  a counter or a call-id map on. Every line is derived from its own event, and
  correlating a `tool_result` back to the `tool_call` that named the path is the
  reader's job.
- **No `:delayed_write`.** The parent reads this file microseconds after
  brutal-killing the worker, and a buffer is a thing the reader cannot see.
- **Sizes measured in the worker.** A `:worktree` worker's directory is deleted
  by `finalize_isolation/1` before the parent could stat anything, so the byte
  count is taken where and when the file certainly exists. The parent still
  prefers its own `stat`, and falls back to the journalled number annotated
  `not re-checked`.

The parent reads it in two places: automatically when a worker is lost — it
timed out, or its process crashed — where the `[worker provenance]` footer it
hands back is rendered from the journal, and on demand via
`read_worker_report` with `source: "journal"`.

Both of those hand back `{:error, :uncounted, text}`: the parent must read
that it lost the step, but a worker that ran out of clock or died on its own
process did not make a mistake the parent should be charged for. So does a
worker that stopped on its token budget. The one worker failure still charged
to the parent is one that **never started** — an unusable tool spec, mode or
provider — because re-issuing the same brief fails the same way. What stops a
parent re-spawning a worker that crashes every time is `Agents.Quota`, which
spends one of the run's 24 slots per spawn and never returns one.

Capped by `config :ex_athena, :agents, journal_bytes` (0 disables) and
`journal_line_chars`, both in the settings modal under **Workers**.

Source: [`Agents.Journal`](../lib/ex_athena/agents/journal.ex).

---

## A worked example

```elixir
# Parent
ExAthena.run("Review the diff in PR-123, then update the changelog accordingly",
  provider: :claude,
  phase: :accept_edits,
  tools: :all,
  cwd: "/path/to/repo"
)
```

Parent emits a `spawn_agent` tool call:

```json
{
  "name": "reviewer",
  "prompt": "Review the diff between origin/main and HEAD. Return: severity, file:line, suggested fix."
}
```

```mermaid
flowchart LR
  parent[Parent loop<br/>phase :accept_edits<br/>tools :all] --> spawn[SpawnAgent]
  spawn --> def[Load .exathena/agents/reviewer.md]
  def --> wt[Create worktree]
  wt --> sub[Subagent loop<br/>phase :plan<br/>tools: read/glob/grep/lsp]
  sub --> result[Critique text + ui_payload]
  result --> parent
  parent --> change[Edit CHANGELOG.md based on critique]
```

The subagent is read-only (`phase: :plan`), uses a different model, and reports
back. The parent stays in `:accept_edits` and applies the edits.

---

## Contributor notes

- **`SpawnAgent` is `parallel_safe?: false`**: a parent's helpers run one at
  a time, in the order the model asked for them, and the parent waits for each
  report before its next turn.
- **Every top-level chat briefs its helpers.** `Loop.run/2` turns on
  `assigns[:strict_spawn]` and the worker contract
  (`ExAthena.Agents.WorkerContract`) for a run at depth 0. A brief that leaves
  out the expected output, the tool guidance or the boundaries gets a default
  for each, and every helper's system prompt ends with the contract. A host
  turns either off by setting `strict_spawn: false` or
  `subagent_prompt_suffix: ""` in `assigns`.
- **No infinite nesting**: the parent's `parent_session_id` becomes the
  subagent's grandparent if it itself spawns. Two rails bound the tree.
  `max_agent_depth` (default 2: orchestrator → worker → helper) caps how
  deep delegation nests. `max_agents_per_run` (default 24) caps how many
  workers one run may spawn across every branch. Both are overridable per
  run via `assigns`, and both refuse a spawn with an error telling the model
  to finish with what it has rather than failing the run.
- **The write rail**: a spawn is refused when the worker's resolved toolset
  has no tool that can write a file and the brief plainly orders one —
  `ExAthena.Agents.WriteBrief`. It fires in `execute/2`, before
  `Agents.Quota.claim/1`, so a refusal spends no worker slot. Capability is
  read off the toolset, never the agent's name: `plan` declares `write`, and
  an `explore` a caller has granted `write` to is not read-only either. It is
  the only rail here that reads English rather than a number, so it is built
  to under-fire; `config :ex_athena, :agents, write_brief_rail: 0` turns it
  off.
- **Worktree git safety**: `Agents.Worktree.create/2` refuses to create a
  worktree on a dirty branch (uncommitted changes) by default. Tests cover the
  safety checks. Don't bypass them.
- **Hooks on subagents**: only the parent's `PreToolUse` groups are inherited
  (see "Guardrail inheritance" above) — they gate tool calls, so dropping them
  would let a worker bypass the parent's deny hooks. All other hook events are
  *not* inherited: subagents shouldn't be implicitly bound to parent-specific
  side effects (Stop/SessionEnd hooks often assume parent context). Pass a hooks
  table via `spawn_agent_opts[:hooks]` to opt in explicitly.
- **Budget accounting**: a parent's `usage` and `cost_usd` already include its
  sub-agents (see "What a run and its sub-agents spend together"). The
  `cost_usd` in SpawnAgent's `ui_payload` is that sub-agent's share, with its
  own sub-agents. Do not add it to the parent's cost.
- **Cleanup is best-effort**: `WorktreeSweeper` is a GenServer that purges stale
  worktrees (no associated session, older than threshold). Don't rely on
  `SpawnAgent.cleanup` alone — crashes leave worktrees that the sweeper picks
  up later.

---

## Where to go next

- [`guides/agents_subagents.md`](../guides/agents_subagents.md) — full recipe
  book.
- [11 · Sessions](11-sessions.md) — sidechain transcripts and parent linkage.
- [08 · Permissions](08-permissions.md) — phase overrides per subagent.
- [09 · Hooks](09-hooks.md) — `SubagentStart` / `SubagentStop` events.
