# ex_athena — project notes

Rules that are true of THIS repo. The global rules still apply; nothing here
repeats them.

## Project source of truth

`docs/PROJECT.md` and its pages (`roadmap.md`, `architecture.md`, `risks.md`,
`decisions.md`) **do not exist yet** and must be created. Until they do, every
session that touches this repo should treat creating them as the first
outstanding task, and `README.md` must link to the hub near the top once it
exists.

There is an `adr/` directory with 20+ entries. It must be migrated into
`docs/decisions.md` — one dated entry per decision that still shapes the
system, dropping the ones that were really bug fixes — and then deleted, in
the same PR as the migration. **Do not add new ADRs.** Two entries matter
most to anyone touching the loop's mistake counter: `adr/0007` (propagate
resets through the parallel fold) and `adr/0020` (reset at the turn boundary,
not per call).

Once the pages exist: every PR that changes behaviour, structure, a risk or a
decision updates them in the SAME PR, and a merge is not finished until they
describe `main` as it now is.

## Every behaviour change updates `CHANGELOG.md`

A PR that changes behaviour adds its entry to `CHANGELOG.md` under
`## Unreleased`, in the same PR. Match the style already in the file: a bold
one-line claim, the issue link, then prose saying what was broken, what
changed, and what a user or host now sees differently — written for someone
who was not there. Every figure comes from the issue, the PR or the code;
never invent one. Group under `### Added` / `### Changed` / `### Fixed` /
`### Security`, and place the entry where the section reads well rather than
strictly by merge date.

## Running the tests

There is **no database**. Skip every DB and partition-setup step in the global
rules. The suite still needs `MIX_TEST_PARTITION` set, because `config/test.exs`
derives `:web_dir` from it to isolate the session store between concurrent runs:

    MIX_TEST_PARTITION=_issue_<num> mix test

Omitting it makes two concurrent runs share one web session directory, which
fails in ways that look like flakes but are not.

### Known failures that are not yours

Measured 2026-09-13 on `main` (`5db70d8`). Do not chase these:

* 3 symlink-canonicalisation tests in `ExAthena.ToolContextTest`.
* 1 `ExAthena.Tools.BashTest` confinement test, "writes inside a root
  succeed". NOT a missing `bwrap` — the binary is on PATH here
  (`/usr/bin/bwrap`, 0.8.0) and the test still fails. It cannot create a user
  namespace inside the dev container: `bwrap --dev-bind / / true` exits 1 with
  "No permissions to create new namespace". `ExAthena.Sandbox.available?/1`
  only checks that the helper exists, so the confined path runs, every command
  under it fails, and the write never lands. Run that one-liner before
  believing any other explanation.
* `ExAthena.Tools.AskUserTest` flakes intermittently.
* The LSP / `ImplicitDiagnostics` family used to flake in CI: the 1.5 s
  diagnostics window started when the test server launched, and a busy runner
  spent it booting the server. Issue 282 moved the window to after the
  handshake. A failure there now is real; read it before you re-run.

## Design documents go in `docs/design/`, not `tmp/`

`tmp/` is gitignored, so an architecture brief or UI mock written there cannot
be committed and will be lost. Put anything that has to survive the session in
`docs/design/<issue>-<topic>.html`.

## What a worker leaves on disk

Three files per worker, all under

    <parent cwd>/.exathena/sessions/<parent_session_id>/

* `sidechains/<id>.jsonl` — `ExAthena.Agents.Sidechain`. The worker's
  **Result**: its final text, its `finish` deliverable, the run's counters, its
  conclusions and todos. Written before either result branch runs, on success
  and failure alike. It is NOT the worker's full prose — `Result.text` is only
  the last non-blank assistant message.
* `transcript/<id>.ndjson` — `ExAthena.Agents.Transcript`. What the worker
  **said**: one line per conversational turn, written as the turn happens.
  This is the full prose, and the only copy of it — see below.
* `journal/<id>.ndjson` — `ExAthena.Agents.Journal`. What the worker **did**:
  files with sizes, commands with exit codes. It refuses prose by design.

`ExAthena.Tools.ReadWorkerReport` reads all three (`source:` selects).

A fourth copy lives outside the folder: when a worker finishes, its whole
history is saved as a chat of its own in the shared chat record
(`ExAthena.Chats`), linked to the parent chat and the spawn step (issue 360).
It is written only at the end, so a killed worker has none; the transcript
above is still the only live copy.

Before reaching for "persist the worker's output", check whether it is already
there — it usually is.

All three must be written under the **parent's** cwd. A `:worktree`-isolated
worker's own cwd is deleted by `finalize_isolation/1` moments later, so a file
written there is written into a grave (fixed in issue 216; the bug lived for
several releases because nothing read the file).

### The report is built, not caught

Since issue 251 the report the parent receives is written by
`ExAthena.Agents.Summariser` from the transcript, not taken from the worker's
final message. `agents.summarise_reports` turns it off (it is ON in
production and OFF in `config/test.exs`, because it adds one model call per
spawn and every mock responder would have to answer it).

One shape skips the summariser, and only one: a worker that called `finish`
with a `deliverable` has that deliverable handed up verbatim (issue 263).
`Result.deliverable_source` says which `finish` argument it came from, because
the other one — `summary` — is by its own schema a brief account of what was
done, which is the 251 pathology in a tool call. `Result.text` never skips the
summariser either, at any length: 251's failure was 545 characters long.

Do **not** try to recover a worker's prose from `Result.messages`. Compaction
replaces the middle of history while the worker is still running
(`Compactors.Summary`), and `Compactors.EpisodicArchive` keeps the sliced text
in `state.meta` — in memory, dying with the process. A report written at turn
19 is gone at turn 20. That is why the transcript is written turn by turn
instead.

## The mistake counter has three outcomes, not two

`ExAthena.Modes.ReAct` can bump it, reset it, or leave it alone. The third is
`{:error, :uncounted, text}` from a tool — a failure the model reads but the
loop does not score. See `ExAthena.Tool`'s `execute/2` contract and
`ExAthena.Loop.Terminations.budget_exhaustion?/1`.

Do **not** reach for `Terminations.category/1 == :capacity` to mean "ran out of
room". That category also covers `:error_consecutive_mistakes`,
`:error_no_progress` and `:error_max_structured_output_retries`, which are
faults that repeat when the work is re-issued.

## Adding a builtin tool

Three edits, and the last two are easy to forget:

1. The module, implementing `ExAthena.Tool`.
2. `@builtins` in `lib/ex_athena/tools.ex`.
3. Its place in `ExAthena.Chat.Permission`. A tool that is not in
   `Permissions.readonly_tools/0` or the never-ask list asks the person at
   every level below Trusted. A tool in `readonly_tools/0` never asks, so one
   that reaches the network, runs code or starts a process also goes in
   `@ask_always` there: `web_fetch`, `web_search`, `gh` and `lsp` sit there
   for that reason (issue 322).

If the tool is only for a parent that sends helpers, also add it to the
reject list AND a `maybe_grant/3` line in `SpawnAgent.resolve_tools/3` —
otherwise every worker inherits it from the default ceiling and carries it as
dead schema.

## The read-only command check is a backstop, not a gate

`ExAthena.Tools.Bash.read_only_command?/1` reads a command's words, and the
shell builds words it cannot see. Four review rounds on issue 322 each found a
new way past it (a flag split by quotes, `$X`, `{a,b}`, a shortened long
flag). So the read-only phase refuses what fails it, and the chat's levels
still ask before every command below Trusted. Never make a command run without
an approval because it passes this check; extend the check when a new form
turns up, with a test per form in `test/ex_athena/permissions_test.exs`.

## Gemini does not go straight through req_llm

`ExAthena.Providers.ReqLLM.Gemini` builds req_llm's own Google request, then
edits it: the key moves to the `x-goog-api-key` header, a JSON Schema goes into
`generationConfig`, and safety blocks become `:content_filter` (issue 283). It
hooks in next to req_llm's `llm_encode_body` and `llm_decode_response` steps.
When you bump req_llm, run `test/ex_athena/providers/req_llm_gemini_test.exs`
and re-read the module's comment: drop each workaround req_llm has fixed.

## The web crash filter rewrites only the reports it names

`ExAthena.Web.CrashLog` keeps typed text out of the web UI's logs by rewriting
crash reports it knows by label: server, state machine and task crashes, a
server's unexpected-message report and a plain process's crash line. Any other
report passes unchanged (issue 366). The first review found Elixir's
unexpected-message report printing a stray message in full, after the PR had
already claimed the filter covered every crash. When a new process kind starts
under the web UI, or Elixir or OTP adds a report, add its label to the filter
with a test in `test/ex_athena/web/input_logging_test.exs` that sends a secret
through it and refutes it in the captured log.
